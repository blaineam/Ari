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

    /// How Suno's replies are laid out, learned from calls that only read:
    /// field names and kinds of value, never the values. Nothing is made,
    /// downloaded or charged.
    func replyFormat() async throws -> String {
        let client = try await connectedClient()
        var report: [String] = []
        func ask(_ tool: String, _ arguments: [String: Any]) async throws -> MCPToolResult {
            let result = try await client.callTool(name: tool, arguments: arguments)
            report.append("== \(tool)\n" + SunoReplyShape.describe(result))
            return result
        }
        _ = try await ask("account-usage", [:])
        let library = try await ask("library-list", ["limit": 1])
        if let id = SunoReplyShape.firstSongID(in: library) {
            _ = try await ask("audio-retrieve", ["id": id])
            _ = try await ask("audio-wait", ["ids": [id]])
        } else {
            report.append("No song id found, so the song calls were skipped.")
        }
        return report.joined(separator: "\n\n")
    }
}

/// Describes a reply without repeating anything in it, so it can be shared.
enum SunoReplyShape {

    /// Values that are fixed words from the service, not anyone's data.
    private static let shownValues: Set<String> = ["status", "media_type", "type"]
    /// Parts of an address that name a route. Every other part is hidden.
    private static let routeWords: Set<String> = [
        "api", "v0", "v1", "audio", "stream", "song", "songs", "download", "playback",
        "clip", "clips", "image", "video", "assets",
    ]

    static func describe(_ result: MCPToolResult) -> String {
        var lines = ["isError: \(result.isError)"]
        if let structured = result.structured { lines.append("structured: " + shape(structured)) }
        if let meta = result.meta { lines.append("_meta: " + shape(meta)) }
        for item in result.content {
            switch item {
            case .text(let text): lines.append("text: " + textShape(text))
            case .image: lines.append("image")
            case .audio(_, let type): lines.append("audio data: \(type)")
            case .resource(let uri, let text):
                lines.append("resource: \(address(uri)) " + (text.map(textShape) ?? ""))
            case .resourceLink(let uri, _, let type):
                lines.append("link: \(address(uri)) \(type ?? "")")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func textShape(_ text: String) -> String {
        if let object = json(text) { return "JSON " + shape(object) }
        return "plain text, \(text.count) characters"
    }

    private static func json(_ text: String) -> Any? {
        let object = try? JSONSerialization.jsonObject(with: Data(text.utf8))
        return object is [String: Any] || object is [Any] ? object : nil
    }

    static func shape(_ value: Any, key: String = "", depth: Int = 0) -> String {
        guard depth < 6 else { return "…" }
        switch value {
        case let object as [String: Any]:
            let fields = object.keys.sorted().map { name in
                // A key can itself be an id.
                let shown = looksLikeName(name) ? name : "<key>"
                return "\(shown): \(shape(object[name]!, key: name, depth: depth + 1))"
            }
            return "{" + fields.joined(separator: ", ") + "}"
        case let list as [Any]:
            guard let first = list.first else { return "[]" }
            return "[\(list.count) × \(shape(first, key: key, depth: depth + 1))]"
        case let number as NSNumber:
            return CFGetTypeID(number) == CFBooleanGetTypeID() ? "bool" : "number"
        case let text as String:
            if text.contains("://") { return address(text) }
            if shownValues.contains(key), looksLikeName(text) { return "\"\(text)\"" }
            return "string"
        case is NSNull:
            return "null"
        default:
            return "?"
        }
    }

    private static func looksLikeName(_ text: String) -> Bool {
        text.range(of: "^[A-Za-z_./-]{1,40}$", options: .regularExpression) != nil
    }

    /// Scheme, server, route words and file type only. No ids, names or
    /// signed query strings.
    static func address(_ text: String) -> String {
        guard let parts = URLComponents(string: text), let scheme = parts.scheme else { return "address" }
        let path = parts.path.split(separator: "/").map { piece -> String in
            if routeWords.contains(String(piece)) { return String(piece) }
            let type = (String(piece) as NSString).pathExtension.lowercased()
            return ["mp3", "m4a", "wav", "mp4", "m3u8", "jpeg", "jpg", "png", "html"].contains(type)
                ? "….\(type)" : "…"
        }
        return "url \(scheme)://\(parts.host ?? "")/\(path.joined(separator: "/"))"
            + (parts.query == nil ? "" : "?…")
    }

    /// The first song in a library reply, whichever field the list is in.
    static func firstSongID(in result: MCPToolResult) -> String? {
        var objects: [Any] = result.structured.map { [$0] } ?? []
        objects += result.content.compactMap { $0.textValue.flatMap(json) }
        for object in objects {
            let list = (object as? [Any])
                ?? ["items", "data", "clips", "songs", "audio", "results"]
                    .lazy.compactMap { (object as? [String: Any])?[$0] as? [Any] }.first
            if let id = (list?.first as? [String: Any])?["id"] as? String { return id }
        }
        return nil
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
