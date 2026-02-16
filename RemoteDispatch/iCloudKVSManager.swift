//
//  iCloudKVSManager.swift
//  Ari
//
//  Manages device registry and notifications via iCloud Key-Value Store
//  Much faster than iCloud Drive (syncs in seconds, not minutes)
//

import Foundation
import Combine

@MainActor
class iCloudKVSManager: ObservableObject {
    static let shared = iCloudKVSManager()

    private let kvStore = NSUbiquitousKeyValueStore.default
    @Published var devices: [DeviceInfo] = []

    private var heartbeatTimer: Timer?
    private let deviceKeyPrefix = "device_"

    private init() {
        // Listen for external changes from other devices
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(kvStoreDidChange),
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: kvStore
        )

        // Initial sync
        kvStore.synchronize()
        loadDevices()
    }

    // MARK: - Public Methods

    /// Start monitoring and heartbeat
    func startMonitoring() {
        guard heartbeatTimer == nil else { return }

        // Register this device immediately
        registerDevice()

        // Update heartbeat every 30 seconds
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.registerDevice()
            }
        }

        print("🟢 iCloudKVSManager: Started monitoring")
    }

    /// Stop monitoring
    func stopMonitoring() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        print("🔴 iCloudKVSManager: Stopped monitoring")
    }

    /// Get online devices (seen in last 60 seconds)
    var onlineDevices: [DeviceInfo] {
        devices.filter { $0.isOnline }
    }

    /// Get offline devices
    var offlineDevices: [DeviceInfo] {
        devices.filter { !$0.isOnline }
    }

    // MARK: - Private Methods

    /// Register/update this device in KVS
    private func registerDevice() {
        let deviceInfo = DeviceInfo(
            id: DeviceIdentification.currentDeviceID,
            name: DeviceIdentification.currentDeviceName,
            platform: DeviceIdentification.currentPlatform,
            lastSeen: Date(),
            isOnline: true,
            capabilities: DeviceCapabilities(
                supportsVision: true,
                maxConcurrentPrompts: 1,
                availableProviders: []  // TODO: Populate from available providers
            )
        )

        let key = deviceKeyPrefix + deviceInfo.id

        if let data = try? JSONEncoder().encode(deviceInfo),
           let json = String(data: data, encoding: .utf8) {
            kvStore.set(json, forKey: key)
            kvStore.synchronize()
            print("📝 Registered device: \(deviceInfo.name)")
        }
    }

    /// Load all devices from KVS
    private func loadDevices() {
        var loadedDevices: [DeviceInfo] = []
        let dict = kvStore.dictionaryRepresentation

        for (key, value) in dict {
            guard key.hasPrefix(deviceKeyPrefix),
                  let jsonString = value as? String,
                  let data = jsonString.data(using: .utf8),
                  var deviceInfo = try? JSONDecoder().decode(DeviceInfo.self, from: data) else {
                continue
            }

            // Update online status based on last seen time
            let timeSinceLastSeen = Date().timeIntervalSince(deviceInfo.lastSeen)
            deviceInfo.isOnline = timeSinceLastSeen < 60  // Online if seen in last 60 seconds

            loadedDevices.append(deviceInfo)
        }

        // Sort by online status, then by name
        devices = loadedDevices.sorted { first, second in
            if first.isOnline != second.isOnline {
                return first.isOnline  // Online devices first
            }
            return first.name < second.name
        }

        print("📱 Loaded \(devices.count) devices (\(onlineDevices.count) online)")
    }

    /// Handle external KVS changes
    @objc private func kvStoreDidChange(_ notification: Notification) {
        print("🔄 iCloud KVS changed, reloading devices")
        loadDevices()
    }
}
