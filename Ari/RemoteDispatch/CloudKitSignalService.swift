//
//  CloudKitSignalService.swift
//  Ari
//
//  Lightweight CloudKit signal layer for near-instant cross-device notifications.
//  Instead of polling iCloud files every 3 seconds, devices save a tiny "signal"
//  CKRecord after writing a file. Other devices receive a silent push notification
//  and immediately read the updated file. File-based polling remains as fallback.
//

import CloudKit
import Foundation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// Notification posted when a CloudKit code session signal arrives
// ChatView observes this to trigger an immediate poll of the sync file
extension Notification.Name {
    static let cloudKitCodeSessionSignal = Notification.Name("cloudKitCodeSessionSignal")
}


@MainActor
class CloudKitSignalService: ObservableObject {
    static let shared = CloudKitSignalService()

    private let container: CKContainer
    private let privateDB: CKDatabase
    private let zoneID = CKRecordZone.ID(zoneName: "DispatchSignals", ownerName: CKCurrentUserDefaultName)
    private let signalRecordType = "DispatchSignal"
    private let subscriptionID = "dispatch-signal-changes"

    /// Whether CloudKit is set up and usable
    @Published var isAvailable = false

    // MARK: - Callbacks (set by AriApp)

    var onQueueSignal: ((Data?) -> Void)?
    var onApprovalSignal: ((Data?) -> Void)?
    var onCodeSessionSignal: ((String?, Data?) -> Void)?
    var onHeartbeatSignal: ((Data?) -> Void)?

    // MARK: - Change Token Persistence

    private let databaseChangeTokenKey = "CloudKitSignal_DatabaseChangeToken"
    private let zoneChangeTokenKey = "CloudKitSignal_ZoneChangeToken"

    private var databaseChangeToken: CKServerChangeToken? {
        get {
            guard let data = UserDefaults.standard.data(forKey: databaseChangeTokenKey) else { return nil }
            return try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data)
        }
        set {
            if let token = newValue,
               let data = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true) {
                UserDefaults.standard.set(data, forKey: databaseChangeTokenKey)
            } else {
                UserDefaults.standard.removeObject(forKey: databaseChangeTokenKey)
            }
        }
    }

    private var zoneChangeToken: CKServerChangeToken? {
        get {
            guard let data = UserDefaults.standard.data(forKey: zoneChangeTokenKey) else { return nil }
            return try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data)
        }
        set {
            if let token = newValue,
               let data = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true) {
                UserDefaults.standard.set(data, forKey: zoneChangeTokenKey)
            } else {
                UserDefaults.standard.removeObject(forKey: zoneChangeTokenKey)
            }
        }
    }

    // MARK: - Cleanup Timer

    private var cleanupTimer: Timer?

    // MARK: - Init

    private init() {
        container = CKContainer(identifier: "iCloud.Ari")
        privateDB = container.privateCloudDatabase
    }

    // MARK: - Setup (call once at app launch)

    func setup() async {
        // Check iCloud availability
        do {
            let status = try await container.accountStatus()
            guard status == .available else {
                print("☁️ [CloudKitSignal] iCloud account not available (status: \(status.rawValue)) — falling back to polling")
                return
            }
            print("☁️ [CloudKitSignal] iCloud account available")
        } catch {
            print("☁️ [CloudKitSignal] Failed to check account status: \(error.localizedDescription) — falling back to polling")
            return
        }

        // Create custom zone (idempotent — any error is treated as "zone already exists")
        do {
            let zone = CKRecordZone(zoneID: zoneID)
            _ = try await privateDB.save(zone)
            print("☁️ [CloudKitSignal] Zone created")
        } catch {
            // Zone likely already exists — log but don't bail out
            print("☁️ [CloudKitSignal] Zone creation note (likely exists): \(error.localizedDescription)")
        }

        // Create database subscription for all changes in private DB (idempotent)
        do {
            let subscription = CKDatabaseSubscription(subscriptionID: subscriptionID)
            let notificationInfo = CKSubscription.NotificationInfo()
            notificationInfo.shouldSendContentAvailable = true // silent push
            subscription.notificationInfo = notificationInfo
            _ = try await privateDB.save(subscription)
            print("☁️ [CloudKitSignal] Database subscription created")
        } catch {
            // Subscription likely already exists — log but don't bail out
            print("☁️ [CloudKitSignal] Subscription note (likely exists): \(error.localizedDescription)")
        }

        // Register for remote notifications
        #if os(iOS)
        UIApplication.shared.registerForRemoteNotifications()
        #elseif os(macOS)
        NSApplication.shared.registerForRemoteNotifications()
        #endif

        isAvailable = true
        print("☁️ [CloudKitSignal] Setup complete — push notifications enabled")

        // Verify we can actually save a record to the zone
        Task.detached { [privateDB, zoneID, signalRecordType] in
            let testID = CKRecord.ID(recordName: "setup-test-\(UUID().uuidString)", zoneID: zoneID)
            let testRecord = CKRecord(recordType: signalRecordType, recordID: testID)
            testRecord["signalType"] = "setup-test" as CKRecordValue
            testRecord["sourceDeviceID"] = DeviceIdentification.deviceID as CKRecordValue
            testRecord["timestamp"] = Date() as CKRecordValue
            do {
                _ = try await privateDB.save(testRecord)
                print("☁️ [CloudKitSignal] ✅ Verification: test record saved successfully")
                // Clean up test record
                _ = try? await privateDB.deleteRecord(withID: testID)
            } catch {
                print("☁️ [CloudKitSignal] ❌ Verification failed: \(error.localizedDescription)")
            }
        }

        // Schedule periodic cleanup of old signal records (every hour)
        cleanupTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.cleanupOldSignals()
            }
        }
        // Run initial cleanup
        Task { await cleanupOldSignals() }
    }

    // MARK: - Send Signal (fire-and-forget after file write)

    /// Maximum payload size to embed in CloudKit records (90KB, leaving headroom under CKRecord limits)
    private static let maxPayloadSize = 90_000

    func sendSignal(type: String, contextID: String? = nil, payloadJSON: Data? = nil) {
        guard isAvailable else { return }

        let recordID = CKRecord.ID(recordName: UUID().uuidString, zoneID: zoneID)
        let record = CKRecord(recordType: signalRecordType, recordID: recordID)
        record["signalType"] = type as CKRecordValue
        record["sourceDeviceID"] = DeviceIdentification.deviceID as CKRecordValue
        record["timestamp"] = Date() as CKRecordValue
        if let contextID = contextID {
            record["contextID"] = contextID as CKRecordValue
        }
        // Embed payload data directly in the signal record for instant delivery
        // (receivers don't need to wait for iCloud Drive file sync)
        if let payload = payloadJSON, payload.count < Self.maxPayloadSize,
           let jsonString = String(data: payload, encoding: .utf8) {
            record["payloadJSON"] = jsonString as CKRecordValue
        }

        // Fire-and-forget — don't block the caller
        let payloadSize = payloadJSON?.count ?? 0
        Task.detached { [privateDB] in
            do {
                _ = try await privateDB.save(record)
                let payloadNote = payloadSize > 0 ? " payload=\(payloadSize)B" : ""
                print("☁️ [CloudKitSignal] Sent signal: \(type)\(contextID.map { " ctx=\($0.prefix(8))" } ?? "")\(payloadNote)")
            } catch {
                print("☁️ [CloudKitSignal] Failed to send signal: \(error.localizedDescription)")
                // Non-fatal — the file was already written, polling will pick it up
            }
        }
    }

    // MARK: - Handle Remote Notification (called from app delegate)

    func handleNotification(userInfo: [String: Any]) async {
        guard isAvailable else { return }

        guard let nsUserInfo = userInfo as? [String: NSObject] else {
            print("☁️ [CloudKitSignal] Invalid notification userInfo format — skipping")
            return
        }
        let notification = CKNotification(fromRemoteNotificationDictionary: nsUserInfo)
        guard notification?.subscriptionID == subscriptionID || notification?.notificationType == .database else {
            // Not our subscription — could be from another CloudKit feature
            return
        }

        print("☁️ [CloudKitSignal] Received push notification — fetching changes")
        await fetchDatabaseChanges()
    }

    // MARK: - Fetch Changes (incremental using change tokens)

    private func fetchDatabaseChanges() async {
        // Step 1: Fetch database-level changes to find which zones changed
        var changedZoneIDs: [CKRecordZone.ID] = []

        do {
            let changes = try await privateDB.databaseChanges(since: databaseChangeToken)

            for modification in changes.modifications {
                changedZoneIDs.append(modification.zoneID)
            }

            // Persist the new token
            databaseChangeToken = changes.changeToken

        } catch {
            print("☁️ [CloudKitSignal] Database changes fetch failed: \(error.localizedDescription)")
            // Reset token on error so next fetch starts fresh
            if let ckError = error as? CKError, ckError.code == .changeTokenExpired {
                databaseChangeToken = nil
            }
            return
        }

        // Step 2: If our zone changed, fetch the actual record changes
        guard changedZoneIDs.contains(zoneID) else {
            print("☁️ [CloudKitSignal] No changes in our zone")
            return
        }

        await fetchZoneChanges()
    }

    private func fetchZoneChanges() async {
        do {
            let changes = try await privateDB.recordZoneChanges(inZoneWith: zoneID, since: zoneChangeToken)

            var signalTypes = Set<String>()
            var contextIDs: [String: String] = [:] // signalType -> contextID
            var payloads: [String: Data] = [:]     // signalType -> embedded payload data

            for (_, result) in changes.modificationResultsByID {
                guard case .success(let modification) = result else { continue }
                let record = modification.record
                if let signalType = record["signalType"] as? String {
                    // Don't process signals from this device
                    let sourceDevice = record["sourceDeviceID"] as? String
                    if sourceDevice != DeviceIdentification.deviceID {
                        signalTypes.insert(signalType)
                        if let ctx = record["contextID"] as? String {
                            contextIDs[signalType] = ctx
                        }
                        // Extract embedded payload data (fast path — avoids iCloud Drive file wait)
                        if let jsonString = record["payloadJSON"] as? String,
                           let data = jsonString.data(using: .utf8) {
                            payloads[signalType] = data
                        }
                    }
                }
            }

            // Persist the new zone token
            zoneChangeToken = changes.changeToken

            // Route signals to callbacks with embedded payload data
            for signalType in signalTypes {
                let payload = payloads[signalType]
                let payloadNote = payload.map { " payload=\($0.count)B" } ?? ""
                print("☁️ [CloudKitSignal] Processing signal: \(signalType)\(payloadNote)")
                switch signalType {
                case "queue":
                    onQueueSignal?(payload)
                case "approval":
                    onApprovalSignal?(payload)
                case "codeSession":
                    onCodeSessionSignal?(contextIDs[signalType], payload)
                case "heartbeat":
                    onHeartbeatSignal?(payload)
                default:
                    print("☁️ [CloudKitSignal] Unknown signal type: \(signalType)")
                }
            }

        } catch {
            print("☁️ [CloudKitSignal] Zone changes fetch failed: \(error.localizedDescription)")
            if let ckError = error as? CKError, ckError.code == .changeTokenExpired {
                zoneChangeToken = nil
            }
        }
    }

    // MARK: - Cleanup Old Signals

    private func cleanupOldSignals() async {
        guard isAvailable else { return }

        let cutoff = Date().addingTimeInterval(-3600) // 1 hour ago
        let predicate = NSPredicate(format: "timestamp < %@", cutoff as NSDate)
        let query = CKQuery(recordType: signalRecordType, predicate: predicate)

        do {
            let (results, _) = try await privateDB.records(matching: query, inZoneWith: zoneID, resultsLimit: 100)
            let recordIDs = results.compactMap { result -> CKRecord.ID? in
                switch result.1 {
                case .success(let record): return record.recordID
                case .failure: return nil
                }
            }

            guard !recordIDs.isEmpty else { return }

            let (_, deleteErrors) = try await privateDB.modifyRecords(saving: [], deleting: recordIDs)
            let errorCount = deleteErrors.count
            print("☁️ [CloudKitSignal] Cleaned up \(recordIDs.count - errorCount) old signals")
        } catch {
            // Non-fatal — old signals will just expire naturally
            print("☁️ [CloudKitSignal] Cleanup failed: \(error.localizedDescription)")
        }
    }
}
