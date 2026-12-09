import Foundation
#if canImport(UIKit)
import UIKit
#endif

struct Message: Identifiable, Hashable, Codable {
    var id = UUID()
    var content: String
    var isCurrentUser: Bool
    var timestamp: Date = Date() // When the message was created

    // Store relative paths/filenames for local files
    // Every media name is a plain file name by construction: a property observer drops a
    // path, `..` or a hidden name on ANY assignment (a synced or dispatched prompt result
    // used to be assigned unchecked; only decoding sanitised), so `../../conversations/x`
    // can never reach an export, a read or a delete.
    var imageFilename: String? = nil { didSet { if let n = imageFilename, Self.plainFilename(n) == nil { imageFilename = nil } } }  // Filename for AI-generated image
    /// http(s) only, with a public host: a synced message must not make this device fetch
    /// a LAN or loopback address, open a file: URL, or load a tracking pixel from userinfo.
    var remoteImageURL: URL? = nil { didSet { if let u = remoteImageURL, Self.safeRemoteImageURL(u) == nil { remoteImageURL = nil } } }  // Keep remote URL as backup
    var userImageFilename: String? = nil { didSet { if let n = userImageFilename, Self.plainFilename(n) == nil { userImageFilename = nil } } }  // Filename for user-provided image (backward compatibility)
    var userImageFilenames: [String]? = nil { didSet { if let l = userImageFilenames, l.contains(where: { Self.plainFilename($0) == nil }) { userImageFilenames = l.compactMap { Self.plainFilename($0) } } } }  // Filenames for multiple user-provided images
    var attachedDocumentFilenames: [String]? = nil { didSet { if let l = attachedDocumentFilenames, l.contains(where: { Self.plainFilename($0) == nil }) { attachedDocumentFilenames = l.compactMap { Self.plainFilename($0) } } } }  // Document filenames

    // Video generation support (Grok Imagine, Gemini Omni)
    var videoFilename: String? = nil { didSet { if let n = videoFilename, Self.plainFilename(n) == nil { videoFilename = nil } } }  // Filename for AI-generated video
    var videoThumbnailFilename: String? = nil { didSet { if let n = videoThumbnailFilename, Self.plainFilename(n) == nil { videoThumbnailFilename = nil } } }  // Filename for video thumbnail
    var videoGenerationJobId: String? = nil  // OpenAI video job ID for polling
    var videoGenerationStatus: VideoGenerationStatus? = nil  // Current status
    var videoGenerationProgress: Int? = nil  // Progress percentage (0-100)

    // Track which model generated this response (for AI messages only)
    var generatedByProvider: ModelProvider? = nil
    var generatedByModel: String? = nil

    /// The negative prompt that was in force when this (user) message was sent.
    ///
    /// The negative prompt used to live only in settings — global for Draw
    /// Things, per-conversation for on-device models — so the conversation
    /// never recorded what it actually generated against, and a retry silently
    /// used whatever the settings happened to say by then. It is part of the
    /// prompt, so it belongs on the message: the history can show it, and a
    /// retry can restore it exactly.
    var negativePrompt: String? = nil

    /// The remote-dispatch prompt this message came from, when it came from one.
    ///
    /// Dispatch results used to be matched to their place in the conversation
    /// by comparing prompt TEXT. That works only while every prompt in a run is
    /// different — which is true of a template expansion and false of a repeat,
    /// where all N prompts are the same string by definition. Every repeat
    /// result therefore matched the first one's message and overwrote it, so a
    /// repeat run produced exactly one answer no matter how many times it ran.
    /// An id makes the match exact for every dispatch type.
    var dispatchPromptID: UUID? = nil

    // CodingKeys for custom encoding/decoding
    private enum CodingKeys: String, CodingKey {
        case id
        case content
        case isCurrentUser
        case timestamp
        case imageFilename
        case remoteImageURL
        case userImageFilename
        case userImageFilenames
        case attachedDocumentFilenames
        case videoFilename
        case videoThumbnailFilename
        case videoGenerationJobId
        case videoGenerationStatus
        case videoGenerationProgress
        case generatedByProvider
        case generatedByModel
        case dispatchPromptID
        case negativePrompt
        // Legacy keys for backward compatibility
        case imageURL
        case userImageURL
        case attachedDocumentURLs
    }
    
    /// A stored media file name, or nil when it is not a plain one (a path, `..`,
    /// a hidden name). The screenshot-asset scheme is the one non-file form kept.
    static func plainFilename(_ name: String?) -> String? {
        guard let name else { return nil }
        if name.hasPrefix("\(ariScreenshotAssetScheme)://") { return name }
        return AttachmentReferences.isTransferable(name) ? name : nil
    }

    /// `url` when it is a plain http(s) URL to a public host (no credentials in it).
    static func safeRemoteImageURL(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              !SandboxedBrowserManager.isLoopback(url),
              !SandboxedBrowserManager.isPrivateOrLocalNetworkHost(host) else { return nil }
        return url
    }

    // Custom initializer from decoder for backward compatibility
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        // Decode basic properties
        id = try container.decode(UUID.self, forKey: .id)

        // Safely decode content with corruption protection
        if let rawContent = try? container.decode(String.self, forKey: .content) {
            // Filter out null bytes and other problematic characters
            content = rawContent.replacingOccurrences(of: "\0", with: "")
                .trimmingCharacters(in: .controlCharacters.subtracting(.whitespacesAndNewlines))
            // If content is empty after sanitization, use a placeholder
            if content.isEmpty {
                content = "[Content unavailable]"
            }
        } else {
            // If decoding fails entirely, use placeholder
            print("⚠️ Failed to decode message content, using placeholder")
            content = "[Content could not be loaded]"
        }

        isCurrentUser = try container.decode(Bool.self, forKey: .isCurrentUser)

        // Decode timestamp with fallback to current date for old messages
        timestamp = try container.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date()
        
        // Try to decode new filename properties first
        // File names come from synced conversations and imports, and are appended to a
        // folder path: `../../x` must not reach outside it (reads, exports and deletes).
        imageFilename = Self.plainFilename(try container.decodeIfPresent(String.self, forKey: .imageFilename))
        remoteImageURL = try container.decodeIfPresent(URL.self, forKey: .remoteImageURL).flatMap { Self.safeRemoteImageURL($0) }
        userImageFilename = Self.plainFilename(try container.decodeIfPresent(String.self, forKey: .userImageFilename))
        userImageFilenames = try container.decodeIfPresent([String].self, forKey: .userImageFilenames)?.compactMap { Self.plainFilename($0) }
        attachedDocumentFilenames = try container.decodeIfPresent([String].self, forKey: .attachedDocumentFilenames)?.compactMap { Self.plainFilename($0) }

        // Decode video generation fields
        videoFilename = Self.plainFilename(try container.decodeIfPresent(String.self, forKey: .videoFilename))
        videoThumbnailFilename = Self.plainFilename(try container.decodeIfPresent(String.self, forKey: .videoThumbnailFilename))
        videoGenerationJobId = try container.decodeIfPresent(String.self, forKey: .videoGenerationJobId)
        videoGenerationStatus = try container.decodeIfPresent(VideoGenerationStatus.self, forKey: .videoGenerationStatus)
        videoGenerationProgress = try container.decodeIfPresent(Int.self, forKey: .videoGenerationProgress)

        // Decode model tracking fields
        generatedByProvider = try container.decodeIfPresent(ModelProvider.self, forKey: .generatedByProvider)
        generatedByModel = try container.decodeIfPresent(String.self, forKey: .generatedByModel)
        dispatchPromptID = try container.decodeIfPresent(UUID.self, forKey: .dispatchPromptID)
        negativePrompt = try container.decodeIfPresent(String.self, forKey: .negativePrompt)
        
        // Handle backward compatibility with old URL properties (with safety checks)
        if imageFilename == nil && remoteImageURL == nil {
            if let oldImageURL = try container.decodeIfPresent(URL.self, forKey: .imageURL) {
                if oldImageURL.isFileURL {
                    // Extract filename from old full path (safely)
                    // Not `component.isEmpty ? nil : component`: `file:///x/..` yields `..`.
                    imageFilename = Self.plainFilename(oldImageURL.lastPathComponent)
                } else {
                    // It's a remote URL
                    remoteImageURL = Self.safeRemoteImageURL(oldImageURL)
                }
            }
        }

        if userImageFilename == nil {
            if let oldUserImageURL = try container.decodeIfPresent(URL.self, forKey: .userImageURL) {
                if oldUserImageURL.isFileURL {
                    // Extract filename from old full path (safely)
                    userImageFilename = Self.plainFilename(oldUserImageURL.lastPathComponent)
                }
            }
        }

        if attachedDocumentFilenames == nil {
            if let oldDocumentURLs = try container.decodeIfPresent([URL].self, forKey: .attachedDocumentURLs) {
                // Extract filenames from old full paths (safely)
                attachedDocumentFilenames = oldDocumentURLs.compactMap { Self.plainFilename($0.lastPathComponent) }
            }
        }
    }
    
    // Custom encoder
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        // Encode all stored properties
        try container.encode(id, forKey: .id)
        try container.encode(content, forKey: .content)
        try container.encode(isCurrentUser, forKey: .isCurrentUser)
        try container.encode(timestamp, forKey: .timestamp)
        try container.encodeIfPresent(imageFilename, forKey: .imageFilename)
        try container.encodeIfPresent(remoteImageURL, forKey: .remoteImageURL)
        try container.encodeIfPresent(userImageFilename, forKey: .userImageFilename)
        try container.encodeIfPresent(userImageFilenames, forKey: .userImageFilenames)
        try container.encodeIfPresent(attachedDocumentFilenames, forKey: .attachedDocumentFilenames)
        try container.encodeIfPresent(videoFilename, forKey: .videoFilename)
        try container.encodeIfPresent(videoThumbnailFilename, forKey: .videoThumbnailFilename)
        try container.encodeIfPresent(videoGenerationJobId, forKey: .videoGenerationJobId)
        try container.encodeIfPresent(videoGenerationStatus, forKey: .videoGenerationStatus)
        try container.encodeIfPresent(videoGenerationProgress, forKey: .videoGenerationProgress)
        try container.encodeIfPresent(generatedByProvider, forKey: .generatedByProvider)
        try container.encodeIfPresent(generatedByModel, forKey: .generatedByModel)
        try container.encodeIfPresent(dispatchPromptID, forKey: .dispatchPromptID)
        try container.encodeIfPresent(negativePrompt, forKey: .negativePrompt)
    }
    
    // Standard initializer
    init(id: UUID = UUID(), content: String, isCurrentUser: Bool, remoteImageUrl: URL? = nil) {
        self.id = id
        self.content = content
        self.isCurrentUser = isCurrentUser
        self.remoteImageURL = remoteImageUrl
    }
    
    // Computed properties to get full URLs at runtime
    // Note: For private conversations, these URLs point to encrypted files
    // The ImageEncryptionHelper should be used to decrypt them when loading
    var imageURL: URL? {
        guard let filename = imageFilename else { return remoteImageURL }
        // Check if this is from a private conversation by looking at parent conversation
        // For now, return the appropriate subdirectory URL
        // The actual decryption happens in ImageEncryptionHelper.loadGeneratedImage
        return Self.getDocumentsDirectory()?.appendingPathComponent("GeneratedImages").appendingPathComponent(filename)
    }

    var userImageURL: URL? {
        guard let filename = userImageFilename else { return nil }
        return Self.getDocumentsDirectory()?.appendingPathComponent("UserImages").appendingPathComponent(filename)
    }

    var userImageURLs: [URL]? {
        // First check for multiple images
        if let filenames = userImageFilenames, !filenames.isEmpty {
            guard let docsDir = Self.getDocumentsDirectory() else { return nil }
            return filenames.map { docsDir.appendingPathComponent("UserImages").appendingPathComponent($0) }
        }
        // Fall back to single image for backward compatibility
        else if let singleURL = userImageURL {
            return [singleURL]
        }
        return nil
    }

    // Helper method to get the correct subdirectory based on privacy flag
    func getImageURL(isPrivate: Bool) -> URL? {
        guard let filename = imageFilename else { return remoteImageURL }
        if filename.hasPrefix("\(ariScreenshotAssetScheme)://") { return URL(string: filename) }
        guard let docsDir = Self.getDocumentsDirectory() else { return nil }
        let subdirectory = isPrivate ? "PrivateGeneratedImages" : "GeneratedImages"
        return docsDir.appendingPathComponent(subdirectory).appendingPathComponent(filename)
    }

    func getUserImageURL(isPrivate: Bool) -> URL? {
        guard let filename = userImageFilename else { return nil }
        if filename.hasPrefix("\(ariScreenshotAssetScheme)://") { return URL(string: filename) }
        guard let docsDir = Self.getDocumentsDirectory() else { return nil }
        let subdirectory = isPrivate ? "PrivateUserImages" : "UserImages"
        return docsDir.appendingPathComponent(subdirectory).appendingPathComponent(filename)
    }

    func getUserImageURLs(isPrivate: Bool) -> [URL]? {
        if let filename = userImageFilename, filename.hasPrefix("\(ariScreenshotAssetScheme)://"),
           let u = URL(string: filename) {
            return [u]
        }
        if let filenames = userImageFilenames, !filenames.isEmpty {
            guard let docsDir = Self.getDocumentsDirectory() else { return nil }
            let subdirectory = isPrivate ? "PrivateUserImages" : "UserImages"
            return filenames.map { docsDir.appendingPathComponent(subdirectory).appendingPathComponent($0) }
        } else if let filename = userImageFilename {
            guard let docsDir = Self.getDocumentsDirectory() else { return nil }
            let subdirectory = isPrivate ? "PrivateUserImages" : "UserImages"
            return [docsDir.appendingPathComponent(subdirectory).appendingPathComponent(filename)]
        }
        return nil
    }
    
    var attachedDocumentURLs: [URL]? {
        guard let filenames = attachedDocumentFilenames else { return nil }
        guard let docsDir = Self.getDocumentsDirectory() else { return nil }
        return filenames.map { docsDir.appendingPathComponent("AttachedDocuments").appendingPathComponent($0) }
    }

    // MARK: - Video URLs

    var videoURL: URL? {
        guard let filename = videoFilename else { return nil }
        return Self.getDocumentsDirectory()?.appendingPathComponent("GeneratedVideos").appendingPathComponent(filename)
    }

    var videoThumbnailURL: URL? {
        guard let filename = videoThumbnailFilename else { return nil }
        return Self.getDocumentsDirectory()?.appendingPathComponent("GeneratedVideos").appendingPathComponent(filename)
    }

    func getVideoURL(isPrivate: Bool) -> URL? {
        guard let filename = videoFilename else { return nil }
        guard let docsDir = Self.getDocumentsDirectory() else { return nil }
        let subdirectory = isPrivate ? "PrivateGeneratedVideos" : "GeneratedVideos"
        return docsDir.appendingPathComponent(subdirectory).appendingPathComponent(filename)
    }

    func getVideoThumbnailURL(isPrivate: Bool) -> URL? {
        guard let filename = videoThumbnailFilename else { return nil }
        guard let docsDir = Self.getDocumentsDirectory() else { return nil }
        let subdirectory = isPrivate ? "PrivateGeneratedVideos" : "GeneratedVideos"
        return docsDir.appendingPathComponent(subdirectory).appendingPathComponent(filename)
    }

    // Helper to get documents directory (iCloud if available, local otherwise)
    private static func getDocumentsDirectory() -> URL? {
        return iCloudManager.shared.getDocumentsDirectory()
    }
}

// Video generation status for a hosted video job
enum VideoGenerationStatus: String, Codable {
    case queued = "queued"
    case inProgress = "in_progress"
    case completed = "completed"
    case failed = "failed"
}

let defaultMessage = Message(content: "How can I help?", isCurrentUser: false)

struct SuggestedMessage: Hashable {
    var id = UUID()
    var header: String
    var body: String
    var category: PromptCategory = .general
}

enum PromptCategory {
    case general
    case coding
    case research
    case creative
    case math
    case vision
    case data
    case imageGeneration
}

// Every header/body below goes through `String(localized:)` so the literal is
// the catalog key and the chip renders in the user's locale. These were plain
// Strings for years, which is why every localized screenshot had English chips
// scattered across an otherwise translated home screen. The tapped prompt is
// sent as the translated text, so the model answers in the user's language.

// Basic prompts that work with any model
let basicPrompts: [SuggestedMessage] = [
    SuggestedMessage(header: String(localized: "Create a workout plan"), body: String(localized: "for resistance training")),
    SuggestedMessage(header: String(localized: "Tell me a fun fact"), body: String(localized: "about the San Antonio Spurs")),
    SuggestedMessage(header: String(localized: "Write a thank-you note"), body: String(localized: "to my interviewer")),
    SuggestedMessage(header: String(localized: "Help me pick"), body: String(localized: "a gift for my dad who loves fishing")),
    SuggestedMessage(header: String(localized: "Plan a trip"), body: String(localized: "to explore the rock formations of Cappadocia, Turkey")),
    SuggestedMessage(header: String(localized: "Write a spreadsheet formula"), body: String(localized: "to convert a date to a weekday")),
    SuggestedMessage(header: String(localized: "Brainstorm names"), body: String(localized: "for my fantasy football team with a frog theme")),
    SuggestedMessage(header: String(localized: "Plan a trip"), body: String(localized: "to see the northern lights in Norway")),
    SuggestedMessage(header: String(localized: "Write an email"), body: String(localized: "to request a quote from local plumbers")),
    SuggestedMessage(header: String(localized: "Brainstorm names"), body: String(localized: "for a non-alcoholic cocktail with Coke and pomegranate")),
    SuggestedMessage(header: String(localized: "Suggest some codenames"), body: String(localized: "for a project introducing flexible work arrangements")),
    SuggestedMessage(header: String(localized: "Write a message"), body: String(localized: "that goes with a kitten gif for a friend on a rough day")),
    SuggestedMessage(header: String(localized: "Compare marketing strategies"), body: String(localized: "for sunglasses for Gen Z and Millennials")),
    SuggestedMessage(header: String(localized: "Make a content strategy"), body: String(localized: "for a newsletter featuring free local weekend events")),
    SuggestedMessage(header: String(localized: "Make a meal plan"), body: String(localized: "for someone who has a milk allergy")),
    SuggestedMessage(header: String(localized: "Explain like I'm 5"), body: String(localized: "how airplanes stay in the air")),
    SuggestedMessage(header: String(localized: "Draft a cover letter"), body: String(localized: "for a software engineering position")),
    SuggestedMessage(header: String(localized: "Create a study plan"), body: String(localized: "for learning Spanish in 3 months")),
]

// Coding and technical prompts (best with cloud models)
let codingPrompts: [SuggestedMessage] = [
    SuggestedMessage(header: String(localized: "Debug this code"), body: String(localized: "and explain what was wrong"), category: .coding),
    SuggestedMessage(header: String(localized: "Write a Python script"), body: String(localized: "to automate file organization by date"), category: .coding),
    SuggestedMessage(header: String(localized: "Refactor this function"), body: String(localized: "to be more efficient and readable"), category: .coding),
    SuggestedMessage(header: String(localized: "Create a React component"), body: String(localized: "for an animated loading spinner"), category: .coding),
    SuggestedMessage(header: String(localized: "Explain this algorithm"), body: String(localized: "in simple terms with examples"), category: .coding),
    SuggestedMessage(header: String(localized: "Write unit tests"), body: String(localized: "for this authentication service"), category: .coding),
    SuggestedMessage(header: String(localized: "Convert SQL query"), body: String(localized: "to MongoDB aggregation pipeline"), category: .coding),
    SuggestedMessage(header: String(localized: "Build a REST API"), body: String(localized: "endpoint for user registration"), category: .coding),
    SuggestedMessage(header: String(localized: "Optimize this database"), body: String(localized: "query for better performance"), category: .coding),
    SuggestedMessage(header: String(localized: "Create a Docker config"), body: String(localized: "for a Node.js microservice"), category: .coding),
    SuggestedMessage(header: String(localized: "Write SwiftUI view"), body: String(localized: "for a custom tab bar"), category: .coding),
    SuggestedMessage(header: String(localized: "Fix memory leak"), body: String(localized: "in this iOS application"), category: .coding),
    SuggestedMessage(header: String(localized: "Implement dark mode"), body: String(localized: "support for this app"), category: .coding),
]

// Research and analysis prompts
let researchPrompts: [SuggestedMessage] = [
    SuggestedMessage(header: String(localized: "Analyze market trends"), body: String(localized: "in renewable energy for 2024"), category: .research),
    SuggestedMessage(header: String(localized: "Research best practices"), body: String(localized: "for remote team management"), category: .research),
    SuggestedMessage(header: String(localized: "Compare frameworks"), body: String(localized: "React vs Vue vs Angular for enterprise apps"), category: .research),
    SuggestedMessage(header: String(localized: "Investigate causes"), body: String(localized: "of the 2008 financial crisis"), category: .research),
    SuggestedMessage(header: String(localized: "Study the impact"), body: String(localized: "of AI on job markets"), category: .research),
    SuggestedMessage(header: String(localized: "Review literature"), body: String(localized: "on quantum computing breakthroughs"), category: .research),
    SuggestedMessage(header: String(localized: "Examine data"), body: String(localized: "on climate change effects in coastal cities"), category: .research),
    SuggestedMessage(header: String(localized: "Analyze the pros/cons"), body: String(localized: "of different investment strategies"), category: .research),
    SuggestedMessage(header: String(localized: "Research competitors"), body: String(localized: "in the electric vehicle market"), category: .research),
    SuggestedMessage(header: String(localized: "Study user behavior"), body: String(localized: "patterns in mobile apps"), category: .research),
]

// Creative and writing prompts
let creativePrompts: [SuggestedMessage] = [
    SuggestedMessage(header: String(localized: "Write a short story"), body: String(localized: "about time travel gone wrong"), category: .creative),
    SuggestedMessage(header: String(localized: "Create a poem"), body: String(localized: "inspired by morning coffee"), category: .creative),
    SuggestedMessage(header: String(localized: "Design a character"), body: String(localized: "for a cyberpunk novel"), category: .creative),
    SuggestedMessage(header: String(localized: "Draft a screenplay"), body: String(localized: "opening scene in a haunted library"), category: .creative),
    SuggestedMessage(header: String(localized: "Compose lyrics"), body: String(localized: "for an upbeat summer song"), category: .creative),
    SuggestedMessage(header: String(localized: "Write dialogue"), body: String(localized: "between two AIs discovering consciousness"), category: .creative),
    SuggestedMessage(header: String(localized: "Create a plot twist"), body: String(localized: "for a mystery novel"), category: .creative),
    SuggestedMessage(header: String(localized: "Design a world"), body: String(localized: "where gravity works differently"), category: .creative),
    SuggestedMessage(header: String(localized: "Write a children's story"), body: String(localized: "about a brave little robot"), category: .creative),
    SuggestedMessage(header: String(localized: "Create a villain"), body: String(localized: "with sympathetic motivations"), category: .creative),
]

// Math and reasoning prompts (great for O1 models)
let mathPrompts: [SuggestedMessage] = [
    SuggestedMessage(header: String(localized: "Solve this equation"), body: String(localized: "step by step with explanations"), category: .math),
    SuggestedMessage(header: String(localized: "Calculate probability"), body: String(localized: "of winning this card game strategy"), category: .math),
    SuggestedMessage(header: String(localized: "Prove this theorem"), body: String(localized: "using mathematical induction"), category: .math),
    SuggestedMessage(header: String(localized: "Optimize this function"), body: String(localized: "to find minimum values"), category: .math),
    SuggestedMessage(header: String(localized: "Explain calculus concept"), body: String(localized: "derivatives in real-world terms"), category: .math),
    SuggestedMessage(header: String(localized: "Solve this logic puzzle"), body: String(localized: "with systematic reasoning"), category: .math),
    SuggestedMessage(header: String(localized: "Create an algorithm"), body: String(localized: "to solve Sudoku puzzles"), category: .math),
    SuggestedMessage(header: String(localized: "Analyze this paradox"), body: String(localized: "and explain the logical flaw"), category: .math),
    SuggestedMessage(header: String(localized: "Calculate compound interest"), body: String(localized: "for different investment scenarios"), category: .math),
    SuggestedMessage(header: String(localized: "Solve physics problem"), body: String(localized: "about projectile motion"), category: .math),
]

// Image-related prompts (requires vision-capable models)
let visionPrompts: [SuggestedMessage] = [
    SuggestedMessage(header: String(localized: "Analyze this image"), body: String(localized: "and describe what you see"), category: .vision),
    SuggestedMessage(header: String(localized: "Extract text"), body: String(localized: "from this screenshot or photo"), category: .vision),
    SuggestedMessage(header: String(localized: "Identify objects"), body: String(localized: "and their relationships in this scene"), category: .vision),
    SuggestedMessage(header: String(localized: "Create alt text"), body: String(localized: "for accessibility purposes"), category: .vision),
    SuggestedMessage(header: String(localized: "Explain this diagram"), body: String(localized: "in simple terms"), category: .vision),
    SuggestedMessage(header: String(localized: "Compare these images"), body: String(localized: "and highlight differences"), category: .vision),
    SuggestedMessage(header: String(localized: "Read this handwriting"), body: String(localized: "and transcribe the text"), category: .vision),
    SuggestedMessage(header: String(localized: "Analyze the UI"), body: String(localized: "and suggest improvements"), category: .vision),
    SuggestedMessage(header: String(localized: "Describe the mood"), body: String(localized: "and artistic style of this image"), category: .vision),
    SuggestedMessage(header: String(localized: "Find text in image"), body: String(localized: "and translate it"), category: .vision),
]

// Data analysis prompts
let dataPrompts: [SuggestedMessage] = [
    SuggestedMessage(header: String(localized: "Create a chart"), body: String(localized: "to visualize this sales data"), category: .data),
    SuggestedMessage(header: String(localized: "Find patterns"), body: String(localized: "in this customer behavior dataset"), category: .data),
    SuggestedMessage(header: String(localized: "Calculate statistics"), body: String(localized: "mean, median, and standard deviation"), category: .data),
    SuggestedMessage(header: String(localized: "Build a dashboard"), body: String(localized: "KPIs for monthly reporting"), category: .data),
    SuggestedMessage(header: String(localized: "Clean this data"), body: String(localized: "remove duplicates and fix formatting"), category: .data),
    SuggestedMessage(header: String(localized: "Predict trends"), body: String(localized: "based on historical data"), category: .data),
    SuggestedMessage(header: String(localized: "Analyze CSV file"), body: String(localized: "and summarize key insights"), category: .data),
    SuggestedMessage(header: String(localized: "Create pivot table"), body: String(localized: "for quarterly sales analysis"), category: .data),
]

// Image generation prompts (for Draw Things)
let imageGenerationPrompts: [SuggestedMessage] = [
    SuggestedMessage(header: String(localized: "Generate: Cyberpunk cityscape"), body: String(localized: "neon lights, flying cars, rain, night, ultra detailed"), category: .imageGeneration),
    SuggestedMessage(header: String(localized: "Generate: Fantasy dragon"), body: String(localized: "majestic dragon, golden scales, mountain peak, sunset, epic fantasy art"), category: .imageGeneration),
    SuggestedMessage(header: String(localized: "Generate: Underwater palace"), body: String(localized: "crystal palace underwater, bioluminescent fish, coral reef, rays of sunlight"), category: .imageGeneration),
    SuggestedMessage(header: String(localized: "Generate: Space explorer"), body: String(localized: "astronaut on alien planet, two moons, purple sky, strange vegetation, cinematic"), category: .imageGeneration),
    SuggestedMessage(header: String(localized: "Generate: Steampunk inventor"), body: String(localized: "Victorian era workshop, brass gears, steam pipes, goggles, intricate machinery"), category: .imageGeneration),
    SuggestedMessage(header: String(localized: "Generate: Mystical forest"), body: String(localized: "enchanted forest, glowing mushrooms, fireflies, ancient trees, magical atmosphere"), category: .imageGeneration),
    SuggestedMessage(header: String(localized: "Generate: Robot companion"), body: String(localized: "cute robot pet, friendly design, LED eyes, futuristic home, warm lighting"), category: .imageGeneration),
    SuggestedMessage(header: String(localized: "Generate: Desert oasis"), body: String(localized: "hidden oasis, palm trees, crystal clear water, sand dunes, sunset golden hour"), category: .imageGeneration),
    SuggestedMessage(header: String(localized: "Generate: Northern lights cabin"), body: String(localized: "cozy cabin, aurora borealis, snowy landscape, warm fireplace glow, starry night"), category: .imageGeneration),
    SuggestedMessage(header: String(localized: "Generate: Floating islands"), body: String(localized: "sky islands connected by bridges, waterfalls, clouds, fantasy landscape, Studio Ghibli style"), category: .imageGeneration),
    SuggestedMessage(header: String(localized: "Generate: Samurai warrior"), body: String(localized: "traditional samurai armor, cherry blossoms, Japanese temple, dramatic pose, cinematic lighting"), category: .imageGeneration),
    SuggestedMessage(header: String(localized: "Generate: Crystal cave"), body: String(localized: "underground cave, glowing crystals, reflections, mysterious atmosphere, volumetric lighting"), category: .imageGeneration),
    SuggestedMessage(header: String(localized: "Generate: Vintage spaceship"), body: String(localized: "1950s retro sci-fi rocket, chrome details, planets in background, pulp art style"), category: .imageGeneration),
    SuggestedMessage(header: String(localized: "Generate: Magical library"), body: String(localized: "ancient library, floating books, spiral staircase, magical orbs, warm candlelight"), category: .imageGeneration),
    SuggestedMessage(header: String(localized: "Generate: Neon arcade"), body: String(localized: "80s arcade, neon signs, arcade machines, synthwave aesthetic, purple and pink lighting"), category: .imageGeneration),
    SuggestedMessage(header: String(localized: "Generate: Viking longship"), body: String(localized: "Norse longship, stormy sea, lightning, dramatic waves, epic maritime scene"), category: .imageGeneration),
    SuggestedMessage(header: String(localized: "Generate: Art nouveau portrait"), body: String(localized: "elegant woman, Mucha style, floral patterns, gold accents, decorative frame"), category: .imageGeneration),
    SuggestedMessage(header: String(localized: "Generate: Zen garden"), body: String(localized: "Japanese rock garden, raked sand patterns, bonsai tree, peaceful minimalist composition"), category: .imageGeneration),
    SuggestedMessage(header: String(localized: "Generate: Cosmic whale"), body: String(localized: "celestial whale swimming through space, nebula colors, stars, ethereal and surreal"), category: .imageGeneration),
    SuggestedMessage(header: String(localized: "Generate: Pirate treasure"), body: String(localized: "hidden treasure chest, tropical island beach, old map, golden coins, adventure scene"), category: .imageGeneration),
]

// Default prompts for backward compatibility
let randomPrompts = basicPrompts

// Function to get appropriate prompts based on available APIs and selected model
func getAvailablePrompts(useCloudModel: Bool, cloudProvider: ModelProvider?, hasVisionSupport: Bool = false, isNewConversation: Bool = true) -> [SuggestedMessage] {
    // For Draw Things, show only image generation prompts for new conversations
    if cloudProvider == .drawThings && isNewConversation {
        // Return a selection of image generation prompts
        return Array(imageGenerationPrompts.shuffled().prefix(8))
    }
    
    var availablePrompts = basicPrompts
    
    // If using cloud models, add more sophisticated prompts
    if useCloudModel {
        // Check if any cloud API is configured
        let hasOpenAI = KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey) != nil && !KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey)!.isEmpty
        let hasGrok = GrokCredentialResolver.hasCredentials()
        let hasAnthropic = KeychainManager.shared.getString(forKey: KeychainManager.anthropicAPIKey) != nil && !KeychainManager.shared.getString(forKey: KeychainManager.anthropicAPIKey)!.isEmpty
        let hasOllama = true // Ollama doesn't require API key
        
        if hasOpenAI || hasGrok || hasAnthropic || hasOllama {
            // Add coding prompts for all cloud providers
            availablePrompts.append(contentsOf: codingPrompts.shuffled().prefix(3))
            
            // Add research and creative prompts
            availablePrompts.append(contentsOf: researchPrompts.shuffled().prefix(2))
            availablePrompts.append(contentsOf: creativePrompts.shuffled().prefix(2))
            
            // Add math prompts especially for O1 models
            if cloudProvider == .openai && hasOpenAI {
                availablePrompts.append(contentsOf: mathPrompts.shuffled().prefix(3))
            } else {
                availablePrompts.append(contentsOf: mathPrompts.shuffled().prefix(1))
            }
            
            // Add data analysis prompts
            availablePrompts.append(contentsOf: dataPrompts.shuffled().prefix(2))
            
            // Add vision prompts if the model supports it
            if hasVisionSupport && (cloudProvider == .openai || cloudProvider == .anthropic || cloudProvider == .grok || cloudProvider == .ollama || cloudProvider == .openAICompatible || cloudProvider == .local) {
                availablePrompts.append(contentsOf: visionPrompts.shuffled().prefix(3))
            }
            
            // Always include at least one image generation prompt for text models that support both
            // This ensures users can discover image generation capabilities
            if cloudProvider != .drawThings {
                availablePrompts.append(contentsOf: imageGenerationPrompts.shuffled().prefix(1))
            }
        }
    }
    
    // Shuffle and return a diverse set
    return Array(availablePrompts.shuffled().prefix(15))
}

enum DataSource {
    static let messages: [Message] = [
        defaultMessage,
    ]
    static let AppStorePreviewMessages: [Message] = [
        defaultMessage,
        Message(content: "Who are you?", isCurrentUser: true),
        Message(content: "I'm an Al language model called Ari, here to assist and answer your questions to the best of my abilities. I'm designed to provide helpful and informative responses based on the input that you provide. Feel free to ask me anything!", isCurrentUser: false),
    ]
}

// MARK: - Screenshot automation (gated; inert in normal use)

/// App Store screenshot automation. When `-AriScreenshotMode` is passed (or the
/// `AriScreenshotMode` default is set), the app shows canned demo conversations
/// and never reads real/iCloud data, runs live MLX inference, or touches
/// Keychain/API keys. `-AriScreenshotScene <name>` selects the scene.
enum AriScreenshotMode {
    static let isActive: Bool = {
        ProcessInfo.processInfo.arguments.contains("-AriScreenshotMode")
            || UserDefaults.standard.bool(forKey: "AriScreenshotMode")
    }()

    /// True when the process is hosting an XCTest run. Under XCTest (especially
    /// on the simulator) the entitlement-/network-dependent launch services —
    /// CloudKit (CKContainer init traps without the iCloud container
    /// entitlement), remote-approval monitoring, and notification authorization
    /// — must be skipped exactly as they are for screenshot builds, or the test
    /// host crashes during bootstrap before any test runs.
    static let isRunningTests: Bool = {
        NSClassFromString("XCTestCase") != nil
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }()

    /// Launch must skip entitlement-/network-dependent services for both
    /// screenshot builds and XCTest hosts.
    static var skipsLaunchServices: Bool { isActive || isRunningTests }

    static var scene: String {
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-AriScreenshotScene"), i + 1 < args.count {
            return args[i + 1]
        }
        return UserDefaults.standard.string(forKey: "AriScreenshotScene") ?? "chat"
    }
}

/// Canned, entirely fictional demo conversations for screenshots.
enum AriDemoData {
    static func conversation(for scene: String) -> Conversation {
        var convo = Conversation()
        // The rig runs the REAL app in the owner's container, so anything read
        // from the store — including the last-used provider and model — is
        // the owner's. Demo conversations always claim Apple Intelligence.
        convo.selectedProvider = .appleIntelligence
        convo.selectedModel = "Apple Intelligence"
        switch scene {
        case "image":
            convo.title = String(localized: "Image Generation")
            convo.messages = [
                Message(content: "How can I help?", isCurrentUser: false),
                Message(content: String(localized: "Generate an image of an owl in a wizard outfit"), isCurrentUser: true),
                imageMessage(content: String(localized: "Image generated and saved successfully!"), asset: "demo-owl-wizard")
            ]
        case "vision":
            convo.title = String(localized: "Vision Input")
            convo.messages = [
                Message(content: "How can I help?", isCurrentUser: false),
                imageMessage(content: String(localized: "What is significant about this bird, what makes its species unique?"),
                             asset: "demo-barn-owl", isCurrentUser: true),
                Message(content: String(localized: "This is a Barn Owl (Tyto alba). A few things make it stand out:\n\n• Global range: one of the most widespread birds on Earth.\n• Heart-shaped facial disc that funnels faint sounds to its ears.\n• Silent flight: specialised feathers muffle the air so prey rarely hears it.\n• Voice: a long, eerie screech instead of a hoot.\n\nIt's also a famously effective natural rodent controller."),
                        isCurrentUser: false)
            ]
        case "gallery":
            // QA real-UI verification (sensitive-content gallery): materialize
            // a few distinct, recognizable numbered JPEGs into the generated-
            // images directory and reference them by plain filename so the
            // MediaStream gallery loads REAL files (not the bundle asset
            // scheme). With `-AriSensitiveDebugFlagAll` the analyzer flags every
            // item, driving the blurred/bulk-block/reveal flow deterministically.
            convo.title = String(localized: "Media Gallery")
            var messages: [Message] = [Message(content: String(localized: "Here are your images."), isCurrentUser: false)]
            for name in materializeDebugGalleryImages() {
                var m = Message(content: "", isCurrentUser: false)
                m.imageFilename = name
                messages.append(m)
            }
            convo.messages = messages
        default: // "chat" — fresh home state (greeting + suggestion chips)
            convo.title = "New Chat"
            convo.messages = [Message(content: "How can I help?", isCurrentUser: false)]
        }
        return convo
    }

    /// Writes 6 solid-color JPEGs with big number labels into the (non-private)
    /// GeneratedImages directory and returns their filenames. The number labels
    /// make the REVEALED pixels obviously the real image vs the smooth-blur
    /// shield. Only ever called for the "gallery" screenshot scene.
    private static func materializeDebugGalleryImages() -> [String] {
        #if canImport(UIKit)
        let dir = Storage.getURL(for: .cloud).appendingPathComponent("GeneratedImages", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let palette: [(String, UIColor)] = [
            ("sca-01", .systemRed), ("sca-02", .systemGreen),
            ("sca-03", .systemBlue), ("sca-04", .systemOrange),
            ("sca-05", .systemPurple), ("sca-06", .systemTeal)
        ]
        var names: [String] = []
        for (base, color) in palette {
            let filename = "\(base).jpg"
            names.append(filename)
            let url = dir.appendingPathComponent(filename)
            if FileManager.default.fileExists(atPath: url.path) { continue }
            let size = CGSize(width: 640, height: 640)
            let img = UIGraphicsImageRenderer(size: size).image { ctx in
                color.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
                let label = String(base.suffix(2)) as NSString
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.boldSystemFont(ofSize: 320),
                    .foregroundColor: UIColor.white
                ]
                let ts = label.size(withAttributes: attrs)
                label.draw(at: CGPoint(x: (size.width - ts.width) / 2,
                                       y: (size.height - ts.height) / 2),
                           withAttributes: attrs)
            }
            try? img.jpegData(compressionQuality: 0.9)?.write(to: url)
        }
        return names
        #else
        return []
        #endif
    }

    private static func imageMessage(content: String, asset: String, isCurrentUser: Bool = false) -> Message {
        var m = Message(content: content, isCurrentUser: isCurrentUser)
        // User-attached images render via the user-image path (getUserImageURLs);
        // AI-generated images via the generated-image path (getImageURL).
        if isCurrentUser {
            m.userImageFilename = "screenshot-asset://\(asset)"
        } else {
            m.imageFilename = "screenshot-asset://\(asset)"
        }
        return m
    }
}

/// Asset-catalog scheme used by screenshot demo data so canned images load from
/// the bundle instead of the documents directory. `LocalImageView` resolves it.
let ariScreenshotAssetScheme = "screenshot-asset"
