//
//  AriHelpersRegistry.swift
//  Ari
//
//  Device discovery and heartbeat system via iCloud Documents
//

import Foundation
import Combine

@MainActor
class AriHelpersRegistry: ObservableObject {
    static let shared = AriHelpersRegistry()

    @Published var registeredDevices: [DeviceInfo] = []
    @Published var isRunning = false

    private let registryFilename = "AriHelpers.json"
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

        print("📡 AriHelpersRegistry started")
    }

    func stop() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        refreshTimer?.invalidate()
        refreshTimer = nil
        isRunning = false
        print("📡 AriHelpersRegistry stopped")
    }

    // MARK: - Registry File I/O

    private func registryURL() -> URL? {
        guard let containerURL = iCloudManager.shared.getICloudContainerURL() else {
            return nil
        }
        return containerURL.appendingPathComponent(registryFilename)
    }

    private func loadRegistry() async -> DeviceRegistry {
        guard let url = registryURL() else {
            return DeviceRegistry()
        }

        do {
            let data = try Data(contentsOf: url)
            return try decoder.decode(DeviceRegistry.self, from: data)
        } catch {
            // File might not exist yet
            return DeviceRegistry()
        }
    }

    private func saveRegistry(_ registry: DeviceRegistry) async {
        guard let url = registryURL() else { return }

        do {
            let data = try encoder.encode(registry)
            try data.write(to: url, options: .atomic)
        } catch {
            print("❌ Failed to save device registry: \(error)")
        }
    }

    // MARK: - Heartbeat

    private func sendHeartbeat() async {
        var registry = await loadRegistry()

        let currentDevice = DeviceIdentification.currentDeviceInfo(
            canExecuteCode: DeviceIdentification.platform == .macOS
        )

        // Update or add current device
        if let index = registry.devices.firstIndex(where: { $0.id == currentDevice.id }) {
            registry.devices[index] = currentDevice
        } else {
            registry.devices.append(currentDevice)
        }

        // Cleanup stale devices (offline > 5 minutes)
        registry.devices.removeAll { device in
            device.id != currentDevice.id && !device.isOnline
        }

        registry.lastUpdated = Date()
        await saveRegistry(registry)
    }

    // MARK: - Refresh

    private func refreshRegistry() async {
        let registry = await loadRegistry()

        // Update published list, excluding current device
        let currentID = DeviceIdentification.deviceID
        registeredDevices = registry.devices.filter { $0.id != currentID }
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
