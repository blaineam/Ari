//
//  GrokAuthFlowTests.swift
//  AriTests
//
//  SuperGrok OAuth: which credential a Grok request gets (session vs console
//  key, SuperGrok-only, expiry), refreshing a session that's about to expire,
//  and the device-code sign-in from the first request to the stored session —
//  through pending / slow_down / denied / expired answers. auth.x.ai is
//  answered by ProviderStub; the poll interval is scaled to zero and the
//  browser hand-off is captured instead of opening Safari.
//

import XCTest
import SwiftUI
import Combine
@testable import Ari

@MainActor
final class GrokAuthFlowTests: XCTestCase {

    private static let keychainKeys = [
        KeychainManager.grokAPIKey, KeychainManager.grokOAuthAccessToken, KeychainManager.grokOAuthRefreshToken,
        KeychainManager.grokOAuthExpiresAt, KeychainManager.grokOAuthEmail, KeychainManager.grokOAuthClientID,
        KeychainManager.grokOAuthIssuer,
    ]

    private var defaults: SavedDefaults!
    private var opened: [URL] = []
    private var auth: GrokAuthService { GrokAuthService.shared }
    private var savedPrefer = true
    private var savedOnly = false

    override func setUp() async throws {
        try await super.setUp()
        defaults = SavedDefaults(["Grok_Prefer_SuperGrok_OAuth", "Grok_SuperGrok_Only_No_API_Key"])
        for key in Self.keychainKeys { KeychainManager.shared.delete(forKey: key) }
        ProviderStub.install()
        savedPrefer = auth.preferSuperGrokOAuth
        savedOnly = auth.superGrokOnly
        auth.preferSuperGrokOAuth = true
        auth.superGrokOnly = false
        auth.signOutSuperGrok()
        opened = []
        GrokAuthService.devicePollNanosecondsPerSecond = 0
        GrokAuthService.urlOpenerOverride = { [weak self] url in self?.opened.append(url) }
    }

    override func tearDown() async throws {
        auth.cancelDevicePolling()
        auth.signOutSuperGrok()
        GrokAuthService.devicePollNanosecondsPerSecond = 1_000_000_000
        GrokAuthService.urlOpenerOverride = nil
        auth.preferSuperGrokOAuth = savedPrefer
        auth.superGrokOnly = savedOnly
        ProviderStub.uninstall()
        for key in Self.keychainKeys { KeychainManager.shared.delete(forKey: key) }
        defaults.restore()
        try await super.tearDown()
    }

    // MARK: helpers

    private func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private func storeSession(access: String = "oauth-access", refresh: String? = nil, expires: String? = nil, email: String? = nil) {
        KeychainManager.shared.setString(access, forKey: KeychainManager.grokOAuthAccessToken)
        if let refresh { KeychainManager.shared.setString(refresh, forKey: KeychainManager.grokOAuthRefreshToken) }
        if let expires { KeychainManager.shared.setString(expires, forKey: KeychainManager.grokOAuthExpiresAt) }
        if let email { KeychainManager.shared.setString(email, forKey: KeychainManager.grokOAuthEmail) }
        auth.reloadFromKeychain()
    }

    private func setAPIKey(_ key: String = "xai-console") {
        KeychainManager.shared.setString(key, forKey: KeychainManager.grokAPIKey)
    }

    private func form(_ recorded: ProviderStub.Recorded?) -> [String: String] {
        var fields: [String: String] = [:]
        for pair in (recorded?.text ?? "").split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
            if parts.count == 2 { fields[parts[0]] = parts[1] }
        }
        return fields
    }

    /// Waits for the device-code poll task to finish (it clears `deviceAuth`).
    private func waitForPollToFinish() async {
        let done = expectation(description: "device poll finished")
        var cancellable: AnyCancellable?
        cancellable = auth.$deviceAuth.dropFirst().sink { value in
            if value == nil { done.fulfill(); cancellable?.cancel() }
        }
        await fulfillment(of: [done], timeout: 10)
        cancellable?.cancel()
    }

    // MARK: - Credential resolution

    func testNothingConfiguredMeansNoCredential() async {
        XCTAssertFalse(auth.hasCredentials())
        XCTAssertNil(auth.bearerTokenSync())
        XCTAssertNil(GrokCredentialResolver.bearerTokenSync())
        XCTAssertFalse(GrokCredentialResolver.hasCredentials())
        let resolved = await auth.resolveBearerToken()
        XCTAssertNil(resolved)
        XCTAssertEqual(auth.statusSummary, "Not configured")
    }

    func testConsoleKeyIsUsedUnlessSuperGrokOnly() async {
        setAPIKey()
        XCTAssertTrue(auth.hasCredentials())
        XCTAssertEqual(auth.bearerTokenSync(), "xai-console")
        XCTAssertEqual(GrokCredentialResolver.bearerTokenSync(), "xai-console")
        let resolved = await auth.resolveBearerToken()
        XCTAssertEqual(resolved, "xai-console")
        XCTAssertEqual(auth.statusSummary, "Using console API key")

        auth.superGrokOnly = true
        XCTAssertEqual(UserDefaults.standard.object(forKey: "Grok_SuperGrok_Only_No_API_Key") as? Bool, true)
        XCTAssertFalse(auth.hasCredentials())
        XCTAssertNil(auth.bearerTokenSync())
        XCTAssertNil(GrokCredentialResolver.bearerTokenSync())
        let onlyResolved = await auth.resolveBearerToken()
        XCTAssertNil(onlyResolved)
        XCTAssertEqual(auth.statusSummary, "SuperGrok-only — not signed in")
    }

    func testASessionWinsWhenPreferredAndTheKeyWinsWhenNot() async {
        setAPIKey()
        storeSession(email: "pilot@x.ai")
        XCTAssertEqual(auth.bearerTokenSync(), "oauth-access")
        XCTAssertEqual(GrokCredentialResolver.bearerTokenSync(), "oauth-access")
        XCTAssertEqual(auth.statusSummary, "Signed in as pilot@x.ai")

        auth.preferSuperGrokOAuth = false
        XCTAssertEqual(UserDefaults.standard.object(forKey: "Grok_Prefer_SuperGrok_OAuth") as? Bool, false)
        XCTAssertEqual(auth.bearerTokenSync(), "xai-console")
        XCTAssertEqual(GrokCredentialResolver.bearerTokenSync(), "xai-console")

        KeychainManager.shared.delete(forKey: KeychainManager.grokAPIKey)
        XCTAssertEqual(auth.bearerTokenSync(), "oauth-access", "the session is the last resort")
        XCTAssertEqual(GrokCredentialResolver.bearerTokenSync(), "oauth-access")
        let resolved = await auth.resolveBearerToken()
        XCTAssertEqual(resolved, "oauth-access")
    }

    func testExpiredSessionsAreNeverHandedOut() {
        storeSession(expires: iso(Date().addingTimeInterval(-3600)))
        XCTAssertFalse(auth.hasCredentials(), "expired with no refresh token is not a credential")
        XCTAssertNil(GrokCredentialResolver.bearerTokenSync())
        auth.preferSuperGrokOAuth = false
        XCTAssertNil(auth.bearerTokenSync())
        XCTAssertNil(GrokCredentialResolver.bearerTokenSync())
        XCTAssertTrue(GrokCredentialResolver.hasCredentials(), "the session exists even if it can't be used yet")
        XCTAssertTrue(auth.statusSummary.contains("session expired"))
    }

    func testGrokBuildMicrosecondTimestampsAreUnderstood() {
        // Grok Build writes six fractional digits; ISO8601DateFormatter only takes three.
        storeSession(expires: "2099-07-22T00:54:03.580842Z")
        XCTAssertEqual(GrokCredentialResolver.bearerTokenSync(), "oauth-access")
        XCTAssertNotNil(auth.expiresAt)
        XCTAssertTrue(auth.statusSummary.hasPrefix("Signed in as SuperGrok · expires"))

        storeSession(expires: "2000-01-01T00:00:00.123456Z")
        XCTAssertNil(GrokCredentialResolver.bearerTokenSync(), "an expired microsecond timestamp is still expired")
        storeSession(expires: "2099-01-01T00:00:00Z")
        XCTAssertEqual(GrokCredentialResolver.bearerTokenSync(), "oauth-access", "whole-second timestamps parse too")
        auth.superGrokOnly = true
        XCTAssertTrue(auth.statusSummary.hasSuffix(" · SuperGrok-only"))
    }

    // MARK: - Refresh

    func testANearlyExpiredSessionIsRefreshedAndStored() async throws {
        storeSession(refresh: "refresh-1", expires: iso(Date().addingTimeInterval(60)))
        ProviderStub.enqueue(.json(["access_token": "fresh-access", "refresh_token": "refresh-2", "expires_in": 3600]))
        let token = await auth.resolveBearerToken()
        XCTAssertEqual(token, "fresh-access")
        XCTAssertEqual(ProviderStub.last?.url, "https://auth.x.ai/oauth2/token")
        let fields = form(ProviderStub.last)
        XCTAssertEqual(fields["grant_type"], "refresh_token")
        XCTAssertEqual(fields["refresh_token"], "refresh-1")
        XCTAssertEqual(fields["client_id"], GrokAuthService.oidcClientID)
        XCTAssertEqual(KeychainManager.shared.getString(forKey: KeychainManager.grokOAuthAccessToken), "fresh-access")
        XCTAssertEqual(KeychainManager.shared.getString(forKey: KeychainManager.grokOAuthRefreshToken), "refresh-2")
        XCTAssertGreaterThan(auth.expiresAt ?? .distantPast, Date().addingTimeInterval(3000))
        XCTAssertNil(auth.lastError)
        XCTAssertFalse(auth.isRefreshing)
    }

    func testRefreshFailuresKeepAStillValidTokenAndDropAnExpiredOne() async {
        storeSession(refresh: "r", expires: iso(Date().addingTimeInterval(120)))
        ProviderStub.enqueue(.json(["error": "invalid_grant"], status: 400))
        var token = await auth.refreshSessionIfNeeded(force: false)
        XCTAssertEqual(token, "oauth-access", "the old token is still good for two minutes")
        XCTAssertTrue(auth.lastError?.hasPrefix("SuperGrok token refresh failed") == true)

        ProviderStub.enqueue(.failure(URLError(.notConnectedToInternet)))
        token = await auth.refreshSessionIfNeeded(force: true)
        XCTAssertEqual(token, "oauth-access")
        XCTAssertTrue(auth.lastError?.hasPrefix("SuperGrok refresh error") == true)

        storeSession(refresh: "r", expires: iso(Date().addingTimeInterval(-10)))
        ProviderStub.enqueue(.json(["error": "invalid_grant"], status: 400))
        token = await auth.refreshSessionIfNeeded(force: false)
        XCTAssertNil(token)
        ProviderStub.enqueue(.failure(URLError(.timedOut)))
        token = await auth.refreshSessionIfNeeded(force: false)
        XCTAssertNil(token)
    }

    func testRefreshIsSkippedWhenItIsNotNeededOrNotPossible() async {
        storeSession(expires: iso(Date().addingTimeInterval(7200)))
        var token = await auth.refreshSessionIfNeeded(force: false)
        XCTAssertEqual(token, "oauth-access")
        storeSession(expires: iso(Date().addingTimeInterval(60)))
        token = await auth.refreshSessionIfNeeded(force: true)
        XCTAssertEqual(token, "oauth-access", "no refresh token: keep using it until it actually expires")
        storeSession(expires: iso(Date().addingTimeInterval(-60)))
        token = await auth.refreshSessionIfNeeded(force: true)
        XCTAssertNil(token)
        XCTAssertTrue(ProviderStub.recorded.isEmpty, "no request without a refresh token")

        auth.signOutSuperGrok()
        token = await auth.refreshSessionIfNeeded(force: true)
        XCTAssertNil(token)
    }

    // MARK: - Device-code sign-in

    func testDeviceCodeSignInPollsThroughPendingAndSlowDownToASession() async throws {
        ProviderStub.route("/device/code") { _, _ in
            .json(["device_code": "dev-123", "user_code": "ABCD-EFGH", "verification_uri": "https://x.ai/device",
                   "verification_uri_complete": "https://x.ai/device?code=ABCD-EFGH", "expires_in": 600, "interval": 1])
        }
        ProviderStub.route("/userinfo") { _, _ in .json(["email": "new@x.ai"]) }
        ProviderStub.enqueue(
            .json(["error": "authorization_pending"], status: 400),
            .json(["error": "slow_down"], status: 400),
            .failure(URLError(.networkConnectionLost)),
            .json(["access_token": "device-access", "refresh_token": "device-refresh", "expires_in": 1800])
        )
        auth.preferSuperGrokOAuth = false
        await auth.startDeviceCodeSignIn()
        XCTAssertEqual(auth.deviceAuth?.userCode, "ABCD-EFGH")
        XCTAssertEqual(opened, [URL(string: "https://x.ai/device?code=ABCD-EFGH")!], "the complete link is opened")
        XCTAssertFalse(auth.isAuthenticating)
        XCTAssertEqual(form(ProviderStub.recorded.first)["scope"], GrokAuthService.defaultScopes)

        await waitForPollToFinish()
        XCTAssertTrue(auth.isSignedInWithSuperGrok)
        XCTAssertEqual(auth.accountEmail, "new@x.ai")
        XCTAssertTrue(auth.preferSuperGrokOAuth, "signing in makes the session the preferred credential")
        XCTAssertNil(auth.lastError)
        XCTAssertEqual(KeychainManager.shared.getString(forKey: KeychainManager.grokOAuthAccessToken), "device-access")
        let polls = ProviderStub.recorded.filter { $0.url.hasSuffix("/oauth2/token") }
        XCTAssertEqual(polls.count, 4)
        XCTAssertEqual(form(polls.first)["grant_type"], "urn:ietf:params:oauth:grant-type:device_code")
        XCTAssertEqual(form(polls.first)["device_code"], "dev-123")
        let userinfo = ProviderStub.recorded.first { $0.url.hasSuffix("/userinfo") }
        XCTAssertEqual(userinfo?.header("Authorization"), "Bearer device-access")
    }

    func testDeviceCodeSignInStopsOnDenialExpiryAndUnknownErrors() async {
        func deviceCode(expiresIn: Int = 600) -> ProviderStub.Reply {
            .json(["device_code": "d", "user_code": "U", "verification_uri": "https://x.ai/device", "expires_in": expiresIn])
        }
        for (answer, message) in [("access_denied", "SuperGrok sign-in was denied"),
                                  ("expired_token", "SuperGrok sign-in code expired"),
                                  ("server_error", "SuperGrok sign-in: server_error")] {
            ProviderStub.reset()
            ProviderStub.enqueue(deviceCode(), .json(["error": answer], status: 400))
            await auth.startDeviceCodeSignIn()
            XCTAssertEqual(opened.last, URL(string: "https://x.ai/device"), "falls back to the plain verification URL")
            await waitForPollToFinish()
            XCTAssertEqual(auth.lastError, message)
            XCTAssertFalse(auth.isSignedInWithSuperGrok)
        }

        ProviderStub.reset()
        ProviderStub.enqueue(deviceCode(expiresIn: 0))
        await auth.startDeviceCodeSignIn()
        await waitForPollToFinish()
        XCTAssertEqual(auth.lastError, "SuperGrok sign-in code expired. Try again.")
    }

    func testDeviceCodeRequestFailures() async {
        ProviderStub.enqueue(.text("unauthorized_client", status: 400))
        await auth.startDeviceCodeSignIn()
        XCTAssertEqual(auth.lastError, "SuperGrok sign-in failed: unauthorized_client")
        XCTAssertNil(auth.deviceAuth)

        ProviderStub.enqueue(.json(["device_code": "only"]))
        await auth.startDeviceCodeSignIn()
        XCTAssertEqual(auth.lastError, "SuperGrok sign-in returned an unexpected response")

        ProviderStub.enqueue(.failure(URLError(.notConnectedToInternet)))
        await auth.startDeviceCodeSignIn()
        XCTAssertTrue(auth.lastError?.hasPrefix("SuperGrok sign-in error:") == true)
        XCTAssertTrue(opened.isEmpty)
    }

    // MARK: - Mac-only paths, sign-out, settings UI

    func testGrokBuildImportIsMacOnly() async {
        #if os(iOS)
        XCTAssertFalse(auth.importFromGrokCLIAuthFile(quiet: true))
        XCTAssertNil(auth.lastError, "a quiet import doesn't complain")
        XCTAssertFalse(auth.importFromGrokCLIAuthFile())
        XCTAssertTrue(auth.lastError?.hasPrefix("Import from Grok Build is available on Mac.") == true)
        await auth.signInViaGrokCLI()
        XCTAssertEqual(auth.lastError, "Grok CLI login is macOS-only. Use device-code SuperGrok sign-in on iOS.")
        #endif
    }

    func testSignOutForgetsTheSessionButKeepsTheConsoleKey() {
        setAPIKey()
        storeSession(refresh: "r", expires: iso(Date().addingTimeInterval(600)), email: "a@b.c")
        XCTAssertTrue(auth.isSignedInWithSuperGrok)
        auth.signOutSuperGrok()
        XCTAssertFalse(auth.isSignedInWithSuperGrok)
        XCTAssertNil(auth.accountEmail)
        XCTAssertNil(auth.expiresAt)
        XCTAssertNil(KeychainManager.shared.getString(forKey: KeychainManager.grokOAuthAccessToken))
        XCTAssertNil(KeychainManager.shared.getString(forKey: KeychainManager.grokOAuthRefreshToken))
        XCTAssertEqual(KeychainManager.shared.getString(forKey: KeychainManager.grokAPIKey), "xai-console")
    }

    #if os(iOS)
    func testSettingsSectionRendersEachState() async {
        func render() {
            let host = UIHostingController(rootView: GrokSuperGrokAuthSection())
            let size = host.sizeThatFits(in: CGSize(width: 390, height: CGFloat.greatestFiniteMagnitude))
            XCTAssertGreaterThan(size.height, 100)
        }
        render()
        storeSession(expires: iso(Date().addingTimeInterval(600)), email: "a@b.c")
        auth.superGrokOnly = true
        render()
        ProviderStub.enqueue(.json(["device_code": "d", "user_code": "WXYZ", "verification_uri": "https://x.ai/device",
                                    "expires_in": 600, "interval": 1000]))
        GrokAuthService.devicePollNanosecondsPerSecond = 1_000_000
        await auth.startDeviceCodeSignIn()
        XCTAssertNotNil(auth.deviceAuth)
        render()
        auth.cancelDevicePolling()
        XCTAssertNil(auth.deviceAuth)
    }
    #endif
}
