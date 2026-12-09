//
//  GitCredentialStore.swift
//  Ari
//
//  Per-host PAT storage for github / gitlab / bitbucket / gitea, plus the
//  user's git identity (name + email).
//
//  PATs live in iCloud Keychain so they roam alongside the user's Apple ID —
//  signing into Ari on a new Mac or iPhone picks them up automatically.
//  Identity (name + email) lives in NSUbiquitousKeyValueStore so it syncs
//  cross-device too.
//
//  Pattern lifted from Enter Space's GitCredentialStore / GitIdentityStore
//  with Ari's bundle id + service keys.
//

import Foundation
import Security

public enum GitHostKind: String, CaseIterable, Identifiable, Codable {
    case github
    case gitlab
    case bitbucket
    case gitea
    case other

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .github: return "GitHub"
        case .gitlab: return "GitLab"
        case .bitbucket: return "Bitbucket"
        case .gitea: return "Gitea"
        case .other: return "Other"
        }
    }

    /// Username portion to embed in HTTPS URLs alongside the token. Most hosts
    /// accept a generic placeholder; bitbucket needs `x-token-auth`.
    public var tokenUsername: String {
        switch self {
        case .github: return "oauth2"
        case .gitlab: return "oauth2"
        case .bitbucket: return "x-token-auth"
        case .gitea: return "oauth2"
        case .other: return "oauth2"
        }
    }

    public static func detect(host: String) -> GitHostKind {
        let h = host.lowercased()
        if h.contains("github") { return .github }
        if h.contains("gitlab") { return .gitlab }
        if h.contains("bitbucket") { return .bitbucket }
        if h.contains("gitea") || h.contains("codeberg") { return .gitea }
        return .other
    }
}

@MainActor
public final class GitCredentialStore: ObservableObject {

    public static let shared = GitCredentialStore()

    // Screenshot mode (`-AriScreenshotMode`) never reaches SecItem*: the four
    // keychain functions below report "nothing stored" and drop writes — see
    // KeychainManager for the why.

    private let service = "com.blainemiller.Ari.git-pat"
    private let sshPrefDefaultsKey = "Ari.git.ssh-key-id-by-repo"

    /// Bumps so observers re-render when stored hosts change (the Keychain has
    /// no change notification, so callers post this manually after set/delete).
    @Published public private(set) var changeToken: Int = 0

    private init() {}

    /// Under XCTest the PATs live in this dictionary instead of the keychain,
    /// so AriTests can never read or overwrite the owner's real Git tokens.
    /// Nil in production (and in screenshot mode, which stores nothing).
    private var testItems: [String: Data]? =
        (AriScreenshotMode.isRunningTests && !AriScreenshotMode.isActive) ? [:] : nil

    // MARK: - PATs (per host)

    public func setToken(_ token: String, host: String) throws {
        guard !token.isEmpty else {
            try deleteToken(host: host)
            return
        }
        let data = Data(token.utf8)
        try store(data: data, account: host)
        changeToken &+= 1
    }

    public func token(host: String) -> String? {
        guard let data = read(account: host) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func deleteToken(host: String) throws {
        try delete(account: host)
        changeToken &+= 1
    }

    public func storedHosts() -> [String] {
        if AriScreenshotMode.isActive { return [] }
        if let testItems { return testItems.keys.sorted() }
        // Match BOTH synced and local items so the list shows everything
        // available to the user (iCloud-roamed entries + legacy locals).
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { return [] }
        // Deduplicate by account in case a host appears both synced and local.
        var seen: Set<String> = []
        var hosts: [String] = []
        for item in items {
            if let acct = item[kSecAttrAccount as String] as? String,
               !seen.contains(acct) {
                seen.insert(acct)
                hosts.append(acct)
            }
        }
        return hosts.sorted()
    }

    // MARK: - SSH key pin per repo

    public func sshKeyId(forRepoPath repoPath: String) -> UUID? {
        guard let dict = UserDefaults.standard.dictionary(forKey: sshPrefDefaultsKey) as? [String: String] else {
            return nil
        }
        guard let raw = dict[repoPath] else { return nil }
        return UUID(uuidString: raw)
    }

    public func setSSHKeyId(_ id: UUID?, forRepoPath repoPath: String) {
        var dict = (UserDefaults.standard.dictionary(forKey: sshPrefDefaultsKey) as? [String: String]) ?? [:]
        if let id {
            dict[repoPath] = id.uuidString
        } else {
            dict.removeValue(forKey: repoPath)
        }
        UserDefaults.standard.set(dict, forKey: sshPrefDefaultsKey)
        changeToken &+= 1
    }

    // MARK: - URL rewriting

    /// If `originalURL` is an HTTPS URL whose host has a stored PAT, returns a
    /// URL with the token embedded so libgit2's HTTPS remote can authenticate
    /// without prompting. Otherwise returns nil and the caller leaves the URL
    /// untouched.
    public func httpsURLWithToken(for originalURL: String) -> String? {
        guard let parsed = URL(string: originalURL),
              let scheme = parsed.scheme?.lowercased(),
              // A PAT goes out as HTTP Basic credentials. Over plain http any
              // on-path device can read it, and a remote URL is repository
              // configuration, so it is only attached to https (or to http on the user's own LAN, for a self-hosted server).
              scheme == "https" || (scheme == "http" && parsed.host.map(SandboxedBrowserManager.isPrivateOrLocalNetworkHost) == true),
              let host = parsed.host,
              let token = token(host: host) else {
            return nil
        }
        let kind = GitHostKind.detect(host: host)
        let user = kind.tokenUsername
        let escaped = token.addingPercentEncoding(withAllowedCharacters: .urlPasswordAllowed) ?? token
        var components = URLComponents(url: parsed, resolvingAgainstBaseURL: false)
        components?.user = user
        components?.percentEncodedPassword = escaped
        return components?.url?.absoluteString
    }

    public nonisolated static func isSSHRemote(_ urlString: String) -> Bool {
        let s = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("git@") { return true }
        if s.hasPrefix("ssh://") { return true }
        return false
    }

    public nonisolated static func host(for urlString: String) -> String? {
        let s = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        // scp-style git@host:owner/repo.git → host is between "git@" and ":"
        if s.hasPrefix("git@"), let colonIdx = s.firstIndex(of: ":") {
            let hostStart = s.index(s.startIndex, offsetBy: "git@".count)
            guard hostStart < colonIdx else { return nil }
            let hostPart = String(s[hostStart..<colonIdx])
            return hostPart.isEmpty ? nil : hostPart
        }
        return URL(string: s)?.host
    }

    // MARK: - Keychain helpers

    private func store(data: Data, account: String) throws {
        if AriScreenshotMode.isActive { return }
        if testItems != nil { testItems?[account] = data; return }
        try? delete(account: account)
        // iCloud Keychain sync: kSecAttrAccessibleAfterFirstUnlock is the
        // most permissive accessible class that's compatible with
        // kSecAttrSynchronizable. PATs need to roam to the user's other
        // Apple devices automatically. If sync fails (errSecMissingEntitlement
        // = -34018), retry as a device-local item so the feature still works
        // on machines without iCloud Keychain configured.
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            kSecAttrSynchronizable as String: true
        ]
        var status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecMissingEntitlement || status == -34018 {
            print("⚠️ GitCredentialStore: iCloud Keychain unavailable — storing PAT locally")
            query[kSecAttrSynchronizable as String] = false
            query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(query as CFDictionary, nil)
        }
        if status != errSecSuccess {
            throw NSError(domain: "GitCredentialStore", code: Int(status))
        }
    }

    private func read(account: String) -> Data? {
        if AriScreenshotMode.isActive { return nil }
        if let testItems { return testItems[account] }
        // kSecAttrSynchronizableAny lets the search find BOTH iCloud-synced
        // and device-local items, so reads work whether the PAT was set
        // by this device or pulled from iCloud Keychain from another one.
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        if status != errSecSuccess { return nil }
        return result as? Data
    }

    private func delete(account: String) throws {
        if AriScreenshotMode.isActive { return }
        if testItems != nil { testItems?[account] = nil; return }
        // Delete both iCloud-synced AND device-local copies. After flipping
        // sync on, a user might still have a legacy local PAT from a build
        // where sync was off — only matching both shapes guarantees we wipe
        // it fully.
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw NSError(domain: "GitCredentialStore", code: Int(status))
        }
    }
}

// MARK: - Git Author Identity

/// Sendable value snapshot of the git author identity. Declared at the top
/// level (NOT nested inside `GitIdentityStore`) so it doesn't inherit the
/// store's `@MainActor` isolation — that would block passing it through
/// `nonisolated` SwiftGitX closures from a Task.
public struct GitIdentitySnapshot: Sendable {
    public let name: String
    public let email: String
    public var isComplete: Bool { !name.isEmpty && !email.isEmpty }
}

/// Global git author identity (name + email) shared across every repo Ari
/// touches. libgit2's commit creation needs `user.name` / `user.email` on
/// the repo's config; on a fresh iOS-side repo neither exists. We
/// materialise this identity into the repo's local `.git/config` immediately
/// before each commit so SwiftGitX's commit path succeeds without forcing
/// the user to drop into a terminal.
///
/// Stored in NSUbiquitousKeyValueStore so the identity (name + email)
/// syncs across the user's Apple devices automatically. Falls back to
/// UserDefaults when iCloud KVS is unavailable (e.g. simulator without
/// iCloud account, or first launch before the initial sync lands).
/// Name + email get baked into every commit anyway — they aren't credentials,
/// they're attribution metadata you want consistent across every device
/// you might commit from.
@MainActor
public final class GitIdentityStore: ObservableObject {
    public static let shared = GitIdentityStore()

    private let nameKey = "Ari.git.identity.name"
    private let emailKey = "Ari.git.identity.email"

    @Published public var name: String {
        didSet { writeBack(name, forKey: nameKey) }
    }
    @Published public var email: String {
        didSet { writeBack(email, forKey: emailKey) }
    }

    private init() {
        // Prefer iCloud KVS — it carries the latest cross-device value.
        // Fall back to UserDefaults if KVS hasn't synced yet on this device.
        let kvs = NSUbiquitousKeyValueStore.default
        self.name = kvs.string(forKey: nameKey)
            ?? UserDefaults.standard.string(forKey: nameKey)
            ?? ""
        self.email = kvs.string(forKey: emailKey)
            ?? UserDefaults.standard.string(forKey: emailKey)
            ?? ""

        // Listen for external KVS changes (e.g. another device updated the
        // identity) so we mirror them into @Published immediately.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(externalKVSChange(_:)),
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: kvs
        )
        kvs.synchronize()
    }

    private func writeBack(_ value: String, forKey key: String) {
        let kvs = NSUbiquitousKeyValueStore.default
        kvs.set(value, forKey: key)
        kvs.synchronize()
        // Belt-and-suspenders local mirror — survives an iCloud account
        // signout / brief KVS outage without losing the user's input.
        UserDefaults.standard.set(value, forKey: key)
    }

    @objc private func externalKVSChange(_ note: Notification) {
        let kvs = NSUbiquitousKeyValueStore.default
        let newName = kvs.string(forKey: nameKey) ?? ""
        let newEmail = kvs.string(forKey: emailKey) ?? ""
        Task { @MainActor in
            if self.name != newName { self.name = newName }
            if self.email != newEmail { self.email = newEmail }
        }
    }

    /// True only when both fields look minimally usable. Empty/whitespace
    /// strings count as missing; we deliberately don't validate email format
    /// (libgit2 accepts anything, and over-validation just frustrates users
    /// with work-internal addresses).
    public var isComplete: Bool {
        !trimmedName.isEmpty && !trimmedEmail.isEmpty
    }

    public var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var trimmedEmail: String {
        email.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var snapshot: GitIdentitySnapshot {
        GitIdentitySnapshot(name: trimmedName, email: trimmedEmail)
    }
}
