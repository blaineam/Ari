//
//  DeviceIdentification.swift
//  Ari
//
//  Platform-specific device identification
//

import Foundation
#if os(iOS)
import UIKit
#endif

struct DeviceIdentification {
    private static let deviceIDKey = "AriDeviceID"

    /// Get a stable unique device identifier
    static var deviceID: String {
        // Check for existing stored ID
        if let storedID = UserDefaults.standard.string(forKey: deviceIDKey) {
            return storedID
        }

        // Generate new ID
        let newID: String
        #if os(iOS)
        newID = UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString
        #else
        newID = UUID().uuidString
        #endif

        UserDefaults.standard.set(newID, forKey: deviceIDKey)
        return newID
    }

    /// Get a human-readable device name
    static var deviceName: String {
        #if os(iOS)
        return UIDevice.current.name
        #elseif os(macOS)
        return Host.current().localizedName ?? "Mac"
        #else
        return "Apple Device"
        #endif
    }

    /// Get the current platform
    static var platform: DeviceInfo.DevicePlatform {
        #if os(iOS)
        return .iOS
        #elseif os(macOS)
        return .macOS
        #else
        return .visionOS
        #endif
    }

    /// Build a DeviceInfo for the current device
    static func currentDeviceInfo(
        hasLocalModel: Bool = false,
        localModelName: String? = nil,
        canExecuteCode: Bool = false,
        hasActiveCodeSession: Bool = false,
        availableLocalModels: [String]? = nil,
        availableCloudProviders: [String]? = nil,
        availableOllamaModels: [String]? = nil,
        availableCustomEndpointModels: [String]? = nil,
        customEndpointLabel: String? = nil,
        availableDrawThingsModels: [String]? = nil,
        availableProjectPaths: [String]? = nil,
        availablePictureModels: [String]? = nil
    ) -> DeviceInfo {
        DeviceInfo(
            id: deviceID,
            name: deviceName,
            platform: platform,
            lastHeartbeat: Date(),
            capabilities: DeviceInfo.DeviceCapabilities(
                hasLocalModel: hasLocalModel,
                localModelName: localModelName,
                canExecuteCode: canExecuteCode,
                hasActiveCodeSession: hasActiveCodeSession,
                availableLocalModels: availableLocalModels,
                availableCloudProviders: availableCloudProviders,
                availableOllamaModels: availableOllamaModels,
                availableCustomEndpointModels: availableCustomEndpointModels,
                customEndpointLabel: customEndpointLabel,
                availableDrawThingsModels: availableDrawThingsModels,
                availableProjectPaths: availableProjectPaths,
                availablePictureModels: availablePictureModels
            )
        )
    }

    /// Scan Documents directory for available .gguf model files
    static func getAvailableLocalModels() -> [String] {
        guard let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return []
        }

        do {
            let contents = try FileManager.default.contentsOfDirectory(at: documentsPath, includingPropertiesForKeys: nil)
            return contents
                .filter { $0.pathExtension == "gguf" }
                .map { $0.lastPathComponent }
                .sorted()
        } catch {
            return []
        }
    }
}
