//
//  PassphraseManagementView.swift
//  Ari
//
//  UI for managing encryption passphrases
//

import SwiftUI
import CryptoKit

struct PassphraseManagementView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var currentPassphrase: String = ""
    @State private var newPassphrase: String = ""
    @State private var showCopiedAlert = false
    @State private var showChangePassphraseAlert = false
    @State private var passphraseHistory: [PassphraseManager.PassphraseEntry] = []
    @State private var isLoading = true
    @State private var showManualEntry = false
    @State private var showAutomaticGeneration = false
    @State private var isMigrating = false
    @State private var migrationProgress: String = ""
    @State private var showRestoreAlert = false
    @State private var passphraseToRestore: PassphraseManager.PassphraseEntry?
    @State private var isUnlocked = false
    /// The device's own lock. A test passes its answer in.
    var authenticate: @MainActor () async -> Bool = { await BiometricAuthManager.shared.authenticateIfPossible() }

    var body: some View {
        NavigationStack {
            if isUnlocked { management } else { lockedView }
        }
        .task { await unlock() }
    }

    private var lockedView: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.fill")
                .font(.largeTitle)
                .foregroundColor(.secondary)
            Button("Unlock") { Task { await unlock() } }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("PassphraseUnlock")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Encryption Passphrase")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") { dismiss() }
            }
        }
    }

    private func unlock() async {
        guard !isUnlocked else { return }
        isUnlocked = await authenticate()
    }

    private var management: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                // Current Passphrase Section
                currentPassphraseSection

                Divider()

                // Manual Passphrase Entry
                manualPassphraseSection

                Divider()

                // Passphrase History
                passphraseHistorySection
            }
            .padding()
        }
        .navigationTitle("Encryption Passphrase")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") {
                    dismiss()
                }
            }
        }
        .alert("Passphrase Copied", isPresented: $showCopiedAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("The passphrase has been copied to your clipboard. Store it in a secure location.")
        }
        .alert("Change Passphrase?", isPresented: $showChangePassphraseAlert) {
            Button("Cancel", role: .cancel) { }
            Button("Change", role: .destructive) {
                changePassphrase()
            }
        } message: {
            Text("Changing the passphrase will re-encrypt all private conversations. This may take a moment. Continue?")
        }
        .alert("Restore Passphrase?", isPresented: $showRestoreAlert) {
            Button("Cancel", role: .cancel) { }
            Button("Restore", role: .destructive) {
                if let entry = passphraseToRestore {
                    restorePassphrase(entry)
                }
            }
        } message: {
            Text("This will restore a previous passphrase and re-encrypt all conversations. Continue?")
        }
        .overlay {
            if isMigrating {
                ZStack {
                    Color.black.opacity(0.4)
                        .ignoresSafeArea()

                    VStack(spacing: 16) {
                        ProgressView()
                            .scaleEffect(1.5)
                        Text(migrationProgress)
                            .foregroundColor(.white)
                            .padding()
                            .background(Color.black.opacity(0.7))
                            .cornerRadius(8)
                    }
                }
            }
        }
        .task {
            loadPassphraseData()
        }
    }

    // MARK: - Current Passphrase Section

    private var currentPassphraseSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Current Passphrase")
                .font(.headline)

            if isLoading {
                ProgressView()
            } else {
                HStack {
                    Text(currentPassphrase.isEmpty ? "Not set" : maskPassphrase(currentPassphrase))
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if !currentPassphrase.isEmpty {
                        Button(action: copyToClipboard) {
                            Label("Copy", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding()
                .background(Color.secondary.opacity(0.1))
                .cornerRadius(8)

                Text("This passphrase is used to encrypt all private conversations and images. Keep it safe and never share it.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: - Manual Passphrase Section

    private var manualPassphraseSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Change Passphrase")
                .font(.headline)

            Text("You can set a custom passphrase or generate a new one automatically.")
                .font(.caption)
                .foregroundColor(.secondary)

            VStack(spacing: 12) {
                // Automatic Generation
                Button(action: {
                    generateNewPassphrase()
                }) {
                    Label("Generate New Passphrase", systemImage: "key.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                // Manual Entry
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Enter custom passphrase", text: $newPassphrase)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))

                    Button(action: {
                        if !newPassphrase.isEmpty {
                            showChangePassphraseAlert = true
                        }
                    }) {
                        Label("Set Custom Passphrase", systemImage: "lock.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(newPassphrase.isEmpty)
                }
            }

            Text("⚠️ Warning: Changing the passphrase will re-encrypt all private conversations. Make sure to back up your current passphrase before changing it.")
                .font(.caption)
                .foregroundColor(.orange)
                .padding(8)
                .background(Color.orange.opacity(0.1))
                .cornerRadius(6)
        }
    }

    // MARK: - Passphrase History Section

    private var passphraseHistorySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Passphrase History")
                .font(.headline)

            Text("Previous passphrases are kept to decrypt old conversations. Only the active passphrase is used for new encryptions.")
                .font(.caption)
                .foregroundColor(.secondary)

            if passphraseHistory.isEmpty {
                Text("No history available")
                    .foregroundColor(.secondary)
                    .italic()
            } else {
                VStack(spacing: 8) {
                    ForEach(passphraseHistory.indices, id: \.self) { index in
                        let entry = passphraseHistory[index]
                        HStack {
                            VStack(alignment: .leading) {
                                Text(maskPassphrase(entry.passphraseBase64))
                                    .font(.system(.caption, design: .monospaced))
                                Text("Last used: \(entry.displayDate)")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }

                            Spacer()

                            if entry.isActive {
                                Text("Active")
                                    .font(.caption)
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.green)
                                    .cornerRadius(4)
                            } else {
                                Button(action: {
                                    passphraseToRestore = entry
                                    showRestoreAlert = true
                                }) {
                                    Text("Restore")
                                        .font(.caption)
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(Color.blue)
                                        .cornerRadius(4)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(8)
                        .background(entry.isActive ? Color.green.opacity(0.1) : Color.secondary.opacity(0.05))
                        .cornerRadius(6)
                    }
                }
            }
        }
    }

    // MARK: - Actions

    private func loadPassphraseData() {
        isLoading = true
        currentPassphrase = PassphraseManager.shared.getCurrentPassphraseString() ?? ""
        passphraseHistory = PassphraseManager.shared.getPassphraseHistory()
        isLoading = false
    }

    private func maskPassphrase(_ passphrase: String) -> String {
        guard passphrase.count > 16 else {
            return String(repeating: "•", count: passphrase.count)
        }
        let prefix = passphrase.prefix(8)
        let suffix = passphrase.suffix(8)
        return "\(prefix)...\(suffix)"
    }

    private func copyToClipboard() {
        #if os(iOS)
        // Use expiring pasteboard item — auto-clears after 60 seconds
        UIPasteboard.general.setItems(
            [[UIPasteboard.typeAutomatic: currentPassphrase]],
            options: [.expirationDate: Date().addingTimeInterval(60)]
        )
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(currentPassphrase, forType: .string)
        // Asks clipboard managers not to keep or show it.
        NSPasteboard.general.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        // Auto-clear clipboard after 60 seconds (macOS has no native expiration API)
        let changeCount = NSPasteboard.general.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
            if NSPasteboard.general.changeCount == changeCount {
                NSPasteboard.general.clearContents()
            }
        }
        #endif
        showCopiedAlert = true
    }

    private func generateNewPassphrase() {
        let newKey = SymmetricKey(size: .bits256)
        let keyData = newKey.withUnsafeBytes { Data($0) }
        newPassphrase = keyData.base64EncodedString()
        showChangePassphraseAlert = true
    }

    private func changePassphrase() {
        guard !newPassphrase.isEmpty else { return }

        isMigrating = true
        migrationProgress = "Creating new passphrase..."

        Task {
            // Create new passphrase
            let newKey: SymmetricKey
            if let customKey = PassphraseManager.shared.createPassphraseFromString(newPassphrase) {
                newKey = customKey
            } else {
                // Use as base64 directly
                guard let keyData = Data(base64Encoded: newPassphrase) else {
                    await MainActor.run {
                        isMigrating = false
                    }
                    return
                }
                newKey = SymmetricKey(data: keyData)
            }

            // Migrate conversations
            migrationProgress = "Migrating private conversations..."
            let success = await EncryptionMigrationHelper.migrateConversationsToNewPassphrase(newPassphrase: newKey)

            await MainActor.run {
                isMigrating = false

                if success {
                    // Update UI
                    loadPassphraseData()
                    newPassphrase = ""
                }
            }
        }
    }

    private func restorePassphrase(_ entry: PassphraseManager.PassphraseEntry) {
        isMigrating = true
        migrationProgress = "Restoring passphrase..."

        Task {
            // Decode the passphrase
            guard let keyData = Data(base64Encoded: entry.passphraseBase64) else {
                await MainActor.run {
                    isMigrating = false
                }
                return
            }

            let restoredKey = SymmetricKey(data: keyData)

            // Migrate conversations to restored passphrase
            migrationProgress = "Migrating private conversations..."
            let success = await EncryptionMigrationHelper.migrateConversationsToNewPassphrase(newPassphrase: restoredKey)

            await MainActor.run {
                isMigrating = false

                if success {
                    // Update UI
                    loadPassphraseData()
                }
            }
        }
    }
}

// MARK: - Encryption Migration Helper

class EncryptionMigrationHelper {
    /// Migrates all encrypted conversations to a new passphrase
    static func migrateConversationsToNewPassphrase(newPassphrase: SymmetricKey) async -> Bool {
        let cloudURL = Storage.getURL(for: .cloud)
        let privateConversationsURL = cloudURL.appendingPathComponent("private_conversations.encrypted")

        // Check if file exists
        guard FileManager.default.fileExists(atPath: privateConversationsURL.path) else {
            // No conversations to migrate, just set new passphrase
            await MainActor.run {
                PassphraseManager.shared.setPassphrase(newPassphrase)
            }
            return true
        }

        do {
            // Load encrypted data
            let encryptedData = try Data(contentsOf: privateConversationsURL)

            // Try to decrypt with passphrase history
            guard let (decryptedData, oldKey) = PassphraseManager.shared.decryptWithHistory(data: encryptedData) else {
                print("❌ Failed to decrypt private conversations with any passphrase")
                return false
            }

            // Parse conversations
            let conversations = try JSONDecoder().decode([Conversation].self, from: decryptedData)
            print("✅ Decrypted \(conversations.count) conversations")

            // Set new passphrase
            await MainActor.run {
                PassphraseManager.shared.setPassphrase(newPassphrase)
            }

            // Re-encrypt with new passphrase
            let reEncodedData = try JSONEncoder().encode(conversations)
            let newEncryptedData = try EncryptionManager.shared.encrypt(reEncodedData)

            // Save
            try FileManager.default.createDirectory(
                at: privateConversationsURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try newEncryptedData.write(to: privateConversationsURL, options: [.atomic, .completeFileProtection])

            print("✅ Successfully migrated conversations to new passphrase")

            // Migrate images and documents
            await migrateImages(oldKey: oldKey, newKey: newPassphrase)
            await migrateDocuments(oldKey: oldKey, newKey: newPassphrase)

            return true
        } catch {
            print("❌ Migration error: \(error)")
            return false
        }
    }

    /// Migrates encrypted images to new passphrase
    private static func migrateImages(oldKey: SymmetricKey, newKey: SymmetricKey) async {
        let cloudURL = Storage.getURL(for: .cloud)

        // Migrate user images
        let privateUserImagesURL = cloudURL.appendingPathComponent("PrivateUserImages")
        await migrateImagesInDirectory(at: privateUserImagesURL, oldKey: oldKey, newKey: newKey)

        // Migrate generated images
        let privateGeneratedImagesURL = cloudURL.appendingPathComponent("PrivateGeneratedImages")
        await migrateImagesInDirectory(at: privateGeneratedImagesURL, oldKey: oldKey, newKey: newKey)
    }

    private static func migrateImagesInDirectory(at directoryURL: URL, oldKey: SymmetricKey, newKey: SymmetricKey) async {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil
        ) else {
            return
        }

        for fileURL in files {
            do {
                // Read encrypted data
                let encryptedData = try Data(contentsOf: fileURL)

                // Decrypt with old key
                let sealedBox = try AES.GCM.SealedBox(combined: encryptedData)
                let decryptedData = try AES.GCM.open(sealedBox, using: oldKey)

                // Re-encrypt with new key
                let newSealedBox = try AES.GCM.seal(decryptedData, using: newKey)
                guard let newEncryptedData = newSealedBox.combined else { continue }

                // Write back
                try newEncryptedData.write(to: fileURL, options: [.atomic, .completeFileProtection])

                print("✅ Migrated image: \(fileURL.lastPathComponent)")
            } catch {
                print("⚠️ Failed to migrate image \(fileURL.lastPathComponent): \(error)")
            }
        }
    }

    /// Migrates encrypted documents to new passphrase
    private static func migrateDocuments(oldKey: SymmetricKey, newKey: SymmetricKey) async {
        let cloudURL = Storage.getURL(for: .cloud)
        let privateDocumentsURL = cloudURL.appendingPathComponent("PrivateAttachedDocuments")
        await migrateImagesInDirectory(at: privateDocumentsURL, oldKey: oldKey, newKey: newKey)
    }
}
