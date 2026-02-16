//
//  DeviceIdentification.swift
//  Ari
//
//  Platform-specific device identification for RemoteDispatch
//

import Foundation
#if os(iOS)
import UIKit
#endif

struct DeviceIdentification {
    /// Returns a persistent, unique identifier for this device
    static var currentDeviceID: String {
        #if os(iOS)
        // iOS: Use identifierForVendor, fallback to stored UUID
        return UIDevice.current.identifierForVendor?.uuidString ?? storedID
        #else
        // macOS: Use hardware serial number, fallback to stored UUID
        return getMacSerialNumber() ?? storedID
        #endif
    }

    /// Returns a human-readable name for this device
    static var currentDeviceName: String {
        #if os(iOS)
        return UIDevice.current.name
        #else
        return Host.current().localizedName ?? "Mac"
        #endif
    }

    /// Returns the platform string
    static var currentPlatform: String {
        #if os(iOS)
        return "iOS"
        #else
        return "macOS"
        #endif
    }

    // MARK: - Private Helpers

    /// Persistent UUID stored in UserDefaults as fallback
    private static var storedID: String {
        let key = "deviceID"
        if let id = UserDefaults.standard.string(forKey: key) {
            return id
        }
        let newID = UUID().uuidString
        UserDefaults.standard.set(newID, forKey: key)
        return newID
    }

    #if os(macOS)
    /// Retrieves the Mac's hardware serial number
    private static func getMacSerialNumber() -> String? {
        let platformExpert = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceMatching("IOPlatformExpertDevice")
        )

        guard platformExpert > 0 else { return nil }

        defer { IOObjectRelease(platformExpert) }

        guard let serialNumber = IORegistryEntryCreateCFProperty(
            platformExpert,
            kIOPlatformSerialNumberKey as CFString,
            kCFAllocatorDefault,
            0
        )?.takeUnretainedValue() as? String else {
            return nil
        }

        return serialNumber
    }
    #endif
}
