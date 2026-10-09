//
//  DeviceInfo.swift
//  Ari
//
//  Metadata about a device registered in the Ari Helpers network
//

import Foundation

struct DeviceInfo: Codable, Identifiable, Equatable {
    var id: String              // Unique device identifier
    var name: String            // User-friendly device name
    var platform: DevicePlatform
    var lastHeartbeat: Date
    var capabilities: DeviceCapabilities

    /// Device is considered online if heartbeat within last 5 minutes
    var isOnline: Bool {
        Date().timeIntervalSince(lastHeartbeat) < 300
    }

    /// Device is considered active if heartbeat within last 2 minutes
    var isActive: Bool {
        Date().timeIntervalSince(lastHeartbeat) < 120
    }

    enum DevicePlatform: String, Codable {
        case iOS
        case macOS
        case visionOS

        var icon: String {
            switch self {
            case .iOS: return "iphone"
            case .macOS: return "desktopcomputer"
            case .visionOS: return "visionpro"
            }
        }
    }

    struct DeviceCapabilities: Codable, Equatable {
        var hasLocalModel: Bool = false
        var localModelName: String?
        var canExecuteCode: Bool = false   // macOS only
        var hasActiveCodeSession: Bool = false
        var availableLocalModels: [String]? = nil  // List of downloaded .gguf model filenames
        var availableCloudProviders: [String]? = nil  // ModelProvider raw values where API keys exist
        var availableOllamaModels: [String]? = nil  // Model names from Ollama /api/tags
        var availableCustomEndpointModels: [String]? = nil  // Model ids from the device's OpenAI-compatible endpoint (/v1/models)
        var customEndpointLabel: String? = nil  // Friendly name for that endpoint, shown in the remote model picker
        var availableDrawThingsModels: [String]? = nil  // Model display names from Draw Things
        var availableProjectPaths: [String]? = nil  // Discovered project directories on macOS (for remote dispatch workspace browsing)
        /// Picture models this device can make pictures with right now, as
        /// "<model id>\u{1F}<display name>" — so another device's picker can
        /// offer them as "on <this device>".
        var availablePictureModels: [String]? = nil
    }
}

/// Registry file stored in iCloud Documents
struct DeviceRegistry: Codable {
    var devices: [DeviceInfo] = []
    var lastUpdated: Date = Date()
}
