//
//  GrokAuthService.swift
//  Ari
//
//  SuperGrok OAuth for Grok models, with optional console API key fallback.
//

import Foundation
import Combine
import SwiftUI
#if os(macOS)
import AppKit
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Resolves Grok credentials for API calls.
/// Precedence (when SuperGrok OAuth is preferred): session token → API key.
@MainActor
final class GrokAuthService: ObservableObject {
    static let shared = GrokAuthService()

    // MARK: - OIDC (SuperGrok)

    static let oidcClientID = "b1a00492-073a-47ea-816f-4c329264a828"
    static let oidcIssuer = "https://auth.x.ai"
    static let tokenEndpoint = URL(string: "https://auth.x.ai/oauth2/token")!
    static let deviceCodeEndpoint = URL(string: "https://auth.x.ai/oauth2/device/code")!
    static let defaultScopes = "openid profile email offline_access api:access"

    /// When true (default), prefer SuperGrok session tokens over the console API key.
    @Published var preferSuperGrokOAuth: Bool {
        didSet { UserDefaults.standard.set(preferSuperGrokOAuth, forKey: Self.preferOAuthDefaultsKey) }
    }

    /// When true, never fall back to console API keys — SuperGrok session only (subscription billing).
    @Published var superGrokOnly: Bool {
        didSet { UserDefaults.standard.set(superGrokOnly, forKey: Self.superGrokOnlyDefaultsKey) }
    }

    @Published private(set) var accountEmail: String?
    @Published private(set) var expiresAt: Date?
    @Published private(set) var isSignedInWithSuperGrok: Bool = false
    @Published private(set) var lastError: String?
    @Published private(set) var deviceAuth: DeviceAuthPresentation?
    @Published private(set) var isAuthenticating: Bool = false
    @Published private(set) var isRefreshing: Bool = false

    private static let preferOAuthDefaultsKey = "Grok_Prefer_SuperGrok_OAuth"
    private static let superGrokOnlyDefaultsKey = "Grok_SuperGrok_Only_No_API_Key"
    private static let earlyRefreshSkew: TimeInterval = 5 * 60

    private let keychain = KeychainManager.shared
    private var pollTask: Task<Void, Never>?

    /// Test seams. The device-code poll sleeps the server's `interval` (3 s
    /// minimum) between attempts and sign-in opens the verification page in
    /// the browser; tests shrink the one and capture the other. The app never
    /// sets either.
    nonisolated(unsafe) static var devicePollNanosecondsPerSecond: UInt64 = 1_000_000_000
    nonisolated(unsafe) static var urlOpenerOverride: ((URL) -> Void)?

    struct DeviceAuthPresentation: Equatable {
        let userCode: String
        let verificationURL: URL
        let verificationURLComplete: URL?
        let expiresAt: Date
    }

    private struct StoredSession: Equatable {
        var accessToken: String
        var refreshToken: String?
        var expiresAt: Date?
        var email: String?
        var clientID: String
        var issuer: String
    }

    private init() {
        if UserDefaults.standard.object(forKey: Self.preferOAuthDefaultsKey) == nil {
            preferSuperGrokOAuth = true
        } else {
            preferSuperGrokOAuth = UserDefaults.standard.bool(forKey: Self.preferOAuthDefaultsKey)
        }
        superGrokOnly = UserDefaults.standard.bool(forKey: Self.superGrokOnlyDefaultsKey)
        reloadFromKeychain()
    }

    // MARK: - Credential resolution

    /// True if SuperGrok OAuth session and/or console API key is available.
    func hasCredentials() -> Bool {
        if let session = loadSession(), !session.accessToken.isEmpty {
            if session.expiresAt == nil || session.expiresAt! > Date() || !(session.refreshToken ?? "").isEmpty {
                return true
            }
        }
        if superGrokOnly { return false }
        if let key = keychain.getString(forKey: KeychainManager.grokAPIKey), !key.isEmpty {
            return true
        }
        return false
    }

    /// Sync bearer for call sites that cannot await. May return a near-expiry token;
    /// hot paths should prefer `resolveBearerToken()`.
    func bearerTokenSync() -> String? {
        if preferSuperGrokOAuth || superGrokOnly, let session = loadSession(), !session.accessToken.isEmpty {
            if let exp = session.expiresAt, exp <= Date().addingTimeInterval(30),
               let refresh = session.refreshToken, !refresh.isEmpty {
                Task { _ = await refreshSessionIfNeeded(force: true) }
                if exp <= Date() {
                    // fully expired
                } else {
                    return session.accessToken
                }
            } else {
                return session.accessToken
            }
        }
        if superGrokOnly { return nil }
        if let key = keychain.getString(forKey: KeychainManager.grokAPIKey), !key.isEmpty {
            return key
        }
        // Last resort: OAuth even if prefer is off
        if let session = loadSession(), !session.accessToken.isEmpty {
            if let exp = session.expiresAt, exp <= Date() { return nil }
            return session.accessToken
        }
        return nil
    }

    /// Preferred async resolver: refreshes SuperGrok session when near expiry.
    func resolveBearerToken() async -> String? {
        if preferSuperGrokOAuth || superGrokOnly {
            if let token = await refreshSessionIfNeeded(force: false) {
                return token
            }
            if superGrokOnly { return nil }
        }
        if superGrokOnly { return nil }
        if let key = keychain.getString(forKey: KeychainManager.grokAPIKey), !key.isEmpty {
            return key
        }
        // Prefer flag off but session present
        return await refreshSessionIfNeeded(force: false)
    }

    /// Human-readable status for settings UI.
    var statusSummary: String {
        if isSignedInWithSuperGrok {
            let who = accountEmail ?? "SuperGrok"
            let only = superGrokOnly ? " · SuperGrok-only" : ""
            if let exp = expiresAt {
                let formatter = RelativeDateTimeFormatter()
                formatter.unitsStyle = .short
                let rel = formatter.localizedString(for: exp, relativeTo: Date())
                if exp > Date() {
                    return "Signed in as \(who) · expires \(rel)\(only)"
                }
                return "Signed in as \(who) · session expired (will refresh)\(only)"
            }
            return "Signed in as \(who)\(only)"
        }
        if superGrokOnly {
            return "SuperGrok-only — not signed in"
        }
        if let key = keychain.getString(forKey: KeychainManager.grokAPIKey), !key.isEmpty {
            return "Using console API key"
        }
        return "Not configured"
    }

    // MARK: - Sign in / out

    /// Start device-code SuperGrok OAuth (works on Mac + iOS, no custom URL scheme).
    func startDeviceCodeSignIn() async {
        cancelDevicePolling()
        isAuthenticating = true
        lastError = nil
        defer { isAuthenticating = false }

        var request = URLRequest(url: Self.deviceCodeEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let body = [
            "client_id": Self.oidcClientID,
            "scope": Self.defaultScopes
        ]
        request.httpBody = formEncode(body).data(using: .utf8)

        do {
            let (data, response) = try await UnpinnedSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let msg = String(data: data, encoding: .utf8) ?? "device code request failed"
                lastError = "SuperGrok sign-in failed: \(msg)"
                return
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let deviceCode = json["device_code"] as? String,
                  let userCode = json["user_code"] as? String,
                  let verification = (json["verification_uri"] as? String).flatMap(URL.init(string:))
            else {
                lastError = "SuperGrok sign-in returned an unexpected response"
                return
            }
            let complete = (json["verification_uri_complete"] as? String).flatMap(URL.init(string:))
            let expiresIn = (json["expires_in"] as? Int) ?? 1800
            let interval = max(3, (json["interval"] as? Int) ?? 5)
            let presentation = DeviceAuthPresentation(
                userCode: userCode,
                verificationURL: verification,
                verificationURLComplete: complete,
                expiresAt: Date().addingTimeInterval(TimeInterval(expiresIn))
            )
            deviceAuth = presentation
            openURL(complete ?? verification)
            startPolling(deviceCode: deviceCode, interval: interval, expiresAt: presentation.expiresAt)
        } catch {
            lastError = "SuperGrok sign-in error: \(error.localizedDescription)"
        }
    }

    func cancelDevicePolling() {
        pollTask?.cancel()
        pollTask = nil
        deviceAuth = nil
    }

    /// Import session from Grok Build’s `~/.grok/auth.json` (macOS).
    /// - Parameter quiet: when true, missing file is not reported as an error (startup auto-import).
    @discardableResult
    func importFromGrokCLIAuthFile(quiet: Bool = false) -> Bool {
        // Screenshot mode: never read the REAL ~/.grok/auth.json
        // (homeDirectoryForCurrentUser ignores a HOME override) — this is the
        // same gate AriApp applies at launch, kept here so no caller can skip it.
        if AriScreenshotMode.isActive { return false }
        #if os(macOS)
        let path = grokCLIAuthPath()
        guard FileManager.default.fileExists(atPath: path.path) else {
            if !quiet {
                lastError = "No Grok Build session found at ~/.grok/auth.json. Run `grok login` first."
            }
            return false
        }
        do {
            let data = try Data(contentsOf: path)
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                if !quiet { lastError = "Could not parse ~/.grok/auth.json" }
                return false
            }
            // Keys look like "https://auth.x.ai::client_id"
            for (_, value) in root {
                guard let entry = value as? [String: Any] else { continue }
                let access = (entry["key"] as? String) ?? (entry["access_token"] as? String)
                guard let access, !access.isEmpty else { continue }
                let refresh = entry["refresh_token"] as? String
                let email = entry["email"] as? String
                let clientID = (entry["oidc_client_id"] as? String) ?? Self.oidcClientID
                let issuer = (entry["oidc_issuer"] as? String) ?? Self.oidcIssuer
                let expiresAt = parseExpiresAt(entry["expires_at"] as? String)
                persistSession(StoredSession(
                    accessToken: access,
                    refreshToken: refresh,
                    expiresAt: expiresAt,
                    email: email,
                    clientID: clientID,
                    issuer: issuer
                ))
                preferSuperGrokOAuth = true
                lastError = nil
                return true
            }
            if !quiet { lastError = "No usable SuperGrok session in ~/.grok/auth.json" }
            return false
        } catch {
            if !quiet { lastError = "Failed to read Grok Build auth: \(error.localizedDescription)" }
            return false
        }
        #else
        if !quiet {
            lastError = "Import from Grok Build is available on Mac. On iOS, use Sign in with SuperGrok or sync via iCloud Keychain from a signed-in Mac."
        }
        return false
        #endif
    }

    /// Launch `grok login --oauth` when the Grok CLI is installed (macOS), then import.
    func signInViaGrokCLI() async {
        #if os(macOS)
        isAuthenticating = true
        lastError = nil
        defer { isAuthenticating = false }

        let candidates = [
            NSHomeDirectory() + "/.grok/bin/grok",
            "/usr/local/bin/grok",
            "/opt/homebrew/bin/grok"
        ]
        guard let binary = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            lastError = "Grok CLI not found. Use “Sign in with SuperGrok” (device code) or install Grok Build."
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["login", "--oauth"]
        let errPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = Pipe()
        do {
            try process.run()
            // User completes browser login; wait up to 3 minutes
            let deadline = Date().addingTimeInterval(180)
            while process.isRunning && Date() < deadline {
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            if process.isRunning {
                process.terminate()
                lastError = "Grok login timed out"
                return
            }
            if importFromGrokCLIAuthFile() {
                lastError = nil
            } else if lastError == nil {
                lastError = "Grok login finished but no session was imported"
            }
        } catch {
            lastError = "Could not launch grok login: \(error.localizedDescription)"
        }
        #else
        lastError = "Grok CLI login is macOS-only. Use device-code SuperGrok sign-in on iOS."
        #endif
    }

    /// Clear Ari’s SuperGrok session (does not delete ~/.grok/auth.json).
    func signOutSuperGrok() {
        cancelDevicePolling()
        keychain.delete(forKey: KeychainManager.grokOAuthAccessToken)
        keychain.delete(forKey: KeychainManager.grokOAuthRefreshToken)
        keychain.delete(forKey: KeychainManager.grokOAuthExpiresAt)
        keychain.delete(forKey: KeychainManager.grokOAuthEmail)
        keychain.delete(forKey: KeychainManager.grokOAuthClientID)
        keychain.delete(forKey: KeychainManager.grokOAuthIssuer)
        accountEmail = nil
        expiresAt = nil
        isSignedInWithSuperGrok = false
        lastError = nil
    }

    func reloadFromKeychain() {
        let session = loadSession()
        accountEmail = session?.email
        expiresAt = session?.expiresAt
        isSignedInWithSuperGrok = session.map { !$0.accessToken.isEmpty } ?? false
    }

    // MARK: - Refresh

    @discardableResult
    func refreshSessionIfNeeded(force: Bool) async -> String? {
        if AriScreenshotMode.isActive { return nil }   // no session, no network
        guard var session = loadSession(), !session.accessToken.isEmpty else { return nil }

        let needsRefresh: Bool = {
            if force { return true }
            guard let exp = session.expiresAt else { return false }
            return exp.timeIntervalSinceNow < Self.earlyRefreshSkew
        }()

        if !needsRefresh {
            return session.accessToken
        }

        guard let refresh = session.refreshToken, !refresh.isEmpty else {
            // No refresh token — return access if still valid
            if let exp = session.expiresAt, exp <= Date() { return nil }
            return session.accessToken
        }

        isRefreshing = true
        defer { isRefreshing = false }

        var request = URLRequest(url: Self.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let body = [
            "grant_type": "refresh_token",
            "refresh_token": refresh,
            "client_id": session.clientID.isEmpty ? Self.oidcClientID : session.clientID
        ]
        request.httpBody = formEncode(body).data(using: .utf8)

        do {
            let (data, response) = try await UnpinnedSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let access = json["access_token"] as? String, !access.isEmpty
            else {
                let msg = String(data: data, encoding: .utf8) ?? "refresh failed"
                lastError = "SuperGrok token refresh failed: \(msg)"
                if let exp = session.expiresAt, exp > Date() {
                    return session.accessToken
                }
                return nil
            }
            session.accessToken = access
            if let newRefresh = json["refresh_token"] as? String, !newRefresh.isEmpty {
                session.refreshToken = newRefresh
            }
            if let expiresIn = json["expires_in"] as? Int {
                session.expiresAt = Date().addingTimeInterval(TimeInterval(expiresIn))
            }
            persistSession(session)
            writeBackToGrokCLIAuthFileIfPresent(session)
            lastError = nil
            return access
        } catch {
            lastError = "SuperGrok refresh error: \(error.localizedDescription)"
            if let exp = session.expiresAt, exp > Date() {
                return session.accessToken
            }
            return nil
        }
    }

    // MARK: - Device poll

    private func startPolling(deviceCode: String, interval: Int, expiresAt: Date) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            guard let self else { return }
            var sleepSeconds = interval
            while !Task.isCancelled {
                if Date() >= expiresAt {
                    await MainActor.run {
                        self.lastError = "SuperGrok sign-in code expired. Try again."
                        self.deviceAuth = nil
                    }
                    return
                }
                try? await Task.sleep(nanoseconds: UInt64(sleepSeconds) * Self.devicePollNanosecondsPerSecond)
                if Task.isCancelled { return }

                var request = URLRequest(url: Self.tokenEndpoint)
                request.httpMethod = "POST"
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                let body = [
                    "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
                    "device_code": deviceCode,
                    "client_id": Self.oidcClientID
                ]
                request.httpBody = self.formEncode(body).data(using: .utf8)

                do {
                    let (data, response) = try await UnpinnedSession.shared.data(for: request)
                    guard let http = response as? HTTPURLResponse else { continue }
                    let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

                    if (200..<300).contains(http.statusCode),
                       let access = json?["access_token"] as? String, !access.isEmpty {
                        var session = StoredSession(
                            accessToken: access,
                            refreshToken: json?["refresh_token"] as? String,
                            expiresAt: nil,
                            email: nil,
                            clientID: Self.oidcClientID,
                            issuer: Self.oidcIssuer
                        )
                        if let expiresIn = json?["expires_in"] as? Int {
                            session.expiresAt = Date().addingTimeInterval(TimeInterval(expiresIn))
                        }
                        // Best-effort userinfo for email
                        if let email = await self.fetchEmail(accessToken: access) {
                            session.email = email
                        }
                        await MainActor.run {
                            self.persistSession(session)
                            self.preferSuperGrokOAuth = true
                            self.deviceAuth = nil
                            self.lastError = nil
                            self.writeBackToGrokCLIAuthFileIfPresent(session)
                        }
                        return
                    }

                    let err = (json?["error"] as? String) ?? ""
                    if err == "authorization_pending" {
                        continue
                    }
                    if err == "slow_down" {
                        sleepSeconds += 5
                        continue
                    }
                    if err == "expired_token" || err == "access_denied" {
                        await MainActor.run {
                            self.lastError = err == "access_denied"
                                ? "SuperGrok sign-in was denied"
                                : "SuperGrok sign-in code expired"
                            self.deviceAuth = nil
                        }
                        return
                    }
                    // Other errors — surface once and stop
                    if !err.isEmpty {
                        await MainActor.run {
                            self.lastError = "SuperGrok sign-in: \(err)"
                            self.deviceAuth = nil
                        }
                        return
                    }
                } catch {
                    // transient — keep polling until expiry
                    continue
                }
            }
        }
    }

    private func fetchEmail(accessToken: String) async -> String? {
        guard let url = URL(string: "https://auth.x.ai/oauth2/userinfo") else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await UnpinnedSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            return json["email"] as? String
        } catch {
            return nil
        }
    }

    // MARK: - Persistence

    private func loadSession() -> StoredSession? {
        // Screenshot mode: no session and no keychain — the Grok section
        // renders its "console API key" state from the demo key instead.
        if AriScreenshotMode.isActive { return nil }
        guard let access = keychain.getString(forKey: KeychainManager.grokOAuthAccessToken), !access.isEmpty else {
            return nil
        }
        let refresh = keychain.getString(forKey: KeychainManager.grokOAuthRefreshToken)
        let email = keychain.getString(forKey: KeychainManager.grokOAuthEmail)
        let clientID = keychain.getString(forKey: KeychainManager.grokOAuthClientID) ?? Self.oidcClientID
        let issuer = keychain.getString(forKey: KeychainManager.grokOAuthIssuer) ?? Self.oidcIssuer
        let expiresAt = parseExpiresAt(keychain.getString(forKey: KeychainManager.grokOAuthExpiresAt))
        return StoredSession(
            accessToken: access,
            refreshToken: refresh,
            expiresAt: expiresAt,
            email: email,
            clientID: clientID,
            issuer: issuer
        )
    }

    private func persistSession(_ session: StoredSession) {
        if AriScreenshotMode.isActive { return }
        keychain.setString(session.accessToken, forKey: KeychainManager.grokOAuthAccessToken)
        if let refresh = session.refreshToken, !refresh.isEmpty {
            keychain.setString(refresh, forKey: KeychainManager.grokOAuthRefreshToken)
        }
        if let exp = session.expiresAt {
            keychain.setString(iso8601(exp), forKey: KeychainManager.grokOAuthExpiresAt)
        }
        if let email = session.email {
            keychain.setString(email, forKey: KeychainManager.grokOAuthEmail)
        }
        keychain.setString(session.clientID, forKey: KeychainManager.grokOAuthClientID)
        keychain.setString(session.issuer, forKey: KeychainManager.grokOAuthIssuer)
        accountEmail = session.email
        expiresAt = session.expiresAt
        isSignedInWithSuperGrok = true
    }

    /// Keep Grok Build in sync when we refresh (macOS only).
    private func writeBackToGrokCLIAuthFileIfPresent(_ session: StoredSession) {
        if AriScreenshotMode.isActive { return }
        #if os(macOS)
        let path = grokCLIAuthPath()
        guard FileManager.default.fileExists(atPath: path.path) else { return }
        do {
            let data = try Data(contentsOf: path)
            guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let entryKey = "\(session.issuer)::\(session.clientID)"
            var entry = (root[entryKey] as? [String: Any]) ?? [:]
            entry["key"] = session.accessToken
            if let refresh = session.refreshToken { entry["refresh_token"] = refresh }
            if let exp = session.expiresAt { entry["expires_at"] = iso8601(exp) }
            entry["auth_mode"] = "oidc"
            entry["oidc_client_id"] = session.clientID
            entry["oidc_issuer"] = session.issuer
            if let email = session.email { entry["email"] = email }
            root[entryKey] = entry
            let out = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
            try out.write(to: path, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        } catch {
            // Non-fatal — Ari's keychain is source of truth for Ari
            print("[GrokAuthService] Could not write back to ~/.grok/auth.json: \(error)")
        }
        #endif
    }

    #if os(macOS)
    private func grokCLIAuthPath() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".grok")
            .appendingPathComponent("auth.json")
    }
    #endif

    // MARK: - Helpers

    private func formEncode(_ fields: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return fields.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }

    private func parseExpiresAt(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: raw) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: raw) { return d }
        // Grok sometimes writes "2026-07-22T00:54:03.580842Z" (microseconds)
        let trimmed: String = {
            if raw.hasSuffix("Z"), let dot = raw.firstIndex(of: ".") {
                let prefix = raw[..<dot]
                // keep millis
                let frac = raw[raw.index(after: dot)..<raw.index(before: raw.endIndex)]
                let millis = frac.prefix(3)
                return "\(prefix).\(millis)Z"
            }
            return raw
        }()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso.date(from: trimmed)
    }

    private func iso8601(_ date: Date) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso.string(from: date)
    }

    private func openURL(_ url: URL) {
        if let opener = Self.urlOpenerOverride {
            opener(url)
            return
        }
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #elseif canImport(UIKit)
        UIApplication.shared.open(url)
        #endif
    }
}

// MARK: - Global resolver (nonisolated-friendly wrappers)

enum GrokCredentialResolver {
    /// Sync credential for existing call sites. SuperGrok session (if preferred) then API key.
    nonisolated static func bearerTokenSync() -> String? {
        resolveSyncFromKeychain()
    }

    /// True if SuperGrok session and/or console API key is present.
    nonisolated static func hasCredentials() -> Bool {
        let kc = KeychainManager.shared
        if let access = kc.getString(forKey: KeychainManager.grokOAuthAccessToken), !access.isEmpty {
            return true
        }
        if let key = kc.getString(forKey: KeychainManager.grokAPIKey), !key.isEmpty {
            return true
        }
        return false
    }

    nonisolated private static func resolveSyncFromKeychain() -> String? {
        let preferOAuth: Bool = {
            if UserDefaults.standard.object(forKey: "Grok_Prefer_SuperGrok_OAuth") == nil { return true }
            return UserDefaults.standard.bool(forKey: "Grok_Prefer_SuperGrok_OAuth")
        }()
        let superGrokOnly = UserDefaults.standard.bool(forKey: "Grok_SuperGrok_Only_No_API_Key")
        let kc = KeychainManager.shared

        if preferOAuth || superGrokOnly {
            if let access = kc.getString(forKey: KeychainManager.grokOAuthAccessToken), !access.isEmpty {
                if let expRaw = kc.getString(forKey: KeychainManager.grokOAuthExpiresAt),
                   let exp = parseExpires(expRaw), exp <= Date() {
                    // expired — fall through unless SuperGrok-only
                } else {
                    return access
                }
            }
            if superGrokOnly { return nil }
        }
        if superGrokOnly { return nil }
        if let key = kc.getString(forKey: KeychainManager.grokAPIKey), !key.isEmpty {
            return key
        }
        if let access = kc.getString(forKey: KeychainManager.grokOAuthAccessToken), !access.isEmpty {
            if let expRaw = kc.getString(forKey: KeychainManager.grokOAuthExpiresAt),
               let exp = parseExpires(expRaw), exp <= Date() {
                return nil
            }
            return access
        }
        return nil
    }

    nonisolated private static func parseExpires(_ raw: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: raw) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: raw) { return d }
        // Microseconds from Grok Build: trim to millis
        if raw.hasSuffix("Z"), let dot = raw.firstIndex(of: ".") {
            let prefix = raw[..<dot]
            let frac = raw[raw.index(after: dot)..<raw.index(before: raw.endIndex)]
            let millis = frac.prefix(3)
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return iso.date(from: "\(prefix).\(millis)Z")
        }
        return nil
    }

    /// Async resolve with refresh. Call from request paths when possible.
    @MainActor
    static func bearerToken() async -> String? {
        await GrokAuthService.shared.resolveBearerToken()
    }
}

// MARK: - Settings UI

/// SuperGrok OAuth controls for Settings → Cloud Providers (iOS + macOS).
struct GrokSuperGrokAuthSection: View {
    @ObservedObject private var auth = GrokAuthService.shared
    @State private var copiedCode = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "person.badge.key.fill")
                    .foregroundColor(.purple)
                Text("SuperGrok (subscription)")
                    .font(.subheadline.weight(.semibold))
                Spacer()
            }

            Text("Sign in with SuperGrok / X Premium+ to use Grok on your subscription. Session tokens stay in iCloud Keychain and refresh automatically. A console API key is optional.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Toggle("Prefer SuperGrok session over API key", isOn: $auth.preferSuperGrokOAuth)
                .font(.caption)
                .disabled(auth.superGrokOnly)

            Toggle("SuperGrok only (never use console API key)", isOn: $auth.superGrokOnly)
                .font(.caption)
                .onChange(of: auth.superGrokOnly) { _, on in
                    if on { auth.preferSuperGrokOAuth = true }
                }

            HStack(spacing: 6) {
                Image(systemName: auth.isSignedInWithSuperGrok ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(auth.isSignedInWithSuperGrok ? .green : .secondary)
                Text(auth.statusSummary)
                    .font(.caption)
                    .foregroundColor(auth.isSignedInWithSuperGrok ? .primary : .secondary)
                if auth.isRefreshing {
                    ProgressView().scaleEffect(0.6)
                }
            }

            if let device = auth.deviceAuth {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Enter this code in your browser:")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    HStack {
                        Text(device.userCode)
                            .font(.title3.monospaced().weight(.bold))
                            .textSelection(.enabled)
                        Button {
                            #if os(macOS)
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(device.userCode, forType: .string)
                            #else
                            UIPasteboard.general.string = device.userCode
                            #endif
                            copiedCode = true
                        } label: {
                            Image(systemName: copiedCode ? "checkmark" : "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                    }
                    Button("Open verification page") {
                        #if os(macOS)
                        NSWorkspace.shared.open(device.verificationURLComplete ?? device.verificationURL)
                        #else
                        UIApplication.shared.open(device.verificationURLComplete ?? device.verificationURL)
                        #endif
                    }
                    .font(.caption)
                    Button("Cancel", role: .cancel) {
                        auth.cancelDevicePolling()
                    }
                    .font(.caption)
                }
                .padding(8)
                .background(Color.purple.opacity(0.08))
                .cornerRadius(8)
            }

            HStack(spacing: 10) {
                Button {
                    Task { await auth.startDeviceCodeSignIn() }
                } label: {
                    if auth.isAuthenticating && auth.deviceAuth == nil {
                        ProgressView().scaleEffect(0.7)
                    }
                    Text(auth.isSignedInWithSuperGrok ? "Re-authenticate" : "Sign in with SuperGrok")
                }
                .buttonStyle(.borderedProminent)
                .tint(.purple)
                .disabled(auth.isAuthenticating)

                #if os(macOS)
                Button("Import Grok Build") {
                    _ = auth.importFromGrokCLIAuthFile()
                }
                .buttonStyle(.bordered)
                .disabled(auth.isAuthenticating)

                Button("grok login") {
                    Task { await auth.signInViaGrokCLI() }
                }
                .buttonStyle(.bordered)
                .disabled(auth.isAuthenticating)
                .help("Runs `grok login --oauth` then imports ~/.grok/auth.json")
                #endif

                if auth.isSignedInWithSuperGrok {
                    Button("Sign out", role: .destructive) {
                        auth.signOutSuperGrok()
                    }
                    .buttonStyle(.bordered)
                }
            }
            .font(.caption)

            if let err = auth.lastError, !err.isEmpty {
                Text(err)
                    .font(.caption2)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            #if os(macOS)
            Text("Tip: if you already use Grok Build, “Import Grok Build” reuses ~/.grok/auth.json.")
                .font(.caption2)
                .foregroundColor(.secondary)
            #else
            Text("Tip: sign in once on Mac with iCloud Keychain sync, or use device-code sign-in here.")
                .font(.caption2)
                .foregroundColor(.secondary)
            #endif
        }
    }
}
