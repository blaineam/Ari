//
//  QueuedPrompt.swift
//  Ari
//
//  Represents a prompt queued for execution on a remote (or local) device
//

import Foundation

struct QueuedPrompt: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var prompt: String
    var status: PromptStatus = .queued
    var executionType: ExecutionType = .single

    // Device targeting
    var targetDeviceID: String?       // nil = "Any Available Device"
    var assignedDeviceID: String?     // Device that picked it up
    var sourceDeviceID: String?       // Device that created this prompt

    // Template support
    var templateVariables: [String]?
    var templateValues: [[String]]?

    // Repeat/retry
    var repeatCount: Int = 1
    var currentIteration: Int = 0

    // Progress
    var progress: Double = 0.0
    var result: String?
    var resultImageURL: String?       // Remote image URL from image generation (for cross-device display)
    var resultImageFilename: String?  // iCloud-synced image filename (GeneratedImages/<filename>)
    var resultVideoURL: String?       // Remote video URL (for cross-device display)
    var error: String?

    // Control signals
    var cancelRequested: Bool = false
    var pauseRequested: Bool = false
    /// When `pauseRequested` last changed. Pause is a TOGGLE (unlike cancel, which is one-way),
    /// so two copies of a prompt can only be reconciled by asking which edit is newer — without
    /// this, a resume was undone by any older copy that still said "paused" (5.13.0 tester report).
    var pauseChangedAt: Date? = nil

    // Timestamps
    var createdAt: Date = Date()
    var startedAt: Date?
    var completedAt: Date?
    /// Last time the executing device wrote this prompt while it was running (round 12). The reaper measures from the later of this and
    /// `startedAt`: a template or repeat batch that legitimately runs longer than the in-flight timeout is not failed by its own device or a peer.
    var lastActivityAt: Date? = nil

    // Conversation context
    var conversationID: UUID?
    var isPrivateConversation: Bool = false  // Whether this belongs to a private (encrypted) conversation
    var isEncrypted: Bool = false            // Whether prompt/result fields are currently encrypted

    // Model to use on remote device (passthrough from sender)
    var selectedProvider: String?   // ModelProvider raw value (e.g. "Local", "OpenAI")
    var selectedModel: String?      // Model identifier (e.g. "qwen3.5-4b-Q4_K_M.gguf", "gpt-5.5")

    // Batch grouping for template/repeat dispatches
    var batchID: UUID?              // Groups related prompts together
    var batchIndex: Int?            // Position in batch (1-based)
    var batchTotal: Int?            // Total items in batch

    // Image attachments for vision-capable models (compressed JPEG Data, synced via iCloud)
    var imageData: [Data]?          // Pre-compressed JPEG images from sender

    // Video generation settings (passthrough from sender for video-capable models)
    var videoSettings: VideoSettings?

    // Image generation settings (passthrough from sender for image-capable models)
    var imageSettings: ImageSettings?

    // Draw Things generation settings (passthrough from sender)
    var drawThingsSettings: DrawThingsSettings?

    /// A picture model on the executing device (LocalDiffusion model id) to
    /// make this prompt's picture with — "<model> on <Mac>" in the sender's
    /// picture picker.
    var pictureModelID: String?

    // Code session state (for remote dispatch to macOS with code execution)
    var codeSessionIsActive: Bool = false
    var codeSessionWorkspacePaths: [String]? = nil

    // Remote code session control (for controlling code session from iOS → macOS)
    var codeSessionControl: CodeSessionControl? = nil

    /// Round 20: HMAC by `sourceDeviceID` over everything the executor acts on (see `signingPayload`). Set by `DispatchQueueProcessor.enqueue`,
    /// checked before the prompt runs. Status, progress and results are not covered: the executor and the sender update them.
    var signature: String? = nil

    /// A remote control command for the macOS code session (sent from iOS, processed on macOS)
    struct CodeSessionControl: Codable, Equatable {
        enum Action: String, Codable {
            case setMode           // stringValue = "code" or "plan"
            case stop              // stop the agentic loop
            case setAutoApproveReads
            case setAutoApproveEdits
            case setAutoApproveCommands
            case setAutoDiagnostics
            case setAutoFormat
            case addToWhitelist    // stringValue = command to add
            case removeFromWhitelist // stringValue = command to remove
            case addToDangerous    // stringValue = command
            case removeFromDangerous // stringValue = command
            case addWorkspacePath    // stringValue = path to add
            // Terminal mirror input, off-LAN fallback. stringValue = the JSON
            // of the matching TerminalMirrorSync payload.
            case terminalInput
            case terminalResize
            case terminalResync
        }
        var action: Action
        var boolValue: Bool?
        var stringValue: String?
    }

    struct VideoSettings: Codable, Equatable {
        // OpenAI Sora — retired when OpenAI shut the Videos API down on
        // September 24, 2026. Kept so a queued prompt written before then
        // still decodes; nothing reads them.
        var soraVideoSize: String?
        var soraVideoDuration: Int?

        // Grok Imagine Video
        var grokVideoAspectRatio: String?   // e.g. "16:9", "9:16"
        var grokVideoResolution: String?    // "720p", "480p"
        var grokVideoDuration: Int?         // 5 or 10 seconds

        // Gemini Veo
        var veoAspectRatio: String?         // "16:9", "9:16"
        var veoResolution: String?          // "720p", "1080p", "4k"
        var veoDuration: Int?               // 4, 6, or 8 seconds
    }

    struct ImageSettings: Codable, Equatable {
        var size: String?                   // e.g. "1024x1024", "1792x1024", "1024x1792"
        var quality: String?                // "auto", "standard", "hd", "low"
        // Gemini
        var geminiAspectRatio: String?      // "1:1", "2:3", "3:2", "3:4", "4:3", "9:16", "16:9", etc.
        var geminiImageSize: String?        // "512", "1K", "2K", "4K"
        var geminiPersonGeneration: String? // "ALLOW_ALL", "ALLOW_ADULT", "ALLOW_NONE"
        // Grok
        var grokAspectRatio: String?        // "auto", "1:1", "16:9", "9:16", "4:3", etc.
        var grokResolution: String?         // "1k", "2k"
    }

    struct DrawThingsSettings: Codable, Equatable {
        var steps: Int?                     // Number of inference steps (default varies by model)
        var guidanceScale: Double?          // CFG scale (typically 1.0-20.0)
        var seed: Int?                      // Random seed (-1 for random)
        var width: Int?                     // Output width in pixels
        var height: Int?                    // Output height in pixels
        var sampler: Int?                   // SamplerType raw value
        var strength: Double?               // Image-to-image strength (0-1)
        var numFrames: Int?                 // Frame count for video models (1 = still)
        var framesPerSecond: Int?           // Playback rate for video results
        var negativePrompt: String?         // Things to steer away from
    }

    /// Rolls a whole queue up into one ETA: what the running generation says it
    /// has left, plus the average of finished runs for everything still waiting.
    ///
    /// A remote batch can't see the executing device's live progress, so a
    /// running prompt falls back to `average − elapsed`, which converges on the
    /// right answer as runs complete.
    enum QueueETA {

        /// Rolling average of generation durations, kept across launches so the
        /// first prompt of a fresh batch still has something to estimate from.
        private static let averageKey = "DispatchQueue_AverageRunSeconds"

        static var storedAverage: TimeInterval? {
            let value = UserDefaults.standard.double(forKey: averageKey)
            return value > 0 ? value : nil
        }

        /// Folds a finished run into the rolling average.
        static func record(duration: TimeInterval) {
            guard duration > 0, duration < 24 * 3600 else { return }
            let blended = storedAverage.map { $0 * 0.7 + duration * 0.3 } ?? duration
            UserDefaults.standard.set(blended, forKey: averageKey)
        }

        static func durations(of prompts: [QueuedPrompt]) -> [TimeInterval] {
            prompts.compactMap { prompt in
                guard prompt.status == .completed,
                      let started = prompt.startedAt,
                      let completed = prompt.completedAt else { return nil }
                let duration = completed.timeIntervalSince(started)
                return duration > 0 ? duration : nil
            }
        }

        /// - Parameters:
        ///   - prompts: every prompt for the conversation, any status.
        ///   - liveRemaining: seconds left reported by a local in-flight
        ///     generation, when this device is the one running it.
        ///   - now: clock, injected for testing.
        static func estimate(
            prompts: [QueuedPrompt],
            liveRemaining: TimeInterval? = nil,
            now: Date = Date(),
            fallbackAverage: TimeInterval? = storedAverage
        ) -> TimeInterval? {
            let finished = durations(of: prompts)
            let average: TimeInterval? = finished.isEmpty
                ? fallbackAverage
                : finished.reduce(0, +) / Double(finished.count)

            let running = prompts.first { $0.status == .processing }
            let waiting = prompts.filter { $0.status == .queued || $0.status == .assigned }.count

            var remaining: TimeInterval = 0
            var haveEstimate = false

            if let liveRemaining {
                remaining += max(0, liveRemaining)
                haveEstimate = true
            } else if let running, let average {
                let elapsed = running.startedAt.map { now.timeIntervalSince($0) } ?? 0
                // Never claim a run is finished just because it went long; keep a
                // floor so the bar doesn't sit at "0s left".
                remaining += max(average * 0.1, average - elapsed)
                haveEstimate = true
            }

            if waiting > 0 {
                guard let average else { return haveEstimate ? remaining : nil }
                remaining += average * Double(waiting)
                haveEstimate = true
            }

            return haveEstimate ? remaining : nil
        }

        /// "2m 10s" / "45s" — same shape the per-image progress uses.
        static func format(_ seconds: TimeInterval) -> String {
            let total = Int(seconds.rounded())
            if total < 60 { return "\(max(1, total))s" }
            let minutes = total / 60
            let remainder = total % 60
            if minutes >= 60 {
                let hours = minutes / 60
                return "\(hours)h \(minutes % 60)m"
            }
            return remainder == 0 ? "\(minutes)m" : "\(minutes)m \(remainder)s"
        }
    }

    enum PromptStatus: String, Codable {
        case queued
        case assigned
        case processing
        case completed
        case failed
        case cancelled
    }

    enum ExecutionType: String, Codable {
        case single
        case template
        case retry
        case `repeat`
    }
}

extension QueuedPrompt {
    /// The pause state to keep when two copies of the same prompt meet: the one whose pause edit is
    /// newer. Ties (both untimed, i.e. written by a build before the field existed) keep `a`, which
    /// callers pass as the local copy — the behaviour those builds had.
    static func newerPause(_ a: QueuedPrompt, _ b: QueuedPrompt) -> (requested: Bool, changedAt: Date?) {
        let ta = a.pauseChangedAt ?? .distantPast
        let tb = b.pauseChangedAt ?? .distantPast
        return ta >= tb ? (a.pauseRequested, a.pauseChangedAt) : (b.pauseRequested, b.pauseChangedAt)
    }
}


extension QueuedPrompt {
    /// The fields fixed when the prompt is created, in a canonical order. Executor-updated fields (status, assignedDeviceID, progress, result, error,
    /// cancel/pause flags, timestamps other than `createdAt`, `isEncrypted`) are NOT covered, and `prompt` is signed in its PLAINTEXT form (a private
    /// prompt is verified after it is decrypted).
    var signingPayload: Data {
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        func json<T: Encodable>(_ v: T?) -> String { v.flatMap { try? enc.encode($0) }.flatMap { String(data: $0, encoding: .utf8) } ?? "-" }
        var fields: [String] = [
            id.uuidString, prompt, executionType.rawValue, targetDeviceID ?? "-", sourceDeviceID ?? "-",
            String(Int64(createdAt.timeIntervalSince1970.rounded(.down))),   // the queue file stores whole seconds (ISO-8601)
            json(templateVariables), json(templateValues), String(executionType == .template ? 0 : repeatCount),   // a template run writes its row count into repeatCount
            conversationID?.uuidString ?? "-", isPrivateConversation ? "1" : "0",
            selectedProvider ?? "-", selectedModel ?? "-",
            batchID?.uuidString ?? "-", String(batchIndex ?? -1), String(batchTotal ?? -1),
            DeviceSigning.sha256Hex((imageData ?? []).reduce(into: Data()) { $0.append(Data(DeviceSigning.sha256Hex($1).utf8)) }), String(imageData?.count ?? -1),
            json(videoSettings), json(imageSettings), json(drawThingsSettings), pictureModelID ?? "-",
            codeSessionIsActive ? "1" : "0", json(codeSessionWorkspacePaths), json(codeSessionControl)
        ]
        fields.insert("ari.queued-prompt.v1", at: 0)
        return DeviceSigning.canonical(fields)
    }

    /// Sign as this prompt's own `sourceDeviceID`. Nil when no signing key is available (the prompt is then not queued).
    mutating func sign() -> Bool {
        guard let source = sourceDeviceID, let sig = DeviceSigning.sign(signingPayload, purpose: .queuePrompt, as: source) else { return false }
        signature = sig
        return true
    }

    /// Whether `signature` is a valid signature by the prompt's `sourceDeviceID` over what the executor acts on.
    var hasValidSignature: Bool {
        DeviceSigning.verify(signature, payload: signingPayload, purpose: .queuePrompt, from: sourceDeviceID)
    }
}
