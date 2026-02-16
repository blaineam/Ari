//
//  AriHelpersRegistry.swift
//  Ari
//
//  Device registry system for Ari Helper instances using iCloud sync
//

import Foundation
import Combine

@MainActor
class AriHelpersRegistry: ObservableObject {
    static let shared = AriHelpersRegistry()

    @Published var availableDevices: [DeviceInfo] = []
    @Published var isMonitoring: Bool = false

    private var heartbeatTimer: Timer?
    private var fileMonitorTimer: Timer?
    private let registryFileName = "AriHelpers.json"

    private init() {}

    // MARK: - Public Methods

    /// Start monitoring the registry and sending heartbeats
    func startMonitoring() {
        guard !isMonitoring else { return }
        isMonitoring = true

        // Register this device immediately
        registerThisDevice()

        // Set up heartbeat timer (every 30 seconds)
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.registerThisDevice()
            }
        }

        // Set up file monitor timer (every 5 seconds to check for updates)
        fileMonitorTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.loadRegistry()
            }
        }

        // Load registry immediately
        loadRegistry()

        print("🟢 AriHelpers: Started monitoring registry")
    }

    /// Stop monitoring and clean up
    func stopMonitoring() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        fileMonitorTimer?.invalidate()
        fileMonitorTimer = nil
        isMonitoring = false

        print("🔴 AriHelpers: Stopped monitoring registry")
    }

    /// Get current device info
    var currentDevice: DeviceInfo {
        DeviceInfo(
            id: DeviceIdentification.currentDeviceID,
            name: DeviceIdentification.currentDeviceName,
            platform: DeviceIdentification.currentPlatform,
            lastSeen: Date(),
            isOnline: true,
            capabilities: DeviceCapabilities()
        )
    }

    // MARK: - Private Methods

    /// Register this device in the registry
    private func registerThisDevice() {
        var registry = loadRegistryFromDisk()

        // Update or add this device
        let thisDevice = currentDevice
        if let index = registry.firstIndex(where: { $0.id == thisDevice.id }) {
            registry[index] = thisDevice
        } else {
            registry.append(thisDevice)
        }

        // Remove stale devices (not seen in 5 minutes)
        let fiveMinutesAgo = Date().addingTimeInterval(-300)
        registry.removeAll { $0.lastSeen < fiveMinutesAgo }

        // Save to disk
        saveRegistryToDisk(registry)
    }

    /// Load registry and update availableDevices
    private func loadRegistry() {
        let registry = loadRegistryFromDisk()

        // Filter to only online devices (seen in last 2 minutes)
        let onlineDevices = registry.filter { $0.isCurrentlyOnline }

        // Update published property
        availableDevices = onlineDevices.sorted { $0.name < $1.name }
    }

    /// Load registry from iCloud
    private func loadRegistryFromDisk() -> [DeviceInfo] {
        let url = getRegistryURL()

        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let registry = try? JSONDecoder().decode([DeviceInfo].self, from: data) else {
            return []
        }

        return registry
    }

    /// Save registry to iCloud
    private func saveRegistryToDisk(_ registry: [DeviceInfo]) {
        let url = getRegistryURL()

        guard let data = try? JSONEncoder().encode(registry) else {
            print("❌ AriHelpers: Failed to encode registry")
            return
        }

        do {
            try data.write(to: url, options: [.atomic])
            print("💾 AriHelpers: Saved registry with \(registry.count) devices")
        } catch {
            print("❌ AriHelpers: Failed to save registry: \(error)")
        }
    }

    /// Get URL for the registry file in iCloud
    private func getRegistryURL() -> URL {
        let cloudURL = Storage.getCloudURL()
        return cloudURL.appendingPathComponent(registryFileName)
    }
}
