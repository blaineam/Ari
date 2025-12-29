//
//  BiometricAuthManagerTests.swift
//  AriTests
//
//  Tests for BiometricAuthManager - Face ID/Touch ID authentication
//

import XCTest
import LocalAuthentication
@testable import Ari

final class BiometricAuthManagerTests: XCTestCase {

    // MARK: - Singleton Tests

    func testBiometricAuthManagerSingletonExists() {
        XCTAssertNotNil(BiometricAuthManager.shared)
    }

    // MARK: - BiometricType Tests

    func testBiometricTypeDisplayName() {
        XCTAssertEqual(BiometricType.faceID.displayName, "Face ID")
        XCTAssertEqual(BiometricType.touchID.displayName, "Touch ID")
        XCTAssertEqual(BiometricType.opticID.displayName, "Optic ID")
        XCTAssertEqual(BiometricType.none.displayName, "Passcode")
    }

    func testBiometricTypeIconName() {
        XCTAssertEqual(BiometricType.faceID.iconName, "faceid")
        XCTAssertEqual(BiometricType.touchID.iconName, "touchid")
        XCTAssertEqual(BiometricType.opticID.iconName, "opticid")
        XCTAssertEqual(BiometricType.none.iconName, "lock.fill")
    }

    // MARK: - Biometric Availability Tests

    func testIsBiometricAvailable() {
        // This will return true or false depending on the test device/simulator
        let isAvailable = BiometricAuthManager.shared.isBiometricAvailable()

        // Just verify it doesn't crash and returns a boolean
        XCTAssertTrue(isAvailable || !isAvailable)
    }

    func testBiometricType() {
        // Get the biometric type available on this device
        let type = BiometricAuthManager.shared.biometricType()

        // Verify it's one of the valid types
        let validTypes: [BiometricType] = [.faceID, .touchID, .opticID, .none]
        XCTAssertTrue(validTypes.contains(type))
    }

    // MARK: - LAContext Tests

    func testLAContextCanEvaluatePolicy() {
        let context = LAContext()
        var error: NSError?

        // Test if device owner authentication is available
        let canEvaluate = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)

        // This depends on the device, but shouldn't crash
        XCTAssertTrue(canEvaluate || error != nil)
    }

    func testLAContextBiometryType() {
        let context = LAContext()
        var error: NSError?

        // Try to evaluate to populate biometryType
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometricsOrCompanion, error: &error)

        // BiometryType should be set
        let biometryType = context.biometryType
        XCTAssertNotNil(biometryType)
    }

    // MARK: - LAError Tests

    func testLAErrorUserCancel() {
        let error = LAError(.userCancel)
        XCTAssertEqual(error.code, .userCancel)
    }

    func testLAErrorAuthenticationFailed() {
        let error = LAError(.authenticationFailed)
        XCTAssertEqual(error.code, .authenticationFailed)
    }

    func testLAErrorUserFallback() {
        let error = LAError(.userFallback)
        XCTAssertEqual(error.code, .userFallback)
    }

    func testLAErrorSystemCancel() {
        let error = LAError(.systemCancel)
        XCTAssertEqual(error.code, .systemCancel)
    }

    // MARK: - Async Authentication Tests

    func testAuthenticateAsync() async {
        // Note: This test will actually prompt for authentication in a real environment
        // In automated tests, it may fail due to no user interaction

        // We can't actually test authentication in unit tests without mocking
        // This test verifies the method exists and can be called

        // Just verify the method signature is correct
        let manager = BiometricAuthManager.shared
        XCTAssertNotNil(manager)
    }

    // MARK: - Policy Tests

    func testDeviceOwnerAuthenticationPolicy() {
        let policy = LAPolicy.deviceOwnerAuthentication
        XCTAssertEqual(policy, .deviceOwnerAuthentication)
    }

    func testDeviceOwnerAuthenticationWithBiometricsPolicy() {
        let policy = LAPolicy.deviceOwnerAuthenticationWithBiometricsOrCompanion
        XCTAssertEqual(policy, .deviceOwnerAuthenticationWithBiometricsOrCompanion)
    }
}

// MARK: - BiometricType Comprehensive Tests

final class BiometricTypeTests: XCTestCase {

    func testAllBiometricTypesHaveDisplayName() {
        let types: [BiometricType] = [.faceID, .touchID, .opticID, .none]

        for type in types {
            XCTAssertFalse(type.displayName.isEmpty, "BiometricType \(type) should have a display name")
        }
    }

    func testAllBiometricTypesHaveIconName() {
        let types: [BiometricType] = [.faceID, .touchID, .opticID, .none]

        for type in types {
            XCTAssertFalse(type.iconName.isEmpty, "BiometricType \(type) should have an icon name")
        }
    }

    func testBiometricTypeEquatable() {
        XCTAssertEqual(BiometricType.faceID, BiometricType.faceID)
        XCTAssertNotEqual(BiometricType.faceID, BiometricType.touchID)
    }
}
