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
    var error: String?

    // Control signals
    var cancelRequested: Bool = false
    var pauseRequested: Bool = false

    // Timestamps
    var createdAt: Date = Date()
    var startedAt: Date?
    var completedAt: Date?

    // Conversation context
    var conversationID: UUID?

    // Model to use on remote device (passthrough from sender)
    var selectedProvider: String?   // ModelProvider raw value (e.g. "Local", "OpenAI")
    var selectedModel: String?      // Model identifier (e.g. "qwen3.5-4b-Q4_K_M.gguf", "gpt-4o")

    // Batch grouping for template/repeat dispatches
    var batchID: UUID?              // Groups related prompts together
    var batchIndex: Int?            // Position in batch (1-based)
    var batchTotal: Int?            // Total items in batch

    // Image attachments for vision-capable models (compressed JPEG Data, synced via iCloud)
    var imageData: [Data]?          // Pre-compressed JPEG images from sender

    // Video generation settings (passthrough from sender for video-capable models)
    var videoSettings: VideoSettings?

    struct VideoSettings: Codable, Equatable {
        // Sora 2 (OpenAI)
        var soraVideoSize: String?          // e.g. "1280x720", "1920x1080"
        var soraVideoDuration: Int?         // 4, 8, or 12 seconds

        // Grok Imagine Video
        var grokVideoAspectRatio: String?   // e.g. "16:9", "9:16"
        var grokVideoResolution: String?    // "720p", "480p"
        var grokVideoDuration: Int?         // 5 or 10 seconds

        // Gemini Veo
        var veoAspectRatio: String?         // "16:9", "9:16"
        var veoResolution: String?          // "720p", "1080p", "4k"
        var veoDuration: Int?               // 4, 6, or 8 seconds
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
