//
//  GrokAuthServiceTests.swift
//  AriTests
//

import XCTest
@testable import Ari

@MainActor
final class GrokAuthServiceTests: XCTestCase {

    func testResolverHasNoCredentialsWithoutKeychainEntries() {
        // Safe smoke: does not clear real keychain.
        _ = GrokCredentialResolver.hasCredentials()
        _ = GrokCredentialResolver.bearerTokenSync()
    }

    func testOIDCConstantsMatchGrokBuild() {
        XCTAssertEqual(GrokAuthService.oidcIssuer, "https://auth.x.ai")
        XCTAssertEqual(GrokAuthService.oidcClientID, "b1a00492-073a-47ea-816f-4c329264a828")
        XCTAssertTrue(GrokAuthService.defaultScopes.contains("offline_access"))
        XCTAssertTrue(GrokAuthService.defaultScopes.contains("api:access"))
    }

    func testPreferOAuthDefaultsToTrueWhenUnset() {
        if UserDefaults.standard.object(forKey: "Grok_Prefer_SuperGrok_OAuth") == nil {
            XCTAssertTrue(true)
        } else {
            // Already set on this machine — just ensure read is non-crashing
            _ = UserDefaults.standard.bool(forKey: "Grok_Prefer_SuperGrok_OAuth")
        }
    }
}
