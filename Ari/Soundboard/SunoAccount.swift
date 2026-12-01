//
//  SunoAccount.swift
//  Ari
//
//  The person's own Suno account, through Suno's official connector (MCP).
//  Songs made here use their Suno credits and land in their Suno library.
//
//  Every way to Suno goes through this file, so that is where Fortress Mode is
//  enforced. Nothing here is given a conversation: only what is typed into
//  Soundboard is ever sent.
//

import AuthenticationServices
import Combine
import Foundation
import Security
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Where the sign-in is kept.
protocol SunoSessionStoring {
    func load() -> MCPOAuthSession?
    func save(_ session: MCPOAuthSession) -> Bool
    func delete()
}

/// This device only. A refresh token can be replaced each time it is used, so
/// two devices sharing one through iCloud Keychain would sign each other out.
struct SunoKeychainStore: SunoSessionStoring {
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.blaineam.Ari.suno",
         kSecAttrAccount as String: "session",
         kSecUseDataProtectionKeychain as String: true]
    }

    func load() -> MCPOAuthSession? {
        var search = query
        search[kSecReturnData as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: AnyObject?
        guard SecItemCopyMatching(search as CFDictionary, &found) == errSecSuccess,
              let data = found as? Data else { return nil }
        return try? JSONDecoder().decode(MCPOAuthSession.self, from: data)
    }

    func save(_ session: MCPOAuthSession) -> Bool {
        guard let data = try? JSONEncoder().encode(session) else { return false }
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return true }
        guard update == errSecItemNotFound else { return false }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    func delete() { SecItemDelete(query as CFDictionary) }
}

@MainActor
final class SunoAccount: ObservableObject {

    static let shared = SunoAccount()

    nonisolated static let endpoint = URL(string: "https://api.suno.com/mcp")!

    struct Environment {
        var store: SunoSessionStoring
        var oauth: MCPOAuth
        var authorize: MCPOAuth.Authorizer
        var isFortressEnabled: () -> Bool
        var makeClient: (MCPServerConfig, @escaping (Bool) async throws -> String) -> MCPClient

        static var live: Environment {
            Environment(
                store: SunoKeychainStore(),
                oauth: MCPOAuth(),
                authorize: { try await SunoWebSignIn.shared.open($0, receiver: $1) },
                isFortressEnabled: { FortressMode.shared.isEnabled },
                makeClient: { MCPClient(config: $0, urlSessionConfiguration: .ephemeral, tokenProvider: $1) }
            )
        }
    }

    enum Failure: LocalizedError, Equatable {
        case fortressMode
        case notSignedIn
        case couldNotSave

        var errorDescription: String? {
            switch self {
            case .fortressMode: return String(localized: "Fortress Mode is on, so Suno is off.")
            case .notSignedIn: return String(localized: "Connect your Suno account first.")
            case .couldNotSave: return String(localized: "The sign-in could not be saved to the Keychain.")
            }
        }
    }

    @Published private(set) var isSignedIn = false
    @Published private(set) var isBusy = false
    @Published var problem: String?

    private let environment: Environment
    private var client: MCPClient?
    /// One refresh at a time: using a refresh token twice can revoke it.
    private var refreshing: Task<String, Error>?

    init(environment: Environment = .live) {
        self.environment = environment
    }

    var isBlockedByFortressMode: Bool { environment.isFortressEnabled() }

    func reload() {
        isSignedIn = environment.store.load()?.isFor(Self.endpoint) == true
    }

    func signIn() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            guard !isBlockedByFortressMode else { throw Failure.fortressMode }
            let session = try await environment.oauth.signIn(to: Self.endpoint,
                                                             authorize: environment.authorize)
            guard environment.store.save(session) else { throw Failure.couldNotSave }
            isSignedIn = true
            problem = nil
        } catch MCPOAuthError.cancelled {
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    /// Forgets the sign-in here first, so disconnecting works with no network.
    func signOut() async {
        let old = environment.store.load()
        environment.store.delete()
        refreshing?.cancel()
        refreshing = nil
        client = nil
        isSignedIn = false
        problem = nil
        if let old, !isBlockedByFortressMode { await environment.oauth.revoke(old) }
    }

    /// A token that will still be good when it arrives.
    func accessToken(forceRefresh: Bool) async throws -> String {
        guard !isBlockedByFortressMode else { throw Failure.fortressMode }
        guard let session = environment.store.load(), session.isFor(Self.endpoint) else {
            isSignedIn = false
            throw Failure.notSignedIn
        }
        guard forceRefresh || session.needsRefresh() else { return session.accessToken }
        if let refreshing { return try await refreshing.value }
        let task = Task { [environment] () throws -> String in
            let new = try await environment.oauth.refresh(session)
            // Disconnected while this was away: do not bring the sign-in back.
            try Task.checkCancellation()
            guard environment.store.save(new) else { throw Failure.couldNotSave }
            return new.accessToken
        }
        refreshing = task
        defer { refreshing = nil }
        do {
            return try await task.value
        } catch MCPOAuthError.signInExpired {
            environment.store.delete()
            client = nil
            isSignedIn = false
            throw MCPOAuthError.signInExpired
        }
    }

    /// The connection, made when first needed.
    func connectedClient() async throws -> MCPClient {
        guard !isBlockedByFortressMode else { throw Failure.fortressMode }
        if let client, client.state == .connected { return client }
        let made = environment.makeClient(MCPServerConfig(name: "Suno", endpoint: Self.endpoint)) {
            [weak self] force in
            guard let self else { throw Failure.notSignedIn }
            return try await self.accessToken(forceRefresh: force)
        }
        try await made.connect()
        client = made
        return made
    }

    /// What Suno offers, as text with no account details or tokens in it.
    /// Soundboard's song controls are built from this.
    func toolDescription() async throws -> String {
        let client = try await connectedClient()
        return client.tools.map { tool in
            var lines = ["\(tool.name): \(tool.description ?? "")"]
            let required = Set(tool.inputSchema?.required ?? [])
            for (name, property) in (tool.inputSchema?.properties ?? [:]).sorted(by: { $0.key < $1.key }) {
                let choices = property.enumValues.map { " [\($0.joined(separator: ", "))]" } ?? ""
                lines.append("  \(name)\(required.contains(name) ? "*" : ""): \(property.type ?? "?")\(choices) \(property.description ?? "")")
            }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }
}

/// Suno's own sign-in page in the system's authentication sheet. Ari never
/// sees what is typed into it.
@MainActor
final class SunoWebSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = SunoWebSignIn()
    private var current: ASWebAuthenticationSession?

    /// The reply arrives at `receiver`, not through the sheet, so whichever
    /// finishes first ends the other: a reply closes the sheet, and closing
    /// the sheet stops the wait.
    func open(_ page: URL, receiver: MCPLoopbackReceiver) async throws -> URL {
        var sheetError: Error?
        // The system requires a scheme here; nothing is ever sent to it.
        let session = ASWebAuthenticationSession(url: page, callbackURLScheme: "ari") { _, error in
            if (error as? ASWebAuthenticationSessionError)?.code != .canceledLogin {
                sheetError = error
            }
            receiver.stop()
        }
        session.presentationContextProvider = self
        current = session
        defer {
            session.cancel()
            current = nil
        }
        guard session.start() else { throw MCPOAuthError.cancelled }
        do {
            return try await receiver.callback()
        } catch {
            throw sheetError ?? error
        }
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            #if os(macOS)
            return NSApplication.shared.keyWindow ?? ASPresentationAnchor()
            #else
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            if let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) { return window }
            // The sheet is only ever asked for from a visible Soundboard, so
            // there is a scene to hang it on.
            return ASPresentationAnchor(windowScene: scenes[0])
            #endif
        }
    }
}
