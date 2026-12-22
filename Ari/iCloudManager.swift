//
//  iCloudManager.swift
//  Ari
//
//  Manages iCloud availability detection, fallback to local storage,
//  and migration when iCloud becomes available
//

import Foundation

class iCloudManager {
    static let shared = iCloudManager()

    // Notification posted when iCloud availability changes
    static let iCloudAvailabilityChangedNotification = Notification.Name("iCloudAvailabilityChanged")

    private let ubiquityIdentityKey = "iCloudUbiquityIdentityToken"
    /// Whether an iCloud account was signed in the last time we looked.
    private var lastKnownAvailability = false

    /// Test seams. Nil in the app; a test instance (see `init(isSignedIn:...)`)
    /// answers the three questions iCloud normally answers — is an account
    /// signed in, where is the ubiquity container, where is local Documents —
    /// from a temp directory instead.
    private var signedInProvider: (() -> Bool)?
    private var localDocumentsOverride: URL?
    /// The iCloud key-value store the passphrase migration copies into. The real
    /// one in the app; a test passes an in-memory store so nothing ever reaches
    /// the account's actual key-value data.
    private var keyValueStore: UbiquitousKeyValueStoring = NSUbiquitousKeyValueStore.default

    // Cached iCloud container URL to avoid blocking main thread
    // This is set asynchronously during init
    private var cachedICloudContainerURL: URL?
    private var iCloudURLResolved = false
    private let urlResolutionQueue = DispatchQueue(label: "com.ari.iCloudURLResolution")

    /// Test seam: a manager with no singleton wiring (no account observer, no
    /// background container lookup) whose iCloud account, ubiquity container
    /// and local Documents folder are supplied by the test.
    init(isSignedIn: @escaping () -> Bool, containerURL: URL?, localDocuments: URL,
         keyValueStore: UbiquitousKeyValueStoring = NSUbiquitousKeyValueStore.default) {
        self.keyValueStore = keyValueStore
        signedInProvider = isSignedIn
        localDocumentsOverride = localDocuments
        cachedICloudContainerURL = containerURL
        iCloudURLResolved = true
        lastKnownAvailability = isSignedIn()
    }

    private init() {
        // Store initial iCloud identity token (this is fast and non-blocking)
        lastKnownAvailability = FileManager.default.ubiquityIdentityToken != nil

        // Listen for iCloud account changes
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(ubiquityIdentityDidChange),
            name: NSNotification.Name.NSUbiquityIdentityDidChange,
            object: nil
        )

        print("☁️ iCloudManager initialized. iCloud available: \(isICloudAvailable)")

        // Resolve iCloud container URL in background to avoid blocking main thread
        // FileManager.url(forUbiquityContainerIdentifier:) can hang indefinitely
        urlResolutionQueue.async { [weak self] in
            let containerURL = FileManager.default.url(forUbiquityContainerIdentifier: "iCloud.Ari")
            DispatchQueue.main.async {
                self?.cachedICloudContainerURL = containerURL?.appendingPathComponent("Documents")
                self?.iCloudURLResolved = true
                if let url = self?.cachedICloudContainerURL {
                    print("☁️ iCloud container URL resolved: \(url.path)")
                    // Ensure the directory exists
                    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                    // Notify that iCloud is now ready - ChatModel can reload from iCloud
                    NotificationCenter.default.post(name: iCloudManager.iCloudURLResolvedNotification, object: nil)
                } else {
                    print("☁️ iCloud container URL not available (using local storage)")
                }
            }
        }
    }

    /// True while iCloud is signed in but the container has not been resolved.
    ///
    /// In that window `getDocumentsDirectory()` answers with the LOCAL
    /// Documents folder, so anything written then lands where no other device
    /// will ever see it. Writers that matter wait this out.
    var isStillResolving: Bool {
        documentsDirectoryOverride == nil && isICloudAvailable && !iCloudURLResolved
    }

    // Notification posted when iCloud URL is resolved (for initial load)
    static let iCloudURLResolvedNotification = Notification.Name("iCloudURLResolved")

    /// Checks if iCloud is currently available
    var isICloudAvailable: Bool {
        if let signedInProvider { return signedInProvider() }
        return FileManager.default.ubiquityIdentityToken != nil
    }

    /// Gets the iCloud container URL for documents, or nil if iCloud is unavailable
    /// This uses the cached URL to avoid blocking the main thread
    func getICloudContainerURL() -> URL? {
        guard isICloudAvailable else { return nil }

        // Return cached URL if available (non-blocking)
        // If not resolved yet, return nil to use local storage temporarily
        // The URL will be resolved in the background and used on next access
        if iCloudURLResolved {
            return cachedICloudContainerURL
        }

        // URL not yet resolved - use local storage for now
        // This prevents blocking the main thread on first access
        print("☁️ iCloud URL not yet resolved, using local storage temporarily")
        return nil
    }

    /// Test seam: when set, `getDocumentsDirectory()` answers with this
    /// directory, so the conversation store can be exercised against a temp
    /// folder standing in for the iCloud container. Always nil in the app.
    var documentsDirectoryOverride: URL?
    /// Test seam: treat `documentsDirectoryOverride` as the iCloud container,
    /// so the rules for a folder other devices share apply to it.
    var overrideStandsInForICloud = false

    /// Whether `url` lies in the folder other devices share. False for the
    /// local Documents folder, including while iCloud is still resolving.
    func isInICloud(_ url: URL) -> Bool {
        let root: URL?
        if let documentsDirectoryOverride {
            root = overrideStandsInForICloud ? documentsDirectoryOverride : nil
        } else {
            root = getICloudContainerURL()
        }
        guard let root else { return false }
        return url.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/")
    }

    /// Gets the appropriate documents directory (iCloud if available, local otherwise)
    func getDocumentsDirectory() -> URL {
        if let documentsDirectoryOverride { return documentsDirectoryOverride }
        if let iCloudURL = getICloudContainerURL() {
            // print("☁️ Using iCloud Documents directory")
            return iCloudURL
        } else {
            // print("📱 Using local Documents directory (iCloud not available)")
            return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        }
    }

    /// Gets the local documents directory (always returns local, never iCloud)
    func getLocalDocumentsDirectory() -> URL {
        if let localDocumentsOverride { return localDocumentsOverride }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    }

    @objc func ubiquityIdentityDidChange(notification: Notification) {
        // Check if iCloud status actually changed
        let wasAvailable = lastKnownAvailability
        let isNowAvailable = isICloudAvailable

        if wasAvailable != isNowAvailable {
            print("☁️ iCloud availability changed: \(wasAvailable) -> \(isNowAvailable)")
            lastKnownAvailability = isNowAvailable

            // Notify observers
            NotificationCenter.default.post(name: iCloudManager.iCloudAvailabilityChangedNotification, object: self)

            // If iCloud just became available, trigger migration
            if isNowAvailable {
                print("☁️ iCloud became available - triggering migration")
                Task {
                    await migrateToiCloud()
                }
            }
        }
    }

    // MARK: - Migration

    /// Migrates data from local storage to iCloud when it becomes available
    func migrateToiCloud() async {
        guard isICloudAvailable else {
            print("⚠️ Cannot migrate: iCloud not available")
            return
        }

        print("🔄 Starting migration from local to iCloud...")

        // Migrate conversations
        await migrateConversations()

        // Migrate private conversations
        await migratePrivateConversations()

        // Migrate passphrases
        await migratePassphrases()

        // Migrate image files
        await migrateImageFiles()

        print("✅ Migration to iCloud completed")
    }

    private func migrateConversations() async {
        // Check if per-file storage exists locally — if so, copy the conversations directory
        let localConversationsDir = getLocalDocumentsDirectory().appendingPathComponent("conversations")
        if FileManager.default.fileExists(atPath: localConversationsDir.appendingPathComponent("index.json").path),
           let iCloudDir = getICloudContainerURL()?.appendingPathComponent("conversations") {
            // Per-file migration: copy entire conversations directory to iCloud
            if !FileManager.default.fileExists(atPath: iCloudDir.path) {
                do {
                    try FileManager.default.copyItem(at: localConversationsDir, to: iCloudDir)
                    print("✅ Migrated per-file conversations directory to iCloud")
                } catch {
                    print("❌ Error migrating per-file conversations to iCloud: \(error)")
                }
            }
            return
        }

        // Legacy migration path
        let localURL = getLocalDocumentsDirectory().appendingPathComponent("conversations.json")
        guard let iCloudURL = getICloudContainerURL()?.appendingPathComponent("conversations.json") else {
            return
        }

        guard FileManager.default.fileExists(atPath: localURL.path) else {
            print("📝 No local conversations to migrate")
            return
        }

        do {
            // Load local conversations
            guard let localData = try? Data(contentsOf: localURL),
                  let localConversations = try? JSONDecoder().decode([Conversation].self, from: localData) else {
                print("⚠️ Failed to load local conversations")
                return
            }

            print("📝 Found \(localConversations.count) local conversations to migrate")

            // Load existing iCloud conversations (if any)
            var iCloudConversations: [Conversation] = []
            if FileManager.default.fileExists(atPath: iCloudURL.path),
               let iCloudData = try? Data(contentsOf: iCloudURL),
               let existingConversations = try? JSONDecoder().decode([Conversation].self, from: iCloudData) {
                iCloudConversations = existingConversations
                print("📝 Found \(iCloudConversations.count) existing iCloud conversations")
            }

            // Merge conversations (avoiding duplicates by ID)
            var mergedConversations: [UUID: Conversation] = [:]

            // Add iCloud conversations first
            for convo in iCloudConversations {
                mergedConversations[convo.id] = convo
            }

            // Add local conversations, preferring newer versions
            for localConvo in localConversations {
                if let existingConvo = mergedConversations[localConvo.id] {
                    // Keep the version with the most recent modification date
                    if localConvo.lastModified > existingConvo.lastModified {
                        mergedConversations[localConvo.id] = localConvo
                    }
                } else {
                    mergedConversations[localConvo.id] = localConvo
                }
            }

            let finalConversations = Array(mergedConversations.values)
            print("📝 Merged into \(finalConversations.count) conversations")

            // Save merged conversations to iCloud
            let jsonData = try JSONEncoder().encode(finalConversations)

            // Ensure directory exists
            let directory = iCloudURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            try jsonData.write(to: iCloudURL, options: [.atomic, .completeFileProtection])
            print("✅ Migrated conversations to iCloud")

        } catch {
            print("❌ Error migrating conversations: \(error)")
        }
    }

    private func migratePrivateConversations() async {
        // If per-file storage is in use, private conversations are already in the conversations/ directory
        let localConversationsDir = getLocalDocumentsDirectory().appendingPathComponent("conversations")
        if FileManager.default.fileExists(atPath: localConversationsDir.appendingPathComponent("index.json").path) {
            // Already handled by migrateConversations()
            return
        }

        // Legacy migration path
        let localURL = getLocalDocumentsDirectory().appendingPathComponent("private_conversations.encrypted")
        guard let iCloudURL = getICloudContainerURL()?.appendingPathComponent("private_conversations.encrypted") else {
            return
        }

        guard FileManager.default.fileExists(atPath: localURL.path) else {
            print("🔒 No local private conversations to migrate")
            return
        }

        do {
            // Load local encrypted conversations
            let localEncryptedData = try Data(contentsOf: localURL)
            let localDecryptedData = try EncryptionManager.shared.decrypt(localEncryptedData)
            let localConversations = try JSONDecoder().decode([Conversation].self, from: localDecryptedData)

            print("🔒 Found \(localConversations.count) local private conversations to migrate")

            // Load existing iCloud private conversations (if any)
            var iCloudConversations: [Conversation] = []
            if FileManager.default.fileExists(atPath: iCloudURL.path) {
                do {
                    let iCloudEncryptedData = try Data(contentsOf: iCloudURL)
                    let iCloudDecryptedData = try EncryptionManager.shared.decrypt(iCloudEncryptedData)
                    iCloudConversations = try JSONDecoder().decode([Conversation].self, from: iCloudDecryptedData)
                    print("🔒 Found \(iCloudConversations.count) existing iCloud private conversations")
                } catch {
                    print("⚠️ Error loading existing iCloud private conversations: \(error)")
                }
            }

            // Merge conversations
            var mergedConversations: [UUID: Conversation] = [:]

            for convo in iCloudConversations {
                mergedConversations[convo.id] = convo
            }

            for localConvo in localConversations {
                if let existingConvo = mergedConversations[localConvo.id] {
                    if localConvo.lastModified > existingConvo.lastModified {
                        mergedConversations[localConvo.id] = localConvo
                    }
                } else {
                    mergedConversations[localConvo.id] = localConvo
                }
            }

            let finalConversations = Array(mergedConversations.values)
            print("🔒 Merged into \(finalConversations.count) private conversations")

            // Encrypt and save to iCloud
            let jsonData = try JSONEncoder().encode(finalConversations)
            let encryptedData = try EncryptionManager.shared.encrypt(jsonData)

            // Ensure directory exists
            let directory = iCloudURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            try encryptedData.write(to: iCloudURL, options: [.atomic, .completeFileProtection])
            print("✅ Migrated private conversations to iCloud")

        } catch {
            print("❌ Error migrating private conversations: \(error)")
        }
    }

    private func migratePassphrases() async {
        guard isICloudAvailable else { return }

        // Migrate from UserDefaults to iCloud KVP
        let localPassphrase = UserDefaults.standard.string(forKey: "encryptionPassphrase_local")
        let localHistory = UserDefaults.standard.data(forKey: "passphraseHistory_local")

        let kvStore = keyValueStore
        let iCloudPassphrase = kvStore.string(forKey: "encryptionPassphrase")

        // Only migrate if we have local data and no iCloud data
        if localPassphrase != nil && iCloudPassphrase == nil {
            print("🔑 Migrating passphrase from UserDefaults to iCloud KVP")

            if let passphrase = localPassphrase {
                kvStore.set(passphrase, forKey: "encryptionPassphrase")
            }

            if let history = localHistory {
                kvStore.set(history, forKey: "passphraseHistory")
            }

            kvStore.synchronize()
            print("✅ Migrated passphrases to iCloud KVP")
        }
    }

    private func migrateImageFiles() async {
        guard let iCloudURL = getICloudContainerURL() else { return }
        let localURL = getLocalDocumentsDirectory()

        let imageDirectories = [
            "GeneratedImages",
            "UserImages",
            "AttachedDocuments",
            "PrivateGeneratedImages",
            "PrivateUserImages"
        ]

        for directory in imageDirectories {
            let localDir = localURL.appendingPathComponent(directory)
            let iCloudDir = iCloudURL.appendingPathComponent(directory)

            guard FileManager.default.fileExists(atPath: localDir.path) else {
                continue
            }

            do {
                // Get all files in local directory
                let files = try FileManager.default.contentsOfDirectory(at: localDir, includingPropertiesForKeys: nil)

                if files.isEmpty {
                    continue
                }

                print("🖼️ Migrating \(files.count) files from \(directory)")

                // Create iCloud directory if needed
                try FileManager.default.createDirectory(at: iCloudDir, withIntermediateDirectories: true)

                // Copy each file
                for file in files {
                    let destinationURL = iCloudDir.appendingPathComponent(file.lastPathComponent)

                    // Skip if file already exists in iCloud
                    if FileManager.default.fileExists(atPath: destinationURL.path) {
                        continue
                    }

                    try FileManager.default.copyItem(at: file, to: destinationURL)
                }

                print("✅ Migrated \(directory) to iCloud")

            } catch {
                print("⚠️ Error migrating \(directory): \(error)")
            }
        }
    }
}

/// The slice of `NSUbiquitousKeyValueStore` the passphrase migration uses.
protocol UbiquitousKeyValueStoring: AnyObject {
    func string(forKey key: String) -> String?
    func data(forKey key: String) -> Data?
    func set(_ value: Any?, forKey key: String)
    @discardableResult func synchronize() -> Bool
}

extension NSUbiquitousKeyValueStore: UbiquitousKeyValueStoring {}
