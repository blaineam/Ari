//
//  AriHelpersRegistry.swift
//  Ari
//
//  Device discovery and heartbeat system via iCloud Documents.
//  Each device writes its OWN heartbeat file (AriHelper_<deviceID>.json)
//  to avoid read-modify-write race conditions on a shared file.
//

import Foundation
import Combine

@MainActor
class AriHelpersRegistry: ObservableObject {
    static let shared = AriHelpersRegistry()

    @Published var registeredDevices: [DeviceInfo] = []
    @Published var isRunning = false

    private let heartbeatPrefix = "AriHelper_"
    private let heartbeatExtension = ".json"
    private var heartbeatTimer: Timer?
    private var refreshTimer: Timer?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private init() {
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    // MARK: - Lifecycle

    func start() {
        guard !isRunning else { return }
        isRunning = true

        // Migrate from old shared AriHelpers.json if it exists
        Task { await migrateFromSharedRegistry() }

        // Send initial heartbeat
        Task { await sendHeartbeat() }

        // Heartbeat every 30 seconds
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.sendHeartbeat()
            }
        }

        // Refresh registry every 5 seconds
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.refreshRegistry()
            }
        }

        print("📡 AriHelpersRegistry started (per-device heartbeat files)")
    }

    func stop() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        refreshTimer?.invalidate()
        refreshTimer = nil
        isRunning = false
        print("📡 AriHelpersRegistry stopped")
    }

    // MARK: - Per-Device File I/O

    /// Directory where heartbeat files are stored
    private func heartbeatDirectory() -> URL? {
        guard let containerURL = iCloudManager.shared.getICloudContainerURL() else {
            return nil
        }
        let dir = containerURL.appendingPathComponent("AriHelpers")
        // Create directory if needed
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    /// URL for a specific device's heartbeat file
    private func heartbeatURL(for deviceID: String) -> URL? {
        heartbeatDirectory()?.appendingPathComponent("\(heartbeatPrefix)\(deviceID)\(heartbeatExtension)")
    }

    /// Read a single device's heartbeat file
    private func loadDeviceInfo(from url: URL) -> DeviceInfo? {
        ensureDownloaded(url)
        do {
            let data = try Data(contentsOf: url)
            return try decoder.decode(DeviceInfo.self, from: data)
        } catch {
            return nil
        }
    }

    /// Read all device heartbeat files from the directory
    private func loadAllDevices() -> [DeviceInfo] {
        guard let dir = heartbeatDirectory() else { return [] }

        // Trigger download of the directory contents
        ensureDownloaded(dir)

        var devices: [DeviceInfo] = []
        do {
            let files = try FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.ubiquitousItemDownloadingStatusKey],
                options: .skipsHiddenFiles
            )

            for file in files where file.lastPathComponent.hasPrefix(heartbeatPrefix)
                                  && file.pathExtension == "json" {
                ensureDownloaded(file)
                if let device = loadDeviceInfo(from: file) {
                    devices.append(device)
                }
            }
        } catch {
            // Directory might not exist yet on this device
        }

        return devices
    }

    /// Trigger iCloud download if the file/directory is a cloud-only stub
    private func ensureDownloaded(_ url: URL) {
        do {
            let resourceValues = try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .isUbiquitousItemKey])
            if resourceValues.isUbiquitousItem == true {
                let status = resourceValues.ubiquitousItemDownloadingStatus
                if status != .current {
                    try FileManager.default.startDownloadingUbiquitousItem(at: url)
                }
            }
        } catch {
            // Not an iCloud file or already downloaded — fine
        }
    }

    // MARK: - Heartbeat

    private func sendHeartbeat() async {
        guard let url = heartbeatURL(for: DeviceIdentification.deviceID) else { return }

        // Gather available local models for broadcasting
        let localModels = DeviceIdentification.getAvailableLocalModels()

        // Detect which cloud providers have API keys configured (broadcast availability, not keys)
        var cloudProviders: [String] = []
        if let key = KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey), !key.isEmpty { cloudProviders.append(ModelProvider.openai.rawValue) }
        if let key = KeychainManager.shared.getString(forKey: KeychainManager.grokAPIKey), !key.isEmpty { cloudProviders.append(ModelProvider.grok.rawValue) }
        if let key = KeychainManager.shared.getString(forKey: KeychainManager.anthropicAPIKey), !key.isEmpty { cloudProviders.append(ModelProvider.anthropic.rawValue) }
        if let key = KeychainManager.shared.getString(forKey: KeychainManager.geminiAPIKey), !key.isEmpty { cloudProviders.append(ModelProvider.gemini.rawValue) }

        // Fetch available Ollama models if server is configured
        var ollamaModels: [String]? = nil
        let ollamaURL = UserDefaults.standard.string(forKey: "Ollama_Base_URL") ?? "http://localhost:11434"
        if !ollamaURL.isEmpty {
            let client = CloudModelClient()
            let models = await client.fetchOllamaModels(baseURL: ollamaURL)
            if !models.isEmpty {
                ollamaModels = models
            }
        }

        // Fetch available Draw Things models if server is configured
        var drawThingsModels: [String]? = nil
        let drawThingsURL = UserDefaults.standard.string(forKey: "DrawThings_Server_URL") ?? ""
        if !drawThingsURL.isEmpty {
            let client = CloudModelClient()
            let models = await client.fetchDrawThingsModels()
            if !models.isEmpty {
                // Store raw model keys for dispatch; keys are already cleaned by gRPC client
                drawThingsModels = Array(models.keys).sorted()
            }
        }

        let currentDevice = DeviceIdentification.currentDeviceInfo(
            canExecuteCode: DeviceIdentification.platform == .macOS,
            availableLocalModels: localModels.isEmpty ? nil : localModels,
            availableCloudProviders: cloudProviders.isEmpty ? nil : cloudProviders,
            availableOllamaModels: ollamaModels,
            availableDrawThingsModels: drawThingsModels
        )

        // Write ONLY this device's info — no reading/modifying shared state
        do {
            let data = try encoder.encode(currentDevice)
            try data.write(to: url, options: .atomic)
        } catch {
            print("❌ Failed to save heartbeat: \(error)")
        }
    }

    // MARK: - Refresh

    private func refreshRegistry() async {
        let allDevices = loadAllDevices()

        // Filter: exclude current device, exclude stale devices (offline > 5 minutes)
        let currentID = DeviceIdentification.deviceID
        let newDevices = allDevices.filter { $0.id != currentID && $0.isOnline }

        // Only update @Published if values actually changed to avoid unnecessary SwiftUI re-renders
        // (which would dismiss any open Menu/popover)
        if newDevices != registeredDevices {
            registeredDevices = newDevices
        }

        // Cleanup stale heartbeat files (offline > 1 hour) — only for non-current devices
        await cleanupStaleHeartbeats(allDevices: allDevices)
    }

    /// Remove heartbeat files for devices that have been offline for over 1 hour
    private func cleanupStaleHeartbeats(allDevices: [DeviceInfo]) async {
        let currentID = DeviceIdentification.deviceID
        for device in allDevices {
            guard device.id != currentID else { continue }
            // Only clean up very stale devices (1 hour)
            if Date().timeIntervalSince(device.lastHeartbeat) > 3600 {
                if let url = heartbeatURL(for: device.id) {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    // MARK: - Migration

    /// Migrate from old shared AriHelpers.json to per-device files
    private func migrateFromSharedRegistry() async {
        guard let containerURL = iCloudManager.shared.getICloudContainerURL() else { return }
        let oldURL = containerURL.appendingPathComponent("AriHelpers.json")

        guard FileManager.default.fileExists(atPath: oldURL.path) else { return }

        // Try to delete the old shared file to avoid confusion
        try? FileManager.default.removeItem(at: oldURL)
        print("📡 Migrated: removed old shared AriHelpers.json")
    }

    // MARK: - Helpers

    /// Get all online devices (excluding current)
    var onlineDevices: [DeviceInfo] {
        registeredDevices.filter { $0.isOnline }
    }

    /// Check if any remote devices are available
    var hasRemoteDevices: Bool {
        !onlineDevices.isEmpty
    }
}
