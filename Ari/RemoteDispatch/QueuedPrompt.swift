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

    // Timestamps
    var createdAt: Date = Date()
    var startedAt: Date?
    var completedAt: Date?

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

    // Code session state (for remote dispatch to macOS with code execution)
    var codeSessionIsActive: Bool = false
    var codeSessionWorkspacePaths: [String]? = nil

    // Remote code session control (for controlling code session from iOS → macOS)
    var codeSessionControl: CodeSessionControl? = nil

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
        }
        var action: Action
        var boolValue: Bool?
        var stringValue: String?
    }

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
