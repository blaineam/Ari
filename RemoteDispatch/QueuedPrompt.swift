//
//  QueuedPrompt.swift
//  Ari
//
//  Model for queued prompts in the dispatch system
//

import Foundation

enum QueuedPromptStatus: String, Codable {
    case pending
    case processing
    case completed
    case failed
    case cancelled
}

enum QueuedPromptType: String, Codable {
    case single              // Single prompt execution
    case template            // Template with permutations (state managed locally)
    case retry               // Retry execution
    case repeated            // Repeat execution
}

struct QueuedPrompt: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var createdAt: Date = Date()
    var status: QueuedPromptStatus = .pending
    var type: QueuedPromptType

    // Prompt content
    var prompt: String

    // For template type - sync the template config, processing device manages state locally
    var templateVariables: [String]?  // Variable names like ["topic", "style"]
    var templateValues: [[String]]?   // Value combinations

    // For retry/repeat types
    var retryCount: Int?
    var repeatCount: Int?

    // Device assignment
    var targetDeviceID: String?  // nil = any device can process
    var assignedDeviceID: String?  // Device that picked it up

    // Model selection (sent with prompt)
    var targetProvider: String?  // e.g., "anthropic", "openai"
    var targetModel: String?     // e.g., "claude-opus-4", "gpt-4"

    // Progress tracking (synced to conversations.json)
    var startedAt: Date?
    var completedAt: Date?
    var currentProgress: Int?  // For templates/repeats
    var totalProgress: Int?     // Total iterations
    var errorMessage: String?

    // Control flags (can be set by any device)
    var pauseRequested: Bool = false
    var cancelRequested: Bool = false

    init(
        type: QueuedPromptType,
        prompt: String,
        targetDeviceID: String? = nil,
        targetProvider: String? = nil,
        targetModel: String? = nil,
        templateVariables: [String]? = nil,
        templateValues: [[String]]? = nil,
        retryCount: Int? = nil,
        repeatCount: Int? = nil
    ) {
        self.type = type
        self.prompt = prompt
        self.targetDeviceID = targetDeviceID
        self.targetProvider = targetProvider
        self.targetModel = targetModel
        self.templateVariables = templateVariables
        self.templateValues = templateValues
        self.retryCount = retryCount
        self.repeatCount = repeatCount
    }
}
