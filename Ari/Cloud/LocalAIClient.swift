//
//  LocalAIClient.swift
//  Ari
//
//  Pictures and clips from a LocalAI server on the user's own network.
//
//  LocalAI speaks the OpenAI dialect, so its chat and vision models already
//  work through the OpenAI-Compatible endpoints; the settings card offers to
//  add it there in one tap. What that provider can't do is LocalAI's media
//  generation, which is what this file adds:
//
//    • POST /v1/images/generations — `{model, prompt, negative_prompt, size, step}`,
//      plus `file` (base64) for image-to-image. Answers `data[0].url` (a path
//      under /generated-images) or `data[0].b64_json`.
//    • POST /video — `{model, prompt, negative_prompt, start_image, width,
//      height, num_frames, fps, seed, step, response_format}`. Answers the same
//      `data[0]` shape, under /generated-videos.
//
//  Auth is LocalAI's optional API key, sent as a bearer token.
//

import Foundation

// MARK: - Settings

enum LocalAISettings {
    static let serverURLKey = "LocalAI_Server_URL"
    static let selectedModelKey = "SelectedLocalAIModel"
    static let cachedModelsKey = "LocalAI_Cached_Models"
    static let videoModelsKey = "LocalAI_Video_Models"
    static let stepsKey = "LocalAI_Steps"
    static let widthKey = "LocalAI_Width"
    static let heightKey = "LocalAI_Height"
    static let numFramesKey = "LocalAI_NumFrames"
    static let fpsKey = "LocalAI_FPS"
    static let apiKeyKeychainKey = "ari-localai-api-key"

    static let defaultServerURL = "http://127.0.0.1:8080"

    static var serverURL: String {
        get { UserDefaults.standard.string(forKey: serverURLKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: serverURLKey) }
    }

    static var isConfigured: Bool {
        !serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static var selectedModel: String {
        get { UserDefaults.standard.string(forKey: selectedModelKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: selectedModelKey) }
    }

    static var cachedModels: [String] {
        get { UserDefaults.standard.stringArray(forKey: cachedModelsKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: cachedModelsKey) }
    }

    /// Models the user marked as making clips. Seeded from the name when a
    /// model is first seen, because LocalAI's model list doesn't say.
    static var videoModels: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: videoModelsKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: videoModelsKey) }
    }

    static func isVideoModel(_ model: String) -> Bool {
        videoModels.contains(model)
    }

    /// Names that are almost certainly video pipelines.
    static func nameSuggestsVideo(_ model: String) -> Bool {
        let lower = model.lowercased()
        return ["wan", "video", "ltx", "hunyuan", "cogvideo", "longcat", "mochi", "svd", "i2v", "t2v"]
            .contains { lower.contains($0) }
    }

    static var apiKey: String? {
        let value = KeychainManager.shared.getString(forKey: apiKeyKeychainKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty == false) ? value : nil
    }

    /// Fortress Mode: private only while the server is on the user's own network.
    static var isPrivateEndpoint: Bool {
        guard let host = LocalAIURL.root(from: serverURL)?.host?.lowercased() else { return false }
        return EndpointValidator.isLocalOrPrivateHost(host)
    }

    /// The `/v1` address to register as an OpenAI-Compatible chat endpoint.
    static var chatBaseURL: String? {
        LocalAIURL.root(from: serverURL)?.appendingPathComponent("v1").absoluteString
    }
}

enum LocalAIURL {
    /// The server root, without any `/v1` the user pasted.
    static func root(from raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        let lower = s.lowercased()
        if !lower.hasPrefix("http://") && !lower.hasPrefix("https://") {
            s = "http://" + s
        }
        while s.hasSuffix("/") { s.removeLast() }
        for suffix in ["/v1/models", "/v1/images/generations", "/v1", "/video"] where s.lowercased().hasSuffix(suffix) {
            s.removeLast(suffix.count)
            break
        }
        while s.hasSuffix("/") { s.removeLast() }
        return EndpointValidator.validateLocalServiceURL(s)
    }
}

// MARK: - Requests and responses

enum LocalAIMedia {

    struct ImageRequest: Equatable {
        var model: String
        var prompt: String
        var negativePrompt: String = ""
        var width: Int = 1024
        var height: Int = 1024
        var steps: Int?
        var inputImage: Data?

        func body() -> [String: Any] {
            var body: [String: Any] = [
                "model": model,
                "prompt": prompt,
                "size": "\(width)x\(height)",
                "n": 1
            ]
            if !negativePrompt.isEmpty { body["negative_prompt"] = negativePrompt }
            if let steps { body["step"] = steps }
            if let inputImage { body["file"] = inputImage.base64EncodedString() }
            return body
        }
    }

    struct VideoRequest: Equatable {
        var model: String
        var prompt: String
        var negativePrompt: String = ""
        var width: Int = 832
        var height: Int = 480
        var numFrames: Int = 49
        var fps: Int = 16
        var seed: Int?
        var steps: Int?
        var startImage: Data?

        func body() -> [String: Any] {
            var body: [String: Any] = [
                "model": model,
                "prompt": prompt,
                "width": width,
                "height": height,
                "num_frames": numFrames,
                "fps": fps,
                "response_format": "b64_json"
            ]
            if !negativePrompt.isEmpty { body["negative_prompt"] = negativePrompt }
            if let seed { body["seed"] = seed }
            if let steps { body["step"] = steps }
            if let startImage { body["start_image"] = startImage.base64EncodedString() }
            return body
        }
    }

    enum Payload: Equatable {
        case inline(Data)
        case remote(URL)
    }

    /// `{ "data": [ { "b64_json": … } | { "url": "/generated-images/x.png" } ] }`.
    /// A relative url is resolved against the server root.
    static func payload(from data: Data, root: URL) -> Payload? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let first = (json["data"] as? [[String: Any]])?.first else { return nil }
        if let b64 = first["b64_json"] as? String, let decoded = Data(base64Encoded: b64), !decoded.isEmpty {
            return .inline(decoded)
        }
        if let urlString = first["url"] as? String, !urlString.isEmpty {
            if let absolute = URL(string: urlString), absolute.scheme != nil { return .remote(absolute) }
            let trimmed = urlString.hasPrefix("/") ? String(urlString.dropFirst()) : urlString
            return .remote(root.appendingPathComponent(trimmed))
        }
        return nil
    }

    /// Whether `url` has the same scheme, host and effective port as `origin` (case-insensitive scheme and host; 80 / 443 are the defaults).
    static func sameOrigin(_ url: URL, _ origin: URL) -> Bool {
        func parts(_ u: URL) -> (String, String, Int)? {
            guard let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https", let host = u.host?.lowercased(), !host.isEmpty else { return nil }
            return (scheme, host, u.port ?? (scheme == "https" ? 443 : 80))
        }
        guard let a = parts(url), let b = parts(origin) else { return false }
        return a == b
    }

    /// `url` rebuilt on `origin`'s scheme and port (path, query and fragment kept), or nil when its host is not `origin`'s host.
    static func pinnedToOrigin(_ url: URL, origin: URL) -> URL? {
        guard let host = url.host?.lowercased(), !host.isEmpty, host == origin.host?.lowercased(),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = origin.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        components.scheme = scheme
        components.port = origin.port
        components.user = nil
        components.password = nil
        return components.url
    }

    /// `{ "error": { "message": … } }` or `{ "message": … }`.
    static func errorMessage(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? nil : String(text.prefix(300))
        }
        if let error = json["error"] as? [String: Any], let message = error["message"] as? String { return message }
        if let message = json["error"] as? String { return message }
        return json["message"] as? String
    }
}

// MARK: - Client

enum LocalAIError: LocalizedError {
    case notConfigured
    case invalidURL
    case noModel
    case server(String)
    case http(Int)
    case emptyResponse

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return String(localized: "Add your LocalAI server in Settings › Self-Hosted.")
        case .invalidURL:
            return String(localized: "The LocalAI address isn't valid. Plain http:// only works for servers on your own network.")
        case .noModel:
            return String(localized: "Choose a LocalAI picture or video model in Settings › Self-Hosted.")
        case .server(let message):
            return message
        case .http(let code):
            return String(localized: "LocalAI answered with HTTP \(code).")
        case .emptyResponse:
            return String(localized: "LocalAI finished without returning a picture or clip.")
        }
    }
}

struct LocalAIClient {
    let root: URL
    let apiKey: String?
    var session: URLSession = UnpinnedSession.shared

    init?(serverURL: String = LocalAISettings.serverURL, apiKey: String? = LocalAISettings.apiKey) {
        guard let root = LocalAIURL.root(from: serverURL) else { return nil }
        self.root = root
        self.apiKey = apiKey
    }

    private func request(_ path: String, method: String = "GET", timeout: TimeInterval = 30) -> URLRequest {
        var request = URLRequest(url: root.appendingPathComponent(path))
        request.httpMethod = method
        request.timeoutInterval = timeout
        if let apiKey { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        return request
    }

    private func checked(_ data: Data, _ response: URLResponse) throws -> Data {
        guard let http = response as? HTTPURLResponse else { throw LocalAIError.http(0) }
        guard (200..<300).contains(http.statusCode) else {
            if let message = LocalAIMedia.errorMessage(from: data) { throw LocalAIError.server(message) }
            throw LocalAIError.http(http.statusCode)
        }
        return data
    }

    /// Every model the server has installed (`/v1/models`).
    func fetchModels() async throws -> [String] {
        let (data, response) = try await session.data(for: request("v1/models"))
        let body = try checked(data, response)
        return CloudModelClient.parseModelListPayload(body) ?? []
    }

    func generateImage(_ image: LocalAIMedia.ImageRequest) async throws -> Data {
        var request = request("v1/images/generations", method: "POST", timeout: 1800)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: image.body())
        return try await fetchPayload(for: request)
    }

    func generateVideo(_ video: LocalAIMedia.VideoRequest) async throws -> Data {
        var request = request("video", method: "POST", timeout: 3600)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: video.body())
        return try await fetchPayload(for: request)
    }

    private func fetchPayload(for request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        let body = try checked(data, response)
        switch LocalAIMedia.payload(from: body, root: root) {
        case .inline(let decoded):
            return decoded
        case .remote(let url):
            // Only follow a link back to the same server: the response is
            // untrusted, and the bearer token must not go anywhere else.
            // Round 18/19: the bearer goes only to the CONFIGURED origin. The link's host must be the server's host; its scheme and port are not trusted
            // (behind a TLS proxy a server often reports `http://host/...` or an internal port), so the request is rebuilt on the configured scheme and
            // port with the link's path and query. A different host is refused. (A redirect is held to the same rule for a private host by
            // `LocalServiceRedirectGuard`.)
            guard let pinnedURL = LocalAIMedia.pinnedToOrigin(url, origin: root) else { throw LocalAIError.emptyResponse }
            var download = URLRequest(url: pinnedURL)
            download.timeoutInterval = 300
            if let apiKey { download.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
            let (fileData, fileResponse) = try await session.data(for: download)
            return try checked(fileData, fileResponse)
        case nil:
            throw LocalAIError.emptyResponse
        }
    }
}

// MARK: - Generation entry point

extension CloudModelClient {

    /// Makes a picture, or a clip when the selected model is marked as video.
    /// Returns a temp file (`.mp4` for a clip).
    func generateLocalAIMedia(
        prompt: String,
        model: String? = nil,
        inputImage: Data? = nil,
        negativePrompt: String? = nil
    ) async -> URL? {
        guard LocalAISettings.isConfigured else {
            lastImageGenerationError = LocalAIError.notConfigured.localizedDescription
            return nil
        }
        guard let client = LocalAIClient() else {
            lastImageGenerationError = LocalAIError.invalidURL.localizedDescription
            return nil
        }
        var model = model ?? LocalAISettings.selectedModel
        if model.isEmpty || model == "localai" { model = LocalAISettings.selectedModel }
        guard !model.isEmpty else {
            lastImageGenerationError = LocalAIError.noModel.localizedDescription
            return nil
        }
        let defaults = UserDefaults.standard
        let handler = drawThingsProgressHandler
        let isVideo = LocalAISettings.isVideoModel(model)

        // LocalAI reports no progress, so show the indeterminate row.
        var working = DrawThingsProgress()
        working.stage = .sampling
        working.isVideo = isVideo
        working.engineName = "LocalAI"
        handler?(working)

        do {
            try await ServerWake().prepare(client.root) {
                var waking = working
                waking.stage = .waking
                handler?(waking)
            }
            handler?(working)

            let steps = defaults.object(forKey: LocalAISettings.stepsKey) as? Int
            if isVideo {
                var video = LocalAIMedia.VideoRequest(model: model, prompt: prompt)
                video.negativePrompt = negativePrompt ?? ""
                video.width = defaults.object(forKey: LocalAISettings.widthKey) as? Int ?? 832
                video.height = defaults.object(forKey: LocalAISettings.heightKey) as? Int ?? 480
                video.numFrames = defaults.object(forKey: LocalAISettings.numFramesKey) as? Int ?? 49
                video.fps = defaults.object(forKey: LocalAISettings.fpsKey) as? Int ?? 16
                video.steps = steps
                video.startImage = inputImage
                let data = try await client.generateVideo(video)
                let url = TempFileManager.shared.createTempURL(filename: "localai_video", ext: "mp4")
                return try TempFileManager.shared.write(data, to: url, options: [.atomic, .completeFileProtection])
            }

            var image = LocalAIMedia.ImageRequest(model: model, prompt: prompt)
            image.negativePrompt = negativePrompt ?? ""
            image.width = defaults.object(forKey: LocalAISettings.widthKey) as? Int ?? 1024
            image.height = defaults.object(forKey: LocalAISettings.heightKey) as? Int ?? 1024
            image.steps = steps
            image.inputImage = inputImage
            let data = try await client.generateImage(image)
            let ext = InvisibleWatermark.isPNG(data) ? "png" : "jpg"
            let url = TempFileManager.shared.createTempURL(filename: "localai_image", ext: ext)
            return try TempFileManager.shared.write(
                InvisibleWatermark.markIfEnabled(data), to: url, options: [.atomic, .completeFileProtection])
        } catch is CancellationError {
            return nil
        } catch {
            print("LocalAI generation error: \(error)")
            lastImageGenerationError = error.localizedDescription
            return nil
        }
    }
}
