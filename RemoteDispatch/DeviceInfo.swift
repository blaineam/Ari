//
//  DeviceInfo.swift
//  Ari
//
//  Device information and capabilities for RemoteDispatch
//

import Foundation

struct DeviceCapabilities: Codable, Hashable {
    var supportsVision: Bool = true
    var maxConcurrentPrompts: Int = 1
    var availableProviders: [String] = []
}

struct DeviceInfo: Identifiable, Codable, Hashable {
    var id: String
    var name: String
    var platform: String  // "iOS" or "macOS"
    var lastSeen: Date
    var isOnline: Bool
    var capabilities: DeviceCapabilities

    /// Device is considered online if seen within last 2 minutes
    var isCurrentlyOnline: Bool {
        Date().timeIntervalSince(lastSeen) < 120
    }

    init(
        id: String = DeviceIdentification.currentDeviceID,
        name: String = DeviceIdentification.currentDeviceName,
        platform: String = DeviceIdentification.currentPlatform,
        lastSeen: Date = Date(),
        isOnline: Bool = true,
        capabilities: DeviceCapabilities = DeviceCapabilities()
    ) {
        self.id = id
        self.name = name
        self.platform = platform
        self.lastSeen = lastSeen
        self.isOnline = isOnline
        self.capabilities = capabilities
    }
}
