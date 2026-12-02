//
//  ElevenLabsMusic.swift
//  Ari
//
//  Music from the person's own ElevenLabs account (ElevenLabs Music, which
//  needs a paid ElevenLabs plan). The key is handed in by the caller; nothing is
//  stored here. The description typed in Soundboard is the only thing sent, and
//  the answer is an audio file.
//
//  Asking the person first, and not calling at all in Fortress Mode, is the
//  caller's job (`SoundboardModel`).
//

import ElevenLabsVoice
import Foundation

struct ElevenLabsMusic: Sendable {

    static let endpoint = URL(string: "https://api.elevenlabs.io/v1/music")!
    /// Named explicitly: ElevenLabs is retiring the default, `music_v1`.
    static let modelID = "music_v2"
    /// Seconds Soundboard offers. ElevenLabs accepts 3 to 600.
    static let lengthRange: ClosedRange<Double> = 15...240

    private let apiKey: String
    private let session: URLSession

    init(apiKey: String, session: URLSession = ElevenLabsMusic.makeSession()) {
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.session = session
    }

    /// No cookies and no disk cache; a song can take a few minutes to make.
    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 600
        return URLSession(configuration: configuration)
    }

    func request(prompt: String, seconds: Double, instrumental: Bool) throws -> URLRequest {
        guard !apiKey.isEmpty else { throw ElevenLabsError.missingKey }
        // A newline in a header value would let a pasted "key" add headers.
        guard apiKey.allSatisfy({ $0.isASCII && !$0.isNewline && !$0.isWhitespace }) else {
            throw ElevenLabsError.invalidKey
        }
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ElevenLabsError.emptyText }
        var components = URLComponents(url: Self.endpoint, resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "output_format", value: "mp3_44100_128")]
        guard let url = components?.url else { throw ElevenLabsError.invalidResponse }
        let length = min(max(seconds, 3), 600)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 600
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "prompt": text,
            "music_length_ms": Int(length.rounded()) * 1000,
            "model_id": Self.modelID,
            "force_instrumental": instrumental,
        ] as [String: Any], options: [.sortedKeys])
        return request
    }

    /// The finished song as MP3 bytes.
    func compose(prompt: String, seconds: Double, instrumental: Bool) async throws -> Data {
        let request = try request(prompt: prompt, seconds: seconds, instrumental: instrumental)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: RedirectRefuser())
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ElevenLabsError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw ElevenLabsError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw Self.error(status: http.statusCode, body: data)
        }
        // Audio, not a JSON page that happens to say 200.
        guard !data.isEmpty, data.first != UInt8(ascii: "{") else { throw ElevenLabsError.invalidResponse }
        return data
    }

    static func error(status: Int, body: Data) -> ElevenLabsError {
        let detail = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["detail"]
        let object = detail as? [String: Any]
        let code = [object?["status"], object?["code"]].compactMap { $0 as? String }.joined(separator: " ")
        var message = (object?["message"] as? String) ?? (detail as? String)
        // Validation errors are a list of {loc, msg, type}.
        if message == nil, let list = detail as? [[String: Any]] {
            message = list.compactMap { $0["msg"] as? String }.joined(separator: "; ")
        }
        if code.contains("quota_exceeded") || status == 402 { return .quotaExceeded }
        if code.contains("missing_permissions") || status == 403 { return .forbidden }
        if status == 401 { return .invalidKey }
        if status == 429 { return .rateLimited }
        return .server(status: status, message: message?.isEmpty == false ? message : nil)
    }

    /// Words for the screen. Music has its own: the voice messages talk about
    /// Text to Speech.
    @MainActor
    static func message(for error: Error) -> String {
        if let unavailable = error as? ElevenLabsVoiceStore.Unavailable {
            return ElevenLabsVoiceStore.message(for: unavailable)
        }
        guard let error = error as? ElevenLabsError else { return error.localizedDescription }
        switch error {
        case .missingKey, .invalidKey:
            return String(localized: "ElevenLabs did not accept this API key.")
        case .forbidden:
            return String(localized: "This key cannot make music. ElevenLabs Music needs a paid ElevenLabs plan, and the key needs permission for Music.")
        case .quotaExceeded:
            return String(localized: "Your ElevenLabs credits, or this key's credit limit, have run out.")
        case .rateLimited:
            return String(localized: "ElevenLabs is receiving too many requests. Try again shortly.")
        case .emptyText:
            return String(localized: "Describe the music first.")
        case .server(let status, let message):
            if let message {
                return String(localized: "ElevenLabs could not use that description: \(message)")
            }
            return String(localized: "ElevenLabs returned an error (\(status)).")
        case .network(let detail):
            return String(localized: "Could not reach ElevenLabs: \(detail)")
        case .invalidResponse, .voiceNotFound, .textTooLong:
            return String(localized: "ElevenLabs sent a response Ari could not read.")
        }
    }
}

/// Hands a 3xx back as the response instead of following it, so the key can
/// never follow a redirect to another host.
private final class RedirectRefuser: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

extension ElevenLabsVoiceStore {

    /// Music through the key saved for voices. Refuses in Fortress Mode.
    func composeMusic(prompt: String, seconds: Double, instrumental: Bool) async throws -> Data {
        guard !isBlockedByFortressMode else { throw Unavailable.fortressMode }
        guard let key = currentKey else { throw Unavailable.notSetUp }
        return try await ElevenLabsMusic(apiKey: key).compose(
            prompt: prompt, seconds: seconds, instrumental: instrumental)
    }
}
