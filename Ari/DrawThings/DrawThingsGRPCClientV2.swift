//
//  DrawThingsGRPCClientV2.swift
//  Ari
//
//  Draw Things gRPC client built on the generated protobuf types.
//
//  GenerateImage is a server-streaming RPC: the server pushes a signpost for
//  every stage (text encode, image encode, each sampling step, decode, upscale)
//  and a latent preview alongside most sampling steps, then the finished tensor
//  last. Reading that stream is what gives Ari live progress, previews and an
//  ETA instead of a spinner that sits there for a minute.
//

import Compression
import Foundation
import CoreGraphics
import SwiftProtobuf
#if os(iOS)
import UIKit
#endif

// MARK: - Errors

enum DrawThingsError: LocalizedError {
    case invalidServerURL
    case networkError(String)
    case invalidResponse
    case serverError(code: Int, message: String)
    case compressionUnsupported
    case noImageReturned
    case serverSilent

    var errorDescription: String? {
        switch self {
        case .invalidServerURL:
            return "Invalid URL. Use http://<lan-ip>:7888 for a LAN server, or https:// for a public one."
        case .networkError(let detail):
            return "Couldn't reach Draw Things server: \(detail)"
        case .invalidResponse:
            return "Unexpected response from server (not a Draw Things gRPC endpoint?)"
        case .serverError(let code, let message):
            return "Draw Things server error \(DrawThingsError.statusName(code)) (\(code)): \(message)"
        case .compressionUnsupported:
            return "The server sent a compressed response Ari can't read. Start gRPCServerCLI with --no-response-compression."
        case .serverSilent:
            // gRPCServerCLI runs one generation at a time and never tells the
            // ones queued behind it that they are queued, so silence on an
            // accepted connection is far more often "busy" than "broken".
            return "Draw Things accepted the request but sent nothing back. "
                + "It generates one at a time — another generation may still be running."
        case .noImageReturned:
            // The server ends the stream cleanly even when generation failed
            // internally, so this is all the client can see — a model or text
            // encoder whose weights won't load produces exactly this.
            return "Draw Things finished without returning an image. "
                + "The server log has the reason; a model file that failed to load is the usual one."
        }
    }

    static func statusName(_ code: Int) -> String {
        switch code {
        case 0: return "OK"
        case 1: return "CANCELLED"
        case 2: return "UNKNOWN"
        case 3: return "INVALID_ARGUMENT"
        case 4: return "DEADLINE_EXCEEDED"
        case 5: return "NOT_FOUND"
        case 6: return "ALREADY_EXISTS"
        case 7: return "PERMISSION_DENIED"
        case 8: return "RESOURCE_EXHAUSTED"
        case 9: return "FAILED_PRECONDITION"
        case 10: return "ABORTED"
        case 11: return "OUT_OF_RANGE"
        case 12: return "UNIMPLEMENTED"
        case 13: return "INTERNAL"
        case 14: return "UNAVAILABLE"
        case 15: return "DATA_LOSS"
        case 16: return "UNAUTHENTICATED"
        default: return "UNKNOWN_STATUS"
        }
    }
}

// MARK: - Catalog

/// A model the server can actually generate with.
struct DrawThingsModel: Codable, Sendable, Hashable, Identifiable {
    /// File name as the server knows it — this is what goes in the config.
    var file: String
    /// Human-readable name from the server's metadata, or a prettified file name.
    var name: String
    var version: String?
    /// Native size in 64-pixel units (SDXL is 16 → 1024).
    var defaultScale: Int?
    var modifier: String?

    var id: String { file }

    var defaultPixelSize: Int {
        guard let scale = defaultScale, scale > 0 else { return 1024 }
        return scale * ProperFlatBufferBuilder.sizeUnit
    }

    var isVideo: Bool {
        let haystack = "\(version ?? "") \(file)".lowercased()
        return ["wan", "svd", "hunyuan", "ltx", "mochi", "cosmos"].contains { haystack.contains($0) }
    }

    var supportsInpainting: Bool {
        (modifier ?? "").lowercased().contains("inpainting")
    }

    var latentFamily: DrawThingsLatentFamily {
        DrawThingsLatentFamily.detect(fromVersion: version ?? file)
    }
}

/// A LoRA / ControlNet / upscaler the server offers.
struct DrawThingsAsset: Codable, Sendable, Hashable, Identifiable {
    var file: String
    var name: String
    var id: String { file }
}

struct DrawThingsCatalog: Codable, Sendable {
    var models: [DrawThingsModel] = []
    var loras: [DrawThingsAsset] = []
    var controlNets: [DrawThingsAsset] = []
    var upscalers: [DrawThingsAsset] = []
    /// Every file the server reported, including encoders and VAEs.
    var files: [String] = []
    /// True when the server answered but listed nothing at all — almost always a
    /// server-side configuration problem rather than an empty models folder.
    var serverReportedNothing: Bool { models.isEmpty && files.isEmpty }

    func model(forFile file: String) -> DrawThingsModel? {
        models.first { $0.file == file }
    }

    /// Resolves a stored selection that may be either a file name or a display
    /// name left over from an older build.
    func resolve(_ identifier: String?) -> DrawThingsModel? {
        guard let identifier, !identifier.isEmpty else { return models.first }
        if let match = models.first(where: { $0.file == identifier }) { return match }
        if let match = models.first(where: { $0.name == identifier }) { return match }
        let normalized = identifier.lowercased().replacingOccurrences(of: " ", with: "_")
        return models.first { $0.file.lowercased().hasPrefix(normalized) }
    }
}

// MARK: - Progress

enum DrawThingsStage: String, Sendable {
    case waking
    case connecting
    case encodingText
    case encodingImage
    case sampling
    case decoding
    case secondPass
    case restoringFaces
    case upscaling
    case downloadingModel
    case receiving
    case finished

    var label: String {
        switch self {
        case .waking: return "Waking the server"
        case .connecting: return "Connecting"
        case .encodingText: return "Reading prompt"
        case .encodingImage: return "Encoding image"
        case .sampling: return "Generating"
        case .decoding: return "Decoding"
        case .secondPass: return "Refining"
        case .restoringFaces: return "Restoring faces"
        case .upscaling: return "Upscaling"
        case .downloadingModel: return "Downloading model"
        case .receiving: return "Receiving image"
        case .finished: return "Done"
        }
    }
}

struct DrawThingsProgress: Sendable {
    var stage: DrawThingsStage = .connecting
    var step: Int = 0
    var totalSteps: Int = 0
    var fractionCompleted: Double = 0
    var estimatedTimeRemaining: TimeInterval?
    /// PNG rendering of the server's latent preview, when one arrived.
    var previewPNG: Data?
    /// How long a sampling step is currently taking. A still image steps every
    /// couple of seconds; a clip can take minutes per step, and anything
    /// deciding whether a run has gone quiet has to scale with that.
    var stepDuration: TimeInterval?
    /// True when this run is producing frames rather than a single image, so
    /// the status can say so — a clip is where the wait is long enough that it
    /// matters what the user is waiting for.
    var isVideo: Bool = false
    /// Model download progress, when the server is fetching weights.
    var downloadFraction: Double?
    /// True when the picture is being made inside Ari (Core ML or MLX), not
    /// by Draw Things.
    var isOnDevice: Bool = false
    /// The server doing the work. ComfyUI and LocalAI share this progress row,
    /// so each says its own name.
    var engineName: String = "Draw Things"

    var statusText: String {
        var text = stage.label
        if stage == .sampling, totalSteps > 0 {
            text += " \(min(step, totalSteps))/\(totalSteps)"
        }
        if let downloadFraction, stage == .downloadingModel {
            text += " \(Int(downloadFraction * 100))%"
        }
        if let eta = estimatedTimeRemaining, eta > 0.5 {
            text += " · \(DrawThingsProgress.format(eta)) left"
        }
        return text
    }

    /// Kept as the name the rest of the app already calls it by; the
    /// arithmetic lives in ShortDuration so things that are not gRPC clients
    /// can use it too.
    static func format(_ seconds: TimeInterval) -> String {
        ShortDuration.text(seconds)
    }
}

struct DrawThingsResult: Sendable {
    /// One PNG per frame. Stills have exactly one.
    var frames: [Data]
    var isVideo: Bool
    var elapsed: TimeInterval
}

enum DrawThingsEvent: Sendable {
    case progress(DrawThingsProgress)
    case completed(DrawThingsResult)
}

// MARK: - Client

/// Talks to a Draw Things gRPC server over HTTP/2 via URLSession.
final class DrawThingsGRPCClientV2: @unchecked Sendable {

    private let baseURL: String
    private let sharedSecret: String?

    /// The server keeps the connection open between signposts; the request
    /// timeout is an inactivity timeout, so this only fires if the server truly
    /// goes quiet.
    ///
    /// gRPCServerCLI generates one request at a time and says nothing at all to
    /// the ones waiting behind it — a second prompt sent while a clip is
    /// rendering just sits silent until it reaches the front. Three minutes was
    /// shorter than a single video, so the queued request died and reported the
    /// server as unreachable while it was answering perfectly well. A refused
    /// connection still fails immediately; this only bounds how long a silent,
    /// accepted one is given.
    private let inactivityTimeout: TimeInterval = 20 * 60
    private let resourceTimeout: TimeInterval = 3600

    /// Test seam: URLProtocol classes installed on every call's session so
    /// AriTests can answer gRPC calls with canned frames. Always nil in the app.
    nonisolated(unsafe) static var testProtocolClasses: [AnyClass]?

    init(baseURL: String = "http://127.0.0.1:7888", sharedSecret: String? = nil) {
        self.baseURL = baseURL
        self.sharedSecret = sharedSecret
    }

    // MARK: Catalog

    /// Non-throwing convenience for background callers.
    func fetchModels() async -> [String: String] {
        (try? await fetchModelsThrowing()) ?? [:]
    }

    /// File name → display name, the shape older call sites expect.
    func fetchModelsThrowing() async throws -> [String: String] {
        let catalog = try await fetchCatalog()
        var models: [String: String] = [:]
        for model in catalog.models {
            models[model.file] = model.name
        }
        UserDefaults.standard.set(models, forKey: "availableDrawThingsModels")
        return models
    }

    /// Asks the server what it has. `Echo` carries both a raw file list and,
    /// when the server runs with `--model-browser`, a metadata override with the
    /// real model names — that override is the authoritative catalog.
    func fetchCatalog() async throws -> DrawThingsCatalog {
        guard let validated = await EndpointValidator.connectionURL(baseURL) else {
            UserDefaults.standard.set([:], forKey: "availableDrawThingsModels")
            throw DrawThingsError.invalidServerURL
        }

        var request = EchoRequest()
        request.name = "Ari"
        if let sharedSecret, !sharedSecret.isEmpty {
            request.sharedSecret = sharedSecret
        }

        let stream = try call(
            path: "\(validated.absoluteString)/ImageGenerationService/Echo",
            message: try request.serializedData()
        )

        var reply: EchoReply?
        for try await message in stream {
            reply = try EchoReply(serializedBytes: message)
            break
        }
        guard let reply else { throw DrawThingsError.invalidResponse }

        let catalog = DrawThingsCatalogParser.parse(reply)
        var byFile: [String: String] = [:]
        for model in catalog.models { byFile[model.file] = model.name }
        UserDefaults.standard.set(byFile, forKey: "availableDrawThingsModels")
        if let encoded = try? JSONEncoder().encode(catalog) {
            UserDefaults.standard.set(encoded, forKey: "DrawThings_Catalog")
        }
        return catalog
    }

    /// The catalog persisted by the last successful fetch.
    static func cachedCatalog() -> DrawThingsCatalog? {
        guard let data = UserDefaults.standard.data(forKey: "DrawThings_Catalog") else { return nil }
        return try? JSONDecoder().decode(DrawThingsCatalog.self, from: data)
    }

    /// Asks the server which of these files it has. Useful when `Echo` can't
    /// enumerate the models folder but the files are actually there.
    func filesExist(_ files: [String]) async throws -> [String: Bool] {
        guard let validated = await EndpointValidator.connectionURL(baseURL) else {
            throw DrawThingsError.invalidServerURL
        }
        var request = FileListRequest()
        request.files = files
        if let sharedSecret, !sharedSecret.isEmpty {
            request.sharedSecret = sharedSecret
        }

        let stream = try call(
            path: "\(validated.absoluteString)/ImageGenerationService/FilesExist",
            message: try request.serializedData()
        )
        for try await message in stream {
            let response = try FileExistenceResponse(serializedBytes: message)
            var result: [String: Bool] = [:]
            for (index, file) in response.files.enumerated() where index < response.existences.count {
                result[file] = response.existences[index]
            }
            return result
        }
        throw DrawThingsError.invalidResponse
    }

    // MARK: Generation

    /// Streams a generation, emitting progress as the server reports it and a
    /// final result with one PNG per frame.
    func generate(_ request: DrawThingsGenerationRequest) -> AsyncThrowingStream<DrawThingsEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.runGeneration(request, continuation: continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Convenience for callers that only want the finished frames.
    func generateFrames(_ request: DrawThingsGenerationRequest) async throws -> [Data] {
        for try await event in generate(request) {
            if case .completed(let result) = event { return result.frames }
        }
        throw DrawThingsError.noImageReturned
    }

    private func runGeneration(
        _ request: DrawThingsGenerationRequest,
        continuation: AsyncThrowingStream<DrawThingsEvent, Error>.Continuation
    ) async throws {
        guard let validated = await EndpointValidator.connectionURL(baseURL) else {
            throw DrawThingsError.invalidServerURL
        }

        var proto = ImageGenerationRequest()
        proto.prompt = request.prompt
        proto.negativePrompt = request.negativePrompt
        proto.configuration = ProperFlatBufferBuilder.build(request)
        proto.user = "Ari"
        proto.device = DrawThingsGRPCClientV2.currentDeviceType
        if let sharedSecret, !sharedSecret.isEmpty {
            proto.sharedSecret = sharedSecret
        }

        if let inputImage = request.inputImage {
            guard let tensor = DrawThingsTensor.encode(
                encodedImage: inputImage,
                width: request.width,
                height: request.height
            ) else {
                throw DrawThingsError.invalidResponse
            }
            proto.image = tensor
            // The server divides the supplied image by this factor; leaving it
            // at the proto default of 0 makes gRPCServerCLI crash outright.
            proto.scaleFactor = 1

            if let maskImage = request.maskImage,
               let mask = DrawThingsTensor.encode(
                    encodedImage: maskImage,
                    width: request.width,
                    height: request.height,
                    channels: 1
               ) {
                proto.mask = mask
            }
        }

        let stream = try call(
            path: "\(validated.absoluteString)/ImageGenerationService/GenerateImage",
            message: try proto.serializedData(),
            maxFrameBytes: DrawThingsFraming.frameCap(
                width: max(request.width, request.hiresFixWidth ?? 0), height: max(request.height, request.hiresFixHeight ?? 0),
                frames: request.numFrames ?? 1, batch: request.batchSize)
        )

        var tracker = DrawThingsProgressTracker(
            estimatedSteps: request.effectiveSteps,
            latentFamily: DrawThingsLatentFamily.detect(fromVersion: request.modelFile),
            isVideo: request.isVideo
        )
        continuation.yield(.progress(tracker.current))

        var frames: [Data] = []
        let started = Date()

        for try await message in stream {
            try Task.checkCancellation()
            let response = try ImageGenerationResponse(serializedBytes: message)

            if response.hasCurrentSignpost || response.hasPreviewImage || response.hasDownloadSize
                || response.hasRemoteDownload {
                if let progress = tracker.update(with: response) {
                    continuation.yield(.progress(progress))
                }
            }

            for imageData in response.generatedImages {
                frames.append(contentsOf: DrawThingsTensor.decodeFrames(imageData)
                    .compactMap { $0.drawThingsPNGData() })
            }
        }

        guard !frames.isEmpty else { throw DrawThingsError.noImageReturned }

        continuation.yield(.progress(tracker.finished()))
        continuation.yield(.completed(DrawThingsResult(
            frames: frames,
            isVideo: request.isVideo || frames.count > 1,
            elapsed: Date().timeIntervalSince(started)
        )))
    }

    private static var currentDeviceType: DeviceType {
        #if os(macOS)
        return .laptop
        #elseif os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad ? .tablet : .phone
        #else
        return .phone
        #endif
    }

    // MARK: Transport

    /// Performs a gRPC call and yields each response message as it arrives.
    private func call(path: String, message: Data, maxFrameBytes: Int = DrawThingsFraming.maxFrameBytes) throws -> AsyncThrowingStream<Data, Error> {
        guard let url = URL(string: path) else { throw DrawThingsError.invalidServerURL }

        var httpRequest = URLRequest(url: url)
        httpRequest.httpMethod = "POST"
        httpRequest.setValue("application/grpc", forHTTPHeaderField: "Content-Type")
        httpRequest.setValue("trailers", forHTTPHeaderField: "TE")
        httpRequest.setValue("identity", forHTTPHeaderField: "grpc-accept-encoding")
        httpRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        httpRequest.setValue("ari-grpc-swift/2", forHTTPHeaderField: "User-Agent")
        httpRequest.httpBody = DrawThingsFraming.frame(message)
        httpRequest.timeoutInterval = inactivityTimeout

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = inactivityTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.waitsForConnectivity = false
        if let protocolClasses = Self.testProtocolClasses {
            configuration.protocolClasses = protocolClasses
        }

        return AsyncThrowingStream { continuation in
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            let delegate = DrawThingsStreamDelegate(continuation: continuation, maxFrameBytes: maxFrameBytes)
            let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
            let task = session.dataTask(with: httpRequest)
            continuation.onTermination = { _ in
                task.cancel()
                session.invalidateAndCancel()
            }
            task.resume()
        }
    }
}

// MARK: - gRPC framing

enum DrawThingsFraming {

    /// One frame off the wire. URLSession has no trailers API, so the HTTP/2
    /// trailers arrive in-band as a frame flagged 0x80 — that frame is where the
    /// real `grpc-status` lives for a streaming call.
    enum Frame {
        case message(Data)
        case trailers([String: String])
    }

    /// Round 18: largest single frame, and largest inflated message, accepted from the server (a generated image or a model-list reply is far smaller).
    /// A frame that announces more, or compressed data that inflates past it, ends the call: a hostile or broken server on the LAN could otherwise make
    /// the app buffer without limit.
    static let maxFrameBytes = 256 * 1024 * 1024
    /// Largest cap ever used (the wire length is a UInt32; a finished video tensor can reach several hundred MB: 121 frames of 1280x720 float16 is about 669 MB).
    static let ceilingFrameBytes = 2 * 1024 * 1024 * 1024

    /// Round 19: the cap for one generation, from what the request should produce: twice the float16 RGB tensor (68-byte header plus
    /// frames x height x width x 3 x 2), times the batch, never below 256 MiB and never above 2 GiB. A fixed 256 MiB refused the finished default
    /// Wan clip (49 frames at 1280x720 is about 271 MB); a call whose expected output is small keeps the small cap, so a bomb is still refused.
    static func frameCap(width: Int, height: Int, frames: Int, batch: Int = 1) -> Int {
        let w = max(1, min(width, 16_384)), h = max(1, min(height, 16_384)), f = max(1, min(frames, 1_024)), b = max(1, min(batch, 64))
        let (tensor, overflow) = (68 + f * h * w * 6).multipliedReportingOverflow(by: 2 * b)
        return overflow ? ceilingFrameBytes : min(ceilingFrameBytes, max(maxFrameBytes, tensor))
    }

    private static let compressedFlag: UInt8 = 0x01
    private static let trailersFlag: UInt8 = 0x80

    /// Wraps a protobuf message in a gRPC length-prefixed frame.
    static func frame(_ message: Data) -> Data {
        var out = Data(capacity: message.count + 5)
        out.append(0)
        withUnsafeBytes(of: UInt32(message.count).bigEndian) { out.append(contentsOf: $0) }
        out.append(message)
        return out
    }

    /// Pulls every complete frame out of `buffer`, leaving any partial tail.
    static func drain(_ buffer: inout Data, maxFrameBytes: Int = DrawThingsFraming.maxFrameBytes) throws -> [Frame] {
        var frames: [Frame] = []
        while buffer.count >= 5 {
            let flags = buffer[buffer.startIndex]
            let length = buffer.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                Int(raw.loadUnaligned(fromByteOffset: 1, as: UInt32.self).bigEndian)
            }
            guard length >= 0, length <= maxFrameBytes else { throw DrawThingsError.networkError("the server sent a frame larger than \(maxFrameBytes / 1_048_576) MB") }
            guard buffer.count >= 5 + length else { break }

            let start = buffer.index(buffer.startIndex, offsetBy: 5)
            let end = buffer.index(start, offsetBy: length)
            let payload = Data(buffer[start..<end])
            buffer.removeSubrange(buffer.startIndex..<end)

            if flags & trailersFlag != 0 {
                frames.append(.trailers(parseTrailers(payload)))
            } else if flags & compressedFlag != 0 {
                guard let inflated = gunzip(payload, limit: maxFrameBytes) else {
                    throw DrawThingsError.compressionUnsupported
                }
                frames.append(.message(inflated))
            } else {
                frames.append(.message(payload))
            }
        }
        return frames
    }

    static func parseTrailers(_ payload: Data) -> [String: String] {
        guard let text = String(data: payload, encoding: .utf8) else { return [:] }
        var trailers: [String: String] = [:]
        for line in text.components(separatedBy: "\r\n") where !line.isEmpty {
            guard let separator = line.firstIndex(of: ":") else { continue }
            let key = line[line.startIndex..<separator].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            trailers[key] = value
        }
        return trailers
    }

    /// Turns trailers into an error, or nil when the call succeeded.
    static func error(from trailers: [String: String]) -> DrawThingsError? {
        guard let status = trailers["grpc-status"], let code = Int(status), code != 0 else { return nil }
        let message = trailers["grpc-message"]?.removingPercentEncoding
            ?? trailers["grpc-message"]
            ?? "no detail"
        return .serverError(code: code, message: message)
    }

    /// gRPC's only widely used compressor. Servers honour our `identity`
    /// preference, but older builds ignore it.
    static func gunzip(_ data: Data, limit: Int = DrawThingsFraming.maxFrameBytes) -> Data? {
        guard data.count > 18, data[data.startIndex] == 0x1F, data[data.startIndex + 1] == 0x8B else {
            return nil
        }
        let flags = data[data.startIndex + 3]
        var index = data.startIndex + 10

        if flags & 0x04 != 0 {
            guard index + 1 < data.endIndex else { return nil }
            let extraLength = Int(data[index]) | Int(data[index + 1]) << 8
            index += 2 + extraLength
        }
        for mask in [UInt8(0x08), UInt8(0x10)] where flags & mask != 0 {
            while index < data.endIndex, data[index] != 0 { index += 1 }
            index += 1
        }
        if flags & 0x02 != 0 { index += 2 }

        guard index < data.endIndex - 8 else { return nil }
        return inflateBounded(Data(data[index..<(data.endIndex - 8)]), limit: limit)
    }

    /// Inflates raw deflate data, giving up (nil) when the output would pass `limit` bytes or the data is corrupt.
    static func inflateBounded(_ input: Data, limit: Int) -> Data? {
        let chunk = 64 * 1024
        var stream = compression_stream(dst_ptr: UnsafeMutablePointer(bitPattern: 1)!, dst_size: 0, src_ptr: UnsafePointer(bitPattern: 1)!, src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return nil }
        defer { compression_stream_destroy(&stream) }
        var out = Data()
        var dst = [UInt8](repeating: 0, count: chunk)
        return input.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Data? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            stream.src_ptr = base
            stream.src_size = raw.count
            while true {
                let status: compression_status = dst.withUnsafeMutableBufferPointer { p in
                    stream.dst_ptr = p.baseAddress!
                    stream.dst_size = chunk
                    return compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                }
                let produced = chunk - stream.dst_size
                guard out.count + produced <= limit else { return nil }
                out.append(contentsOf: dst[0..<produced])
                switch status {
                case COMPRESSION_STATUS_END: return out
                case COMPRESSION_STATUS_OK:
                    if produced == 0 && stream.src_size == 0 { return nil }
                default: return nil
                }
            }
        }
    }
}

// MARK: - Streaming delegate

private final class DrawThingsStreamDelegate: NSObject, URLSessionDataDelegate {

    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private var buffer = Data()
    private var statusError: DrawThingsError?
    private var finished = false
    /// Whether the server has said anything at all on this connection.
    private var receivedAnyData = false

    private let maxFrameBytes: Int

    init(continuation: AsyncThrowingStream<Data, Error>.Continuation, maxFrameBytes: Int) {
        self.continuation = continuation
        self.maxFrameBytes = maxFrameBytes
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        // A gRPC error raised before any message arrives comes back as a
        // trailers-only response, which URLSession surfaces as plain headers.
        if let http = response as? HTTPURLResponse {
            if http.statusCode != 200 {
                statusError = .networkError("HTTP \(http.statusCode)")
            } else if let status = http.value(forHTTPHeaderField: "grpc-status"),
                      let code = Int(status), code != 0 {
                let message = http.value(forHTTPHeaderField: "grpc-message")?
                    .removingPercentEncoding ?? "no detail"
                statusError = .serverError(code: code, message: message)
            }
        }
        completionHandler(.allow)
    }

    /// Round 18: the Draw Things server answers the call itself; a redirect (to another host, port or scheme) is not followed. The 3xx response
    /// is delivered instead and surfaces as an HTTP error.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        receivedAnyData = true
        buffer.append(data)
        do {
            for frame in try DrawThingsFraming.drain(&buffer, maxFrameBytes: maxFrameBytes) {
                switch frame {
                case .message(let message):
                    continuation.yield(message)
                case .trailers(let trailers):
                    if let error = DrawThingsFraming.error(from: trailers) {
                        statusError = error
                    }
                }
            }
        } catch {
            finish(with: error, session: session)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                finish(with: CancellationError(), session: session)
            } else if nsError.domain == NSURLErrorDomain,
                      nsError.code == NSURLErrorTimedOut,
                      !receivedAnyData {
                // Timed out without a single byte: the connection was accepted
                // and then ignored, which is what being queued looks like.
                finish(with: DrawThingsError.serverSilent, session: session)
            } else {
                finish(with: DrawThingsError.networkError(error.localizedDescription), session: session)
            }
            return
        }
        finish(with: statusError, session: session)
    }

    private func finish(with error: Error?, session: URLSession) {
        guard !finished else { return }
        finished = true
        continuation.finish(throwing: error)
        session.finishTasksAndInvalidate()
    }
}

// MARK: - Progress tracking

/// Turns the server's signpost stream into a fraction and an ETA.
///
/// The step count can't be taken purely from the request: Draw Things shortens
/// the sampling schedule for image-to-image, and rounds it in its own way, so
/// the estimate adapts upward whenever a later step arrives than expected.
struct DrawThingsProgressTracker {

    private(set) var current = DrawThingsProgress()
    private var estimatedSteps: Int
    private let latentFamily: DrawThingsLatentFamily

    private var lastStepAt: Date?
    private var averageStepDuration: TimeInterval?
    private var samplingStartedAt: Date?

    /// Weights for the fraction: everything before sampling is a short prelude,
    /// sampling dominates, decoding is the tail.
    private let preludeWeight = 0.06
    private let samplingWeight = 0.84

    init(estimatedSteps: Int, latentFamily: DrawThingsLatentFamily, isVideo: Bool = false) {
        self.estimatedSteps = max(1, estimatedSteps)
        self.latentFamily = latentFamily
        current.totalSteps = self.estimatedSteps
        current.isVideo = isVideo
    }

    mutating func update(with response: ImageGenerationResponse) -> DrawThingsProgress? {
        var changed = false

        if response.hasRemoteDownload {
            let download = response.remoteDownload
            current.stage = .downloadingModel
            if download.bytesExpected > 0 {
                current.downloadFraction = Double(download.bytesReceived) / Double(download.bytesExpected)
            }
            current.estimatedTimeRemaining = nil
            changed = true
        }

        if response.hasCurrentSignpost, let signpost = response.currentSignpost.signpost {
            changed = apply(signpost) || changed
        }

        // Previews don't come with every step, so the last one stays put rather
        // than flickering off in between.
        if response.hasPreviewImage, !response.previewImage.isEmpty,
           let preview = DrawThingsTensor
            .decodePreview(response.previewImage, family: latentFamily)?
            .drawThingsPNGData() {
            current.previewPNG = preview
            changed = true
        }

        if response.hasDownloadSize, response.downloadSize > 0, current.stage != .downloadingModel {
            // The server announces the size of the finished tensor just before
            // it sends it — a good moment to stop showing a stalled step count.
            current.stage = .receiving
            current.fractionCompleted = max(current.fractionCompleted, preludeWeight + samplingWeight)
            current.estimatedTimeRemaining = nil
            changed = true
        }

        return changed ? current : nil
    }

    private mutating func apply(_ signpost: ImageGenerationSignpostProto.OneOf_Signpost) -> Bool {
        switch signpost {
        case .textEncoded:
            current.stage = .encodingText
            current.fractionCompleted = max(current.fractionCompleted, preludeWeight * 0.5)
        case .imageEncoded:
            current.stage = .encodingImage
            current.fractionCompleted = max(current.fractionCompleted, preludeWeight)
        case .sampling(let sampling):
            noteSamplingStep(Int(sampling.step))
        case .secondPassImageEncoded:
            current.stage = .secondPass
        case .secondPassSampling(let sampling):
            current.stage = .secondPass
            noteSamplingStep(Int(sampling.step), stage: .secondPass)
        case .imageDecoded, .secondPassImageDecoded:
            current.stage = .decoding
            current.step = current.totalSteps
            current.fractionCompleted = max(current.fractionCompleted, preludeWeight + samplingWeight)
            current.estimatedTimeRemaining = nil
        case .faceRestored:
            current.stage = .restoringFaces
        case .imageUpscaled:
            current.stage = .upscaling
        }
        return true
    }

    private mutating func noteSamplingStep(_ step: Int, stage: DrawThingsStage = .sampling) {
        let now = Date()
        current.stage = stage

        // A step past the estimate means the schedule was longer than predicted
        // (rounding on image-to-image, or a model that adds refinement steps).
        if step > estimatedSteps {
            estimatedSteps = step
        }
        current.totalSteps = estimatedSteps
        current.step = step

        if let lastStepAt {
            let elapsed = now.timeIntervalSince(lastStepAt)
            // Smooth it: the first steps are usually slower than the rest.
            averageStepDuration = averageStepDuration.map { $0 * 0.7 + elapsed * 0.3 } ?? elapsed
        } else {
            samplingStartedAt = now
        }
        lastStepAt = now

        let progressed = Double(min(step, estimatedSteps)) / Double(estimatedSteps)
        current.fractionCompleted = max(
            current.fractionCompleted,
            preludeWeight + samplingWeight * progressed
        )

        current.stepDuration = averageStepDuration

        if let averageStepDuration, step < estimatedSteps {
            let remaining = Double(estimatedSteps - step) * averageStepDuration
            // Decoding the latent costs roughly one more step's worth of time.
            current.estimatedTimeRemaining = remaining + averageStepDuration
        } else {
            current.estimatedTimeRemaining = averageStepDuration
        }
    }

    mutating func finished() -> DrawThingsProgress {
        current.stage = .finished
        current.fractionCompleted = 1
        current.estimatedTimeRemaining = nil
        current.previewPNG = nil
        return current
    }
}

// MARK: - Catalog parsing

enum DrawThingsCatalogParser {

    /// Files that support a model rather than being one.
    private static let auxiliaryMarkers = [
        "clip", "vae", "autoencoder", "text_encoder", "encoder", "t5", "umt5",
        "lora", "loha", "lycoris", "embedding", "textual_inversion", "esrgan",
        "upscaler", "controlnet", "control_net", "ip_adapter", "tokenizer"
    ]

    static func parse(_ reply: EchoReply) -> DrawThingsCatalog {
        var catalog = DrawThingsCatalog()
        catalog.files = reply.files.sorted()

        var referenced = Set<String>()

        if reply.hasOverride {
            let override = reply.override
            let entries = decodeEntries(override.models)
            for entry in entries {
                guard let file = entry["file"] as? String, !file.isEmpty else { continue }
                let model = DrawThingsModel(
                    file: file,
                    name: (entry["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                        ?? prettify(file),
                    version: entry["version"] as? String,
                    defaultScale: entry["default_scale"] as? Int,
                    modifier: entry["modifier"] as? String
                )
                catalog.models.append(model)
                // Anything a model points at is support weight, not a model.
                for key in ["text_encoder", "clip_encoder", "autoencoder", "image_encoder", "t5_encoder"] {
                    if let referencedFile = entry[key] as? String { referenced.insert(referencedFile) }
                }
            }

            catalog.loras = assets(from: override.loras)
            catalog.controlNets = assets(from: override.controlNets)
            catalog.upscalers = assets(from: override.upscalers)
        }

        // Files the metadata didn't describe can still be generatable — the
        // built-in catalog models (SDXL base and friends) show up only here.
        let known = Set(catalog.models.map(\.file))
        for file in catalog.files where !known.contains(file) && !referenced.contains(file) {
            guard isLikelyBaseModel(file) else { continue }
            catalog.models.append(DrawThingsModel(
                file: file,
                name: prettify(file),
                version: nil,
                defaultScale: nil,
                modifier: nil
            ))
        }

        catalog.models.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return catalog
    }

    private static func assets(from json: Data) -> [DrawThingsAsset] {
        decodeEntries(json).compactMap { entry in
            guard let file = entry["file"] as? String, !file.isEmpty else { return nil }
            return DrawThingsAsset(
                file: file,
                name: (entry["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? prettify(file)
            )
        }
    }

    private static func decodeEntries(_ json: Data) -> [[String: Any]] {
        guard !json.isEmpty,
              let parsed = try? JSONSerialization.jsonObject(with: json),
              let array = parsed as? [[String: Any]] else {
            return []
        }
        return array
    }

    static func isLikelyBaseModel(_ file: String) -> Bool {
        let name = file.lowercased()
        guard name.hasSuffix(".ckpt") || name.hasSuffix(".safetensors") else { return false }
        return !auxiliaryMarkers.contains { name.contains($0) }
    }

    static func prettify(_ file: String) -> String {
        var name = file
        for suffix in [".ckpt", ".safetensors", ".bin"] {
            if name.hasSuffix(suffix) { name.removeLast(suffix.count) }
        }
        // Quantisation and precision suffixes are noise in a picker.
        for marker in ["_q6p_q8p", "_q8p", "_q6p", "_f16", "_f32", "_fp16"] {
            name = name.replacingOccurrences(of: marker, with: "")
        }
        name = name.replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return file }
        return name.split(separator: " ")
            .map { $0.count <= 3 ? $0.uppercased() : $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}
