//
//  BiometricAuthManager.swift
//  Ari
//
//  Handles biometric authentication for private conversations
//  Supports Face ID, Touch ID on iOS and Touch ID on macOS
//

import Foundation
import LocalAuthentication

class BiometricAuthManager {
    static let shared = BiometricAuthManager()

    private init() {}

    // MARK: - Public Methods

    /// Requests biometric authentication from the user
    /// - Parameter reason: The reason shown to the user for authentication
    /// - Returns: True if authentication succeeded, false otherwise
    func authenticate(reason: String = "Access private conversations") async -> Bool {
        let context = LAContext()
        var error: NSError?

        // Prefer biometric-only auth; fall back to device owner (passcode) only when biometrics are unavailable
        let biometricOnly: LAPolicy = .deviceOwnerAuthenticationWithBiometrics
        let hasBiometrics = context.canEvaluatePolicy(biometricOnly, error: nil)
        let policy: LAPolicy = hasBiometrics ? biometricOnly : .deviceOwnerAuthentication

        guard context.canEvaluatePolicy(policy, error: &error) else {
            print("❌ Authentication not available: \(error?.localizedDescription ?? "unknown")")
            return false
        }

        do {
            let success = try await context.evaluatePolicy(
                policy,
                localizedReason: reason
            )
            return success
        } catch let error {
            print("❌ Biometric authentication failed: \(error.localizedDescription)")

            // Log the specific error type
            if let laError = error as? LAError {
                switch laError.code {
                case .userCancel:
                    print("❌ User cancelled biometric authentication")
                case .authenticationFailed:
                    print("❌ Biometric authentication failed (wrong face/finger)")
                case .userFallback:
                    print("❌ User selected fallback option")
                case .systemCancel:
                    print("❌ System cancelled authentication")
                default:
                    print("❌ Biometric error code: \(laError.code.rawValue)")
                }
            }

            // IMPORTANT: Don't retry or show passcode - fail immediately
            // User wants instant fallback to non-private conversation
            return false
        }
    }

    /// Same as `authenticate`, and true on a device with no passcode, where nothing could answer it.
    func authenticateIfPossible() async -> Bool {
        var error: NSError?
        if !LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &error),
           error?.code == LAError.passcodeNotSet.rawValue { return true }
        return await authenticate()
    }

    /// Checks if biometric authentication is available on this device
    func isBiometricAvailable() -> Bool {
        let context = LAContext()
        var error: NSError?
        return context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometricsOrCompanion, error: &error)
    }

    /// Returns the type of biometric authentication available
    func biometricType() -> BiometricType {
        let context = LAContext()
        var error: NSError?

        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometricsOrCompanion, error: &error) else {
            return .none
        }

        switch context.biometryType {
        case .faceID:
            return .faceID
        case .touchID:
            return .touchID
        case .opticID:
            return .opticID
        case .none:
            return .none
        @unknown default:
            return .none
        }
    }

    // MARK: - Private Methods

    /// Authenticates using device passcode as fallback
    private func authenticateWithPasscode(reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?

        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            print("Device passcode not available: \(error?.localizedDescription ?? "unknown error")")
            return false
        }

        do {
            let success = try await context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: reason
            )
            return success
        } catch {
            print("Passcode authentication failed: \(error.localizedDescription)")
            return false
        }
    }
}

// MARK: - Biometric Type

enum BiometricType {
    case faceID
    case touchID
    case opticID
    case none

    var displayName: String {
        switch self {
        case .faceID:
            return "Face ID"
        case .touchID:
            return "Touch ID"
        case .opticID:
            return "Optic ID"
        case .none:
            return "Passcode"
        }
    }

    var iconName: String {
        switch self {
        case .faceID:
            return "faceid"
        case .touchID:
            return "touchid"
        case .opticID:
            return "opticid"
        case .none:
            return "lock.fill"
        }
    }
}
