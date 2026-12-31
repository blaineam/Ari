import Foundation
import SwiftUI
import SwiftProtobuf
import Security

// MARK: - Model Selection State
enum ModelProvider: String, CaseIterable, Codable {
    case local = "Local"
    case appleIntelligence = "Apple Intelligence"
    case openai = "OpenAI"
    case anthropic = "Anthropic"
    /// Chat run through the user's own Claude Code CLI, billed to their Claude
    /// subscription instead of an API key. macOS only — see ClaudeCodeCLI.
    case claudeAgent = "Claude Agent"
    case grok = "Grok"
    case gemini = "Gemini"
    case ollama = "Ollama"
    /// Any server speaking the OpenAI HTTP dialect at a user-supplied base URL:
    /// LM Studio, vLLM, llama.cpp, LiteLLM, LocalAI, Jan, or a private gateway.
    /// See CustomOpenAIEndpoint.swift.
    case openAICompatible = "OpenAI-Compatible"
    case drawThings = "Draw Things"
    /// Pictures and clips from a ComfyUI server — a checkpoint or an exported
    /// workflow. See ComfyUIClient.swift.
    case comfyUI = "ComfyUI"
    /// Pictures and clips from a LocalAI server. Its chat models ride the
    /// OpenAI-Compatible provider. See LocalAIClient.swift.
    case localAI = "LocalAI"
    case bedrock = "AWS Bedrock"

    /// Whether this provider is considered "private" (data never leaves user-controlled infrastructure).
    /// Used by Fortress Mode to determine which providers are allowed.
    /// Apple Intelligence runs the system foundation model on-device, so it qualifies.
    var isPrivateProvider: Bool {
        switch self {
        case .local, .appleIntelligence, .ollama, .drawThings, .bedrock:
            return true
        case .openAICompatible:
            // Unlike every other case here, privacy is not a property of the
            // provider — it is a property of the URL the user typed. A LAN or
            // loopback endpoint (LM Studio, vLLM, llama.cpp) is self-hosted and
            // qualifies; https://api.some-vendor.com/v1 is a third party
            // wearing the same API and must stay blocked under Fortress Mode.
            return CustomEndpointSettings.isPrivateEndpoint
        case .comfyUI:
            // Same rule as a custom endpoint: private only while the server
            // is on the user's own network.
            return ComfyUISettings.isPrivateEndpoint
        case .localAI:
            return LocalAISettings.isPrivateEndpoint
        case .openai, .anthropic, .grok, .gemini:
            return false
        case .claudeAgent:
            // The CLI is local, but the inference is not: turns still reach
            // Anthropic. Who pays for them doesn't change where they go.
            return false
        }
    }

    /// Providers that depend on something outside Ari and should disappear from
    /// pickers when it isn't there, rather than failing at send time.
    var isSelectable: Bool {
        switch self {
        case .claudeAgent:
            return ClaudeCodeCLI.isAvailable
        default:
            return true
        }
    }
}

// MARK: - Shared Error Types
/// Round 15: bounds for streamed model responses.
enum ModelStreamLimits {
    /// One SSE / NDJSON line (a custom or compromised endpoint streaming a body with no newline used to be re-decoded after every byte).
    static let maxLineBytes = 4 * 1024 * 1024
    /// The text of one reply kept in memory (and re-published to the UI after every chunk).
    static let maxContentBytes = 16 * 1024 * 1024
    /// Appends `piece` while the reply is under the cap; later pieces are dropped.
    static func append(_ whole: inout String, _ piece: String) {
        if whole.utf8.count < maxContentBytes { whole += piece }
    }
}

enum ModelError: LocalizedError {
    case invalidURL
    case httpError(Int)
    case invalidResponse
    case missingAPIKey
    case invalidRequest(String)
    case apiError(String)
    
    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid API URL"
        case .httpError(let code):
            return "HTTP Error: \(code)"
        case .invalidResponse:
            return "Invalid API response"
        case .missingAPIKey:
            return "API key not configured"
        case .invalidRequest(let message):
            return message
        case .apiError(let message):
            return message
        }
    }
}

// MARK: - URL Validation (SSRF Prevention)

/// Validates user-configurable endpoint URLs to prevent SSRF attacks.
/// HTTPS is required except for loopback / private-LAN / link-local addresses,
/// where users commonly self-host services like Ollama, LM Studio, Draw Things.
enum EndpointValidator {
    /// Validate a user-provided base URL for local services (Ollama, Draw Things, etc.)
    /// Returns the validated URL or nil if it fails validation.
    static func validateLocalServiceURL(_ urlString: String) -> URL? {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased() else {
            return nil
        }

        // Only allow http and https schemes
        guard scheme == "http" || scheme == "https" else { return nil }

        // HTTP is only allowed for loopback + private/link-local LAN addresses.
        // This blocks SSRF to public hosts over plaintext while still letting
        // users point at self-hosted servers on their own network.
        if scheme == "http" {
            guard isLocalOrPrivateHost(host) else {
                print("⚠️ [EndpointValidator] Rejected non-local HTTP URL: \(urlString)")
                return nil
            }
        }

        return url
    }

    /// Suffixes reserved for, or conventionally used by, private networks.
    /// A router handing out `.lan` (UniFi, OpenWrt) or `.home.arpa` (RFC 8375)
    /// names is describing hardware on the user's own LAN.
    private static let privateNetworkSuffixes = [
        ".local",        // mDNS / Bonjour
        ".home.arpa",    // RFC 8375, the standards-blessed home network name
        ".lan",
        ".home",
        ".internal",
        ".intranet",
        ".private",
        ".localdomain",  // UniFi / dnsmasq default search domain
        ".ts.net"        // Tailscale MagicDNS — a private authenticated overlay
    ]

    /// Single-label names that are also top-level domains with an address at the apex. Not exhaustive; a LAN machine should use `.local`, a
    /// private suffix or an address if it must be named like one of these.
    static let publicTopLevelDomainsWithAddress: Set<String> = ["ai", "bd", "cm", "tk", "ws"]

    /// True for hosts that can only be on the user's own network:
    /// `localhost`, single-label LAN hostnames, the private-name suffixes
    /// above, RFC1918 IPv4 (10/8, 172.16/12, 192.168/16), loopback (127/8),
    /// CGNAT/Tailscale (100.64/10), link-local IPv4 (169.254/16), IPv6
    /// loopback (::1), IPv6 link-local (fe80::/10) and unique-local (fc00::/7).
    static func isLocalOrPrivateHost(_ host: String) -> Bool {
        // Normalize what URL.host can hand back: case, a fully-qualified
        // trailing dot ("nas.local."), IPv6 brackets, and an IPv6 zone id
        // ("fe80::1%en0"). Any of these used to fail an otherwise-valid
        // local address and push the user to a confusing "invalid URL".
        var host = host.lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        // Round 12: a zone id belongs to an IPv6 literal only. The round-10/11 code cut ANY host at its first '%' before knowing that,
        // so `http://nas%25.attacker.com/v1` (URL.host `nas%.attacker.com`) became the single-label LAN name `nas` while URLSession
        // resolved and connected to the full public name, and the saved API key and prompts went out in plain http. A '%' in a
        // host that is not an IPv6 literal is refused; in an IPv6 literal the zone must be `[A-Za-z0-9_.~-]+`.
        if let percent = host.firstIndex(of: "%") {
            guard host[..<percent].contains(":") else { return false }
            let zone = host[host.index(after: percent)...]
            guard !zone.isEmpty, zone.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_.~-".contains($0)) }) else { return false }
            host = String(host[..<percent])
        }
        guard !host.isEmpty else { return false }

        if host == "localhost" { return true }

        // Round 10: numeric spellings are addresses, not names. `inet_aton` and `getaddrinfo` read `134744072` and `0x08080808`
        // as 8.8.8.8, `010.1.1.1` as 8.1.1.1 (octal), `0x7f.1` as 127.0.0.1 and `10.1` as 10.0.0.1, so a shared Shortcut could point
        // the saved API key and every prompt at a public host while the old single-label and `Int()` tests called it LAN. The
        // address is canonicalised the way the resolver does and judged in dotted form; a numeric-looking host the resolver
        // would not accept is refused.
        if let first = host.first, first.isNumber, host.allSatisfy({ $0.isHexDigit || $0 == "." || $0 == "x" }) {
            var addr = in_addr()
            guard inet_aton(host, &addr) != 0 else { return false }
            host = String(cString: inet_ntoa(addr))   // dotted form: judged by the IPv4 rules below
        }

        // Private-network name suffixes.
        for suffix in privateNetworkSuffixes where host.hasSuffix(suffix) {
            return true
        }

        // A single-label hostname ("mac-studio", "nas") can only be resolved by
        // the local resolver — LAN DNS, mDNS, or the hosts file. Public DNS has
        // no addresses at that level, so this cannot reach the open internet,
        // and it is exactly what people type for a machine on their own desk.
        // Round 14: ... except a single label that IS a public top-level domain with an address of its own (`cm`, `tk`, `ws` and `bd` publish an A
        // record at the apex, measured; `ai` is named by the review), which `http://cm/v1` would reach in plaintext on a resolver with no search domain.
        if !host.contains(".") && !host.contains(":") { return !publicTopLevelDomainsWithAddress.contains(host) }

        // The private IPv4 ranges, on bytes.
        func privateV4(_ a: Int, _ b: Int) -> Bool {
            if a == 127 { return true }                       // 127.0.0.0/8 loopback
            // 100.64.0.0/10 — CGNAT, which is the range Tailscale assigns. Deliberately a /10 and NOT 100.0.0.0/8: the rest is
            // ordinary public space, and allowing plaintext there would punch a hole straight through this guard.
            if a == 100 && (64...127).contains(b) { return true }
            if a == 10 { return true }                        // 10.0.0.0/8 private
            if a == 172 && (16...31).contains(b) { return true } // 172.16.0.0/12 private
            if a == 192 && b == 168 { return true }           // 192.168.0.0/16 private
            if a == 169 && b == 254 { return true }           // 169.254.0.0/16 link-local
            return false
        }

        // IPv6 (round 11): parsed with inet_pton and judged on its 16 bytes. The round-10 test read ANY address whose last segment
        // contained a dot as that IPv4 tail alone, so the public `2606:4700:4700::10.0.0.1` counted as 10.0.0.1 and a shared Shortcut
        // could send the saved API key over plain http to it. Only `::ffff:a.b.c.d` (IPv4-mapped) is judged by its IPv4 part.
        if host.contains(":") {
            var addr = in6_addr()
            guard inet_pton(AF_INET6, host, &addr) == 1 else { return false }
            let b = withUnsafeBytes(of: &addr) { Array($0) }
            if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 { return true }            // ::1
            if b[0] & 0xfe == 0xfc { return true }                                        // fc00::/7 unique-local
            if b[0] == 0xfe && b[1] & 0xc0 == 0x80 { return true }                        // fe80::/10 link-local
            if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff {       // ::ffff:a.b.c.d
                return privateV4(Int(b[12]), Int(b[13]))
            }
            return false
        }
        // IPv4
        let parts = host.split(separator: ".")
        guard parts.count == 4,
              let a = Int(parts[0]),
              let b = Int(parts[1]),
              Int(parts[2]) != nil,
              Int(parts[3]) != nil else {
            return false
        }
        return privateV4(a, b)
    }
}

// MARK: - TLS checks for known providers

/// Checks the certificate chain of known API providers against the system trust store, and refuses a bare certificate
/// with no issuer. It pins no key: a certificate authority that the device trusts is trusted here too.
class CertificatePinningDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    /// Headers that carry a credential. Foundation drops `Authorization` on a
    /// cross-origin redirect but forwards every other header, so `x-api-key`
    /// (Anthropic), `x-goog-api-key` (Gemini) and the SigV4 headers would follow a
    /// redirect to whatever host the first server named.
    static let credentialHeaders: Set<String> = [
        "authorization", "proxy-authorization", "x-api-key", "api-key", "x-goog-api-key", "x-goog-user-project",
        "cookie", "x-amz-security-token", "x-amz-date", "x-amz-content-sha256", "x-auth-token", "x-xai-api-key",
    ]

    /// The request to follow after a redirect, or nil to refuse it: never from https to
    /// http, and never carrying a credential header to a different origin.
    static func redirectedRequest(from original: URLRequest?, to proposed: URLRequest) -> URLRequest? {
        guard let target = proposed.url else { return nil }
        let originalURL = original?.url
        if originalURL?.scheme?.lowercased() == "https", target.scheme?.lowercased() != "https" { return nil }
        var next = proposed
        let sameOrigin = originalURL?.scheme?.lowercased() == target.scheme?.lowercased()
            && originalURL?.host?.lowercased() == target.host?.lowercased()
            && (originalURL?.port ?? 0) == (target.port ?? 0)
        if !sameOrigin, let headers = next.allHTTPHeaderFields {
            for name in headers.keys where credentialHeaders.contains(name.lowercased()) {
                next.setValue(nil, forHTTPHeaderField: name)
            }
        }
        return next
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(Self.redirectedRequest(from: task.originalRequest, to: request))
    }

    /// Domains that require strict certificate validation
    private static let pinnedDomains: Set<String> = [
        "api.openai.com",
        "api.anthropic.com",
        "generativelanguage.googleapis.com",
        "storage.googleapis.com",
        "api.x.ai",
        "bedrock.amazonaws.com"
    ]

    /// Check if a host matches one of our pinned domains (exact or subdomain match)
    static func isPinnedHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        if pinnedDomains.contains(lower) { return true }
        for domain in pinnedDomains {
            if lower.hasSuffix(".\(domain)") { return true }
        }
        return false
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        let host = challenge.protectionSpace.host

        // For non-pinned domains, use default handling
        guard Self.isPinnedHost(host) else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        // Evaluate the server trust against the system trust store
        var error: CFError?
        let isValid = SecTrustEvaluateWithError(serverTrust, &error)

        if isValid {
            // Additionally verify the certificate chain has at least 2 certs (leaf + intermediate/root)
            let chainLength = SecTrustGetCertificateCount(serverTrust)
            if chainLength >= 2 {
                completionHandler(.useCredential, URLCredential(trust: serverTrust))
            } else {
                print("⚠️ [TLS] Rejected short certificate chain for \(host)")
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        } else {
            print("⚠️ [TLS] Certificate validation failed for \(host): \(error?.localizedDescription ?? "unknown")")
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

/// Which hosts a Gemini (Veo) download URL may name, and which of them get the API key.
enum GeminiDownloadPolicy {
    static let apiHost = "generativelanguage.googleapis.com"
    private static let trusted: Set<String> = [apiHost, "storage.googleapis.com", "storage.cloud.google.com"]

    static func isTrustedHost(_ host: String) -> Bool { trusted.contains(host.lowercased()) }

    /// The key is for the Gemini API alone; the download URL comes out of a response body.
    static func sendsKey(to host: String) -> Bool { host.lowercased() == apiHost }
}

/// Shared URLSession with certificate pinning for remote API calls.
/// Local service calls (Ollama, Draw Things) should use UnpinnedSession.shared.
enum PinnedSession {
    static var shared: URLSession { testOverride ?? pinned }

    private static let pinned: URLSession = {
        let config = URLSessionConfiguration.default
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        return URLSession(configuration: config, delegate: CertificatePinningDelegate(), delegateQueue: nil)
    }()

    /// Test seam: AriTests route provider requests to a stub URLProtocol so
    /// request bodies and response parsing are checked with no network.
    /// Always nil in the app.
    nonisolated(unsafe) static var testOverride: URLSession?
}

/// Redirect policy for `UnpinnedSession`: requests to a local or private host may only be
/// redirected within the same scheme, host and port. Other hosts (xAI OAuth) keep the
/// default behaviour.
final class LocalServiceRedirectGuard: NSObject, URLSessionTaskDelegate {
    static func allows(original: URL?, redirectTo target: URL?) -> Bool {
        guard let original, let host = original.host else { return true }
        guard EndpointValidator.isLocalOrPrivateHost(host) else {
            // Round 13: a public endpoint (chosen by the user, or compromised) may not bounce the request to a local or private address either
            // (blind SSRF whose answer comes back to the model). Other public-to-public redirects keep the default behaviour.
            if let th = target?.host, EndpointValidator.isLocalOrPrivateHost(th) { return false }
            return true
        }
        guard let target, let th = target.host?.lowercased() else { return false }
        func port(_ u: URL) -> Int { u.port ?? ((u.scheme ?? "").lowercased() == "https" ? 443 : 80) }
        return th == host.lowercased()
            && (target.scheme ?? "").lowercased() == (original.scheme ?? "").lowercased()
            && port(target) == port(original)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(Self.allows(original: task.originalRequest?.url, redirectTo: request.url) ? request : nil)
    }
}

/// The plain (unpinned) session for self-hosted services — Ollama, LM Studio
/// and other OpenAI-compatible servers on the user's own network — and for
/// xAI's OAuth endpoints. Always `URLSession.shared` in the app.
enum UnpinnedSession {
    static var shared: URLSession { testOverride ?? guarded }

    /// A default-configuration session whose delegate refuses to follow a redirect that
    /// leaves the origin of a private-network request. `URLSession.shared` has no redirect
    /// policy, so a LAN server (or an on-path attacker against plain http) answering the chat
    /// POST with `307 Location: https://attacker.example` made URLSession re-send the whole
    /// conversation there, while Fortress Mode still counted the endpoint as private.
    private static let guarded = URLSession(configuration: .default, delegate: LocalServiceRedirectGuard(), delegateQueue: nil)

    /// Test seam, like `PinnedSession.testOverride`: lets AriTests answer
    /// local-service requests from a stub URLProtocol instead of registering
    /// one globally. Always nil in the app.
    nonisolated(unsafe) static var testOverride: URLSession?
}

// MARK: - Base Cloud Model Client
class CloudModelClient: ObservableObject {
    @Published private(set) var output = ""
    @Published var isLoading = false

    /// Actual token counts reported by the API for the last request.
    /// These are set by each streaming parser when the provider sends usage data.
    /// 0 means "not yet reported" (fall back to estimation at call sites).
    var lastInputTokens: Int = 0
    var lastOutputTokens: Int = 0

    /// The model id the server says it actually used, when it reports one.
    /// LM Studio answers an unknown or stale model id with whatever it has
    /// loaded rather than erroring, so the requested id is not evidence of
    /// what replied. nil when the provider doesn't report it.
    var lastServedModel: String?
    var lastImageGenerationError: String?

    /// Called as Draw Things reports sampling progress, so the chat UI can show
    /// a live step count, ETA and preview instead of an indefinite spinner.
    var drawThingsProgressHandler: ((DrawThingsProgress) -> Void)?

    /// Delay between status polls of a Grok or Gemini video job. Ten
    /// seconds in the app; tests set it to zero so the polling paths run
    /// against sequenced stub responses without sleeping.
    nonisolated(unsafe) static var videoPollIntervalNanoseconds: UInt64 = 10_000_000_000

    func setOutput(to newOutput: String) async {
        await MainActor.run {
            self.output = newOutput
        }
    }

    func clearOutput() async {
        await setOutput(to: "")
    }
}

// MARK: - OpenAI Client Extension
extension CloudModelClient {
    /// Fortress Mode is enforced here, where the request is made.
    static func checkFortress(_ provider: ModelProvider) throws {
        guard FortressMode.shared.isProviderAllowed(provider) else {
            throw ModelError.apiError(FortressMode.shared.blockedMessage(for: provider))
        }
    }

    func makeOpenAIRequest(
        prompt: String,
        model: String,
        apiKey: String,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = [],
        systemPrompt: String = ""
    ) async throws -> String {
        try Self.checkFortress(.openai)
        // Pro reasoning models require the Responses API endpoint
        if Self.openAIModelUsesResponsesAPI(model) {
            return try await makeOpenAIResponsesAPIRequest(
                prompt: prompt,
                model: model,
                apiKey: apiKey,
                history: history,
                imageData: imageData,
                imageDataArray: imageDataArray,
                systemPrompt: systemPrompt
            )
        }

        guard let url = URL(string: "https://api.openai.com/v1/chat/completions") else {
            throw ModelError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600  // 10 minutes timeout

        let openAINonStreamSystem = systemPrompt.isEmpty ? "You are a helpful assistant named Ari." : "You are a helpful assistant named Ari.\n\n\(systemPrompt)"
        var messages: [[String: Any]] = [
            ["role": "system", "content": openAINonStreamSystem]
        ]

        for chat in ToolCallParser.pruneToolOutputs(from: history).suffix(CodeSessionNativeTools.historyTurnLimit(systemPrompt: systemPrompt)) {
            let role = chat.role == .user ? "user" : "assistant"
            messages.append(["role": role, "content": chat.content])
        }

        // Add current prompt with optional images
        let imagesToProcess = imageDataArray.isEmpty ? (imageData != nil ? [imageData!] : []) : imageDataArray

        if !imagesToProcess.isEmpty && Self.openAIModelAcceptsImages(model) {
            var contentArray: [[String: Any]] = [["type": "text", "text": prompt]]

            for imageData in imagesToProcess {
                let base64Image = imageData.base64EncodedString()
                contentArray.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(base64Image)"]])
            }

            messages.append(["role": "user", "content": contentArray])
        } else {
            messages.append(["role": "user", "content": prompt])
        }

        // GPT-5 models have specific requirements
        var requestBody: [String: Any] = [
            "model": model,
            "messages": messages
        ]

        Self.applyOpenAISampling(to: &requestBody, model: model)

        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
        let (data, response) = try await PinnedSession.shared.data(for: request)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            // Log error details for debugging and provide detailed error message
            if let errorJson = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let error = errorJson["error"] as? [String: Any] {
                let errorMessage = error["message"] as? String ?? "Unknown error"
                let errorType = error["type"] as? String ?? "Unknown"
                let errorCode = error["code"] as? String ?? "Unknown"
                
                // Log sanitized error info (avoid leaking full API responses to system logs)
                print("OpenAI API Error \(httpResponse.statusCode) for model \(model): [\(errorType)/\(errorCode)]")
                
                // Throw a more descriptive error
                throw ModelError.apiError("OpenAI API Error: \(errorMessage) (Model: \(model))")
            }
            throw ModelError.httpError(httpResponse.statusCode)
        }
        
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ModelError.invalidResponse
        }

        guard let choices = json["choices"] as? [[String: Any]],
              let firstChoice = choices.first,
              let message = firstChoice["message"] as? [String: Any],
              let content = message["content"] as? String else {
            print("OpenAI API: unexpected response structure for model \(model)")
            throw ModelError.invalidResponse
        }

        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)


        return trimmedContent
    }

    /// Streaming version of OpenAI request - updates output progressively as tokens arrive
    func makeOpenAIRequestStreaming(
        prompt: String,
        model: String,
        apiKey: String,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = [],
        systemPrompt: String = "",
        tools: [[String: Any]] = []
    ) async throws -> String {
        try Self.checkFortress(.openai)
        // Pro reasoning models require the Responses API endpoint (streaming version)
        if Self.openAIModelUsesResponsesAPI(model) {
            return try await makeOpenAIResponsesAPIRequestStreaming(
                prompt: prompt,
                model: model,
                apiKey: apiKey,
                history: history,
                imageData: imageData,
                imageDataArray: imageDataArray,
                systemPrompt: systemPrompt
            )
        }

        guard let url = URL(string: "https://api.openai.com/v1/chat/completions") else {
            throw ModelError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600  // 10 minutes timeout

        // System message: use provided systemPrompt (e.g. code session tools) or default
        let systemContent = systemPrompt.isEmpty ? "You are a helpful assistant named Ari." : "You are a helpful assistant named Ari.\n\n\(systemPrompt)"

        var messages: [[String: Any]] = [
            ["role": "system", "content": systemContent]
        ]

        let visionCapableForHistory = Self.openAIModelAcceptsImages(model)
        let historyTurns = CodeSessionNativeTools.historyTurnLimit(systemPrompt: systemPrompt, tools: tools)
        for chat in ToolCallParser.pruneToolOutputs(from: history).suffix(historyTurns) {
            let role = chat.role == .user ? "user" : "assistant"
            // Re-emit historical user-turn images as image_url content blocks
            // when the chosen model supports vision. Without this the model
            // only ever sees the CURRENT turn's image even when the user is
            // asking follow-up questions about something attached earlier.
            if role == "user", visionCapableForHistory,
               let historyImages = chat.imageDataArray, !historyImages.isEmpty {
                var contentArray: [[String: Any]] = [["type": "text", "text": chat.content]]
                for imageData in historyImages {
                    let base64 = imageData.base64EncodedString()
                    contentArray.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(base64)"]])
                }
                messages.append(["role": role, "content": contentArray])
            } else {
                messages.append(["role": role, "content": chat.content])
            }
        }

        // Add current prompt with optional images
        let imagesToProcess = imageDataArray.isEmpty ? (imageData != nil ? [imageData!] : []) : imageDataArray

        if !imagesToProcess.isEmpty && visionCapableForHistory {
            var contentArray: [[String: Any]] = [["type": "text", "text": prompt]]

            for imageData in imagesToProcess {
                let base64Image = imageData.base64EncodedString()
                contentArray.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(base64Image)"]])
            }

            messages.append(["role": "user", "content": contentArray])
        } else {
            messages.append(["role": "user", "content": prompt])
        }

        // Build request body with streaming enabled.
        // stream_options.include_usage causes OpenAI to append a final chunk with real token counts.
        var requestBody: [String: Any] = [
            "model": model,
            "messages": messages,
            "stream": true,
            "stream_options": ["include_usage": true]
        ]

        Self.applyOpenAISampling(to: &requestBody, model: model)

        if !tools.isEmpty {
            requestBody["tools"] = tools
            requestBody["tool_choice"] = "auto"
            requestBody["parallel_tool_calls"] = true
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)

        // Clear output before starting
        await setOutput(to: "")

        // Use bytes stream for SSE parsing
        let (bytes, response) = try await PinnedSession.shared.bytes(for: request)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            // For streaming errors, we need to collect the error data
            var errorData = Data()
            for try await byte in bytes {
                errorData.append(byte)
            }

            if let errorJson = try? JSONSerialization.jsonObject(with: errorData) as? [String: Any],
               let error = errorJson["error"] as? [String: Any] {
                let errorMessage = error["message"] as? String ?? "Unknown error"
                throw ModelError.apiError("OpenAI API Error: \(errorMessage) (Model: \(model))")
            }
            throw ModelError.httpError(httpResponse.statusCode)
        }

        var fullContent = ""
        var byteBuffer = Data()
        var toolCallAccumulator: [Int: [String: Any]] = [:]

        // Parse SSE stream with proper UTF-8 handling
        for try await byte in bytes {
            byteBuffer.append(byte)
            // Round 15: split on the newline BYTE and decode only a complete line (the old code re-decoded the whole buffer after every byte, O(n^2) for a body
            // with no newline, and the buffer was unbounded), with a cap on one line.
            guard byte == 0x0A else {
                if byteBuffer.count > ModelStreamLimits.maxLineBytes { throw ModelError.apiError("The model's response contains a line that is too large (over 4 MB).") }
                continue
            }
            let bufferString = String(decoding: byteBuffer, as: UTF8.self)

            // Process complete lines (lines ending with \n)
            var remaining = bufferString
            while let newlineIndex = remaining.firstIndex(of: "\n") {
                let line = String(remaining[..<newlineIndex])
                remaining = String(remaining[remaining.index(after: newlineIndex)...])

                // Skip empty lines and comments
                guard !line.isEmpty, line.hasPrefix("data: ") else { continue }

                let jsonString = String(line.dropFirst(6)) // Remove "data: " prefix

                // Check for stream end
                if jsonString == "[DONE]" {
                    break
                }

                // Parse JSON chunk — must handle two chunk shapes:
                //   1. Normal content chunk: choices[0].delta.content has text
                //   2. Final usage chunk (from stream_options): choices=[], usage={...}
                guard let jsonData = jsonString.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
                    continue
                }

                // Capture real token counts from the final usage chunk.
                if let usage = json["usage"] as? [String: Any] {
                    if let inputToks = usage["prompt_tokens"] as? Int { self.lastInputTokens = inputToks }
                    if let outputToks = usage["completion_tokens"] as? Int { self.lastOutputTokens = outputToks }
                }

                // Extract streamed text and native tool_calls.
                if let choices = json["choices"] as? [[String: Any]],
                   let firstChoice = choices.first,
                   let delta = firstChoice["delta"] as? [String: Any] {
                    if let content = delta["content"] as? String {
                        ModelStreamLimits.append(&fullContent, content)
                        await setOutput(to: fullContent)
                    }
                    if let toolDeltas = delta["tool_calls"] as? [[String: Any]] {
                        CodeSessionNativeTools.mergeStreamingToolCallDeltas(
                            into: &toolCallAccumulator,
                            deltas: toolDeltas
                        )
                        if fullContent.isEmpty {
                            let names = toolCallAccumulator.values.compactMap {
                                ($0["function"] as? [String: Any])?["name"] as? String
                            }
                            if !names.isEmpty {
                                await setOutput(to: "Calling \(names.joined(separator: ", "))…")
                            }
                        }
                    }
                }
            }

            // Keep only the unprocessed portion in the buffer
            byteBuffer = remaining.data(using: .utf8) ?? Data()
        }

        let nativeToolCalls = CodeSessionNativeTools.finalizedToolCalls(from: toolCallAccumulator)
        let merged = Self.mergeContentWithNativeToolCalls(content: fullContent, toolCalls: nativeToolCalls)
        let trimmedContent = merged.trimmingCharacters(in: .whitespacesAndNewlines)
        await setOutput(to: trimmedContent.isEmpty ? "..." : trimmedContent)

        return trimmedContent.isEmpty ? "..." : trimmedContent
    }

    /// Responses API for gpt-5.2-pro model
    /// This model only supports the /v1/responses endpoint
    private func makeOpenAIResponsesAPIRequest(
        prompt: String,
        model: String,
        apiKey: String,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = [],
        systemPrompt: String = ""
    ) async throws -> String {
        guard let url = URL(string: "https://api.openai.com/v1/responses") else {
            throw ModelError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600  // 10 minutes timeout

        // Build input array for Responses API
        var input: [[String: Any]] = []

        // Add system message with optional tool definitions
        let responsesSystemContent = systemPrompt.isEmpty ? "You are a helpful assistant named Ari." : "You are a helpful assistant named Ari.\n\n\(systemPrompt)"
        input.append([
            "role": "system",
            "content": responsesSystemContent
        ])

        // Add conversation history
        for chat in ToolCallParser.pruneToolOutputs(from: history).suffix(CodeSessionNativeTools.historyTurnLimit(systemPrompt: systemPrompt)) {
            let role = chat.role == .user ? "user" : "assistant"
            input.append(["role": role, "content": chat.content])
        }

        // Add current prompt with optional images
        let imagesToProcess = imageDataArray.isEmpty ? (imageData != nil ? [imageData!] : []) : imageDataArray

        if !imagesToProcess.isEmpty {
            var contentArray: [[String: Any]] = [["type": "input_text", "text": prompt]]

            for imgData in imagesToProcess {
                let base64Image = imgData.base64EncodedString()
                contentArray.append([
                    "type": "input_image",
                    "image_url": "data:image/jpeg;base64,\(base64Image)"
                ])
            }

            input.append(["role": "user", "content": contentArray])
        } else {
            input.append(["role": "user", "content": prompt])
        }

        // Build request body for Responses API
        let requestBody: [String: Any] = [
            "model": model,
            "input": input,
            "reasoning": ["effort": "medium"]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
        let (data, response) = try await PinnedSession.shared.data(for: request)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            if let errorJson = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let error = errorJson["error"] as? [String: Any] {
                let errorMessage = error["message"] as? String ?? "Unknown error"
                throw ModelError.apiError("OpenAI Responses API Error: \(errorMessage) (Model: \(model))")
            }
            throw ModelError.httpError(httpResponse.statusCode)
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ModelError.invalidResponse
        }

        // Responses API returns output array with message content
        guard let output = json["output"] as? [[String: Any]] else {
            throw ModelError.invalidResponse
        }

        // Find the assistant message in output
        for item in output {
            if let type = item["type"] as? String, type == "message",
               let content = item["content"] as? [[String: Any]] {
                for contentItem in content {
                    if let contentType = contentItem["type"] as? String, contentType == "output_text",
                       let text = contentItem["text"] as? String {
                        return text.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
            }
        }

        throw ModelError.invalidResponse
    }

    /// Streaming version of Responses API for gpt-5.2-pro model
    private func makeOpenAIResponsesAPIRequestStreaming(
        prompt: String,
        model: String,
        apiKey: String,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = [],
        systemPrompt: String = ""
    ) async throws -> String {
        guard let url = URL(string: "https://api.openai.com/v1/responses") else {
            throw ModelError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600  // 10 minutes timeout

        // Build input array for Responses API
        var input: [[String: Any]] = []

        // Add system message with optional tool definitions
        let streamResponsesSystem = systemPrompt.isEmpty ? "You are a helpful assistant named Ari." : "You are a helpful assistant named Ari.\n\n\(systemPrompt)"
        input.append([
            "role": "system",
            "content": streamResponsesSystem
        ])

        // Add conversation history
        for chat in ToolCallParser.pruneToolOutputs(from: history).suffix(CodeSessionNativeTools.historyTurnLimit(systemPrompt: systemPrompt)) {
            let role = chat.role == .user ? "user" : "assistant"
            input.append(["role": role, "content": chat.content])
        }

        // Add current prompt with optional images
        let imagesToProcess = imageDataArray.isEmpty ? (imageData != nil ? [imageData!] : []) : imageDataArray

        if !imagesToProcess.isEmpty {
            var contentArray: [[String: Any]] = [["type": "input_text", "text": prompt]]

            for imgData in imagesToProcess {
                let base64Image = imgData.base64EncodedString()
                contentArray.append([
                    "type": "input_image",
                    "image_url": "data:image/jpeg;base64,\(base64Image)"
                ])
            }

            input.append(["role": "user", "content": contentArray])
        } else {
            input.append(["role": "user", "content": prompt])
        }

        // Build request body for Responses API with streaming
        let requestBody: [String: Any] = [
            "model": model,
            "input": input,
            "reasoning": ["effort": "medium"],
            "stream": true
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)

        // Clear output before starting
        await setOutput(to: "")

        // Use bytes stream for SSE parsing
        let (bytes, response) = try await PinnedSession.shared.bytes(for: request)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            var errorData = Data()
            for try await byte in bytes {
                errorData.append(byte)
            }

            if let errorJson = try? JSONSerialization.jsonObject(with: errorData) as? [String: Any],
               let error = errorJson["error"] as? [String: Any] {
                let errorMessage = error["message"] as? String ?? "Unknown error"
                throw ModelError.apiError("OpenAI Responses API Error: \(errorMessage) (Model: \(model))")
            }
            throw ModelError.httpError(httpResponse.statusCode)
        }

        var fullContent = ""
        var byteBuffer = Data()

        // Parse SSE stream for Responses API with proper UTF-8 handling
        for try await byte in bytes {
            byteBuffer.append(byte)
            // Round 15: split on the newline BYTE and decode only a complete line (the old code re-decoded the whole buffer after every byte, O(n^2) for a body
            // with no newline, and the buffer was unbounded), with a cap on one line.
            guard byte == 0x0A else {
                if byteBuffer.count > ModelStreamLimits.maxLineBytes { throw ModelError.apiError("The model's response contains a line that is too large (over 4 MB).") }
                continue
            }
            let bufferString = String(decoding: byteBuffer, as: UTF8.self)

            // Process complete lines (lines ending with \n)
            var remaining = bufferString
            while let newlineIndex = remaining.firstIndex(of: "\n") {
                let line = String(remaining[..<newlineIndex])
                remaining = String(remaining[remaining.index(after: newlineIndex)...])

                // Skip empty lines
                guard !line.isEmpty, line.hasPrefix("data: ") else { continue }

                let jsonString = String(line.dropFirst(6)) // Remove "data: " prefix

                // Check for stream end
                if jsonString == "[DONE]" {
                    break
                }

                // Parse JSON chunk
                guard let jsonData = jsonString.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
                    continue
                }

                if let type = json["type"] as? String {
                    print("📨 SSE event type: \(type)")

                    // Show thinking indicator during reasoning phase
                    if type == "response.reasoning_summary_text.delta" || type == "response.reasoning.delta" {
                        if fullContent.isEmpty {
                            await setOutput(to: "🧠 Thinking...")
                            await Task.yield()
                        }
                    }
                    // Handle response.output_text.delta events
                    else if type == "response.output_text.delta" {
                        // Try direct delta string first
                        if let delta = json["delta"] as? String {
                            ModelStreamLimits.append(&fullContent, delta)
                            print("🟢 Streaming update - total length: \(fullContent.count)")
                            await setOutput(to: fullContent)
                            // Yield to allow UI to update
                            await Task.yield()
                        }
                    }
                    // Also handle in_progress to show feedback
                    else if type == "response.in_progress" || type == "response.created" {
                        if fullContent.isEmpty {
                            await setOutput(to: "⏳ Processing...")
                            await Task.yield()
                        }
                    }
                }
            }

            // Keep only the unprocessed portion in the buffer
            byteBuffer = remaining.data(using: .utf8) ?? Data()
        }

        let trimmedContent = fullContent.trimmingCharacters(in: .whitespacesAndNewlines)
        await setOutput(to: trimmedContent.isEmpty ? "..." : trimmedContent)

        return trimmedContent.isEmpty ? "..." : trimmedContent
    }
}

// MARK: - OpenAI model gates
extension CloudModelClient {
    /// Round 16: a Bedrock event-stream frame is the 12-byte prelude, the headers, the payload and a 4-byte CRC, at most 16 MB.
    nonisolated static func bedrockFrameLengthsValid(totalLength: Int, headersLength: Int) -> Bool {
        totalLength >= 16 && totalLength <= 16 * 1024 * 1024 && headersLength >= 0 && headersLength <= totalLength - 16
    }
    /// Pro reasoning tiers (gpt-5.2-pro, gpt-5.4-pro, gpt-5.5-pro, …) are
    /// served only by the Responses API; Chat Completions rejects them.
    static func openAIModelUsesResponsesAPI(_ model: String) -> Bool {
        model.hasSuffix("-pro")
    }

    /// Every current OpenAI chat model (GPT-5.x and GPT-6.x) and the image
    /// models accept image_url content. Prefix based so the next release in
    /// either family is covered without a list edit.
    static func openAIModelAcceptsImages(_ model: String) -> Bool {
        model.hasPrefix("gpt-5") || model.hasPrefix("gpt-6") || model.hasPrefix("gpt-image-")
    }

    /// GPT-6 models reject custom `temperature`/`top_p` outright (400), so
    /// nothing is sent. The GPT-5 family accepts only the default of 1.
    /// Anything older still takes a custom value.
    static func applyOpenAISampling(to body: inout [String: Any], model: String) {
        if model.hasPrefix("gpt-6") {
            body.removeValue(forKey: "temperature")
        } else if model.hasPrefix("gpt-5") {
            body["temperature"] = 1.0
        } else {
            body["temperature"] = 0.7
        }
    }
}

// MARK: - Anthropic Client Extension
extension CloudModelClient {
    /// Returns true for Anthropic models that reject the `temperature`
    /// parameter (HTTP 400). Since Claude 4.7 every model rejects a
    /// non-default sampling value, and API version 2026-10-21 removes the
    /// parameter for all models, so the gate is default-REJECT: only the
    /// pre-4.7 ids that still accept `temperature` are listed. A new model
    /// therefore needs no edit here.
    static func anthropicModelRejectsTemperature(_ model: String) -> Bool {
        let lower = model.lowercased()
        guard lower.hasPrefix("claude-") else { return false }
        let stillAccepts = [
            "claude-3",
            "claude-sonnet-4-0", "claude-sonnet-4-2", "claude-sonnet-4-5", "claude-sonnet-4-6",
            "claude-opus-4-0", "claude-opus-4-1", "claude-opus-4-2", "claude-opus-4-5",
            "claude-haiku-4-0", "claude-haiku-4-2", "claude-haiku-4-5"
        ]
        return !stillAccepts.contains { lower.hasPrefix($0) }
    }

    func makeAnthropicRequest(
        prompt: String,
        model: String,
        apiKey: String,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = [],
        systemPrompt: String = ""
    ) async throws -> String {
        try Self.checkFortress(.anthropic)
        guard let url = URL(string: "https://api.anthropic.com/v1/messages") else {
            throw ModelError.invalidURL
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.timeoutInterval = 600  // 10 minutes timeout
        
        var messages: [[String: Any]] = []
        
        for chat in ToolCallParser.pruneToolOutputs(from: history).suffix(CodeSessionNativeTools.historyTurnLimit(systemPrompt: systemPrompt)) {
            let role = chat.role == .user ? "user" : "assistant"
            messages.append(["role": role, "content": chat.content])
        }
        
        // Add current prompt with optional images
        let imagesToProcess = imageDataArray.isEmpty ? (imageData != nil ? [imageData!] : []) : imageDataArray

        if !imagesToProcess.isEmpty {
            var contentArray: [[String: Any]] = [["type": "text", "text": prompt]]

            for imageData in imagesToProcess {
                let base64Image = imageData.base64EncodedString()
                contentArray.append(["type": "image", "source": [
                    "type": "base64",
                    "media_type": "image/jpeg",
                    "data": base64Image
                ]])
            }

            messages.append(["role": "user", "content": contentArray])
        } else {
            messages.append(["role": "user", "content": prompt])
        }
        
        // Sonnet 4.6 requires using EITHER temperature OR top_p, not both
        // We'll use temperature for all models
        var requestBody: [String: Any] = [
            "model": model,
            "messages": messages,
            "max_tokens": 4096  // Add reasonable default for all models
        ]

        // Anthropic uses a top-level "system" field for system prompts
        let anthropicSystem = systemPrompt.isEmpty ? "You are a helpful assistant named Ari." : "You are a helpful assistant named Ari.\n\n\(systemPrompt)"
        requestBody["system"] = anthropicSystem

        // Temperature is deprecated for Opus 4.6+/4.7+ and Sonnet 4.7+
        // (extended-thinking-capable models). Anthropic returns a 400 if it's
        // present. Older models still accept it. Use the model id prefix as
        // the gate — keeps anything legacy working.
        if !Self.anthropicModelRejectsTemperature(model) {
            requestBody["temperature"] = 0.7
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
        let (data, response) = try await PinnedSession.shared.data(for: request)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            throw ModelError.httpError(httpResponse.statusCode)
        }
        
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]],
              let firstContent = content.first,
              let text = firstContent["text"] as? String else {
            throw ModelError.invalidResponse
        }

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Streaming version of Anthropic request - updates output progressively as tokens arrive
    func makeAnthropicRequestStreaming(
        prompt: String,
        model: String,
        apiKey: String,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = [],
        systemPrompt: String = "",
        maxTokens: Int? = nil
    ) async throws -> String {
        try Self.checkFortress(.anthropic)
        guard let url = URL(string: "https://api.anthropic.com/v1/messages") else {
            throw ModelError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.timeoutInterval = 600  // 10 minutes timeout

        var messages: [[String: Any]] = []

        for chat in ToolCallParser.pruneToolOutputs(from: history).suffix(CodeSessionNativeTools.historyTurnLimit(systemPrompt: systemPrompt)) {
            let role = chat.role == .user ? "user" : "assistant"
            // If this historical user turn carried image bytes, emit them as
            // image content blocks alongside the text so Claude continues to
            // "see" earlier screenshots / uploaded photos. Without this the
            // model only ever sees the CURRENT turn's image, even when the
            // user is asking follow-up questions about something they
            // uploaded a few turns back.
            if role == "user", let historyImages = chat.imageDataArray, !historyImages.isEmpty {
                var contentArray: [[String: Any]] = [["type": "text", "text": chat.content]]
                for imageData in historyImages {
                    let base64 = imageData.base64EncodedString()
                    contentArray.append(["type": "image", "source": [
                        "type": "base64",
                        "media_type": "image/jpeg",
                        "data": base64
                    ]])
                }
                messages.append(["role": role, "content": contentArray])
            } else {
                messages.append(["role": role, "content": chat.content])
            }
        }

        // Add current prompt with optional images
        let imagesToProcess = imageDataArray.isEmpty ? (imageData != nil ? [imageData!] : []) : imageDataArray

        if !imagesToProcess.isEmpty {
            var contentArray: [[String: Any]] = [["type": "text", "text": prompt]]

            for imageData in imagesToProcess {
                let base64Image = imageData.base64EncodedString()
                contentArray.append(["type": "image", "source": [
                    "type": "base64",
                    "media_type": "image/jpeg",
                    "data": base64Image
                ]])
            }

            messages.append(["role": "user", "content": contentArray])
        } else {
            messages.append(["role": "user", "content": prompt])
        }

        // Build request body with streaming enabled
        // Anthropic uses a top-level "system" field for system prompts
        let anthropicStreamSystem = systemPrompt.isEmpty ? "You are a helpful assistant named Ari." : "You are a helpful assistant named Ari.\n\n\(systemPrompt)"
        var requestBody: [String: Any] = [
            "model": model,
            "system": anthropicStreamSystem,
            "messages": messages,
            // Anthropic REQUIRES max_tokens. 4096 suits chat; callers needing a
            // long single response (the local inference API returning a full
            // report) pass a larger budget rather than being silently truncated.
            "max_tokens": maxTokens ?? 4096,
            "stream": true  // Enable streaming
        ]
        // Temperature deprecated on Opus 4.6+/4.7+ and Sonnet 4.7+ — see
        // anthropicModelRejectsTemperature(_:) for the exact gate.
        if !Self.anthropicModelRejectsTemperature(model) {
            requestBody["temperature"] = 0.7
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)

        // Clear output before starting
        await setOutput(to: "")

        // Use bytes stream for SSE parsing
        let (bytes, response) = try await PinnedSession.shared.bytes(for: request)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            // For streaming errors, we need to collect the error data
            var errorData = Data()
            for try await byte in bytes {
                errorData.append(byte)
            }

            if let errorJson = try? JSONSerialization.jsonObject(with: errorData) as? [String: Any],
               let error = errorJson["error"] as? [String: Any] {
                let errorMessage = error["message"] as? String ?? "Unknown error"
                throw ModelError.apiError("Anthropic API Error: \(errorMessage) (Model: \(model))")
            }
            throw ModelError.httpError(httpResponse.statusCode)
        }

        return try await consumeAnthropicEventStream(bytes)
    }

    /// Reads an Anthropic Messages SSE stream — api.anthropic.com's, or
    /// Bedrock's Messages endpoint, which speaks the same events — into the
    /// live output, and returns the finished text.
    func consumeAnthropicEventStream(_ bytes: URLSession.AsyncBytes) async throws -> String {
        var fullContent = ""
        var byteBuffer = Data()

        // Parse SSE stream - Anthropic uses different event format (with proper UTF-8 handling)
        for try await byte in bytes {
            byteBuffer.append(byte)
            // Round 15: split on the newline BYTE and decode only a complete line (the old code re-decoded the whole buffer after every byte, O(n^2) for a body
            // with no newline, and the buffer was unbounded), with a cap on one line.
            guard byte == 0x0A else {
                if byteBuffer.count > ModelStreamLimits.maxLineBytes { throw ModelError.apiError("The model's response contains a line that is too large (over 4 MB).") }
                continue
            }
            let bufferString = String(decoding: byteBuffer, as: UTF8.self)

            // Process complete lines (lines ending with \n)
            var remaining = bufferString
            while let newlineIndex = remaining.firstIndex(of: "\n") {
                let line = String(remaining[..<newlineIndex])
                remaining = String(remaining[remaining.index(after: newlineIndex)...])

                // Skip empty lines
                guard !line.isEmpty else { continue }

                // Anthropic SSE format: "event: <type>" followed by "data: <json>"
                if line.hasPrefix("data: ") {
                    let jsonString = String(line.dropFirst(6)) // Remove "data: " prefix

                    // Parse JSON chunk
                    guard let jsonData = jsonString.data(using: .utf8),
                          let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
                        continue
                    }

                    if let eventType = json["type"] as? String {
                        switch eventType {
                        case "message_start":
                            // Anthropic reports actual input token count in the first event.
                            if let msg = json["message"] as? [String: Any],
                               let usage = msg["usage"] as? [String: Any],
                               let inputToks = usage["input_tokens"] as? Int {
                                self.lastInputTokens = inputToks
                                self.lastOutputTokens = 0
                            }
                        case "message_delta":
                            // Anthropic reports cumulative output token count here.
                            if let usage = json["usage"] as? [String: Any],
                               let outputToks = usage["output_tokens"] as? Int {
                                self.lastOutputTokens = outputToks
                            }
                        case "content_block_delta":
                            if let delta = json["delta"] as? [String: Any],
                               let text = delta["text"] as? String {
                                ModelStreamLimits.append(&fullContent, text)
                                await setOutput(to: fullContent)
                            }
                        case "message_stop":
                            break
                        default:
                            break
                        }
                        if eventType == "message_stop" { break }
                    }
                }
            }

            // Keep only the unprocessed portion in the buffer
            byteBuffer = remaining.data(using: .utf8) ?? Data()
        }

        let trimmedContent = fullContent.trimmingCharacters(in: .whitespacesAndNewlines)
        await setOutput(to: trimmedContent.isEmpty ? "..." : trimmedContent)

        return trimmedContent.isEmpty ? "..." : trimmedContent
    }
}

// MARK: - Grok Client Extension
extension CloudModelClient {
    func makeGrokRequest(
        prompt: String,
        model: String,
        apiKey: String,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = [],
        systemPrompt: String = "",
        tools: [[String: Any]] = []
    ) async throws -> String {
        try Self.checkFortress(.grok)
        guard let url = URL(string: "https://api.x.ai/v1/chat/completions") else {
            throw ModelError.invalidURL
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600  // 10 minutes timeout
        
        var messages: [[String: Any]] = [
            ["role": "system", "content": systemPrompt.isEmpty ? "You are Grok, a helpful AI assistant." : "You are Grok, a helpful AI assistant.\n\n\(systemPrompt)"]
        ]

        let historyTurns = CodeSessionNativeTools.historyTurnLimit(systemPrompt: systemPrompt, tools: tools)
        for chat in ToolCallParser.pruneToolOutputs(from: history).suffix(historyTurns) {
            let role = chat.role == .user ? "user" : "assistant"
            messages.append(["role": role, "content": chat.content])
        }
        
        // Add current prompt with optional images for vision models
        let imagesToProcess = imageDataArray.isEmpty ? (imageData != nil ? [imageData!] : []) : imageDataArray

        if !imagesToProcess.isEmpty && ModelSelectionHelper.grokVisionChatModels.contains(model) {
            var contentArray: [[String: Any]] = [["type": "text", "text": prompt]]

            for imageData in imagesToProcess {
                let base64Image = imageData.base64EncodedString()
                contentArray.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(base64Image)"]])
            }

            messages.append(["role": "user", "content": contentArray])
        } else {
            messages.append(["role": "user", "content": prompt])
        }

        var requestBody: [String: Any] = [
            "model": model,
            "messages": messages,
            "temperature": 0.7
        ]
        if !tools.isEmpty {
            requestBody["tools"] = tools
            requestBody["tool_choice"] = "auto"
            // Parallel tool calling is the default on xAI; keep it enabled for agentic sessions.
            requestBody["parallel_tool_calls"] = true
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
        let (data, response) = try await PinnedSession.shared.data(for: request)
        
        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            if let errorJson = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let error = errorJson["error"] as? [String: Any],
               let errorMessage = error["message"] as? String {
                throw ModelError.apiError("Grok API Error: \(errorMessage) (Model: \(model))")
            }
            throw ModelError.httpError(httpResponse.statusCode)
        }
        
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let firstChoice = choices.first,
              let message = firstChoice["message"] as? [String: Any] else {
            throw ModelError.invalidResponse
        }

        // Capture token counts from non-streaming Grok response.
        if let usage = json["usage"] as? [String: Any] {
            if let inputToks  = usage["prompt_tokens"]     as? Int { self.lastInputTokens  = inputToks }
            if let outputToks = usage["completion_tokens"] as? Int { self.lastOutputTokens = outputToks }
        }

        let content = (message["content"] as? String) ?? ""
        let nativeToolCalls = message["tool_calls"] as? [[String: Any]] ?? []
        return Self.mergeContentWithNativeToolCalls(content: content, toolCalls: nativeToolCalls)
    }

    /// Streaming version of Grok request - updates output progressively as tokens arrive
    func makeGrokRequestStreaming(
        prompt: String,
        model: String,
        apiKey: String,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = [],
        systemPrompt: String = "",
        tools: [[String: Any]] = []
    ) async throws -> String {
        try Self.checkFortress(.grok)
        guard let url = URL(string: "https://api.x.ai/v1/chat/completions") else {
            throw ModelError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600  // 10 minutes timeout

        var messages: [[String: Any]] = [
            ["role": "system", "content": systemPrompt.isEmpty ? "You are Grok, a helpful AI assistant." : "You are Grok, a helpful AI assistant.\n\n\(systemPrompt)"]
        ]

        let historyTurns = CodeSessionNativeTools.historyTurnLimit(systemPrompt: systemPrompt, tools: tools)
        for chat in ToolCallParser.pruneToolOutputs(from: history).suffix(historyTurns) {
            let role = chat.role == .user ? "user" : "assistant"
            messages.append(["role": role, "content": chat.content])
        }

        // Add current prompt with optional images for vision models
        let imagesToProcess = imageDataArray.isEmpty ? (imageData != nil ? [imageData!] : []) : imageDataArray

        if !imagesToProcess.isEmpty && ModelSelectionHelper.grokVisionChatModels.contains(model) {
            var contentArray: [[String: Any]] = [["type": "text", "text": prompt]]

            for imageData in imagesToProcess {
                let base64Image = imageData.base64EncodedString()
                contentArray.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(base64Image)"]])
            }

            messages.append(["role": "user", "content": contentArray])
        } else {
            messages.append(["role": "user", "content": prompt])
        }

        // Grok uses the OpenAI-compatible format; stream_options.include_usage gives real token counts.
        var requestBody: [String: Any] = [
            "model": model,
            "messages": messages,
            "temperature": 0.7,
            "stream": true,
            "stream_options": ["include_usage": true]
        ]
        if !tools.isEmpty {
            requestBody["tools"] = tools
            requestBody["tool_choice"] = "auto"
            requestBody["parallel_tool_calls"] = true
            print("🛠️ [Grok] Sending \(tools.count) native tools for model \(model)")
        } else {
            print("🛠️ [Grok] No native tools attached for model \(model)")
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)

        // Clear output before starting
        await setOutput(to: "")

        // Use bytes stream for SSE parsing
        let (bytes, response) = try await PinnedSession.shared.bytes(for: request)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            // For streaming errors, we need to collect the error data
            var errorData = Data()
            for try await byte in bytes {
                errorData.append(byte)
            }

            if let errorJson = try? JSONSerialization.jsonObject(with: errorData) as? [String: Any],
               let error = errorJson["error"] as? [String: Any] {
                let errorMessage = error["message"] as? String ?? "Unknown error"
                throw ModelError.apiError("Grok API Error: \(errorMessage) (Model: \(model))")
            }
            throw ModelError.httpError(httpResponse.statusCode)
        }

        var fullContent = ""
        var byteBuffer = Data()
        var toolCallAccumulator: [Int: [String: Any]] = [:]
        var sawDone = false

        /// Process one SSE `data:` line (already stripped of the `data: ` prefix and trailing CR).
        func handleSSEDataPayload(_ jsonString: String) {
            if jsonString == "[DONE]" {
                sawDone = true
                return
            }
            guard let jsonData = jsonString.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
                return
            }
            if let usage = json["usage"] as? [String: Any] {
                if let inputToks = usage["prompt_tokens"] as? Int { self.lastInputTokens = inputToks }
                if let outputToks = usage["completion_tokens"] as? Int { self.lastOutputTokens = outputToks }
            }
            if let choices = json["choices"] as? [[String: Any]],
               let firstChoice = choices.first {
                // Prefer delta (streaming); some gateways also send a final full `message`.
                if let delta = firstChoice["delta"] as? [String: Any] {
                    if let content = delta["content"] as? String, !content.isEmpty {
                        ModelStreamLimits.append(&fullContent, content)
                    }
                    // Grok often sends reasoning_content separately — ignore for tool merge
                    if let toolDeltas = delta["tool_calls"] as? [[String: Any]], !toolDeltas.isEmpty {
                        CodeSessionNativeTools.mergeStreamingToolCallDeltas(
                            into: &toolCallAccumulator,
                            deltas: toolDeltas
                        )
                    }
                } else if let message = firstChoice["message"] as? [String: Any] {
                    if fullContent.isEmpty, let content = message["content"] as? String, !content.isEmpty {
                        fullContent = content
                    }
                    if toolCallAccumulator.isEmpty,
                       let toolCalls = message["tool_calls"] as? [[String: Any]], !toolCalls.isEmpty {
                        for (i, tc) in toolCalls.enumerated() {
                            toolCallAccumulator[i] = tc
                        }
                    }
                }
            }
        }

        func processSSETextBuffer(_ bufferString: String, flush: Bool) -> String {
            var remaining = bufferString
            // "\r\n" is a single Character in Swift, so firstIndex(of: "\n")
            // never finds the end of a CRLF line — match both.
            while let newlineIndex = remaining.firstIndex(where: { $0 == "\n" || $0 == "\r\n" }) {
                var line = String(remaining[..<newlineIndex])
                remaining = String(remaining[remaining.index(after: newlineIndex)...])
                if line.hasSuffix("\r") { line.removeLast() }
                guard !line.isEmpty else { continue }
                // Accept "data: {...}" and "data:{...}"
                let payload: String
                if line.hasPrefix("data: ") {
                    payload = String(line.dropFirst(6))
                } else if line.hasPrefix("data:") {
                    payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                } else {
                    continue
                }
                handleSSEDataPayload(payload)
                if sawDone { break }
            }
            if flush {
                var line = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.hasSuffix("\r") { line.removeLast() }
                if line.hasPrefix("data:") {
                    let payload = line.hasPrefix("data: ")
                        ? String(line.dropFirst(6))
                        : String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                    handleSSEDataPayload(payload)
                    remaining = ""
                }
            }
            return remaining
        }

        // Parse SSE stream with proper UTF-8 handling
        for try await byte in bytes {
            if sawDone { break }
            byteBuffer.append(byte)
            // Round 15: decode only a complete line (see the other stream parsers); one line is capped.
            guard byte == 0x0A else {
                if byteBuffer.count > ModelStreamLimits.maxLineBytes { throw ModelError.apiError("The model's response contains a line that is too large (over 4 MB).") }
                continue
            }
            let bufferString = String(decoding: byteBuffer, as: UTF8.self)
            let remaining = processSSETextBuffer(bufferString, flush: false)
            byteBuffer = remaining.data(using: .utf8) ?? Data()
            if !fullContent.isEmpty {
                await setOutput(to: fullContent)
            } else if !toolCallAccumulator.isEmpty {
                let names = toolCallAccumulator.values.compactMap {
                    ($0["function"] as? [String: Any])?["name"] as? String
                }
                if !names.isEmpty {
                    await setOutput(to: "Calling \(names.joined(separator: ", "))…")
                }
            }
        }

        // Flush trailing line without final newline (common on some gateways)
        if !sawDone, !byteBuffer.isEmpty {
            let tail = String(decoding: byteBuffer, as: UTF8.self)
            _ = processSSETextBuffer(tail, flush: true)
        }

        let nativeToolCalls = CodeSessionNativeTools.finalizedToolCalls(from: toolCallAccumulator)
        if !nativeToolCalls.isEmpty {
            print("🛠️ [Grok stream] native tool_calls: \(nativeToolCalls.count) toolsSent=\(tools.count)")
        } else if !tools.isEmpty {
            print("🛠️ [Grok stream] WARNING: \(tools.count) tools sent but 0 tool_calls; content=\(fullContent.prefix(160))")
        }
        let merged = Self.mergeContentWithNativeToolCalls(content: fullContent, toolCalls: nativeToolCalls)
        let trimmedContent = merged.trimmingCharacters(in: .whitespacesAndNewlines)
        await setOutput(to: trimmedContent.isEmpty ? "..." : trimmedContent)

        return trimmedContent.isEmpty ? "..." : trimmedContent
    }

    /// Combine assistant text with native tool_calls rendered as Ari JSON tool lines.
    static func mergeContentWithNativeToolCalls(content: String, toolCalls: [[String: Any]]) -> String {
        let toolJSON = CodeSessionNativeTools.ariJSON(fromNativeToolCalls: toolCalls)
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if toolJSON.isEmpty {
            return trimmed
        }
        if trimmed.isEmpty {
            return toolJSON
        }
        return trimmed + "\n" + toolJSON
    }
}

// MARK: - Gemini Client Extension
extension CloudModelClient {
    /// Non-streaming version of Gemini request - for App Intents
    func makeGeminiRequest(
        prompt: String,
        model: String,
        apiKey: String,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = [],
        systemPrompt: String = ""
    ) async throws -> String {
        try Self.checkFortress(.gemini)
        // Gemini API endpoint — API key sent via header (not query params) to avoid log exposure
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent") else {
            throw ModelError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.timeoutInterval = 600  // 10 minutes timeout

        // Build contents array for Gemini format
        var contents: [[String: Any]] = []

        // Add conversation history
        for chat in ToolCallParser.pruneToolOutputs(from: history).suffix(CodeSessionNativeTools.historyTurnLimit(systemPrompt: systemPrompt)) {
            let role = chat.role == .user ? "user" : "model"
            contents.append([
                "role": role,
                "parts": [["text": chat.content]]
            ])
        }

        // Add current user message with optional images
        let imagesToProcess = imageDataArray.isEmpty ? (imageData != nil ? [imageData!] : []) : imageDataArray

        var userParts: [[String: Any]] = [["text": prompt]]

        // Add images as inline data for vision models
        if !imagesToProcess.isEmpty {
            for imageData in imagesToProcess {
                let base64Image = imageData.base64EncodedString()
                userParts.append([
                    "inline_data": [
                        "mime_type": "image/jpeg",
                        "data": base64Image
                    ]
                ])
            }
        }

        contents.append([
            "role": "user",
            "parts": userParts
        ])

        // Gemini uses a top-level "systemInstruction" field with parts format
        let geminiSystem = systemPrompt.isEmpty ? "You are a helpful assistant named Ari." : "You are a helpful assistant named Ari.\n\n\(systemPrompt)"
        let requestBody: [String: Any] = [
            "contents": contents,
            "systemInstruction": [
                "parts": [["text": geminiSystem]]
            ],
            "generationConfig": [
                "temperature": 0.7,
                "topK": 40,
                "topP": 0.95,
                "maxOutputTokens": 8192
            ]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
        let (data, response) = try await PinnedSession.shared.data(for: request)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            if let errorJson = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let error = errorJson["error"] as? [String: Any] {
                let errorMessage = error["message"] as? String ?? "Unknown error"
                throw ModelError.apiError("Gemini API Error: \(errorMessage) (Model: \(model))")
            }
            throw ModelError.httpError(httpResponse.statusCode)
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              let firstCandidate = candidates.first,
              let content = firstCandidate["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            throw ModelError.invalidResponse
        }

        // Extract text from parts
        var fullText = ""
        for part in parts {
            if let text = part["text"] as? String {
                fullText += text
            }
        }

        // Capture token counts from non-streaming Gemini response.
        if let usage = json["usageMetadata"] as? [String: Any] {
            if let inputToks  = usage["promptTokenCount"]     as? Int { self.lastInputTokens  = inputToks }
            if let outputToks = usage["candidatesTokenCount"] as? Int { self.lastOutputTokens = outputToks }
        }

        return fullText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Streaming version of Gemini request - updates output progressively as tokens arrive
    func makeGeminiRequestStreaming(
        prompt: String,
        model: String,
        apiKey: String,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = [],
        systemPrompt: String = "",
        maxTokens: Int? = nil
    ) async throws -> String {
        try Self.checkFortress(.gemini)
        // Gemini streaming API — API key sent via header (not query params) to avoid log exposure
        let urlString = "https://generativelanguage.googleapis.com/v1beta/models/\(model):streamGenerateContent"
        print("🔵 Gemini model: \(model)")

        guard let url = URL(string: urlString) else {
            throw ModelError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.timeoutInterval = 600  // 10 minutes timeout

        // Build contents array for Gemini format
        var contents: [[String: Any]] = []

        // Add conversation history
        for chat in ToolCallParser.pruneToolOutputs(from: history).suffix(CodeSessionNativeTools.historyTurnLimit(systemPrompt: systemPrompt)) {
            let role = chat.role == .user ? "user" : "model"
            contents.append([
                "role": role,
                "parts": [["text": chat.content]]
            ])
        }

        // Add current user message with optional images
        let imagesToProcess = imageDataArray.isEmpty ? (imageData != nil ? [imageData!] : []) : imageDataArray

        var userParts: [[String: Any]] = [["text": prompt]]

        // Add images as inline data for vision models
        if !imagesToProcess.isEmpty {
            for imageData in imagesToProcess {
                let base64Image = imageData.base64EncodedString()
                userParts.append([
                    "inline_data": [
                        "mime_type": "image/jpeg",
                        "data": base64Image
                    ]
                ])
            }
        }

        contents.append([
            "role": "user",
            "parts": userParts
        ])

        // Gemini uses a top-level "systemInstruction" field with parts format
        let geminiStreamSystem = systemPrompt.isEmpty ? "You are a helpful assistant named Ari." : "You are a helpful assistant named Ari.\n\n\(systemPrompt)"
        let requestBody: [String: Any] = [
            "contents": contents,
            "systemInstruction": [
                "parts": [["text": geminiStreamSystem]]
            ],
            "generationConfig": [
                "temperature": 0.7,
                "topK": 40,
                "topP": 0.95,
                "maxOutputTokens": maxTokens ?? 8192
            ]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)

        // Clear output before starting
        await setOutput(to: "")

        // Use bytes stream for streaming response
        let (bytes, response) = try await PinnedSession.shared.bytes(for: request)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            print("🔴 Gemini API returned status code: \(httpResponse.statusCode)")
            // Collect error data
            var errorData = Data()
            for try await byte in bytes {
                errorData.append(byte)
            }

            if let errorJson = try? JSONSerialization.jsonObject(with: errorData) as? [String: Any],
               let error = errorJson["error"] as? [String: Any] {
                let msg = error["message"] as? String ?? "Unknown"
                print("🔴 Gemini streaming error: \(msg.prefix(200))")
            }

            if let errorJson = try? JSONSerialization.jsonObject(with: errorData) as? [String: Any],
               let error = errorJson["error"] as? [String: Any] {
                let errorMessage = error["message"] as? String ?? "Unknown error"
                throw ModelError.apiError("Gemini API Error: \(errorMessage) (Model: \(model))")
            }
            throw ModelError.httpError(httpResponse.statusCode)
        }

        var fullContent = ""
        var buffer = ""
        var pendingBytes = Data()
        var objectCount = 0

        // Parse streaming JSON responses
        // Gemini sends data in chunks that may split JSON objects
        for try await byte in bytes {
            // Accumulate bytes until they form a whole UTF-8 character. A lone
            // byte of a multi-byte character is not a string, and decoding
            // byte by byte silently dropped every accented letter, CJK
            // character and emoji from the reply.
            pendingBytes.append(byte)
            guard let decoded = String(data: pendingBytes, encoding: .utf8) else {
                // UTF-8 characters are at most four bytes; anything longer
                // that still won't decode is malformed — drop it, don't stall.
                if pendingBytes.count >= 4 { pendingBytes.removeAll() }
                continue
            }
            pendingBytes.removeAll()
            buffer.append(decoded)

            // Try to extract complete JSON objects from buffer
            // Look for complete objects by matching braces
            var searchStart = buffer.startIndex

            while searchStart < buffer.endIndex {
                // Find opening brace
                guard let openBrace = buffer[searchStart...].firstIndex(of: "{") else {
                    break
                }

                // Count braces to find the matching closing brace, skipping
                // string values: streamed code is full of unbalanced braces
                // ("func f() {"), and counting those lost the object and
                // every one after it.
                var braceCount = 0
                var inString = false
                var escaped = false
                var closeBrace: String.Index?

                for index in buffer[openBrace...].indices {
                    let char = buffer[index]
                    if inString {
                        if escaped {
                            escaped = false
                        } else if char == "\\" {
                            escaped = true
                        } else if char == "\"" {
                            inString = false
                        }
                        continue
                    }
                    if char == "\"" {
                        inString = true
                    } else if char == "{" {
                        braceCount += 1
                    } else if char == "}" {
                        braceCount -= 1
                        if braceCount == 0 {
                            closeBrace = index
                            break
                        }
                    }
                }

                // If we found a complete object, parse it
                if let closeBrace = closeBrace {
                    let objectString = String(buffer[openBrace...closeBrace])

                    objectCount += 1
                    if objectCount <= 2 {
                        print("🔵 Gemini object \(objectCount) (\(objectString.count) chars)")
                    }

                    // Try to parse this JSON object
                    if let jsonData = objectString.data(using: .utf8),
                       let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] {

                        // Check for error
                        if let error = json["error"] as? [String: Any] {
                            let errorMessage = error["message"] as? String ?? "Unknown error"
                            print("🔴 Gemini API error: \(errorMessage)")
                            throw ModelError.apiError("Gemini: \(errorMessage)")
                        }

                        // Extract text from candidates
                        if let candidates = json["candidates"] as? [[String: Any]],
                           let firstCandidate = candidates.first,
                           let content = firstCandidate["content"] as? [String: Any],
                           let parts = content["parts"] as? [[String: Any]] {

                            for part in parts {
                                if let text = part["text"] as? String {
                                    ModelStreamLimits.append(&fullContent, text)
                                    await setOutput(to: fullContent)
                                }
                            }
                        }

                        // Capture real token counts from Gemini's usageMetadata field.
                        // Gemini includes this in every chunk; the last one has the final totals.
                        if let usage = json["usageMetadata"] as? [String: Any] {
                            if let inputToks  = usage["promptTokenCount"]     as? Int { self.lastInputTokens  = inputToks }
                            if let outputToks = usage["candidatesTokenCount"] as? Int { self.lastOutputTokens = outputToks }
                        }
                    }

                    // Remove processed object from buffer
                    // Calculate the next position after the closing brace
                    if closeBrace < buffer.endIndex {
                        let nextIndex = buffer.index(after: closeBrace)
                        if nextIndex < buffer.endIndex {
                            buffer = String(buffer[nextIndex...])
                        } else {
                            buffer = ""
                        }
                    }
                    searchStart = buffer.startIndex
                } else {
                    // No complete object found, wait for more data
                    break
                }
            }
        }

        print("✅ Gemini complete: \(objectCount) objects, \(fullContent.count) chars")
        let trimmedContent = fullContent.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmedContent.isEmpty {
            print("🔴 Gemini returned empty content!")
            await setOutput(to: "...")
            return "..."
        }

        await setOutput(to: trimmedContent)
        return trimmedContent
    }
}

// MARK: - Ollama Client Extension
extension CloudModelClient {
    func makeOllamaRequest(
        prompt: String,
        model: String,
        baseURL: String,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = []
    ) async throws -> String {
        guard let validatedBase = await EndpointValidator.connectionURL(baseURL),
              let url = URL(string: "\(validatedBase.absoluteString)/api/chat") else {
            throw ModelError.invalidURL
        }

        try await ServerWake().prepare(validatedBase)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600  // 10 minutes timeout

        // Build messages array for chat endpoint
        var messages: [[String: Any]] = []

        // Add conversation history
        for chat in ToolCallParser.pruneToolOutputs(from: history).suffix(CodeSessionNativeTools.defaultHistoryTurns) {
            let role = chat.role == .user ? "user" : "assistant"
            messages.append(["role": role, "content": chat.content])
        }

        // Add current user message with optional images
        let imagesToProcess = imageDataArray.isEmpty ? (imageData != nil ? [imageData!] : []) : imageDataArray

        var userMessage: [String: Any] = ["role": "user", "content": prompt]

        // Add images as base64-encoded strings if provided
        if !imagesToProcess.isEmpty {
            let base64Images = imagesToProcess.map { $0.base64EncodedString() }
            userMessage["images"] = base64Images
        }

        messages.append(userMessage)

        let requestBody: [String: Any] = [
            "model": model,
            "messages": messages,
            "stream": false
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
        let (data, response) = try await UnpinnedSession.shared.data(for: request)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            // If chat endpoint fails, try the older generate endpoint
            return try await makeOllamaGenerateRequest(
                prompt: prompt,
                model: model,
                baseURL: baseURL,
                history: history,
                imageData: imageData,
                imageDataArray: imageDataArray
            )
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = json["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw ModelError.invalidResponse
        }

        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Streaming version of Ollama request - updates output progressively as tokens arrive
    func makeOllamaRequestStreaming(
        prompt: String,
        model: String,
        baseURL: String,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = [],
        systemPrompt: String = ""
    ) async throws -> String {
        guard let validatedBase = await EndpointValidator.connectionURL(baseURL),
              let url = URL(string: "\(validatedBase.absoluteString)/api/chat") else {
            throw ModelError.invalidURL
        }

        try await ServerWake().prepare(validatedBase) {
            await self.setOutput(to: String(localized: "Waking the server…"))
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600  // 10 minutes timeout

        // Build messages array for chat endpoint
        var messages: [[String: Any]] = []

        // Prepend system message when provided (e.g. code session tool definitions)
        if !systemPrompt.isEmpty {
            messages.append(["role": "system", "content": systemPrompt])
        }

        // Add conversation history (excluding any history that already contains tool definitions
        // to avoid duplicating them when a system message is provided)
        for chat in ToolCallParser.pruneToolOutputs(from: history).suffix(CodeSessionNativeTools.historyTurnLimit(systemPrompt: systemPrompt)) {
            let role = chat.role == .user ? "user" : "assistant"
            messages.append(["role": role, "content": chat.content])
        }

        // Add current user message with optional images
        let imagesToProcess = imageDataArray.isEmpty ? (imageData != nil ? [imageData!] : []) : imageDataArray

        var userMessage: [String: Any] = ["role": "user", "content": prompt]

        // Add images as base64-encoded strings if provided
        if !imagesToProcess.isEmpty {
            let base64Images = imagesToProcess.map { $0.base64EncodedString() }
            userMessage["images"] = base64Images
        }

        messages.append(userMessage)

        let requestBody: [String: Any] = [
            "model": model,
            "messages": messages,
            "stream": true  // Enable streaming
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)

        // Clear output before starting
        await setOutput(to: "")

        // Use bytes stream for NDJSON parsing
        let (bytes, response) = try await UnpinnedSession.shared.bytes(for: request)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            // If chat endpoint fails, try the older generate endpoint with streaming
            return try await makeOllamaGenerateRequestStreaming(
                prompt: prompt,
                model: model,
                baseURL: baseURL,
                history: history,
                imageData: imageData,
                imageDataArray: imageDataArray,
                systemPrompt: systemPrompt
            )
        }

        var fullContent = ""
        var byteBuffer = Data()

        // Parse NDJSON stream - each line is a complete JSON object (with proper UTF-8 handling)
        for try await byte in bytes {
            byteBuffer.append(byte)
            // Round 15: split on the newline BYTE and decode only a complete line (the old code re-decoded the whole buffer after every byte, O(n^2) for a body
            // with no newline, and the buffer was unbounded), with a cap on one line.
            guard byte == 0x0A else {
                if byteBuffer.count > ModelStreamLimits.maxLineBytes { throw ModelError.apiError("The model's response contains a line that is too large (over 4 MB).") }
                continue
            }
            let bufferString = String(decoding: byteBuffer, as: UTF8.self)

            // Process complete lines (lines ending with \n)
            var remaining = bufferString
            while let newlineIndex = remaining.firstIndex(of: "\n") {
                let line = String(remaining[..<newlineIndex])
                remaining = String(remaining[remaining.index(after: newlineIndex)...])

                // Skip empty lines
                guard !line.isEmpty else { continue }

                // Parse JSON chunk
                guard let jsonData = line.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
                    continue
                }

                // Extract content from message
                if let message = json["message"] as? [String: Any],
                   let content = message["content"] as? String {
                    ModelStreamLimits.append(&fullContent, content)
                    await setOutput(to: fullContent)
                }

                // Check if done — final chunk includes real token counts from Ollama.
                if let done = json["done"] as? Bool, done {
                    if let inputToks = json["prompt_eval_count"] as? Int { self.lastInputTokens = inputToks }
                    if let outputToks = json["eval_count"] as? Int { self.lastOutputTokens = outputToks }
                    break
                }
            }

            // Keep only the unprocessed portion in the buffer
            byteBuffer = remaining.data(using: .utf8) ?? Data()
        }

        let trimmedContent = fullContent.trimmingCharacters(in: .whitespacesAndNewlines)
        await setOutput(to: trimmedContent.isEmpty ? "..." : trimmedContent)

        return trimmedContent.isEmpty ? "..." : trimmedContent
    }

    // Fallback to older generate endpoint for compatibility with streaming
    private func makeOllamaGenerateRequestStreaming(
        prompt: String,
        model: String,
        baseURL: String,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = [],
        systemPrompt: String = ""
    ) async throws -> String {
        guard let validatedBase = await EndpointValidator.connectionURL(baseURL),
              let url = URL(string: "\(validatedBase.absoluteString)/api/generate") else {
            throw ModelError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600  // 10 minutes timeout

        // Build conversation context
        var contextPrompt = ""
        for chat in ToolCallParser.pruneToolOutputs(from: history).suffix(CodeSessionNativeTools.historyTurnLimit(systemPrompt: systemPrompt)) {
            let role = chat.role == .user ? "User" : "Assistant"
            contextPrompt += "\(role): \(chat.content)\n"
        }
        contextPrompt += "User: \(prompt)\nAssistant: "

        var requestBody: [String: Any] = [
            "model": model,
            "prompt": contextPrompt,
            "stream": true  // Enable streaming
        ]

        // Pass system prompt when provided (e.g. code session tool definitions)
        if !systemPrompt.isEmpty {
            requestBody["system"] = systemPrompt
        }

        // Add images as base64-encoded strings if provided
        let imagesToProcess = imageDataArray.isEmpty ? (imageData != nil ? [imageData!] : []) : imageDataArray
        if !imagesToProcess.isEmpty {
            let base64Images = imagesToProcess.map { $0.base64EncodedString() }
            requestBody["images"] = base64Images
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)

        // Clear output before starting
        await setOutput(to: "")

        // Use bytes stream for NDJSON parsing
        let (bytes, response) = try await UnpinnedSession.shared.bytes(for: request)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            throw ModelError.httpError(httpResponse.statusCode)
        }

        var fullContent = ""
        var byteBuffer = Data()

        // Parse NDJSON stream - each line is a complete JSON object (with proper UTF-8 handling)
        for try await byte in bytes {
            byteBuffer.append(byte)
            // Round 15: split on the newline BYTE and decode only a complete line (the old code re-decoded the whole buffer after every byte, O(n^2) for a body
            // with no newline, and the buffer was unbounded), with a cap on one line.
            guard byte == 0x0A else {
                if byteBuffer.count > ModelStreamLimits.maxLineBytes { throw ModelError.apiError("The model's response contains a line that is too large (over 4 MB).") }
                continue
            }
            let bufferString = String(decoding: byteBuffer, as: UTF8.self)

            // Process complete lines (lines ending with \n)
            var remaining = bufferString
            while let newlineIndex = remaining.firstIndex(of: "\n") {
                let line = String(remaining[..<newlineIndex])
                remaining = String(remaining[remaining.index(after: newlineIndex)...])

                // Skip empty lines
                guard !line.isEmpty else { continue }

                // Parse JSON chunk
                guard let jsonData = line.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
                    continue
                }

                // Extract response text
                if let responseText = json["response"] as? String {
                    ModelStreamLimits.append(&fullContent, responseText)
                    await setOutput(to: fullContent)
                }

                // Check if done — final chunk includes real token counts from Ollama.
                if let done = json["done"] as? Bool, done {
                    if let inputToks = json["prompt_eval_count"] as? Int { self.lastInputTokens = inputToks }
                    if let outputToks = json["eval_count"] as? Int { self.lastOutputTokens = outputToks }
                    break
                }
            }

            // Keep only the unprocessed portion in the buffer
            byteBuffer = remaining.data(using: .utf8) ?? Data()
        }

        let trimmedContent = fullContent.trimmingCharacters(in: .whitespacesAndNewlines)
        await setOutput(to: trimmedContent.isEmpty ? "..." : trimmedContent)

        return trimmedContent.isEmpty ? "..." : trimmedContent
    }

    // Fallback to older generate endpoint for compatibility
    private func makeOllamaGenerateRequest(
        prompt: String,
        model: String,
        baseURL: String,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = []
    ) async throws -> String {
        guard let validatedBase = await EndpointValidator.connectionURL(baseURL),
              let url = URL(string: "\(validatedBase.absoluteString)/api/generate") else {
            throw ModelError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600  // 10 minutes timeout

        // Build conversation context
        var contextPrompt = ""
        for chat in ToolCallParser.pruneToolOutputs(from: history).suffix(CodeSessionNativeTools.defaultHistoryTurns) {
            let role = chat.role == .user ? "User" : "Assistant"
            contextPrompt += "\(role): \(chat.content)\n"
        }
        contextPrompt += "User: \(prompt)\nAssistant: "

        var requestBody: [String: Any] = [
            "model": model,
            "prompt": contextPrompt,
            "stream": false
        ]

        // Add images as base64-encoded strings if provided
        let imagesToProcess = imageDataArray.isEmpty ? (imageData != nil ? [imageData!] : []) : imageDataArray
        if !imagesToProcess.isEmpty {
            let base64Images = imagesToProcess.map { $0.base64EncodedString() }
            requestBody["images"] = base64Images
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
        let (data, response) = try await UnpinnedSession.shared.data(for: request)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            throw ModelError.httpError(httpResponse.statusCode)
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let responseText = json["response"] as? String else {
            throw ModelError.invalidResponse
        }

        return responseText.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    
    func fetchOllamaModels(baseURL: String) async -> [String] {
        // Non-throwing convenience for background callers (ChatView refresh,
        // AriHelpersRegistry, etc.). Silently swallows errors. Use
        // fetchOllamaModelsThrowing for user-facing validation that needs
        // to distinguish "connected but empty" from "failed to connect".
        (try? await fetchOllamaModelsThrowing(baseURL: baseURL)) ?? []
    }

    /// Variant that surfaces the real failure reason. Use this for UI
    /// validation buttons so the user can tell connection failures
    /// apart from a server that simply has no models pulled.
    func fetchOllamaModelsThrowing(baseURL: String) async throws -> [String] {
        guard let validatedBase = await EndpointValidator.connectionURL(baseURL),
              let url = URL(string: "\(validatedBase.absoluteString)/api/tags") else {
            throw OllamaCheckError.invalidURL
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await UnpinnedSession.shared.data(from: url)
        } catch {
            throw OllamaCheckError.network(error.localizedDescription)
        }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw OllamaCheckError.httpStatus(http.statusCode)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["models"] as? [[String: Any]] else {
            throw OllamaCheckError.invalidResponse
        }
        return models.compactMap { $0["name"] as? String }
    }
}

/// Surfaced by fetchOllamaModelsThrowing so callers can show a real reason.
enum OllamaCheckError: LocalizedError {
    case invalidURL
    case network(String)
    case httpStatus(Int)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid URL. Use http://<lan-ip>:11434 or https:// for remote servers."
        case .network(let detail):
            return "Couldn't reach server: \(detail)"
        case .httpStatus(let code):
            return "Server responded with HTTP \(code)"
        case .invalidResponse:
            return "Unexpected response from server (not an Ollama API endpoint?)"
        }
    }
}

// MARK: - AWS Bedrock Client Extension
extension CloudModelClient {

    /// Bedrock InvokeModel (non-streaming) using Anthropic Messages API format
    /// Supports both IAM SigV4 signing and Bearer token authentication.
    func makeBedrockRequest(
        prompt: String,
        model: String,
        credentials: AWSCredentials? = nil,
        region: AWSBedrockRegion,
        history: [Chat] = [],
        systemPrompt: String = "",
        useFIPS: Bool = false,
        bearerToken: String? = nil
    ) async throws -> String {
        // Fortress Mode (GovCloud-only) is enforced here, in the client, so no caller (the
        // image overloads in Bot, Shortcuts, helpers) can reach a commercial region without it.
        guard FortressMode.shared.isRegionAllowed(region) else {
            throw ModelError.apiError("Fortress Mode (GovCloud-only) is active: \(region.displayName) is not a GovCloud region.")
        }
        if Self.bedrockUsesMessagesEndpoint(model) {
            return try await makeBedrockMessagesRequest(
                prompt: prompt, model: model, credentials: credentials, region: region,
                history: history, systemPrompt: systemPrompt, bearerToken: bearerToken, stream: false)
        }
        let endpoint = useFIPS ? region.bedrockFIPSEndpoint : region.bedrockEndpoint
        // Use cross-region inference profile ID for on-demand models
        let inferenceModelId = Self.bedrockInferenceProfileId(for: model, region: region)
        let encodedModel = inferenceModelId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? inferenceModelId
        let urlString = "\(endpoint)/model/\(encodedModel)/invoke"

        guard let url = URL(string: urlString) else {
            throw ModelError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 600

        let body = buildBedrockRequestBody(
            prompt: prompt,
            model: model,
            history: history,
            systemPrompt: systemPrompt
        )

        let bodyData = try JSONSerialization.data(withJSONObject: body)

        // Apply authentication
        if let token = bearerToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.httpBody = bodyData
        } else if let creds = credentials {
            let signer = AWSSigV4Signer(credentials: creds, region: region)
            signer.sign(request: &request, body: bodyData)
            request.httpBody = bodyData
        } else {
            throw ModelError.missingAPIKey
        }

        let (data, response) = try await PinnedSession.shared.data(for: request)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            if let errorJson = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let message = errorJson["message"] as? String {
                throw ModelError.apiError("Bedrock API Error: \(message)")
            }
            throw ModelError.httpError(httpResponse.statusCode)
        }

        return try parseBedrockResponse(data: data, model: model)
    }

    /// Bedrock InvokeModelWithResponseStream (streaming) for real-time token output
    /// Supports both IAM SigV4 signing and Bearer token authentication.
    func makeBedrockRequestStreaming(
        prompt: String,
        model: String,
        credentials: AWSCredentials? = nil,
        region: AWSBedrockRegion,
        history: [Chat] = [],
        systemPrompt: String = "",
        useFIPS: Bool = false,
        bearerToken: String? = nil
    ) async throws -> String {
        // Fortress Mode (GovCloud-only) is enforced here, in the client, so no caller (the
        // image overloads in Bot, Shortcuts, helpers) can reach a commercial region without it.
        guard FortressMode.shared.isRegionAllowed(region) else {
            throw ModelError.apiError("Fortress Mode (GovCloud-only) is active: \(region.displayName) is not a GovCloud region.")
        }
        if Self.bedrockUsesMessagesEndpoint(model) {
            return try await makeBedrockMessagesRequest(
                prompt: prompt, model: model, credentials: credentials, region: region,
                history: history, systemPrompt: systemPrompt, bearerToken: bearerToken, stream: true)
        }
        let endpoint = useFIPS ? region.bedrockFIPSEndpoint : region.bedrockEndpoint
        // Use cross-region inference profile ID for on-demand models
        let inferenceModelId = Self.bedrockInferenceProfileId(for: model, region: region)
        let encodedModel = inferenceModelId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? inferenceModelId
        let urlString = "\(endpoint)/model/\(encodedModel)/invoke-with-response-stream"

        guard let url = URL(string: urlString) else {
            throw ModelError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/vnd.amazon.eventstream", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 600

        let body = buildBedrockRequestBody(
            prompt: prompt,
            model: model,
            history: history,
            systemPrompt: systemPrompt
        )

        let bodyData = try JSONSerialization.data(withJSONObject: body)

        // Apply authentication
        if let token = bearerToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.httpBody = bodyData
        } else if let creds = credentials {
            let signer = AWSSigV4Signer(credentials: creds, region: region)
            signer.sign(request: &request, body: bodyData)
            request.httpBody = bodyData
        } else {
            throw ModelError.missingAPIKey
        }

        await setOutput(to: "")

        let (bytes, response) = try await PinnedSession.shared.bytes(for: request)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            var errorData = Data()
            for try await byte in bytes {
                errorData.append(byte)
            }
            if let errorJson = try? JSONSerialization.jsonObject(with: errorData) as? [String: Any],
               let message = errorJson["message"] as? String {
                throw ModelError.apiError("Bedrock API Error: \(message)")
            }
            throw ModelError.httpError(httpResponse.statusCode)
        }

        var fullContent = ""
        var byteBuffer = Data()

        // AWS Bedrock uses a binary event stream format:
        // [4 bytes total_length][4 bytes headers_length][4 bytes prelude_crc]
        // [headers][payload][4 bytes message_crc]
        for try await byte in bytes {
            byteBuffer.append(byte)

            // Need at least 12 bytes for the prelude
            while byteBuffer.count >= 12 {
                let totalLength = Int(UInt32(bigEndian: byteBuffer[0..<4].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }))
                let headersLength = Int(UInt32(bigEndian: byteBuffer[4..<8].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }))

                // Round 16: a frame is at least the 12-byte prelude plus the 4-byte message CRC, and at most 16 MB. A declared length of 0 used to
                // consume nothing and spin this loop for good; a huge one made the buffer grow without bound while waiting for it.
                guard Self.bedrockFrameLengthsValid(totalLength: totalLength, headersLength: headersLength) else {
                    throw ModelError.apiError("Bedrock API Error: malformed event stream frame")
                }

                // Wait for full message
                guard byteBuffer.count >= totalLength else { break }

                // Extract one complete message
                let messageData = byteBuffer.prefix(totalLength)
                byteBuffer = Data(byteBuffer.dropFirst(totalLength))

                // Payload starts after prelude (12 bytes) + headers
                let payloadStart = 12 + headersLength
                let payloadEnd = totalLength - 4 // subtract message CRC
                guard payloadEnd > payloadStart else { continue }

                let payloadData = messageData[payloadStart..<payloadEnd]

                // Parse headers to check event type
                var headerType = ""
                var headerOffset = 12
                let headersEnd = 12 + headersLength
                while headerOffset < headersEnd && headerOffset < messageData.count {
                    let nameLen = Int(messageData[headerOffset])
                    headerOffset += 1
                    guard headerOffset + nameLen <= headersEnd else { break }
                    let name = String(data: messageData[headerOffset..<(headerOffset + nameLen)], encoding: .utf8) ?? ""
                    headerOffset += nameLen
                    let valueType = messageData[headerOffset]
                    headerOffset += 1
                    if valueType == 7 { // String type
                        guard headerOffset + 2 <= headersEnd else { break }
                        let valueLen = Int(UInt16(bigEndian: messageData[headerOffset..<(headerOffset + 2)].withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }))
                        headerOffset += 2
                        guard headerOffset + valueLen <= headersEnd else { break }
                        let value = String(data: messageData[headerOffset..<(headerOffset + valueLen)], encoding: .utf8) ?? ""
                        headerOffset += valueLen
                        if name == ":event-type" {
                            headerType = value
                        }
                    } else {
                        // Skip other header types
                        break
                    }
                }

                // Skip exception events
                if headerType == "exception" || headerType.isEmpty {
                    // Try parsing as JSON error
                    if let json = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
                       let message = json["message"] as? String {
                        throw ModelError.apiError("Bedrock API Error: \(message)")
                    }
                    continue
                }

                // Parse the payload JSON
                guard let json = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else {
                    continue
                }

                // The payload contains a "bytes" field with base64-encoded inner JSON
                if let bytesPayload = json["bytes"] as? String,
                   let decodedData = Data(base64Encoded: bytesPayload),
                   let innerJson = try? JSONSerialization.jsonObject(with: decodedData) as? [String: Any] {

                    // Handle Anthropic-style events (Claude on Bedrock)
                    if let innerType = innerJson["type"] as? String {
                        switch innerType {
                        case "message_start":
                            if let msg = innerJson["message"] as? [String: Any],
                               let usage = msg["usage"] as? [String: Any],
                               let inputToks = usage["input_tokens"] as? Int {
                                self.lastInputTokens = inputToks
                                self.lastOutputTokens = 0
                            }
                        case "content_block_delta":
                            if let delta = innerJson["delta"] as? [String: Any],
                               let text = delta["text"] as? String {
                                ModelStreamLimits.append(&fullContent, text)
                                await setOutput(to: fullContent)
                            }
                        case "message_delta":
                            if let usage = innerJson["usage"] as? [String: Any],
                               let outputToks = usage["output_tokens"] as? Int {
                                self.lastOutputTokens = outputToks
                            }
                        case "message_stop":
                            break
                        default:
                            break
                        }
                    }
                    // Handle Titan/Llama/Mistral style responses
                    else if let outputText = innerJson["outputText"] as? String {
                        ModelStreamLimits.append(&fullContent, outputText)
                        await setOutput(to: fullContent)
                    }
                    else if let generation = innerJson["generation"] as? String {
                        ModelStreamLimits.append(&fullContent, generation)
                        await setOutput(to: fullContent)
                    }
                }
            }
        }

        let trimmedContent = fullContent.trimmingCharacters(in: .whitespacesAndNewlines)
        await setOutput(to: trimmedContent.isEmpty ? "..." : trimmedContent)

        return trimmedContent.isEmpty ? "..." : trimmedContent
    }

    // MARK: - Bedrock Inference Profile

    /// Maps a raw model ID to a cross-region inference profile ID.
    /// AWS Bedrock requires inference profile IDs (e.g. "us.anthropic.claude-sonnet-4-20250514-v1:0")
    /// for on-demand invocation of newer models.
    private static func bedrockInferenceProfileId(for model: String, region: AWSBedrockRegion) -> String {
        // If the model already has a geographic prefix (us., eu., ap.), use as-is
        for prefix in bedrockGeoPrefixes {
            if model.hasPrefix(prefix) {
                return model
            }
        }
        // If it's an ARN or custom ID, use as-is
        if model.hasPrefix("arn:") || model.contains("/") {
            return model
        }
        // Add the region's geographic prefix for cross-region inference
        return "\(region.inferenceProfilePrefix).\(model)"
    }

    /// Cross-region inference-profile prefixes ("us.anthropic.claude-…").
    private static let bedrockGeoPrefixes = ["global.", "us-gov.", "us.", "eu.", "apac.", "jp.", "au."]

    // MARK: - Bedrock Messages endpoint

    /// Whether `model` is served by Bedrock's Messages-API endpoint
    /// (bedrock-mantle.<region>.api.aws/anthropic/v1/messages) rather than
    /// InvokeModel. platform.claude.com's "Claude in Amazon Bedrock" page puts
    /// Opus 4.7 and everything after it, plus Haiku 4.5, there under bare ids
    /// like "anthropic.claude-opus-5-5"; the ARN-versioned ids on its legacy
    /// page ("anthropic.claude-opus-4-6-v1", "anthropic.claude-sonnet-4-6",
    /// "…-20251001-v1:0") stay on InvokeModel. That family split is the one
    /// the temperature gate already draws, so a new model needs no edit here.
    static func bedrockUsesMessagesEndpoint(_ model: String) -> Bool {
        let vendorModel = bedrockVendorModelId(model)
        guard vendorModel.hasPrefix("anthropic.") else { return false }
        let bare = String(vendorModel.dropFirst("anthropic.".count))
        if bare.range(of: #"-v\d+(:\d+)?$"#, options: .regularExpression) != nil { return false }
        return anthropicModelRejectsTemperature(bare) || bare.lowercased() == "claude-haiku-4-5"
    }

    /// One Messages-API call to Bedrock. Same body as api.anthropic.com (the
    /// model goes in the body, there is no `anthropic_version` field), SigV4
    /// service "bedrock-mantle" or the bearer token in `x-api-key`, and the
    /// ordinary Anthropic SSE stream when streaming.
    private func makeBedrockMessagesRequest(
        prompt: String,
        model: String,
        credentials: AWSCredentials?,
        region: AWSBedrockRegion,
        history: [Chat],
        systemPrompt: String,
        bearerToken: String?,
        stream: Bool
    ) async throws -> String {
        guard !region.isGovCloud else {
            throw ModelError.apiError("Bedrock API Error: \(model) is served through Bedrock's Messages endpoint, which AWS does not offer in GovCloud regions. Choose a commercial region, or an InvokeModel model such as Claude Sonnet 4.6.")
        }
        guard let url = URL(string: "\(region.bedrockMessagesEndpoint)/anthropic/v1/messages") else {
            throw ModelError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(stream ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.timeoutInterval = 600

        var body = buildAnthropicBedrockBody(
            prompt: prompt, model: Self.bedrockVendorModelId(model), history: history, systemPrompt: systemPrompt)
        body["model"] = model
        if stream { body["stream"] = true }
        let bodyData = try JSONSerialization.data(withJSONObject: body)

        if let token = bearerToken {
            request.setValue(token, forHTTPHeaderField: "x-api-key")
        } else if let creds = credentials {
            let signer = AWSSigV4Signer(credentials: creds, region: region, service: "bedrock-mantle")
            signer.sign(request: &request, body: bodyData)
        } else {
            throw ModelError.missingAPIKey
        }
        request.httpBody = bodyData

        if !stream {
            let (data, response) = try await PinnedSession.shared.data(for: request)
            if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
                throw Self.bedrockMessagesError(data, status: httpResponse.statusCode)
            }
            return try parseBedrockResponse(data: data, model: model)
        }

        await setOutput(to: "")
        let (bytes, response) = try await PinnedSession.shared.bytes(for: request)
        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            var errorData = Data()
            for try await byte in bytes {
                errorData.append(byte)
            }
            throw Self.bedrockMessagesError(errorData, status: httpResponse.statusCode)
        }
        return try await consumeAnthropicEventStream(bytes)
    }

    /// The Messages endpoint answers with Anthropic's `{"error":{"message"}}`
    /// shape; AWS's own gateway errors are a flat `{"message"}`.
    private static func bedrockMessagesError(_ data: Data, status: Int) -> ModelError {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = json["error"] as? [String: Any], let message = error["message"] as? String {
                return .apiError("Bedrock API Error: \(message)")
            }
            if let message = json["message"] as? String {
                return .apiError("Bedrock API Error: \(message)")
            }
        }
        return .httpError(status)
    }

    /// The vendor model id behind an inference-profile id, which is what the
    /// request body and the temperature gate depend on:
    /// "us.meta.llama3-…" → "meta.llama3-…".
    static func bedrockVendorModelId(_ model: String) -> String {
        for prefix in bedrockGeoPrefixes where model.hasPrefix(prefix) {
            return String(model.dropFirst(prefix.count))
        }
        return model
    }

    // MARK: - Bedrock Request Body Builders

    private func buildBedrockRequestBody(
        prompt: String,
        model profileOrModel: String,
        history: [Chat],
        systemPrompt: String
    ) -> [String: Any] {
        // Route by vendor, not by the profile's geographic prefix: a
        // "us.meta.llama…" profile must get the Llama body, not Anthropic's.
        let model = Self.bedrockVendorModelId(profileOrModel)
        if model.hasPrefix("anthropic.") {
            return invokeModelAnthropicBody(prompt: prompt, model: model, history: history, systemPrompt: systemPrompt)
        } else if model.hasPrefix("meta.") {
            return buildLlamaBedrockBody(prompt: prompt, history: history, systemPrompt: systemPrompt)
        } else if model.hasPrefix("amazon.") {
            return buildTitanBedrockBody(prompt: prompt, history: history, systemPrompt: systemPrompt)
        } else if model.hasPrefix("mistral.") {
            return buildMistralBedrockBody(prompt: prompt, history: history, systemPrompt: systemPrompt)
        } else {
            return invokeModelAnthropicBody(prompt: prompt, model: model, history: history, systemPrompt: systemPrompt)
        }
    }

    /// InvokeModel wants the Messages body plus `anthropic_version`; the
    /// Messages endpoint rejects that field and takes `model` instead.
    private func invokeModelAnthropicBody(prompt: String, model: String, history: [Chat], systemPrompt: String) -> [String: Any] {
        var body = buildAnthropicBedrockBody(prompt: prompt, model: model, history: history, systemPrompt: systemPrompt)
        body["anthropic_version"] = "bedrock-2023-05-31"
        return body
    }

    private func buildAnthropicBedrockBody(prompt: String, model: String, history: [Chat], systemPrompt: String) -> [String: Any] {
        var messages: [[String: Any]] = []
        for chat in ToolCallParser.pruneToolOutputs(from: history).suffix(CodeSessionNativeTools.historyTurnLimit(systemPrompt: systemPrompt)) {
            let role = chat.role == .user ? "user" : "assistant"
            messages.append(["role": role, "content": chat.content])
        }
        messages.append(["role": "user", "content": prompt])

        let system = systemPrompt.isEmpty ? "You are a helpful assistant named Ari." : "You are a helpful assistant named Ari.\n\n\(systemPrompt)"

        var body: [String: Any] = [
            "messages": messages,
            "max_tokens": 4096,
            "system": system
        ]
        // Bedrock model ids are like "anthropic.claude-opus-4-7-..." — strip
        // the "anthropic." vendor prefix before applying the same gate the
        // direct Anthropic API uses.
        let bareModel = model.hasPrefix("anthropic.") ? String(model.dropFirst("anthropic.".count)) : model
        if !CloudModelClient.anthropicModelRejectsTemperature(bareModel) {
            body["temperature"] = 0.7
        }
        return body
    }

    private func buildLlamaBedrockBody(prompt: String, history: [Chat], systemPrompt: String) -> [String: Any] {
        let system = systemPrompt.isEmpty ? "You are a helpful assistant named Ari." : "You are a helpful assistant named Ari.\n\n\(systemPrompt)"
        var contextPrompt = "<|begin_of_text|><|start_header_id|>system<|end_header_id|>\n\(system)<|eot_id|>"

        for chat in ToolCallParser.pruneToolOutputs(from: history).suffix(CodeSessionNativeTools.historyTurnLimit(systemPrompt: systemPrompt)) {
            let role = chat.role == .user ? "user" : "assistant"
            contextPrompt += "<|start_header_id|>\(role)<|end_header_id|>\n\(chat.content)<|eot_id|>"
        }
        contextPrompt += "<|start_header_id|>user<|end_header_id|>\n\(prompt)<|eot_id|><|start_header_id|>assistant<|end_header_id|>"

        return [
            "prompt": contextPrompt,
            "max_gen_len": 4096,
            "temperature": 0.7
        ]
    }

    private func buildTitanBedrockBody(prompt: String, history: [Chat], systemPrompt: String) -> [String: Any] {
        var contextPrompt = ""
        for chat in ToolCallParser.pruneToolOutputs(from: history).suffix(CodeSessionNativeTools.historyTurnLimit(systemPrompt: systemPrompt)) {
            let role = chat.role == .user ? "User" : "Bot"
            contextPrompt += "\(role): \(chat.content)\n"
        }
        contextPrompt += "User: \(prompt)\nBot: "

        return [
            "inputText": contextPrompt,
            "textGenerationConfig": [
                "maxTokenCount": 4096,
                "temperature": 0.7,
                "topP": 0.9
            ]
        ]
    }

    private func buildMistralBedrockBody(prompt: String, history: [Chat], systemPrompt: String) -> [String: Any] {
        let system = systemPrompt.isEmpty ? "You are a helpful assistant named Ari." : "You are a helpful assistant named Ari.\n\n\(systemPrompt)"
        var contextPrompt = "<s>"

        for chat in ToolCallParser.pruneToolOutputs(from: history).suffix(CodeSessionNativeTools.historyTurnLimit(systemPrompt: systemPrompt)) {
            if chat.role == .user {
                contextPrompt += "[INST] \(chat.content) [/INST]"
            } else {
                contextPrompt += " \(chat.content)</s>"
            }
        }
        contextPrompt += "[INST] \(system)\n\n\(prompt) [/INST]"

        return [
            "prompt": contextPrompt,
            "max_tokens": 4096,
            "temperature": 0.7
        ]
    }

    private func parseBedrockResponse(data: Data, model: String) throws -> String {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ModelError.invalidResponse
        }

        if let content = json["content"] as? [[String: Any]],
           let firstContent = content.first,
           let text = firstContent["text"] as? String {
            if let usage = json["usage"] as? [String: Any] {
                if let input = usage["input_tokens"] as? Int { self.lastInputTokens = input }
                if let output = usage["output_tokens"] as? Int { self.lastOutputTokens = output }
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let results = json["results"] as? [[String: Any]],
           let first = results.first,
           let outputText = first["outputText"] as? String {
            return outputText.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let generation = json["generation"] as? String {
            return generation.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let outputs = json["outputs"] as? [[String: Any]],
           let first = outputs.first,
           let text = first["text"] as? String {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        throw ModelError.invalidResponse
    }
}

// MARK: - Image Generation
extension CloudModelClient {
    /// - Parameter negativePrompt: what to steer away from for THIS request,
    ///   from the conversation's Negative tab. nil leaves the stored setting
    ///   (Draw Things' `DrawThings_NegativePrompt`, or the picture model's own)
    ///   in charge. Only the engines that take one — Draw Things and on-device
    ///   diffusion — can use it; the hosted image APIs have no such parameter.
    func generateImage(from prompt: String, apiKey: String, provider: ModelProvider = .openai, inputImageDataArray: [Data] = [], negativePrompt: String? = nil) async -> URL? {
        lastImageGenerationError = nil
        // On this device, with Apple's Core ML Stable Diffusion. Text to image
        // only: the pipelines Ari downloads carry no image encoder.
        if provider == .local {
            do {
                return try await LocalDiffusion.shared.generatePNGFile(
                    prompt: prompt,
                    negativePrompt: negativePrompt ?? ""
                )
            } catch {
                lastImageGenerationError = error.localizedDescription
                return nil
            }
        }
        // Handle Draw Things separately as it doesn't require an API key
        if provider == .drawThings {
            let selectedModel = UserDefaults.standard.string(forKey: "SelectedDrawThingsModel")
            // An attached image turns this into an edit / image-to-image run.
            return await generateDrawThingsImage(
                from: prompt,
                model: selectedModel,
                inputImage: inputImageDataArray.first,
                negativePrompt: negativePrompt
            )
        }
        
        // ComfyUI and LocalAI run on the user's own hardware and need no key.
        if provider == .comfyUI {
            return await generateComfyUIMedia(
                prompt: prompt,
                inputImage: inputImageDataArray.first,
                negativePrompt: negativePrompt
            )
        }
        if provider == .localAI {
            return await generateLocalAIMedia(
                prompt: prompt,
                inputImage: inputImageDataArray.first,
                negativePrompt: negativePrompt
            )
        }

        // Everything below leaves for a third party.
        do { try Self.checkFortress(provider) } catch {
            lastImageGenerationError = FortressMode.shared.blockedMessage(for: provider)
            return nil
        }

        // Determine URL and model based on provider
        let urlString: String
        let model: String
        
        switch provider {
        case .grok:
            // Honour an Imagine image model the user picked; otherwise the
            // cheap 1.0 model for generation and 2.0 for edits (the former
            // "quality" edit model retires 2026-11-02 and is served by 2.0).
            let selectedGrok = UserDefaults.standard.string(forKey: "SelectedGrokModel") ?? ""
            let pickedImageModel = (selectedGrok.hasPrefix("grok-imagine-image") && selectedGrok != "grok-imagine-image-quality")
                ? selectedGrok : nil
            if !inputImageDataArray.isEmpty {
                urlString = "https://api.x.ai/v1/images/edits"
                model = pickedImageModel ?? "grok-imagine-image-2.0"
            } else {
                urlString = "https://api.x.ai/v1/images/generations"
                model = pickedImageModel ?? "grok-imagine-image"
            }
        case .openai:
            // Use the selected OpenAI model for image generation
            // (gpt-image-1.x is deprecated — gpt-image-2 is the current line)
            let selectedModel = UserDefaults.standard.string(forKey: "SelectedOpenAIModel") ?? "gpt-image-2"
            if selectedModel.hasPrefix("gpt-image-") {
                model = selectedModel
            } else {
                model = "gpt-image-2"
            }
            if !inputImageDataArray.isEmpty {
                urlString = "https://api.openai.com/v1/images/edits"
            } else {
                urlString = "https://api.openai.com/v1/images/generations"
            }
        case .gemini:
            // Use Gemini image generation models (GA line: gemini-nano-banana-2.1,
            // gemini-3-pro-image, gemini-3.1-flash-image, gemini-3.1-flash-lite-image
            // — all served via generateContent; Imagen's predict endpoint is retired)
            let selectedModel = UserDefaults.standard.string(forKey: "SelectedGeminiModel") ?? "gemini-3.1-flash-image"
            if ModelSelectionHelper.isGeminiImageModel(selectedModel) && !selectedModel.hasPrefix("imagen-") {
                model = selectedModel
            } else {
                model = "gemini-3.1-flash-image"
            }
            urlString = "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent"
        default:
            // Other providers don't support image generation yet
            return nil
        }
        
        guard let url = URL(string: urlString) else {
            return nil
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"

        // Set authentication header per provider
        if provider == .gemini {
            request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        } else {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600  // 10 minutes timeout

        // Different parameters based on provider
        var requestBody: [String: Any] = [:]

        if provider == .gemini {
            // Both Gemini image models use generateContent API format
            let aspectRatio = UserDefaults.standard.string(forKey: "GeminiImage_AspectRatio") ?? "1:1"
            let imageSize = UserDefaults.standard.string(forKey: "GeminiImage_Size") ?? "1K"
            let personGeneration = UserDefaults.standard.string(forKey: "GeminiImage_PersonGeneration") ?? "ALLOW_ADULT"

            let imageConfig: [String: Any] = [
                "aspectRatio": aspectRatio,
                "imageSize": imageSize,
                "personGeneration": personGeneration
            ]

            var parts: [[String: Any]] = [["text": prompt]]
            for imageData in inputImageDataArray {
                parts.append(["inlineData": ["mimeType": "image/jpeg", "data": imageData.base64EncodedString()]])
            }

            requestBody = [
                "contents": [
                    [
                        "parts": parts
                    ]
                ],
                "generationConfig": [
                    "responseModalities": ["TEXT", "IMAGE"],
                    "imageConfig": imageConfig
                ]
            ]
        } else if provider == .grok {
            let aspectRatio = UserDefaults.standard.string(forKey: "GrokImage_AspectRatio") ?? "auto"
            let resolution = UserDefaults.standard.string(forKey: "GrokImage_Resolution") ?? "1k"

            requestBody["prompt"] = prompt
            requestBody["n"] = 1
            requestBody["model"] = model
            requestBody["response_format"] = "url"
            requestBody["aspect_ratio"] = aspectRatio
            requestBody["resolution"] = resolution

            if !inputImageDataArray.isEmpty {
                if inputImageDataArray.count == 1 {
                    let base64 = inputImageDataArray[0].base64EncodedString()
                    requestBody["image"] = ["url": "data:image/jpeg;base64,\(base64)", "type": "image_url"]
                } else {
                    var imageArray: [[String: Any]] = []
                    for imageData in inputImageDataArray.prefix(3) {
                        let base64 = imageData.base64EncodedString()
                        imageArray.append(["url": "data:image/jpeg;base64,\(base64)", "type": "image_url"])
                    }
                    requestBody["images"] = imageArray
                }
            }
        } else if provider == .openai && !inputImageDataArray.isEmpty {
            // OpenAI image editing uses multipart/form-data
            let boundary = "Boundary-\(UUID().uuidString)"
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

            var body = Data()
            func appendField(_ name: String, _ value: String) {
                body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
            }
            func appendFile(_ name: String, _ data: Data, filename: String, mimeType: String) {
                body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\nContent-Type: \(mimeType)\r\n\r\n".data(using: .utf8)!)
                body.append(data)
                body.append("\r\n".data(using: .utf8)!)
            }

            appendField("model", model)
            appendField("prompt", prompt)
            appendField("n", "1")
            let imageSize = UserDefaults.standard.string(forKey: "ImageGeneration_Size") ?? "1024x1024"
            appendField("size", imageSize)

            for (index, imageData) in inputImageDataArray.prefix(1).enumerated() {
                appendFile("image\(index > 0 ? "[]" : "")", imageData, filename: "image\(index).png", mimeType: "image/png")
            }

            body.append("--\(boundary)--\r\n".data(using: .utf8)!)
            request.httpBody = body
        } else {
            // OpenAI image generation uses JSON
            requestBody["prompt"] = prompt
            requestBody["n"] = 1
            requestBody["model"] = model
            let imageSize = UserDefaults.standard.string(forKey: "ImageGeneration_Size") ?? "1024x1024"
            requestBody["size"] = imageSize

            let imageQuality = UserDefaults.standard.string(forKey: "ImageGeneration_Quality") ?? "auto"
            if imageQuality != "auto" {
                requestBody["quality"] = imageQuality
            }
        }

        do {
            if request.httpBody == nil {
                request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
            }
            let (data, response) = try await PinnedSession.shared.data(for: request)
            
            if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
                var errorMsg = "HTTP \(httpResponse.statusCode)"
                if let errorJson = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    print("\(provider) image generation error (status \(httpResponse.statusCode)):")
                    if let error = errorJson["error"] as? [String: Any] {
                        let message = error["message"] as? String ?? "Unknown"
                        print("  Model: \(model)")
                        print("  Message: \(message)")
                        print("  Type: \(error["type"] ?? "Unknown")")
                        print("  Code: \(error["code"] ?? "Unknown")")
                        errorMsg = message
                    } else if let message = errorJson["message"] as? String {
                        errorMsg = message
                    } else {
                        print("  Error details unavailable (status \(httpResponse.statusCode))")
                    }
                }
                lastImageGenerationError = errorMsg
                return nil
            }
            
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                print("Failed to parse JSON response for model \(model)")
                return nil
            }

            // Handle Gemini image response format (generateContent API)
            if provider == .gemini {
                guard let candidates = json["candidates"] as? [[String: Any]],
                      let firstCandidate = candidates.first,
                      let content = firstCandidate["content"] as? [String: Any],
                      let parts = content["parts"] as? [[String: Any]] else {
                    print("No candidates/content/parts in Gemini generateContent response for model \(model)")
                    print("Response keys: \(json.keys)")
                    return nil
                }

                // Find the part with inlineData (image)
                for part in parts {
                    if let inlineData = part["inlineData"] as? [String: Any],
                       let mimeType = inlineData["mimeType"] as? String,
                       mimeType.starts(with: "image/"),
                       let base64String = inlineData["data"] as? String {
                        guard let imageData = Data(base64Encoded: base64String) else {
                            print("Failed to decode base64 image data from Gemini for model \(model)")
                            return nil
                        }
                        // Marking re-encodes as PNG, so the extension follows
                        // what the bytes are now rather than what Gemini sent.
                        let marked = InvisibleWatermark.markIfEnabled(imageData)
                        let ext = InvisibleWatermark.isPNG(marked) ? "png"
                            : (mimeType == "image/jpeg" ? "jpg" : "png")
                        // TempFileManager.write, not Data.write: a generation that
                        // finishes while the Mac is locked or asleep can have its
                        // protected write refused ("You don't have permission to
                        // save …"); write() retries without the protection class.
                        let tempURL = TempFileManager.shared.createTempURL(filename: "gemini_generated", ext: ext)
                        return try TempFileManager.shared.write(
                            marked, to: tempURL, options: [.atomic, .completeFileProtection])
                    }
                }
                print("No image part found in Gemini generateContent response for model \(model)")
                return nil
            }

            // Handle OpenAI/Grok response format
            guard let dataArray = json["data"] as? [[String: Any]],
                  let firstImage = dataArray.first else {
                print("No data array in response for model \(model)")
                return nil
            }

            // Check for both 'url' and 'b64_json' formats
            // gpt-image models use b64_json format
            if let urlString = firstImage["url"] as? String,
               let imageURL = URL(string: urlString),
               let scheme = imageURL.scheme?.lowercased(),
               let host = imageURL.host?.lowercased(),
               scheme == "https",
               host.hasSuffix(".openai.com") || host.hasSuffix(".blob.core.windows.net") || host.hasSuffix(".x.ai") || host.hasSuffix(".grok.com") {
                return imageURL
            } else if let b64String = firstImage["b64_json"] as? String {
                guard let imageData = Data(base64Encoded: b64String) else {
                    print("Failed to decode base64 image data for model \(model)")
                    return nil
                }
                // Save base64 image to temporary file (with tracking prefix for cleanup)
                // Through TempFileManager.write so a write refused while the Mac
                // is locked/asleep (".completeFileProtection") is retried instead
                // of surfacing as "Failed to generate image".
                let tempURL = TempFileManager.shared.createTempURL(filename: "generated_image", ext: "png")
                return try TempFileManager.shared.write(
                    InvisibleWatermark.markIfEnabled(imageData),
                    to: tempURL,
                    options: [.atomic, .completeFileProtection]
                )
            } else {
                print("No valid image URL or base64 data in response for model \(model)")
                print("Available keys: \(firstImage.keys)")
                return nil
            }
        } catch {
            print("\(provider) image generation error: \(error)")
            return nil
        }
    }
    
    // MARK: - Draw Things Support

    /// Shared configuration for every Draw Things call.
    static func drawThingsClient() -> DrawThingsGRPCClientV2 {
        let serverURL = UserDefaults.standard.string(forKey: "DrawThings_Server_URL") ?? "http://127.0.0.1:7888"
        let sharedSecret = KeychainManager.shared.getString(forKey: KeychainManager.drawThingsSharedSecret)
        return DrawThingsGRPCClientV2(baseURL: serverURL, sharedSecret: sharedSecret)
    }

    func fetchDrawThingsModels() async -> [String:String] {
        // Non-throwing convenience for background callers.
        (try? await fetchDrawThingsModelsThrowing()) ?? [:]
    }

    /// Throwing variant for user-facing Validate Connection — surfaces a real
    /// reason on failure (invalid URL, server unreachable, etc).
    func fetchDrawThingsModelsThrowing() async throws -> [String:String] {
        try await CloudModelClient.drawThingsClient().fetchModelsThrowing()
    }

    /// Full catalog: real model names, LoRAs, ControlNets and upscalers.
    func fetchDrawThingsCatalog() async throws -> DrawThingsCatalog {
        try await CloudModelClient.drawThingsClient().fetchCatalog()
    }

    // MARK: - Draw Things Image Generation

    /// Builds the generation request from the stored settings, resolving the
    /// Builds a request from the model's own profile, taking only the choices
    /// that are genuinely the user's — what to make, how big, how long — from
    /// settings.
    private static func profileDrivenRequest(
        prompt: String,
        profile: DrawThingsModelProfile,
        resolved: DrawThingsModel?,
        catalog: DrawThingsCatalog?,
        selection: String?,
        inputImage: Data?,
        negativePrompt: String? = nil,
        defaults: UserDefaults
    ) -> DrawThingsGenerationRequest {
        var request = DrawThingsGenerationRequest()
        request.prompt = prompt
        request.negativePrompt = negativePrompt
            ?? defaults.string(forKey: "DrawThings_NegativePrompt") ?? ""
        request.modelFile = resolved?.file ?? selection

        request.sampler = profile.sampler
        request.steps = profile.steps
        request.guidanceScale = profile.guidanceScale
        request.shift = profile.shift
        request.resolutionDependentShift = profile.resolutionDependentShift
        request.clipSkip = profile.clipSkip

        let storedAspect = defaults.string(forKey: "DrawThings_Aspect")
        let aspect = storedAspect.flatMap { DrawThingsAspect(rawValue: $0) } ?? profile.defaultAspect
        let size = profile.size(for: aspect)
        request.width = size.width
        request.height = size.height

        if let seed = defaults.object(forKey: "DrawThings_Seed") as? Int, seed != -1 {
            request.seed = seed
        }
        if let lorasData = defaults.data(forKey: "DrawThings_LoRAs"),
           let loras = try? JSONDecoder().decode([DrawThingsLoRASelection].self, from: lorasData) {
            request.loras = loras
        }

        if profile.isVideo, !profile.frameChoices.isEmpty {
            let requested = defaults.object(forKey: "DrawThings_NumFrames") as? Int
            request.numFrames = profile.nearestFrameCount(to: requested ?? profile.defaultFrames)
            request.framesPerSecond = defaults.object(forKey: "DrawThings_FPS") as? Int
                ?? profile.framesPerSecond

            // Both halves of a two-expert model, when the other half is there.
            // Only one of them is a "model" in the catalog sense, so the pair
            // is resolved by name rather than by asking the user.
            if let pairing = profile.refiner,
               let file = request.modelFile,
               let refinerFile = pairing.refinerFile(for: file),
               catalog?.model(forFile: refinerFile) != nil {
                request.refinerModelFile = refinerFile
                request.refinerStart = pairing.start
                request.stage2Steps = pairing.stage2Steps
                request.stage2Guidance = pairing.stage2Guidance
                request.stage2Shift = pairing.stage2Shift
            }
        }

        if inputImage != nil {
            switch profile.imageRole {
            case .imageToImage(let defaultStrength):
                request.strength = (defaults.object(forKey: "DrawThings_Strength") as? Double)
                    .map(Float.init) ?? defaultStrength
            case .startFrame(let guidance, let strength):
                request.startFrameGuidance = guidance
                request.strength = strength
            case .unsupported:
                break
            }
        }

        request.inputImage = profile.imageRole == .unsupported ? nil : inputImage
        return request
    }

    /// selected model through the catalog so the server always receives a file
    /// name rather than a display name.
    /// - Parameter negativePrompt: this request's own negative prompt, which
    ///   wins over the stored `DrawThings_NegativePrompt` setting.
    static func drawThingsRequest(
        prompt: String,
        model: String? = nil,
        inputImage: Data? = nil,
        negativePrompt: String? = nil
    ) -> DrawThingsGenerationRequest {
        let defaults = UserDefaults.standard
        let catalog = DrawThingsGRPCClientV2.cachedCatalog()
        let selection = model ?? defaults.string(forKey: "SelectedDrawThingsModel")
        let resolved = catalog?.resolve(selection)

        // A recognised model is driven by its own published configuration
        // unless the user has deliberately taken the wheel. The pickers hold
        // whatever was last chosen for some other model, and a video model
        // inheriting a still model's sampler and resolution is how a clip ends
        // up as noise.
        let profile = DrawThingsModelProfiles.profile(for: resolved)
        let advanced = defaults.bool(forKey: "DrawThings_AdvancedSettings")
        if let profile, !advanced {
            return profileDrivenRequest(
                prompt: prompt,
                profile: profile,
                resolved: resolved,
                catalog: catalog,
                selection: selection,
                inputImage: inputImage,
                negativePrompt: negativePrompt,
                defaults: defaults
            )
        }

        var request = DrawThingsGenerationRequest()
        request.prompt = prompt
        request.negativePrompt = negativePrompt
            ?? defaults.string(forKey: "DrawThings_NegativePrompt") ?? ""
        request.modelFile = resolved?.file ?? selection
        request.steps = defaults.object(forKey: "DrawThings_Steps") as? Int ?? 20
        request.guidanceScale = Float(defaults.object(forKey: "DrawThings_GuidanceScale") as? Double ?? 7.0)

        // Fall back to the model's native resolution rather than a blanket 1024:
        // running SDXL at 512 produces mush, and video models have their own size.
        let nativeSize = resolved?.defaultPixelSize ?? 1024
        request.width = defaults.object(forKey: "DrawThings_Width") as? Int ?? nativeSize
        request.height = defaults.object(forKey: "DrawThings_Height") as? Int ?? nativeSize

        if let seed = defaults.object(forKey: "DrawThings_Seed") as? Int, seed != -1 {
            request.seed = seed
        }
        if let rawSampler = defaults.object(forKey: "DrawThings_Sampler") as? Int,
           let sampler = SamplerType(rawValue: Int8(truncatingIfNeeded: rawSampler)) {
            request.sampler = sampler
        }
        if let clipSkip = defaults.object(forKey: "DrawThings_ClipSkip") as? Int {
            request.clipSkip = clipSkip
        }
        if let strength = defaults.object(forKey: "DrawThings_Strength") as? Double {
            request.strength = Float(strength)
        }
        #if DEBUG
        print("🖼️ [DrawThings] inputImage=\(inputImage?.count ?? -1) bytes, strength=\(request.strength)")
        #endif
        if defaults.object(forKey: "DrawThings_Strength") == nil, inputImage != nil {
            // `strength` is how much of the input image to DISCARD, and it
            // defaults to 1.0 — "ignore it entirely". With no explicit setting,
            // an attached photo was faithfully encoded, sent, and then thrown
            // away by the sampler, so image-to-image looked like a no-op.
            //
            // This is the image-to-VIDEO dial too, and it is not optional there:
            // at 1.0 the server discards the attached frame and the clip has
            // nothing to do with it. Measured on wan_v2.2_5b_ti2v at 33 frames,
            // same seed and prompt — 0.65 holds the source and leaves the prompt
            // almost no room, 0.8 lets the prompt through but the late frames
            // start to smear, 1.0 loses the source entirely. 0.7 is the same
            // starting point either way; the Edit Strength picker moves it.
            request.strength = 0.7
        }
        if let lorasData = defaults.data(forKey: "DrawThings_LoRAs"),
           let loras = try? JSONDecoder().decode([DrawThingsLoRASelection].self, from: lorasData) {
            request.loras = loras
        }

        // Video: only meaningful for models that produce frames.
        let requestedFrames = defaults.object(forKey: "DrawThings_NumFrames") as? Int
        if let frames = requestedFrames, frames > 1, resolved?.isVideo ?? false {
            request.numFrames = frames
            request.framesPerSecond = defaults.object(forKey: "DrawThings_FPS") as? Int ?? 16

            // Video models are flow-matching, and the image defaults are all
            // wrong for them: a Karras sampler solves the wrong objective, the
            // server's shift of 1 is far below what Wan is trained around, and
            // resolution-dependent shift multiplies that shift by the frame
            // count until the last steps never reach clean latents. Each of
            // those alone turns a clip into noise, so a video generation gets
            // the settings Draw Things itself uses regardless of the image-side
            // picker, and an explicitly chosen flow sampler is still honoured.
            request.sampler = DrawThingsGenerationRequest.videoSampler(replacing: request.sampler)
            request.shift = (defaults.object(forKey: "DrawThings_Shift") as? Double)
                .map(Float.init) ?? DrawThingsGenerationRequest.videoShift
            request.resolutionDependentShift = false
        }

        request.inputImage = inputImage
        return request
    }

    private func generateDrawThingsImage(
        from prompt: String,
        model: String? = nil,
        inputImage: Data? = nil,
        negativePrompt: String? = nil
    ) async -> URL? {
        let request = CloudModelClient.drawThingsRequest(
            prompt: prompt,
            model: model,
            inputImage: inputImage,
            negativePrompt: negativePrompt
        )
        let client = CloudModelClient.drawThingsClient()
        let handler = drawThingsProgressHandler

        do {
            var frames: [Data] = []
            var isVideo = false

            for try await event in client.generate(request) {
                switch event {
                case .progress(let progress):
                    handler?(progress)
                case .completed(let result):
                    frames = result.frames
                    isVideo = result.isVideo
                }
            }

            guard let first = frames.first else {
                lastImageGenerationError = DrawThingsError.noImageReturned.localizedDescription
                return nil
            }

            if isVideo, frames.count > 1 {
                let fps = request.framesPerSecond
                if let videoURL = await DrawThingsVideoWriter.write(frames: frames, framesPerSecond: fps) {
                    return videoURL
                }
                // Fall through to the first frame if muxing failed — better a
                // still than nothing after a long generation.
            }

            // Go through TempFileManager.write, not Data.write: the URL was
            // built before a generation that takes a minute or more, and the
            // directory can be gone by now. It also clears the previous file at
            // this fixed name and reports the real error if it still fails.
            let candidate = TempFileManager.shared.createTempURL(filename: "drawthings_image", ext: "png")
            return try TempFileManager.shared.write(
                InvisibleWatermark.markIfEnabled(first),
                to: candidate,
                options: [.atomic, .completeFileProtection]
            )
        } catch is CancellationError {
            return nil
        } catch {
            print("Draw Things generation error: \(error)")
            lastImageGenerationError = error.localizedDescription
            return nil
        }
    }
}

// MARK: - Grok Video Generation
extension CloudModelClient {

    /// Response from Grok video generation request
    struct GrokVideoResponse {
        let requestId: String
        let status: String
        let url: String?
        let duration: Int?
        let aspectRatio: String?
        let resolution: String?
        let error: String?
    }

    /// Creates a new video generation job with Grok Imagine Video
    /// Returns the request ID for polling
    func createGrokVideo(
        prompt: String,
        apiKey: String,
        model: String = "grok-imagine-video",
        duration: Int = 5,
        aspectRatio: String? = nil,
        resolution: String? = nil,
        inputImageData: Data? = nil
    ) async throws -> String {
        try Self.checkFortress(.grok)
        guard let url = URL(string: "https://api.x.ai/v1/videos/generations") else {
            throw ModelError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 120

        var requestBody: [String: Any] = [
            "model": model,
            "prompt": prompt,
            "duration": duration
        ]

        if let aspectRatio = aspectRatio {
            requestBody["aspect_ratio"] = aspectRatio
        }

        if let resolution = resolution {
            requestBody["resolution"] = resolution
        }

        // If image data is provided, include it as base64
        if let imageData = inputImageData {
            let base64String = imageData.base64EncodedString()
            requestBody["image"] = ["url": "data:image/jpeg;base64,\(base64String)"]
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)

        let (data, response) = try await PinnedSession.shared.data(for: request)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 && httpResponse.statusCode != 201 {
            if let errorJson = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let error = errorJson["error"] as? [String: Any] {
                let errorMessage = error["message"] as? String ?? "Unknown error"
                print("Grok Video API Error \(httpResponse.statusCode): \(errorMessage)")
                throw ModelError.apiError("Grok Video API Error: \(errorMessage)")
            }
            throw ModelError.httpError(httpResponse.statusCode)
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let requestId = json["request_id"] as? String else {
            throw ModelError.invalidResponse
        }

        return requestId
    }

    /// Gets the current status of a Grok video generation job
    func getGrokVideoStatus(requestId: String, apiKey: String) async throws -> GrokVideoResponse {
        guard let url = URL(string: "https://api.x.ai/v1/videos/\(requestId)") else {
            throw ModelError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30

        let (data, response) = try await PinnedSession.shared.data(for: request)

        // Accept both 200 (completed) and 202 (still processing) as valid responses
        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 && httpResponse.statusCode != 202 {
            if let errorJson = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let error = errorJson["error"] as? [String: Any] {
                let errorMessage = error["message"] as? String ?? "Unknown error"
                throw ModelError.apiError("Grok Video API Error: \(errorMessage)")
            }
            throw ModelError.httpError(httpResponse.statusCode)
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ModelError.invalidResponse
        }

        // The Grok video API returns the video info nested in a "video" object when complete
        // Response format: { "video": { "url": "...", "duration": 5, ... }, "model": "..." }
        var status: String
        var videoUrl: String? = nil
        var duration: Int? = nil
        var aspectRatio: String? = nil
        var resolution: String? = nil
        var errorMessage: String? = nil

        if let videoObj = json["video"] as? [String: Any] {
            // Video object exists - check if it has a URL (completed)
            if let url = videoObj["url"] as? String {
                status = "completed"
                videoUrl = url
                duration = videoObj["duration"] as? Int
                aspectRatio = videoObj["aspect_ratio"] as? String
                resolution = videoObj["resolution"] as? String
            } else {
                // Video object exists but no URL yet - still processing
                status = "in_progress"
            }
        } else if let statusStr = json["status"] as? String {
            // Fallback to status field if present
            status = statusStr
        } else if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 202 {
            // 202 means still processing
            status = "in_progress"
        } else {
            status = "pending"
        }

        if let error = json["error"] as? [String: Any] {
            errorMessage = error["message"] as? String
            status = "failed"
        }

        return GrokVideoResponse(
            requestId: requestId,
            status: status,
            url: videoUrl,
            duration: duration,
            aspectRatio: aspectRatio,
            resolution: resolution,
            error: errorMessage
        )
    }

    /// Downloads video from URL (validated against trusted Grok/xAI domains)
    func downloadGrokVideo(from urlString: String) async throws -> Data {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased() else {
            throw ModelError.invalidURL
        }

        // Only allow HTTPS to trusted xAI domains to prevent SSRF
        guard scheme == "https",
              host == "api.x.ai" || host.hasSuffix(".x.ai") || host.hasSuffix(".grok.com") else {
            throw ModelError.apiError("Video download URL is not from a trusted xAI domain")
        }

        let (data, response) = try await PinnedSession.shared.data(from: url)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            throw ModelError.httpError(httpResponse.statusCode)
        }

        return data
    }

    /// Generates a video and waits for completion (polling)
    func generateGrokVideoAndWait(
        prompt: String,
        apiKey: String,
        model: String = "grok-imagine-video",
        duration: Int = 5,
        aspectRatio: String? = nil,
        resolution: String? = nil,
        inputImageData: Data? = nil,
        onProgress: ((String) -> Void)? = nil
    ) async throws -> (videoData: Data, videoUrl: String) {
        // Create the video job
        let requestId = try await createGrokVideo(
            prompt: prompt,
            apiKey: apiKey,
            model: model,
            duration: duration,
            aspectRatio: aspectRatio,
            resolution: resolution,
            inputImageData: inputImageData
        )

        print("🎬 Grok video job created: \(requestId)")
        onProgress?("queued")

        // Poll for completion
        var attempts = 0
        let maxAttempts = 180  // 30 minutes max (10s intervals)

        while attempts < maxAttempts {
            try await Task.sleep(nanoseconds: Self.videoPollIntervalNanoseconds)  // 10 seconds between polls
            attempts += 1

            let status = try await getGrokVideoStatus(requestId: requestId, apiKey: apiKey)

            print("🎬 Grok video status: \(status.status)")
            onProgress?(status.status)

            switch status.status {
            case "completed":
                guard let videoUrl = status.url else {
                    throw ModelError.invalidResponse
                }
                print("🎬 Grok video completed! Downloading...")
                let videoData = try await downloadGrokVideo(from: videoUrl)
                return (videoData, videoUrl)

            case "failed":
                let errorMessage = status.error ?? "Video generation failed"
                throw ModelError.apiError(errorMessage)

            case "queued", "in_progress", "pending":
                continue

            default:
                print("⚠️ Unknown status: \(status.status)")
                continue
            }
        }

        throw ModelError.apiError("Video generation timed out after 30 minutes")
    }

    /// Generates a video from an image (image-to-video)
    func generateGrokVideoFromImage(
        prompt: String,
        imageData: Data,
        apiKey: String,
        duration: Int = 5,
        aspectRatio: String? = nil,
        resolution: String? = nil,
        onProgress: ((String) -> Void)? = nil
    ) async throws -> (videoData: Data, videoUrl: String) {
        return try await generateGrokVideoAndWait(
            prompt: prompt,
            apiKey: apiKey,
            duration: duration,
            aspectRatio: aspectRatio,
            resolution: resolution,
            inputImageData: imageData,
            onProgress: onProgress
        )
    }

    // MARK: - Gemini Omni Flash Video Generation

    /// Generates a video with Gemini Omni Flash (`gemini-omni-1.1-flash`),
    /// the model Google replaced the Veo 3.1 previews with on 2026-10-22.
    ///
    /// Omni is served by the Interactions API: one synchronous POST that
    /// returns the clip inline as base64 (or, with URI delivery, a file to
    /// download). There is no operation to poll and no duration parameter —
    /// the model picks the clip length from the prompt, so `durationSeconds`
    /// from the Veo-era settings is not sent.
    private func generateGeminiOmniVideo(
        prompt: String,
        model: String,
        apiKey: String,
        aspectRatio: String,
        resolution: String,
        inputImageData: Data?,
        onProgress: ((String) -> Void)?
    ) async throws -> Data {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions") else {
            throw ModelError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.timeoutInterval = 600

        var input: [[String: Any]] = []
        if let imageData = inputImageData {
            input.append(["type": "image", "mime_type": "image/jpeg", "data": imageData.base64EncodedString()])
        }
        input.append(["type": "text", "text": prompt])

        var requestBody: [String: Any] = [
            "model": model,
            "input": input,
            "response_format": [
                "type": "video",
                "aspect_ratio": aspectRatio,
                "resolution": resolution
            ]
        ]
        if inputImageData != nil {
            requestBody["generation_config"] = ["video_config": ["task": "image_to_video"]]
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
        onProgress?("queued")

        let (data, response) = try await PinnedSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ModelError.invalidResponse
        }
        if httpResponse.statusCode != 200 {
            if let errorJson = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let error = errorJson["error"] as? [String: Any] {
                let errorMessage = error["message"] as? String ?? "Unknown error"
                print("🔴 Gemini Omni Error: \(errorMessage)")
                throw ModelError.apiError("Gemini Omni Error: \(errorMessage)")
            }
            print("🔴 Gemini Omni HTTP Error: Status code \(httpResponse.statusCode)")
            throw ModelError.httpError(httpResponse.statusCode)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            print("🔴 Gemini Omni failed to parse JSON response")
            throw ModelError.invalidResponse
        }

        if let status = json["status"] as? String, status != "completed" {
            let detail = (json["error"] as? [String: Any])?["message"] as? String ?? status
            throw ModelError.apiError("Gemini Omni generation failed: \(detail)")
        }

        // The clip is in the model_output step's content.
        let steps = json["steps"] as? [[String: Any]] ?? []
        for step in steps where (step["type"] as? String) == "model_output" {
            for item in step["content"] as? [[String: Any]] ?? [] where (item["type"] as? String) == "video" {
                if let base64 = item["data"] as? String, let bytes = Data(base64Encoded: base64) {
                    onProgress?("downloading")
                    return bytes
                }
                if let uri = item["uri"] as? String {
                    onProgress?("downloading")
                    return try await downloadGeminiVideo(from: uri, apiKey: apiKey)
                }
            }
        }
        print("🔴 Gemini Omni response has no video content")
        throw ModelError.invalidResponse
    }

    // MARK: - Gemini Video Generation

    /// Generates a video with Gemini and waits for completion. Omni Flash ids
    /// go through the Interactions API; anything else takes the legacy Veo
    /// predictLongRunning + poll path (Veo 3.1 itself was shut down
    /// 2026-10-22, but the shape is kept for any successor served that way).
    func generateGeminiVideoAndWait(
        prompt: String,
        model: String,
        apiKey: String,
        aspectRatio: String = "16:9",
        resolution: String = "720p",
        durationSeconds: Int = 8,
        inputImageData: Data? = nil,
        onProgress: ((String) -> Void)? = nil
    ) async throws -> Data {
        try Self.checkFortress(.gemini)
        if model.hasPrefix("gemini-omni") {
            print("🎬 Starting Gemini Omni video generation with model: \(model)")
            return try await generateGeminiOmniVideo(
                prompt: prompt, model: model, apiKey: apiKey,
                aspectRatio: aspectRatio, resolution: resolution,
                inputImageData: inputImageData, onProgress: onProgress
            )
        }
        print("🎬 Starting Veo 3.1 video generation with model: \(model)")
        print("   Parameters: aspectRatio=\(aspectRatio), resolution=\(resolution), duration=\(durationSeconds)s")

        // Gemini Veo 3.1 uses predictLongRunning endpoint — API key via header
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):predictLongRunning") else {
            throw ModelError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.timeoutInterval = 600  // 10 minutes timeout

        // Build request body according to Veo 3.1 API format
        var instanceData: [String: Any] = [
            "prompt": prompt
        ]

        // Add input image if provided (for image-to-video)
        if let imageData = inputImageData {
            let base64Image = imageData.base64EncodedString()
            instanceData["referenceImage"] = [
                "bytesBase64Encoded": base64Image
            ]
        }

        let requestBody: [String: Any] = [
            "instances": [instanceData],
            "parameters": [
                "aspectRatio": aspectRatio,
                "resolution": resolution,
                "durationSeconds": durationSeconds
            ]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)

        onProgress?("queued")

        // Make the request
        let (data, response) = try await PinnedSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ModelError.invalidResponse
        }

        // Log raw response for debugging
        if let responseString = String(data: data, encoding: .utf8) {
            print("🔵 Veo 3.1 raw response: \(responseString.prefix(500))")
        }

        if httpResponse.statusCode != 200 {
            // Parse error response
            if let errorJson = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let error = errorJson["error"] as? [String: Any] {
                let errorMessage = error["message"] as? String ?? "Unknown error"
                print("🔴 Veo 3.1 Error: \(errorMessage)")
                throw ModelError.apiError("Gemini Veo Error: \(errorMessage)")
            }
            print("🔴 Veo 3.1 HTTP Error: Status code \(httpResponse.statusCode)")
            throw ModelError.httpError(httpResponse.statusCode)
        }

        // Parse response - should contain operation name for polling
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            print("🔴 Veo 3.1 failed to parse JSON response")
            throw ModelError.invalidResponse
        }

        print("🔵 Veo 3.1 parsed JSON keys: \(json.keys.joined(separator: ", "))")

        // Extract operation name from response
        if let operationName = json["name"] as? String {
            print("🔄 Veo 3.1 operation started: \(operationName)")
            // Poll for completion
            return try await pollGeminiVideoOperation(
                operationName: operationName,
                apiKey: apiKey,
                onProgress: onProgress
            )
        }

        print("🔴 Veo 3.1 response missing 'name' field")
        throw ModelError.apiError("No operation name returned from Veo 3.1 API")
    }

    /// Polls Gemini video generation operation until completion
    private func pollGeminiVideoOperation(
        operationName: String,
        apiKey: String,
        onProgress: ((String) -> Void)?
    ) async throws -> Data {
        var attempts = 0
        let maxAttempts = 180  // 30 minutes max (10s intervals)

        while attempts < maxAttempts {
            try await Task.sleep(nanoseconds: Self.videoPollIntervalNanoseconds)  // 10 seconds
            attempts += 1

            // Validate operationName to prevent path traversal (should match "operations/xxx" format)
            guard operationName.hasPrefix("operations/"),
                  !operationName.contains(".."),
                  let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/\(operationName)") else {
                throw ModelError.invalidURL
            }

            var pollRequest = URLRequest(url: url)
            pollRequest.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
            let (data, response) = try await PinnedSession.shared.data(for: pollRequest)

            // Log polling response for debugging
            if let responseString = String(data: data, encoding: .utf8) {
                print("🔵 Veo polling response (attempt \(attempts)): \(responseString.prefix(500))")
            }

            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
                print("🔴 Veo polling failed with status code: \(statusCode)")
                throw ModelError.invalidResponse
            }

            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                print("🔴 Veo polling failed to parse JSON")
                throw ModelError.invalidResponse
            }

            let done = json["done"] as? Bool ?? false
            print("🔵 Veo polling - done: \(done), keys: \(json.keys.joined(separator: ", "))")

            if done {
                // Check for error first
                if let error = json["error"] as? [String: Any],
                   let message = error["message"] as? String {
                    print("🔴 Veo generation error: \(message)")
                    throw ModelError.apiError("Veo generation failed: \(message)")
                }

                // Log full response structure for debugging
                if let responseData = json["response"] as? [String: Any] {
                    print("🔵 Veo response keys: \(responseData.keys.joined(separator: ", "))")
                }

                // Extract video URI from response.generateVideoResponse.generatedSamples[0].video.uri
                if let response = json["response"] as? [String: Any],
                   let generateVideoResponse = response["generateVideoResponse"] as? [String: Any],
                   let generatedSamples = generateVideoResponse["generatedSamples"] as? [[String: Any]],
                   let firstSample = generatedSamples.first,
                   let video = firstSample["video"] as? [String: Any],
                   let videoUri = video["uri"] as? String {

                    print("✅ Veo 3.1 video generation complete, downloading video")
                    onProgress?("downloading")

                    // Download the video from the URI
                    return try await downloadGeminiVideo(from: videoUri, apiKey: apiKey)
                }

                print("🔴 Veo response missing expected structure")
                throw ModelError.invalidResponse
            }

            // Still in progress
            let metadata = json["metadata"] as? [String: Any]
            let state = metadata?["state"] as? String ?? "processing"
            onProgress?(state)
            print("🎬 Veo video status: \(state) (attempt \(attempts)/\(maxAttempts))")
        }

        throw ModelError.apiError("Video generation timed out after 30 minutes")
    }

    /// Downloads a video from Gemini URI
    private func downloadGeminiVideo(from uri: String, apiKey: String) async throws -> Data {
        guard let url = URL(string: uri),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased() else {
            print("🔴 Invalid download URL")
            throw ModelError.invalidURL
        }

        // Only HTTPS to Google's own download hosts. The API key goes only to the Gemini API
        // host itself: a `storage.googleapis.com` / `*.googleapis.com` URL (signed, or any
        // bucket someone else owns) is fetched with no key, and a redirect never carries one
        // to another origin (PinnedSession strips credential headers on a cross-origin hop).
        guard scheme == "https", url.user == nil, url.password == nil,
              GeminiDownloadPolicy.isTrustedHost(host) else {
            print("🔴 Rejected untrusted video download host")
            throw ModelError.apiError("Video download URL is not from a trusted Google domain")
        }

        print("🔵 Downloading video from trusted Google endpoint")

        var request = URLRequest(url: url)
        if GeminiDownloadPolicy.sendsKey(to: host) { request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key") }
        request.timeoutInterval = 300  // 5 minutes for large video downloads

        let (data, response) = try await PinnedSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            print("🔴 Invalid HTTP response")
            throw ModelError.invalidResponse
        }

        if httpResponse.statusCode != 200 {
            print("🔴 Download failed with status code: \(httpResponse.statusCode)")
            if let errorString = String(data: data, encoding: .utf8) {
                print("🔴 Error response: \(errorString.prefix(500))")
            }
            throw ModelError.httpError(httpResponse.statusCode)
        }

        print("✅ Veo 3.1 video downloaded: \(data.count) bytes")
        return data
    }
}

// MARK: - API Key Validation

/// What asking the provider about a key actually told us.
///
/// A boolean cannot carry the difference between "the provider rejected this
/// key" and "we never reached the provider", and collapsing the two tells
/// someone their key is bad when their Wi-Fi is. Both of those get shown
/// differently now.
enum APIKeyCheck: Equatable {
    case valid
    /// The provider answered, and said this key is not one of theirs.
    case rejected(String)
    /// The key is fine; the account behind it has run out of credit or hit a
    /// spending limit.
    ///
    /// Worth its own case rather than folding into `rejected`, because the two
    /// call for opposite actions and the wrong one costs real effort: a red
    /// cross beside a key is an instruction to go and issue a new key, and a
    /// new key from the same exhausted account fails in exactly the same way.
    case outOfCredit(String)
    /// We never got an answer worth believing.
    case unreachable(String)

    var isValid: Bool { self == .valid }

    /// True when the key itself is good, whatever else is wrong.
    var keyIsGood: Bool {
        if case .outOfCredit = self { return true }
        return isValid
    }

    var explanation: String? {
        switch self {
        case .valid: return nil
        case .rejected(let why): return why
        case .outOfCredit(let why): return why
        case .unreachable(let why): return "Couldn't check: \(why)"
        }
    }

    var symbol: String {
        switch self {
        case .valid: return "checkmark.circle.fill"
        case .rejected: return "xmark.circle.fill"
        case .outOfCredit: return "creditcard.trianglebadge.exclamationmark"
        case .unreachable: return "exclamationmark.circle.fill"
        }
    }
}

extension CloudModelClient {

    /// Asks a provider whether it accepts this key.
    ///
    /// The key is trimmed here, at the boundary, and not only where it is
    /// saved. A key copied out of a provider's console almost always arrives
    /// with a trailing newline; the settings screen was stripping that before
    /// writing to the keychain but validating the raw field, so the chat worked
    /// on the clean key while the badge beside it said "API key invalid" —
    /// which is a good way to make somebody re-issue a key that was fine.
    private func check(
        _ url: String,
        key: String,
        headers: (inout URLRequest, String) -> Void
    ) async -> APIKeyCheck {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .rejected("No key entered.") }
        guard let url = URL(string: url) else { return .unreachable("bad URL") }

        var request = URLRequest(url: url)
        headers(&request, trimmed)
        request.timeoutInterval = 10

        do {
            let (data, response) = try await PinnedSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .unreachable("no response")
            }
            switch http.statusCode {
            case 200:
                return .valid
            case 401, 403:
                let message = Self.providerMessage(data)
                if let message, Self.readsAsBilling(message) { return .outOfCredit(message) }
                return .rejected(message ?? "The provider rejected this key.")
            case 429:
                // A 429 is usually a rate limit, but OpenAI also answers it for
                // an exhausted quota — the body is the only way to tell.
                if let message = Self.providerMessage(data), Self.readsAsBilling(message) {
                    return .outOfCredit(message)
                }
                return .unreachable("rate limited — try again in a moment")
            default:
                let message = Self.providerMessage(data)
                if let message, Self.readsAsBilling(message) { return .outOfCredit(message) }
                let detail = message.map { " — \($0)" } ?? ""
                return .unreachable("the provider answered \(http.statusCode)\(detail)")
            }
        } catch {
            return .unreachable(error.localizedDescription)
        }
    }

    /// Whether a refusal is about money rather than about the key.
    ///
    /// Matched on the message because no two providers agree on the status
    /// code: xAI says 403 for an exhausted team, OpenAI says 429, Anthropic
    /// says 400. The words they use are more consistent than the numbers.
    private static func readsAsBilling(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("credit")
            || lower.contains("spending limit")
            || lower.contains("quota")
            || lower.contains("billing")
            || lower.contains("payment")
            || lower.contains("balance is too low")
    }

    /// The provider's own words, when the body carries any.
    private static func providerMessage(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let error = object["error"] as? String { return error }
        if let error = object["error"] as? [String: Any],
           let message = error["message"] as? String { return message }
        if let message = object["message"] as? String { return message }
        return nil
    }

    func checkOpenAIKey(_ key: String) async -> APIKeyCheck {
        await check("https://api.openai.com/v1/models", key: key) { request, key in
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
    }

    func checkGrokKey(_ key: String) async -> APIKeyCheck {
        await check("https://api.x.ai/v1/models", key: key) { request, key in
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
    }

    func checkAnthropicKey(_ key: String) async -> APIKeyCheck {
        await check("https://api.anthropic.com/v1/models", key: key) { request, key in
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }
    }

    func checkGeminiKey(_ key: String) async -> APIKeyCheck {
        await check("https://generativelanguage.googleapis.com/v1beta/models", key: key) { request, key in
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        }
    }

    // Boolean forms, kept so existing call sites read unchanged.
    func validateOpenAIKey(_ key: String) async -> Bool { await checkOpenAIKey(key).isValid }
    func validateGrokKey(_ key: String) async -> Bool { await checkGrokKey(key).isValid }
    func validateAnthropicKey(_ key: String) async -> Bool { await checkAnthropicKey(key).isValid }
    func validateGeminiKey(_ key: String) async -> Bool { await checkGeminiKey(key).isValid }

    /// Validate AWS Bedrock credentials by calling ListFoundationModels
    func validateBedrockCredentials(_ credentials: AWSCredentials, region: AWSBedrockRegion) async -> Bool {
        let endpoint = "https://bedrock.\(region.rawValue).amazonaws.com"
        guard let url = URL(string: "\(endpoint)/foundation-models") else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 10
        let emptyBody = Data()
        let signer = AWSSigV4Signer(credentials: credentials, region: region, service: "bedrock")
        signer.sign(request: &request, body: emptyBody)
        do {
            let (_, response) = try await PinnedSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch { return false }
    }

    /// Validate a Bedrock bearer token API key by calling ListFoundationModels
    func validateBedrockBearerToken(_ token: String, region: AWSBedrockRegion) async -> Bool {
        let endpoint = "https://bedrock.\(region.rawValue).amazonaws.com"
        guard let url = URL(string: "\(endpoint)/foundation-models") else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10
        do {
            let (_, response) = try await PinnedSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch { return false }
    }

    /// Asks Bedrock what this account can run in `region`: ListFoundationModels
    /// for the models, ListInferenceProfiles for the cross-region ids the newer
    /// ones have to be called by. The answer is cached in BedrockModelCatalog
    /// so every picker reads the same list. Returns [] — and leaves the cache
    /// alone — when the listing fails.
    func fetchBedrockModels(credentials: AWSCredentials? = nil, bearerToken: String? = nil, region: AWSBedrockRegion) async -> [BedrockModelInfo] {
        guard let summaries = await bedrockControlPlaneList(
            path: "/foundation-models?byOutputModality=TEXT", key: "modelSummaries",
            credentials: credentials, bearerToken: bearerToken, region: region) else { return [] }
        // Best effort: an IAM policy that allows ListFoundationModels but not
        // ListInferenceProfiles still gets the models, prefixed at request time.
        let profiles = await bedrockControlPlaneList(
            path: "/inference-profiles?typeEquals=SYSTEM_DEFINED&maxResults=1000", key: "inferenceProfileSummaries",
            credentials: credentials, bearerToken: bearerToken, region: region) ?? []
        let models = Self.bedrockCatalog(from: summaries, profiles: profiles, region: region)
        BedrockModelCatalog.store(models, region: region)
        return models
    }

    /// Turns Bedrock's two listings into one picker list: text models that are
    /// ACTIVE or LEGACY, each under the id it must be invoked by — the bare id
    /// when on-demand is supported, otherwise the region's cross-region
    /// profile (then the global one, then any). Anthropic first, then by vendor.
    static func bedrockCatalog(from summaries: [[String: Any]], profiles: [[String: Any]], region: AWSBedrockRegion) -> [BedrockModelInfo] {
        let preferredPrefixes = ["\(region.inferenceProfilePrefix).", "global."]
        var seen = Set<String>()
        var models: [BedrockModelInfo] = []
        for summary in summaries {
            guard let modelId = summary["modelId"] as? String,
                  let modelName = summary["modelName"] as? String,
                  let providerName = summary["providerName"] as? String else { continue }
            if let inputs = summary["inputModalities"] as? [String], !inputs.contains("TEXT") { continue }
            if let outputs = summary["outputModalities"] as? [String], !outputs.contains("TEXT") { continue }
            if let lifecycle = summary["modelLifecycle"] as? [String: Any],
               let status = lifecycle["status"] as? String, status != "ACTIVE", status != "LEGACY" { continue }
            let inferenceTypes = summary["inferenceTypesSupported"] as? [String] ?? ["ON_DEMAND"]
            var id = modelId
            if !inferenceTypes.contains("ON_DEMAND"), inferenceTypes.contains("INFERENCE_PROFILE") {
                let matching = profiles.compactMap { profile -> String? in
                    guard let profileId = profile["inferenceProfileId"] as? String,
                          let profileModels = profile["models"] as? [[String: Any]],
                          profileModels.contains(where: { ($0["modelArn"] as? String)?.hasSuffix("/\(modelId)") == true })
                    else { return nil }
                    return profileId
                }
                let preferred = preferredPrefixes.compactMap { prefix in matching.first { $0.hasPrefix(prefix) } }.first
                if let chosen = preferred ?? matching.first {
                    id = chosen
                }
            }
            guard seen.insert(id).inserted else { continue }
            models.append(BedrockModelInfo(modelID: id, displayName: modelName, provider: providerName))
        }
        return models.sorted { a, b in
            if (a.provider == "Anthropic") != (b.provider == "Anthropic") { return a.provider == "Anthropic" }
            if a.provider != b.provider { return a.provider < b.provider }
            return a.displayName < b.displayName
        }
    }

    /// One control-plane listing (service "bedrock", not "bedrock-runtime"),
    /// following `nextToken`. Nil when the first page fails; a later page that
    /// fails keeps what was already read.
    private func bedrockControlPlaneList(
        path: String, key: String, credentials: AWSCredentials?, bearerToken: String?, region: AWSBedrockRegion
    ) async -> [[String: Any]]? {
        var items: [[String: Any]] = []
        var nextToken: String?
        repeat {
            var urlString = "\(region.bedrockControlEndpoint)\(path)"
            if let token = nextToken {
                // Unreserved characters only, so the signed query string is
                // the one AWS canonicalises.
                let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
                let encoded = token.addingPercentEncoding(withAllowedCharacters: unreserved) ?? token
                urlString += (path.contains("?") ? "&" : "?") + "nextToken=\(encoded)"
            }
            guard let url = URL(string: urlString) else { return items.isEmpty ? nil : items }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.timeoutInterval = 15
            if let credentials {
                let signer = AWSSigV4Signer(credentials: credentials, region: region, service: "bedrock")
                signer.sign(request: &request, body: Data())
            } else if let bearerToken {
                request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            } else {
                return nil
            }
            do {
                let (data, response) = try await PinnedSession.shared.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let page = json[key] as? [[String: Any]] else { return items.isEmpty ? nil : items }
                items += page
                nextToken = (json["nextToken"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            } catch {
                return items.isEmpty ? nil : items
            }
        } while nextToken != nil
        return items
    }
}
