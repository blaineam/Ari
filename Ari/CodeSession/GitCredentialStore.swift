//
//  GitCredentialStore.swift
//  Ari
//
//  Per-host PAT storage for github / gitlab / bitbucket / gitea, plus the
//  user's git identity (name + email). PATs live in the device-local Keychain
//  (NOT iCloud-synced) — these tokens are environment-bound credentials.
//  Identity lives in UserDefaults — it's display-level metadata baked into
//  every commit, not a secret.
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

    private let service = "com.blainemiller.Ari.git-pat"
    private let sshPrefDefaultsKey = "Ari.git.ssh-key-id-by-repo"

    /// Bumps so observers re-render when stored hosts change (the Keychain has
    /// no change notification, so callers post this manually after set/delete).
    @Published public private(set) var changeToken: Int = 0

    private init() {}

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
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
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
              scheme == "https" || scheme == "http",
              let host = parsed.host,
              let token = token(host: host) else {
            return nil
        }
        let kind = GitHostKind.detect(host: host)
        let user = kind.tokenUsername
        let escaped = token.addingPercentEncoding(withAllowedCharacters: .urlPasswordAllowed) ?? token
        var components = URLComponents(url: parsed, resolvingAgainstBaseURL: false)
        components?.user = user
        components?.password = escaped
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
        try? delete(account: account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrSynchronizable as String: false
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        if status != errSecSuccess {
            throw NSError(domain: "GitCredentialStore", code: Int(status))
        }
    }

    private func read(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrSynchronizable as String: false
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        if status != errSecSuccess { return nil }
        return result as? Data
    }

    private func delete(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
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
/// Stored in UserDefaults (NOT keychain) — name + email end up baked into
/// every commit anyway and aren't credentials.
@MainActor
public final class GitIdentityStore: ObservableObject {
    public static let shared = GitIdentityStore()

    private let nameKey = "Ari.git.identity.name"
    private let emailKey = "Ari.git.identity.email"

    @Published public var name: String {
        didSet { UserDefaults.standard.set(name, forKey: nameKey) }
    }
    @Published public var email: String {
        didSet { UserDefaults.standard.set(email, forKey: emailKey) }
    }

    private init() {
        self.name = UserDefaults.standard.string(forKey: nameKey) ?? ""
        self.email = UserDefaults.standard.string(forKey: emailKey) ?? ""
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
