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
import os
import Security
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// Notification posted when a CloudKit code session signal arrives
// ChatView observes this to trigger an immediate poll of the sync file
extension Notification.Name {
    static let cloudKitCodeSessionSignal = Notification.Name("cloudKitCodeSessionSignal")
    /// A remote device rewrote a conversation's sync file. ChatView observes
    /// this to read and merge it immediately instead of waiting for its poll.
    static let cloudKitConversationSyncSignal = Notification.Name("cloudKitConversationSyncSignal")
}


// MARK: - CloudKit backend seam

/// The slice of CloudKit this service drives, with result shapes it can build
/// itself. `CKContainerBackend` is the production implementation; tests
/// inject a fake, since a real container cannot exist in an unsigned test host
/// (and `CKContainer(identifier:)` traps rather than throws when unprovisioned).
protocol CloudKitSignalBackend: Sendable {
    func accountStatus() async throws -> CKAccountStatus
    func save(zone: CKRecordZone) async throws
    func save(subscription: CKSubscription) async throws
    func save(record: CKRecord) async throws
    func deleteRecord(withID id: CKRecord.ID) async throws
    /// Zones that changed in the private database since `token`, and the new token.
    func changedZoneIDs(since token: CKServerChangeToken?) async throws
        -> (zoneIDs: [CKRecordZone.ID], token: CKServerChangeToken?)
    /// Records changed in `zoneID` since `token`, and the new token.
    func changedRecords(in zoneID: CKRecordZone.ID, since token: CKServerChangeToken?) async throws
        -> (records: [CKRecord], token: CKServerChangeToken?)
    /// IDs of records matching `query` (up to `limit`).
    func recordIDs(matching query: CKQuery, in zoneID: CKRecordZone.ID, limit: Int) async throws -> [CKRecord.ID]
    /// Delete records; returns how many individual deletions failed.
    func delete(recordIDs: [CKRecord.ID]) async throws -> Int
}

/// Production backend: the container's private database.
struct CKContainerBackend: CloudKitSignalBackend {
    let container: CKContainer
    private var database: CKDatabase { container.privateCloudDatabase }

    func accountStatus() async throws -> CKAccountStatus { try await container.accountStatus() }
    func save(zone: CKRecordZone) async throws { _ = try await database.save(zone) }
    func save(subscription: CKSubscription) async throws { _ = try await database.save(subscription) }
    func save(record: CKRecord) async throws { _ = try await database.save(record) }
    func deleteRecord(withID id: CKRecord.ID) async throws { _ = try await database.deleteRecord(withID: id) }

    func changedZoneIDs(since token: CKServerChangeToken?) async throws
        -> (zoneIDs: [CKRecordZone.ID], token: CKServerChangeToken?) {
        let changes = try await database.databaseChanges(since: token)
        return (changes.modifications.map(\.zoneID), changes.changeToken)
    }

    func changedRecords(in zoneID: CKRecordZone.ID, since token: CKServerChangeToken?) async throws
        -> (records: [CKRecord], token: CKServerChangeToken?) {
        // Round 14: the zone can hold more changes than one server batch (the cleanup used to be a no-op, so it did); fetch every batch (bounded) and
        // return the token of the LAST one, instead of routing only the oldest batch and advancing past the rest.
        var records: [CKRecord] = []
        var current = token
        var finalToken = token
        for _ in 0..<20 {
            let changes = try await database.recordZoneChanges(inZoneWith: zoneID, since: current)
            records.append(contentsOf: changes.modificationResultsByID.compactMap { _, result -> CKRecord? in
                guard case .success(let modification) = result else { return nil }
                return modification.record
            })
            finalToken = changes.changeToken
            current = changes.changeToken
            if !changes.moreComing { break }
        }
        return (records, finalToken)
    }

    func recordIDs(matching query: CKQuery, in zoneID: CKRecordZone.ID, limit: Int) async throws -> [CKRecord.ID]
    /// Delete records; returns how many individual deletions failed.
    func delete(recordIDs: [CKRecord.ID]) async throws -> Int
}

/// Production backend: the container's private database.
struct CKContainerBackend: CloudKitSignalBackend {
    let container: CKContainer
    private var database: CKDatabase { container.privateCloudDatabase }

    func accountStatus() async throws -> CKAccountStatus { try await container.accountStatus() }
    func save(zone: CKRecordZone) async throws { _ = try await database.save(zone) }
    func save(subscription: CKSubscription) async throws { _ = try await database.save(subscription) }
    func save(record: CKRecord) async throws { _ = try await database.save(record) }
    func deleteRecord(withID id: CKRecord.ID) async throws { _ = try await database.deleteRecord(withID: id) }

    func changedZoneIDs(since token: CKServerChangeToken?) async throws
        -> (zoneIDs: [CKRecordZone.ID], token: CKServerChangeToken?) {
        let changes = try await database.databaseChanges(since: token)
        return (changes.modifications.map(\.zoneID), changes.changeToken)
    }

    func changedRecords(in zoneID: CKRecordZone.ID, since token: CKServerChangeToken?) async throws
        -> (records: [CKRecord], token: CKServerChangeToken?) {
        let changes = try await database.recordZoneChanges(inZoneWith: zoneID, since: token)
        let records: [CKRecord] = changes.modificationResultsByID.compactMap { _, result in
            guard case .success(let modification) = result else { return nil }
            return modification.record
        }
        return (records, changes.changeToken)
    }

    func recordIDs(matching query: CKQuery, in zoneID: CKRecordZone.ID, limit: Int) async throws -> [CKRecord.ID] {
        let (results, _) = try await database.records(matching: query, inZoneWith: zoneID, resultsLimit: limit)
        return results.compactMap { result -> CKRecord.ID? in
            switch result.1 {
            case .success(let record): return record.recordID
            case .failure: return nil
            }
        }
    }

    /// Round 14: the number of FAILED results. `modifyRecords` returns one entry per record, succeeded or failed, so counting the dictionary made the
    /// round 12 cleanup loop believe every page failed and stop after the first 100.
    static func failureCount<S: Sequence>(_ results: S) -> Int where S.Element == Result<Void, Error> {
        results.reduce(0) { n, r in if case .failure = r { return n + 1 } else { return n } }
    }

    func delete(recordIDs: [CKRecord.ID]) async throws -> Int {
        let (_, deleteResults) = try await database.modifyRecords(saving: [], deleting: recordIDs)
        return CKContainerBackend.failureCount(deleteResults.values)
    }
}


@MainActor
class CloudKitSignalService: ObservableObject {
    static let shared = CloudKitSignalService()

    private static let log = Logger(subsystem: "com.blaineam.Ari", category: "CloudKitSignal")

    /// CloudKit container identifier — must match the iCloud entitlement.
    private static let containerIdentifier = "iCloud.Ari"

    /// How this instance gets its container. `.injected` is the test seam;
    /// `.lazyResolve` is production, and it deliberately does NOT resolve until
    /// something actually needs CloudKit.
    private enum ContainerSource {
        case lazyResolve
        case injected(CKContainer?)
        case injectedBackend(CloudKitSignalBackend)
    }
    private let containerSource: ContainerSource
    private var resolvedContainer: CKContainer?
    private var didResolveContainer = false

    /// The CloudKit container. NIL when the container could not be acquired
    /// (missing/unprovisioned iCloud entitlement, no signed-in iCloud account,
    /// simulator). The whole service degrades to a disabled, no-op state in that
    /// case so launch never crashes.
    ///
    /// Resolved lazily on first access, NEVER in `init` — `static let shared`'s
    /// one-time initializer must be incapable of trapping, because a trap there
    /// is an unrecoverable launch crash (build 602, EXC_BREAKPOINT in
    /// `CKContainer.__allocating_init`).
    private var container: CKContainer? {
        if didResolveContainer { return resolvedContainer }
        didResolveContainer = true
        switch containerSource {
        case .injected(let injected):
            resolvedContainer = injected
        case .injectedBackend:
            break
        case .lazyResolve:
            resolvedContainer = Self.acquireContainer()
        }
        if resolvedContainer == nil {
            Self.log.notice("CloudKit container unavailable (no iCloud-container entitlement / unprovisioned / no iCloud account) — CloudKit signals DISABLED, falling back to file polling. App launch unaffected.")
        }
        return resolvedContainer
    }
    /// What every CloudKit call goes through: the injected fake in tests,
    /// otherwise the container's private database. NIL when CloudKit is unavailable.
    private var backend: CloudKitSignalBackend? {
        if case .injectedBackend(let injected) = containerSource { return injected }
        return container.map { CKContainerBackend(container: $0) }
    }
    private let zoneID = CKRecordZone.ID(zoneName: "DispatchSignals", ownerName: CKCurrentUserDefaultName)
    private let signalRecordType = "DispatchSignal"
    private let subscriptionID = "dispatch-signal-changes"

    /// Whether CloudKit is set up and usable. Also gates whether the container
    /// itself was ever acquired — if `container` is nil this can never be true.
    @Published var isAvailable = false

    // MARK: - Callbacks (set by AriApp)

    var onQueueSignal: ((Data?) -> Void)?
    var onApprovalSignal: ((Data?) -> Void)?
    var onCodeSessionSignal: ((String?, Data?) -> Void)?
    /// Live image-generation progress from whichever device is executing.
    /// Pushed rather than written to iCloud Drive: a file rewritten every few
    /// seconds doesn't propagate anywhere near that fast, which made the
    /// dispatching device show a frozen step count.
    var onImageProgressSignal: ((Data?) -> Void)?
    var onHeartbeatSignal: ((Data?) -> Void)?
    /// Live assistant text from the executing device — the actual words, which
    /// previously only ever travelled over iCloud Drive while the metrics beside
    /// them arrived by push. See `AssistantStreamSync`.
    var onAssistantDeltaSignal: ((Data?) -> Void)?
    /// "Your copy of this conversation is stale, read the sync file now."
    /// Payload-free by design — a whole conversation exceeds the record budget
    /// as soon as it has any history.
    var onConversationSyncSignal: ((String?) -> Void)?
    /// Terminal mirror snapshot from an executing device (see TerminalMirrorSync).
    var onTerminalSnapshotSignal: ((Data?) -> Void)?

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

    /// RESILIENT ACQUISITION — never let CloudKit unavailability crash launch.
    ///
    /// CRASH HISTORY: build 567 (Ari-2026-06-13-104249) and again build 602 —
    /// `CKContainer(identifier:)` SIGTRAPs (EXC_BREAKPOINT) when the container
    /// isn't provisioned for the running build. The trap is uncatchable, and it
    /// used to fire inside this type's `static let shared` one-time initializer,
    /// which `AriApp.init()` reached on the launch path: an unrecoverable
    /// crash-on-open.
    ///
    /// So this initializer touches nothing CloudKit-shaped at all. The container
    /// is resolved lazily by the `container` accessor, and only ever from a
    /// post-launch code path.
    private init() {
        self.containerSource = .lazyResolve
    }

    /// Test seam. `container == nil` puts the service in the disabled, no-op
    /// state (every CloudKit path short-circuits, `isAvailable` stays false), so
    /// unit tests can construct the disabled case without a provisioned
    /// container.
    init(container: CKContainer?) {
        self.containerSource = .injected(container)
    }

    /// Test seam for everything past container acquisition: a fake CloudKit.
    init(backend: CloudKitSignalBackend) {
        self.containerSource = .injectedBackend(backend)
    }

    /// Acquire the CloudKit container without ever trapping launch.
    ///
    /// `CKContainer(identifier:)` traps (does NOT throw) when the matching
    /// iCloud-container entitlement is missing or the container is unprovisioned,
    /// so we cannot catch it. Instead we pre-check the embedded entitlements for
    /// the container identifier and only construct the container when it's present.
    private static func acquireContainer() -> CKContainer? {
        // The Simulator never has a provisioned CloudKit container, and the
        // entitlement check below can't see one (no embedded profile), so it
        // would wave the trap through. Bail outright.
        #if targetEnvironment(simulator)
        return nil
        #else
        guard hasICloudContainerEntitlement(containerIdentifier) else {
            return nil
        }
        // The entitlement being present in the FILE is necessary but NOT
        // sufficient — build 602 shipped with `iCloud.Ari` listed and still
        // trapped. An actual iCloud identity is the second half of the gate: no
        // signed-in account means nothing to provision the container against.
        guard FileManager.default.ubiquityIdentityToken != nil else {
            log.notice("No iCloud identity token — skipping CKContainer creation; CloudKit signals disabled.")
            return nil
        }
        return CKContainer(identifier: containerIdentifier)
        #endif
    }

    /// Returns true when the running build carries
    /// `com.apple.developer.icloud-container-identifiers` containing the given
    /// identifier. This is the gate that distinguishes a properly provisioned
    /// build (App Store / matching dev profile) from a Debug device build whose
    /// automatic-signed profile didn't include the CloudKit container — the
    /// latter is exactly the "sometimes crashes on launch" case.
    ///
    /// Detection strategy (all public API, App-Store-safe):
    ///  • DEVICE builds (Debug/dev/ad-hoc) embed `embedded.mobileprovision`,
    ///    whose Entitlements dict lists the provisioned iCloud containers. This
    ///    is exactly the failing case, and we can read it directly — if the
    ///    container id isn't there, we KNOW CKContainer(identifier:) would trap.
    ///  • App Store builds strip the embedded profile (entitlements live in the
    ///    code signature, which has no public read API on iOS). App Store builds
    ///    are always provisioned correctly via the distribution profile and have
    ///    never crashed, so when no embedded profile is present we treat the
    ///    entitlement as present and proceed.
    private static func hasICloudContainerEntitlement(_ identifier: String) -> Bool {
        #if os(macOS)
        // macOS has no `embedded.mobileprovision`, so the profile check below would
        // wave an unsigned / ad-hoc Debug build through and CKContainer would trap.
        // The process's own signed entitlements are readable here.
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(
                  task, "com.apple.developer.icloud-container-identifiers" as CFString, nil)
        else { return false }
        if let array = value as? [String] { return array.contains(identifier) }
        if let single = value as? String { return single == identifier }
        return false
        #else
        return entitlementsAllowContainer(identifier, entitlements: embeddedProvisioningEntitlements())
        #endif
    }

    /// The decision behind `hasICloudContainerEntitlement`, over an already
    /// parsed profile so it can be exercised without a signed build.
    static func entitlementsAllowContainer(_ identifier: String, entitlements: [String: Any]?) -> Bool {
        guard let entitlements else {
            // No embedded profile → App Store / TestFlight distribution build.
            // These are provisioned correctly; allow container creation.
            return true
        }
        guard let containers = entitlements["com.apple.developer.icloud-container-identifiers"] else {
            // Profile present but carries NO iCloud containers — this is the
            // unprovisioned Debug device build that traps. Disable CloudKit.
            return false
        }
        if let array = containers as? [String] {
            return array.contains(identifier)
        }
        if let single = containers as? String {
            return single == identifier
        }
        return false
    }

    /// Parse `embedded.mobileprovision` (present only on device dev/ad-hoc
    /// builds) and return its Entitlements dictionary, or nil when absent
    /// (App Store builds, simulator builds). The profile is a CMS/PKCS7 blob;
    /// we extract the embedded plist between the plist XML markers.
    private static func embeddedProvisioningEntitlements() -> [String: Any]? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return provisioningEntitlements(fromProfile: data)
    }

    /// Pull the Entitlements dictionary out of a provisioning profile's bytes.
    static func provisioningEntitlements(fromProfile data: Data) -> [String: Any]? {
        // Locate the embedded XML plist inside the signed container.
        guard let start = data.range(of: Data("<?xml".utf8))?.lowerBound,
              let end = data.range(of: Data("</plist>".utf8))?.upperBound,
              start < end else {
            return nil
        }
        let plistData = data.subdata(in: start..<end)
        guard let profile = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
              let entitlements = profile["Entitlements"] as? [String: Any] else {
            return nil
        }
        return entitlements
    }

    // MARK: - Setup (call once at app launch)

    func setup() async {
        // If the container could not be acquired (no entitlement / unprovisioned
        // Debug device build), CloudKit signals are disabled. The app runs on
        // file polling. Never crash, never set isAvailable.
        guard let backend else {
            Self.log.notice("setup() skipped — CloudKit container unavailable; using file polling only")
            return
        }

        // Check iCloud availability
        do {
            let status = try await backend.accountStatus()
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
            try await backend.save(zone: zone)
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
            try await backend.save(subscription: subscription)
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
        Task.detached { [backend, zoneID, signalRecordType] in
            let testID = CKRecord.ID(recordName: "setup-test-\(UUID().uuidString)", zoneID: zoneID)
            let testRecord = CKRecord(recordType: signalRecordType, recordID: testID)
            testRecord["signalType"] = "setup-test" as CKRecordValue
            testRecord["sourceDeviceID"] = DeviceIdentification.deviceID as CKRecordValue
            testRecord["timestamp"] = Date() as CKRecordValue
            do {
                try await backend.save(record: testRecord)
                print("☁️ [CloudKitSignal] ✅ Verification: test record saved successfully")
                // Clean up test record
                try? await backend.deleteRecord(withID: testID)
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

    /// Maximum payload size to embed in CloudKit records (90KB, leaving headroom under CKRecord limits).
    /// Publishers check this before encoding so they can choose a smaller
    /// representation rather than having the payload silently dropped here and
    /// falling back to the (much slower) iCloud Drive file.
    /// `nonisolated` so publishers that aren't on the main actor (and tests) can
    /// size their payloads without hopping actors for a constant.
    nonisolated static let maxPayloadSize = 90_000

    func sendSignal(type: String, contextID: String? = nil, payloadJSON: Data? = nil) {
        // isAvailable can only be true when the container was acquired, but guard
        // privateDB explicitly so a nil container is impossible to dereference.
        guard isAvailable, let backend else { return }

        let record = Self.makeSignalRecord(
            type: type, contextID: contextID, payloadJSON: payloadJSON,
            zoneID: zoneID, recordType: signalRecordType,
            sourceDeviceID: DeviceIdentification.deviceID, timestamp: Date()
        )

        // Fire-and-forget — don't block the caller
        let payloadSize = payloadJSON?.count ?? 0
        Task.detached { [backend] in
            do {
                try await backend.save(record: record)
                let payloadNote = payloadSize > 0 ? " payload=\(payloadSize)B" : ""
                print("☁️ [CloudKitSignal] Sent signal: \(type)\(contextID.map { " ctx=\($0.prefix(8))" } ?? "")\(payloadNote)")
            } catch {
                print("☁️ [CloudKitSignal] Failed to send signal: \(error.localizedDescription)")
                // Non-fatal — the file was already written, polling will pick it up
            }
        }
    }

    /// One signal record. Static so the record shape — which every receiver
    /// on every device depends on — can be checked without a container.
    nonisolated static func makeSignalRecord(
        type: String,
        contextID: String?,
        payloadJSON: Data?,
        zoneID: CKRecordZone.ID,
        recordType: String,
        sourceDeviceID: String,
        timestamp: Date
    ) -> CKRecord {
        let recordID = CKRecord.ID(recordName: UUID().uuidString, zoneID: zoneID)
        let record = CKRecord(recordType: recordType, recordID: recordID)
        record["signalType"] = type as CKRecordValue
        record["sourceDeviceID"] = sourceDeviceID as CKRecordValue
        record["timestamp"] = timestamp as CKRecordValue
        if let contextID = contextID {
            record["contextID"] = contextID as CKRecordValue
        }
        // Embed payload data directly in the signal record for instant delivery
        // (receivers don't need to wait for iCloud Drive file sync)
        if let payload = payloadJSON, payload.count < maxPayloadSize,
           let jsonString = String(data: payload, encoding: .utf8) {
            record["payloadJSON"] = jsonString as CKRecordValue
        }
        return record
    }

    // MARK: - Handle Remote Notification (called from app delegate)

    func handleNotification(userInfo: [String: Any]) async {
        guard isAvailable, backend != nil else { return }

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
        guard let backend else { return }

        // Step 1: Fetch database-level changes to find which zones changed
        var changedZoneIDs: [CKRecordZone.ID] = []

        do {
            let changes = try await backend.changedZoneIDs(since: databaseChangeToken)
            changedZoneIDs = changes.zoneIDs

            // Persist the new token
            databaseChangeToken = changes.token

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
        guard let backend else { return }

        do {
            let changes = try await backend.changedRecords(in: zoneID, since: zoneChangeToken)

            // Collect EVERY record, not one per signal type.
            //
            // This used to fold the batch into `Set<String>` of types plus
            // `[signalType: Data]` of payloads, so a push carrying five records
            // of the same type delivered only whichever one happened to be last
            // out of the dictionary. For `codeSession` that silently starved one
            // conversation whenever two were dispatched at once, and it makes any
            // sequenced stream (assistantDelta) lossy by construction.
            //
            // Ordering by timestamp matters for the same reason: CloudKit gives
            // no ordering guarantee within a batch, and the stream consumers
            // resolve races by sequence number, so out-of-order delivery would
            // make them discard good updates as stale.
            let incoming = Self.incomingSignals(from: changes.records, ownDeviceID: DeviceIdentification.deviceID)

            // Persist the new zone token
            zoneChangeToken = changes.token

            route(incoming)

        } catch {
            print("☁️ [CloudKitSignal] Zone changes fetch failed: \(error.localizedDescription)")
            if let ckError = error as? CKError, ckError.code == .changeTokenExpired {
                zoneChangeToken = nil
            }
        }
    }

    /// One signal as received, before routing.
    struct IncomingSignal: Equatable {
        let type: String
        let contextID: String?
        let payload: Data?
        let timestamp: Date
    }

    /// Every record of a fetch, in send order, minus this device's own.
    ///
    /// Static and container-free so the two rules that have each lost signals
    /// in production can be tested directly: one entry PER RECORD (never one
    /// per type), and timestamp order (CloudKit gives none within a batch).
    nonisolated static func incomingSignals(from records: [CKRecord], ownDeviceID: String) -> [IncomingSignal] {
        var incoming: [IncomingSignal] = []
        for record in records {
            guard let signalType = record["signalType"] as? String else { continue }
            // Don't process signals from this device
            guard record["sourceDeviceID"] as? String != ownDeviceID else { continue }

            var payload: Data?
            if let jsonString = record["payloadJSON"] as? String {
                payload = jsonString.data(using: .utf8)
            }
            incoming.append(IncomingSignal(
                type: signalType,
                contextID: record["contextID"] as? String,
                payload: payload,
                timestamp: record["timestamp"] as? Date ?? .distantPast
            ))
        }
        incoming.sort { $0.timestamp < $1.timestamp }
        return incoming
    }

    /// Route every signal to its callback with its own embedded payload.
    /// Signals already routed (type, context, send time): a zone re-fetch (token reset, restored device) re-delivers records for up to an hour,
    /// and an old approval or queue signal must not act twice (round 11).
    private var routedSignalKeys: [String] = []
    private var routedSignalSet: Set<String> = []
    /// An approval older than this is never acted on (the consumers already ignore requests older than five minutes).
    static let approvalSignalMaxAge: TimeInterval = 300

    func route(_ incoming: [IncomingSignal]) {
        for signal in incoming {
            let key = "\(signal.type)|\(signal.contextID ?? "")|\(signal.timestamp.timeIntervalSince1970)|\(signal.payload?.count ?? 0)"
            if routedSignalSet.contains(key) { continue }
            routedSignalSet.insert(key); routedSignalKeys.append(key)
            if routedSignalKeys.count > 500 { routedSignalSet.remove(routedSignalKeys.removeFirst()) }
            if signal.type == "approval", Date().timeIntervalSince(signal.timestamp) > Self.approvalSignalMaxAge { continue }
            let payloadNote = signal.payload.map { " payload=\($0.count)B" } ?? ""
            print("☁️ [CloudKitSignal] Processing signal: \(signal.type)\(payloadNote)")
            switch signal.type {
            case "queue":
                onQueueSignal?(signal.payload)
            case "approval":
                onApprovalSignal?(signal.payload)
            case "codeSession":
                onCodeSessionSignal?(signal.contextID, signal.payload)
            case "imageProgress":
                onImageProgressSignal?(signal.payload)
            case "heartbeat":
                onHeartbeatSignal?(signal.payload)
            case "assistantDelta":
                onAssistantDeltaSignal?(signal.payload)
            case "conversationSync":
                onConversationSyncSignal?(signal.contextID)
            case "terminalSnapshot":
                onTerminalSnapshotSignal?(signal.payload)
            case "setup-test":
                break // liveness probe from setup(); nothing to route
            default:
                print("☁️ [CloudKitSignal] Unknown signal type: \(signal.type)")
            }
        }
    }

    // MARK: - Cleanup Old Signals

    private func cleanupOldSignals() async {
        guard isAvailable, let backend else { return }

        let cutoff = Date().addingTimeInterval(-3600) // 1 hour ago
        let predicate = NSPredicate(format: "timestamp < %@", cutoff as NSDate)
        let query = CKQuery(recordType: signalRecordType, predicate: predicate)

        do {
            // Round 12: one page of 100 an hour could not keep up with a running dispatch (thousands of delta signals an hour), so the zone's
            // backlog grew without bound. Page until a short page comes back, bounded per pass, and stop when a page deletes nothing.
            for _ in 0..<50 {
                let recordIDs = try await backend.recordIDs(matching: query, in: zoneID, limit: 100)
                guard !recordIDs.isEmpty else { return }
                let errorCount = try await backend.delete(recordIDs: recordIDs)
                print("☁️ [CloudKitSignal] Cleaned up \(recordIDs.count - errorCount) old signals")
                if recordIDs.count < 100 || errorCount >= recordIDs.count { return }
            }
        } catch {
            // Non-fatal — old signals will just expire naturally
            print("☁️ [CloudKitSignal] Cleanup failed: \(error.localizedDescription)")
        }
    }
}
