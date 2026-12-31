//
//  ChatView.swift
//  Ari
//
//  Fixed version with restored UI and functionality
//

import AVKit
import Combine
import SwiftUI
import WebKit
import MediaStream
import MillerKit
import MillerSuite
import UniformTypeIdentifiers
#if os(iOS)
import Speech
import AVFoundation
import UIKit
import QuickLook
#endif

#if canImport(AppKit)
import AppKit
#endif

import AVFoundation

// MARK: - Media gallery presentation guard

/// Guards MediaGalleryView presentation against the build-553 crash
/// (USER QA, crash log Ari-2026-06-11-180954): the MediaStream package
/// clamps its initial index with `min(max(0, initialIndex), count - 1)`,
/// which is -1 for an EMPTY item list, then traps subscripting
/// `mediaItems[currentIndex]` (MediaGalleryView.swift:350) while building
/// the slideshow controls. Ari must therefore never present the gallery
/// with zero items, and must clamp any persisted index against the
/// CURRENT item count (deletions can shrink the list under a stale
/// `lastViewedMediaIndex`).
enum MediaGalleryIndexPolicy {
    /// Safe initial index for presenting a gallery over `itemCount` items.
    /// nil → nothing can be presented (caller shows an empty state).
    static func initialIndex(storedIndex: Int?, itemCount: Int) -> Int? {
        guard itemCount > 0 else { return nil }
        return min(max(0, storedIndex ?? 0), itemCount - 1)
    }
}

// MARK: - Video Media Item for ChatView
// Defined here to avoid cross-file visibility issues
struct ChatViewVideoMediaItem: MediaItem {
    let id: UUID
    let type: MediaType = .video
    let filename: String
    let isPrivate: Bool
    let userPrompt: String?
    let modelName: String?

    init(id: UUID = UUID(), filename: String, isPrivate: Bool, userPrompt: String? = nil, modelName: String? = nil) {
        self.id = id
        self.filename = filename
        self.isPrivate = isPrivate
        self.userPrompt = userPrompt
        self.modelName = modelName
    }

    func loadImage() async -> PlatformImage? {
        // Generate thumbnail from video
        let videoURL = getVideoURL()
        guard FileManager.default.fileExists(atPath: videoURL.path) else { return nil }

        var urlToUse = videoURL
        // The decrypted copy exists only long enough to read one frame.
        defer { if urlToUse != videoURL { try? FileManager.default.removeItem(at: urlToUse) } }
        if isPrivate {
            if let data = try? Data(contentsOf: videoURL),
               let decrypted = try? EncryptionManager.shared.decrypt(data) {
                let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("thumb_\(UUID().uuidString).mp4")
                try? decrypted.write(to: tempURL, options: [.atomic, .completeFileProtection])
                urlToUse = tempURL
            } else {
                return nil
            }
        }

        let asset = AVURLAsset(url: urlToUse)
        let imageGenerator = AVAssetImageGenerator(asset: asset)
        imageGenerator.appliesPreferredTrackTransform = true

        do {
            let cgImage = try await imageGenerator.image(at: .zero).image
            #if canImport(UIKit)
            return UIImage(cgImage: cgImage)
            #elseif canImport(AppKit)
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            #endif
        } catch {
            return nil
        }
    }

    func loadVideoURL() async -> URL? {
        let videoURL = getVideoURL()
        guard FileManager.default.fileExists(atPath: videoURL.path) else { return nil }

        if isPrivate {
            if let data = try? Data(contentsOf: videoURL),
               let decrypted = try? EncryptionManager.shared.decrypt(data) {
                let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("video_\(UUID().uuidString).mp4")
                try? decrypted.write(to: tempURL, options: [.atomic, .completeFileProtection])
                return tempURL
            }
            return nil
        }
        return videoURL
    }

    func getAnimatedImageDuration() async -> TimeInterval? { nil }

    func getVideoDuration() async -> TimeInterval? {
        guard let url = await loadVideoURL() else { return nil }
        // Round 17: a private video is decrypted to a temp file for each call; this probe is done with it when it returns.
        defer { if isPrivate { try? FileManager.default.removeItem(at: url) } }
        let asset = AVURLAsset(url: url)
        if let duration = try? await asset.load(.duration) {
            return CMTimeGetSeconds(duration)
        }
        return nil
    }

    func getShareableItem() async -> Any? {
        await loadVideoURL()
    }

    func getCaption() async -> String? {
        if let prompt = userPrompt {
            if let model = modelName {
                return "\(prompt)\n\nModel: \(model)"
            }
            return prompt
        }
        return nil
    }

    func hasAudioTrack() async -> Bool {
        guard let url = await loadVideoURL() else { return false }
        defer { if isPrivate { try? FileManager.default.removeItem(at: url) } }
        let asset = AVURLAsset(url: url)
        if let tracks = try? await asset.loadTracks(withMediaType: .audio) {
            return !tracks.isEmpty
        }
        return false
    }

    private func getVideoURL() -> URL {
        let documentsURL = Storage.getURL(for: .cloud)
        let subdirectory = isPrivate ? "PrivateGeneratedVideos" : "GeneratedVideos"
        return documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(filename)
    }
}

/// Extension to gather all media items from a conversation
// MARK: - Negative prompt

/// Which field the composer is editing. The negative prompt is a TAB beside
/// the prompt, not a setting: it is part of what the user is asking for, and
/// changing it should be as quick as changing the prompt itself.
enum ComposerField: String, CaseIterable, Identifiable {
    case prompt
    case negative

    var id: String { rawValue }

    var title: String {
        switch self {
        case .prompt: return String(localized: "Prompt")
        case .negative: return String(localized: "Negative")
        }
    }
}

enum NegativePromptPolicy {

    /// Whether the model this conversation talks to takes a negative prompt —
    /// and so whether the composer shows the Prompt / Negative tabs at all.
    ///
    /// Only a model that makes pictures AND reads one qualifies:
    ///   - a picture conversation (an on-device picture model): yes;
    ///   - Draw Things: yes, unless the selected model is guidance-distilled
    ///     (FLUX.1) and ignores it — see `DrawThingsModelProfile.usesNegativePrompt`;
    ///   - every text model, including on-device and Apple Intelligence chat,
    ///     and the hosted image APIs (OpenAI, Grok, Gemini): no. A chat model
    ///     has no negative prompt, and the hosted image APIs have no such
    ///     parameter, so a tab there would promise something that cannot be sent.
    static func isSupported(
        provider: ModelProvider,
        makesPictures: Bool,
        drawThingsModelUsesNegativePrompt: Bool = true
    ) -> Bool {
        if makesPictures { return true }
        switch provider {
        case .drawThings:
            return drawThingsModelUsesNegativePrompt
        case .comfyUI, .localAI:
            // Both pass a negative prompt through (into the workflow's
            // negative text node, or LocalAI's negative_prompt field).
            return true
        case .local, .appleIntelligence, .openai, .grok, .gemini, .anthropic,
             .claudeAgent, .ollama, .openAICompatible, .bedrock:
            return false
        }
    }

    /// Whether the Draw Things model named by `selection` reads a negative
    /// prompt. An unrecognised model (not in the cached catalog yet) is given
    /// the benefit of the doubt: hiding the field on a model that does use it
    /// is the worse mistake.
    static func drawThingsModelUsesNegativePrompt(selection: String?) -> Bool {
        let catalog = DrawThingsGRPCClientV2.cachedCatalog()
        let resolved = catalog?.resolve(selection)
        return DrawThingsModelProfiles.profile(for: resolved)?.usesNegativePrompt ?? true
    }

    /// The value to SEND and record: trimmed, and nil rather than empty, so an
    /// untouched field never records "" as a deliberate choice.
    static func normalized(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// What the composer shows when a message is retried: the negative prompt
    /// that message actually used, falling back to the conversation's current
    /// one (older messages recorded none).
    static func restored(messageNegative: String?, conversationNegative: String?) -> String {
        normalized(messageNegative) ?? normalized(conversationNegative) ?? ""
    }
}

extension Conversation {
    /// The negative prompt this conversation generates against.
    ///
    /// Stored in `pictureOverrides` — the same field the Picture Settings
    /// sheet edits — so the composer's Negative tab and that sheet are two
    /// views of ONE value instead of two that disagree.
    var negativePromptOverride: String? {
        get { pictureOverrides?.negativePrompt }
        set {
            var overrides = pictureOverrides ?? PictureOverrides()
            overrides.negativePrompt = newValue
            pictureOverrides = overrides.isEmpty ? nil : overrides
        }
    }
}

extension Conversation {
    func getAllMediaItems() -> [any MediaItem] {
        // Check if running in preview environment
        let isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"

        // Return empty array in preview to avoid file system access issues
        guard !isPreview else {
            print("📸 Running in preview mode, returning empty media items")
            return []
        }

        var items: [any MediaItem] = []

        for (index, message) in messages.enumerated() {
            // Find the user prompt for generated images
            var userPrompt: String? = nil
            var modelName: String? = nil

            // For bot messages with images, look for the previous user message
            if !message.isCurrentUser && message.imageFilename != nil {
                // Find the most recent user message before this bot message
                for i in stride(from: index - 1, through: 0, by: -1) {
                    if messages[i].isCurrentUser {
                        userPrompt = messages[i].content
                        break
                    }
                }

                // Get model info from the message
                if let provider = message.generatedByProvider,
                   let model = message.generatedByModel {
                    modelName = ModelSelectionHelper.getDisplayName(for: model, provider: provider)
                }
            }

            if let imageFilename = message.imageFilename {
                let documentsURL = Storage.getURL(for: .cloud)
                let url = documentsURL
                    .appendingPathComponent(isPrivate ? "PrivateGeneratedImages" : "GeneratedImages")
                    .appendingPathComponent(imageFilename)

                // Check if file exists before checking if animated
                let isAnimated = FileManager.default.fileExists(atPath: url.path) && AnimatedImageHelper.isAnimatedImageFile(url)
                items.append(AriMessageMediaItem(
                    filename: imageFilename,
                    isPrivate: isPrivate,
                    isUserImage: false,
                    isAnimated: isAnimated,
                    userPrompt: userPrompt,
                    modelName: modelName
                ))
            }

            if let userImageFilename = message.userImageFilename {
                let documentsURL = Storage.getURL(for: .cloud)
                let url = documentsURL
                    .appendingPathComponent(isPrivate ? "PrivateUserImages" : "UserImages")
                    .appendingPathComponent(userImageFilename)

                // Check if file exists before checking if animated
                let isAnimated = FileManager.default.fileExists(atPath: url.path) && AnimatedImageHelper.isAnimatedImageFile(url)
                items.append(AriMessageMediaItem(
                    filename: userImageFilename,
                    isPrivate: isPrivate,
                    isUserImage: true,
                    isAnimated: isAnimated
                ))
            }

            if let userImageFilenames = message.userImageFilenames {
                let documentsURL = Storage.getURL(for: .cloud)
                for filename in userImageFilenames {
                    let url = documentsURL
                        .appendingPathComponent(isPrivate ? "PrivateUserImages" : "UserImages")
                        .appendingPathComponent(filename)

                    // Check if file exists before checking if animated
                    let isAnimated = FileManager.default.fileExists(atPath: url.path) && AnimatedImageHelper.isAnimatedImageFile(url)
                    items.append(AriMessageMediaItem(
                        filename: filename,
                        isPrivate: isPrivate,
                        isUserImage: true,
                        isAnimated: isAnimated
                    ))
                }
            }
        }

        print("📸 Gathered \(items.count) media items from conversation")
        return items
    }
}

/// Ari-specific MediaItem implementation for message images
struct AriMessageMediaItem: MediaItem {
    let id: UUID
    let type: MediaType
    let filename: String
    let isPrivate: Bool
    let isUserImage: Bool
    let userPrompt: String?
    let modelName: String?

    /// Cache key for disk persistence - based on filename for stable caching
    var diskCacheKey: String? {
        // Don't cache animated images (they lose animation data when saved as JPEG)
        guard type != .animatedImage else { return nil }
        // Use filename as the cache key base - it's unique per image
        return DiskThumbnailCache.shared.cacheKey(for: filename, modificationDate: nil)
    }

    /// Direct file URL for non-private images; nil for private (needs decryption via loadImageURL).
    var sourceURL: URL? {
        guard !isPrivate else { return nil }
        let url = getImageURL()
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    init(id: UUID = UUID(), filename: String, isPrivate: Bool, isUserImage: Bool = false, isAnimated: Bool = false, userPrompt: String? = nil, modelName: String? = nil) {
        self.id = id
        self.filename = filename
        self.isPrivate = isPrivate
        self.isUserImage = isUserImage
        self.type = isAnimated ? .animatedImage : .image
        self.userPrompt = userPrompt
        self.modelName = modelName
    }

    func loadImage() async -> PlatformImage? {
        // Verbose logging disabled - uncomment for debugging
        // print("🔍 [loadImage] Called for: \(filename), isPrivate: \(isPrivate)")

        // Check if running in preview environment
        let isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
        guard !isPreview else {
            print("📸 Running in preview mode, skipping image load")
            return nil
        }

        let url = getImageURL()
        // Verbose logging disabled - uncomment for debugging
        // print("🔍 [loadImage] URL: \(url.path)")

        // Check if file exists first, try iCloud download if needed
        if !FileManager.default.fileExists(atPath: url.path) {
            print("⚠️ [loadImage] File does not exist locally: \(url.path)")

            // Try to download from iCloud
            do {
                print("📥 [loadImage] Attempting iCloud download...")
                try FileManager.default.startDownloadingUbiquitousItem(at: url)

                // Wait up to 5 seconds for download
                for i in 1...10 {
                    if FileManager.default.fileExists(atPath: url.path) {
                        print("✅ [loadImage] iCloud download completed after \(i * 500)ms")
                        break
                    }
                    try await Task.sleep(nanoseconds: 500_000_000) // 0.5 seconds
                }

                // Final check
                guard FileManager.default.fileExists(atPath: url.path) else {
                    print("❌ [loadImage] File still unavailable after iCloud download attempt")
                    return nil
                }
            } catch {
                print("❌ [loadImage] iCloud download error: \(error)")
                return nil
            }
        }
        // Verbose logging disabled - file exists check
        // else {
        //     print("✅ [loadImage] File exists locally")
        // }

        do {
            let coordinator = NSFileCoordinator()
            var coordinatedURL: URL?
            var coordinationError: NSError?

            coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { newURL in
                coordinatedURL = newURL
            }

            guard coordinationError == nil, let fileURL = coordinatedURL else {
                print("⚠️ File coordination error: \(coordinationError?.localizedDescription ?? "unknown")")
                return nil
            }

            if isPrivate {
                guard let data = try? Data(contentsOf: fileURL) else {
                    print("⚠️ Failed to read encrypted image data from: \(fileURL.path)")
                    return nil
                }

                guard let decryptedData = try? EncryptionManager.shared.decrypt(data) else {
                    print("⚠️ Failed to decrypt image: \(filename)")
                    return nil
                }

                #if canImport(UIKit)
                guard let image = UIImage(data: decryptedData) else {
                    print("⚠️ Failed to create UIImage from decrypted data: \(filename)")
                    return nil
                }
                return image
                #elseif canImport(AppKit)
                guard let image = NSImage(data: decryptedData) else {
                    print("⚠️ Failed to create NSImage from decrypted data: \(filename)")
                    return nil
                }
                return image
                #endif
            } else {
                #if canImport(UIKit)
                guard let image = UIImage(contentsOfFile: fileURL.path) else {
                    print("⚠️ Failed to load UIImage from file: \(fileURL.path)")
                    return nil
                }
                return image
                #elseif canImport(AppKit)
                guard let image = NSImage(contentsOfFile: fileURL.path) else {
                    print("⚠️ Failed to load NSImage from file: \(fileURL.path)")
                    return nil
                }
                return image
                #endif
            }
        }
    }

    func loadVideoURL() async -> URL? {
        nil
    }

    func getAnimatedImageDuration() async -> TimeInterval? {
        guard type == .animatedImage else { return nil }

        let url = getImageURL()

        do {
            if isPrivate {
                guard let data = try? Data(contentsOf: url),
                      let decryptedData = try? EncryptionManager.shared.decrypt(data) else {
                    return nil
                }
                return await AnimatedImageHelper.getAnimatedImageDuration(from: decryptedData)
            } else {
                return await AnimatedImageHelper.getAnimatedImageDuration(from: url)
            }
        }
    }

    func getVideoDuration() async -> TimeInterval? {
        nil
    }

    func getShareableItem() async -> Any? {
        print("🔍 AriMessageMediaItem.getShareableItem() called for: \(filename)")
        let url = getImageURL()

        // Check if file exists
        guard FileManager.default.fileExists(atPath: url.path) else {
            print("⚠️ Image file does not exist for sharing: \(url.path)")
            return nil
        }

        do {
            let coordinator = NSFileCoordinator()
            var coordinatedURL: URL?
            var coordinationError: NSError?

            coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { newURL in
                coordinatedURL = newURL
            }

            guard coordinationError == nil, let fileURL = coordinatedURL else {
                print("⚠️ File coordination error: \(coordinationError?.localizedDescription ?? "unknown")")
                return nil
            }

            // Create a unique temporary file URL using UUID
            let tempDir = FileManager.default.temporaryDirectory
            let uniqueFilename = "\(UUID().uuidString)_\(filename)"
            let tempURL = tempDir.appendingPathComponent(uniqueFilename)

            print("🔍 Creating temp file: \(tempURL.path)")
            print("🔍 Original file: \(url.path)")
            print("🔍 Is private: \(isPrivate)")

            // For non-private images, copy to temp and share the file
            if !isPrivate {
                let data = try Data(contentsOf: fileURL)
                // Marked on the way out, so a generated picture shared from the
                // gallery carries its provenance even when it was stored before
                // marking existed. A user's own photo is left untouched.
                try (isUserImage ? data : InvisibleWatermark.markIfEnabled(data))
                    .write(to: tempURL, options: [.atomic, .completeFileProtection])

                // Verify the file was written
                guard FileManager.default.fileExists(atPath: tempURL.path) else {
                    print("⚠️ Failed to write temporary file for sharing")
                    return nil
                }

                print("✅ AriMessageMediaItem: Returning file URL: \(tempURL.path)")
                print("✅ File size: \(data.count) bytes")
                return tempURL
            }

            // For private (encrypted) images, decrypt and create temporary file
            guard let data = try? Data(contentsOf: fileURL),
                  let decryptedData = try? EncryptionManager.shared.decrypt(data) else {
                print("⚠️ Failed to decrypt image for sharing")
                return nil
            }

            // Write the decrypted data to temporary file, marked unless this
            // is one of the user's own pictures.
            try (isUserImage ? decryptedData : InvisibleWatermark.markIfEnabled(decryptedData))
                .write(to: tempURL, options: [.atomic, .completeFileProtection])

            // Verify the file was written
            guard FileManager.default.fileExists(atPath: tempURL.path) else {
                print("⚠️ Failed to write temporary decrypted file for sharing")
                return nil
            }

            print("✅ AriMessageMediaItem: Returning decrypted file URL: \(tempURL.path)")
            print("✅ File size: \(decryptedData.count) bytes")
            return tempURL
        } catch {
            print("⚠️ Failed to prepare file for sharing: \(error)")
            return nil
        }
    }

    func getCaption() async -> String? {
        // Skip caption generation for user images
        guard !isUserImage else {
            return nil
        }

        var prompt: String?
        var model: String?

        // Try reading from EXIF metadata first
        let imageURL = getImageURL()
        if FileManager.default.fileExists(atPath: imageURL.path) {
            // For non-private images, read EXIF directly
            if !isPrivate {
                prompt = ImageEncryptionHelper.shared.readUserPromptFromEXIF(imageURL: imageURL)
                model = ImageEncryptionHelper.shared.readModelNameFromEXIF(imageURL: imageURL)
            } else {
                // For private images, decrypt first then read EXIF
                if let decryptedData = try? ImageEncryptionHelper.shared.loadGeneratedImage(filename: filename, isPrivate: true) {
                    let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
                    try? decryptedData.write(to: tempURL, options: [.atomic, .completeFileProtection])
                    prompt = ImageEncryptionHelper.shared.readUserPromptFromEXIF(imageURL: tempURL)
                    model = ImageEncryptionHelper.shared.readModelNameFromEXIF(imageURL: tempURL)
                    try? FileManager.default.removeItem(at: tempURL)
                }
            }
        }

        // Fallback to stored userPrompt/modelName if EXIF reading failed
        if prompt == nil {
            prompt = userPrompt
            model = modelName
        }

        // Format caption
        if let prompt = prompt {
            let caption: String
            if let model = model {
                caption = "\(prompt)\n\nModel: \(model)"
            } else {
                caption = prompt
            }
            print("📝 AriMediaItem: Returning caption for \(filename): \(caption.prefix(50))...")
            return caption
        }

        print("📝 AriMediaItem: No caption for \(filename)")
        return nil
    }

    func hasAudioTrack() async -> Bool {
        false
    }

    /// Returns a file URL usable by MediaDownloadManager for caching.
    /// Non-private images return the on-disk URL directly via sourceURL, so this
    /// is only called for private items. Decrypts the encrypted file to a temporary
    /// location so the download manager can re-encrypt it with AriEncryptionProvider.
    func loadImageURL() async -> URL? {
        let url = getImageURL()
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard isPrivate else { return url }

        guard let data = try? Data(contentsOf: url),
              let decryptedData = try? EncryptionManager.shared.decrypt(data) else {
            print("⚠️ [loadImageURL] Failed to decrypt image: \(filename)")
            return nil
        }
        let ext = url.pathExtension.isEmpty ? "jpg" : url.pathExtension
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("gallery_img_\(UUID().uuidString).\(ext)")
        do {
            try decryptedData.write(to: tempURL, options: [.atomic, .completeFileProtection])
            return tempURL
        } catch {
            print("⚠️ [loadImageURL] Failed to write temp file: \(error)")
            return nil
        }
    }

    private func getImageURL() -> URL {
        // Use .cloud to get iCloud directory (same as where images are saved)
        let documentsURL = Storage.getURL(for: .cloud)
        let subdirectory: String

        if isUserImage {
            subdirectory = isPrivate ? "PrivateUserImages" : "UserImages"
        } else {
            subdirectory = isPrivate ? "PrivateGeneratedImages" : "GeneratedImages"
        }

        return documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(filename)
    }
}

// MARK: - Sensitive-content shield support for gallery media items
//
// USER QA (build 554): the gallery/slideshow surfaces must run the same
// sensitive-content pipeline as the chat bubbles. These conformances give
// SensitiveGalleryPolicy.wrap the per-item shield key (IDENTICAL to the
// chat-bubble key — the file URL string — so both surfaces share one
// session verdict cache and re-analysis is free) and the plaintext bytes
// the analyzer needs (private media decrypted in memory only).

extension AriMessageMediaItem: SensitiveShieldableMediaItem {
    var sensitiveShieldKey: String { getImageURL().absoluteString }

    func sensitivePlaintextData() async -> Data? {
        let url = getImageURL()
        guard let raw = try? Data(contentsOf: url) else { return nil }
        if isPrivate {
            return try? EncryptionManager.shared.decrypt(raw)
        }
        return raw
    }
}

extension ChatViewVideoMediaItem: SensitiveShieldableMediaItem {
    var sensitiveShieldKey: String { getVideoURL().absoluteString }

    /// Videos are analyzed through their poster frame (SCA is image-only).
    /// No poster → nil → the guard fails CLOSED for the whole video.
    func sensitivePlaintextData() async -> Data? {
        guard let poster = await loadImage() else { return nil }
        #if canImport(UIKit)
        return poster.jpegData(compressionQuality: 0.7)
        #elseif canImport(AppKit)
        guard let tiff = poster.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.7])
        #endif
    }
}

/// Dedicated subview for the in-flight MLX download status pill.
/// Owns its own @ObservedObject on the downloader singleton so download
/// progress publishes only re-render this small row, not the whole
/// ChatView body (which observes 7+ other singletons). Hiding when empty
/// returns EmptyView, so it costs nothing when no download is active.
struct MLXDownloadStatusPill: View {
    let openModelManagement: () -> Void
    @ObservedObject private var downloader = MLXModelDownloader.shared

    var body: some View {
        let _ = ChatModel.noteRebuild("ChatView")
        let downloads = downloader.activeDownloads.sorted(by: { $0.key < $1.key })
        if downloads.isEmpty {
            EmptyView()
        } else {
            Button(action: openModelManagement) {
                VStack(spacing: 4) {
                    ForEach(downloads, id: \.key) { entry in
                        row(modelName: entry.key, progress: entry.value)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    Capsule()
                        .fill(Color.accentColor.opacity(0.08))
                        .overlay(Capsule().stroke(Color.accentColor.opacity(0.18), lineWidth: 0.5))
                )
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func row(modelName: String, progress: Double) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 11))
                .foregroundColor(.accentColor)
            Text(modelName)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            ProgressView(value: progress)
                .progressViewStyle(.linear)
                .animation(.linear(duration: 0.6), value: progress)
                .frame(maxWidth: 140)
            Text(String(format: "%.1f%%", progress * 100))
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.secondary)
                .frame(width: 44, alignment: .trailing)
            if let bps = downloader.activeDownloadSpeeds[modelName], bps > 0 {
                Text(rateString(bps))
                    .font(.system(size: 9))
                    .foregroundColor(.secondary.opacity(0.7))
                    .frame(width: 60, alignment: .trailing)
            }
            Button {
                downloader.cancelDownload(modelName)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
        }
    }

    /// Pinned-MB/s display — keeps unit from bouncing B/s↔KB/s↔MB/s.
    func rateString(_ bps: Double) -> String {
        guard bps > 0, bps.isFinite else { return "" }
        let mb = bps / (1024.0 * 1024.0)
        if mb >= 100 { return String(format: "%.0f MB/s", mb) }
        if mb >= 1 { return String(format: "%.1f MB/s", mb) }
        return String(format: "%.2f MB/s", mb)
    }
}

/// Lock-protected boolean used to make sure only the FIRST candidate type
/// identifier in the folder-drop race actually adds the workspace.
/// Multiple `loadItem` callbacks may all resolve to the same directory at
/// roughly the same time (e.g. when a Finder drop advertises both
/// `public.file-url` and `public.folder`); compareAndSet returns true
/// exactly once, the rest become no-ops.
final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func compareAndSet() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !fired else { return false }
        fired = true
        return true
    }
}

/// Preference value used by the jump-to-bottom button. The bottom anchor of
/// the messages scroll view publishes its `maxY` in the scroll's local
/// coordinate space; the same coordinate space's known viewport height is
/// then compared. When the anchor sits below the visible area we know the
/// user has scrolled up and the jump button should appear.
private struct MessagesBottomVisiblePreferenceKey: PreferenceKey {
    static var defaultValue: Bool = true
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = nextValue()
    }
}

struct ChatView: View {
    @ObservedObject var chatModel: ChatModel = ChatModel.shared
    @ObservedObject var bot: Bot
    @StateObject var remoteCodeSessionMonitor = RemoteCodeSessionMonitor()
    @Environment(\.scenePhase) private var scenePhase
    // Conversation-level sensitive shield (ari.guards.convo-force-close):
    // observed so the blur recomputes as media is analyzed, the user reveals,
    // or age verification lands.
    @ObservedObject private var sensitiveGuard = SensitiveMediaGuard.shared

    init(_ bot: Bot) {
        self.bot = bot
    }

    @State private var inputText: String = ""
    /// The composer's negative-prompt field, edited from the Negative tab.
    /// Restored from / saved to the conversation, and recorded on every
    /// message it was sent with.
    @State private var negativeInputText: String = ""
    @State private var composerField: ComposerField = .prompt
    @State private var spokenText: String = ""
    @State private var spokenWordCount: Int = 0  // Track how many words we've already spoken
    /// The response text most recently flushed to TTS in full.
    ///
    /// There are two completion handlers: the streaming path flushes any
    /// remaining words and then resets `spokenWordCount` to 0, and
    /// `resetStateAfterBotFinishes` runs its own flush afterwards. With the
    /// counter already zeroed, its `dropFirst(spokenWordCount)` covered the
    /// WHOLE response — so every reply was spoken sentence-by-sentence and then
    /// read out again from the top. This records what has already been voiced so
    /// the second flush knows there is nothing left to say.
    @State private var lastFullySpokenResponse: String = ""
    /// Everything voiced for the CURRENT response, used by speak() to refuse
    /// text that has already been read aloud. Cleared when a new turn starts.
    @State private var spokenAccumulated: String = ""
    @State private var waitingForTTSToFinish: Bool = false
    @State private var isTTSSpeaking: Bool = false
    @AppStorage("TTS") private var TTS: Bool = false
    @AppStorage("UseSelectedModel") private var useSelectedModel: Bool = false
    @AppStorage("SelectedCloudProvider") private var selectedCloudProvider: ModelProvider = .local
    @AppStorage("AutoScroll") private var autoScroll: Bool = true
    @AppStorage("StartInConversationMode") private var startInConversationMode: Bool = false
    
    // Removed currentResponse and currentResponseID - using simple array-based approach
    @State private var selectedConversation: Conversation?
    @State private var isDrawerOpen = false
    @State private var loading = false
    @State private var presentedPrompts: [SuggestedMessage] = []
    @State private var confirmDelete: Bool = false
    @State private var lastUserQuery: String = ""
    @State private var responseTargetConversationID: UUID? = nil  // Track which conversation the response belongs to (DEPRECATED - use conversationBots)
    @State private var conversationBots: [UUID: Bot] = [:]  // Separate Bot instance for each parallel execution

    /// Something is running in any conversation, so the plans must not be offered now.
    private var isReplyingOrTalking: Bool {
        if bot.working || voiceManager.conversationMode { return true }
        return conversationBots.values.contains { $0.working }
    }

    @State private var conversationBotCancellables: [UUID: AnyCancellable] = [:]  // Combine subscriptions for streaming updates
    // NOTE: conversationsUsingLocalModel moved to ChatModel.shared for access from ContentView
    @State private var showingModelDownload = false
    @State private var showingAPISettings = false
    @State private var showingDocumentation = false
    @State private var showingStoryboards = false
    @State private var showingLiveCamera = false
    @State private var showingPhotoStudio = false
    @State private var showingSoundboard = false
    /// Screenshot scene only; people reach the showcase from the studios.
    @State private var showingShowcase = false
    /// Picture Settings… for one conversation. Presented on the value, never
    /// a Bool beside an optional (see the empty-sheet trap); attached outside
    /// the iOS-only block so the Mac presents it too.
    @State private var pictureSettingsTarget: PictureSettingsTarget?
    struct PictureSettingsTarget: Identifiable {
        let id: UUID
    }
    #if os(macOS)
    // Both of these open windows rather than sheets on the Mac; the booleans
    // above are what the iOS covers bind to.
    @Environment(\.openWindow) private var openWindow
    #endif
    // Support/rating lives on its own sheet rather than only at the bottom of
    // the API-key form: a user looking for "how do I contact the developer"
    // never thinks to scroll a thousand points of provider credentials.
    @State private var showingSupport = false
    #if os(iOS)
    /// The in-app browser sheet (iOS). macOS shows the browser in the
    /// code-session sidebar instead.
    @State private var showingBrowserSheet = false
    #endif
    @State private var showingPrivacyWarning = false
    @State private var pendingCloudProvider: ModelProvider = .openai
    @State private var pendingCloudModel = ""
    #if os(macOS)
    @State private var cameraWindowController: NSWindowController?
    @State private var cameraWindowDelegate: WindowDelegate?
    #endif
    @State private var showImageGenerationPrivacyWarning = false
    @State private var pendingImagePrompt = ""
    @State private var showCloudRequestPrivacyWarning = false
    @State private var pendingUserMessage = ""
    @State private var showRepeatPromptDialog = false
    @State private var repeatPromptMessage: Message? = nil
    @State private var repeatCount = 3.0
    @State private var isRepeating = false
    @State private var shouldStopRepeating = false
    @State private var repeatTargetConversationID: UUID? = nil  // Track which conversation repeat belongs to
    @State private var showTemplateConfirmDialog = false
    /// Payload for the template confirmation sheet.
    ///
    /// `.sheet(isPresented:)` builds its content from whatever the state held
    /// when the flag flipped, so setting the permutations and the flag in the
    /// same update showed a count of 0 on first present and the *previous*
    /// count afterwards. Carrying the data as the sheet's item makes the
    /// presentation and its contents one atomic change.
    struct TemplateConfirmation: Identifiable {
        let id = UUID()
        let permutations: [String]
        let originalText: String
        /// How many times to run the whole set (1 = once).
        var repeatCount: Int = 1
        /// The template as a toggleable tree, so the dialog can let the user
        /// switch parts of it off and watch the permutation count change.
        var tree: TemplateTree? = nil
    }
    @State private var templateConfirmation: TemplateConfirmation?
    @State private var templatePermutations: [String] = []
    @State private var originalTemplateText: String = ""  // Store original template for conversation history
    @State private var isExecutingTemplate = false
    @State private var shouldStopTemplate = false
    /// Conversations whose batch the user asked to stop. `shouldStopTemplate` is
    /// one Bool for the whole view, so stopping (or finishing) one conversation
    /// ended everyone else's batch too — which is why runs died after two or
    /// three turns once several conversations were queued.
    @State private var stoppedBatchConversations: Set<UUID> = []
    @State private var templateTargetConversationID: UUID? = nil  // Track which conversation template belongs to
    @State private var remoteDispatchTargetConversationID: UUID? = nil  // Track remote dispatch background execution target
    @State private var draftSaveTask: Task<Void, Never>? = nil  // Debounce draft prompt saves
    @State private var pendingIsImageRequest = false
    @State private var pendingIsVideoRequest = false
    @State private var showImageGenerationConfirmDialog = false
    @State private var pendingImageGenerationText = ""
    @State private var pendingImageGenerationTargetModel = ""
    @State private var skipKeywordImageDetection = false  // Skip re-detection after user chose "Continue with Text"
    @State private var forceImageConfirmation = false  // Force confirmation dialog on retry with images

    /// Remembers the image-vs-text answer per conversation so the dialog is not
    /// re-asked for every prompt. Keyed by conversation and tagged with the model
    /// the choice was made against — switching models is a real change of intent,
    /// so that re-asks, but repeating a prompt to the same model does not.
    struct ImageGenerationChoice: Equatable {
        var model: String
        var generateImage: Bool
    }
    @State private var rememberedImageChoice: [UUID: ImageGenerationChoice] = [:]
    @State private var hasShownPrivacyWarningThisSession = false
    @State private var hasUsedNonCloudModel = true  // Start as true to not show on first cloud use
    @State private var pendingPrivateConversationAuth: UUID? = nil  // Track if we need to re-authenticate for a private conversation

    // Parallel execution: Track which conversations are actively loading
    @State private var conversationsLoading: Set<UUID> = []
    private let maxParallelConversations = 8

    // Per-conversation queue of prompts the user submitted while the bot was already responding.
    // Each item drains automatically when the active response finishes.
    @State private var queuedPrompts: [UUID: [QueuedPromptItem]] = [:]
    /// A batch this conversation was running when the app closed, offered for
    /// resuming (see BatchCheckpoint.swift).
    @State private var interruptedBatch: PendingBatch?
    /// What "Retry Failed Prompts…" found, while its dialog is up.
    @State private var promptRetryPlan: PromptRetry.Plan?
    @State private var showingPromptRetryDialog = false
    @State private var promptRetryNotice: PromptRetry.Notice?
    /// Conversations whose repeat loop was stopped only because the app went to
    /// the background — an interruption to resume from, not a Stop.
    @State private var interruptedBatchConversations: Set<UUID> = []
    /// Whether the drawer's Archived section is open, for each list. Collapsed by default.
    @State private var archivedExpandedRegular = false
    @State private var archivedExpandedPrivate = false

    // Conversations whose in-flight run was started by the person at this
    // device — a direct submission, not a template/repeat permutation or a
    // dispatched prompt. DispatchGate reads THIS, not `conversationsLoading`:
    // an unattended local batch is no more entitled to the machine than a
    // dispatched one, and mirroring the whole loading set meant a single
    // template batch held every other conversation's queue for its entire run.
    @State private var interactiveConversations: Set<UUID> = []

    /// Conversations with prompts sitting in the DISPATCH queue, waiting for
    /// some device to run them. Spinner only.
    ///
    /// This used to be folded into `conversationsLoading`, which was a quiet
    /// disaster: that set means "a run is in flight HERE", and it is what
    /// `runBatchPrompt` waits on before submitting and what the parallel-run
    /// limit counts. Queueing a prompt for dispatch inserted the conversation
    /// and only a LOCAL bot finishing ever removed it — so on the device that
    /// dispatched the work (and never executed it) the flag was permanent, and
    /// every later batch in that conversation waited on it forever without ever
    /// reaching the scheduler. In the field that read as "this conversation
    /// never gets a turn", with the scheduler logs showing it never even asked.
    @State private var conversationsAwaitingDispatch: Set<UUID> = []

    /// A run is happening here, or somewhere, for this conversation — the one
    /// question the UI spinner actually wants answered.
    private func conversationShowsSpinner(_ conversationID: UUID) -> Bool {
        conversationsLoading.contains(conversationID)
            || conversationsAwaitingDispatch.contains(conversationID)
    }

    struct QueuedPromptItem: Identifiable, Equatable {
        let id: UUID
        var text: String
    }

    // NOTE: Template and repeat execution progress tracking moved to ChatModel
    // This ensures progress persists across view recreations during model reloads
    // Access via: chatModel.templateExecutionProgress, chatModel.pausedTemplateExecutions, etc.

    // Track model change attempts during queue execution
    @State private var showingQueueRunningWarning = false
    @State private var pendingModelSwitchProvider: ModelProvider?
    @State private var pendingModelSwitchModel: String?

    // Track local model change attempts while another conversation is using local model
    @State private var showingLocalModelInUseWarning = false
    @State private var pendingLocalModelSwitch: String?
    @State private var previousLocalModel: String = ""

    // Track provider busy dialog
    @State private var showingProviderBusyDialog = false
    @State private var busyProvider: ModelProvider? = nil
    @State private var busyConversationID: UUID? = nil // The conversation using the provider
    @State private var blockedConversationID: UUID? = nil // The conversation that got blocked
    @State private var blockedAction: BlockedAction? = nil // What action got blocked

    enum BlockedAction {
        case repeatPrompt(message: Message, count: Int)
        case templatePermutations(permutations: [String], originalText: String)
        case normalQuery(text: String)
    }

    @StateObject private var voiceManager = VoiceManager.shared
    @StateObject private var speechManager = SpeechManager()
    #if os(iOS)
    @State private var selectedImages: [UIImage] = []
    @State private var imageSourceType: ImageSourceType?
    @State private var showingImagePicker = false
    #else
    @State private var selectedImages: [NSImage] = []
    #endif
    @State private var showingQuickLook = false
    @State private var quickLookURL: URL?
    @State private var showingDocumentPicker = false
    @State private var showingDevicePickerSheet = false
    @State private var showingCodeSessionSheet = false
    /// Miller Suite: re-renders the gated menu labels when the entitlement changes.
    @ObservedObject private var ariSuite = AriSuite.shared
    /// macOS only: address bar text for the inline browser pane (legacy single-tab).
    @State private var inlineBrowserAddress: String = ""
    /// Whether the Code Session tools sidebar is visible (sections are tabbed inside).
    @State private var sidebarVisible: Bool = false
    @State private var expandedSidebarToolIDs: Set<UUID> = []
    @State private var showingSessionDiffs: Bool = false
    // CodeSessionManager is cross-platform — both macOS and iOS need the
    // observed object so the menu label can reflect "Active" / iOS toggles
    // can render correctly. Drag/drop feedback state remains macOS-only.
    @ObservedObject private var codeSessionManager = CodeSessionManager.shared
    @ObservedObject private var subAgentRegistry = SubAgentRegistry.shared
    @ObservedObject private var browserManager = SandboxedBrowserManager.shared
    @ObservedObject private var sidebarModel = CodeSessionSidebarModel.shared
    @ObservedObject private var browserTabs = BrowserTabStore.shared
    @ObservedObject private var terminalSessions = TerminalSessionStore.shared
    #if os(macOS)
    @State private var isDropTargeted = false
    @State private var codeSessionFeedbackMessage: String? = nil
    @State private var codeSessionFeedbackIsError = false
    #endif
    @ObservedObject private var dispatchRegistry = AriHelpersRegistry.shared
    /// NOT observed on purpose. SwiftUI invalidates a view whenever an
    /// ObservableObject it observes publishes — even if the body never reads
    /// it. Observing the dispatch processor here rebuilt the entire chat
    /// screen on every queue tick, which is what made the message list, the
    /// ellipsis menu and the MediaStream gallery flash and reset while a queue
    /// ran. The banner owns that observation now; see DispatchQueueBannerView.
    private let dispatchProcessor = DispatchQueueProcessor.shared
    @State private var attachedDocumentURLs: [URL] = []
    @State private var attachedDocumentContents: [(name: String, content: String)] = []
    @State private var showingExportFolderPicker = false
    @State private var showingAutoExportSettings = false
    @State private var isExportingImages = false
    @State private var shareItemURL: URL?
    @State private var showingShareFormatDialog = false
    @State private var imageGenerationHelper: ImageGenerationHelper?

    // Media Gallery
    @State private var showingMediaGallery = false
    /// Screenshot/QA automation: the scene router (`-AriScreenshotScene`) must
    /// fire exactly ONCE. This outer `.onAppear` re-runs every time the chat view
    /// re-appears (e.g. after a fullScreenCover like the media gallery dismisses);
    /// without this latch the router would re-open the gallery the instant the
    /// user dismisses it (ari.guards.gallery-cover-dismiss test artifact).
    @State private var didRouteScreenshotScene = false

    /// The picture Photo Studio opens with in screenshot mode: the bundled
    /// public-domain Grand Canyon sample, at a phone photo's size.
    private static func screenshotPicture() -> CGImage? {
        guard let url = Bundle.main.url(forResource: "showcase-grand_canyon", withExtension: "jpg"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048,
        ] as CFDictionary)
    }
    @State private var showMediaGrid = true
    @AppStorage("MediaGallery_SlideshowDuration") private var slideshowDuration: Double = 5.0

    // Template character escape dialog
    @State private var showingTemplateEscapeDialog = false
    @State private var unescapedTextToProcess = ""
    @State private var isProcessingPaste = false
    @State private var templateEscapeChoiceMadeForCurrentDraft = false

    @FocusState private var inputFocused: Bool
    @State private var scrollID = UUID()
    /// Round 18: which view instance owns the NotificationCenter observers it registered (a second macOS window must not remove the first one's).
    @State private var observerOwner = UUID()
    /// True when the bottom anchor of the messages scroll view is visible.
    /// Drives the floating "jump to bottom" button — hidden when at bottom,
    /// shown when scrolled up so the user can snap back to the latest
    /// message without manually flicking down through a long conversation.
    @State private var isAtScrollBottom: Bool = true
    @State private var isProcessingTranscription = false
    @State private var scrollDebounceWorkItem: DispatchWorkItem?
    private let synthesizer: AVSpeechSynthesizer = .init()
    
    @State private var availableOllamaModels: [String] = []
    /// Model ids last advertised by the user's OpenAI-compatible endpoint.
    @State private var availableCustomEndpointModels: [String] = []
    /// Every configured OpenAI-compatible endpoint, for the per-endpoint menus.
    @State private var customEndpoints: [CustomEndpoint] = []
    /// Draw Things models keyed by the file name the server expects; the display
    /// name is only for the menu.
    @State private var availableDrawThingsModels: [DrawThingsModel] = []
    @State private var availableBedrockModels: [BedrockModelInfo] = BedrockModelInfo.availableModels
    @AppStorage("SelectedDrawThingsModel") private var selectedDrawThingsModel = ""
    @AppStorage(ComfyUISettings.selectedModelKey) private var selectedComfyUIModel = ""
    @AppStorage(ComfyUISettings.serverURLKey) private var comfyUIServerURL = ""
    @AppStorage(ComfyUISettings.shapeKey) private var comfyUIShape = ""
    @AppStorage(LocalAISettings.selectedModelKey) private var selectedLocalAIModel = ""
    @AppStorage(LocalAISettings.serverURLKey) private var localAIServerURL = ""
    // Live Draw Things progress lives in DrawThingsProgressStore, not here:
    // reading it from this view's body re-rendered the whole chat on every
    // sampling step and dismissed any open menu.
    /// Repeat count to apply to the next templated submission, set from the
    /// send button's context menu before the confirmation sheet appears.
    @State private var pendingTemplateRepeatCount = 1
    /// When each conversation's template run started, for the banner ETA.
    @State private var templateRunStartedAt: [UUID: Date] = [:]
    /// Rotation state for single-slot backends, so the UI can show whose turn
    /// it is and how long this conversation has to wait.
    /// Not observed — see `dispatchProcessor`.
    private let runScheduler = LocalRunScheduler.shared
    /// Progress reported by whichever device is executing a dispatched prompt.
    /// Not observed — see `dispatchProcessor`.
    private let imageProgressSync = ImageProgressSync.shared
    @State private var downloadedModels: [String] = []
    @State private var isMainMenuOpen = false
    @State private var lastModelRefreshTime = Date()
    @State private var modelRefreshTimer: Timer?
    @State private var isRefreshingModels = false
    @State private var selectedConversationTab: ConversationTab = .regular

    enum ConversationTab {
        case regular
        case private_
    }
    
    // MARK: - AppStorage for Models
    @AppStorage("SelectedLocalModel") private var selectedLocalModel = "gemma-4-e2b-it-4bit"
    @AppStorage("SelectedOpenAIModel") private var selectedOpenAIModel = "gpt-5.5"
    @AppStorage("SelectedGrokModel") private var selectedGrokModel = "grok-4.5"
    @AppStorage("SelectedAnthropicModel") private var selectedAnthropicModel = "claude-sonnet-5"
    // CLI aliases rather than API ids — see CloudModelClient.claudeAgentModels.
    @AppStorage("SelectedClaudeAgentModel") private var selectedClaudeAgentModel = "sonnet"
    @AppStorage("AutoSelectClaudeAgent") private var autoSelectClaudeAgent = false
    @AppStorage("SelectedGeminiModel") private var selectedGeminiModel = ModelSelectionHelper.geminiDefaultChatModel
    @AppStorage("SelectedOllamaModel") private var selectedOllamaModel = "llama3.2"
    @AppStorage(CustomEndpointSettings.selectedModelKey) private var selectedCustomEndpointModel = ""
    @AppStorage("SelectedBedrockModel") private var selectedBedrockModel = "anthropic.claude-sonnet-5-5"
    @AppStorage("AutoSelectOpenAI") private var autoSelectOpenAI = false
    @AppStorage("AutoSelectGrok") private var autoSelectGrok = false
    @AppStorage("AutoSelectAnthropic") private var autoSelectAnthropic = false
    @AppStorage("AutoSelectGemini") private var autoSelectGemini = false

    // Video generation settings
    @AppStorage("VeoAspectRatio") private var veoAspectRatio = "16:9"
    @AppStorage("VeoResolution") private var veoResolution = "720p"
    @AppStorage("VeoDuration") private var veoDuration = 8
    @AppStorage("GrokVideoAspectRatio") private var grokVideoAspectRatio = "16:9"
    @AppStorage("GrokVideoResolution") private var grokVideoResolution = "720p"
    @AppStorage("GrokVideoDuration") private var grokVideoDuration = 5

    // OpenAI image generation settings
    @AppStorage("ImageGeneration_Size") private var imageGenSize = "1024x1024"
    @AppStorage("ImageGeneration_Quality") private var imageGenQuality = "auto"

    // Draw Things image generation settings
    @AppStorage("DrawThings_Steps") private var dtSteps = 20
    @AppStorage("DrawThings_GuidanceScale") private var dtGuidanceScale = 7.0
    @AppStorage("DrawThings_Width") private var dtWidth = 1024
    @AppStorage("DrawThings_Height") private var dtHeight = 1024
    @AppStorage("DrawThings_Seed") private var dtSeed = -1
    @AppStorage("DrawThings_Sampler") private var dtSampler = 0
    /// How far an attached image gets reworked (only used for image-to-image).
    @AppStorage("DrawThings_Strength") private var dtStrength = 0.65
    @AppStorage("DrawThings_NumFrames") private var dtNumFrames = 1
    @AppStorage("DrawThings_FPS") private var dtFPS = 16
    /// Hands the sampler, shift, resolution and the rest back to the pickers.
    /// Off by default: a model's own published configuration beats whatever was
    /// last chosen for a different one.
    @AppStorage("DrawThings_AdvancedSettings") private var dtAdvanced = false
    /// Empty means "whatever this model is happiest at".
    @AppStorage("DrawThings_Aspect") private var dtAspect = ""

    // Gemini image generation settings
    @AppStorage("GeminiImage_AspectRatio") private var geminiImageAspectRatio = "1:1"
    @AppStorage("GeminiImage_Size") private var geminiImageSize = "1K"
    @AppStorage("GeminiImage_PersonGeneration") private var geminiImagePersonGeneration = "ALLOW_ADULT"

    // Grok image generation settings
    @AppStorage("GrokImage_AspectRatio") private var grokImageAspectRatio = "auto"
    @AppStorage("GrokImage_Resolution") private var grokImageResolution = "1k"

    private var codeSessionPlaceholder: String {
        (codeSessionManager.isActive && codeSessionManager.activeConversationID == chatModel.current?.id)
            ? String(localized: "Ask Ari about your code...")
            : String(localized: "Ask Ari anything...")
    }

    private var shouldShowSuggestedPrompts: Bool {
        let hasUserMessages = chatModel.current?.messages.contains { $0.isCurrentUser } ?? false
        return chatModel.current?.messages.count == 1 && inputText.isEmpty && selectedImages.isEmpty && !hasUserMessages
    }

    /// The view's own content plus the first half of its modifier chain.
    /// Split from `body` purely for the type checker: inline, the full chain
    /// is more than the constraint solver will attempt, and it fails with
    /// "unable to type-check this expression in reasonable time".
    /// First third of the chain. Three-way split, not two: the constraint
    /// solver gave up again on the halved version.
    private var bodyBase: some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottomLeading) {
                #if os(macOS)
                // When a code session is active for THIS conversation, split
                // the workspace: chat on the leading edge, a drag-to-resize
                // sidebar on the trailing edge containing the sandboxed
                // browser + live tool-call list. Native NSSplitView via
                // SwiftUI's HSplitView so the divider is real and persistent
                // across launches.
                let sessionActive = codeSessionManager.isActive
                    && codeSessionManager.activeConversationID == chatModel.current?.id
                if sessionActive && sidebarVisible {
                    HSplitView {
                        VStack(spacing: 0) {
                            headerView.zIndex(2.0)
                            messagesScrollView.zIndex(1.0)
                            if shouldShowSuggestedPrompts {
                                suggestedPromptsView.zIndex(1.0)
                            }
                            mlxDownloadStatusBar.zIndex(2.0)
                            dispatchQueueStatusBar.zIndex(2.0)
                            inputSection.zIndex(2.0)
                        }
                        .frame(minWidth: 440, idealWidth: 720)
                        // Whole chat column accepts folder drops — adding an
                        // additional workspace to the running session is the
                        // common case once one is already active.
                        .onDrop(of: [.fileURL, .folder], isTargeted: nil) { providers in
                            _ = handleDroppedItems(providers)
                            return true
                        }

                        codeSessionSidebar
                            .frame(minWidth: 320, idealWidth: 460, maxWidth: 900)
                    }
                } else {
                    VStack(spacing: 0) {
                        headerView.zIndex(2.0)
                        messagesScrollView.zIndex(1.0)
                        if shouldShowSuggestedPrompts {
                            suggestedPromptsView.zIndex(1.0)
                        }
                        mlxDownloadStatusBar.zIndex(2.0)
                        dispatchQueueStatusBar.zIndex(2.0)
                        inputSection.zIndex(2.0)
                    }
                    // No session yet — let the user drop a folder anywhere
                    // on the chat to start one. Eliminates the trap where
                    // the only drop target was the tiny input field area.
                    .onDrop(of: [.fileURL, .folder], isTargeted: nil) { providers in
                        _ = handleDroppedItems(providers)
                        return true
                    }
                }
                #else
                // ari.guards.convo-cover-navigation (build 569): REAL hit-test
                // fix for "the sensitive cover eats the header taps".
                //
                // ROOT CAUSE (build 567 regression): the cover was installed as
                // `.overlay { … }` ON the chat-content VStack that ALSO contains
                // `headerView`. A SwiftUI `.overlay` is UNCONDITIONALLY above its
                // content in z-order, so the cover sat on top of the header. The
                // `topInteractivePassthrough` band only made the cover's
                // *touch-absorbing* Rectangle inset from the top — it could not
                // lift the header above the cover, so real taps still landed on
                // the cover's material layers (the prior `isHittable` XCUITest
                // only proved the a11y frame was exposed, NOT that a tap reached
                // the button — hence the "fixed" claim was false on device).
                //
                // FIX: the header is now a SEPARATE sibling of the cover in the
                // outermost ZStack, drawn at a HIGHER zIndex than the cover. The
                // cover overlays ONLY the scroll/input content (a header-height
                // top inset keeps the blur full-bleed under the bar visually),
                // and the live `headerView` floats ABOVE it — so a tap on the
                // new-conversation / menu / drawer buttons genuinely reaches the
                // button, never the cover. The cover still sits BELOW the drawer
                // scrim (1.5) and drawer (3.0), so opening the drawer to switch
                // conversations works too. No auto-dismiss: the cover stays until
                // the user reveals (if of age) or navigates away themselves.
                // Header occupies a fixed 68pt (.frame(height:60)+.padding(.top:8))
                // below the top safe-area inset, exactly as the inline header did.
                // The cover's touch-absorbing band is inset by that full distance
                // so it never overlaps the floating header's hit region.
                let headerInset = geometry.safeAreaInsets.top + 68
                VStack(spacing: 0) {
                    // Reserve the header's vertical space WITHOUT the interactive
                    // header here — the real, tappable header is layered above the
                    // cover below. The blur paints full-bleed up under this band.
                    Color.clear
                        .frame(height: 68)
                        .allowsHitTesting(false)
                    messagesScrollView
                        .zIndex(1.0)
                    if shouldShowSuggestedPrompts {
                        suggestedPromptsView.zIndex(1.0)
                    }
                    mlxDownloadStatusBar.zIndex(2.0)
                    dispatchQueueStatusBar.zIndex(2.0)
                    inputSection.zIndex(2.0)
                }
                // The cover overlays the content stack (full-bleed blur) but the
                // header is NOT part of this stack, so the cover can never sit
                // above the header in z-order. topInteractivePassthrough still
                // insets the touch-absorbing band so even the cover's own layer
                // never grabs a tap meant for the header.
                .conversationSensitiveShield(
                    conversationID: chatModel.current?.id ?? UUID(),
                    flaggedSensitive: currentConversationFlaggedSensitive,
                    topInteractivePassthrough: headerInset
                )
                .zIndex(0.0)

                // Live, fully-interactive header layered ABOVE the cover. Because
                // this is a distinct ZStack child at a higher zIndex than the
                // cover (0.0) — and below the drawer scrim (1.5)/drawer (3.0) —
                // real taps on its buttons win the hit-test over the blur cover.
                VStack(spacing: 0) {
                    headerView
                    Spacer(minLength: 0)
                }
                .zIndex(1.0)
                #endif
                
                // Status bar background fade for iOS only
                #if os(iOS)
                VStack {
                    LinearGradient(
                        gradient: Gradient(stops: [
                            .init(color: Color(.systemBackground), location: 0.0),
                            .init(color: Color(.systemBackground).opacity(0.8), location: 0.3),
                            .init(color: Color.clear, location: 1.0)
                        ]),
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: geometry.safeAreaInsets.top)
                    .ignoresSafeArea(.all, edges: .top)
                    
                    Spacer()
                }
                .zIndex(1.5)
                .allowsHitTesting(false)
                #endif
                
                if isDrawerOpen {
                    Color.black.opacity(0.3).zIndex(1.5)
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation {
                                isDrawerOpen = false
                            }
                        }
                    
                    drawerView(geometry: geometry).zIndex(3.0)
                }
            }
            // ari.guards.convo-blur-cohesion: the iOS sensitive cover is now
            // installed on the chat-content VStack above (so the drawer renders
            // over it and the header buttons stay tappable). It is intentionally
            // NOT on this outermost ZStack — doing so blocked the custom header
            // buttons (build 563 regression) and would also cover the drawer.
        }
        // Mirror the INTERACTIVE in-flight set into the dispatch gate: one
        // wiring point, and the gate (not the view) decides whether dispatched
        // work yields. Batch runs are deliberately excluded — see
        // `interactiveConversations`.
        .onChange(of: interactiveConversations) { _, now in
            DispatchGate.shared.loadingConversations = now
        }
        .onAppear {
            // Screenshot automation: route to the requested scene once the UI settles.
            // Sheets/drawer are driven by their existing @State so the real views render.
            if AriScreenshotMode.isActive && !didRouteScreenshotScene {
                didRouteScreenshotScene = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    switch AriScreenshotMode.scene {
                    case "sidebar":          isDrawerOpen = true
                    case "model-management": showingModelDownload = true
                    #if DEBUG
                    case "picture-models":
                        // QA: two tiny synthetic checkpoints, one copied and
                        // one referenced, then the Local Models page.
                        Task {
                            await LocalDiffusion.seedUITestCheckpoints()
                            showingModelDownload = true
                        }
                    case "picture-model-menu":
                        // QA: two picture models to choose between in the
                        // cog menu; the chat itself stays on screen.
                        Task { @MainActor in LocalDiffusion.seedUITestCoreMLModels() }
                    #endif
                    case "api-settings":     showingAPISettings = true
                    #if os(iOS)
                    case "browser":          showingBrowserSheet = true
                    case "showcase":         showingShowcase = true
                    #endif
                    // On the Mac these three are windows of their own, but a
                    // capture is one frame of the app's windows cropped to the
                    // largest, so a separate window would be cut at the main
                    // window's edges. In screenshot mode they are sheets.
                    case "photo-studio":
                        if let sample = Self.screenshotPicture() {
                            PhotoStudioCoordinator.shared.open(sample) { _ in }
                        }
                        showingPhotoStudio = true
                    case "film-studio":
                        StoryboardStore.shared.seedScreenshotFilm()
                        showingStoryboards = true
                    case "live-camera":      showingLiveCamera = true
                    case "paywall":          AriSuite.shared.paywallRequestedFor = .mcpClient
                    case "gallery":          // QA: open the media gallery grid
                        showMediaGrid = true
                        showingMediaGallery = true
                    default:                 break // chat / image / vision render inline
                    }
                }
            }

            #if DEBUG
            // QA hook (ari.guards.convo-force-close): -AriForceSensitiveConvo
            // stubs the analyzer verdict so the iOS sim can verify the
            // blur-in-place flow without real sensitive media. Inert in release.
            if ProcessInfo.processInfo.arguments.contains("-AriForceSensitiveConvo") {
                SensitiveMediaGuard.shared.forceConversationSensitiveForTesting = true
            }
            #endif

            // ChatModel loads automatically in init, don't reload here
            setupInitialState()
            setupVoiceManager()
            setupLiveLook()
            // A launch that asked for the camera — from the Lock Screen, the
            // Action Button or Siri — gets it as soon as there is an interface
            // to put it in.
            if LiveLookLaunch.takePending() { presentLiveLook() }

            // Start remote dispatch monitoring
            dispatchRegistry.start()
            dispatchProcessor.startMonitoring()

            // Round 17: onAppear fires again (after a cover dismisses, after the view is rebuilt) and these observers were never removed, so each
            // appearance added another set and every CloudKit signal ran the merge k times. One set, always the latest copy of this view.
            ChatViewObservers.shared.removeAll(owner: observerOwner)
            // Observe CloudKit code session signals for near-instant sync
            // Fast path: extract embedded payload from notification userInfo
            ChatViewObservers.shared.add(owner: observerOwner, NotificationCenter.default.addObserver(
                forName: .cloudKitCodeSessionSignal,
                object: nil,
                queue: .main
            ) { notification in
                // `[weak remoteCodeSessionMonitor]` was never weak: ChatView is a
                // struct, so this closure captures a copy that already holds the
                // monitor strongly. Swift 6 flags the contradiction.
                let payloadData = notification.userInfo?["payloadData"] as? Data
                MainActor.assumeIsolated {
                    remoteCodeSessionMonitor.handleCodeSessionSignal(payloadData: payloadData)
                }
            })

            // A remote device rewrote a conversation's sync file. Merge it now
            // rather than waiting up to 3s for the dispatch poll — and, more to
            // the point, so it happens at all when the poll timer is suspended.
            ChatViewObservers.shared.add(owner: observerOwner, NotificationCenter.default.addObserver(
                forName: .cloudKitConversationSyncSignal,
                object: nil,
                queue: .main
            ) { notification in
                // Same as above — chatModel is ChatModel.shared, a singleton held
                // strongly by the captured struct regardless.
                guard let contextID = notification.userInfo?["contextID"] as? String,
                      let conversationID = UUID(uuidString: contextID) else { return }
                MainActor.assumeIsolated {
                    _ = self.mergeConversationSyncFile(
                        conversationID: conversationID,
                        assumePrivate: false,
                        chatModel: chatModel
                    )
                }
            })

            #if os(macOS)
            // Agentic loop just called browser_open → reveal the Browser
            // panel in the sidebar so the user can follow what the bot is
            // looking at. NotificationCenter (vs an inline .onReceive
            // modifier) keeps the body's modifier chain inside the
            // SwiftUI type-checker's complexity budget.
            ChatViewObservers.shared.add(owner: observerOwner, NotificationCenter.default.addObserver(
                forName: .ariAgentOpenedBrowser,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    handleAgentOpenedBrowser()
                }
            })
            // Shell streaming started → reveal Terminal panel (agent primary session).
            ChatViewObservers.shared.add(owner: observerOwner, NotificationCenter.default.addObserver(
                forName: TerminalConsole.activityNotification,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    if codeSessionManager.isActive {
                        sidebarVisible = true
                        sidebarModel.focusTerminal()
                        if let primary = terminalSessions.sessions.first(where: {
                            $0.console === TerminalConsole.shared
                        }) {
                            terminalSessions.select(primary.id)
                        }
                    }
                }
            })
            #endif

            // Wire up the dispatch execution callback
            dispatchProcessor.onExecutePrompt = { queuedPrompt, conversationID in
                return await self.executeRemotePrompt(queuedPrompt, conversationID: conversationID)
            }

            // Wire up remote completion callback — reload conversation when a prompt
            // this device sent finishes on a remote device
            dispatchProcessor.onRemotePromptCompleted = { completedPrompt in
                guard let conversationID = completedPrompt.conversationID else { return }
                print("📥 Remote prompt completed for conversation \(conversationID)")

                // A FAILED prompt has no result, and everything below is gated on
                // one — so a failure used to append nothing at all and the
                // caller simply never heard back. Surface the reason instead:
                // the executing device already wrote one, and silence is the
                // worst possible rendering of it.
                if completedPrompt.status == .failed, completedPrompt.result == nil {
                    let reason = completedPrompt.error ?? String(localized: "The remote device couldn't complete this request.")
                    var failure = Message(content: "❌ \(reason)", isCurrentUser: false)
                    if let providerRaw = completedPrompt.selectedProvider,
                       let provider = ModelProvider(rawValue: providerRaw) {
                        failure.generatedByProvider = provider
                    }
                    failure.generatedByModel = completedPrompt.selectedModel
                    failure.dispatchPromptID = completedPrompt.id
                    // The prompt itself goes in too unless it is already waiting
                    // for this reply. Only the first prompt of a dispatched batch
                    // is posted up front, so the error used to land with nothing
                    // saying what had failed, and nothing to retry it from.
                    let stored = (chatModel.conversations.first(where: { $0.id == conversationID })
                        ?? chatModel.privateConversations.first(where: { $0.id == conversationID }))?.messages ?? []
                    let promptIsWaiting = stored.last.map { $0.isCurrentUser && $0.content == completedPrompt.prompt } ?? false
                    if !promptIsWaiting,
                       !stored.contains(where: { $0.isCurrentUser && $0.dispatchPromptID == completedPrompt.id }) {
                        var promptMessage = Message(content: completedPrompt.prompt, isCurrentUser: true)
                        promptMessage.dispatchPromptID = completedPrompt.id
                        promptMessage.negativePrompt = completedPrompt.drawThingsSettings?.negativePrompt
                        chatModel.appendMessage(promptMessage, toConversationID: conversationID)
                    }
                    chatModel.appendMessage(failure, toConversationID: conversationID)
                    return
                }

                // PRIMARY: Reconstruct messages locally from QueuedPrompt data
                // This is instant and doesn't depend on iCloud sync at all
                if let resultText = completedPrompt.result {
                    print("📥 Reconstructing messages locally from QueuedPrompt data")

                    // Find the conversation in the correct array
                    var conversationIndex: Int?
                    var isPrivate = completedPrompt.isPrivateConversation
                    if isPrivate {
                        if let idx = chatModel.privateConversations.firstIndex(where: { $0.id == conversationID }) {
                            conversationIndex = idx
                        }
                    } else {
                        if let idx = chatModel.conversations.firstIndex(where: { $0.id == conversationID }) {
                            conversationIndex = idx
                        }
                    }
                    // Fallback: check the other array in case it ended up there
                    if conversationIndex == nil {
                        if let idx = chatModel.conversations.firstIndex(where: { $0.id == conversationID }) {
                            conversationIndex = idx
                            isPrivate = false
                        } else if let idx = chatModel.privateConversations.firstIndex(where: { $0.id == conversationID }) {
                            conversationIndex = idx
                            isPrivate = true
                        }
                    }

                    if let idx = conversationIndex {
                        // Build the AI response message with image/video info
                        var aiMessage = Message(content: resultText, isCurrentUser: false)

                        // Set imageFilename from the iCloud-synced filename (primary for cross-device)
                        if let imgFilename = completedPrompt.resultImageFilename {
                            aiMessage.imageFilename = imgFilename
                        }
                        // Set remoteImageURL only if it's a publicly accessible URL
                        if let imageURLString = completedPrompt.resultImageURL,
                           imageURLString.hasPrefix("http") {
                            aiMessage.remoteImageURL = URL(string: imageURLString)
                        }
                        if let videoFilenameString = completedPrompt.resultVideoURL {
                            aiMessage.videoFilename = videoFilenameString
                        }
                        // Tag with model info from the completed prompt
                        if let providerRaw = completedPrompt.selectedProvider,
                           let provider = ModelProvider(rawValue: providerRaw) {
                            aiMessage.generatedByProvider = provider
                        }
                        aiMessage.generatedByModel = completedPrompt.selectedModel

                        // Made on another device: this one's auto-export
                        // still applies. Waits for the file to sync.
                        let arrived = GeneratedMedia.items(in: [aiMessage], isPrivate: isPrivate)
                        let isPrivateResult = isPrivate
                        Task.detached(priority: .utility) {
                            for media in arrived {
                                await AutoExporter.exportWhenAvailable(
                                    media, isPrivate: isPrivateResult, conversationID: conversationID)
                            }
                        }

                        // Get a reference to the messages array
                        let messages: [Message]
                        if isPrivate {
                            messages = chatModel.privateConversations[idx].messages
                        } else {
                            messages = chatModel.conversations[idx].messages
                        }

                        aiMessage.dispatchPromptID = completedPrompt.id

                        // Locate this prompt's place in the conversation by ID
                        // first, falling back to a text match only for messages
                        // that predate the ID (or came from the streaming path).
                        //
                        // Matching on prompt TEXT is only correct while every
                        // prompt in a run is distinct. A repeat run is N copies
                        // of one string by construction, so the text search
                        // always landed on the FIRST repeat's message and every
                        // later result overwrote the same answer — a repeat of
                        // 12 produced one image, not twelve.
                        let promptText = completedPrompt.prompt
                        var alreadySynced = false
                        var userMessagePreAppended = false

                        @MainActor func applyResult(at aiIndex: Int) {
                            if isPrivate {
                                chatModel.privateConversations[idx].messages[aiIndex].content = resultText
                                chatModel.privateConversations[idx].messages[aiIndex].dispatchPromptID = completedPrompt.id
                                if let fn = aiMessage.imageFilename {
                                    chatModel.privateConversations[idx].messages[aiIndex].imageFilename = fn
                                }
                                if let url = aiMessage.remoteImageURL {
                                    chatModel.privateConversations[idx].messages[aiIndex].remoteImageURL = url
                                }
                                if let vfn = aiMessage.videoFilename {
                                    chatModel.privateConversations[idx].messages[aiIndex].videoFilename = vfn
                                }
                            } else {
                                chatModel.conversations[idx].messages[aiIndex].content = resultText
                                chatModel.conversations[idx].messages[aiIndex].dispatchPromptID = completedPrompt.id
                                if let fn = aiMessage.imageFilename {
                                    chatModel.conversations[idx].messages[aiIndex].imageFilename = fn
                                }
                                if let url = aiMessage.remoteImageURL {
                                    chatModel.conversations[idx].messages[aiIndex].remoteImageURL = url
                                }
                                if let vfn = aiMessage.videoFilename {
                                    chatModel.conversations[idx].messages[aiIndex].videoFilename = vfn
                                }
                            }
                        }

                        // Exact: a message already carrying this prompt's id.
                        if let taggedIndex = messages.lastIndex(where: {
                            $0.dispatchPromptID == completedPrompt.id && !$0.isCurrentUser
                        }) {
                            applyResult(at: taggedIndex)
                            alreadySynced = true
                            print("📥 Updated the reply already tagged with this prompt id at index \(taggedIndex)")
                        } else if messages.contains(where: {
                            $0.dispatchPromptID == completedPrompt.id && $0.isCurrentUser
                        }) {
                            // The user half is tagged but no reply yet.
                            userMessagePreAppended = true
                        } else {
                            // Fallback for untagged history: find the user
                            // message by text. Only safe for a prompt that is
                            // NOT part of a batch, since a batch can repeat the
                            // same text; a batch member with no tagged message
                            // is simply appended.
                            let isBatchMember = completedPrompt.batchID != nil
                            if !isBatchMember {
                                let searchRange = messages.suffix(10)
                                for (i, msg) in searchRange.enumerated() {
                                    guard msg.isCurrentUser, msg.content == promptText else { continue }
                                    let absoluteIndex = messages.count - searchRange.count + i
                                    if absoluteIndex + 1 < messages.count,
                                       !messages[absoluteIndex + 1].isCurrentUser {
                                        applyResult(at: absoluteIndex + 1)
                                        alreadySynced = true
                                        print("📥 Updated existing synced AI response at index \(absoluteIndex + 1)")
                                    } else {
                                        userMessagePreAppended = true
                                    }
                                    break
                                }
                            }
                        }

                        // The streaming path may already have appended this
                        // reply — its final delta and this completion callback
                        // are two independent deliveries of the same text, and
                        // with LAN and CloudKit both live they race routinely.
                        // Appending again is the doubled bot response.
                        //
                        // Scoped to the reply the streaming path is CURRENTLY
                        // building (the last one, still untagged). Comparing
                        // text alone discarded legitimate results: a repeat run
                        // asks for the same prompt N times, and a deterministic
                        // model answering it twice the same way is the expected
                        // outcome, not a duplicate delivery.
                        let existingMessages = isPrivate
                            ? chatModel.privateConversations[idx].messages
                            : chatModel.conversations[idx].messages
                        if let lastAssistant = existingMessages.last(where: { !$0.isCurrentUser }),
                           lastAssistant.dispatchPromptID == nil,
                           lastAssistant.content == resultText {
                            print("📥 Reply already present from the streaming path — tagging it instead of appending a duplicate")
                            if let lastIndex = existingMessages.lastIndex(where: { !$0.isCurrentUser }) {
                                if isPrivate {
                                    chatModel.privateConversations[idx].messages[lastIndex].dispatchPromptID = completedPrompt.id
                                } else {
                                    chatModel.conversations[idx].messages[lastIndex].dispatchPromptID = completedPrompt.id
                                }
                            }
                            return
                        }

                        if !alreadySynced {
                            if userMessagePreAppended {
                                // User message was pre-appended (e.g. by remote dispatch sender)
                                // Only append the AI response
                                if isPrivate {
                                    chatModel.privateConversations[idx].messages.append(aiMessage)
                                } else {
                                    chatModel.conversations[idx].messages.append(aiMessage)
                                }
                            } else {
                            // Messages haven't been synced yet — append both user + AI
                            var userMessage = Message(content: promptText, isCurrentUser: true)
                            userMessage.dispatchPromptID = completedPrompt.id
                            userMessage.negativePrompt = completedPrompt.drawThingsSettings?.negativePrompt
                            if isPrivate {
                                chatModel.privateConversations[idx].messages.append(userMessage)
                                chatModel.privateConversations[idx].messages.append(aiMessage)
                            } else {
                                chatModel.conversations[idx].messages.append(userMessage)
                                chatModel.conversations[idx].messages.append(aiMessage)
                            }
                            }
                        }

                        // Update metadata
                        if isPrivate {
                            chatModel.privateConversations[idx].lastModified = Date()
                            chatModel.privateConversations[idx].hasUnreadMessages = true
                            if chatModel.current?.id == conversationID {
                                chatModel.current = chatModel.privateConversations[idx]
                            }
                        } else {
                            chatModel.conversations[idx].lastModified = Date()
                            chatModel.conversations[idx].hasUnreadMessages = true
                            if chatModel.current?.id == conversationID {
                                chatModel.current = chatModel.conversations[idx]
                            }
                        }

                        chatModel.save()
                        print("📥 ✅ Locally reconstructed (synced=\(alreadySynced)) \(promptText.prefix(40))... → \(resultText.prefix(40))... (imageFile: \(completedPrompt.resultImageFilename ?? "nil"), imageURL: \(completedPrompt.resultImageURL ?? "nil"), video: \(completedPrompt.resultVideoURL != nil))")
                        return
                    }
                }

                // FALLBACK: If QueuedPrompt has no result data, fall back to sync file approach
                print("📥 No result in QueuedPrompt, falling back to sync file approach...")

                let currentMessageCount = chatModel.conversations.first(where: { $0.id == conversationID })?.messages.count
                    ?? chatModel.privateConversations.first(where: { $0.id == conversationID })?.messages.count
                    ?? 0

                Task { @MainActor in
                    let maxAttempts = 20  // 20 × 2s = 40 seconds
                    for attempt in 1...maxAttempts {
                        // Check for per-conversation sync file. Merges by message
                        // id, so an in-place rewrite of the last assistant message
                        // counts as progress — the old count comparison here would
                        // sit through all 20 attempts and time out.
                        if self.mergeConversationSyncFile(
                            conversationID: conversationID,
                            assumePrivate: completedPrompt.isPrivateConversation,
                            chatModel: chatModel
                        ) {
                            print("📥 Conversation \(conversationID) synced via sync file after \(attempt) attempts")
                            chatModel.save()
                            self.cleanupConversationSyncFile(conversationID: conversationID)
                            return
                        }

                        // Also try conversations.json every few attempts
                        if attempt % 3 == 0 {
                            let cloudURL = Storage.getCloudURL()
                            let conversationsURL = cloudURL.appendingPathComponent("conversations.json")
                            do {
                                let resourceValues = try conversationsURL.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .isUbiquitousItemKey])
                                if resourceValues.isUbiquitousItem == true {
                                    let status = resourceValues.ubiquitousItemDownloadingStatus
                                    if status != .current {
                                        try FileManager.default.startDownloadingUbiquitousItem(at: conversationsURL)
                                    } else if attempt == 6 {
                                        try FileManager.default.evictUbiquitousItem(at: conversationsURL)
                                        try FileManager.default.startDownloadingUbiquitousItem(at: conversationsURL)
                                    }
                                }
                            } catch {}

                            await chatModel.loadConversationsAsync()

                            let updatedConversation = chatModel.conversations.first(where: { $0.id == conversationID })
                                ?? chatModel.privateConversations.first(where: { $0.id == conversationID })

                            if let updated = updatedConversation,
                               updated.messages.count > currentMessageCount {
                                print("📥 Conversation \(conversationID) synced via conversations.json after \(attempt) attempts")
                                if chatModel.current?.id == conversationID {
                                    chatModel.current = updated
                                }
                                return
                            }
                        }

                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        print("📥 Attempt \(attempt)/\(maxAttempts): waiting for sync (still \(currentMessageCount) messages)")
                    }

                    print("⚠️ Timed out waiting for conversation \(conversationID) to sync")
                    await chatModel.loadConversationsAsync()
                    if let updated = chatModel.conversations.first(where: { $0.id == conversationID })
                        ?? chatModel.privateConversations.first(where: { $0.id == conversationID }) {
                        if chatModel.current?.id == conversationID {
                            chatModel.current = updated
                        }
                    }
                }
            }

            // Wire up remote processing callback — reload conversations periodically
            // while a remote device is actively processing, so we can see AI responses in real-time
            dispatchProcessor.onRemotePromptProcessing = {

                // Reconcile the dispatch spinner against the queue. This set is
                // the ONLY thing keeping a spinner up for work running
                // elsewhere, so it has to be derived from the queue rather than
                // cleared by hand — a prompt can finish, fail or be cancelled
                // on another device entirely, and nothing local would ever hear
                // about it.
                let stillPending = Set(
                    self.dispatchProcessor.queueItems
                        .filter { $0.status == .queued || $0.status == .assigned || $0.status == .processing }
                        .compactMap(\.conversationID)
                )
                if self.conversationsAwaitingDispatch != stillPending {
                    self.conversationsAwaitingDispatch = self.conversationsAwaitingDispatch
                        .intersection(stillPending)
                }

                // Check sync files for any actively processing conversations
                let activePrompts = self.dispatchProcessor.queueItems.filter {
                    $0.sourceDeviceID == DeviceIdentification.deviceID &&
                    ($0.status == .processing || $0.status == .assigned) &&
                    $0.assignedDeviceID != nil &&
                    $0.assignedDeviceID != DeviceIdentification.deviceID
                }

                for prompt in activePrompts {
                    guard let conversationID = prompt.conversationID else { continue }
                    self.mergeConversationSyncFile(
                        conversationID: conversationID,
                        assumePrivate: prompt.isPrivateConversation,
                        chatModel: chatModel
                    )
                }

                // Also trigger iCloud download of conversations.json as fallback
                let cloudURL = Storage.getCloudURL()
                let conversationsURL = cloudURL.appendingPathComponent("conversations.json")
                do {
                    let rv = try conversationsURL.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .isUbiquitousItemKey])
                    if rv.isUbiquitousItem == true, rv.ubiquitousItemDownloadingStatus != .current {
                        try FileManager.default.startDownloadingUbiquitousItem(at: conversationsURL)
                    }
                } catch {
                    // Not an iCloud file — fine
                }
            }

            if startInConversationMode && !voiceManager.conversationMode {
                voiceManager.startConversationMode()
            }
            
            // Initial model fetch
            Task {
                await refreshAllModels()
            }
            
            // Set up periodic refresh timer (every 60 seconds)
            modelRefreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
                Task {
                    await refreshAllModels()
                }
            }
        }
    }

    private var bodyCore: some View {
        bodyBase
        .onDisappear {
            // Round 18: this view's own observers go with it (they capture a copy of this view); other windows keep theirs.
            ChatViewObservers.shared.removeAll(owner: observerOwner)
            // Clean up timer
            modelRefreshTimer?.invalidate()
            modelRefreshTimer = nil

            // Remote dispatch is NOT stopped here. Its lifetime is the APP's, not this
            // view's: closing the last window (or navigating away) tore down ChatView, which
            // stopped the poll timers and pulled this device's heartbeat — so a Mac sitting
            // with no windows open quietly stopped running dispatched queues, and other
            // devices stopped seeing it as available at all. Started in
            // `applicationDidFinishLaunching` (and idempotently in onAppear); stopped only
            // when the app terminates.
        }
        .onReceive(NotificationCenter.default.publisher(for: LlamaMultimodalManager.mmprojAssociationChangedNotification)) { notification in
            // Mmproj association changed - update vision availability UI
            if let modelName = notification.userInfo?["modelName"] as? String {
                // If the changed model is the currently selected local model, refresh the UI
                if modelName == selectedLocalModel {
                    // Force update of suggested prompts (which checks vision support)
                    updateSuggestedPrompts()

                    // If bot is using local model and mmproj was deleted, reset multimodal context
                    if !useSelectedModel {
                        // The LLM class will reinitialize multimodal context on next vision request
                        print("🔄 Mmproj association changed for current model: \(modelName)")
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: CodeSessionManager.toolCallsApprovedNotification)) { _ in
            // User approved tool calls in CodeSessionView — execute them and continue the agentic loop
            let codeSession = codeSessionManager
            guard codeSession.isActive, codeSession.hasApprovedCalls else { return }
            // Use activeConversationID only — never fall back to chatModel.current
            // which would be the Mac's currently-viewed conversation, not the remote dispatch target
            guard let conversationID = codeSession.activeConversationID else { return }

            #if os(macOS)
            // Dismiss the approval notification since the user has acted (macOS local notifications)
            NotificationManager.shared.dismissApprovalNotification()
            #endif

            Task {
                guard let conversationBot = await MainActor.run(body: { conversationBots[conversationID] }) else { return }
                let results = await executeApprovedToolCallsRouted(conversationID: conversationID, bot: conversationBot)
                guard !results.isEmpty else { return }

                let resultText = ToolCallParser.formatResults(results)

                await MainActor.run {
                    // Launch ephemeral agentic loop — tool results never go to conv.messages
                    codeSession.agenticLoopTask = Task {
                        await self.runAgenticLoop(conversationID: conversationID, bot: conversationBot, initialResult: resultText)
                    }
                }
            }
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: .openCodeSessionViewForApproval)) { _ in
            // User tapped the "Approval needed" notification — open CodeSessionView
            if AriSuite.shared.require(.codeSession) { showingCodeSessionSheet = true }
        }
        #endif
        .modifier(ExternalConversationOpenModifier(onOpen: handleExternalConversationOpen))
        .onChange(of: useSelectedModel) { _, _ in
            // Update prompts when switching between local and cloud models
            updateSuggestedPrompts()
            // Update bot response to use correct model source
            bot.updateResponseFromCurrentModel()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                // sca.reveal-reguard-on-return, for as long as this view is
                // alive. ContentView does the same, because unloading the local
                // model destroys this view.
                SensitiveMediaGuard.shared.reguardRevealedContent()

                // Stop any ongoing repeat requests when app goes to background
                if isRepeating {
                    shouldStopRepeating = true
                    stoppedBatchConversations.formUnion(chatModel.repeatExecutionProgress.keys)
                    interruptedBatchConversations.formUnion(chatModel.repeatExecutionProgress.keys)
                    print("🛑 Stopping repeat requests due to app backgrounding")
                }

                // Lock private section for security when app goes to background
                if chatModel.isPrivateSectionUnlocked {
                    // Store the current private conversation ID if viewing one
                    if let current = chatModel.current, current.isPrivate {
                        pendingPrivateConversationAuth = current.id
                        print("🔒 Storing private conversation \(current.id) for re-authentication")

                        // Close media gallery immediately for privacy protection
                        if showingMediaGallery {
                            showingMediaGallery = false
                            // Don't reset showMediaGrid - preserve state for next open
                        }
                    }
                    chatModel.lockPrivateSection()
                    print("🔒 Locked private section due to app backgrounding")
                }
            } else if newPhase == .active {
                // Pins and archives made on another device while this one was
                // away or open in the background.
                chatModel.adoptOrganizationFromIndex()
                // And conversations iCloud delivered meanwhile.
                chatModel.lookForArrivedConversations()
                // Handle re-authentication for private conversations ONLY if one was active
                if let privateConvID = pendingPrivateConversationAuth {
                    print("🔓 Need to re-authenticate for private conversation \(privateConvID)")
                    Task {
                        let authenticated = await chatModel.unlockPrivateSection()
                        await MainActor.run {
                            if authenticated {
                                print("✅ Re-authentication successful, restoring private conversation \(privateConvID)")
                                // Restore the private conversation that was active before locking
                                if let privateConv = chatModel.privateConversations.first(where: { $0.id == privateConvID }) {
                                    print("🐛 [Background restore] Found private conversation, lastViewedMediaIndex = \(privateConv.lastViewedMediaIndex?.description ?? "nil")")
                                    chatModel.current = privateConv
                                    bot.history = privateConv.history
                                } else {
                                    print("❌ Could not find private conversation \(privateConvID)")
                                    bot.history = chatModel.current?.history ?? []
                                }
                            } else {
                                print("❌ Re-authentication failed, switching to most recent non-private conversation")
                                // Switch to the most recent non-private conversation
                                if let mostRecentRegular = chatModel.conversations.first {
                                    chatModel.select(mostRecentRegular)
                                    bot.history = chatModel.current?.history ?? []
                                }
                                // Ensure media gallery stays closed after biometric failure
                                showingMediaGallery = false
                                // Don't reset showMediaGrid - preserve state for next open
                            }
                            pendingPrivateConversationAuth = nil
                        }
                    }
                }
                // If pendingPrivateConversationAuth is nil, no authentication needed
            }
        }
        .onChange(of: selectedCloudProvider) { _, newProvider in
            // Free tier: choosing a cloud or server provider opens the paywall and keeps the on-device model.
            if newProvider.requiresAriPaidTier, ariSuite.hasRefreshed, !ariSuite.hasFullAccess {
                useSelectedModel = false
                selectedCloudProvider = .local
                _ = ariSuite.require(.networkedModels)
                return
            }
            // Update prompts when switching cloud providers
            if useSelectedModel {
                updateSuggestedPrompts()
                // Update bot response to ensure it's using the correct provider
                bot.updateResponseFromCurrentModel()
            }
        }
        .onChange(of: chatModel.current) { oldValue, newValue in
            // sca.reveal-reguard-on-return: a reveal is EPHEMERAL per-conversation.
            // Leaving a conversation (any switch, including coming back to one the
            // user previously revealed) re-guards/re-blurs all revealed sensitive
            // content. The reveal does NOT survive navigating away and returning.
            if oldValue?.id != newValue?.id {
                SensitiveMediaGuard.shared.reguardRevealedContent()
            }

            // The draft handling below is about SWITCHING conversations.
            // `current` is a value type, so this handler also fires for every
            // mutation of the same conversation — each streamed token, each
            // appended message. Running the draft save/restore on those meant
            // (a) the previous snapshot, draft and all, was written back over
            // the newer one, and (b) the input box was force-reset to the
            // stored draft on every tick, so a draft that had just been
            // cleared kept reappearing and the field could never be used
            // fresh. Only a real switch touches the draft or the input box.
            let switchedConversation = oldValue?.id != newValue?.id

            // Save draft for old conversation
            if switchedConversation, let old = oldValue, !inputText.isEmpty,
               var updatedConv = chatModel.conversations.first(where: { $0.id == old.id })
                   ?? chatModel.privateConversations.first(where: { $0.id == old.id }) {
                // Write the draft onto the STORED copy, not the snapshot SwiftUI
                // handed us — the snapshot can already be behind the store.
                updatedConv.draftPrompt = inputText
                chatModel.update(updatedConv)
                print("💾 Saved draft for conversation: \(old.id)")
            }

            // The negative prompt belongs to the conversation it was typed in,
            // so it travels with the switch exactly like the draft does.
            if switchedConversation, let old = oldValue,
               var updatedConv = chatModel.conversations.first(where: { $0.id == old.id })
                   ?? chatModel.privateConversations.first(where: { $0.id == old.id }) {
                let typed = NegativePromptPolicy.normalized(negativeInputText)
                if typed != updatedConv.negativePromptOverride {
                    updatedConv.negativePromptOverride = typed
                    chatModel.update(updatedConv)
                }
            }

            // Restore draft for new conversation
            if let current = newValue {
                print("🔄 Conversation switched to: \(current.id)")
                print("   📊 Active template queues: \(chatModel.templateExecutionProgress.keys.map { $0.uuidString })")
                print("   📊 Active repeat queues: \(chatModel.repeatExecutionProgress.keys.map { $0.uuidString })")
                print("   📊 Conversations loading: \(conversationsLoading.map { $0.uuidString })")

                // Check if new conversation has active queue
                if let templateProgress = chatModel.templateExecutionProgress[current.id] {
                    print("   ✅ New conversation HAS template queue: \(templateProgress.current)/\(templateProgress.total)")
                } else {
                    print("   ⚪️ New conversation has NO template queue")
                }

                if let repeatProgress = chatModel.repeatExecutionProgress[current.id] {
                    print("   ✅ New conversation HAS repeat queue: \(repeatProgress.current)/\(repeatProgress.total)")
                } else {
                    print("   ⚪️ New conversation has NO repeat queue")
                }

                selectedConversation = current
                refreshInterruptedBatch()
                restoreStackedPrompts()

                if switchedConversation {
                    // Restore draft prompt if it exists
                    inputText = current.draftPrompt ?? ""
                    if !inputText.isEmpty {
                        print("📝 Restored draft")
                    }

                    // …and the conversation's negative prompt, with the
                    // composer back on the prompt tab.
                    negativeInputText = current.negativePromptOverride ?? ""
                    composerField = .prompt

                    // Reset template escape choice when switching conversations
                    templateEscapeChoiceMadeForCurrentDraft = false
                }

                // Switch code session to the new conversation's workspace
                #if os(macOS)
                codeSessionManager.switchToConversation(current)

                // If this conversation has a remote dispatch workspace targeting this device
                // and the code session didn't activate from bookmarks, activate via browsable roots.
                // This ensures opening a remote-dispatch conversation on the Mac shows an active code session.
                if !codeSessionManager.isActive,
                   current.remoteDispatchTargetDeviceID == DeviceIdentification.deviceID,
                   let workspacePath = current.remoteDispatchWorkspacePath,
                   !workspacePath.isEmpty {
                    codeSessionManager.activateForPaths([workspacePath])
                    codeSessionManager.activeConversationID = current.id
                    if codeSessionManager.isActive {
                        print("📂 Auto-activated code session for remote dispatch workspace: \(workspacePath)")
                    }
                }
                #endif

                // Start/stop remote code session monitoring — on all devices EXCEPT the target
                if current.remoteDispatchIsSticky,
                   current.remoteDispatchWorkspacePath != nil,
                   current.remoteDispatchTargetDeviceID != DeviceIdentification.deviceID {
                    remoteCodeSessionMonitor.startMonitoring(conversationID: current.id)
                    if let tid = current.remoteDispatchTargetDeviceID {
                        RemoteTerminalDirectory.shared.startMonitoring(executorDeviceID: tid)
                    }
                } else {
                    remoteCodeSessionMonitor.stopMonitoring()
                    RemoteTerminalDirectory.shared.stopMonitoring()
                }

                scrollID = UUID()

                // CRITICAL: Do NOT restore global model state when switching conversations
                // This prevents triggering ContentView's onChange handler which calls bot.stop()
                // and kills all background queues
                //
                // The global UI state (useSelectedModel, selectedCloudProvider, etc.) should only
                // be updated when the user explicitly changes models in the UI, not when switching
                // between conversations
                //
                // Each conversation tracks its own model settings (lastUsedProvider/lastUsedModel)
                // which are used when executing queries via overrideProvider/overrideModel parameters
            }
        }
        .onAppear {
            refreshInterruptedBatch()
            restoreStackedPrompts()
        }
        .onChange(of: chatModel.templateExecutionProgress.count) { _, _ in refreshInterruptedBatch() }
        .onChange(of: chatModel.repeatExecutionProgress.count) { _, _ in refreshInterruptedBatch() }
        .onChange(of: queuedPrompts) { old, new in persistQueuedPrompts(old: old, new: new) }
        .onChange(of: inputText) { oldValue, newValue in
            updateConversationTitle(newValue)

            // Reset template escape choice when input is cleared
            if newValue.isEmpty && !oldValue.isEmpty {
                templateEscapeChoiceMadeForCurrentDraft = false
            }

            // Check for unescaped template characters when text changes
            if !isProcessingPaste && oldValue != newValue && !newValue.isEmpty {
                checkForUnescapedTemplateCharacters(newValue, oldValue: oldValue)
            }
        }
        .onChange(of: bot.response) { oldValue, newValue in
            // Only handle if the response actually changed
            if oldValue != newValue && !newValue.isEmpty {
                // Bot response changed
                handleBotResponse()
            } else if oldValue != newValue && newValue.isEmpty {
                print("🤖 Bot response cleared")
            }
        }
        .onChange(of: bot.working) { oldValue, newValue in
            print("🤖 Bot working state changed from \(oldValue) to \(newValue)")
            // Handle when bot starts or stops working
            if oldValue != newValue {
                if !newValue {
                    // Bot finished working - handle final response and reset state
                    print("🤖 Bot finished working, handling final response and resetting state")
                    handleBotResponse()
                    // Reset state when bot finishes - moved from handleBotResponse
                    resetStateAfterBotFinishes()
                } else {
                    // Bot started working
                    print("🤖 Bot started working")
                }
            }
            #if os(iOS)
            updateIdleTimerState()
            #endif
        }
        #if os(iOS)
        .onChange(of: loading) { oldValue, newValue in
            // Update idle timer when loading state changes (covers image/video generation)
            if oldValue != newValue {
                updateIdleTimerState()
            }
        }
        #endif
    }

    var body: some View {
        bodyCore
        .sheet(isPresented: $showingModelDownload) {
            PrivacyBlurWrapper {
                ModelManagementView(selectedLocalModel: $selectedLocalModel)
                    .onDisappear {
                        // Refresh downloaded models when sheet closes
                        downloadedModels = getDownloadedModels()
                    }
            }
        }
        .sheet(isPresented: $showingAPISettings) {
            PrivacyBlurWrapper {
                APISettingsView()
            }
        }
        // The camera is a viewfinder, not a dialog. On macOS it gets a window of
        // its own so it can sit beside the conversation it is feeding; on iOS it
        // takes the whole screen for the same reason a camera app does.
        #if !os(macOS)
        .fullScreenCover(isPresented: $showingLiveCamera) {
            PrivacyBlurWrapper {
                LiveCameraView(voice: voiceManager)
            }
        }
        #endif
        // The viewfinder reads these rather than being handed them, because on
        // the Mac it is a different scene and there is no view tree between us.
        // The same request arriving while the app is already running.
        .onReceive(NotificationCenter.default.publisher(for: .openSoundboard)) { _ in presentSoundboard() }
        .onReceive(NotificationCenter.default.publisher(for: LiveLookLaunch.notification)) { _ in
            if LiveLookLaunch.takePending() { presentLiveLook() }
        }
        .onChange(of: isAnsweringNow, initial: true) { _, answering in
            LiveLookCoordinator.shared.isAnswering = answering
        }
        .onChange(of: latestAssistantReply, initial: true) { _, reply in
            LiveLookCoordinator.shared.latestAnswer = reply
        }
        #if !os(macOS)
        .sheet(isPresented: $showingStoryboards) {
            PrivacyBlurWrapper {
                NavigationStack { StoryboardListView() }
            }
        }
        .sheet(isPresented: $showingPhotoStudio) {
            PrivacyBlurWrapper {
                NavigationStack { PhotoStudioHost() }
            }
        }
        .sheet(isPresented: $showingShowcase) {
            ModelShowcaseView()
        }
        .sheet(isPresented: $showingSoundboard) {
            PrivacyBlurWrapper {
                NavigationStack { SoundboardView().requiresAriPro(.soundboard, fillsSpace: true) }
            }
        }
        #else
        // Only the screenshot scenes ever raise these on the Mac; every real
        // route opens the window instead (see presentPhotoStudio and friends).
        // Sized to sit inside the screenshot window (1040×700pt): a sheet
        // larger than its window grows the window, and the capture then does
        // not match the frame the design expects.
        .sheet(isPresented: $showingPhotoStudio) {
            PrivacyBlurWrapper { PhotoStudioHost() }
                .frame(width: 960, height: 600)
        }
        .sheet(isPresented: $showingStoryboards) {
            PrivacyBlurWrapper { FilmStudioView() }
                .frame(width: 960, height: 600)
        }
        .sheet(isPresented: $showingLiveCamera) {
            PrivacyBlurWrapper { LiveCameraView(voice: voiceManager) }
                .frame(width: 660, height: 600)
        }
        #endif
        // Picture Settings… from the cog menu, on both platforms. A menu can't
        // present anything itself; the item only sets the target.
        .sheet(item: $pictureSettingsTarget) { target in
            if let conversation = chatModel.conversations.first(where: { $0.id == target.id })
                ?? chatModel.privateConversations.first(where: { $0.id == target.id })
                ?? (chatModel.current?.id == target.id ? chatModel.current : nil) {
                PrivacyBlurWrapper {
                    ConversationPictureSettingsView(conversation: conversation) { updated in
                        // Only the settings: the sheet's copy of the rest of
                        // the conversation is as old as the sheet.
                        chatModel.setPictureOverrides(updated.pictureOverrides, for: target.id)
                    }
                }
            } else {
                // Deleted while the menu was open: nothing to show.
                Color.clear.frame(width: 1, height: 1)
                    .onAppear { pictureSettingsTarget = nil }
            }
        }
        .sheet(isPresented: $showingDocumentation) {
            PrivacyBlurWrapper {
                DocumentationView()
            }
        }
        .sheet(isPresented: $showingSupport) {
            PrivacyBlurWrapper {
                SupportSheetContent(app: .ari)
            }
        }
        #if os(iOS)
        .sheet(isPresented: $showingBrowserSheet) {
            PrivacyBlurWrapper {
                BrowserSheet()
            }
        }
        #endif
        .sheet(isPresented: $showRepeatPromptDialog) {
            PrivacyBlurWrapper {
                RepeatPromptDialogView(
                    repeatCount: $repeatCount,
                    showImageChoice: {
                        guard let conv = chatModel.current else { return false }
                        let p = conv.selectedProvider
                        let m = conv.selectedModel
                        if p == .drawThings || p == .comfyUI || p == .localAI { return true }
                        if p == .grok && m.hasPrefix("grok-imagine-") { return true }
                        if p == .openai && m.hasPrefix("gpt-image-") { return true }
                        if p == .gemini && ModelSelectionHelper.isGeminiMediaModel(m) { return true }
                        return false
                    }(),
                    onConfirm: { asImageGeneration in
                        repeatPrompt(count: Int(repeatCount), asImageGeneration: asImageGeneration)
                        showRepeatPromptDialog = false
                    },
                    onCancel: {
                        repeatPromptMessage = nil
                        showRepeatPromptDialog = false
                    }
                )
            }
        }
        .sheet(item: $templateConfirmation) { confirmation in
            PrivacyBlurWrapper {
                TemplateConfirmDialogView(
                permutationCount: confirmation.permutations.count,
                repeatCount: confirmation.repeatCount,
                tree: confirmation.tree,
                onConfirm: {
                    startTemplateRun(confirmation, permutations: confirmation.permutations)
                },
                onConfirmSelected: { chosen in
                    startTemplateRun(confirmation, permutations: chosen)
                },
                onCancel: {
                    templatePermutations = []
                    originalTemplateText = ""
                    templateConfirmation = nil
                }
            )
            }
        }
        .sheet(isPresented: $showingTemplateEscapeDialog) {
            PrivacyBlurWrapper {
                TemplateEscapeDialogView(
                    unescapedText: unescapedTextToProcess,
                    onAutoEscape: {
                        templateEscapeChoiceMadeForCurrentDraft = true
                        autoEscapeTemplateCharacters()
                        showingTemplateEscapeDialog = false
                },
                onKeepAsIs: {
                    templateEscapeChoiceMadeForCurrentDraft = true
                    showingTemplateEscapeDialog = false
                }
            )
            }
        }
        .alert(busyProviderTitle, isPresented: $showingProviderBusyDialog) {
            Button("Stop Other Conversation", role: .destructive) {
                handleStopBusyConversation()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(busyProviderMessage)
        }
        #if os(iOS)
        .sheet(isPresented: $showingImagePicker) {
            PrivacyBlurWrapper {
                ImagePicker(selectedImages: $selectedImages, sourceType: $imageSourceType)
                    .onDisappear {
                        imageSourceType = nil
                    }
            }
        }
        .sheet(isPresented: $showingQuickLook) {
            PrivacyBlurWrapper {
                if let url = quickLookURL {
                    QuickLookView(url: url, isPresented: $showingQuickLook)
                }
            }
        }
        .sheet(isPresented: $showingDocumentPicker) {
            PrivacyBlurWrapper {
                DocumentPicker(documentURLs: $attachedDocumentURLs, documentContents: $attachedDocumentContents)
            }
        }
        .sheet(isPresented: $showingDevicePickerSheet) {
            PrivacyBlurWrapper {
                let modelInfo = getCurrentModelInfo()
                DevicePickerSheet(
                    prompt: inputText,
                    modelName: getCurrentModelName(),
                    modelProvider: modelInfo.provider.rawValue,
                    modelID: modelInfo.model,
                    imageCount: selectedImages.count
                ) { deviceID, executionType, repeatCount, modelProvider, modelID, disableTemplate, videoSettings, imageSettings, drawThingsSettings, workspacePath in
                    queuePromptForRemoteDispatch(
                        deviceID: deviceID,
                        executionType: executionType,
                        repeatCount: repeatCount,
                        modelProvider: modelProvider,
                        modelID: modelID,
                        disableTemplate: disableTemplate,
                        videoSettings: videoSettings,
                        imageSettings: imageSettings,
                        drawThingsSettings: drawThingsSettings,
                        workspacePath: workspacePath
                    )
                }
            }
        }
        .sheet(isPresented: $showingExportFolderPicker) {
            PrivacyBlurWrapper {
                ExportFolderPicker(isPresented: $showingExportFolderPicker) { url in
                    Task {
                        await exportGeneratedImages(to: url)
                    }
                }
            }
        }
        #endif
        .sheet(isPresented: $showingAutoExportSettings) {
            if let conversation = chatModel.current {
                PrivacyBlurWrapper {
                    AutoExportSettingsView(
                        conversationID: conversation.id,
                        conversationTitle: conversation.title,
                        isPrivate: conversation.isPrivate,
                        onDone: { showingAutoExportSettings = false }
                    )
                }
            }
        }
        // Code Session sheet — available on macOS and iOS. iOS uses native
        // file/git/browser tools only (no shell); see mobileCodeSessionBanner.
        .sheet(isPresented: $showingCodeSessionSheet) {
            CodeSessionView()
                .requiresAriPro(.codeSession, fillsSpace: true)
        }
        // Presents the Miller Suite paywall when a locked entry point above is used.
        .ariSuitePaywallHost()
        .modifier(PlansOfferHost(conversation: chatModel.current?.id, isBusy: isReplyingOrTalking))
        #if os(macOS)
        .background(ShareSheetPresenter(item: $shareItemURL))
        // "Export Generated Images" sets this flag; iOS answers it with a sheet,
        // macOS with an open panel. The trigger was lost in a build fix, which
        // left the menu item doing nothing.
        .onChange(of: showingExportFolderPicker) { _, isShowing in
            if isShowing { selectExportFolderOnMacOS() }
        }
        #else
        .sheet(item: $shareItemURL) { url in
            PrivacyBlurWrapper {
                ShareSheet(items: [url])
            }
        }
        .onChange(of: shareItemURL) { _, newValue in
            if newValue == nil {
                // Share sheet dismissed, clear helper
                imageGenerationHelper = nil
            }
        }
        #endif
        .modifier(MediaGallerySheetModifier(
            showingMediaGallery: $showingMediaGallery,
            showMediaGrid: $showMediaGrid,
            chatModel: chatModel,
            slideshowDuration: slideshowDuration,
            shareSelectedMedia: shareSelectedMedia,
            deleteSelectedMedia: deleteSelectedMedia
        ))
        .modifier(PromptRetryDialogModifier(
            isPresented: $showingPromptRetryDialog,
            notice: $promptRetryNotice,
            plan: promptRetryPlan,
            modelName: promptRetryModelName,
            onRetry: startPromptRetry
        ))
        .confirmationDialog("Choose Share Format", isPresented: $showingShareFormatDialog, titleVisibility: .visible) {
            Button("HTML File") {
                Task {
                    await shareConversation(asImage: false)
                }
            }
            Button("Image") {
                Task {
                    await shareConversation(asImage: true)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("HTML is better for copying text. Images are more compatible for sharing through various apps.")
        }
        .alert(selectedConversationTab == .regular ? "Delete All Conversations?" : "Delete All Private Conversations?", isPresented: $confirmDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Delete All", role: .destructive) {
                if selectedConversationTab == .regular {
                    for conversation in chatModel.conversations {
                        #if os(iOS)
                        cleanupConversationAttachments(conversation)
                        #endif
                        chatModel.remove(conversation)
                    }
                    chatModel.add(Conversation())
                } else {
                    for conversation in chatModel.privateConversations {
                        #if os(iOS)
                        cleanupConversationAttachments(conversation)
                        #endif
                        chatModel.remove(conversation)
                    }
                }
            }
        }
        .alert("Privacy Notice", isPresented: $showingPrivacyWarning) {
            Button("Cancel", role: .cancel) {}
            Button("I Understand", role: .destructive) {
                applyPendingCloudSelection()
            }
        } message: {
            Text("By using cloud models, your messages will be sent to \(pendingCloudProvider.rawValue)'s servers and are subject to their Terms of Service and Privacy Policy. Your data may be used for model training unless you've opted out through the provider's settings.")
        }
        .alert("Privacy Notice", isPresented: $showCloudRequestPrivacyWarning) {
            Button("Cancel", role: .cancel) {
                pendingUserMessage = ""
                pendingIsImageRequest = false
            }
            Button("I Understand", role: .destructive) {
                // If switching from local model for image generation, update the selection
                if pendingIsImageRequest && !useSelectedModel {
                    useSelectedModel = true
                    selectedCloudProvider = .openai
                    // Keep the selected OpenAI model as is
                }
                executeQuery()
            }
        } message: {
            Text(privacyAlertMessageBody())
        }
        .modifier(ModelSwitchAlertsModifier(
            showingQueueRunningWarning: $showingQueueRunningWarning,
            pendingModelSwitchProvider: $pendingModelSwitchProvider,
            pendingModelSwitchModel: $pendingModelSwitchModel,
            showingLocalModelInUseWarning: $showingLocalModelInUseWarning,
            pendingLocalModelSwitch: $pendingLocalModelSwitch,
            previousLocalModel: $previousLocalModel,
            conversationsUsingLocalModel: chatModel.conversationsUsingLocalModel,
            onStopQueue: { [self] in
                if let currentConv = chatModel.current {
                    stoppedBatchConversations.insert(currentConv.id)
                    stoppedBatchConversations.insert(currentConv.id)
                    // Cancel tasks
                    if let templateTask = chatModel.templateExecutionTasks[currentConv.id] {
                        templateTask.cancel()
                        chatModel.templateExecutionTasks.removeValue(forKey: currentConv.id)
                        print("   ❌ Cancelled template task for conversation \(currentConv.id)")
                    }
                    if let repeatTask = chatModel.repeatExecutionTasks[currentConv.id] {
                        repeatTask.cancel()
                        chatModel.repeatExecutionTasks.removeValue(forKey: currentConv.id)
                        print("   ❌ Cancelled repeat task for conversation \(currentConv.id)")
                    }
                    chatModel.templateExecutionProgress.removeValue(forKey: currentConv.id)
                    chatModel.repeatExecutionProgress.removeValue(forKey: currentConv.id)
                    chatModel.pausedTemplateExecutions.remove(currentConv.id)
                    chatModel.pausedRepeatExecutions.remove(currentConv.id)
                    conversationsLoading.remove(currentConv.id)
                }
                if let provider = pendingModelSwitchProvider, let model = pendingModelSwitchModel {
                    switchToModel(provider: provider, model: model)
                }
            },
            onStopLocalModel: { [self] in
                stopAllLocalModelConversations()
                if let newModel = pendingLocalModelSwitch {
                    performModelSwitch(provider: .local, model: newModel)
                }
            },
            showImageGenerationConfirm: $showImageGenerationConfirmDialog,
            imageGenerationTargetModel: pendingImageGenerationTargetModel,
            onContinueWithText: handleImageGenerationDialogContinueText,
            onGenerateImage: handleImageGenerationDialogGenerate,
            onCancelRequest: handleImageGenerationDialogCancel
        ))
    }

    // MARK: - Header View
    private var headerView: some View {
        GeometryReader { geometry in
            HStack {
                // Left section with drawer button
                HStack {
                    Button(action: {
                        withAnimation {
                            isDrawerOpen.toggle()
                        }
                    }) {
                        Image(systemName: isDrawerOpen ? "xmark": "list.bullet")
                            .font(.system(size: 20))
                            .foregroundColor(.primary)
                            .frame(width: 40, height: 40)
                            .background(Color.secondary.opacity(0.2))
                            .clipShape(Circle())
                    }
                    .glassEffect(.regular, in: .circle)
                    .buttonStyle(PlainButtonStyle())
                    // ari.guards.convo-blur-cohesion: stable id so the
                    // XCUITest can assert this header nav button stays
                    // HITTABLE while the full-screen sensitive cover is shown.
                    .accessibilityIdentifier("chat.header.drawerButton")
                    
                    Spacer()
                }
                .frame(width: geometry.size.width / 2 - 40)
                
                // Center section with logo and lock indicator
                HStack(spacing: 8) {
                    Button(action: {
                        withAnimation {
                            isDrawerOpen = false
                            chatModel.add(Conversation())
                            self.inputText = "Who are you?"
                            queryLLM()
                        }
                    }) {
                        Image("Ari-logo")
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 40, height: 40)
                            .cornerRadius(40)
                    }
                    .glassEffect(.regular, in: .circle)
                    .buttonStyle(PlainButtonStyle())

                    // ari.nav.conversation-jumping: queryable marker carrying the
                    // CURRENT conversation's id + title so the XCUITest can assert
                    // (after a 15s wait) that an async load/merge/reload did NOT
                    // jump the user to a different conversation. Identifier is
                    // stable; the accessibility LABEL is the live current id|title.
                    // 1pt frame (not zero) so it materializes in the a11y tree.
                    Color.clear
                        .frame(width: 1, height: 1)
                        .accessibilityElement()
                        .accessibilityIdentifier("chat.header.currentConversation")
                        .accessibilityLabel(
                            "\(chatModel.current?.id.uuidString ?? "nil")|\(chatModel.current.map(getConversationTitle) ?? "nil")"
                        )
                }
                
                // Right section - new conversation and settings
                HStack {
                    Spacer()
                    
                    HStack(spacing: 10) {
                        SuitePlansButton(owned: ariSuite.hasFullAccess, still: voiceManager.isRecording || isTTSSpeaking) {
                            ariSuite.paywallRequestedFor = .networkedModels
                        }
                        Menu {
                            Button(action: {
                                withAnimation {
                                    isDrawerOpen = false
                                    stop()
                                    chatModel.add(Conversation())
                                    bot.history = chatModel.current?.history ?? []
                                    updateSuggestedPrompts()
                                }
                            }) {
                                Label("New Conversation", systemImage: "message")
                            }

                            Button(action: {
                                Task {
                                    // Request authentication before creating private conversation
                                    let authenticated = await BiometricAuthManager.shared.authenticate(
                                        reason: "Create a private conversation"
                                    )
                                    if authenticated {
                                        await MainActor.run {
                                            withAnimation {
                                                isDrawerOpen = false
                                                stop()
                                                chatModel.addPrivateConversation()
                                                // Show the section the new
                                                // conversation actually lives in.
                                                selectedConversationTab = .private_
                                                bot.history = chatModel.current?.history ?? []
                                                updateSuggestedPrompts()
                                            }
                                        }
                                    }
                                }
                            }) {
                                Label("New Private Conversation", systemImage: "lock.fill")
                            }
                        } label: {
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 18))
                                .foregroundColor(.primary)
                                .frame(width: 36, height: 36)
                                .background(Color.secondary.opacity(0.2))
                                .clipShape(Circle())
                        }
                        .glassEffect(.regular, in: .circle)
                        .buttonStyle(PlainButtonStyle())
                        // ari.guards.convo-blur-cohesion: the TOP "new
                        // conversation" button must stay tappable over the
                        // sensitive cover so the user can navigate at their own
                        // timing.
                        .accessibilityIdentifier("chat.header.newConversationButton")

                        mainMenu
                            // ari.guards.convo-blur-cohesion: the conversation
                            // MENU button must also stay tappable over the cover.
                            .accessibilityIdentifier("chat.header.menuButton")
                    }
                }
                .frame(width: geometry.size.width / 2 - 40)
            }
            .padding(.horizontal, 10)
        }
        .frame(height: 60)
        .padding(.top, 8)
    }
    
    // Define the custom MenuStyle
    struct CustomMenuStyle: MenuStyle {
        func makeBody(configuration: Configuration) -> some View {
            Menu(configuration) // Wrap the default Menu configuration
                .labelStyle(CustomLabelStyle()) // Apply a custom LabelStyle
                //.frame(maxWidth: .infinity) // Ensure the Menu is centered in its parent
        }
    }

    // Define a custom LabelStyle for the Menu's label
    struct CustomLabelStyle: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.icon // Only use the icon (SF Symbol) from the label
                .font(.system(size: 18, weight: .bold)) // Set icon size and weight
                .frame(width: 36, height: 36, alignment: .center) // Ensure centering
                .foregroundColor(.primary) // Optional: Customize color
                //.padding(8) // Optional: Add padding for tap area
                .background(Color.secondary.opacity(0.2)) // Optional: Visualize bounds
                .clipShape(Circle())
        }
    }
    
    // MARK: - Main Menu
    private var mainMenu: some View {
        Menu {
            
            Button(action: {
                withAnimation {
                    self.TTS.toggle()
                    // Stop TTS immediately when disabled - check actual synthesizer state
                    if !self.TTS && (isTTSSpeaking || speechManager.isSpeaking) {
                        speechManager.stopSpeaking()
                        isTTSSpeaking = false
                        spokenWordCount = 0
                        spokenText = ""
                        spokenAccumulated = ""
                        waitingForTTSToFinish = false
                    }
                }
            }) {
                Label(TTS ? "Disable Text-to-Speech" : "Enable Text-to-Speech",
                      systemImage: TTS ? "speaker.wave.3.fill" : "speaker.slash.fill")
            }
            
            
            Button(action: {
                withAnimation {
                    self.autoScroll.toggle()
                }
            }) {
                Label(autoScroll ? "Disable Auto-Scroll" : "Enable Auto-Scroll",
                      systemImage: autoScroll ? "arrow.down.circle.fill" : "arrow.down.circle")
            }
            
            Divider()
            
            modelSelectionMenu

            picturesMenu
            
            Divider()
            
            // "Manage Local Models" is not here any more: it is the Local
            // Models page inside Settings. The sheet itself stays — the MLX
            // download pill and the screenshot scene still present it directly.
            Button(action: { showingAPISettings = true }) {
                Label("Settings", systemImage: "gearshape")
            }

            // "Look at something" is not here: it is the camera button beside
            // the microphone, which is where it is actually reached from. A menu
            // entry for it was a second way to the same place and made the menu
            // longer for nothing.
            Button(action: { presentFilms() }) {
                Label("Film Studio", systemImage: ariSuite.isPro ? "film.stack" : "lock.fill")
            }

            Button(action: { presentPhotoStudio() }) {
                Label("Photo Studio", systemImage: "photo.artframe")
            }

            Button(action: { presentSoundboard() }) {
                Label("Soundboard", systemImage: ariSuite.isPro ? "music.note.list" : "lock.fill")
            }

            Button(action: { showingDocumentation = true }) {
                Label("Documentation", systemImage: "book.fill")
            }

            Button(action: { showingSupport = true }) {
                Label("Support & Feedback", systemImage: "lifepreserver")
            }

            // Video generation settings (Gemini Omni Flash; Veo before it)
            if useSelectedModel && selectedCloudProvider == .gemini &&
               !(KeychainManager.shared.getString(forKey: KeychainManager.geminiAPIKey) ?? "").isEmpty {
                Menu {
                    Picker("Aspect Ratio", selection: $veoAspectRatio) {
                        Text("16:9 (Landscape)").tag("16:9")
                        Text("9:16 (Portrait)").tag("9:16")
                    }

                    Picker("Resolution", selection: $veoResolution) {
                        Text("720p").tag("720p")
                        Text("1080p").tag("1080p")
                        Text("4K").tag("4k")
                    }

                    // Omni Flash picks the clip length from the prompt and has
                    // no duration parameter, so the picker only applies to the
                    // legacy Veo-style models.
                    if !selectedGeminiModel.hasPrefix("gemini-omni") {
                        Picker("Duration", selection: $veoDuration) {
                            Text("4 seconds").tag(4)
                            Text("6 seconds").tag(6)
                            Text("8 seconds").tag(8)
                        }
                    }
                } label: {
                    Label("Gemini Video Settings", systemImage: "film")
                }
            }

            // Video generation settings (for Grok Imagine Video)
            if useSelectedModel && selectedCloudProvider == .grok &&
               GrokCredentialResolver.hasCredentials() {
                Menu {
                    Picker("Aspect Ratio", selection: $grokVideoAspectRatio) {
                        Text("16:9 (Landscape)").tag("16:9")
                        Text("9:16 (Portrait)").tag("9:16")
                        Text("4:3").tag("4:3")
                        Text("3:4").tag("3:4")
                        Text("1:1 (Square)").tag("1:1")
                        Text("3:2").tag("3:2")
                        Text("2:3").tag("2:3")
                    }

                    Picker("Resolution", selection: $grokVideoResolution) {
                        Text("720p").tag("720p")
                        Text("480p").tag("480p")
                    }

                    Picker("Duration", selection: $grokVideoDuration) {
                        Text("5 seconds").tag(5)
                        Text("10 seconds").tag(10)
                    }
                } label: {
                    Label("Grok Video Settings", systemImage: "film")
                }
            }

            // ComfyUI picture and video settings
            if useSelectedModel && selectedCloudProvider == .comfyUI {
                Menu {
                    Picker("Shape", selection: $comfyUIShape) {
                        ForEach(ComfyUIShape.allCases) { option in
                            Text(option.label).tag(option.rawValue)
                        }
                    }
                } label: {
                    Label("ComfyUI Settings", systemImage: "aspectratio")
                }
            }

            // Draw Things image generation settings
            if useSelectedModel && selectedCloudProvider == .drawThings && !selectedDrawThingsModel.isEmpty {
                Menu {
                    // A model Ari has a profile for runs on that profile, and
                    // the only choices left are the ones that are genuinely the
                    // user's. Everything else stays behind Advanced — those
                    // pickers hold whatever was last set for some other model,
                    // and a video model inheriting a still model's sampler and
                    // size is what turned clips into noise.
                    if let profile = selectedDrawThingsProfile, !dtAdvanced {
                        Text(profile.displayName)
                        Text(drawThingsProfileSummary(profile))

                        Picker("Shape", selection: $dtAspect) {
                            Text("Default (\(profile.defaultAspect.label))").tag("")
                            ForEach(DrawThingsAspect.allCases) { aspect in
                                Text(aspect.label).tag(aspect.rawValue)
                            }
                        }

                        if profile.isVideo {
                            Picker("Length", selection: $dtNumFrames) {
                                ForEach(profile.frameChoices, id: \.self) { frames in
                                    Text(drawThingsClipLength(frames, fps: profile.framesPerSecond))
                                        .tag(frames)
                                }
                            }
                        }

                        Menu {
                            Button("Random (-1)") { dtSeed = -1 }
                            Button("0") { dtSeed = 0 }
                            Button("42") { dtSeed = 42 }
                            Button("123") { dtSeed = 123 }
                            Button("1000") { dtSeed = 1000 }
                        } label: {
                            Text("Seed: \(dtSeed == -1 ? "Random" : "\(dtSeed)")")
                        }

                        Divider()
                        Toggle("Advanced settings", isOn: $dtAdvanced)
                    } else {
                    if selectedDrawThingsProfile != nil {
                        Toggle("Advanced settings", isOn: $dtAdvanced)
                        Divider()
                    }
                    Picker("Steps", selection: $dtSteps) {
                        Text("10").tag(10)
                        Text("15").tag(15)
                        Text("20").tag(20)
                        Text("25").tag(25)
                        Text("30").tag(30)
                        Text("40").tag(40)
                        Text("50").tag(50)
                        Text("75").tag(75)
                        Text("100").tag(100)
                        Text("150").tag(150)
                    }

                    Menu {
                        ForEach([1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 7.5, 8.0, 9.0, 10.0, 12.0, 15.0, 20.0], id: \.self) { scale in
                            Button(String(format: "%.1f", scale)) {
                                dtGuidanceScale = scale
                            }
                        }
                    } label: {
                        Text("Guidance Scale: \(String(format: "%.1f", dtGuidanceScale))")
                    }

                    Picker("Width", selection: $dtWidth) {
                        Text("256").tag(256)
                        Text("384").tag(384)
                        Text("512").tag(512)
                        Text("640").tag(640)
                        Text("768").tag(768)
                        Text("1024").tag(1024)
                    }

                    Picker("Height", selection: $dtHeight) {
                        Text("256").tag(256)
                        Text("384").tag(384)
                        Text("512").tag(512)
                        Text("640").tag(640)
                        Text("768").tag(768)
                        Text("1024").tag(1024)
                    }

                    Menu {
                        Button("Random (-1)") { dtSeed = -1 }
                        Button("0") { dtSeed = 0 }
                        Button("42") { dtSeed = 42 }
                        Button("123") { dtSeed = 123 }
                        Button("1000") { dtSeed = 1000 }
                    } label: {
                        Text("Seed: \(dtSeed == -1 ? "Random" : "\(dtSeed)")")
                    }

                    Picker("Sampler", selection: $dtSampler) {
                        ForEach(DrawThingsSamplerOption.all, id: \.rawValue) { option in
                            Text(option.name).tag(Int(option.rawValue))
                        }
                    }

                    Menu {
                        ForEach([0.2, 0.35, 0.5, 0.65, 0.8, 0.95], id: \.self) { value in
                            Button(String(format: "%.2f", value)) { dtStrength = value }
                        }
                    } label: {
                        Text("Edit Strength: \(String(format: "%.2f", dtStrength))")
                    }

                    // Frame controls only mean something for video models.
                    if selectedDrawThingsModelIsVideo {
                        Picker("Frames", selection: $dtNumFrames) {
                            Text("Still image").tag(1)
                            Text("17 frames").tag(17)
                            Text("33 frames").tag(33)
                            Text("49 frames").tag(49)
                            Text("81 frames").tag(81)
                        }
                        Picker("Frame Rate", selection: $dtFPS) {
                            Text("8 fps").tag(8)
                            Text("16 fps").tag(16)
                            Text("24 fps").tag(24)
                        }
                    }
                    }
                } label: {
                    Label("Draw Things Settings", systemImage: "paintbrush.pointed")
                }
            }

            // OpenAI image generation settings
            if useSelectedModel && selectedCloudProvider == .openai &&
               !(KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey) ?? "").isEmpty {
                Menu {
                    Picker("Size", selection: $imageGenSize) {
                        Text("Square (1024×1024)").tag("1024x1024")
                        Text("Landscape (1792×1024)").tag("1792x1024")
                        Text("Portrait (1024×1792)").tag("1024x1792")
                    }

                    Picker("Quality", selection: $imageGenQuality) {
                        Text("Auto").tag("auto")
                        Text("Standard").tag("standard")
                        Text("HD").tag("hd")
                        Text("Low").tag("low")
                    }
                } label: {
                    Label("Image Settings", systemImage: "photo.artframe")
                }
            }

            // Gemini image generation settings
            if useSelectedModel && selectedCloudProvider == .gemini &&
               !(KeychainManager.shared.getString(forKey: KeychainManager.geminiAPIKey) ?? "").isEmpty {
                Menu {
                    Picker("Aspect Ratio", selection: $geminiImageAspectRatio) {
                        Text("1:1 (Square)").tag("1:1")
                        Text("3:2 (Landscape)").tag("3:2")
                        Text("2:3 (Portrait)").tag("2:3")
                        Text("4:3").tag("4:3")
                        Text("3:4").tag("3:4")
                        Text("16:9 (Wide)").tag("16:9")
                        Text("9:16 (Tall)").tag("9:16")
                        Text("4:5").tag("4:5")
                        Text("5:4").tag("5:4")
                        Text("21:9 (Ultra-wide)").tag("21:9")
                    }

                    Picker("Image Size", selection: $geminiImageSize) {
                        Text("512px").tag("512")
                        Text("1K").tag("1K")
                        Text("2K").tag("2K")
                        Text("4K").tag("4K")
                    }

                    Picker("People in Images", selection: $geminiImagePersonGeneration) {
                        Text("Adults Only").tag("ALLOW_ADULT")
                        Text("Adults & Children").tag("ALLOW_ALL")
                        Text("No People").tag("ALLOW_NONE")
                    }
                } label: {
                    Label("Gemini Image Settings", systemImage: "photo.artframe")
                }
            }

            // Grok image generation settings
            if useSelectedModel && selectedCloudProvider == .grok &&
               GrokCredentialResolver.hasCredentials() {
                Menu {
                    Picker("Aspect Ratio", selection: $grokImageAspectRatio) {
                        Text("Auto").tag("auto")
                        Text("1:1 (Square)").tag("1:1")
                        Text("16:9 (Wide)").tag("16:9")
                        Text("9:16 (Tall)").tag("9:16")
                        Text("4:3").tag("4:3")
                        Text("3:4").tag("3:4")
                        Text("3:2").tag("3:2")
                        Text("2:3").tag("2:3")
                        Text("2:1").tag("2:1")
                        Text("1:2").tag("1:2")
                    }

                    Picker("Resolution", selection: $grokImageResolution) {
                        Text("1K").tag("1k")
                        Text("2K").tag("2k")
                    }
                } label: {
                    Label("Grok Image Settings", systemImage: "photo.artframe")
                }
            }

            // Show image generation for OpenAI and Grok
            if useSelectedModel &&
               ((selectedCloudProvider == .openai && !(KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey) ?? "").isEmpty) ||
                (selectedCloudProvider == .grok && GrokCredentialResolver.hasCredentials())) {
                Button(action: {
                    // Pre-fill prompt field with image generation text
                    if !inputText.lowercased().contains("image") && !inputText.lowercased().contains("picture") {
                        inputText = "Generate an image of "
                    }
                    // Focus on the input field
                    inputFocused = true
                }) {
                    Label("Generate Image", systemImage: "photo.artframe")
                }
            }
            
            Divider()
            
            Toggle(isOn: $startInConversationMode) {
                Label("Start in Conversation Mode", systemImage: "mic.circle")
            }
            
            Divider()
            
            // Only show photo options for models that support vision
            if modelSupportsVision() {
                #if os(iOS)
                // Only show Take Photo if camera is available
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button(action: {
                        imageSourceType = .camera
                        showingImagePicker = true
                    }) {
                        Label("Take Photo", systemImage: "camera.fill")
                    }
                }
                #else
                // macOS camera capture
                Button(action: {
                    capturePhotoOnMacOS()
                }) {
                    Label("Take Photo", systemImage: "camera.fill")
                }
                #endif
                
                Button(action: {
                    #if os(iOS)
                    imageSourceType = .photoLibrary
                    showingImagePicker = true
                    #else
                    selectImageOnMacOS()
                    #endif
                }) {
                    Label("Choose Photo", systemImage: "photo.fill")
                }
                
                Divider()
            
            Button(action: {
                #if os(iOS)
                showingDocumentPicker = true
                #else
                selectDocumentOnMacOS()
                #endif
            }) {
                Label("Attach Document", systemImage: "doc.text.fill")
            }
                }

            // Auto-export is a setting for pictures yet to be made, so it is
            // reachable from a brand-new conversation — not only once there is
            // something to share.
            Button(action: {
                showingAutoExportSettings = true
            }) {
                Label("Auto-Export Media…", systemImage: "arrow.down.doc")
            }
            .accessibilityIdentifier("chat.menu.autoExportPictures")

            // Check if conversation has messages to share
            if let messages = chatModel.current?.messages, messages.count > 1 {
                Divider()

                // MENU-EXPORT LEAK GUARD (ari.guards.menu-export-leak): "Share
                // Conversation" renders the WHOLE conversation — including any
                // sensitive image — into an HTML/PNG export, and "Export Generated
                // Images" writes the image files straight to disk. Both exfiltrate
                // sensitive content, so while the conversation's sensitive cover is
                // up and UNREVEALED they are HIDDEN with the SAME gate the gallery
                // action uses (`currentConversationGalleryBlocked` → SensitiveContent
                // Guard.conversationDirectMediaBlocked). HARD BLOCK: if ANY unrevealed
                // sensitive item is present, the whole action is hidden (an export
                // is all-or-nothing — we can't safely emit a partial transcript). The
                // actions return the instant a verified adult reveals (or has the 18+
                // bypass). Non-sensitive conversations and the post-reveal state are
                // fully functional. The cog/••• menu BUTTON itself stays reachable
                // over the cover (build 569); only these export actions are gated.
                if !currentConversationGalleryBlocked {
                    Button(action: {
                        showingShareFormatDialog = true
                    }) {
                        Label("Share Conversation", systemImage: "square.and.arrow.up")
                    }
                    .accessibilityIdentifier("chat.menu.shareConversation")

                    // Anything generated here: pictures or video
                    if GeneratedMedia.exists(in: messages) {
                        Button(action: {
                            showingExportFolderPicker = true
                        }) {
                            Label("Export Generated Media", systemImage: "square.and.arrow.up.on.square")
                        }
                        .accessibilityIdentifier("chat.menu.exportGeneratedImages")
                    }
                }

                // Check if there are any media items (images or videos) in the conversation.
                // GALLERY-BYPASS GUARD (ari.guards.gallery-bypass-via-menu): while the
                // conversation's sensitive cover is up and UNREVEALED, the gallery-open
                // action is HIDDEN so the cog/••• menu can't be used to view sensitive
                // media without revealing. The rest of the menu (incl. this button being
                // reachable over the cover, build 569) is untouched — only this one
                // direct-media action is gated, and it returns the moment a verified
                // adult reveals. Defense in depth: even if the gallery is reached another
                // way, MediaGallerySheetModifier applies the bulk block on open.
                if messages.contains(where: { $0.imageFilename != nil || $0.videoFilename != nil || $0.userImageFilename != nil || $0.userImageFilenames != nil }),
                   !currentConversationGalleryBlocked {
                    Button(action: {
                        print("🐛 [COG MENU] Button tapped")
                        print("🐛 [COG MENU] lastViewedMediaIndex = \(chatModel.current?.lastViewedMediaIndex?.description ?? "nil")")
                        print("🐛 [COG MENU] showMediaGrid before = \(showMediaGrid)")

                        // Use the EXACT same approach as clicking on images in chat (no delay!)
                        if chatModel.current?.lastViewedMediaIndex != nil {
                            // Open directly to slideshow at last viewed index
                            print("🐛 [COG MENU] Setting showMediaGrid = false for slideshow")
                            showMediaGrid = false
                            showingMediaGallery = true
                            print("🐛 [COG MENU] Opened gallery with showMediaGrid = \(showMediaGrid)")
                        } else {
                            // No last viewed index, open to grid view
                            print("🐛 [COG MENU] Setting showMediaGrid = true for grid")
                            showMediaGrid = true
                            showingMediaGallery = true
                        }
                    }) {
                        Label("View Media Gallery", systemImage: "photo.on.rectangle.angled")
                    }
                    .accessibilityIdentifier("chat.menu.viewMediaGallery")
                }

                // Always here, and answered when tapped. It used to hide while the
                // conversation looked busy or when nothing looked retryable, which
                // from the outside is just a menu item that isn't there.
                Button(action: preparePromptRetry) {
                    Label("Retry Failed Prompts…", systemImage: "arrow.clockwise")
                }
                .accessibilityIdentifier("chat.menu.retryFailedPrompts")
            }

            if chatModel.current?.remoteDispatchIsSticky == true {
                Divider()
                Button(action: {
                    withAnimation {
                        // Send stop command to Mac before disconnecting
                        if let targetDeviceID = chatModel.current?.remoteDispatchTargetDeviceID {
                            DispatchQueueProcessor.sendCodeSessionControl(
                                .init(action: .stop),
                                targetDeviceID: targetDeviceID
                            )
                        }
                        // Cancel any active queued prompts
                        if let conversationID = chatModel.current?.id {
                            chatModel.stopLocalExecution(for: conversationID)
                            dispatchProcessor.cancelActivePrompts(conversationID: conversationID)
                        }
                        // Clear sticky mode
                        chatModel.current?.remoteDispatchIsSticky = false
                        chatModel.current?.remoteDispatchTargetDeviceID = nil
                        chatModel.current?.remoteDispatchWorkspacePath = nil
                        if let current = chatModel.current,
                           let idx = chatModel.conversations.firstIndex(where: { $0.id == current.id }) {
                            chatModel.conversations[idx] = current
                        }
                        chatModel.save()
                        remoteCodeSessionMonitor.stopMonitoring()
                    }
                }) {
                    Label("Stop Remote Session", systemImage: "antenna.radiowaves.left.and.right.slash")
                }
            }

            Divider()

            #if os(macOS)
            Button(action: {
                handleOpenCodeAction()
            }) {
                Label("Setup OpenCode CLI...", systemImage: "terminal")
            }
            #endif

            // Code Session: full agentic loop on macOS (files + shell + git + browser)
            // and native-tools-only on iOS (files + in-process git + browser; no shell).
            Button(action: {
                if AriSuite.shared.require(.codeSession) { showingCodeSessionSheet = true }
            }) {
                Label(
                    (codeSessionManager.isActive && codeSessionManager.activeConversationID == chatModel.current?.id) ? "Code Session (Active)" : "Code Session...",
                    systemImage: ariSuite.isPro ? "chevron.left.forwardslash.chevron.right" : "lock.fill"
                )
            }

            #if os(iOS)
            // Sits under Code Session because that is the only thing it serves:
            // the sandboxed browser exists for the agentic browser_* tools and
            // for looking at whatever the workspace server is serving. macOS
            // has it in the code-session sidebar already.
            if codeSessionManager.isActive,
               codeSessionManager.activeConversationID == chatModel.current?.id {
                Button(action: { showingBrowserSheet = true }) {
                    Label("Browser", systemImage: "safari")
                }
            }
            #endif

            // Independent show/hide toggles for the sidebar panels (macOS layout).
            // Only surfaced while a code session is active for THIS conversation.
            #if os(macOS)
            if codeSessionManager.isActive,
               codeSessionManager.activeConversationID == chatModel.current?.id {
                Toggle(isOn: $sidebarVisible) {
                    Label("Code Session Sidebar", systemImage: "sidebar.right")
                }
                .disabled(!codeSessionManager.isActive)
                if sidebarVisible {
                    Button("Section: Browser") { sidebarModel.focusBrowser() }
                    Button("Section: Terminal") { sidebarModel.focusTerminal() }
                    Button("Section: Activity") { sidebarModel.focusActivity() }
                }
            }
            #endif

            #if os(macOS)

            // (The standalone "Code Mode" toggle was removed — it duplicated the
            // "Code Session..." button above. Activation/deactivation lives
            // inside the Code Session sheet and on the inline sidebar's
            // green/grey dot, so users have one canonical entry point.)

            Divider()

            Button(action: {
                AriHelpersRegistry.shared.selectBrowsableRoot()
            }) {
                Label("Grant Project Access...", systemImage: "folder.badge.plus")
            }
            #endif
        } label: {
            Image(systemName: "gearshape.fill")
                //.foregroundColor(.primary).imageScale(.large)
                //.frame(width: 36, height: 36, alignment: .center)
        }
        //.menuStyle(CustomMenuStyle())
        .buttonStyle(PlainButtonStyle())
       .font(.system(size: 18))
        .frame(width: 36, height: 36)
        .glassEffect(.regular, in: .circle)
        .background(Color.secondary.opacity(0.2))
        .clipShape(.circle)
        .menuIndicator(.hidden)
        .menuOrder(.fixed)
        .simultaneousGesture(
            TapGesture()
                .onEnded { _ in
                    // Refresh models when menu is about to open
                    // Check if it's been more than 30 seconds since last refresh and not already refreshing
                    let timeSinceLastRefresh = Date().timeIntervalSince(lastModelRefreshTime)
                    if timeSinceLastRefresh > 30 && !isRefreshingModels {
                        Task { @MainActor in
                            await refreshAllModels()
                        }
                        lastModelRefreshTime = Date()
                    }
                }
        )
    }
    
    // MARK: - Picture models

    /// Every send in this conversation makes a picture (a picture model was
    /// chosen under Select Model).
    private var isPictureConversation: Bool {
        chatModel.current?.makesPictures == true
    }

    /// Select Model › Picture Models. Choosing one makes this a PICTURE
    /// conversation: every send makes a picture with that model, here or on
    /// the device that has it, and no language model is involved. Choosing a
    /// text model turns it back into a text conversation. (Build 732 listed
    /// these inside Local Models among the language models, where a choice
    /// looked like — and could end up as — the conversation's text model.)
    @ViewBuilder
    private var pictureConversationMenu: some View {
        let local = LocalDiffusion.shared.selectableModels()
        let remote = RemotePictureModel.available(on: AriHelpersRegistry.shared.registeredDevices,
                                                  excluding: DeviceIdentification.deviceID)
        if !local.isEmpty || !remote.isEmpty {
            Menu {
                // An inline Picker so the menu shows native checkmarks (a
                // Button's second Image is dropped in a menu item).
                Picker(selection: Binding<String?>(
                    get: { chatModel.current?.picturesOnlyModelID },
                    set: { id in if let id { choosePictureConversationModel(id) } }
                )) {
                    ForEach(local) { model in
                        Label(model.displayName, systemImage: "photo")
                            .tag(String?.some(model.id))
                    }
                    ForEach(remote) { model in
                        Label("\(model.name) on \(model.deviceName)", systemImage: "desktopcomputer")
                            .tag(String?.some(model.id))
                    }
                } label: {
                    Text("Picture Models")
                }
                .pickerStyle(.inline)
            } label: {
                HStack {
                    Label("Picture Models", systemImage: "photo.on.rectangle")
                    if isPictureConversation {
                        Spacer()
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.accentColor)
                    }
                }
            }
            .accessibilityIdentifier("chat.menu.pictureModels")
        }
    }

    /// Cog menu › Pictures: Picture Model for Drawing — which picture model
    /// a TEXT conversation draws with when asked to ("draw me…"), changing
    /// nothing about the text model; hidden in a picture conversation, whose
    /// model is the one chosen under Select Model — and Picture Settings….
    /// One row in the cog menu, so the menu's last rows stay on screen.
    @ViewBuilder
    private var picturesMenu: some View {
        let local = LocalDiffusion.shared.selectableModels()
        let remote = RemotePictureModel.available(on: AriHelpersRegistry.shared.registeredDevices,
                                                  excluding: DeviceIdentification.deviceID)
        let offersDrawingModel = !isPictureConversation && (!local.isEmpty || !remote.isEmpty)
        let offersSettings = LocalDiffusion.shared.pictureModel(for: chatModel.current) != nil
        if offersDrawingModel || offersSettings {
            Menu {
                if offersDrawingModel {
                    Picker(selection: Binding<String?>(
                        get: { chatModel.current?.pictureModelID },
                        set: { setConversationPictureModel($0) }
                    )) {
                        Text("Default (\(LocalDiffusion.shared.preferredInstalledModel?.displayName ?? LocalDiffusion.shared.preferredRemotePictureModel?.name ?? "—"))")
                            .tag(String?.none)
                        ForEach(local) { model in
                            Label(model.displayName, systemImage: "photo")
                                .tag(String?.some(model.id))
                        }
                        ForEach(remote) { model in
                            Label("\(model.name) on \(model.deviceName)", systemImage: "desktopcomputer")
                                .tag(String?.some(model.id))
                        }
                    } label: {
                        Text("Picture Model for Drawing")
                    }
                    .pickerStyle(.inline)
                }
                if offersSettings {
                    Button {
                        if let id = chatModel.current?.id {
                            pictureSettingsTarget = PictureSettingsTarget(id: id)
                        }
                    } label: {
                        Label("Picture Settings…", systemImage: "slider.horizontal.3")
                    }
                    .accessibilityIdentifier("chat.menu.pictureSettings")
                }
            } label: {
                Label("Pictures", systemImage: "photo")
            }
            .accessibilityIdentifier("chat.menu.pictures")
        }
    }

    private func setConversationPictureModel(_ id: String?) {
        guard let conversationID = chatModel.current?.id else { return }
        chatModel.setPictureModel(id, for: conversationID)
    }

    /// Makes the current conversation a picture conversation with `id`. The
    /// text-model selection is left exactly as it was: it is a different slot.
    private func choosePictureConversationModel(_ id: String) {
        guard let conversationID = chatModel.current?.id else { return }
        chatModel.setPicturesOnlyModel(id, for: conversationID)
    }

    /// A text model was chosen: the current conversation is a text one again.
    private func leavePictureConversation() {
        guard let conversation = chatModel.current, conversation.makesPictures else { return }
        chatModel.setPicturesOnlyModel(nil, for: conversation.id)
    }

    // MARK: - Model Selection Menu
    private var modelSelectionMenu: some View {
        Menu("Select Model") {
            // Apple Intelligence — the system's on-device foundation model
            // (FoundationModels framework, iOS 26 / macOS 26). Selecting it
            // while unavailable still works: Bot explains why and falls back
            // to the local engine automatically.
            if let appleIntelligenceStatus = ChatBackendSelector.foundationModelsBackend()?.availability {
                Button(action: {
                    switchToModel(provider: .appleIntelligence, model: "Apple Intelligence")
                }) {
                    HStack {
                        Label(
                            appleIntelligenceStatus.isAvailable
                                ? "Apple Intelligence"
                                : "Apple Intelligence (Unavailable)",
                            systemImage: "apple.intelligence"
                        )
                        if !isPictureConversation && useSelectedModel && selectedCloudProvider == .appleIntelligence {
                            Spacer()
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.accentColor)
                        }
                    }
                }

                Divider()
            }

            // Local Models — the recommended Gemma model is no longer bundled;
            // local models appear here only once downloaded.
            Menu {
                if downloadedModels.isEmpty {
                    Button {
                        NotificationCenter.default.post(name: .showGemmaDownloadBanner, object: nil)
                    } label: {
                        Label("Download a Recommended Model…", systemImage: "arrow.down.circle")
                    }
                } else {
                    ForEach(downloadedModels, id: \.self) { model in
                        Button(action: {
                            switchToModel(provider: .local, model: model)
                        }) {
                            HStack {
                                Text(model.replacingOccurrences(of: ".gguf", with: ""))
                                if !isPictureConversation && !useSelectedModel && selectedLocalModel == model {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            } label: {
                HStack {
                    Label("Local Models", systemImage: "cpu")
                    if !isPictureConversation && !useSelectedModel {
                        Spacer()
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.accentColor)
                    }
                }
            }

            // Picture models: choosing one makes this a picture conversation —
            // every send makes a picture with it. Never a text model.
            pictureConversationMenu

            // OpenAI Models - only show if API key is configured and not blocked by Fortress mode
            if !FortressMode.shared.isEnabled, let apiKey = KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey), !apiKey.isEmpty {
                Menu {
                    // Auto-select option
                    Button(action: {
                        if !useSelectedModel {
                            pendingCloudProvider = .openai
                            pendingCloudModel = "auto"
                            showingPrivacyWarning = true
                        } else {
                            // Check for running queue before switching
                            if currentConversationHasQueue() {
                                showingQueueRunningWarning = true
                            } else {
                                autoSelectOpenAI = true
                                selectedCloudProvider = .openai
                                useSelectedModel = true
                                leavePictureConversation()
                            }
                        }
                    }) {
                        HStack {
                            Text("Auto-select (Optimal)")
                            if !isPictureConversation && useSelectedModel && selectedCloudProvider == .openai && autoSelectOpenAI {
                                Image(systemName: "checkmark")
                            }
                        }
                    }

                    Divider()

                    ForEach(ModelSelectionHelper.openAIModels, id: \.self) { model in
                        Button(action: {
                            if !useSelectedModel {
                                // Show privacy warning when switching from local to cloud
                                pendingCloudProvider = .openai
                                pendingCloudModel = model
                                showingPrivacyWarning = true
                            } else {
                                autoSelectOpenAI = false
                                switchToModel(provider: .openai, model: model)
                            }
                        }) {
                            HStack {
                                Text(ModelSelectionHelper.getDisplayName(for: model, provider: .openai))
                                if !isPictureConversation && useSelectedModel && selectedCloudProvider == .openai && !autoSelectOpenAI && selectedOpenAIModel == model {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack {
                        Label("OpenAI", systemImage: "cloud")
                        if !isPictureConversation && useSelectedModel && selectedCloudProvider == .openai {
                            Spacer()
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.accentColor)
                        }
                    }
                }
            }

            // Grok Models - only show if API key is configured and not blocked by Fortress mode
            if !FortressMode.shared.isEnabled, let apiKey = GrokCredentialResolver.bearerTokenSync(), !apiKey.isEmpty {
                Menu {
                    // Auto-select option
                    Button(action: {
                        // Check for running queue before switching
                        if currentConversationHasQueue() {
                            showingQueueRunningWarning = true
                        } else {
                            autoSelectGrok = true
                            selectedCloudProvider = .grok
                            useSelectedModel = true
                            leavePictureConversation()
                        }
                    }) {
                        HStack {
                            Text("Auto-select (Optimal)")
                            if !isPictureConversation && useSelectedModel && selectedCloudProvider == .grok && autoSelectGrok {
                                Image(systemName: "checkmark")
                            }
                        }
                    }

                    Divider()

                    ForEach(ModelSelectionHelper.grokModels, id: \.self) { model in
                        Button(action: {
                            autoSelectGrok = false
                            switchToModel(provider: .grok, model: model)
                        }) {
                            HStack {
                                Text(ModelSelectionHelper.getDisplayName(for: model, provider: .grok))
                                if !isPictureConversation && useSelectedModel && selectedCloudProvider == .grok && !autoSelectGrok && selectedGrokModel == model {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack {
                        Label("Grok (xAI)", systemImage: "xmark.octagon")
                        if !isPictureConversation && useSelectedModel && selectedCloudProvider == .grok {
                            Spacer()
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.accentColor)
                        }
                    }
                }
            }

            // Anthropic Models - only show if API key is configured and not blocked by Fortress mode
            if !FortressMode.shared.isEnabled, let apiKey = KeychainManager.shared.getString(forKey: KeychainManager.anthropicAPIKey), !apiKey.isEmpty {
                Menu {
                    // Auto-select option
                    Button(action: {
                        // Check for running queue before switching
                        if currentConversationHasQueue() {
                            showingQueueRunningWarning = true
                        } else {
                            autoSelectAnthropic = true
                            selectedCloudProvider = .anthropic
                            useSelectedModel = true
                            leavePictureConversation()
                        }
                    }) {
                        HStack {
                            Text("Auto-select (Optimal)")
                            if !isPictureConversation && useSelectedModel && selectedCloudProvider == .anthropic && autoSelectAnthropic {
                                Image(systemName: "checkmark")
                            }
                        }
                    }

                    Divider()

                    ForEach(ModelSelectionHelper.anthropicModels, id: \.self) { model in
                        Button(action: {
                            autoSelectAnthropic = false
                            switchToModel(provider: .anthropic, model: model)
                        }) {
                            HStack {
                                Text(ModelSelectionHelper.getDisplayName(for: model, provider: .anthropic))
                                if !isPictureConversation && useSelectedModel && selectedCloudProvider == .anthropic && !autoSelectAnthropic && selectedAnthropicModel == model {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack {
                        Label("Anthropic", systemImage: "brain")
                        if !isPictureConversation && useSelectedModel && selectedCloudProvider == .anthropic {
                            Spacer()
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.accentColor)
                        }
                    }
                }
            }

            // Claude Agent — the user's own Claude Code CLI, billed to their
            // Claude subscription. macOS only, and only once the helper is
            // installed: an unconfigured entry here would just fail at send.
            #if os(macOS)
            if !FortressMode.shared.isEnabled, ModelProvider.claudeAgent.isSelectable {
                Menu {
                    Button(action: {
                        if currentConversationHasQueue() {
                            showingQueueRunningWarning = true
                        } else {
                            autoSelectClaudeAgent = true
                            selectedCloudProvider = .claudeAgent
                            useSelectedModel = true
                            leavePictureConversation()
                        }
                    }) {
                        HStack {
                            Text("Auto-select (Optimal)")
                            if !isPictureConversation && useSelectedModel && selectedCloudProvider == .claudeAgent && autoSelectClaudeAgent {
                                Image(systemName: "checkmark")
                            }
                        }
                    }

                    Divider()

                    ForEach(CloudModelClient.claudeAgentModels, id: \.self) { model in
                        Button(action: {
                            autoSelectClaudeAgent = false
                            switchToModel(provider: .claudeAgent, model: model)
                        }) {
                            HStack {
                                Text(ModelSelectionHelper.getDisplayName(for: model, provider: .claudeAgent))
                                if !isPictureConversation && useSelectedModel && selectedCloudProvider == .claudeAgent && !autoSelectClaudeAgent && selectedClaudeAgentModel == model {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack {
                        Label("Claude Agent", systemImage: "terminal.fill")
                        if !isPictureConversation && useSelectedModel && selectedCloudProvider == .claudeAgent {
                            Spacer()
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.accentColor)
                        }
                    }
                }
            }
            #endif

            // Gemini Models - only show if API key is configured and not blocked by Fortress mode
            if !FortressMode.shared.isEnabled, let apiKey = KeychainManager.shared.getString(forKey: KeychainManager.geminiAPIKey), !apiKey.isEmpty {
                Menu {
                    // Auto-select option
                    Button(action: {
                        // Check for running queue before switching
                        if currentConversationHasQueue() {
                            showingQueueRunningWarning = true
                        } else {
                            autoSelectGemini = true
                            selectedCloudProvider = .gemini
                            useSelectedModel = true
                            leavePictureConversation()
                        }
                    }) {
                        HStack {
                            Text("Auto-select (Optimal)")
                            if !isPictureConversation && useSelectedModel && selectedCloudProvider == .gemini && autoSelectGemini {
                                Image(systemName: "checkmark")
                            }
                        }
                    }

                    Divider()

                    ForEach(ModelSelectionHelper.geminiModels, id: \.self) { model in
                        Button(action: {
                            autoSelectGemini = false
                            switchToModel(provider: .gemini, model: model)
                        }) {
                            HStack {
                                Text(ModelSelectionHelper.getDisplayName(for: model, provider: .gemini))
                                if !isPictureConversation && useSelectedModel && selectedCloudProvider == .gemini && !autoSelectGemini && selectedGeminiModel == model {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack {
                        Label("Google Gemini", systemImage: "sparkles")
                        if !isPictureConversation && useSelectedModel && selectedCloudProvider == .gemini {
                            Spacer()
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.accentColor)
                        }
                    }
                }
            }

            // Ollama Models - only show if configured and models available
            let ollamaURL = UserDefaults.standard.string(forKey: "Ollama_Base_URL") ?? ""
            if !ollamaURL.isEmpty && !availableOllamaModels.isEmpty {
                Menu {
                    ForEach(availableOllamaModels, id: \.self) { model in
                        Button(action: {
                            switchToModel(provider: .ollama, model: model)
                        }) {
                            HStack {
                                Text(model)
                                if !isPictureConversation && useSelectedModel && selectedCloudProvider == .ollama && selectedOllamaModel == model {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack {
                        Label("Ollama (Self-hosted)", systemImage: "server.rack")
                        if !isPictureConversation && useSelectedModel && selectedCloudProvider == .ollama {
                            Spacer()
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.accentColor)
                        }
                    }
                }
            }

            // OpenAI-compatible endpoint (LM Studio, vLLM, llama.cpp, …)
            // One submenu per configured endpoint — LM Studio on the Mac, a
            // vLLM box, a hosted gateway all appear side by side.
            ForEach(customEndpoints) { endpoint in
                if !endpoint.cachedModels.isEmpty {
                    Menu {
                        ForEach(endpoint.cachedModels, id: \.self) { model in
                            let composed = CustomEndpointRegistry.composedID(endpointID: endpoint.id, model: model)
                            Button(action: {
                                switchToModel(provider: .openAICompatible, model: composed)
                            }) {
                                HStack {
                                    Text(model)
                                    if !isPictureConversation && useSelectedModel && selectedCloudProvider == .openAICompatible && selectedCustomEndpointModel == composed {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack {
                            Label(endpoint.displayName, systemImage: "server.rack")
                            if !isPictureConversation && useSelectedModel && selectedCloudProvider == .openAICompatible,
                               CustomEndpointRegistry.resolve(selectedCustomEndpointModel)?.endpoint.id == endpoint.id {
                                Spacer()
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.accentColor)
                            }
                        }
                    }
                }
            }

            // Draw Things Models - only show if configured and models available
            let drawThingsURL = UserDefaults.standard.string(forKey: "DrawThings_Server_URL") ?? ""
            if !drawThingsURL.isEmpty && !availableDrawThingsModels.isEmpty {
                Menu {
                    ForEach(availableDrawThingsModels) { model in
                        Button(action: {
                            // Store the file name — that's the only identifier
                            // the server understands.
                            UserDefaults.standard.set(model.file, forKey: "SelectedDrawThingsModel")
                            UserDefaults.standard.set(model.file, forKey: "DrawThings_Model")
                            switchToModel(provider: .drawThings, model: model.file)
                        }) {
                            HStack {
                                Text(model.isVideo ? "\(model.name) (video)" : model.name)
                                if !isPictureConversation && useSelectedModel && selectedCloudProvider == .drawThings && selectedDrawThingsModel == model.file {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack {
                        Label("Draw Things (Images)", systemImage: "paintbrush")
                        if !isPictureConversation && useSelectedModel && selectedCloudProvider == .drawThings {
                            Spacer()
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.accentColor)
                        }
                    }
                }
            }

            // ComfyUI — checkpoints and imported workflows
            if !comfyUIServerURL.isEmpty && !ComfyUISettings.allSelections.isEmpty {
                Menu {
                    ForEach(ComfyUISettings.allSelections, id: \.self) { selection in
                        Button(action: {
                            switchToModel(provider: .comfyUI, model: selection)
                        }) {
                            HStack {
                                Text(ComfyUISettings.selectionLooksLikeVideo(selection)
                                     ? "\(ComfyUISettings.displayName(for: selection)) (video)"
                                     : ComfyUISettings.displayName(for: selection))
                                if !isPictureConversation && useSelectedModel && selectedCloudProvider == .comfyUI && selectedComfyUIModel == selection {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack {
                        Label("ComfyUI (Images & Video)", systemImage: "point.3.filled.connected.trianglepath.dotted")
                        if !isPictureConversation && useSelectedModel && selectedCloudProvider == .comfyUI {
                            Spacer()
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.accentColor)
                        }
                    }
                }
            }

            // LocalAI — picture and video models
            if !localAIServerURL.isEmpty && !LocalAISettings.cachedModels.isEmpty {
                Menu {
                    ForEach(LocalAISettings.cachedModels, id: \.self) { model in
                        Button(action: {
                            switchToModel(provider: .localAI, model: model)
                        }) {
                            HStack {
                                Text(LocalAISettings.isVideoModel(model) ? "\(model) (video)" : model)
                                if !isPictureConversation && useSelectedModel && selectedCloudProvider == .localAI && selectedLocalAIModel == model {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack {
                        Label("LocalAI (Images & Video)", systemImage: "cpu")
                        if !isPictureConversation && useSelectedModel && selectedCloudProvider == .localAI {
                            Spacer()
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.accentColor)
                        }
                    }
                }
            }

            // AWS Bedrock Models - show if credentials are configured
            if BedrockAuth.hasCredentials {
                Menu {
                    ForEach(availableBedrockModels, id: \.modelID) { model in
                        Button(action: {
                            switchToModel(provider: .bedrock, model: model.modelID)
                        }) {
                            HStack {
                                Text("\(model.displayName) (\(model.provider))")
                                if !isPictureConversation && useSelectedModel && selectedCloudProvider == .bedrock && selectedBedrockModel == model.modelID {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack {
                        Label("AWS Bedrock", systemImage: "cloud.fill")
                        if !isPictureConversation && useSelectedModel && selectedCloudProvider == .bedrock {
                            Spacer()
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.accentColor)
                        }
                    }
                }
            }
        }
        .simultaneousGesture(
            TapGesture()
                .onEnded { _ in
                    // Refresh models when Select Model menu is about to open
                    let timeSinceLastRefresh = Date().timeIntervalSince(lastModelRefreshTime)
                    if timeSinceLastRefresh > 30 {
                        Task {
                            await refreshAllModels()
                        }
                        lastModelRefreshTime = Date()
                    }
                }
        )
    }
    
    // MARK: - Messages Scroll View
    private var messagesScrollView: some View {
        // Defense-in-depth: never render private message content before the user
        // authenticates, even if the scene-level privacy blur is somehow removed early.
        if chatModel.current?.isPrivate == true && !chatModel.isPrivateSectionUnlocked {
            return AnyView(
                VStack {
                    Spacer()
                    Image(systemName: "lock.fill")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary)
                    Text("Locked")
                        .font(.title3)
                        .foregroundColor(.secondary)
                        .padding(.top, 8)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            )
        }
        return AnyView(ScrollViewReader { proxy in
            ScrollView {
                LazyVStack {
                    let messages = chatModel.current?.messages ?? []
                    
                    ForEach(messages) { message in
                        MessageView(
                            currentMessage: message,
                            isPrivate: chatModel.current?.isPrivate ?? false,
                            onRetry: message.isCurrentUser ? {
                                // Retry with attachments restored
                                retryMessage(message)
                            } : nil,
                            onDelete: {
                                deleteMessage(message)
                            },
                            onRepeat: message.isCurrentUser ? {
                                // Show repeat prompt dialog
                                repeatPromptMessage = message
                                showRepeatPromptDialog = true
                            } : nil,
                            onSwitchModel: { provider, model in
                                switchToModel(provider: provider, model: model)
                            },
                            onOpenInGallery: { filename in
                                openMediaGalleryAtImage(filename: filename)
                            },
                            onOpenVideoInGallery: { filename in
                                openMediaGalleryAtVideo(filename: filename)
                            },
                            livePreviewConversationID: livePreviewConversationID(for: message, in: messages)
                        )
                        .id(message)
                            .contextMenu {
                                if message.isCurrentUser {
                                    Button(action: {
                                        // Retry with attachments restored
                                        retryMessage(message)
                                    }) {
                                        Label("Retry This Query", systemImage: "arrow.clockwise")
                                    }

                                    Button(action: {
                                        // Show repeat prompt dialog
                                        repeatPromptMessage = message
                                        showRepeatPromptDialog = true
                                    }) {
                                        Label("Repeat Prompt...", systemImage: "repeat")
                                    }

                                    Button(action: {
                                        // Copy message content to clipboard
                                        #if os(iOS)
                                        UIPasteboard.general.string = message.content
                                        #else
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(message.content, forType: .string)
                                        #endif
                                    }) {
                                        Label("Copy Message", systemImage: "doc.on.doc")
                                    }
                                } else {
                                    // Bot message context menu
                                    Button(action: {
                                        // Copy message content to clipboard
                                        #if os(iOS)
                                        UIPasteboard.general.string = message.content
                                        #else
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(message.content, forType: .string)
                                        #endif
                                    }) {
                                        Label("Copy Message", systemImage: "doc.on.doc")
                                    }

                                    // Show model info and switch option if available
                                    if let provider = message.generatedByProvider, let model = message.generatedByModel {
                                        Divider()

                                        Button(action: {
                                            switchToModel(provider: provider, model: model)
                                        }) {
                                            Label("Switch to \(getModelDisplayName(provider: provider, model: model))", systemImage: "arrow.triangle.2.circlepath")
                                        }

                                        Text("Generated by: \(getModelDisplayName(provider: provider, model: model))")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                }

                                Divider()

                                Button(role: .destructive, action: {
                                    deleteMessage(message)
                                }) {
                                    Label("Delete Message", systemImage: "trash")
                                }
                            }
                    }

                    // MARK: Inline Tool Call Approval (local Code Session)
                    inlineToolCallApprovalView

                    // Live code session activity feed — shows last 5 tool actions while running
                    if codeSessionManager.isActive && codeSessionManager.activeConversationID == chatModel.current?.id && codeSessionManager.agenticLoopTask != nil {
                        CodeSessionLiveActivityView(sessionManager: codeSessionManager)
                            .id("live-session-\(codeSessionManager.executedResults.count)-\(codeSessionManager.currentToolName ?? "")")
                            .padding(.horizontal, 16)
                            .padding(.vertical, 4)
                    }

                    // Remote code session live activity (iOS) — mirrors local live activity for Mac-side work
                    #if os(iOS)
                    if chatModel.current?.remoteDispatchIsSticky == true,
                       let session = remoteCodeSessionMonitor.activeSession,
                       session.isActive,
                       !remoteCodeSessionMonitor.lastKnownToolActivity.isEmpty {
                        RemoteCodeSessionLiveActivityView(
                            session: session,
                            activity: remoteCodeSessionMonitor.lastKnownToolActivity
                        )
                        .padding(.horizontal, 16)
                        .padding(.vertical, 4)
                    }
                    #endif

                    // Remote tool approval cards (iOS) — shown inline at the bottom of conversation
                    #if os(iOS)
                    if chatModel.current?.remoteDispatchIsSticky == true {
                        let pendingApprovals = RemoteApprovalManager.shared.pendingRequests.filter {
                            $0.sourceDeviceID == DeviceIdentification.deviceID
                        }
                        ForEach(pendingApprovals, id: \.id) { request in
                            remoteToolApprovalCardForRequest(request)
                        }
                    }
                    #endif

                    // macOS-only: GeometryReader on the bottom anchor +
                    // PreferenceKey wire feed the floating jump-to-bottom
                    // button. On iOS this fires on every layout pass during
                    // streaming and the cumulative cost was making the chat
                    // visibly lag — iOS users typically scroll directly, so
                    // skip the feature there entirely.
                    #if os(macOS)
                    Color.clear
                        .frame(height: 1)
                        .id("bottom")
                        .background(
                            GeometryReader { geo in
                                let containerHeight = geo.bounds(of: .named("messagesScrollContainer"))?.height ?? .infinity
                                let anchorMaxY = geo.frame(in: .named("messagesScrollContainer")).maxY
                                // 120pt grace so jiggle from streaming
                                // / spinner doesn't toggle the button.
                                let visible = anchorMaxY <= containerHeight + 120
                                Color.clear.preference(
                                    key: MessagesBottomVisiblePreferenceKey.self,
                                    value: visible
                                )
                            }
                        )
                    #else
                    Color.clear
                        .frame(height: 1)
                        .id("bottom")
                    #endif
                }
                .onAppear {
                    scrollToBottom(with: proxy)
                }
                .onChange(of: scrollID) { _, _ in
                    // Explicit user-action scrolls (send button, conversation switch).
                    scrollToBottom(with: proxy)
                }
                .onChange(of: chatModel.current?.messages.count) { _, _ in
                    // New message added — keep us at the bottom.
                    scrollToBottom(with: proxy)
                }
                .onChange(of: chatModel.current?.messages.last?.content) { _, _ in
                    // Per-token follow during streaming. Never animate this
                    // (see scrollToBottom). The .sizeChanges anchor below
                    // keeps the bottom pinned as the reply grows.
                    let isStreaming = loading || (chatModel.current.map { conversationBots[$0.id]?.working ?? false } ?? false)
                    guard isStreaming, autoScroll else { return }
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
                // Scroll when remote approval cards or code session activity appear/change (iOS)
                #if os(iOS)
                .onChange(of: RemoteApprovalManager.shared.pendingRequests.count) { _, _ in
                    scrollToBottom(with: proxy)
                }
                .onChange(of: remoteCodeSessionMonitor.lastKnownToolActivity.count) { _, _ in
                    scrollToBottom(with: proxy)
                }
                #endif
                .onChange(of: codeSessionManager.pendingToolCalls.count) { _, _ in
                    scrollToBottom(with: proxy)
                }
                #if os(macOS)
                .onChange(of: codeSessionManager.workspaceFeedback) { _, newFeedback in
                    if let feedback = newFeedback {
                        withAnimation {
                            codeSessionFeedbackMessage = feedback.message
                            codeSessionFeedbackIsError = feedback.isError
                        }
                        // Clear source after consuming
                        codeSessionManager.workspaceFeedback = nil
                    }
                }
                #endif
            }
            // Chat UX anchors:
            //   - `.initialOffset` = .bottom — long convo opens at the latest
            //     message.
            //   - `.alignment`     = .top    — short content stays top-aligned
            //     instead of awkwardly hanging off the bottom.
            //   - `.sizeChanges`   = .bottom — native pinning during content
            //     growth (markdown re-renders, streaming). Coalesces inside
            //     SwiftUI's layout pipeline so the per-token scrollTo above
            //     doesn't have to fight rapid layout passes.
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .alignment)
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
            .scrollClipDisabled(true)
            .ignoresSafeArea(edges: [.top, .bottom])
            // Named coordinate space lets the bottom anchor's GeometryReader
            // measure its frame relative to the visible scroll area.
            .coordinateSpace(name: "messagesScrollContainer")
            .onPreferenceChange(MessagesBottomVisiblePreferenceKey.self) { visible in
                if isAtScrollBottom != visible {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        isAtScrollBottom = visible
                    }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !isAtScrollBottom {
                    Button {
                        withAnimation(.easeInOut(duration: 0.22)) {
                            proxy.scrollTo("bottom", anchor: .bottom)
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.primary)
                            .frame(width: 36, height: 36)
                            .background(
                                Circle()
                                    .fill(Color.gray.opacity(0.18))
                                    .overlay(
                                        Circle().stroke(Color.gray.opacity(0.32), lineWidth: 0.5)
                                    )
                            )
                            .glassEffect(.regular, in: .circle)
                    }
                    .buttonStyle(.plain)
                    .help("Jump to latest message")
                    .padding(.trailing, 14)
                    .padding(.bottom, 14)
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
                }
            }
        }
        .id(chatModel.current?.id) // Force recreation when conversation changes
        ) // AnyView
    }

    // MARK: - Inline Tool Call Approval View (local Code Session)

    @ViewBuilder
    private var inlineToolCallApprovalView: some View {
        let codeSession = codeSessionManager
        let pending = codeSession.pendingToolCalls.filter { $0.status == .pending }

        // Only show approval UI when viewing the conversation that owns the pending tool calls
        if codeSession.isActive && !pending.isEmpty && codeSession.activeConversationID == chatModel.current?.id {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .foregroundColor(.orange)
                    Text("Tool \(pending.count == 1 ? "Call" : "Calls") Awaiting Approval")
                        .font(.headline)
                        .foregroundColor(.orange)
                    Spacer()
                }

                ForEach(pending) { call in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Image(systemName: inlineToolIcon(for: call.tool))
                                .foregroundColor(.orange)
                                .font(.body)
                            Text(call.description)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                            Spacer()
                        }

                        if let note = call.safetyNote, !note.isEmpty {
                            Label(note, systemImage: "shield.lefthalf.filled")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        // Every parameter in full (what terminal_send types, the JS, the URL and its query, replacement
                        // text, rename targets, commit messages, MCP arguments), each one tap from fully visible. The
                        // card used to show a 2-line description and a 2000-character prefix of `content`.
                        ScrollView {
                            VStack(alignment: .leading, spacing: 4) {
                                if let command = call.parameters["command"] {
                                    Text("$ \(command)")
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundColor(.secondary)
                                        .textSelection(.enabled)
                                }
                                ApprovalAllParametersView(call: call, skipping: ["command"])
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 260)

                        HStack(spacing: 8) {
                            Button(action: {
                                codeSession.approveToolCall(call)
                            }) {
                                Label("Approve", systemImage: "checkmark.circle.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.green)
                            .controlSize(.small)

                            #if os(macOS)
                            if call.tool == "run_command", let cmd = call.parameters["command"],
                               CodeSessionManager.alwaysAllowableBinary(forCommand: cmd) != nil {
                                Button(action: {
                                    codeSession.approveToolCall(call, alwaysAllow: true)
                                }) {
                                    Label("Approve & Always Allow", systemImage: "checkmark.shield")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            #endif

                            Button(action: {
                                codeSession.rejectToolCall(call)
                            }) {
                                Label("Reject", systemImage: "xmark.circle")
                            }
                            .buttonStyle(.bordered)
                            .tint(.red)
                            .controlSize(.small)

                            Spacer()

                            if codeSession.autoMode == .off {
                                Button(action: {
                                    codeSession.enableSmartAutoAndReevaluatePending()
                                }) {
                                    Label("Enable Smart Auto", systemImage: "checkmark.shield.fill")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }

                            // Approve all button when multiple pending
                            if pending.count > 1 {
                                Button(action: {
                                    for c in pending {
                                        codeSession.approveToolCall(c, bulk: true)   // round 14: never trusts a repository
                                    }
                                }) {
                                    Label("Approve All", systemImage: "checkmark.circle.fill")
                                }
                                .buttonStyle(.bordered)
                                .tint(.green)
                                .controlSize(.small)
                            }
                        }
                    }
                    .padding(10)
                    .background(Color.orange.opacity(0.06))
                    .cornerRadius(10)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.orange.opacity(0.3), lineWidth: 1)
                    )
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
    }

    private func inlineToolIcon(for tool: String) -> String { ChatPresentation.inlineToolIcon(for: tool) }

    // MARK: - Code Session Sidebar (macOS)
    //
    // Draggable HSplitView sidebar shown to the right of the conversation
    // whenever a code session is active for the current chat. Layout:
    //   header strip (workspace name, server :port, iter counter, gear)
    //   VSplitView (resizable vertically):
    //     browser (top)
    //     tool-call activity list (bottom)
    // The gear icon in the header strip opens the full CodeSessionView
    // sheet (workspaces, security/command lists, git, skills, etc.).
    #if os(macOS)
    /// Inline thumbnail for a browser_screenshot tool result. The output
    /// string is one of:
    ///   - "![browser_screenshot](data:image/png;base64,...)" (fallback)
    ///   - "[screenshot saved: <filename> ... attached to the conversation]"
    /// Both resolve to an NSImage we display at a fixed thumb height.
    @ViewBuilder
    private func sidebarScreenshotThumbnail(output: String) -> some View {
        let image: NSImage? = {
            // Saved-to-disk form: pull filename out of the marker string,
            // load from Documents/GeneratedImages/. Try both the public and
            // private subdirectories — the marker doesn't disambiguate
            // and a screenshot taken in a private conversation lives in
            // PrivateGeneratedImages.
            if let filename = Self.extractImageAttachmentFilenames(from: output).first {
                // ImageEncryptionHelper.saveGeneratedImage uses iCloud
                // Documents when iCloud is available; fall back to the
                // local sandbox Documents for older installs.
                var roots: [URL] = [Storage.getURL(for: .cloud)]
                let local = Storage.getURL(for: .documents)
                if local.path != roots.first?.path { roots.append(local) }
                for docs in roots {
                    for sub in ["GeneratedImages", "PrivateGeneratedImages"] {
                        let url = docs.appendingPathComponent(sub).appendingPathComponent(filename)
                        if let img = NSImage(contentsOf: url) { return img }
                    }
                }
            }
            // Data-URL fallback.
            if let dataMarker = output.range(of: "base64,") {
                let payload = String(output[dataMarker.upperBound...])
                let cleaned = payload.trimmingCharacters(in: CharacterSet(charactersIn: ")\n "))
                if let data = Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters),
                   let img = NSImage(data: data) {
                    return img
                }
            }
            return nil
        }()
        if let image = image {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxHeight: 140)
                .cornerRadius(4)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color.secondary.opacity(0.3), lineWidth: 0.5)
                )
        } else {
            Text(output.replacingOccurrences(of: "\n", with: " "))
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .lineLimit(2)
                .truncationMode(.tail)
        }
    }

    @ViewBuilder
    private var codeSessionSidebar: some View {
        VStack(spacing: 0) {
            sidebarHeaderStrip
            Divider()
            // One main section at a time; optional split below
            if let split = sidebarModel.splitSection {
                VSplitView {
                    sidebarSectionBody(sidebarModel.section)
                        .frame(minHeight: 160, idealHeight: 280)
                    sidebarSectionBody(split)
                        .frame(minHeight: 120, idealHeight: 200)
                }
            } else {
                sidebarSectionBody(sidebarModel.section)
            }
        }
        .background(Color(NSColor.windowBackgroundColor))
    }

    @ViewBuilder
    private func sidebarSectionBody(_ section: CodeSessionSidebarSection) -> some View {
        switch section {
        case .browser:
            sidebarBrowserSection
        case .terminal:
            sidebarTerminalSection
        case .activity:
            sidebarActivityList
        }
    }

    /// Capsule section tab — selected section is filled.
    private func sidebarSectionTab(
        _ section: CodeSessionSidebarSection
    ) -> some View {
        let on = sidebarModel.section == section
        return Button {
            withAnimation(.easeInOut(duration: 0.12)) {
                sidebarModel.show(section)
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: section.icon)
                    .font(.system(size: 10, weight: .semibold))
                Text(section.title)
                    .font(.system(size: 10, weight: .medium))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .foregroundColor(on ? .white : .primary)
            .background(
                Group {
                    if on {
                        Capsule().fill(section.accent)
                    } else {
                        Capsule()
                            .fill(Color.gray.opacity(0.12))
                            .overlay(Capsule().stroke(Color.gray.opacity(0.25), lineWidth: 0.5))
                    }
                }
            )
        }
        .buttonStyle(.plain)
        .help("Show \(section.title) section")
        .contextMenu {
            Button(sidebarModel.splitSection == section ? "Remove split" : "Split below") {
                sidebarModel.toggleSplit(section)
            }
            .disabled(sidebarModel.section == section && sidebarModel.splitSection != section)
        }
    }

    /// Small circular icon button used for gear / inspector / close actions.
    private func sidebarCircleButton(
        icon: String,
        tint: Color = .secondary,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(tint)
                .frame(width: 22, height: 22)
                .background(
                    Circle()
                        .fill(Color.gray.opacity(0.12))
                        .overlay(Circle().stroke(Color.gray.opacity(0.25), lineWidth: 0.5))
                )
        }
        .buttonStyle(.plain)
        .help(help)
    }

    @ViewBuilder
    private var sidebarHeaderStrip: some View {
        let session = codeSessionManager
        HStack(spacing: 6) {
            // Workspace + server status pill (read-only status, NOT a button)
            HStack(spacing: 4) {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(.accentColor)
                if let workspace = session.workspaceURLs.first {
                    Text(workspace.lastPathComponent)
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text("Code Session")
                        .font(.system(size: 10, weight: .semibold))
                }
                if LocalHTTPServer.shared.isRunning {
                    Text(":\(LocalHTTPServer.shared.boundPort)")
                        .font(.system(size: 9))
                        .foregroundColor(.green)
                }
                if session.currentIterationCount > 0 {
                    Text("· iter \(session.currentIterationCount)")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(Color.gray.opacity(0.08))
                    .overlay(Capsule().stroke(Color.gray.opacity(0.18), lineWidth: 0.5))
            )

            Spacer(minLength: 4)

            // Main section tabs — one at a time (right-click → split)
            ForEach(CodeSessionSidebarSection.allCases) { sec in
                sidebarSectionTab(sec)
            }

            sidebarCircleButton(
                icon: "slider.horizontal.3",
                tint: .secondary,
                help: "Code Session settings"
            ) {
                if AriSuite.shared.require(.codeSession) { showingCodeSessionSheet = true }
            }
            sidebarCircleButton(
                icon: "xmark",
                tint: .secondary,
                help: "Hide sidebar"
            ) {
                withAnimation(.easeInOut(duration: 0.12)) {
                    sidebarVisible = false
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    // MARK: - Live Terminal sidebar panel (multi-session)

    @ViewBuilder
    private var sidebarTerminalSection: some View {
        VStack(spacing: 0) {
            // Session tabs — multiple shells side by side via tab strip
            HStack(spacing: 4) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(terminalSessions.sessions) { item in
                            terminalSessionChip(item)
                        }
                    }
                }
                Button {
                    _ = terminalSessions.addSession()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.green)
                        .frame(width: 22, height: 22)
                        .background(
                            Circle()
                                .fill(Color.green.opacity(0.12))
                                .overlay(Circle().stroke(Color.green.opacity(0.3), lineWidth: 0.5))
                        )
                }
                .buttonStyle(.plain)
                .help("New terminal session")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.08))

            if let selected = terminalSessions.selected {
                if selected.isPrimary {
                    TerminalSidebarView(
                        console: selected.console,
                        session: codeSessionManager,
                        isAgentPrimary: true
                    )
                    .id(selected.id)
                } else {
                    PTYTerminalPane(item: selected, pty: selected.pty, session: codeSessionManager)
                        .id(selected.id)
                }
            } else {
                Text("No terminal sessions")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func terminalSessionChip(_ item: TerminalSessionItem) -> some View {
        let on = terminalSessions.selectedID == item.id
        let isPrimary = item.isPrimary
        return HStack(spacing: 4) {
            Button {
                terminalSessions.select(item.id)
            } label: {
                TerminalSessionChipLabel(item: item, pty: item.pty, isOn: on)
            }
            .buttonStyle(.plain)
            .help(isPrimary ? "Agent console (run_command output + one-shot commands)" : "Interactive terminal — your login shell in a real PTY")

            if !isPrimary && terminalSessions.sessions.count > 1 {
                Button {
                    terminalSessions.closeSession(item.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close session")
            }
        }
    }

    /// Tab chip that follows the shell-reported title of a PTY session.
    private struct TerminalSessionChipLabel: View {
        @ObservedObject var item: TerminalSessionItem
        @ObservedObject var pty: PTYShellSession
        let isOn: Bool

        var body: some View {
            HStack(spacing: 3) {
                Image(systemName: item.isPrimary ? "terminal.fill" : "terminal")
                    .font(.system(size: 9, weight: .semibold))
                Text(item.displayTitle)
                    .font(.system(size: 10, weight: isOn ? .semibold : .regular))
                    .lineLimit(1)
                if !item.isPrimary {
                    Circle()
                        .fill(pty.isAlive ? Color.cyan : Color.gray.opacity(0.5))
                        .frame(width: 5, height: 5)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .foregroundColor(isOn ? .white : .primary)
            .background(
                Capsule().fill(isOn ? Color.green.opacity(0.85) : Color.gray.opacity(0.12))
            )
        }
    }

    /// Real terminal tab: the user's login shell inside a PTY, rendered by SwiftTerm.
    private struct PTYTerminalPane: View {
        @ObservedObject var item: TerminalSessionItem
        @ObservedObject var pty: PTYShellSession
        @ObservedObject var session: CodeSessionManager
        @State private var startAttempted = false

        private var launchDirectory: URL {
            session.workspaceURLs.first ?? FileManager.default.homeDirectoryForCurrentUser
        }

        var body: some View {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "terminal")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.cyan)
                    Text(pty.title.isEmpty ? item.title : pty.title)
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                    Text(backendBadge)
                        .font(.system(size: 8, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill((pty.backend == .helper ? Color.green : Color.orange).opacity(0.15)))
                        .foregroundColor(pty.backend == .helper ? .green : .orange)
                        .help(pty.backend?.rawValue ?? "Not running")
                    if pty.isStarting {
                        ProgressView().controlSize(.mini)
                    }
                    Spacer(minLength: 4)
                    Text("\(pty.cols)×\(pty.rows)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(.secondary)
                    if !pty.cwdDisplay.isEmpty {
                        Text(URL(fileURLWithPath: pty.cwdDisplay).lastPathComponent)
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .help(pty.cwdDisplay)
                    }
                    if pty.isAlive {
                        Button {
                            pty.sendKey("ctrl-c")
                        } label: {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(.red)
                        }
                        .buttonStyle(.plain)
                        .help("Send ⌃C")
                        Button {
                            pty.stop()
                        } label: {
                            Image(systemName: "xmark.circle")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Hang up this shell")
                    } else {
                        Button {
                            launch(cols: pty.cols, rows: pty.rows)
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(.green)
                        }
                        .buttonStyle(.plain)
                        .help("Start a new shell in this tab")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.15))

                TerminalEmulatorView(stream: pty, onReady: { cols, rows in
                    if !startAttempted { launch(cols: cols, rows: rows) }
                })
                .background(Color(white: 0.07))

                if let err = pty.lastError {
                    Text(err)
                        .font(.system(size: 8))
                        .foregroundColor(.orange)
                        .lineLimit(2)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(NSColor.controlBackgroundColor))
                } else if pty.backend == .sandboxedProcess {
                    Text("Running inside the App Sandbox — Homebrew and other host tools may fail. Install the Shell Helper (Code Session gear → Setup Shell Helper) for a real host shell.")
                        .font(.system(size: 8))
                        .foregroundColor(.orange)
                        .lineLimit(2)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(NSColor.controlBackgroundColor))
                }
            }
        }

        private var backendBadge: String {
            switch pty.backend {
            case .helper: return "Host shell"
            case .sandboxedProcess: return "Sandboxed"
            case nil: return pty.exitStatus == nil ? "Idle" : "Exited"
            }
        }

        private func launch(cols: Int, rows: Int) {
            startAttempted = true
            do {
                try pty.start(workspace: launchDirectory, cols: cols, rows: rows)
            } catch {
                // lastError surfaces in the pane footer.
            }
        }
    }

    /// Agent console: streams `run_command` output, accepts one-shot user commands.
    private struct TerminalSidebarView: View {
        @ObservedObject var console: TerminalConsole
        @ObservedObject var session: CodeSessionManager
        /// True when this is the shared agent console (run_command streams here).
        var isAgentPrimary: Bool = true
        @State private var autoScroll = true

        var body: some View {
            VStack(spacing: 0) {
                // Toolbar
                HStack(spacing: 6) {
                    Image(systemName: "terminal.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.green)
                    Text(isAgentPrimary ? "Agent" : "Session")
                        .font(.system(size: 10, weight: .semibold))
                    Text(sandboxModeBadge)
                        .font(.system(size: 8, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.green.opacity(0.15)))
                        .foregroundColor(.green)
                        .help(sandboxModeHelp)
                    if console.isRunning {
                        ProgressView()
                            .controlSize(.mini)
                        Text(console.currentCommand.map { String($0.prefix(40)) } ?? "running…")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    let cwdShow = console.workingDirectoryDisplay
                    if !cwdShow.isEmpty {
                        Text(URL(fileURLWithPath: cwdShow).lastPathComponent)
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .help(cwdShow)
                    }
                    Button {
                        _ = TerminalSessionStore.shared.addSession()
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(.green)
                    }
                    .buttonStyle(.plain)
                    .help("Open an interactive terminal (your login shell in a real PTY)")
                    if console.isRunning && isAgentPrimary {
                        Button {
                            session.cancelRunningShellCommand()
                        } label: {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(.red)
                        }
                        .buttonStyle(.plain)
                        .help("Stop running command")
                    }
                    Button {
                        console.clear()
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear terminal")
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(console.plainTextTranscript, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Copy transcript")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.15))

                // Scrollable log
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(console.lines) { line in
                                Text(line.text)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(color(for: line.kind))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                                    .id(line.id)
                            }
                        }
                        .padding(8)
                    }
                    .background(Color.black.opacity(0.85))
                    .onChange(of: console.lines.count) { _, _ in
                        if autoScroll, let last = console.lines.last {
                            withAnimation(.easeOut(duration: 0.1)) {
                                proxy.scrollTo(last.id, anchor: .bottom)
                            }
                        }
                    }
                }

                // Input bar — one-shot commands through the same path as the agent's run_command
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(promptPrefix)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.green)
                        TextField(
                            console.isRunning
                                ? "Command running… (Stop to cancel)"
                                : "one-shot command · ↑/↓ history · ▶ for a real terminal",
                            text: $console.draftInput
                        )
                        .textFieldStyle(.plain)
                        .font(.system(size: 11, design: .monospaced))
                        .disabled(console.isRunning || !session.isActive)
                        .onSubmit { submitUserCommand() }
                        .onExitCommand { /* swallow */ }

                        Button {
                            console.draftInput = console.historyStep(-1)
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .disabled(console.commandHistory.isEmpty || console.isRunning)
                        .help("Previous command")

                        Button {
                            console.draftInput = console.historyStep(1)
                        } label: {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .disabled(console.commandHistory.isEmpty || console.isRunning)
                        .help("Next command")

                        Button {
                            submitUserCommand()
                        } label: {
                            Image(systemName: "return")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .disabled(console.isRunning || console.draftInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .help("Run command")
                    }

                    if !ShellExecutor.isHelperInstalled {
                        Text("Shell Helper not installed → Code Session gear → “Setup Shell Helper now” (grant Application Scripts once). Without it the App Sandbox hides Homebrew and breaks most CLIs.")
                            .font(.system(size: 8))
                            .foregroundColor(.orange)
                            .lineLimit(3)
                    } else {
                        Text("Helper ready: commands run with your login shell's PATH (Homebrew, nvm, cargo…). ▶ opens a full interactive terminal.")
                            .font(.system(size: 8))
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color(NSColor.controlBackgroundColor))
            }
        }

        private var promptPrefix: String {
            let base = session.workspaceURLs.first?.lastPathComponent ?? "ari"
            return "\(base) $"
        }

        private var sandboxModeBadge: String {
            if CodeSessionSandboxPolicy.allowsShellHelper && ShellExecutor.isHelperInstalled {
                return "Extended"
            }
            return "Sandbox"
        }

        private var sandboxModeHelp: String {
            if CodeSessionSandboxPolicy.allowsShellHelper && ShellExecutor.isHelperInstalled {
                return "Extended Shell Helper: full host CLIs, workspace-rooted cwd. Agent commands run UNCONFINED here."
            }
            return "Local Sandbox: agent commands run under a seatbelt profile (writes only in the workspace, no credential or home reads). This tab is your own shell. Enable Extended via Code Session → Setup Shell Access."
        }

        private func color(for kind: TerminalConsole.LineKind) -> Color {
            switch kind {
            case .command: return Color.cyan
            case .stdout: return Color.white.opacity(0.9)
            case .stderr: return Color.orange
            case .system: return Color.gray
            }
        }

        private func submitUserCommand() {
            let cmd = console.draftInput.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cmd.isEmpty, !console.isRunning else { return }
            console.draftInput = ""
            console.rememberUserCommand(cmd)
            Task {
                await session.runUserTerminalCommand(cmd)
            }
        }
    }

    // MARK: - Browser multi-tab sidebar

    @ViewBuilder
    private var sidebarBrowserSection: some View {
        let session = codeSessionManager
        let activeTab = browserTabs.selected
        let mgr = activeTab?.manager ?? SandboxedBrowserManager.shared

        VStack(spacing: 0) {
            // Browser tab strip
            HStack(spacing: 4) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(browserTabs.tabs) { tab in
                            browserTabChip(tab)
                        }
                    }
                }
                Button {
                    _ = browserTabs.addTab()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.accentColor)
                        .frame(width: 22, height: 22)
                        .background(
                            Circle()
                                .fill(Color.accentColor.opacity(0.12))
                                .overlay(Circle().stroke(Color.accentColor.opacity(0.3), lineWidth: 0.5))
                        )
                }
                .buttonStyle(.plain)
                .help("New browser tab")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.gray.opacity(0.06))

            HStack(spacing: 6) {
                sidebarCircleButton(icon: "chevron.left", help: "Back") {
                    mgr.goBack()
                }
                sidebarCircleButton(icon: "chevron.right", help: "Forward") {
                    mgr.goForward()
                }
                sidebarCircleButton(icon: "arrow.clockwise", help: "Reload") {
                    mgr.reload()
                }

                // Per-tab address draft (falls back to shared state for safety)
                TextField(
                    mgr.openWebBrowsingEnabled
                        ? "https://… or loopback / workspace path"
                        : "loopback URL or workspace path (enable Open Web for https://)",
                    text: browserAddressBinding(for: activeTab)
                )
                .textFieldStyle(.plain)
                .font(.system(size: 10))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(Color.gray.opacity(0.08))
                        .overlay(Capsule().stroke(Color.gray.opacity(0.25), lineWidth: 0.5))
                )
                .onSubmit { loadInlineBrowserAddress(into: mgr, tab: activeTab) }

                sidebarCircleButton(icon: "arrow.right", help: "Go") {
                    loadInlineBrowserAddress(into: mgr, tab: activeTab)
                }

                if LocalHTTPServer.shared.isRunning {
                    Button {
                        LocalHTTPServer.shared.stop()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "circle.fill")
                                .font(.system(size: 6))
                            Text("Serve :\(LocalHTTPServer.shared.boundPort)")
                                .font(.system(size: 9, weight: .medium))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .foregroundColor(.white)
                        .background(Capsule().fill(.green))
                    }
                    .buttonStyle(.plain)
                    .help("Stop loopback server")
                } else if let first = session.workspaceURLs.first {
                    Button {
                        try? LocalHTTPServer.shared.start(port: 0, servingRoot: first)
                    } label: {
                        Text("Serve")
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                Capsule()
                                    .fill(Color.gray.opacity(0.12))
                                    .overlay(Capsule().stroke(Color.gray.opacity(0.25), lineWidth: 0.5))
                            )
                    }
                    .buttonStyle(.plain)
                    .help("Serve the active workspace over loopback")
                }

                Toggle(isOn: Binding(
                    get: { mgr.openWebBrowsingEnabled },
                    set: { on in
                        // Global preference shared by all tabs
                        SandboxedBrowserManager.shared.openWebBrowsingEnabled = on
                        if on {
                            let raw = (activeTab?.addressDraft ?? inlineBrowserAddress)
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            if raw.hasPrefix("http://") || raw.hasPrefix("https://") || raw.contains(".") {
                                _ = mgr.load(raw)
                            }
                        }
                    }
                )) {
                    Text(mgr.openWebBrowsingEnabled ? "Open Web ON" : "Open Web OFF")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(mgr.openWebBrowsingEnabled ? .green : .secondary)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .help("Allow public HTTPS sites (LAN/private hosts stay blocked).")

                // The inspector can read the page's cookies and storage, so it is
                // only attachable in debug builds (see SandboxedBrowserManager.init).
                #if DEBUG
                sidebarCircleButton(
                    icon: "ladybug",
                    tint: .accentColor,
                    help: "Inspect in Safari (Develop → This Mac → Ari → Ari Browser)"
                ) {
                    openSafariForInspector()
                }
                #endif
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            if !mgr.openWebBrowsingEnabled {
                Text("Open Web is OFF — only loopback / workspace / trusted CDNs. Flip the switch to load https:// sites.")
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 4)
            } else if let blocked = mgr.lastBlockedURL {
                Text("Blocked: \(blocked) — \(mgr.rejectionReason(for: blocked))")
                    .font(.system(size: 9))
                    .foregroundColor(.orange)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 4)
            }

            SandboxedBrowserView(manager: mgr)
                .id(activeTab?.id ?? UUID())
                .frame(minHeight: 200, idealHeight: 320)
        }
    }

    private func browserTabChip(_ tab: BrowserTabItem) -> some View {
        let on = browserTabs.selectedID == tab.id
        let isPrimary = tab.manager.isPrimary
        return HStack(spacing: 4) {
            Button {
                browserTabs.select(tab.id)
                // Sync legacy draft for any leftover bindings
                inlineBrowserAddress = tab.addressDraft.isEmpty ? tab.manager.currentURL : tab.addressDraft
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: isPrimary ? "safari.fill" : "safari")
                        .font(.system(size: 9, weight: .semibold))
                    Text(tab.title)
                        .font(.system(size: 10, weight: on ? .semibold : .regular))
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .foregroundColor(on ? .white : .primary)
                .background(
                    Capsule().fill(on ? Color.accentColor : Color.gray.opacity(0.12))
                )
            }
            .buttonStyle(.plain)
            .help(isPrimary ? "Agent browser (browser_* tools)" : tab.title)

            if !isPrimary && browserTabs.tabs.count > 1 {
                Button {
                    browserTabs.closeTab(tab.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close tab")
            }
        }
    }

    private func browserAddressBinding(for tab: BrowserTabItem?) -> Binding<String> {
        if let tab {
            return Binding(
                get: {
                    tab.addressDraft.isEmpty ? tab.manager.currentURL : tab.addressDraft
                },
                set: { newValue in
                    tab.addressDraft = newValue
                    inlineBrowserAddress = newValue
                }
            )
        }
        return $inlineBrowserAddress
    }

    /// Submit the address-bar value to the selected browser tab. Mirrors the
    /// agentic `browser_open` tool's normalization: workspace-relative
    /// paths and bare-host inputs auto-route through the loopback server.
    private func loadInlineBrowserAddress(
        into manager: SandboxedBrowserManager? = nil,
        tab: BrowserTabItem? = nil
    ) {
        let mgr = manager ?? browserTabs.selected?.manager ?? SandboxedBrowserManager.shared
        let rawSource = tab?.addressDraft ?? browserTabs.selected?.addressDraft ?? inlineBrowserAddress
        let raw = rawSource.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }

        let lowered = raw.lowercased()
        let hasScheme = lowered.hasPrefix("http://") || lowered.hasPrefix("https://")
        if !hasScheme {
            if lowered.hasPrefix("localhost") || lowered.hasPrefix("127.0.0.1") || lowered.hasPrefix("[::1]") {
                _ = mgr.load("http://" + raw)
                return
            }

            Task { @MainActor in
                guard let first = codeSessionManager.workspaceURLs.first else {
                    mgr.lastBlockedURL = raw
                    return
                }
                let port = await LocalHTTPServer.shared.startAndWaitForReady(
                    port: 0,
                    servingRoot: first
                )
                guard let port = port else {
                    mgr.lastBlockedURL = raw
                    return
                }
                let path = raw.hasPrefix("/") ? raw : "/" + raw
                _ = mgr.load("http://127.0.0.1:\(port)\(path)")
            }
            return
        }

        _ = mgr.load(raw)
    }

    /// Pop Safari open so the user can attach the Web Inspector. WKWebView's
    /// isInspectable is set true in SandboxedBrowserManager.init (debug builds
    /// only), so once Safari is up the user goes Develop → [Mac Name] → Ari → Ari Browser.
    private func openSafariForInspector() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    @ViewBuilder
    private var sidebarActivityList: some View {
        let session = codeSessionManager
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Tool activity")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
                Button {
                    showingSessionDiffs = true
                } label: {
                    Label(
                        session.fileVersionStore.totalVersionCount > 0
                            ? "Diffs (\(session.fileVersionStore.totalVersionCount))"
                            : "Session diffs",
                        systemImage: "doc.text.magnifyingglass"
                    )
                    .font(.system(size: 10, weight: .medium))
                }
                .buttonStyle(.plain)
                .help("Edit timeline + GitHub-style working tree diffs")
                Text("\(session.executedResults.count) calls")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.gray.opacity(0.05))

            // Live multi-agent strip
            let runningAgents = subAgentRegistry.active.filter { $0.status == .running }
            if !runningAgents.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Agents (\(runningAgents.count) running)")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 10)
                    ForEach(runningAgents) { sub in
                        HStack(spacing: 6) {
                            ProgressView().scaleEffect(0.5).frame(width: 10, height: 10)
                            Image(systemName: sub.mode == .implement ? "point.3.connected.trianglepath.dotted" : "magnifyingglass")
                                .font(.system(size: 9))
                                .foregroundColor(sub.mode == .implement ? .orange : .cyan)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(sub.mode.rawValue): \(sub.description)")
                                    .font(.system(size: 10, weight: .medium))
                                    .lineLimit(1)
                                if let step = sub.steps.last {
                                    Text(step.summary)
                                        .font(.system(size: 9))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 2)
                    }
                }
                .padding(.vertical, 4)
                .background(Color.orange.opacity(0.06))
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if session.executedResults.isEmpty {
                        Text("No tools have run yet. They'll appear here as the AI uses them. Tap a row to expand full output.")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                    } else {
                        ForEach(session.executedResults) { r in
                            sidebarExpandableToolRow(r)
                        }
                        if let current = session.currentToolName {
                            HStack(alignment: .top, spacing: 6) {
                                ProgressView()
                                    .scaleEffect(0.55)
                                    .frame(width: 10, height: 10)
                                    .padding(.top, 2)
                                Text("\(current) \(session.currentToolSummary ?? "")")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 2)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(minHeight: 100)
        }
        .sheet(isPresented: $showingSessionDiffs) {
            SessionChangesDiffSheet(session: codeSessionManager)
        }
    }

    @ViewBuilder
    private func sidebarExpandableToolRow(_ r: ToolCallResult) -> some View {
        let expanded = expandedSidebarToolIDs.contains(r.id)
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: r.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .font(.system(size: 10))
                    .foregroundColor(r.success ? .green : .red)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(r.tool)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        if let summary = r.paramSummary, !summary.isEmpty {
                            Text(summary)
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .lineLimit(expanded ? 4 : 1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 0)
                        if let d = r.duration, d > 0.001 {
                            Text(String(format: "%.1fs", d))
                                .font(.system(size: 9))
                                .foregroundColor(.secondary)
                        }
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                    }
                    if r.tool == "browser_screenshot" || r.tool == "view_image", r.success {
                        sidebarScreenshotThumbnail(output: r.output)
                    }
                    if !r.success, let err = r.error, !err.isEmpty, !expanded {
                        Text(err.replacingOccurrences(of: "\n", with: " "))
                            .font(.system(size: 10))
                            .foregroundColor(.red.opacity(0.8))
                            .lineLimit(2)
                            .truncationMode(.tail)
                    }
                }
            }
            if expanded {
                if let err = r.error, !err.isEmpty {
                    Text(err)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.red)
                        .textSelection(.enabled)
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.08))
                        .cornerRadius(4)
                }
                if !r.output.isEmpty {
                    ScrollView {
                        Text(r.output)
                            .font(.system(size: 10, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(6)
                    }
                    .frame(maxHeight: 220)
                    .background(Color.black.opacity(0.06))
                    .cornerRadius(4)
                } else if r.error == nil || r.error?.isEmpty == true {
                    Text("(no output)")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .italic()
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            if expandedSidebarToolIDs.contains(r.id) {
                expandedSidebarToolIDs.remove(r.id)
            } else {
                expandedSidebarToolIDs.insert(r.id)
            }
        }
    }

    #endif

    // MARK: - Suggested Prompts View
    private var suggestedPromptsView: some View {
        GeometryReader { geometry in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(presentedPrompts, id: \.id) { prompt in
                        Button(action: {
                            inputText = "\(prompt.header) \(prompt.body)"
                            queryLLM()
                        }) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(prompt.header)
                                    .bold()
                                    .font(.headline)
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Text(prompt.body.count > 50 ? String(prompt.body.prefix(50)) + "..." : prompt.body)
                                    .font(.subheadline)
                                    .foregroundColor(.primary)
                                    .lineLimit(2)
                                    .truncationMode(.tail)
                            }
                            .padding(10)
                            .frame(width: min(geometry.size.width - 100, 280))
                        }
                        .background(Color.secondary.opacity(0.2))
                        .cornerRadius(15)
                        .buttonStyle(PlainButtonStyle())
                    }
                }
                .padding(.horizontal, 10)
            }
        }
        .frame(height: 80)
    }
    
    // MARK: - Remote Session Bar (Collapsible)

    @ViewBuilder
    private func queuedPromptsBar(conversationID: UUID, items: [QueuedPromptItem]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(items) { item in
                    HStack(spacing: 6) {
                        Image(systemName: "clock")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                        Text(item.text)
                            .font(.system(size: 13))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: 240, alignment: .leading)
                        Button(action: {
                            editQueuedPrompt(item.id, for: conversationID)
                        }) {
                            Image(systemName: "pencil")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Edit this queued prompt")
                        Button(action: {
                            removeQueuedPrompt(item.id, for: conversationID)
                        }) {
                            Image(systemName: "xmark")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Remove this queued prompt")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 14)
                            .fill(Color.secondary.opacity(0.15))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 0.5)
                    )
                }
            }
            .padding(.horizontal, 12)
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    @ViewBuilder
    private func remoteSessionBar(targetDeviceID: String) -> some View {
        let deviceName = AriHelpersRegistry.shared.registeredDevices.first(where: { $0.id == targetDeviceID })?.name ?? "Remote Device"
        let hasWorkspace = chatModel.current?.remoteDispatchWorkspacePath != nil

        VStack(spacing: 0) {
            // Header row — always visible, tap to expand/collapse
            remoteSessionBarHeader(deviceName: deviceName, canExpand: hasWorkspace)

            // Expanded controls — Code/Plan toggle, workspace, tokens, stop button
            if remoteSessionBarExpanded && hasWorkspace {
                Divider()
                    .padding(.vertical, 4)
                remoteCodeSessionStatusBar
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .background(Color.blue.opacity(0.25))
        .cornerRadius(10)
        .padding(.horizontal, 12)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    @ViewBuilder
    /// `canExpand` gates BOTH the chevron and the tap. The expanded section
    /// only exists when a workspace path is set, but the chevron used to be
    /// drawn unconditionally — so on a plain dispatch it advertised a
    /// disclosure that toggled state and revealed nothing.
    private func remoteSessionBarHeader(deviceName: String, canExpand: Bool) -> some View {
        let monitor = remoteCodeSessionMonitor
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                // Spinner when session is active, static icon when idle
                if monitor.isSessionActive {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .foregroundColor(.blue)
                        .font(.caption)
                }
                Text("Remote Session — \(deviceName)")
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundColor(.primary)
                    .lineLimit(1)

                Spacer()

                // Accumulated cost (always visible when available)
                if !monitor.costDisplay.isEmpty {
                    Text(monitor.costDisplay)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                if canExpand {
                    Image(systemName: remoteSessionBarExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                // X button — stops remote bot and ends session immediately
                Button(action: {
                    endRemoteSession()
                }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(PlainButtonStyle())
            }

            // Current tool activity — shown in collapsed state when session is running
            if !remoteSessionBarExpanded, monitor.isSessionActive {
                if let toolDisplay = monitor.activeSession?.currentToolSummary ?? monitor.activeSession?.currentToolName, !toolDisplay.isEmpty {
                    HStack(spacing: 4) {
                        Text(toolDisplay)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundColor(.blue)
                            .lineLimit(1)
                        Spacer()
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard canExpand else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                remoteSessionBarExpanded.toggle()
            }
        }
    }

    private func endRemoteSession() {
        withAnimation {
            // Send stop command to Mac
            if let tid = chatModel.current?.remoteDispatchTargetDeviceID {
                DispatchQueueProcessor.sendCodeSessionControl(
                    .init(action: .stop),
                    targetDeviceID: tid
                )
            }
            // Cancel any active queued prompts
            if let conversationID = chatModel.current?.id {
                chatModel.stopLocalExecution(for: conversationID)
                dispatchProcessor.cancelActivePrompts(conversationID: conversationID)
            }
            // End sticky session
            chatModel.current?.remoteDispatchIsSticky = false
            chatModel.current?.remoteDispatchTargetDeviceID = nil
            chatModel.current?.remoteDispatchWorkspacePath = nil
            chatModel.save()
            remoteCodeSessionMonitor.stopMonitoring()
            remoteSessionBarExpanded = false
        }
    }

    // MARK: - Remote Code Session Status Bar

    @State private var remoteSessionMode: String = "code"
    @State private var remoteSessionBarExpanded: Bool = false
    @State private var showRemoteWorkspacePicker = false
    @State private var showRemoteTerminals = false
    #if os(iOS)
    @ObservedObject private var remoteTerminals = RemoteTerminalDirectory.shared
    #endif

    @ViewBuilder
    private var remoteCodeSessionStatusBar: some View {
        let monitor = remoteCodeSessionMonitor
        let workspacePath = chatModel.current?.remoteDispatchWorkspacePath ?? ""
        let workspaceName = URL(fileURLWithPath: workspacePath).lastPathComponent

        VStack(spacing: 0) {
            HStack(spacing: 6) {
                // Code/Plan toggle
                Picker("", selection: $remoteSessionMode) {
                    Text("Code").tag("code")
                    Text("Plan").tag("plan")
                }
                .pickerStyle(.segmented)
                .frame(width: 100)
                .onChange(of: remoteSessionMode) { _, newMode in
                    if let targetDeviceID = chatModel.current?.remoteDispatchTargetDeviceID {
                        DispatchQueueProcessor.sendCodeSessionControl(
                            .init(action: .setMode, stringValue: newMode),
                            targetDeviceID: targetDeviceID
                        )
                    }
                }

                // Workspace name
                Text(workspaceName)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)

                Spacer()

                // Current tool activity
                if monitor.isSessionActive {
                    if let toolDisplay = monitor.activeSession?.currentToolSummary ?? monitor.activeSession?.currentToolName, !toolDisplay.isEmpty {
                        ProgressView()
                            .controlSize(.mini)
                        Text(toolDisplay)
                            .font(.caption2)
                            .foregroundColor(.blue)
                            .lineLimit(1)
                    } else {
                        Text("Waiting...")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }

            HStack(spacing: 8) {
                // Token count + cost
                if !monitor.tokenDisplay.isEmpty {
                    Text(monitor.tokenDisplay)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                if !monitor.costDisplay.isEmpty {
                    Text(monitor.costDisplay)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                // Step counter
                if !monitor.iterationDisplay.isEmpty {
                    Text("\(monitor.iterationDisplay) steps")
                        .font(.caption2)
                        .foregroundColor(
                            (monitor.activeSession?.currentIterationCount ?? 0) > (monitor.activeSession?.maxIterations ?? 50) - 5
                            ? .orange : .secondary
                        )
                }

                Spacer()

                // Add workspace button
                Button(action: { showRemoteWorkspacePicker = true }) {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 18))
                        .foregroundColor(.blue)
                }
                .buttonStyle(PlainButtonStyle())
                .frame(minWidth: 36, minHeight: 36) // iOS touch target

                #if os(iOS)
                // The Mac's mirrored terminals (TerminalMirrorSync)
                let terminalCount = remoteTerminals.sessions(on: chatModel.current?.remoteDispatchTargetDeviceID).count
                let liveTerminalCount = remoteTerminals.sessions(on: chatModel.current?.remoteDispatchTargetDeviceID).filter(\.isAlive).count
                Button(action: { showRemoteTerminals = true }) {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "terminal")
                            .font(.system(size: 16))
                            .foregroundColor(liveTerminalCount > 0 ? .cyan : .secondary)
                        if terminalCount > 0 {
                            Text("\(terminalCount)")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(liveTerminalCount > 0 ? Color.cyan : Color.gray))
                                .offset(x: 8, y: -6)
                        }
                    }
                }
                .buttonStyle(PlainButtonStyle())
                .frame(minWidth: 36, minHeight: 36)
                #endif

                // Stop button — matches local send button style (blue circle with stop icon)
                if monitor.isSessionActive {
                    Button(action: {
                        // Send stop command to Mac
                        if let targetDeviceID = chatModel.current?.remoteDispatchTargetDeviceID {
                            DispatchQueueProcessor.sendCodeSessionControl(
                                .init(action: .stop),
                                targetDeviceID: targetDeviceID
                            )
                        }
                        // Also cancel any active queued prompts for this conversation
                        if let conversationID = chatModel.current?.id {
                            chatModel.stopLocalExecution(for: conversationID)
                            dispatchProcessor.cancelActivePrompts(conversationID: conversationID)
                        }
                    }) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 14))
                            .foregroundColor(.white)
                            .padding(8)
                            .background(Color.blue)
                            .clipShape(Circle())
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .onAppear {
            // Sync mode from monitor
            remoteSessionMode = monitor.sessionMode
        }
        .onChange(of: monitor.sessionMode) { _, newMode in
            remoteSessionMode = newMode
        }
        .sheet(isPresented: $showRemoteWorkspacePicker) {
            remoteWorkspacePickerSheet
        }
        #if os(iOS)
        .sheet(isPresented: $showRemoteTerminals) {
            if let tid = chatModel.current?.remoteDispatchTargetDeviceID {
                RemoteTerminalsSheet(
                    executorDeviceID: tid,
                    deviceName: AriHelpersRegistry.shared.registeredDevices.first(where: { $0.id == tid })?.name ?? "Mac"
                )
            }
        }
        #endif
    }

    // MARK: - Remote Workspace Picker Sheet

    @ViewBuilder
    private var remoteWorkspacePickerSheet: some View {
        let targetDeviceID = chatModel.current?.remoteDispatchTargetDeviceID
        let device = AriHelpersRegistry.shared.registeredDevices.first(where: { $0.id == targetDeviceID })
        let projectPaths = device?.capabilities.availableProjectPaths ?? []

        NavigationView {
            List {
                if projectPaths.isEmpty {
                    Text("No project directories available on the remote device.\n\nUse \"Grant Project Access\" on the Mac to add directories.")
                        .foregroundColor(.secondary)
                        .font(.callout)
                } else {
                    // Round 17: the Mac refuses a workspace added from another device (the request used to be sent and silently dropped), so this
                    // lists the folders the Mac has granted and says where to add one. Nothing is sent.
                    Section(footer: Text("Workspaces are added on the Mac: choose Grant Project Access there. A peer cannot add a folder to a code session.")) {
                        ForEach(projectPaths, id: \.self) { path in
                            HStack {
                                Image(systemName: "folder")
                                    .foregroundColor(.blue)
                                VStack(alignment: .leading) {
                                    Text(URL(fileURLWithPath: path).lastPathComponent)
                                        .font(.body)
                                    Text(path)
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Mac Workspaces")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showRemoteWorkspacePicker = false }
                }
            }
        }
    }

    // MARK: - Remote Tool Approval Card

    /// Approval card shown inline in the conversation scroll view.
    @ViewBuilder
    private func remoteToolApprovalCardForRequest(_ request: RemoteApprovalRequest) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            remoteApprovalHeader(request: request)
            remoteApprovalToolCallsList(request: request)
            remoteApprovalButtons(request: request)
        }
        .padding(12)
        .background(Color.orange.opacity(0.08))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.orange.opacity(0.4), lineWidth: 1)
        )
        .cornerRadius(10)
        .padding(.horizontal, 16)
    }

    @ViewBuilder
    private func remoteApprovalHeader(request: RemoteApprovalRequest) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
                .font(.subheadline)
            Text("Approval Needed")
                .font(.subheadline)
                .fontWeight(.semibold)
            Spacer()
            Text("on \(request.executorDeviceName)")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    @ViewBuilder
    private func remoteApprovalToolCallsList(request: RemoteApprovalRequest) -> some View {
        if request.toolCalls.isEmpty {
            Text("Waiting for tool call details…")
                .font(.caption)
                .foregroundColor(.secondary)
                .italic()
        }

        ForEach(Array(request.toolCalls.enumerated()), id: \.offset) { _, toolCall in
            remoteApprovalToolCallRow(toolCall: toolCall)
        }
    }

    @ViewBuilder
    private func remoteApprovalToolCallRow(toolCall: RemoteApprovalRequest.RemoteToolCall) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // Always show description — guaranteed non-empty
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: toolIconName(for: toolCall.tool))
                    .font(.caption)
                    .foregroundColor(.orange)
                    .frame(width: 16)
                Text(toolCall.description)
                    .font(.system(.caption, design: .monospaced))
                    .fontWeight(.medium)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Full command for run_command
            if let command = toolCall.command, toolCall.tool == "run_command" {
                Text("$ \(command)")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // File path
            if let path = toolCall.path {
                Text(path)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }

            // Everything else the call runs with (patch changes, MCP arguments, the whole script, URLs), round 10
            if let summary = toolCall.summary {
                Text(summary)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }
            if let omitted = toolCall.omittedCharacters, omitted > 0 {
                Text("\(omitted) more characters are not shown here. Review this call on the Mac.")
                    .font(.caption2).fontWeight(.semibold).foregroundColor(.red)
            }

            // Content preview for write_file
            if let content = toolCall.content {
                Text(content)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }

            remoteApprovalDiffView(search: toolCall.search, replace: toolCall.replace)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(iOS)
        .background(Color(.systemGray6))
        #else
        .background(Color.black.opacity(0.05))
        #endif
        .cornerRadius(6)
    }

    @ViewBuilder
    private func remoteApprovalDiffView(search: String?, replace: String?) -> some View {
        if let search = search {
            VStack(alignment: .leading, spacing: 2) {
                Text("FIND:")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.red)
                    .fontWeight(.semibold)
                Text(search)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.red.opacity(0.85))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.08))
                    .cornerRadius(4)
            }
        }
        if let replace = replace {
            VStack(alignment: .leading, spacing: 2) {
                Text("REPLACE:")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.green)
                    .fontWeight(.semibold)
                Text(replace)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.green.opacity(0.85))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.green.opacity(0.08))
                    .cornerRadius(4)
            }
        }
    }

    @ViewBuilder
    private func remoteApprovalButtons(request: RemoteApprovalRequest) -> some View {
        HStack(spacing: 10) {
            // Round 10: Approve is offered only when the card shows every call whole. The old "Always" button is gone: the Mac
            // only ever approved the calls shown (never a standing setting), so the label promised more than it did.
            if request.toolCalls.allSatisfy({ RemoteApprovalManager.cardShowsWholeCall($0) }) {
                Button(action: {
                    RemoteApprovalManager.shared.respondToRequest(request.id, response: .approved)
                }) {
                    Text("Approve")
                        .font(.subheadline).fontWeight(.medium).foregroundColor(.white)
                        .frame(maxWidth: .infinity).padding(.vertical, 12)
                        .background(Color.green).cornerRadius(10)
                }
                .buttonStyle(PlainButtonStyle())
            } else {
                Text("Too long to approve here. Open Ari on the Mac.")
                    .font(.caption).foregroundColor(.secondary)
                    .frame(maxWidth: .infinity)
            }

            Button(action: {
                RemoteApprovalManager.shared.respondToRequest(request.id, response: .rejected)
            }) {
                Text("Reject")
                    .font(.subheadline).fontWeight(.medium).foregroundColor(.white)
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(Color.red).cornerRadius(10)
            }
            .buttonStyle(PlainButtonStyle())
        }
    }

    /// Get an SF Symbol name for a tool
    private func toolIconName(for tool: String) -> String { ChatPresentation.approvalToolIcon(for: tool) }

    // MARK: - Dispatch Queue Status Bar

    /// Whether the blue remote code session bar is visible (hides purple bar when true)
    private var isRemoteCodeSessionBarVisible: Bool {
        // Show on any device that is NOT the target executor
        chatModel.current?.remoteDispatchIsSticky == true &&
        chatModel.current?.remoteDispatchWorkspacePath != nil &&
        chatModel.current?.remoteDispatchTargetDeviceID != DeviceIdentification.deviceID
    }

    /// Persistent indicator for in-flight MLX model downloads. Renders as
    /// the dedicated MLXDownloadStatusPill subview so the @ObservedObject
    /// hookup to MLXModelDownloader.shared stays SCOPED to this row only.
    /// Previously this lived on ChatView itself, which meant EVERY
    /// download-progress publish (5+ Hz during an active download, plus
    /// every speed sample) re-evaluated the whole chat body — taps on the
    /// cog menu, conversation menu, and model picker felt sluggish on iOS
    /// because the body churn was constant.
    private var mlxDownloadStatusBar: some View {
        MLXDownloadStatusPill(openModelManagement: {
            showingModelDownload = true
        })
    }

    @ViewBuilder
    private var dispatchQueueStatusBar: some View {
        // Isolated so queue activity redraws only the banner — see
        // DispatchQueueBannerView. ChatView must NOT observe the dispatch
        // processor, or every tick rebuilds the whole chat screen.
        DispatchQueueBannerView(
            conversationID: chatModel.current?.id,
            isRemoteCodeSessionBarVisible: isRemoteCodeSessionBarVisible
        )
    }
    /// Begin running a confirmed template. `permutations` is what the user
    /// settled on — everything the template expands to, or the subset left
    /// after switching parts of it off in the confirmation tree.
    private func startTemplateRun(_ confirmation: TemplateConfirmation, permutations: [String]) {
        guard !permutations.isEmpty else { return }
        // Repeating a template runs the whole permutation set again,
        // which is what "repeat 3×" means for a 12-prompt template.
        templatePermutations = confirmation.repeatCount > 1
            ? Array(repeating: permutations, count: confirmation.repeatCount).flatMap { $0 }
            : permutations
        originalTemplateText = confirmation.originalText
        templateConfirmation = nil

        // Add the original template text to conversation history
        if !originalTemplateText.isEmpty, var currentConversation = chatModel.current {
            var templateMessage = Message(content: originalTemplateText, isCurrentUser: true)
            templateMessage.negativePrompt = currentNegativePrompt
            currentConversation.messages.append(templateMessage)

            // CRITICAL: Clear draft after submission
            currentConversation.draftPrompt = nil
            chatModel.update(currentConversation)
            print("🗑️ Cleared draft for template in conversation: \(currentConversation.id)")
        }

        // Clear the input field
        inputText = ""

        // Reset template escape choice for next draft
        templateEscapeChoiceMadeForCurrentDraft = false

        // Don't initialize progress here - let executeTemplatePermutations() do it after guard check passes
        // Execute the template permutations
        executeTemplatePermutations()
    }

    // MARK: - Interrupted batches (BatchCheckpoint.swift)

    /// Look for a batch this conversation was running when the app closed.
    private func refreshInterruptedBatch() {
        guard let conversation = chatModel.current else {
            interruptedBatch = nil
            return
        }
        let running = chatModel.templateExecutionProgress[conversation.id] != nil
            || chatModel.repeatExecutionProgress[conversation.id] != nil
        guard !running,
              let batch = BatchCheckpointStore.shared.load(conversationID: conversation.id),
              batch.isResumable
        else {
            interruptedBatch = nil
            return
        }
        print("♻️ Interrupted batch found for \(conversation.id): \(batch.kind.rawValue) \(batch.completed)/\(batch.total)")
        interruptedBatch = batch
    }

    /// Carry on from the first item that hadn't finished.
    private func resumeInterruptedBatch(_ batch: PendingBatch) {
        guard chatModel.current?.id == batch.conversationID else { return }
        interruptedBatch = nil
        // Steer the same way the batch was started.
        if let negative = batch.negativePrompt { negativeInputText = negative }
        switch batch.kind {
        case .templateList:
            templatePermutations = batch.prompts
            originalTemplateText = batch.originalText ?? ""
            executeTemplatePermutations(startingAt: batch.completed)
        case .templateLazy:
            originalTemplateText = batch.originalText ?? ""
            executeTemplatePermutationsLazy(template: batch.template ?? "", startingAt: batch.completed)
        case .repeatPrompt:
            repeatPromptMessage = Message(content: batch.repeatMessage ?? "", isCurrentUser: true)
            repeatPrompt(count: batch.total, asImageGeneration: batch.repeatAsImageGeneration, startingAt: batch.completed)
        case .promptRetry:
            runPromptRetryQueue(batch.retryItems ?? [], conversationID: batch.conversationID, startingAt: batch.completed)
        }
    }

    private func discardInterruptedBatch(_ batch: PendingBatch) {
        BatchCheckpointStore.shared.clear(conversationID: batch.conversationID)
        interruptedBatch = nil
    }

    /// Prompts typed while the model was answering wait in a bar; bring a
    /// conversation's back after a relaunch.
    private func restoreStackedPrompts() {
        guard let conversation = chatModel.current, queuedPrompts[conversation.id] == nil else { return }
        let saved = BatchCheckpointStore.shared.loadStacked(conversationID: conversation.id)
        guard !saved.isEmpty else { return }
        queuedPrompts[conversation.id] = saved.map { QueuedPromptItem(id: $0.id, text: $0.text) }
    }

    private func persistQueuedPrompts(old: [UUID: [QueuedPromptItem]], new: [UUID: [QueuedPromptItem]]) {
        for id in Set(old.keys).union(new.keys) where old[id] != new[id] {
            let isPrivate = chatModel.privateConversations.contains { $0.id == id }
            let prompts = (new[id] ?? []).map { BatchCheckpointStore.StackedPrompt(id: $0.id, text: $0.text) }
            BatchCheckpointStore.shared.saveStacked(prompts, conversationID: id, isPrivate: isPrivate)
        }
    }

    // MARK: - Composer fields (prompt / negative prompt)

    /// Whether this conversation's picture engine takes a negative prompt, and
    /// so whether the composer shows the Prompt / Negative tabs.
    private var negativePromptAvailable: Bool {
        guard let conv = chatModel.current else { return false }
        // Picture and video settings (negative prompt included) are paid; free uses the model's defaults.
        guard ariSuite.hasFullAccess else { return false }
        let provider = useSelectedModel ? selectedCloudProvider : conv.selectedProvider
        return NegativePromptPolicy.isSupported(
            provider: provider,
            makesPictures: conv.makesPictures,
            drawThingsModelUsesNegativePrompt: provider != .drawThings
                || NegativePromptPolicy.drawThingsModelUsesNegativePrompt(selection: selectedDrawThingsModel)
        )
    }

    /// The tab actually in effect. `composerField` can still say `.negative`
    /// after the user switches to a model that has none (the tabs vanish with
    /// it), and the field must not keep editing text nobody can see.
    private var activeComposerField: ComposerField {
        negativePromptAvailable ? composerField : .prompt
    }

    /// The negative prompt to SEND and RECORD: what is typed, but only when the
    /// current model reads one. Typed text is kept, so switching back to a
    /// model that does gets it back — it just isn't attached to a message a
    /// text model will never use it for.
    private var currentNegativePrompt: String? {
        negativePromptAvailable ? NegativePromptPolicy.normalized(negativeInputText) : nil
    }

    /// The text the one input field is editing — the prompt, or the negative
    /// prompt. One field with two tabs rather than two boxes competing for the
    /// bottom of the screen.
    private var composerBinding: Binding<String> {
        switch activeComposerField {
        case .prompt: return $inputText
        case .negative: return $negativeInputText
        }
    }

    private var composerPlaceholder: String {
        activeComposerField == .negative
            ? String(localized: "What to steer away from…")
            : codeSessionPlaceholder
    }

    @ViewBuilder
    private var composerFieldTabs: some View {
        HStack(spacing: 6) {
            ForEach(ComposerField.allCases) { field in
                let isSelected = activeComposerField == field
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        composerField = field
                    }
                    inputFocused = true
                } label: {
                    HStack(spacing: 4) {
                        Text(field.title)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                        // A filled dot says the negative prompt has content
                        // even while the prompt tab is the one on screen.
                        if field == .negative, NegativePromptPolicy.normalized(negativeInputText) != nil {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 5, height: 5)
                        }
                    }
                    .foregroundColor(isSelected ? .primary : .secondary)
                    .padding(.vertical, 5)
                    .padding(.horizontal, 10)
                    .glassEffect(.regular, in: .rect(cornerRadius: 14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(isSelected ? Color.accentColor.opacity(0.7) : .clear, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("chat.composer.tab.\(field.rawValue)")
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 4)
    }

    // MARK: - Input Section
    private var inputSection: some View {
        VStack(spacing: 0) {
            // Model indicator
            HStack {
                Image(systemName: getCurrentModelIcon())
                    .foregroundColor(getCurrentModelColor())
                    .font(.system(size: 12))
                    .padding(.vertical, 10)
                    .padding(.horizontal, 5)
                    .glassEffect(.regular, in: .circle)
                Text(getCurrentModelName())
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .padding(.vertical, 5)
                    .padding(.horizontal, 8)
                    .glassEffect(.regular, in: .rect(cornerRadius: 20))
                    .accessibilityIdentifier("chat.modelPill")

                // Show lock icon for private conversations
                if chatModel.current?.isPrivate == true {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 12))
                        .foregroundColor(.blue)
                        .padding(.vertical, 10)
                        .padding(.horizontal, 5)
                        .glassEffect(.regular, in: .circle)
                        #if os(macOS)
                        .help("Private Conversation - End-to-end encrypted")
                        #endif
                }

                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 2)
            
            #if os(iOS)
            if !selectedImages.isEmpty {
                selectedImagesView(selectedImages)
                    .onAppear {
                        print("DEBUG: Displaying \(selectedImages.count) selected images in UI")
                    }
            }

            if !attachedDocumentContents.isEmpty {
                attachedDocumentsView
                    .onAppear {
                        print("📎 DEBUG: Displaying \(attachedDocumentContents.count) attached documents in UI")
                    }
            }
            #elseif os(macOS)
            if !selectedImages.isEmpty {
                selectedImagesViewMacOS(selectedImages)
                    .onAppear {
                        print("DEBUG: Displaying \(selectedImages.count) selected images in UI")
                    }
            }

            if !attachedDocumentContents.isEmpty {
                attachedDocumentsView
                    .onAppear {
                        print("📎 DEBUG: Displaying \(attachedDocumentContents.count) attached documents in UI")
                    }
            }
            #endif

            // Waiting for a turn on a single-slot backend. Without this the app
            // just looks stalled while another conversation runs.
            if let currentConv = chatModel.current {
                let slotProvider = currentConv.selectedProvider
                let slotStatus = runScheduler.status(
                    provider: slotProvider,
                    conversationID: currentConv.id
                )
                if slotStatus.positionInLine > 0 {
                    HStack(spacing: 8) {
                        Image(systemName: "hourglass")
                            .foregroundColor(.secondary)
                        Text(slotStatus.positionInLine == 1
                             ? "Next up on \(slotProvider.rawValue)"
                             : "Waiting for \(slotProvider.rawValue) — \(ordinal(slotStatus.positionInLine)) in line")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        if slotStatus.contenders > 1 {
                            Text("· \(slotStatus.contenders) conversations sharing")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.secondary.opacity(0.08))
                    .cornerRadius(8)
                    .padding(.horizontal, 12)
                }
            }

            // A batch that was running when the app closed: offer to pick it up.
            if let batch = interruptedBatch, batch.conversationID == chatModel.current?.id {
                InterruptedBatchBanner(
                    batch: batch,
                    onResume: { resumeInterruptedBatch(batch) },
                    onDiscard: { discardInterruptedBatch(batch) }
                )
            }

            // Queue progress indicator (only show for current conversation)
            if let currentConv = chatModel.current {
                // Template execution progress
                if let progress = chatModel.templateExecutionProgress[currentConv.id] {
                    HStack(spacing: 12) {
                        Image(systemName: "sparkles")
                            .foregroundColor(.orange)

                        // Show ∞ for lazy mode (when total is 0/unknown)
                        Text(progress.total == 0 ? "Template: \(progress.current)/∞" : "Template: \(progress.current)/\(progress.total)")
                            .font(.caption)
                            .foregroundColor(.primary)

                        // Overall ETA for the run, same as the remote dispatch
                        // bar. Averaged over the permutations finished so far,
                        // so it sharpens as the batch progresses. Scoped in a
                        // TimelineView so the tick doesn't re-render the chat.
                        if progress.total > 0, !chatModel.pausedTemplateExecutions.contains(currentConv.id) {
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                if let eta = templateETA(
                                    conversationID: currentConv.id,
                                    progress: progress,
                                    now: context.date
                                ) {
                                    Text("~\(QueuedPrompt.QueueETA.format(eta)) left")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                        .monospacedDigit()
                                }
                            }
                        }

                        Spacer()

                        // Pause/Resume button
                        Button(action: {
                            if chatModel.pausedTemplateExecutions.contains(currentConv.id) {
                                chatModel.pausedTemplateExecutions.remove(currentConv.id)
                            } else {
                                chatModel.pausedTemplateExecutions.insert(currentConv.id)
                            }
                            #if os(iOS)
                            updateIdleTimerState()
                            #endif
                        }) {
                            Image(systemName: chatModel.pausedTemplateExecutions.contains(currentConv.id) ? "play.fill" : "pause.fill")
                                .font(.system(size: 14))
                        }
                        .buttonStyle(PlainButtonStyle())

                        // Stop button
                        Button(action: {
                            print("🛑 User clicked STOP button for template queue in conversation: \(currentConv.id)")
                            stoppedBatchConversations.insert(currentConv.id)
                            BatchCheckpointStore.shared.recordStop(conversationID: currentConv.id)
                            chatModel.templateExecutionProgress.removeValue(forKey: currentConv.id)
                            chatModel.pausedTemplateExecutions.remove(currentConv.id)
                            conversationsLoading.remove(currentConv.id)
                            #if os(iOS)
                            updateIdleTimerState()
                            #endif
                        }) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 14))
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.1))
                    .cornerRadius(8)
                    .padding(.horizontal, 12)
                    .id("template-\(currentConv.id)-\(progress.current)")  // Force UI update when progress changes
                    .onAppear {
                        print("🎨 Template progress UI DISPLAYED for conversation: \(currentConv.id), progress: \(progress.current)/\(progress.total)")
                    }
                }

                // Repeat execution progress
                if let progress = chatModel.repeatExecutionProgress[currentConv.id] {
                    HStack(spacing: 12) {
                        let isRetryQueue = chatModel.retryQueueConversations.contains(currentConv.id)
                        Image(systemName: isRetryQueue ? "arrow.clockwise" : "repeat")
                            .foregroundColor(.blue)

                        Group {
                            if isRetryQueue {
                                Text("Retrying: \(progress.current)/\(progress.total)")
                            } else {
                                Text("Repeat: \(progress.current)/\(progress.total)")
                            }
                        }
                        .font(.caption)
                        .foregroundColor(.primary)

                        Spacer()

                        // Pause/Resume button
                        Button(action: {
                            if chatModel.pausedRepeatExecutions.contains(currentConv.id) {
                                chatModel.pausedRepeatExecutions.remove(currentConv.id)
                            } else {
                                chatModel.pausedRepeatExecutions.insert(currentConv.id)
                            }
                            #if os(iOS)
                            updateIdleTimerState()
                            #endif
                        }) {
                            Image(systemName: chatModel.pausedRepeatExecutions.contains(currentConv.id) ? "play.fill" : "pause.fill")
                                .font(.system(size: 14))
                        }
                        .buttonStyle(PlainButtonStyle())

                        // Stop button
                        Button(action: {
                            print("🛑 User clicked STOP button for repeat queue in conversation: \(currentConv.id)")
                            stoppedBatchConversations.insert(currentConv.id)
                            BatchCheckpointStore.shared.recordStop(conversationID: currentConv.id)
                            // Cancel the task
                            if let task = chatModel.repeatExecutionTasks[currentConv.id] {
                                task.cancel()
                                chatModel.repeatExecutionTasks.removeValue(forKey: currentConv.id)
                                print("   ❌ Cancelled repeat task for conversation \(currentConv.id)")
                            }
                            chatModel.repeatExecutionProgress.removeValue(forKey: currentConv.id)
                            chatModel.pausedRepeatExecutions.remove(currentConv.id)
                            conversationsLoading.remove(currentConv.id)
                            #if os(iOS)
                            updateIdleTimerState()
                            #endif
                        }) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 14))
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.blue.opacity(0.1))
                    .cornerRadius(8)
                    .padding(.horizontal, 12)
                    .id("repeat-\(currentConv.id)-\(progress.current)")  // Force UI update when progress changes
                    .onAppear {
                        print("🎨 Repeat progress UI DISPLAYED for conversation: \(currentConv.id), progress: \(progress.current)/\(progress.total)")
                    }
                }
            }

            // Code session active indicator (macOS only) — only show for the conversation that owns the session
            #if os(macOS)
            if codeSessionManager.isActive && codeSessionManager.activeConversationID == chatModel.current?.id {
                HStack(spacing: 6) {
                    // Mode picker — switch between Code and Plan mode
                    Picker("", selection: Binding(
                        get: { codeSessionManager.sessionMode },
                        set: { newMode in DispatchQueue.main.async { codeSessionManager.sessionMode = newMode } }
                    )) {
                        Text("Code").tag(CodeSessionManager.SessionMode.code)
                        Text("Plan").tag(CodeSessionManager.SessionMode.plan)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 100)
                    .help("Switch between Code and Plan mode")
                    .onChange(of: codeSessionManager.sessionMode) { oldMode, newMode in
                        // When user manually switches from Plan → Code, write the plan into conv.messages
                        guard oldMode == .plan, newMode == .code,
                              let convID = codeSessionManager.activeConversationID ?? chatModel.current?.id else { return }
                        Task {
                            await manualPlanModeWriteToHistory(conversationID: convID)
                        }
                    }

                    // Workspace name
                    let names = codeSessionManager.workspaceURLs.map(\.lastPathComponent)
                    if !names.isEmpty {
                        Text(names.joined(separator: ", "))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: 90)
                    }

                    // Current running tool status — shows human-readable description like "Read src/main.swift"
                    if let description = codeSessionManager.currentToolSummary {
                        HStack(spacing: 4) {
                            ProgressView()
                                .scaleEffect(0.5)
                                .frame(width: 10, height: 10)
                            Text(description)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 200)
                        }
                    } else if codeSessionManager.agenticLoopTask != nil {
                        HStack(spacing: 4) {
                            ProgressView()
                                .scaleEffect(0.5)
                                .frame(width: 10, height: 10)
                            Text("Starting…")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }

                    Spacer()

                    // Token count & estimated cost (fall back to last session metrics)
                    let displayMetrics = codeSessionManager.sessionMetrics.totalTokens > 0
                        ? codeSessionManager.sessionMetrics
                        : codeSessionManager.lastSessionMetrics ?? codeSessionManager.sessionMetrics
                    if displayMetrics.totalTokens > 0 {
                        let t = displayMetrics.totalTokens
                        Text(t >= 1000 ? "\(t / 1000).\((t % 1000) / 100)k tok" : "\(t) tok")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        if displayMetrics.totalCost > 0.0001 {
                            Text(String(format: "$%.3f", displayMetrics.totalCost))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }

                    // Tool-call step counter (each step = one LLM→tools→results round-trip)
                    let stepCount = codeSessionManager.currentIterationCount > 0
                        ? codeSessionManager.currentIterationCount
                        : (displayMetrics.toolCallCount > 0 ? displayMetrics.toolCallCount : 0)
                    if stepCount > 0 {
                        Text("\(stepCount) steps")
                            .font(.caption2)
                            .foregroundColor(codeSessionManager.isAtIterationLimit ? .red : .secondary)
                            .help("Number of tool-call round-trips so far (max \(CodeSessionManager.maxAgenticIterations))")
                    }

                    // Stop button when agentic loop is running
                    if codeSessionManager.agenticLoopTask != nil {
                        Button {
                            codeSessionManager.stopAgenticLoop()
                        } label: {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .background(Color.red)
                                .cornerRadius(4)
                        }
                        .buttonStyle(.plain)
                        .help("Stop code session")
                    }

                    // Add workspace button
                    Button(action: {
                        if let convID = chatModel.current?.id {
                            codeSessionManager.selectWorkspace(for: convID, chatModel: chatModel)
                        }
                    }) {
                        Image(systemName: "plus.circle")
                            .font(.system(size: 13))
                    }
                    .buttonStyle(PlainButtonStyle())
                    .help("Add workspace folder")

                    // Deactivate button
                    Button(action: {
                        codeSessionManager.deactivateWorkspace(chatModel: chatModel)
                    }) {
                        Image(systemName: "xmark.circle")
                            .font(.system(size: 13))
                    }
                    .buttonStyle(PlainButtonStyle())
                    .help("Deactivate code session")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(codeSessionManager.sessionMode == .plan ? Color.orange.opacity(0.12) : Color.green.opacity(0.1))
                .cornerRadius(8)
                .padding(.horizontal, 12)
            }

            // Code session feedback banner (auto-dismisses after 3s)
            if let feedback = codeSessionFeedbackMessage {
                HStack(spacing: 8) {
                    Image(systemName: codeSessionFeedbackIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundColor(codeSessionFeedbackIsError ? .red : .green)

                    Text(feedback)
                        .font(.caption)
                        .foregroundColor(.primary)

                    Spacer()

                    Button(action: {
                        withAnimation {
                            codeSessionFeedbackMessage = nil
                        }
                    }) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(PlainButtonStyle())
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background((codeSessionFeedbackIsError ? Color.red : Color.green).opacity(0.1))
                .cornerRadius(8)
                .padding(.horizontal, 12)
                .transition(.move(edge: .top).combined(with: .opacity))
                .onAppear {
                    // Auto-dismiss after 3 seconds
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        withAnimation {
                            codeSessionFeedbackMessage = nil
                        }
                    }
                }
            }
            #endif

            // Remote dispatch session bar — merged header + controls, collapsible
            if chatModel.current?.remoteDispatchIsSticky == true,
               let targetDeviceID = chatModel.current?.remoteDispatchTargetDeviceID,
               targetDeviceID != DeviceIdentification.deviceID {
                remoteSessionBar(targetDeviceID: targetDeviceID)
                    .padding(.bottom, 6)
            }

            // Remote tool approval cards are now shown inline at the bottom of the conversation scroll view

            // Queued prompts — shown above the input when the user has stacked prompts
            // for the bot to pick up after the current response finishes.
            if let currentConvID = chatModel.current?.id,
               let queue = queuedPrompts[currentConvID],
               !queue.isEmpty {
                queuedPromptsBar(conversationID: currentConvID, items: queue)
                    .padding(.bottom, 6)
            }

            // Anchored to .bottom so as the field grows vertically the send / mic
            // buttons stay pinned at the bottom edge instead of drifting upward
            // with center alignment. macOS NSTextField under axis:.vertical
            // doesn't auto-expand reliably without this when sandwiched between
            // fixed-height siblings.
            // Prompt / Negative tabs. The negative prompt lives here, with the
            // prompt, instead of inside Picture Settings: it is part of the
            // conversation's request, not a global preference.
            if negativePromptAvailable {
                composerFieldTabs
            }

            HStack(alignment: .bottom, spacing: 8) {
                TextField(composerPlaceholder, text: composerBinding, axis: .vertical)
                    .lineLimit(1...5)
                    .padding(10)
                    //.background(Color.secondary.opacity(0.2))
                    .glassEffect(.regular, in: .rect(cornerRadius: 20))
                    .cornerRadius(20)
                    .textFieldStyle(.plain)
                    .accessibilityIdentifier("chat.input")
                    .focused($inputFocused)
                    .onSubmit {
                        withAnimation {
                            isDrawerOpen = false
                            let hasText = !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            if isCurrentConversationProcessing() && hasText,
                               let convID = chatModel.current?.id,
                               chatModel.current?.remoteDispatchIsSticky != true {
                                // Bot is responding — enqueue this prompt for when it finishes.
                                let pending = inputText
                                inputText = ""
                                enqueuePrompt(pending, for: convID)
                                #if os(macOS)
                                inputFocused = true
                                #endif
                            } else if loading {
                                stop()
                            } else if chatModel.current?.remoteDispatchIsSticky == true,
                                      let targetDeviceID = chatModel.current?.remoteDispatchTargetDeviceID {
                                let modelInfo = getCurrentModelInfo()
                                queuePromptForRemoteDispatch(
                                    deviceID: targetDeviceID,
                                    executionType: .single,
                                    repeatCount: 1,
                                    modelProvider: modelInfo.provider.rawValue,
                                    modelID: modelInfo.model,
                                    workspacePath: chatModel.current?.remoteDispatchWorkspacePath
                                )
                            } else {
                                queryLLM()
                            }
                        }
                    }
                    #if os(macOS)
                    .overlay(
                        Group {
                            if isDropTargeted {
                                RoundedRectangle(cornerRadius: 20)
                                    .stroke(Color.accentColor, lineWidth: 2)
                                    .background(
                                        RoundedRectangle(cornerRadius: 20)
                                            .fill(Color.accentColor.opacity(0.08))
                                    )
                            }
                        }
                    )
                    .onDrop(of: [.fileURL, .image, .text, .folder], isTargeted: $isDropTargeted) { providers in
                        _ = handleDroppedItems(providers)
                        return true
                    }
                    #else
                    .onDrop(of: [.fileURL, .image, .text], isTargeted: nil) { providers in
                        _ = handleDroppedItems(providers)
                        return true
                    }
                    #endif
                
                // Viewfinder button. Sits next to the microphone because it is
                // the same kind of thing — a way to hand Ari something that
                // isn't typed — and because burying it in a menu made the
                // fastest way to use the app the hardest one to reach.
                Button(action: { presentLiveLook() }) {
                    Image(systemName: "camera.viewfinder")
                        .font(.system(size: 22))
                        .foregroundColor(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .glassEffect(.regular, in: .circle)
                .buttonStyle(PlainButtonStyle())
                .help("Look at something with the camera")
                .accessibilityLabel("Look at something")

                // Microphone button
                #if os(iOS)
                Button(action: {
                    if voiceManager.conversationMode {
                        // Stop conversation mode
                        voiceManager.stopConversationMode()
                    } else {
                        // Start conversation mode
                        voiceManager.startConversationMode()
                    }
                }) {
                    Image(systemName: getMicrophoneIcon())
                        .font(.system(size: 24))
                        .foregroundColor(getMicrophoneColor())
                        .frame(width: 44, height: 44)
                        .background(getMicrophoneBackground())
                        .clipShape(Circle())
                        .animation(.easeInOut(duration: 0.2), value: voiceManager.isRecording)
                }
                .glassEffect(.regular, in: .circle)
                .buttonStyle(PlainButtonStyle())
                .animation(.easeInOut(duration: 0.2), value: voiceManager.isRecording)
                #else
                // macOS mic button - now supports conversation mode like iOS
                Button(action: {
                    if voiceManager.conversationMode {
                        // Stop conversation mode
                        voiceManager.stopConversationMode()
                    } else {
                        // Start conversation mode
                        voiceManager.startConversationMode()
                    }
                }) {
                    Image(systemName: getMicrophoneIcon())
                        .font(.system(size: 24))
                        .foregroundColor(getMicrophoneColor())
                        .frame(width: 44, height: 44)
                        .background(getMicrophoneBackground())
                        .clipShape(Circle())
                        .animation(.easeInOut(duration: 0.2), value: voiceManager.isRecording)
                }
                .glassEffect(.regular, in: .circle)
                .buttonStyle(PlainButtonStyle())
                .animation(.easeInOut(duration: 0.2), value: voiceManager.isRecording)
                #endif
                
                // Send/Stop button with paperplane icon
                Button(action: {
                    withAnimation {
                        isDrawerOpen = false
                        // Check if current conversation is processing (either globally or via its bot) or TTS is speaking
                        let isGloballyProcessing = loading && responseTargetConversationID == chatModel.current?.id
                        let isBotWorking = chatModel.current.map { conversationBots[$0.id]?.working ?? false } ?? false
                        let isSpeaking = isTTSSpeaking || speechManager.isSpeaking
                        let isCurrentConversationProcessing = isGloballyProcessing || isBotWorking || isSpeaking
                        let hasText = !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

                        if isCurrentConversationProcessing && hasText,
                           let convID = chatModel.current?.id,
                           chatModel.current?.remoteDispatchIsSticky != true {
                            // Bot is responding — enqueue this prompt for when it finishes.
                            let pending = inputText
                            inputText = ""
                            enqueuePrompt(pending, for: convID)
                            #if os(macOS)
                            inputFocused = true
                            #endif
                        } else if isCurrentConversationProcessing {
                            stop()
                        } else if chatModel.current?.remoteDispatchIsSticky == true,
                                  let targetDeviceID = chatModel.current?.remoteDispatchTargetDeviceID {
                            // Sticky remote dispatch: auto-route to saved target device
                            let modelInfo = getCurrentModelInfo()
                            queuePromptForRemoteDispatch(
                                deviceID: targetDeviceID,
                                executionType: .single,
                                repeatCount: 1,
                                modelProvider: modelInfo.provider.rawValue,
                                modelID: modelInfo.model,
                                workspacePath: chatModel.current?.remoteDispatchWorkspacePath
                            )
                        } else {
                            queryLLM()
                        }

                        #if os(iOS)
                        updateIdleTimerState()
                        #endif
                    }
                }) {
                    // Check if current conversation is processing (either globally or via its bot) or TTS is speaking
                    let isGloballyProcessing = loading && responseTargetConversationID == chatModel.current?.id
                    let isBotWorking = chatModel.current.map { conversationBots[$0.id]?.working ?? false } ?? false
                    // Include both tracked state and actual synthesizer state for reliability
                    let isSpeaking = isTTSSpeaking || speechManager.isSpeaking
                    let isCurrentConversationProcessing = isGloballyProcessing || isBotWorking || isSpeaking
                    let hasText = !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    let willEnqueue = isCurrentConversationProcessing && hasText && chatModel.current?.remoteDispatchIsSticky != true

                    Image(systemName: willEnqueue ? "text.badge.plus" : (isCurrentConversationProcessing ? "stop.fill" : (chatModel.current?.remoteDispatchIsSticky == true ? "antenna.radiowaves.left.and.right" : "paperplane.fill")))
                        .font(.system(size: 20))
                        .foregroundColor(.white)
                        .padding(10)
                        .contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer), options: .nonRepeating))
                }
                .disabled(inputText.isEmpty && !((loading && responseTargetConversationID == chatModel.current?.id) || (chatModel.current.map { conversationBots[$0.id]?.working ?? false } ?? false) || isTTSSpeaking || speechManager.isSpeaking))
                .background(chatModel.current?.remoteDispatchIsSticky == true ? Color.blue : Color.accentColor)
                .cornerRadius(30)
                .glassEffect(.regular, in: .circle)
                .accessibilityIdentifier("chat.send")
                .buttonStyle(PlainButtonStyle())
                .contextMenu {
                    #if os(iOS)
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button(action: {
                            imageSourceType = .camera
                            showingImagePicker = true
                        }) {
                            Label("Take Photo", systemImage: "camera.fill")
                        }
                    }
                    Button(action: {
                        imageSourceType = .photoLibrary
                        showingImagePicker = true
                    }) {
                        Label("Choose Photo", systemImage: "photo.on.rectangle")
                    }
                    #else
                    Button(action: {
                        capturePhotoOnMacOS()
                    }) {
                        Label("Take Photo", systemImage: "camera.fill")
                    }
                    Button(action: {
                        selectImageOnMacOS()
                    }) {
                        Label("Attach Image", systemImage: "photo.on.rectangle")
                    }
                    #endif
                    Button(action: {
                        #if os(iOS)
                        showingDocumentPicker = true
                        #else
                        selectDocumentOnMacOS()
                        #endif
                    }) {
                        Label("Attach Document", systemImage: "doc.text.fill")
                    }
                    #if os(macOS)
                    Divider()
                    Button(action: {
                        if let convID = chatModel.current?.id {
                            codeSessionManager.selectWorkspace(for: convID, chatModel: chatModel)
                        }
                    }) {
                        Label("Add Workspace Folder...", systemImage: "folder.badge.plus")
                    }
                    if !codeSessionManager.isShellHelperInstalled || ShellExecutor.helperNeedsUpgrade {
                        Button(action: {
                            // Open Code Session sheet first so user sees the full how-to,
                            // then kick setup (panel has steps too).
                            guard AriSuite.shared.require(.codeSession) else { return }
                            showingCodeSessionSheet = true
                            Task {
                                try? await Task.sleep(nanoseconds: 300_000_000)
                                await codeSessionManager.setupShellHelper()
                            }
                        }) {
                            Label(
                                ShellExecutor.helperNeedsUpgrade
                                    ? "Update Shell Helper (see setup steps)…"
                                    : "Setup Shell Helper (instructions in settings)…",
                                systemImage: "terminal"
                            )
                        }
                    }
                    #endif
                    if !inputText.isEmpty {
                        Divider()
                        // Repeat straight from the first submission — previously
                        // you had to send once and then repeat the message.
                        // For a template this repeats the whole permutation set.
                        //
                        // This is a plain Button, not a nested Menu: SwiftUI
                        // doesn't expand a Menu inside a .contextMenu on iOS, and
                        // having one there stopped the sibling items working too.
                        Button(action: {
                            repeatPromptMessage = Message(content: inputText, isCurrentUser: true)
                            showRepeatPromptDialog = true
                        }) {
                            Label(
                                PromptTemplateParser.isTemplatedPrompt(inputText)
                                    ? "Repeat Template…"
                                    : "Repeat…",
                                systemImage: "repeat"
                            )
                        }

                        Button(action: {
                            if AriSuite.shared.require(.remoteDispatch) { showingDevicePickerSheet = true }
                        }) {
                            Label("Send to Remote Ari", systemImage: ariSuite.isPro ? "antenna.radiowaves.left.and.right" : "lock.fill")
                        }
                    }
                }
            }
            .padding(.horizontal, 15)
            .padding(.bottom, 4)

            // AI disclosure — users must know they're talking to an AI.
            Text("Ari is an AI assistant. Responses are AI-generated and may contain mistakes.")
                .font(.caption2)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 15)
                .padding(.bottom, 8)
                .accessibilityLabel("AI disclosure: Ari is an AI assistant. Responses are AI-generated and may contain mistakes.")
        }
    }
    
    #if os(iOS)
    private func selectedImageView(_ image: UIImage) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Warning if model doesn't support vision
            if useSelectedModel {
                let supportsVision = modelSupportsVision()
                if !supportsVision {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.purple)
                        Text("Current model doesn't support images")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal)
                } else if let note = appleIntelligenceImageNote {
                    // Vision-assisted, not native: say so up front rather than
                    // letting the user assume the model saw the picture.
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "sparkles")
                            .foregroundColor(.purple)
                        Text(note)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal)
                }
            } else {
                HStack {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(.blue)
                    Text("Gemma 4 vision models support 896x896 images")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal)
            }
            
            HStack {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 100)
                    .cornerRadius(10)
                
                Button(action: { selectedImages.removeAll() }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                
                Spacer()
            }
            .padding(.horizontal)
        }
        .padding(.bottom, 5)
    }

    private func selectedImagesView(_ images: [UIImage]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Warning if model doesn't support vision
            if useSelectedModel {
                let supportsVision = modelSupportsVision()
                if !supportsVision {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.purple)
                        Text("Current model doesn't support images")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal)
                } else if let note = appleIntelligenceImageNote {
                    // Vision-assisted, not native: say so up front rather than
                    // letting the user assume the model saw the picture.
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "sparkles")
                            .foregroundColor(.purple)
                        Text(note)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal)
                }
            } else {
                HStack {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(.blue)
                    Text("Gemma 4 vision models support 896x896 images")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal)
            }

            HStack {
                Text("\(images.count) image\(images.count == 1 ? "" : "s") selected")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Spacer()

                Button(action: { selectedImages.removeAll() }) {
                    Image(systemName: "trash")
                        .foregroundColor(.red)
                }
            }
            .padding(.horizontal)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(images.indices, id: \.self) { index in
                        ZStack(alignment: .topTrailing) {
                            Image(uiImage: images[index])
                                .resizable()
                                .scaledToFill()
                                .frame(width: 80, height: 80)
                                .cornerRadius(10)
                                .clipped()

                            Button(action: {
                                selectedImages.remove(at: index)
                            }) {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.white)
                                    .background(Color.black.opacity(0.6))
                                    .clipShape(Circle())
                            }
                            .padding(4)
                        }
                    }
                }
                .padding(.horizontal)
            }
        }
        .padding(.bottom, 5)
    }
    #endif

    #if os(macOS)
    private func selectedImageViewMacOS(_ image: NSImage) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Warning if model doesn't support vision
            if useSelectedModel {
                let supportsVision = modelSupportsVision()
                if !supportsVision {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.purple)
                        Text("Current model doesn't support images")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal)
                } else if let note = appleIntelligenceImageNote {
                    // Vision-assisted, not native: say so up front rather than
                    // letting the user assume the model saw the picture.
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "sparkles")
                            .foregroundColor(.purple)
                        Text(note)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal)
                }
            } else {
                HStack {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(.blue)
                    Text("Local vision models support images")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal)
            }
            
            HStack {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 100)
                    .cornerRadius(10)
                
                Button(action: { selectedImages.removeAll() }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                
                Spacer()
            }
            .padding(.horizontal)
        }
        .padding(.bottom, 5)
    }

    private func selectedImagesViewMacOS(_ images: [NSImage]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Warning if model doesn't support vision
            if useSelectedModel {
                let supportsVision = modelSupportsVision()
                if !supportsVision {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.purple)
                        Text("Current model doesn't support images")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal)
                } else if let note = appleIntelligenceImageNote {
                    // Vision-assisted, not native: say so up front rather than
                    // letting the user assume the model saw the picture.
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "sparkles")
                            .foregroundColor(.purple)
                        Text(note)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal)
                }
            } else {
                HStack {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(.blue)
                    Text("Local vision models support images")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal)
            }

            HStack {
                Text("\(images.count) image\(images.count == 1 ? "" : "s") selected")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Spacer()

                Button(action: { selectedImages.removeAll() }) {
                    Image(systemName: "trash")
                        .foregroundColor(.red)
                }
            }
            .padding(.horizontal)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(images.indices, id: \.self) { index in
                        ZStack(alignment: .topTrailing) {
                            Image(nsImage: images[index])
                                .resizable()
                                .scaledToFill()
                                .frame(width: 80, height: 80)
                                .cornerRadius(10)
                                .clipped()

                            Button(action: {
                                selectedImages.remove(at: index)
                            }) {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.white)
                                    .background(Color.black.opacity(0.6))
                                    .clipShape(Circle())
                            }
                            .padding(4)
                        }
                    }
                }
                .padding(.horizontal)
            }
        }
        .padding(.bottom, 5)
    }
    #endif

    private var attachedDocumentsView: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(attachedDocumentContents.enumerated()), id: \.offset) { index, document in
                        HStack(spacing: 6) {
                            Image(systemName: "doc.text.fill")
                                .foregroundColor(.blue)
                                .font(.system(size: 14))
                            
                            Text(document.name)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            
                            Button(action: {
                                attachedDocumentContents.remove(at: index)
                                if index < attachedDocumentURLs.count {
                                    attachedDocumentURLs.remove(at: index)
                                }
                            }) {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.secondary)
                                    .font(.system(size: 12))
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.secondary.opacity(0.1))
                        .cornerRadius(15)
                    }
                }
                .padding(.horizontal)
            }
            
            if attachedDocumentContents.count > 1 {
                Text("\(attachedDocumentContents.count) documents attached")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal)
            }
        }
        .padding(.bottom, 5)
    }
    
    // MARK: - Drawer View
    private func drawerView(geometry: GeometryProxy) -> some View {
        // One grouped glass surface, not two stacked ones. A `.glassEffect`
        // nested inside another compounds the translucency and the specular
        // highlight, which is what bleached the drawer and turned its red
        // button pink. `GlassEffectContainer` blends the effects in the subtree
        // into a single sampling pass instead of layering them.
        GlassEffectContainer {
            VStack(spacing: 0) {
                Text("Previous Chats")
                    .font(.headline)
                    .padding(10)
                    .padding(.top, 5)
                    // ari.guards.convo-cover-navigation: stable marker so the
                    // XCUITest can assert the drawer/switcher ACTUALLY opened after
                    // tapping the header drawer button over the sensitive cover —
                    // a real state change, not isHittable.
                    .accessibilityIdentifier("chat.drawer.title")

                // Tab Picker
                Picker("Conversation Type", selection: $selectedConversationTab) {
                    Text("Conversations").tag(ConversationTab.regular)
                    Text("Private").tag(ConversationTab.private_)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 12)
                .padding(.bottom, 8)

                // Tab Content
                if selectedConversationTab == .regular {
                    conversationListView(conversations: chatModel.conversations, isPrivate: false)
                } else {
                    privateConversationListView()
                }

                // Delete All Button (tab-specific)
                Button(action: {
                    confirmDelete = true
                }) {
                    HStack {
                        Image(systemName: "trash")
                            .font(.system(size: 20))
                        Text(selectedConversationTab == .regular ? "Delete All Conversations" : "Delete All Private")
                    }
                    .padding(10)
                    .foregroundColor(.white)
                }
                // Tint the glass rather than painting an opaque fill under it:
                // glass over an opaque colour has nothing to refract, so it only
                // adds a bright wash — red became pale pink.
                .glassEffect(.regular.tint(.red), in: .rect(cornerRadius: 30))
                .buttonStyle(PlainButtonStyle())
                .padding(.bottom, 10)
                .padding(.top, 5)
            }
            .frame(width: 250, height: geometry.size.height - 68)
            // The glass shape *is* the drawer's shape — a second `.roundedCorners`
            // clip on top of it fought the effect's own geometry.
            .glassEffect(in: UnevenRoundedRectangle(cornerRadii: .init(
                bottomTrailing: 30, topTrailing: 30
            )))
        }
        .edgesIgnoringSafeArea(.all)
        .offset(x: isDrawerOpen ? 0 : -250)
        .animation(.easeInOut(duration: 0.3), value: isDrawerOpen)
        .transition(.move(edge: .leading))
    }

    // MARK: - Conversation List Views
    private func conversationListView(conversations: [Conversation], isPrivate: Bool) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                if conversations.isEmpty {
                    Text("No conversations yet")
                        .foregroundColor(.secondary)
                        .padding(.top, 20)
                } else {
                    conversationSections(conversations, isPrivate: isPrivate)
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func privateConversationListView() -> some View {
        Group {
            if !chatModel.isPrivateSectionUnlocked {
                VStack {
                    Spacer()
                    Button(action: {
                        Task {
                            await unlockPrivateConversations()
                        }
                    }) {
                        HStack {
                            Image(systemName: BiometricAuthManager.shared.biometricType().iconName)
                                .font(.system(size: 16))
                            Text("Unlock with \(BiometricAuthManager.shared.biometricType().displayName)")
                                .font(.subheadline)
                        }
                        .padding(.vertical, 12)
                        .padding(.horizontal, 16)
                        .frame(maxWidth: .infinity)
                        .background(Color.accentColor.opacity(0.1))
                        .cornerRadius(8)
                        .padding(.horizontal, 12)
                    }
                    .buttonStyle(PlainButtonStyle())
                    Spacer()
                }
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        HStack {
                            Spacer()
                            Button(action: {
                                chatModel.lockPrivateSection()
                            }) {
                                HStack(spacing: 4) {
                                    Image(systemName: "lock.open.fill")
                                        .font(.caption)
                                    Text("Lock")
                                        .font(.caption)
                                }
                                .foregroundColor(.accentColor)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.accentColor.opacity(0.1))
                                .cornerRadius(8)
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                        .padding(.bottom, 4)

                        if chatModel.privateConversations.isEmpty {
                            Text("No private conversations yet")
                                .foregroundColor(.secondary)
                                .padding(.top, 20)
                        } else {
                            conversationSections(chatModel.privateConversations, isPrivate: true)
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
    }

    /// The drawer's list: the open conversation, then pinned, then the rest, then
    /// a collapsed Archived section (see `ConversationListLayout`). Normal and
    /// private conversations each get their own, because each list passes in
    /// only its own conversations.
    @ViewBuilder
    private func conversationSections(_ conversations: [Conversation], isPrivate: Bool) -> some View {
        let layout = ConversationListLayout(conversations, currentID: chatModel.current?.id)
        let archivedOpen = isPrivate ? archivedExpandedPrivate : archivedExpandedRegular

        if let current = layout.current {
            conversationRow(conversation: current)
        }

        if !layout.pinned.isEmpty {
            drawerSectionLabel(String(localized: "Pinned"), systemImage: "pin.fill")
            ForEach(layout.pinned, id: \.id) { conversation in
                conversationRow(conversation: conversation)
            }
            if !layout.others.isEmpty {
                Divider()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
            }
        }

        ForEach(layout.others, id: \.id) { conversation in
            conversationRow(conversation: conversation)
        }

        if !layout.archived.isEmpty {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if isPrivate { archivedExpandedPrivate.toggle() } else { archivedExpandedRegular.toggle() }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: archivedOpen ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .frame(width: 14)
                    Image(systemName: "archivebox")
                        .font(.caption)
                    Text("Archived")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Text("\(layout.archived.count)")
                        .font(.caption.monospacedDigit())
                }
                .foregroundColor(.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())
            .accessibilityIdentifier(isPrivate ? "chat.drawer.archivedToggle.private" : "chat.drawer.archivedToggle")

            if archivedOpen {
                ForEach(layout.archived, id: \.id) { conversation in
                    conversationRow(conversation: conversation)
                }
            }
        }
    }

    private func drawerSectionLabel(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.caption2)
            Text(title)
                .font(.caption.weight(.semibold))
            Spacer()
        }
        .foregroundColor(.secondary)
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 2)
    }

    private func conversationRow(conversation: Conversation) -> some View {
        Button(action: {
            withAnimation {
                chatModel.select(conversation)
                bot.history = chatModel.current?.history ?? []
                isDrawerOpen = false

                // Clear unread badge when opening a conversation
                if conversation.hasUnreadMessages {
                    clearUnreadMessages(for: conversation.id)
                }
            }
        }) {
            HStack {
                if chatModel.current?.id == conversation.id {
                    Image(systemName: "message.fill")
                        .foregroundColor(.accentColor)
                        .frame(width: 20)
                } else {
                    Color.clear.frame(width: 20)
                }
                if conversation.isPrivate {
                    Image(systemName: "lock.fill")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(getConversationTitle(conversation))
                        .foregroundColor(.primary)
                        .lineLimit(1)

                    // Show progress indicators for template/repeat execution
                    if let templateProgress = chatModel.templateExecutionProgress[conversation.id] {
                        let isPaused = chatModel.pausedTemplateExecutions.contains(conversation.id)
                        // Show ∞ for lazy mode (when total is 0/unknown)
                        let progressText = templateProgress.total == 0 ? "\(templateProgress.current)/∞" : "\(templateProgress.current)/\(templateProgress.total)"
                        Text("Template: \(progressText)\(isPaused ? " (Paused)" : "")")
                            .font(.caption2)
                            .foregroundColor(isPaused ? .gray : .orange)
                    } else if let repeatProgress = chatModel.repeatExecutionProgress[conversation.id] {
                        let isPaused = chatModel.pausedRepeatExecutions.contains(conversation.id)
                        Group {
                            if chatModel.retryQueueConversations.contains(conversation.id) {
                                Text("Retrying: \(repeatProgress.current)/\(repeatProgress.total)\(isPaused ? " (Paused)" : "")")
                            } else {
                                Text("Repeat: \(repeatProgress.current)/\(repeatProgress.total)\(isPaused ? " (Paused)" : "")")
                            }
                        }
                        .font(.caption2)
                        .foregroundColor(isPaused ? .gray : .orange)
                    }
                }
                Spacer()

                // At the trailing edge, so pinned titles line up with the rest.
                if conversation.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }

                // Show processing indicator if this conversation is loading
                if conversationShowsSpinner(conversation.id) {
                    #if os(macOS)
                    ProgressView()
                        .scaleEffect(0.5)
                        .frame(width: 12, height: 12)
                    #else
                    ProgressView()
                        .scaleEffect(0.7)
                    #endif
                }

                // Unread badge indicator - always show if hasUnreadMessages, even when queue is running
                if conversation.hasUnreadMessages && chatModel.current?.id != conversation.id {
                    Circle()
                        .fill(Color.blue)
                        .frame(width: 8, height: 8)
                        .padding(.leading, conversationShowsSpinner(conversation.id) ? 4 : 0)
                }
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 10)
        }
        .buttonStyle(PlainButtonStyle())
        // ari.nav.conversation-jumping: stable per-conversation id so the
        // XCUITest can open a SPECIFIC conversation by title and later assert
        // it is still the current one after the async load/merge has fired.
        .accessibilityIdentifier("chat.drawer.row.\(getConversationTitle(conversation))")
        .background(Color.clear)
        .contextMenu {
            // Template execution controls
            if chatModel.templateExecutionProgress[conversation.id] != nil {
                if chatModel.pausedTemplateExecutions.contains(conversation.id) {
                    Button(action: {
                        chatModel.pausedTemplateExecutions.remove(conversation.id)
                        #if os(iOS)
                        updateIdleTimerState()
                        #endif
                    }) {
                        HStack {
                            Image(systemName: "play.fill")
                            Text("Resume Template")
                        }
                    }
                } else {
                    Button(action: {
                        chatModel.pausedTemplateExecutions.insert(conversation.id)
                        #if os(iOS)
                        updateIdleTimerState()
                        #endif
                    }) {
                        HStack {
                            Image(systemName: "pause.fill")
                            Text("Pause Template")
                        }
                    }
                }

                Button(action: {
                    // Stop template execution for this conversation
                    if templateTargetConversationID == conversation.id {
                        stoppedBatchConversations.insert(conversation.id)
                    }
                    BatchCheckpointStore.shared.recordStop(conversationID: conversation.id)
                    chatModel.templateExecutionProgress.removeValue(forKey: conversation.id)
                    chatModel.pausedTemplateExecutions.remove(conversation.id)
                    conversationsLoading.remove(conversation.id)
                    #if os(iOS)
                    updateIdleTimerState()
                    #endif
                }) {
                    HStack {
                        Image(systemName: "stop.fill")
                        Text("Stop Template")
                    }
                }

                Divider()
            }

            // Repeat execution controls
            if chatModel.repeatExecutionProgress[conversation.id] != nil {
                if chatModel.pausedRepeatExecutions.contains(conversation.id) {
                    Button(action: {
                        chatModel.pausedRepeatExecutions.remove(conversation.id)
                        #if os(iOS)
                        updateIdleTimerState()
                        #endif
                    }) {
                        HStack {
                            Image(systemName: "play.fill")
                            Text("Resume Repeat")
                        }
                    }
                } else {
                    Button(action: {
                        chatModel.pausedRepeatExecutions.insert(conversation.id)
                        #if os(iOS)
                        updateIdleTimerState()
                        #endif
                    }) {
                        HStack {
                            Image(systemName: "pause.fill")
                            Text("Pause Repeat")
                        }
                    }
                }

                Button(action: {
                    // Stop repeat execution for this conversation
                    if repeatTargetConversationID == conversation.id {
                        stoppedBatchConversations.insert(conversation.id)
                    }
                    BatchCheckpointStore.shared.recordStop(conversationID: conversation.id)
                    // Cancel the task
                    if let task = chatModel.repeatExecutionTasks[conversation.id] {
                        task.cancel()
                        chatModel.repeatExecutionTasks.removeValue(forKey: conversation.id)
                        print("   ❌ Cancelled repeat task for conversation \(conversation.id)")
                    }
                    chatModel.repeatExecutionProgress.removeValue(forKey: conversation.id)
                    chatModel.pausedRepeatExecutions.remove(conversation.id)
                    conversationsLoading.remove(conversation.id)
                    #if os(iOS)
                    updateIdleTimerState()
                    #endif
                }) {
                    HStack {
                        Image(systemName: "stop.fill")
                        Text("Stop Repeat")
                    }
                }

                Divider()
            }

            // Pin keeps a conversation right below the open one; Archive moves it
            // to the collapsed section at the bottom of the list. Each undoes the
            // other: pinning an archived conversation brings it back.
            Button(action: {
                withAnimation {
                    chatModel.setPinned(!conversation.isPinned, for: conversation.id)
                }
            }) {
                HStack {
                    Image(systemName: conversation.isPinned ? "pin.slash" : "pin")
                    Text(conversation.isPinned ? "Unpin" : "Pin")
                }
            }
            Button(action: {
                withAnimation {
                    chatModel.setArchived(!conversation.isArchived, for: conversation.id)
                }
            }) {
                HStack {
                    Image(systemName: conversation.isArchived ? "tray.and.arrow.up" : "archivebox")
                    Text(conversation.isArchived ? "Unarchive" : "Archive")
                }
            }

            Divider()

            // Privacy toggle. Moving to Private purges the conversation's
            // Spotlight items immediately (ChatModel.setPrivacy); moving back
            // re-indexes it through the engine-level gate.
            if conversation.isPrivate {
                Button(action: {
                    withAnimation {
                        chatModel.setPrivacy(conversation, isPrivate: false)
                    }
                }) {
                    HStack {
                        Image(systemName: "lock.open")
                        Text("Remove from Private")
                    }
                }
            } else {
                Button(action: {
                    withAnimation {
                        chatModel.setPrivacy(conversation, isPrivate: true)
                    }
                }) {
                    HStack {
                        Image(systemName: "lock.fill")
                        Text("Move to Private")
                    }
                }
            }

            Button(action: {
                withAnimation {
                    #if os(iOS)
                    cleanupConversationAttachments(conversation)
                    #endif
                    chatModel.remove(conversation)
                }
            }) {
                HStack {
                    Image(systemName: "trash")
                    Text("Delete")
                }
            }
        }
    }

    private func unlockPrivateConversations() async {
        let success = await chatModel.unlockPrivateSection()
        if !success {
            print("Failed to authenticate for private conversations")
        }
    }

    // MARK: - Drag and Drop Support

    /// Extract a URL from an NSItemProvider result item.
    /// Finder drops can provide the URL as a URL, Data (bookmark or path bytes), or String (path).
    static func extractURL(from item: NSSecureCoding?) -> URL? {
        if let url = item as? URL {
            return url
        }
        if let data = item as? Data {
            // Try bookmark-style data first, then raw path bytes
            return URL(dataRepresentation: data, relativeTo: nil)
                ?? (String(data: data, encoding: .utf8).flatMap { URL(fileURLWithPath: $0) })
        }
        if let string = item as? String {
            return URL(fileURLWithPath: string)
        }
        return nil
    }

    /// A real file URL from a dropped item, never a bare string: text dragged out of a web
    /// page (which the page controls) such as `/Users/me/.ssh` must not become a workspace.
    static func extractFileURLStrict(from item: NSSecureCoding?) -> URL? {
        if let url = item as? URL { return url.isFileURL ? url : nil }
        if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL { return url }
        if let s = item as? String, s.hasPrefix("file://"), let url = URL(string: s), url.isFileURL { return url }
        return nil
    }

    private func handleDroppedItems(_ providers: [NSItemProvider]) -> Bool {
        print("📥 Handling dropped items: \(providers.count)")

        for (index, provider) in providers.enumerated() {
            print("📦 Provider \(index + 1): registeredTypeIdentifiers = \(provider.registeredTypeIdentifiers)")

            // macOS: try EVERY drop as a potential workspace. Two failure
            // modes we've hit historically:
            //   1) Sync-wait via DispatchGroup deadlocked NSItemProvider's
            //      main-queue callback.
            //   2) We only checked `UTType.fileURL.identifier`, but
            //      `public.folder` does NOT conform to `public.file-url` —
            //      they're separate UTType branches (folder → directory →
            //      item ; file-url → url → data → item). Modern Finder
            //      drops of folders often register ONLY `public.folder`,
            //      so the workspace branch never ran.
            //
            // Strategy: try every known directory-shaped identifier the
            // provider advertises (.fileURL, .folder, .directory) and
            // each registered identifier. The first loadItem that yields
            // a URL whose on-disk type is a directory wins. Fully async
            // (no DispatchGroup.wait).
            #if os(macOS)
            let candidateIdentifiers: [String] = {
                var ids: [String] = []
                if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    ids.append(UTType.fileURL.identifier)
                }
                if provider.hasItemConformingToTypeIdentifier(UTType.folder.identifier) {
                    ids.append(UTType.folder.identifier)
                }
                if provider.hasItemConformingToTypeIdentifier(UTType.directory.identifier) {
                    ids.append(UTType.directory.identifier)
                }
                // Throw in any unrecognized registered identifier as a last
                // resort — covers exotic Finder type advertisements.
                // Only identifiers that are file or folder types: a page can register text.
                for raw in provider.registeredTypeIdentifiers where !ids.contains(raw) {
                    if let t = UTType(raw), t.conforms(to: .fileURL) || t.conforms(to: .folder) || t.conforms(to: .directory) {
                        ids.append(raw)
                    }
                }
                return ids
            }()
            print("📁 Provider \(index + 1) candidate type identifiers for workspace check: \(candidateIdentifiers)")
            // Race the identifiers via a shared latch so only the first
            // directory-bearing resolution triggers addWorkspace. Avoids
            // adding the same workspace twice when .fileURL AND .folder
            // both resolve to the same path.
            let workspaceAdded = AtomicFlag()
            for typeIdentifier in candidateIdentifiers {
                provider.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { item, error in
                    if let error = error {
                        print("📁 Provider \(index + 1) loadItem(\(typeIdentifier)) error: \(error.localizedDescription)")
                        return
                    }
                    guard let url = Self.extractFileURLStrict(from: item) else {
                        print("📁 Provider \(index + 1) loadItem(\(typeIdentifier)) returned non-file-URL item: \(type(of: item as Any))")
                        return
                    }
                    // Same protected-folder list as the ari:// link and remote workspaces.
                    guard !CodeSessionManager.isProtectedHandoffLocation(url) else {
                        print("📁 Refused dropped folder in a protected location: \(url.path)")
                        return
                    }
                    let accessing = url.startAccessingSecurityScopedResource()
                    var isDir: ObjCBool = false
                    let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
                    guard exists && isDir.boolValue else {
                        if accessing { url.stopAccessingSecurityScopedResource() }
                        return
                    }
                    if accessing { url.stopAccessingSecurityScopedResource() }
                    guard workspaceAdded.compareAndSet() else { return }
                    print("📁 Provider \(index + 1) [\(typeIdentifier)] resolved to directory: \(url.path) — adding workspace")
                    Task { @MainActor in
                        guard let convID = self.chatModel.current?.id else {
                            self.codeSessionFeedbackMessage = "No active conversation — start a new chat first, then drop the folder."
                            self.codeSessionFeedbackIsError = true
                            print("❌ No active conversation for workspace drop")
                            return
                        }
                        self.codeSessionManager.addWorkspace(url, for: convID, chatModel: self.chatModel)
                        self.codeSessionFeedbackMessage = "Added workspace '\(url.lastPathComponent)' — code session active"
                        self.codeSessionFeedbackIsError = false
                        // Auto-open the Activity panel so the user gets
                        // immediate visual confirmation the code session is
                        // live — otherwise the sidebar defaults are both off
                        // and the drop feels like a no-op.
                        withAnimation(.easeInOut(duration: 0.15)) {
                            self.sidebarVisible = true
                            self.sidebarModel.focusActivity()
                        }
                        print("✅ Added dropped folder as workspace: \(url.lastPathComponent)")
                    }
                }
            }
            #endif

            // Try to get file representation for any registered type
            // This handles files with specific UTTypes like "public.json", "public.plain-text", etc.
            if let typeIdentifier = provider.registeredTypeIdentifiers.first {
                print("✓ Provider \(index + 1) using type identifier: \(typeIdentifier)")

                _ = provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, error in
                    if let error = error {
                        print("❌ Failed to load file representation: \(error.localizedDescription)")
                        return
                    }

                    guard let url = url else {
                        print("❌ File URL is nil after loading")
                        return
                    }

                    print("📂 Loaded file URL: \(url.path)")

                    let fileName = url.lastPathComponent

                    // IMPORTANT: loadFileRepresentation provides a temporary file that gets deleted
                    // We must read/copy it immediately before this closure returns

                    // Check if it's an image
                    let imageExtensions = ["png", "jpg", "jpeg", "gif", "heic", "heif", "webp"]
                    if imageExtensions.contains(url.pathExtension.lowercased()) {
                        // For images, read the data immediately
                        if let data = try? Data(contentsOf: url) {
                            Task { @MainActor in
                                #if canImport(UIKit)
                                if let image = UIImage(data: data) {
                                    self.selectedImages.append(image)
                                    print("✅ Added dropped image file: \(fileName)")
                                    print("🔢 Total selected images: \(self.selectedImages.count)")
                                    // Delay scroll to allow view to render and expand
                                    try? await Task.sleep(nanoseconds: 100_000_000)
                                    self.scrollID = UUID()
                                }
                                #elseif canImport(AppKit)
                                if let image = NSImage(data: data) {
                                    self.selectedImages.append(image)
                                    print("✅ Added dropped image file: \(fileName)")
                                    print("🔢 Total selected images: \(self.selectedImages.count)")
                                    // Delay scroll to allow view to render and expand
                                    try? await Task.sleep(nanoseconds: 100_000_000)
                                    self.scrollID = UUID()
                                }
                                #endif
                            }
                        } else {
                            print("❌ Failed to read image data from temporary file")
                        }
                    }
                    // Handle text/code files
                    else {
                        let textExtensions = Set(["txt", "md", "markdown", "swift", "py", "js", "ts", "jsx", "tsx",
                                                  "json", "xml", "html", "css", "scss", "less", "yaml", "yml", "toml",
                                                  "c", "h", "cpp", "hpp", "m", "mm", "rs", "go", "rb", "java", "kt",
                                                  "sh", "bash", "zsh", "fish", "ps1", "bat", "cmd",
                                                  "sql", "graphql", "proto", "csv", "tsv", "log",
                                                  "r", "R", "jl", "lua", "pl", "pm", "php",
                                                  "dockerfile", "makefile", "cmake", "gradle",
                                                  "env", "ini", "cfg", "conf", "properties", "plist"])
                        let ext = url.pathExtension.lowercased()
                        let name = url.lastPathComponent.lowercased()
                        // Match by extension OR known filenames without extensions
                        let knownFilenames = Set(["makefile", "dockerfile", "rakefile", "gemfile",
                                                  "podfile", "cartfile", "fastfile", "brewfile",
                                                  ".gitignore", ".gitattributes", ".editorconfig",
                                                  ".env", ".env.local", ".env.development"])
                        if textExtensions.contains(ext) || knownFilenames.contains(name) {
                            if let content = try? String(contentsOf: url, encoding: .utf8) {
                                Task { @MainActor in
                                    self.attachedDocumentContents.append((name: fileName, content: content))
                                    print("✅ Added dropped text file as attachment: \(fileName)")
                                    print("🔢 Total attached documents: \(self.attachedDocumentContents.count)")
                                    print("📄 Document names: \(self.attachedDocumentContents.map { $0.name })")
                                    // Delay scroll to allow view to render and expand
                                    try? await Task.sleep(nanoseconds: 100_000_000)
                                    self.scrollID = UUID()
                                }
                            } else {
                                print("❌ Failed to read text content from temporary file")
                            }
                        } else {
                            print("⚠️ Unsupported file type: \(url.pathExtension)")
                        }
                    }
                }
            }
            // Fallback: Handle images directly (platform-specific)
            else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                print("✓ Provider \(index + 1) has image identifier")
                #if canImport(UIKit)
                _ = provider.loadObject(ofClass: UIImage.self) { image, error in
                    guard let image = image as? UIImage, error == nil else { return }

                    Task { @MainActor in
                        self.selectedImages.append(image)
                        print("✅ Added dropped image to selection")
                        print("🔢 Total selected images: \(self.selectedImages.count)")
                        // Delay scroll to allow view to render and expand
                        try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 seconds
                        self.scrollID = UUID()
                    }
                }
                #elseif canImport(AppKit)
                _ = provider.loadObject(ofClass: NSImage.self) { image, error in
                    guard let image = image as? NSImage, error == nil else { return }

                    Task { @MainActor in
                        self.selectedImages.append(image)
                        print("✅ Added dropped image to selection")
                        print("🔢 Total selected images: \(self.selectedImages.count)")
                        // Delay scroll to allow view to render and expand
                        try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 seconds
                        self.scrollID = UUID()
                    }
                }
                #endif
            }
        }

        return true
    }

    @MainActor
    private func handleDroppedFile(_ url: URL) async {
        print("📥 Handling dropped file: \(url.lastPathComponent)")

        // Check if it's an image
        let imageExtensions = ["png", "jpg", "jpeg", "gif", "heic", "heif", "webp"]
        if imageExtensions.contains(url.pathExtension.lowercased()) {
            do {
                let data = try Data(contentsOf: url)
                #if canImport(UIKit)
                if let image = UIImage(data: data) {
                    selectedImages.append(image)
                    print("✅ Added dropped image file: \(url.lastPathComponent)")
                    print("🔢 Total selected images: \(selectedImages.count)")
                    // Delay scroll to allow view to render and expand
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 seconds
                        scrollID = UUID()
                    }
                }
                #elseif canImport(AppKit)
                if let image = NSImage(data: data) {
                    selectedImages.append(image)
                    print("✅ Added dropped image file: \(url.lastPathComponent)")
                    print("🔢 Total selected images: \(selectedImages.count)")
                    // Delay scroll to allow view to render and expand
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 seconds
                        scrollID = UUID()
                    }
                }
                #endif
            } catch {
                print("❌ Failed to load image from dropped file: \(error)")
            }
        }
        // Check if it's a text/code file
        else {
            let textExtensions = Set(["txt", "md", "markdown", "swift", "py", "js", "ts", "jsx", "tsx",
                                      "json", "xml", "html", "css", "scss", "less", "yaml", "yml", "toml",
                                      "c", "h", "cpp", "hpp", "m", "mm", "rs", "go", "rb", "java", "kt",
                                      "sh", "bash", "zsh", "fish", "ps1", "bat", "cmd",
                                      "sql", "graphql", "proto", "csv", "tsv", "log",
                                      "r", "R", "jl", "lua", "pl", "pm", "php",
                                      "dockerfile", "makefile", "cmake", "gradle",
                                      "env", "ini", "cfg", "conf", "properties", "plist"])
            let ext = url.pathExtension.lowercased()
            let name = url.lastPathComponent.lowercased()
            let knownFilenames = Set(["makefile", "dockerfile", "rakefile", "gemfile",
                                      "podfile", "cartfile", "fastfile", "brewfile",
                                      ".gitignore", ".gitattributes", ".editorconfig",
                                      ".env", ".env.local", ".env.development"])
            if textExtensions.contains(ext) || knownFilenames.contains(name) {
                do {
                    let content = try String(contentsOf: url, encoding: .utf8)
                    // Add as document attachment instead of appending to input text
                    attachedDocumentContents.append((name: url.lastPathComponent, content: content))
                    print("✅ Added dropped text file as attachment: \(url.lastPathComponent)")
                    print("🔢 Total attached documents: \(attachedDocumentContents.count)")
                    print("📄 Document names: \(attachedDocumentContents.map { $0.name })")
                    // Delay scroll to allow view to render and expand
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 seconds
                        scrollID = UUID()
                    }
                } catch {
                    print("❌ Failed to read text from dropped file: \(error)")
                }
            } else {
                print("⚠️ Unsupported file type: \(url.pathExtension)")
            }
        }
    }

    // MARK: - Helper Methods
    private func getModelPath(for modelName: String) -> String {
        // No bundled model anymore — resolve from downloaded models only.
        // Empty path means "not downloaded"; callers fall back gracefully.
        // A picture model never resolves here (LocalTextModelResolver).
        if case .found(let resolved) = LocalTextModelResolver.resolve(modelName) {
            return resolved.path
        }
        return ""
    }

    private func getDownloadedModels() -> [String] {
        var models: [String] = []
        let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!

        // 1. MLX models via centralized resolver (checks mlx-models/ and Hub cache)
        let downloaded = MLXModelDownloader.shared.listDownloadedModels()
        for model in downloaded {
            models.append(model.name)
        }

        // 2. Legacy GGUF files in ~/Documents/
        if let contents = try? FileManager.default.contentsOfDirectory(at: documentsPath, includingPropertiesForKeys: nil) {
            for url in contents where url.pathExtension == "gguf" {
                models.append(url.lastPathComponent)
            }
        }

        // Language models only: a picture model's id or name must never be
        // offered as a text model (it would be written to SelectedLocalModel
        // and handed to the LLM loader).
        let pictures = PictureModelGuard.Catalog(models: LocalDiffusion.shared.listedModels())
        return models.filter { name in
            !PictureModelGuard.isPictureModel(
                name, catalog: pictures,
                resolvesAsTextModel: MLXModelDownloader.resolveModelDirectory(name) != nil
            )
        }
    }
    
    // Microphone button helper functions - shared by iOS and macOS
    private func getMicrophoneIcon() -> String {
        return "mic.fill"  // Always use same icon for consistent size
    }
    
    private func getMicrophoneColor() -> Color {
        if voiceManager.conversationMode {
            if voiceManager.isRecording {
                return .green  // Actively listening
            } else if loading || isTTSSpeaking {
                return .orange  // Paused for AI response or TTS
            } else {
                return .blue  // Ready in conversation mode
            }
        } else {
            return .primary  // Normal state
        }
    }
    
    private func getMicrophoneBackground() -> Color {
        if voiceManager.conversationMode {
            if voiceManager.isRecording {
                return Color.green.opacity(0.3)  // Green when actively listening
            } else if loading || isTTSSpeaking {
                return Color.orange.opacity(0.3)  // Orange when AI is responding or TTS is speaking
            } else {
                return Color.blue.opacity(0.3)  // Blue when ready in conversation mode
            }
        } else {
            return Color.gray.opacity(0.3)  // Gray when not in conversation mode
        }
    }
    
    /// Follows the conversation to its newest message.
    ///
    /// ari.guards.unanimated-bottom-follow: this scroll must not be animated.
    /// An animated `scrollTo` into the `LazyVStack` while the viewport below it
    /// changes height (the "Retrying:" / "Repeat:" bar appearing as messages
    /// are added and removed) can leave SwiftUI laying out forever inside one
    /// render, so the main thread never comes back and the app is frozen.
    private func scrollToBottom(with proxy: ScrollViewProxy) {
        guard autoScroll else { return }

        // Cancel any pending scroll
        scrollDebounceWorkItem?.cancel()

        // Create new debounced scroll work item
        let workItem = DispatchWorkItem {
            proxy.scrollTo("bottom", anchor: .bottom)
        }

        scrollDebounceWorkItem = workItem

        // Debounced to avoid jitter from rapid changes
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: workItem)
    }
    
    // MARK: - Conversation-level sensitive shield (ari.guards.convo-force-close)

    /// Image shield keys for every image in the open conversation. Used to
    /// decide whether to blur the WHOLE conversation in place (never close).
    private func currentConversationImageKeys() -> [String] {
        guard let conversation = chatModel.current else { return [] }
        var keys: [String] = []
        for message in conversation.messages {
            if let imageFilename = message.imageFilename {
                keys.append(AriMessageMediaItem(
                    filename: imageFilename, isPrivate: conversation.isPrivate, isUserImage: false
                ).sensitiveShieldKey)
            }
            if let userImageFilename = message.userImageFilename {
                keys.append(AriMessageMediaItem(
                    filename: userImageFilename, isPrivate: conversation.isPrivate, isUserImage: true
                ).sensitiveShieldKey)
            }
            for imgFilename in message.userImageFilenames ?? [] {
                keys.append(AriMessageMediaItem(
                    filename: imgFilename, isPrivate: conversation.isPrivate, isUserImage: true
                ).sensitiveShieldKey)
            }
            // A flagged video hides export and gallery like a flagged picture.
            if let videoFilename = message.videoFilename {
                keys.append(ChatViewVideoMediaItem(
                    filename: videoFilename, isPrivate: conversation.isPrivate
                ).sensitiveShieldKey)
            }
        }
        return keys
    }

    /// True when any analyzed image in the open conversation is sensitive
    /// (cache read; per-image shields drive the analysis as media renders).
    private var currentConversationFlaggedSensitive: Bool {
        sensitiveGuard.anySensitive(in: currentConversationImageKeys())
    }

    /// GALLERY-BYPASS GUARD (ari.guards.gallery-bypass-via-menu): true when the
    /// open conversation is showing the sensitive cover UNREVEALED, so a direct
    /// media-gallery open would leak sensitive media without the user ever
    /// revealing. The cog/••• menu BUTTON itself stays reachable over the cover
    /// (build 569); only the gallery-OPEN actions consult this and hide while it
    /// is true. Becomes false once a verified adult reveals (or has the bypass).
    private var currentConversationGalleryBlocked: Bool {
        guard let id = chatModel.current?.id else { return false }
        return sensitiveGuard.conversationDirectMediaBlocked(
            conversationID: id,
            flaggedSensitive: currentConversationFlaggedSensitive
        )
    }

    private func setupInitialState() {
        selectedConversation = chatModel.current
        updateSuggestedPrompts()

        // Restore draft prompt if it exists (important for when view is recreated after model reload)
        if let current = chatModel.current, let draft = current.draftPrompt, !draft.isEmpty {
            inputText = draft
            print("📝 [onAppear] Restored draft")
        }
    }

    #if os(iOS)
    /// Updates the idle timer state based on bot working status and queue activity
    /// Disables idle timer (prevents sleep) when bot is working or any queue is actively running
    private func updateIdleTimerState() {
        Task {
            try? await Task.sleep(nanoseconds: 2000_000_000) // 2000 milliseconds
            let isGloballyProcessing = loading && responseTargetConversationID == chatModel.current?.id
            let isBotWorking = chatModel.current.map { conversationBots[$0.id]?.working ?? false } ?? false
            let isCurrentConversationProcessing = isGloballyProcessing || isBotWorking
            let shouldDisableIdleTimer = isCurrentConversationProcessing || chatModel.isAnyQueueActivelyRunning
            UIApplication.shared.isIdleTimerDisabled = shouldDisableIdleTimer
            print("💡 Idle timer disabled: \(shouldDisableIdleTimer) (isCurrentConversationProcessing: \(isCurrentConversationProcessing), queue active: \(chatModel.isAnyQueueActivelyRunning))")
        }
    }
    #endif
    
    private func updateSuggestedPrompts() {
        // Get prompts based on available APIs and model capabilities
        let hasVision = modelSupportsVision()
        // Check if conversation is new (only has default message or is empty)
        let isNewConversation = selectedConversation?.messages.isEmpty ?? true || 
                                (selectedConversation?.messages.count == 1 && 
                                 selectedConversation?.messages.first?.content == defaultMessage.content)
        
        // Screenshot mode: the chips follow the pinned Apple Intelligence pill,
        // not the owner's real provider (Draw Things would swap in image prompts).
        let chipsUseCloud = AriScreenshotMode.isActive || useSelectedModel
        let chipsProvider: ModelProvider? = AriScreenshotMode.isActive ? .appleIntelligence : (useSelectedModel ? selectedCloudProvider : nil)
        let prompts = getAvailablePrompts(
            useCloudModel: chipsUseCloud,
            cloudProvider: chipsProvider,
            hasVisionSupport: hasVision,
            isNewConversation: isNewConversation
        )
        presentedPrompts = Array(prompts.prefix(4))
    }
    

    private func modelSupportsVision() -> Bool {
        ChatSendPolicy.modelSupportsVision(
            provider: selectedCloudProvider,
            openAIModel: selectedOpenAIModel,
            grokModel: selectedGrokModel,
            localModel: selectedLocalModel,
            localVisionEnabled: isLocalVisionEnabled,
            llamaHasVision: { LlamaMultimodalManager.shared.modelHasVisionSupport($0) }
        )
    }

    /// Explanation shown under attached images when the selected provider can't
    /// see pixels directly and is reading a Vision-derived description instead.
    /// Nil for providers with native vision, so the note only appears when it
    /// actually changes what the user should expect.
    private var appleIntelligenceImageNote: String? {
        guard selectedCloudProvider == .appleIntelligence else { return nil }
        // Ask the backend what it will actually do with the image rather than
        // assuming. On OS 27 with a vision-capable model this returns nil (the
        // model sees the pixels, so there is nothing to warn about); on OS 26
        // it returns the Vision-assisted explanation.
        return ChatBackendSelector.foundationModelsBackend()?.imageSupport.userExplanation
    }

    /// Hands the viewfinder its one route back into the chat.
    ///
    /// Deliberately the same route the image picker takes: attach the frame,
    /// set the text, send. The camera window therefore inherits the selected
    /// provider, the conversation history and spoken replies without knowing
    /// that any of those exist.
    private func setupLiveLook() {
        LiveLookCoordinator.shared.onAsk = { frame, question in
            askAboutFrame(frame, question: question)
        }
    }

    private func setupVoiceManager() {
        speechManager.setVoiceManager(voiceManager)
        speechManager.onAllSpeechComplete = {
            self.isTTSSpeaking = false
        }
        
        voiceManager.onTranscriptionComplete = { transcribedText in
            guard !transcribedText.isEmpty else { return }
            // While the viewfinder is up it owns the microphone turn: it pairs
            // the words with a frame and submits them itself. Sending them from
            // here as well would ask the same question twice, once blind.
            guard !LiveLookCoordinator.shared.isPresented else { return }

            // Store the transcribed text and process it immediately to avoid race conditions
            let finalText = transcribedText
            DispatchQueue.main.async {
                // Only process if we're not already loading a response
                guard !self.loading else {
                    return
                }

                // Set flag to prevent real-time transcription from overwriting
                self.isProcessingTranscription = true
                self.inputText = finalText


                // Immediately process to avoid being overwritten by real-time transcription
                self.queryLLM()

                // Reset flag after a brief delay to allow processing to begin
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.isProcessingTranscription = false
                }
            }
        }
        voiceManager.onConversationModeToggle = { isEnabled in
            DispatchQueue.main.async {
                if isEnabled {
                    // Conversation mode is now active
                } else {
                    // Conversation mode is now inactive
                    // Clear any pending transcription when exiting conversation mode
                    if !self.loading {
                        self.inputText = ""
                    }

                    // CRITICAL: Clean up conversation bot when exiting conversation mode
                    // This ensures the model is properly freed after conversation mode ends
                    if let currentConv = self.chatModel.current {
                        let convID = currentConv.id
                        if self.conversationBots[convID] != nil {
                            print("🎤 Conversation mode ended - cleaning up Bot instance for conversation: \(convID)")
                            // Remove from tracking sets
                            self.chatModel.conversationsUsingLocalModel.remove(convID)
                            // Cancel streaming subscription
                            self.conversationBotCancellables.removeValue(forKey: convID)
                            // Remove the bot to trigger cleanup
                            self.conversationBots.removeValue(forKey: convID)
                        }
                    }
                }
            }
        }
        voiceManager.onRealTimeTranscription = { transcribedText in
            DispatchQueue.main.async {
                // Same reason as above: the viewfinder shows the partial itself,
                // and filling the chat's input field behind it would leave a
                // half-spoken sentence sitting there when the window closes.
                guard !LiveLookCoordinator.shared.isPresented else { return }
                // Only update during active listening, not when processing a completed transcription
                if !self.loading && self.voiceManager.isListening && self.voiceManager.conversationMode && !self.isProcessingTranscription {
                    self.inputText = transcribedText
                    // Real-time transcription updated
                }
            }
        }
    }
    
    /// The model chosen for each provider, as the chat screen holds them.
    private var modelSelections: ChatModelSelections {
        ChatModelSelections(
            openAI: selectedOpenAIModel, grok: selectedGrokModel, anthropic: selectedAnthropicModel,
            claudeAgent: selectedClaudeAgentModel, gemini: selectedGeminiModel, ollama: selectedOllamaModel,
            customEndpoint: selectedCustomEndpointModel, drawThings: selectedDrawThingsModel,
            comfyUI: selectedComfyUIModel, localAI: selectedLocalAIModel,
            bedrock: selectedBedrockModel, local: selectedLocalModel
        )
    }

    private func getCurrentModelInfo() -> (provider: ModelProvider, model: String) {
        // Screenshot mode never shows the owner's real provider/model — the Mac
        // rig runs the real app in the real container. Always Apple Intelligence.
        if AriScreenshotMode.isActive { return (.appleIntelligence, "Apple Intelligence") }
        return ChatModelSelections.current(
            useSelectedModel: useSelectedModel, cloudProvider: selectedCloudProvider, selections: modelSelections
        )
    }

    // Helper function to get the target conversation for the current response
    // Returns (conversation, isCurrentlyViewed)
    // NEVER falls back to current conversation - always uses the provided conversationID
    private func getTargetConversation(conversationID: UUID) -> (conversation: Conversation, isCurrentlyViewed: Bool)? {
        let targetID = conversationID

        print("🎯 Looking for target conversation: \(targetID)")

        // Try to find the target conversation
        if let current = chatModel.current, current.id == targetID {
            // Still on the same conversation
            print("✅ Target conversation is currently viewed: \(targetID)")
            return (current, true)
        } else {
            // User switched conversations - find the original conversation
            if let original = chatModel.conversations.first(where: { $0.id == targetID }) {
                print("✅ Found target conversation in regular conversations: \(targetID)")
                return (original, false)
            } else if let original = chatModel.privateConversations.first(where: { $0.id == targetID }) {
                print("✅ Found target conversation in private conversations: \(targetID)")
                return (original, false)
            } else {
                print("❌ ERROR: Could not find target conversation with ID: \(targetID)")
                return nil
            }
        }
    }

    // Handle bot response for a specific conversation (called after bot.respond() completes)
    private func handleBotResponseForConversation(conversationID: UUID, bot conversationBot: Bot) async {
        print("🤖 Handling bot response for conversation: \(conversationID)")

        #if os(iOS)
        updateIdleTimerState()
        #endif

        // Get model info from the bot that actually generated the response
        let (provider, model) = await MainActor.run { (conversationBot.lastUsedProvider, conversationBot.lastUsedModel) }

        // Find the target conversation
        var targetConversation: Conversation?
        var isCurrentConversation = false

        let result = await MainActor.run { () -> (Conversation?, Bool) in
            if let current = chatModel.current, current.id == conversationID {
                return (current, true)
            } else {
                if let original = chatModel.conversations.first(where: { $0.id == conversationID }) {
                    return (original, false)
                } else if let original = chatModel.privateConversations.first(where: { $0.id == conversationID }) {
                    return (original, false)
                } else {
                    print("🤖 ERROR: Could not find target conversation with ID: \(conversationID)")
                    return (nil, false)
                }
            }
        }

        targetConversation = result.0
        isCurrentConversation = result.1

        guard var conversation = targetConversation else {
            print("🤖 ERROR: No target conversation found for ID: \(conversationID)")
            return
        }

        // Extract bot response content (needed before any conv.messages mutation)
        var botResponseContent: String = await MainActor.run {
            let cloudOutput = conversationBot.selectedModelClient.output
            return !cloudOutput.isEmpty ? cloudOutput : conversationBot.response
        }

        // MARK: Code Session Ephemeral Loop — intercept BEFORE updating conv.messages
        // When code session is active and the response has tool calls, we suppress adding
        // the intermediate response to chat history and instead run the agentic loop task.
        // Cross-platform: iOS runs the same loop with native tools only (no shell).
        if codeSessionManager.isActive {
            var parsedCalls = ToolCallParser.parse(from: botResponseContent)

            // Self-heal: model only announced a plan ("I'll dig into…") with zero tools.
            // One automatic nudge per user turn forces tool use instead of dead prose.
            if parsedCalls.isEmpty {
                let shouldNudge = await MainActor.run {
                    !codeSessionManager.didToolNudgeThisUserTurn
                        && Self.responseNeedsToolNudge(botResponseContent)
                }
                if shouldNudge {
                    print("🛠️ [CodeSession] No tools in response — auto-nudging once to force tool use")
                    await MainActor.run {
                        codeSessionManager.didToolNudgeThisUserTurn = true
                        // Show working state while the forced tool turn runs
                        if let lastBotIdx = conversation.messages.indices.reversed().first(where: {
                            !conversation.messages[$0].isCurrentUser &&
                            conversation.messages[$0].content != defaultMessage.content
                        }) {
                            conversation.messages[lastBotIdx].content = "🔧 Calling tools…"
                            chatModel.update(conversation)
                            if isCurrentConversation {
                                chatModel.current = conversation
                                chatModel.objectWillChange.send()
                            }
                        }
                    }
                    let nudge = """
                    [Ari system — tool use required]
                    You replied without calling any tools. For this Code Session you MUST use tools now \
                    (search_files, glob, list_files, read_file, etc.) to inspect the workspace and answer the user. \
                    Do not only describe what you would do — emit tool calls immediately.
                    """
                    #if os(macOS)
                    await conversationBot.respond(to: nudge, with: [NSImage](), conversationID: conversationID)
                    #else
                    await conversationBot.respond(to: nudge, with: [UIImage](), conversationID: conversationID)
                    #endif
                    botResponseContent = await MainActor.run {
                        let cloudOutput = conversationBot.selectedModelClient.output
                        return !cloudOutput.isEmpty ? cloudOutput : conversationBot.response
                    }
                    parsedCalls = ToolCallParser.parse(from: botResponseContent)
                    print("🛠️ [CodeSession] After tool nudge: \(parsedCalls.count) call(s), content=\(botResponseContent.prefix(160))")
                }
            }

            if !parsedCalls.isEmpty {
                // Remove the streaming placeholder that was added during streaming
                await MainActor.run {
                    if let lastBotIdx = conversation.messages.indices.reversed().first(where: {
                        !conversation.messages[$0].isCurrentUser &&
                        conversation.messages[$0].content != defaultMessage.content
                    }) {
                        // Replace with a compact "working" indicator to avoid empty chat
                        conversation.messages[lastBotIdx].content = "🔧 Running code session..."
                        chatModel.update(conversation)
                        if isCurrentConversation {
                            chatModel.current = conversation
                            chatModel.objectWillChange.send()
                        }
                    }
                }

                // Execute tool calls via the new agentic loop task (ephemeral — no conv.messages pollution)
                let didHandleToolCalls = await handleToolCallsIfNeeded(conversationID: conversationID, bot: conversationBot)
                if didHandleToolCalls { return }
            }
        }

        // Normal path: update conv.messages with bot response
        // When code session is active, never write raw tool-call JSON to conv.messages.
        // If the response contains tool calls, use a placeholder so the chat history stays clean.
        // handleToolCallsIfNeeded (called below) will launch the agentic loop to process them.
        let normalPathContent: String
        if codeSessionManager.isActive && !ToolCallParser.parse(from: botResponseContent).isEmpty {
            normalPathContent = "🔧 Running code session..."
        } else {
            normalPathContent = botResponseContent
        }

        await MainActor.run {
            // Find the last AI message to update (for streaming responses)
            var lastAIMessageIndex: Int? = nil
            var hasUserMessageAfterLastAI = false

            for i in (0..<conversation.messages.count).reversed() {
                if !conversation.messages[i].isCurrentUser &&
                   conversation.messages[i].content != defaultMessage.content {
                    lastAIMessageIndex = i
                    for j in (i+1)..<conversation.messages.count {
                        if conversation.messages[j].isCurrentUser {
                            hasUserMessageAfterLastAI = true
                            break
                        }
                    }
                    break
                }
            }

            if let index = lastAIMessageIndex, !hasUserMessageAfterLastAI {
                // Update existing AI message (e.g. placeholder "🔧 Running code session..." → final)
                conversation.messages[index].content = normalPathContent
                conversation.messages[index].generatedByProvider = provider
                conversation.messages[index].generatedByModel = model
                chatModel.update(conversation)
                if isCurrentConversation {
                    chatModel.current = conversation
                    chatModel.objectWillChange.send()
                }
                // This closure runs on every `bot.response` change, i.e. once per
                // streaming chunk — which makes it the one place that sees the
                // assistant text grow. When this run belongs to another device's
                // dispatch, that growth is what it needs to see. No-ops entirely
                // for local chat (publish is gated on beginStreaming).
                AssistantStreamSync.shared.publish(
                    conversationID: conversationID,
                    message: conversation.messages[index],
                    isFinal: false
                )
            } else {
                var newAIMessage = Message(content: normalPathContent, isCurrentUser: false)
                newAIMessage.generatedByProvider = provider
                newAIMessage.generatedByModel = model
                conversation.messages.append(newAIMessage)
                chatModel.update(conversation)
                if isCurrentConversation {
                    chatModel.current = conversation
                    chatModel.objectWillChange.send()
                    scrollID = UUID()
                }
                AssistantStreamSync.shared.publish(
                    conversationID: conversationID,
                    message: newAIMessage,
                    isFinal: false
                )
            }
        }

        // MARK: Agentic Tool Call Detection (fallback for approval-required tools)
        // Cross-platform. On iOS, shell/LSP calls auto-redirect to native tools
        // instead of thrashing on "shell not available".
        let didHandleToolCalls = await handleToolCallsIfNeeded(conversationID: conversationID, bot: conversationBot)
        if didHandleToolCalls {
            // Tool calls were found by the fallback parser. Ensure the bot message in conv.messages
            // shows the placeholder and never contains raw tool-call JSON.
            await MainActor.run {
                let candidates = [
                    chatModel.current,
                    chatModel.conversations.first(where: { $0.id == conversationID }),
                    chatModel.privateConversations.first(where: { $0.id == conversationID })
                ].compactMap { $0 }
                if var c = candidates.first(where: { $0.id == conversationID }) ?? candidates.first {
                    if let lastBotIdx = c.messages.indices.reversed().first(where: {
                        !c.messages[$0].isCurrentUser && c.messages[$0].content != defaultMessage.content
                    }) {
                        // Only overwrite if the message currently contains tool-call-like JSON
                        let current = c.messages[lastBotIdx].content
                        if current.contains("{\"tool\":") || current.contains("<function_calls>") {
                            c.messages[lastBotIdx].content = "🔧 Running code session..."
                            chatModel.update(c)
                            if chatModel.current?.id == c.id { chatModel.current = c }
                        }
                    }
                }
            }
            return
        }

        // Auto-generate AI title after first exchange (if still default "New Chat")
        await generateAutoTitleIfNeeded(conversationID: conversationID, bot: conversationBot)

        // Clean up and reset state (only if no tool calls were processed)
        resetStateAfterBotFinishes(conversationID: conversationID)
    }

    /// Auto-generate a short descriptive title using the LLM after the first exchange.
    private func generateAutoTitleIfNeeded(conversationID: UUID, bot conversationBot: Bot) async {
        // Only generate if title is still default
        let shouldGenerate = await MainActor.run { () -> (Bool, String, String, ModelProvider, String) in
            let conv: Conversation?
            if chatModel.current?.id == conversationID {
                conv = chatModel.current
            } else {
                conv = chatModel.conversations.first(where: { $0.id == conversationID })
                    ?? chatModel.privateConversations.first(where: { $0.id == conversationID })
            }
            guard let c = conv else { return (false, "", "", .local, "") }
            // Only auto-title after the first full exchange (≥ 2 real messages) and when title is still default
            let realMessages = c.messages.filter { $0.content != defaultMessage.content && !ToolCallParser.isToolResultMessage($0.content) }
            guard c.title == "New Chat" || c.title.hasSuffix("...") || realMessages.count == 2 else { return (false, "", "", .local, "") }
            // Check if the title looks like a raw message truncation (starts with letter, has no special structure)
            guard realMessages.count >= 2 else { return (false, "", "", .local, "") }
            let firstUserMsg = realMessages.first(where: { $0.isCurrentUser })?.content ?? ""
            let firstAIMsg = realMessages.first(where: { !$0.isCurrentUser })?.content.prefix(300) ?? ""
            guard !firstUserMsg.isEmpty else { return (false, "", "", .local, "") }
            return (true, firstUserMsg, String(firstAIMsg), conversationBot.lastUsedProvider, conversationBot.lastUsedModel)
        }

        guard shouldGenerate.0 else { return }
        let (_, userMsg, aiMsg, provider, model) = shouldGenerate

        // Skip if provider is local — no API key to make the title call
        guard provider != .local else { return }

        let titlePrompt = """
        Generate a 3-6 word title for a conversation that starts with:
        User: \(userMsg.prefix(200))
        Assistant: \(aiMsg.prefix(200))

        Requirements:
        - 3 to 6 words maximum
        - No quotes, colons, or punctuation at the end
        - Descriptive and specific, not generic
        - Just the title text, nothing else
        """

        do {
            let titleResponse: String
            switch provider {
            case .anthropic:
                guard let key = KeychainManager.shared.getString(forKey: KeychainManager.anthropicAPIKey), !key.isEmpty else { return }
                // Use haiku for fast, cheap title generation
                titleResponse = try await conversationBot.selectedModelClient.makeAnthropicRequest(
                    prompt: titlePrompt,
                    model: model.contains("haiku") ? model : "claude-haiku-5-5",
                    apiKey: key,
                    history: []
                )
            case .openai:
                guard let key = KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey), !key.isEmpty else { return }
                titleResponse = try await conversationBot.selectedModelClient.makeOpenAIRequest(
                    prompt: titlePrompt,
                    model: (model.contains("mini") || model.contains("luna")) ? model : "gpt-6-luna",
                    apiKey: key,
                    history: []
                )
            case .gemini:
                guard let key = KeychainManager.shared.getString(forKey: KeychainManager.geminiAPIKey), !key.isEmpty else { return }
                titleResponse = try await conversationBot.selectedModelClient.makeGeminiRequest(
                    prompt: titlePrompt,
                    model: "gemini-3.1-flash-lite",
                    apiKey: key,
                    history: []
                )
            case .grok:
                guard let key = GrokCredentialResolver.bearerTokenSync(), !key.isEmpty else { return }
                titleResponse = try await conversationBot.selectedModelClient.makeGrokRequest(
                    prompt: titlePrompt,
                    model: ModelSelectionHelper.grokDefaultChatModel,
                    apiKey: key,
                    history: []
                )
            default:
                return
            }

            let cleanTitle = titleResponse
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                .components(separatedBy: "\n").first ?? ""
            let finalTitle = cleanTitle.count > 60 ? String(cleanTitle.prefix(60)) : cleanTitle

            guard !finalTitle.isEmpty else { return }

            await MainActor.run {
                if var conv = chatModel.conversations.first(where: { $0.id == conversationID })
                    ?? chatModel.privateConversations.first(where: { $0.id == conversationID })
                    ?? chatModel.current {
                    if conv.id == conversationID && (conv.title == "New Chat" || conv.title.hasSuffix("...")) {
                        conv.title = finalTitle
                        chatModel.update(conv)
                        if chatModel.current?.id == conversationID {
                            chatModel.current = conv
                        }
                        print("🏷️ Auto-title generated: '\(finalTitle)'")
                    }
                }
            }
        } catch {
            // Silent failure — auto-title is best-effort
            print("🏷️ Auto-title generation failed: \(error.localizedDescription)")
        }
    }

    /// The markers a tool result uses to say "an image is attached": one per
    /// attachment, written by `CodeSessionManager.attachImagePNG`.
    /// `screenshot saved:` is browser_screenshot's; `image saved:` is
    /// view_image's (and any future tool that hands the model a picture).
    static let imageAttachmentMarkers = ["screenshot saved: ", "image saved: "]

    /// Extract every attached-image filename from a tool result blob.
    ///
    /// One marker per tool call, and a single agentic round can produce
    /// several if the model looked at more than one image. Filenames are
    /// loaded by the caller from Documents/GeneratedImages or
    /// PrivateGeneratedImages and fed to the vision model — so a tool that
    /// attaches a picture and is MISSED here means the model answers about an
    /// image it never saw.
    static func extractImageAttachmentFilenames(from text: String) -> [String] {
        var results: [String] = []
        var remaining = Substring(text)
        while true {
            // Whichever marker comes first in what's left.
            let next = imageAttachmentMarkers
                .compactMap { remaining.range(of: $0) }
                .min(by: { $0.lowerBound < $1.lowerBound })
            guard let range = next else { break }
            let after = remaining[range.upperBound...]
            // Filename ends at the next whitespace (the marker continues
            // with "(~N KB) — already attached..." so a space terminates).
            if let endRange = after.firstIndex(where: { $0.isWhitespace }) {
                let filename = String(after[..<endRange])
                // The text is tool output (web pages, repo files): a name such as
                // `../../Pictures/passport.png` must not walk out of GeneratedImages.
                if AttachmentReferences.isTransferable(filename) { results.append(filename) }
                remaining = after[endRange...]
            } else {
                let filename = String(after).trimmingCharacters(in: .whitespacesAndNewlines)
                if AttachmentReferences.isTransferable(filename) { results.append(filename) }
                break
            }
        }
        return results
    }

    /// Old name, kept so existing call sites and tests keep working.
    static func extractScreenshotFilenames(from text: String) -> [String] {
        extractImageAttachmentFilenames(from: text)
    }

    /// True when the assistant only promised to investigate without calling tools.
    /// Used to auto-nudge Code Sessions instead of leaving Activity at 0.
    static func responseNeedsToolNudge(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // Already has tool markers — no nudge
        if trimmed.contains("\"tool\"") || trimmed.contains("<function_calls>") || trimmed.contains("<tool_call>") {
            return false
        }
        if ToolCallParser.parse(from: trimmed).isEmpty == false { return false }

        let lower = trimmed.lowercased()
        // Short plan-only / intent-only replies that should have used tools
        let intentPhrases = [
            "i'll dig", "i will dig", "i'll inspect", "i will inspect",
            "i'll look", "i will look", "i'll search", "i will search",
            "i'll check", "i will check", "i'll explore", "i will explore",
            "i'll review", "i will review", "i'll find", "i will find",
            "let me dig", "let me inspect", "let me look", "let me search",
            "let me check", "let me explore", "from the actual", "in the codebase",
            "in the project", "in the workspace"
        ]
        if intentPhrases.contains(where: { lower.contains($0) }) { return true }
        // Very short non-answer while code session is active — nudge once
        if trimmed.count < 280 && !lower.contains("```") { return true }
        return false
    }

    /// Detect and process tool calls from the bot response (agentic loop)
    /// Returns `true` if tool calls were found (auto-executed or queued for approval),
    /// meaning the caller should NOT destroy the bot instance.
    /// Cross-platform — iOS code sessions need the same agentic loop. Two
    /// macOS-specific call sites inside (NotificationManager + [NSImage]())
    /// stay locally gated.
    @discardableResult
    private func handleToolCallsIfNeeded(conversationID: UUID, bot conversationBot: Bot) async -> Bool {
        let codeSession = codeSessionManager
        guard codeSession.isActive else { return false }
        // Get the latest bot response
        let responseText: String = await MainActor.run {
            let cloudOutput = conversationBot.selectedModelClient.output
            return !cloudOutput.isEmpty ? cloudOutput : conversationBot.response
        }

        print("🛠️ [CodeSession] Checking for tool calls in response (\(responseText.count) chars)")

        // Parse tool calls from the response
        let toolCalls = await MainActor.run {
            codeSession.parseAndQueueToolCalls(from: responseText)
        }

        print("🛠️ [CodeSession] Parsed \(toolCalls.count) tool call(s)")

        guard !toolCalls.isEmpty else { return false }

        for call in toolCalls {
            print("🛠️ [CodeSession]   → \(call.tool): \(call.description) [status: \(call.status.rawValue)]")
        }

        // Record token usage for this agentic turn.
        // Prefer real counts reported by the API; fall back to char/4 estimation when unavailable.
        await MainActor.run {
            let client     = conversationBot.selectedModelClient
            let realInput  = client.lastInputTokens
            let realOutput = client.lastOutputTokens
            let inputToks  = realInput  > 0 ? realInput  : max(1, responseText.count / 4)
            let outputToks = realOutput > 0 ? realOutput : max(1, responseText.count / 4)
            let provider   = conversationBot.lastUsedProvider
            let model      = conversationBot.lastUsedModel
            codeSession.sessionMetrics.addUsage(
                prompt: inputToks,
                completion: outputToks,
                provider: provider.rawValue,
                model: model
            )
            _ = codeSession.incrementIteration()
            if codeSession.isAtIterationLimit {
                print("🛠️ [CodeSession] ⚠️ Reached max agentic iterations (\(CodeSessionManager.maxAgenticIterations))")
            }
        }

        // Doom loop detection: if no tool calls were returned due to loop detection, inject break message
        let doomLoopDetected = await MainActor.run { codeSession.didDetectDoomLoop }
        if doomLoopDetected {
            print("🛠️ [CodeSession] Doom loop — injecting break message")
            await MainActor.run {
                if var conv = chatModel.current ?? chatModel.conversations.first(where: { $0.id == conversationID }) {
                    let breakMsg = Message(
                        content: "⚠️ **Loop detected**: you've repeated the same tool call \(CodeSessionManager.shared.doomLoopThreshold) times in a row. Please try a different approach. What were you attempting? I can help you find an alternative strategy.",
                        isCurrentUser: false
                    )
                    conv.messages.append(breakMsg)
                    chatModel.update(conv)
                    if chatModel.current?.id == conv.id { chatModel.current = conv }
                    conversationsLoading.remove(conversationID)
                    loading = false
                }
            }
            return true
        }

        // Check the QUEUED status (set by parseAndQueueToolCalls auto-approval logic)
        let hasAutoApproved = await MainActor.run {
            codeSession.pendingToolCalls.contains { $0.status == .approved }
        }
        let hasNeedsApproval = await MainActor.run {
            codeSession.pendingToolCalls.contains { $0.status == .pending }
        }

        if hasAutoApproved {
            print("🛠️ [CodeSession] Auto-executing approved call(s)")
            let results = await executeApprovedToolCallsRouted(conversationID: conversationID, bot: conversationBot)

            if !results.isEmpty {
                let resultText = ToolCallParser.formatResults(results)

                await MainActor.run {
                    conversationsLoading.remove(conversationID)
                    loading = false

                    // Launch ephemeral agentic loop — tool results never go to conv.messages
                    codeSession.agenticLoopTask = Task {
                        await self.runAgenticLoop(conversationID: conversationID, bot: conversationBot, initialResult: resultText)
                    }
                }
            }
        }

        if hasNeedsApproval {
            print("🛠️ [CodeSession] Some call(s) need user approval — waiting")
            // These are already queued in codeSession.pendingToolCalls with .pending status.
            // The CodeSessionView will show them and the user approves via that UI.
            // When approved, the toolCallsApprovedNotification fires, which triggers
            // execution + re-query in the .onReceive handler.

            // Reset loading state so the UI isn't stuck in "loading" while waiting for approval
            await MainActor.run {
                conversationsLoading.remove(conversationID)
                loading = false
                // Store the conversation ID so the approval handler knows which conversation to resume
                codeSession.activeConversationID = conversationID

                // Fire a push notification so the user can approve even if Ari isn't in focus
                let pendingCalls = codeSession.pendingToolCalls.filter { $0.status == .pending }
                #if os(macOS)
                NotificationManager.shared.postToolApprovalNotification(toolCalls: pendingCalls)
                #endif

                // If this is a remote dispatch execution, also notify the dispatcher device
                // A private conversation's calls (commands, file contents, secrets in them) never leave this Mac in
                // plaintext: the request would be a readable iCloud file and CloudKit payload. Approve on the Mac.
                if let sourceDeviceID = codeSession.remoteDispatchSourceDeviceID,
                   !chatModel.privateConversations.contains(where: { $0.id == conversationID }) {
                    let postedID = RemoteApprovalManager.shared.postApprovalRequest(
                        conversationID: conversationID,
                        sourceDeviceID: sourceDeviceID,
                        toolCalls: pendingCalls
                    )
                    // Start polling for remote response
                    startRemoteApprovalPolling(codeSession: codeSession, postedID: postedID)
                }
            }
        }

        return true
    }

    // MARK: - Remote Approval Polling

    /// Poll iCloud for a remote approval response and act on it when received.
    /// Called on Mac when tool calls need approval during a remote dispatch execution.
    private func startRemoteApprovalPolling(codeSession: CodeSessionManager, postedID: UUID) {
        Task {
            // Poll every 3 seconds for up to 5 minutes
            for _ in 0..<100 {
                try? await Task.sleep(nanoseconds: 3_000_000_000)

                // Round 17: read only the file THIS wait posted, with a size bound. The loop used to list the whole container and read and decode
                // every `ApprovalRequest_*` file in it, unbounded, every 3 seconds (any device able to drop files there could plant gigabytes).
                let fm = FileManager.default
                let fileURL = RemoteApprovalManager.approvalFileURL(postedID)
                try? fm.evictUbiquitousItem(at: fileURL)
                if let data = RemoteApprovalManager.boundedApprovalFileData(at: fileURL),
                   let request = try? JSONDecoder().decode(RemoteApprovalRequest.self, from: data),
                   request.executorDeviceID == DeviceIdentification.deviceID,
                   RemoteApprovalManager.responseIsAuthentic(request),   // round 20: signed by the dispatcher, else ignored
                   let response = request.response {

                    // Only the request THIS wait posted, still fresh, naming exactly the calls
                    // pending now. Anything else (an old file, one another device dropped
                    // into the container) must not approve whatever is waiting.
                    // Round 11: checked and applied in ONE main-actor hop (a second batch of calls could otherwise be appended between the
                    // check and `approveAllPendingCalls`, which approves everything pending), against the digests this Mac recorded.
                    let applied = await MainActor.run { () -> Bool in
                        guard RemoteApprovalManager.responseApplies(
                            request, postedID: postedID, conversationID: codeSession.activeConversationID,
                            executorDeviceID: DeviceIdentification.deviceID,
                            pending: codeSession.pendingToolCalls.filter { $0.status == .pending },
                            postedDigests: RemoteApprovalManager.shared.postedDigests(for: postedID) ?? []) else { return false }
                        switch response {
                        case .approved:
                            codeSession.approveAllPendingCalls(alwaysAllow: false)
                        case .approvedAlways:
                            // A remote "always" never widens what runs unattended (it used to flip
                            // auto-approve settings and Smart Auto from a file in the shared container):
                            // it approves exactly the calls that were shown.
                            codeSession.approveAllPendingCalls(alwaysAllow: false)
                        case .rejected:
                            codeSession.rejectAllPendingCalls()
                        }
                        print("🔔 [RemoteApproval] Applied remote response: \(response.rawValue)")
                        return true
                    }
                    if applied {
                        // Clean up the file
                        try? fm.removeItem(at: fileURL)
                        return // Done polling
                    }
                }

                // Check if approval was resolved locally (user approved on Mac directly)
                let stillPending = await MainActor.run {
                    codeSession.pendingToolCalls.contains { $0.status == .pending }
                }
                if !stillPending { return }
            }
        }
    }

    // MARK: - Ephemeral Agentic Loop

    /// Drives the code-session agentic loop after the initial tool calls are detected.
    /// Tool results are fed directly into bot.history — they NEVER appear in conv.messages.
    /// Only the final LLM response (the one with no tool calls) is written to conv.messages.
    private func runAgenticLoop(conversationID: UUID, bot conversationBot: Bot, initialResult: String) async {
        let codeSession = codeSessionManager
        var result = initialResult
        var finishedCleanly = false

        await MainActor.run {
            codeSession.resetIterationCount()
            codeSession.agenticLoopStartTime = Date()
        }

        defer {
            // Always clean up loading state and agenticLoopTask on the MainActor
            let convID = conversationID
            Task { @MainActor in
                codeSession.agenticLoopTask = nil
                codeSession.agenticLoopStartTime = nil
                conversationsLoading.remove(convID)
                loading = false
            }
            // Recompute "diff since here" change flags so MessageView's
            // per-turn button hides when the workspace ended up identical
            // to the snapshot (no actual changes since that point) and
            // appears only on anchors that produced real edits.
            // ConversationSnapshotManager is the whole-file #if os(macOS)
            // so the refresh has to be gated too.
            #if os(macOS)
            Task.detached {
                await ConversationSnapshotManager.shared.refreshChangeFlags()
            }
            #endif
        }

        while !Task.isCancelled {
            // Set loading indicator
            await MainActor.run {
                conversationsLoading.insert(conversationID)
                loading = true
            }

            // Check if the user injected an interrupt message while we were running
            let interrupt: String? = await MainActor.run {
                let msg = codeSession.pendingInterruptMessage
                codeSession.pendingInterruptMessage = nil
                return msg
            }
            if let interrupt = interrupt {
                // Add user interrupt to conv.messages so it appears in chat
                await MainActor.run {
                    let convArr = [
                        chatModel.current,
                        chatModel.conversations.first(where: { $0.id == conversationID }),
                        chatModel.privateConversations.first(where: { $0.id == conversationID })
                    ].compactMap { $0 }
                    if var c = convArr.first(where: { $0.id == conversationID }) ?? convArr.first {
                        c.messages.append(Message(content: interrupt, isCurrentUser: true))
                        chatModel.update(c)
                        if chatModel.current?.id == c.id { chatModel.current = c }
                    }
                }
                // Prepend the interrupt to the next query
                result = interrupt + "\n\n[Context — previous tool results]:\n" + result
            }

            // Auto-compact history if it's getting too long (prevents context window overflow)
            await compactHistoryIfNeeded(bot: conversationBot, conversationID: conversationID)

            // Collect screenshot PNGs from this round's tool results so the
            // next bot turn ACTUALLY SEES them — vision-capable models can
            // reason about pixels; text-only models would only see the
            // text marker. Filenames are extracted from the saved-marker
            // string that executeBrowserScreenshot returns, then loaded
            // from Documents/GeneratedImages (or PrivateGeneratedImages
            // for private conversations). Falls back to an empty array
            // for text-only models so we don't waste bytes / context.
            let screenshotFilenames = Self.extractImageAttachmentFilenames(from: result)
            let canSendVision = modelSupportsVision()

            // Resolve the actual directory the screenshots were SAVED to.
            // ImageEncryptionHelper.saveGeneratedImage uses iCloud Documents
            // when iCloud is available (not the local sandbox Documents).
            // The previous code looked in Storage.getURL(for: .documents),
            // which is local-only, so files were never found and the bot
            // received an empty image array — leading to hallucinated
            // screenshot descriptions. Search BOTH directories: prefer the
            // iCloud-aware path (Storage.cloud) and fall back to the
            // local path for safety / older installs.
            let candidateDocsRoots: [URL] = {
                var roots: [URL] = []
                roots.append(Storage.getURL(for: .cloud))
                let local = Storage.getURL(for: .documents)
                if local.path != roots.first?.path { roots.append(local) }
                return roots
            }()

            #if os(macOS)
            var nsImages: [NSImage] = []
            if canSendVision, !screenshotFilenames.isEmpty {
                outer: for name in screenshotFilenames {
                    for docs in candidateDocsRoots {
                        for sub in ["GeneratedImages", "PrivateGeneratedImages"] {
                            let url = docs.appendingPathComponent(sub).appendingPathComponent(name)
                            if let img = NSImage(contentsOf: url) {
                                nsImages.append(img)
                                continue outer
                            }
                        }
                    }
                    print("⚠️ Agentic loop: failed to load screenshot '\(name)' from any candidate docs root")
                }
                if !nsImages.isEmpty {
                    print("🖼 Agentic loop: feeding \(nsImages.count)/\(screenshotFilenames.count) screenshot image(s) into vision model")
                }
            }
            await conversationBot.respond(to: result, with: nsImages, conversationID: conversationID)
            #else
            var uiImages: [UIImage] = []
            if canSendVision, !screenshotFilenames.isEmpty {
                outer: for name in screenshotFilenames {
                    for docs in candidateDocsRoots {
                        for sub in ["GeneratedImages", "PrivateGeneratedImages"] {
                            let url = docs.appendingPathComponent(sub).appendingPathComponent(name)
                            if let data = try? Data(contentsOf: url), let img = UIImage(data: data) {
                                uiImages.append(img)
                                continue outer
                            }
                        }
                    }
                    print("⚠️ Agentic loop: failed to load screenshot '\(name)' from any candidate docs root")
                }
                if !uiImages.isEmpty {
                    print("🖼 Agentic loop: feeding \(uiImages.count) screenshot image(s) into vision model")
                }
            }
            await conversationBot.respond(to: result, with: uiImages, conversationID: conversationID)
            #endif

            if Task.isCancelled { break }

            // Read the completed response
            let response: String = await MainActor.run {
                let cloudOut = conversationBot.selectedModelClient.output
                return !cloudOut.isEmpty ? cloudOut : conversationBot.response
            }

            // Track token usage for this agentic loop iteration.
            // Use real API-reported counts when available, otherwise estimate from char count.
            await MainActor.run {
                let client     = conversationBot.selectedModelClient
                let realInput  = client.lastInputTokens
                let realOutput = client.lastOutputTokens
                let inputToks  = ChatPresentation.tokenCount(reported: realInput, text: result)
                let outputToks = ChatPresentation.tokenCount(reported: realOutput, text: response)
                let provider   = conversationBot.lastUsedProvider
                let model      = conversationBot.lastUsedModel
                codeSession.sessionMetrics.addUsage(
                    prompt: inputToks,
                    completion: outputToks,
                    provider: provider.rawValue,
                    model: model
                )
            }

            // Parse tool calls from response
            let toolCalls: [ToolCall] = await MainActor.run {
                codeSession.parseAndQueueToolCalls(from: response)
            }

            // Doom loop detection
            let doomLoop: Bool = await MainActor.run { codeSession.didDetectDoomLoop }
            if doomLoop {
                await agenticLoopWritePlaceholder(
                    conversationID: conversationID,
                    content: "⚠️ **Loop detected**: the same tool call was repeated \(codeSession.doomLoopThreshold) times. Stopping to prevent an infinite loop. Please try a different approach.",
                    bot: conversationBot
                )
                finishedCleanly = true
                break
            }

            if toolCalls.isEmpty {
                // No tool calls in this response — it's the final answer; write it to chat
                // Prepend a code-session activity summary so the tool history
                // persists in the conversation transcript instead of being
                // discarded with the code session sidebar.
                let activity = await MainActor.run { renderCodeSessionActivitySummary(codeSession: codeSession) }
                let enriched = activity.isEmpty ? response : "\(activity)\n\n---\n\n\(response)"
                await agenticLoopWriteFinal(conversationID: conversationID, response: enriched, bot: conversationBot)
                finishedCleanly = true
                break
            }

            // Check for calls that need user approval
            let needsApproval: Bool = await MainActor.run {
                codeSession.pendingToolCalls.contains { $0.status == .pending }
            }
            if needsApproval {
                await MainActor.run {
                    conversationsLoading.remove(conversationID)
                    loading = false
                    codeSession.activeConversationID = conversationID
                    // agenticLoopTask is cleared in defer — don't clear here; the approval handler
                    // will create a new Task for the next iteration
                    codeSession.agenticLoopTask = nil

                    // Post a push notification so the user can approve even if Ari is in background
                    let pendingCalls = codeSession.pendingToolCalls.filter { $0.status == .pending }
                    #if os(macOS)
                    NotificationManager.shared.postToolApprovalNotification(toolCalls: pendingCalls)
                    #endif

                    // If this is a remote dispatch execution, also notify the dispatcher device
                    if let sourceDeviceID = codeSession.remoteDispatchSourceDeviceID,
                       !chatModel.privateConversations.contains(where: { $0.id == conversationID }) {
                        let postedID = RemoteApprovalManager.shared.postApprovalRequest(
                            conversationID: conversationID,
                            sourceDeviceID: sourceDeviceID,
                            toolCalls: pendingCalls
                        )
                        startRemoteApprovalPolling(codeSession: codeSession, postedID: postedID)
                    }
                }
                return  // Approval handler restarts the loop when user approves
            }

            // Track iteration count
            let underLimit: Bool = await MainActor.run { codeSession.incrementIteration() }
            if !underLimit {
                await agenticLoopWritePlaceholder(
                    conversationID: conversationID,
                    content: "⚠️ **Agentic loop stopped**: reached the maximum of \(CodeSessionManager.maxAgenticIterations) tool-call iterations. Review the changes so far and send a new message to continue.",
                    bot: conversationBot
                )
                finishedCleanly = true
                break
            }

            // Execute approved tool calls
            let results = await executeApprovedToolCallsRouted(conversationID: conversationID, bot: conversationBot)
            if results.isEmpty { break }
            result = ToolCallParser.formatResults(results)

            // Update placeholder with enriched status for remote monitoring
            let isRemote = await MainActor.run { codeSession.remoteDispatchSourceDeviceID != nil }
            if isRemote {
                let enrichedPlaceholder = await MainActor.run {
                    let iter = codeSession.currentIterationCount
                    let maxIter = CodeSessionManager.maxAgenticIterations
                    let tokens = codeSession.sessionMetrics.totalTokens
                    let cost = codeSession.sessionMetrics.totalCost
                    let toolSummary = codeSession.currentToolSummary ?? codeSession.currentToolName ?? ""
                    return ChatPresentation.codeSessionProgress(
                        step: iter, of: maxIter, tool: toolSummary, tokens: tokens, cost: cost)
                }
                await agenticLoopWritePlaceholder(conversationID: conversationID, content: enrichedPlaceholder, bot: conversationBot)
                // Also write code session sync file for the status bar on iOS.
                // The sync file is only produced when this device is the
                // remote-dispatch SOURCE (a Mac that dispatched the session)
                // so the writer only exists on macOS — call is a no-op on iOS.
                #if os(macOS)
                await MainActor.run { writeCodeSessionSyncFile(conversationID: conversationID) }
                #endif
            }

            // If plan_submit was approved, write the plan into conv.messages now so the user can see it
            if let planContent = await MainActor.run(resultType: Optional<String>.self, body: {
                let p = codeSession.pendingPlanForHistory
                codeSession.pendingPlanForHistory = nil
                return p
            }) {
                await writePlanToConversationHistory(planContent, conversationID: conversationID, bot: conversationBot)
            }
        }

        // If we exited due to cancellation, write an interrupted message
        if Task.isCancelled || !finishedCleanly {
            await agenticLoopWritePlaceholder(
                conversationID: conversationID,
                content: "⏹ Code session interrupted.",
                bot: conversationBot
            )
        }

        // Trigger auto-title generation after the session completes
        if finishedCleanly {
            await generateAutoTitleIfNeeded(conversationID: conversationID, bot: conversationBot)
        }

        resetStateAfterBotFinishes(conversationID: conversationID)
    }

    /// Called when user manually switches from Plan → Code mode via the Picker.
    /// Reads the current plan.md and writes it to conv.messages if found.
    private func manualPlanModeWriteToHistory(conversationID: UUID) async {
        // First check if plan_submit already set pendingPlanForHistory
        let pending: String? = await MainActor.run {
            let p = codeSessionManager.pendingPlanForHistory
            codeSessionManager.pendingPlanForHistory = nil
            return p
        }
        // Fall back to reading the plan file directly
        var planContent: String? = pending
        if planContent == nil {
            planContent = await MainActor.run { codeSessionManager.readPlanFileContent() }
        }
        guard let plan = planContent, !plan.isEmpty else { return }

        await MainActor.run {
            let candidates = [
                chatModel.current,
                chatModel.conversations.first(where: { $0.id == conversationID }),
                chatModel.privateConversations.first(where: { $0.id == conversationID })
            ].compactMap { $0 }
            guard var c = candidates.first(where: { $0.id == conversationID }) ?? candidates.first else { return }

            let msg = Message(
                content: "## 📋 Plan (ready to implement)\n\n" + plan,
                isCurrentUser: false
            )
            c.messages.append(msg)
            chatModel.update(c)
            if chatModel.current?.id == c.id {
                chatModel.current = c
                chatModel.objectWillChange.send()
            }
        }
    }

    /// Write the approved plan into conv.messages so it appears in chat history.
    /// Round 18: runs the approved tool calls with THIS conversation's subagent route in scope (a task-local), so a subagent a call starts goes only to the
    /// provider this conversation already uses (nil for a private or on-device conversation) whatever another run on the shared manager is doing.
    private func executeApprovedToolCallsRouted(conversationID: UUID, bot conversationBot: Bot) async -> [ToolCallResult] {
        let route = await MainActor.run {
            CodeSessionManager.SubagentRoute(
                provider: derivedCallProvider(conversationID: conversationID, bot: conversationBot),
                model: conversationBot.lastUsedModel)
        }
        let manager = codeSessionManager
        return await CodeSessionManager.$subagentRoute.withValue(route) {
            await manager.executeApprovedToolCalls()
        }
    }

    /// Called by runAgenticLoop after plan_submit is approved by the user.
    private func writePlanToConversationHistory(_ planContent: String, conversationID: UUID, bot conversationBot: Bot) async {
        await MainActor.run {
            let candidates = [
                chatModel.current,
                chatModel.conversations.first(where: { $0.id == conversationID }),
                chatModel.privateConversations.first(where: { $0.id == conversationID })
            ].compactMap { $0 }
            guard var c = candidates.first(where: { $0.id == conversationID }) ?? candidates.first else { return }

            // Write the plan as a bot message with a clear header
            var msg = Message(
                content: "## 📋 Plan (ready to implement)\n\n" + planContent,
                isCurrentUser: false
            )
            msg.generatedByProvider = conversationBot.lastUsedProvider
            msg.generatedByModel = conversationBot.lastUsedModel
            c.messages.append(msg)
            chatModel.update(c)
            if chatModel.current?.id == c.id {
                chatModel.current = c
                chatModel.objectWillChange.send()
            }
        }
    }

    /// Auto-compact bot.history when it exceeds the context threshold.
    /// Summarizes older messages using an ephemeral bot, keeping the most recent turns intact.
    /// This prevents context window overflow during long agentic code sessions.
    /// Round 17: where an extra model call for this conversation (a context summary, a subagent) may go: only the provider the conversation already
    /// uses, and nowhere for a private or on-device conversation (nil). It used to fall back to the global cloud selection.
    @MainActor
    private func derivedCallProvider(conversationID: UUID, bot: Bot) -> ModelProvider? {
        CodeSessionManager.derivedCallProvider(
            lastUsed: bot.lastUsedProvider, usesSelectedModel: bot.useSelectedModel, selectedCloud: bot.selectedCloudProvider,
            isPrivate: chatModel.privateConversations.contains(where: { $0.id == conversationID })
                || (chatModel.conversations.first(where: { $0.id == conversationID })?.isPrivate ?? false))
    }

    private func compactHistoryIfNeeded(bot conversationBot: Bot, conversationID: UUID) async {
        let history = await MainActor.run { conversationBot.history }
        let keepRecent = 20  // Keep last 20 chat entries (~10 turns)
        guard history.count > keepRecent + 6 else { return }

        let totalChars = history.reduce(0) { $0 + $1.content.count }
        guard totalChars > 120_000 else { return }  // ~30K tokens — compact well before context limit

        let oldMessages = Array(history.dropLast(keepRecent))
        let recentMessages = Array(history.suffix(keepRecent))

        // Show a live activity indicator during compaction
        await MainActor.run { codeSessionManager.currentToolSummary = "Compacting context…" }
        defer { Task { @MainActor in
            if codeSessionManager.currentToolSummary == "Compacting context…" {
                codeSessionManager.currentToolSummary = nil
            }
        }}

        // Round 17: the summary is made by the provider this conversation already uses, never the global selection. An on-device or private
        // conversation is not summarised by a model at all (that sent up to 4000 characters of every older entry to whichever cloud provider
        // happened to be selected): the older turns are replaced by a summary built here.
        let derived: (provider: ModelProvider, model: String)? = await MainActor.run {
            derivedCallProvider(conversationID: conversationID, bot: conversationBot).map { ($0, conversationBot.lastUsedModel) }
        }
        guard let derived else {
            await codeSessionManager.postLocalOnlyNotice(.summary, conversationID: conversationID)   // round 20: tell the person why there is no model summary
            let note = CodeSessionManager.deterministicCompactionSummary(dropped: oldMessages)
            let compactedHistory: [Chat] = [
                Chat(role: .user, content: "[Context Summary — Earlier Conversation]\n\(note)[End Context Summary]")
            ] + recentMessages
            await MainActor.run {
                conversationBot.history = compactedHistory
                print("🗜️ [Compaction] Compacted \(history.count) → \(compactedHistory.count) messages on this device (no model call)")
            }
            return
        }

        // Build history text for the summarizer — cap each message to avoid huge prompts
        let historyText = oldMessages.map { msg in
            let role = msg.role == .user ? "User/Tool" : "Assistant"
            return "[\(role)]: \(msg.content.prefix(4000))"
        }.joined(separator: "\n\n---\n\n")

        let summaryPrompt = """
        Summarize the following code session conversation history concisely. Include:
        - What the user originally asked for
        - Every file that was read, written, or edited (with exact paths)
        - Commands run and their key outcomes
        - Decisions made and approaches tried
        - Current state of the codebase / what has been accomplished so far

        Preserve all file paths, function names, and technical details exactly.
        Be comprehensive but avoid repeating full file contents.

        History to summarize:
        \(historyText)
        """

        // Ephemeral bot — same pattern as executeSubAgent in CodeSessionManager.
        // Uses the conversation's own provider (round 17); history is discarded after.
        let summaryBot = Bot(nil, false, nil, false, history: [], forceCloudModel: true)
        await MainActor.run { summaryBot.applyOverrideSettings(provider: derived.provider, model: derived.model.isEmpty ? nil : derived.model) }
        #if os(macOS)
        await summaryBot.respond(to: summaryPrompt, with: [NSImage](), conversationID: nil)
        #else
        await summaryBot.respond(to: summaryPrompt, with: [UIImage](), conversationID: nil)
        #endif
        let summary = await MainActor.run {
            let out = summaryBot.selectedModelClient.output
            return out.isEmpty ? summaryBot.response : out
        }

        guard !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            print("🗜️ [Compaction] Summary generation failed — skipping compaction")
            return
        }

        // Replace history: one summary context message + the most recent turns kept in full
        let compactedHistory: [Chat] = [
            Chat(role: .user, content: "[Context Summary — Earlier Conversation]\n\(summary)\n[End Context Summary]")
        ] + recentMessages

        await MainActor.run {
            conversationBot.history = compactedHistory
            let newChars = compactedHistory.reduce(0) { $0 + $1.content.count }
            print("🗜️ [Compaction] Compacted \(history.count) → \(compactedHistory.count) messages (\(totalChars) → \(newChars) chars)")
        }
    }

    /// Write content to the "🔧 Running code session…" placeholder in conv.messages.
    private func agenticLoopWritePlaceholder(conversationID: UUID, content: String, bot conversationBot: Bot) async {
        await MainActor.run {
            let candidates = [
                chatModel.current,
                chatModel.conversations.first(where: { $0.id == conversationID }),
                chatModel.privateConversations.first(where: { $0.id == conversationID })
            ].compactMap { $0 }
            guard var c = candidates.first(where: { $0.id == conversationID }) ?? candidates.first else { return }

            if let idx = c.messages.indices.reversed().first(where: {
                !c.messages[$0].isCurrentUser && c.messages[$0].content.hasPrefix("🔧")
            }) {
                c.messages[idx].content = content
                c.messages[idx].generatedByProvider = conversationBot.lastUsedProvider
                c.messages[idx].generatedByModel = conversationBot.lastUsedModel
            } else {
                var msg = Message(content: content, isCurrentUser: false)
                msg.generatedByProvider = conversationBot.lastUsedProvider
                msg.generatedByModel = conversationBot.lastUsedModel
                c.messages.append(msg)
            }
            chatModel.update(c)
            if chatModel.current?.id == c.id {
                chatModel.current = c
                chatModel.objectWillChange.send()
            }
        }
    }

    /// Render a compact, collapsible-feeling markdown summary of every tool
    /// call that ran during this agentic loop. Surfaced at the top of the
    /// final assistant message so the conversation transcript records WHAT
    /// the model actually did — the code-session sidebar is ephemeral, but
    /// users still want to see "Read X, Wrote Y, ran git status" when they
    /// scroll back later. Pulls from codeSession.executedResults, which the
    /// loop accumulates as each tool finishes.
    private func renderCodeSessionActivitySummary(codeSession: CodeSessionManager) -> String {
        let results = codeSession.executedResults
        guard !results.isEmpty else { return "" }
        var lines: [String] = []
        lines.append("**🛠 Code session activity** (\(results.count) tool call\(results.count == 1 ? "" : "s"))")
        lines.append("")
        for r in results {
            let marker = r.success ? "✓" : "✗"
            let label: String
            if let summary = r.paramSummary, !summary.isEmpty {
                label = "`\(r.tool)` — \(summary)"
            } else {
                label = "`\(r.tool)`"
            }
            var line = "- \(marker) \(label)"
            if !r.success, let err = r.error, !err.isEmpty {
                let oneLine = err.replacingOccurrences(of: "\n", with: " ")
                let short = oneLine.count > 120 ? String(oneLine.prefix(117)) + "..." : oneLine
                line += " — \(short)"
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    /// Replace the running placeholder with the final LLM response and scroll into view.
    private func agenticLoopWriteFinal(conversationID: UUID, response: String, bot conversationBot: Bot) async {
        await MainActor.run {
            let candidates = [
                chatModel.current,
                chatModel.conversations.first(where: { $0.id == conversationID }),
                chatModel.privateConversations.first(where: { $0.id == conversationID })
            ].compactMap { $0 }
            guard var c = candidates.first(where: { $0.id == conversationID }) ?? candidates.first else { return }

            let provider = conversationBot.lastUsedProvider
            let model = conversationBot.lastUsedModel

            if let idx = c.messages.indices.reversed().first(where: {
                !c.messages[$0].isCurrentUser && c.messages[$0].content.hasPrefix("🔧")
            }) {
                c.messages[idx].content = response
                c.messages[idx].generatedByProvider = provider
                c.messages[idx].generatedByModel = model
            } else {
                var msg = Message(content: response, isCurrentUser: false)
                msg.generatedByProvider = provider
                msg.generatedByModel = model
                c.messages.append(msg)
            }
            chatModel.update(c)
            if chatModel.current?.id == c.id {
                chatModel.current = c
                chatModel.objectWillChange.send()
                scrollID = UUID()
            }
        }
    }

    // MARK: - Remote Dispatch Execution

    /// Execute a remote prompt from the dispatch queue — runs in BACKGROUND without switching foreground conversation
    private func executeRemotePrompt(_ queuedPrompt: QueuedPrompt, conversationID: UUID) async -> String? {
        // Round 17: runs that apply sender overrides to shared settings or the shared code session never overlap another dispatched run (RemoteRunGate).
        let exclusive = RemoteRunGate.needsExclusive(
            hasVideoSettings: queuedPrompt.videoSettings != nil, hasPictureModel: queuedPrompt.pictureModelID != nil,
            hasDrawThingsSettings: queuedPrompt.drawThingsSettings != nil, hasImageSettings: queuedPrompt.imageSettings != nil,
            overridesDrawThingsModel: queuedPrompt.selectedProvider == ModelProvider.drawThings.rawValue && queuedPrompt.selectedModel != nil,
            codeSessionActive: queuedPrompt.codeSessionIsActive)
        await RemoteRunGate.shared.acquire(exclusive: exclusive)
        let result = await executeRemotePromptSerialized(queuedPrompt, conversationID: conversationID)
        RemoteRunGate.shared.release(exclusive: exclusive)
        return result
    }

    private func executeRemotePromptSerialized(_ queuedPrompt: QueuedPrompt, conversationID: UUID) async -> String? {
        // Wait for the conversation to sync via iCloud Drive (up to 30 seconds)
        var conversation: Conversation? = nil
        let isPrivate = queuedPrompt.isPrivateConversation
        let maxSyncAttempts = 15 // 15 * 2 seconds = 30 seconds max wait
        for attempt in 0..<maxSyncAttempts {
            conversation = await MainActor.run {
                // Look in the correct array first based on privacy flag
                if isPrivate {
                    return chatModel.privateConversations.first(where: { $0.id == conversationID })
                        ?? chatModel.conversations.first(where: { $0.id == conversationID })
                } else {
                    return chatModel.conversations.first(where: { $0.id == conversationID })
                        ?? chatModel.privateConversations.first(where: { $0.id == conversationID })
                }
            }

            if conversation != nil {
                if attempt > 0 {
                    print("✅ Remote dispatch: conversation \(conversationID) found after \(attempt * 2)s sync wait")
                }
                break
            }

            // Conversation not found yet — wait for iCloud sync
            if attempt == 0 {
                print("⏳ Remote dispatch: conversation \(conversationID) not found locally, waiting for iCloud sync...")
            }

            // Trigger a reload of conversations from disk in case iCloud has synced the file
            await chatModel.loadConversationsAsync()

            try? await Task.sleep(nanoseconds: 2_000_000_000) // 2 seconds
        }

        // If conversation still not found, create a stub so the remote prompt can execute
        // This handles new conversations that haven't synced from the source device yet
        // IMPORTANT: Do NOT select or switch to this conversation — it runs in the background
        if conversation == nil {
            print("📝 Remote dispatch: creating stub conversation \(conversationID) for background execution (isPrivate: \(queuedPrompt.isPrivateConversation))")
            await MainActor.run {
                var stub = Conversation()
                stub.id = conversationID
                stub.title = "New Chat"
                stub.isPrivate = queuedPrompt.isPrivateConversation
                if queuedPrompt.isPrivateConversation {
                    chatModel.privateConversations.insert(stub, at: 0)
                } else {
                    chatModel.conversations.insert(stub, at: 0)
                }
                chatModel.save()
                conversation = stub
            }
        }

        // Apply model settings from the QueuedPrompt to the conversation (sender's model selection)
        // Look in the correct array first based on privacy flag to avoid cross-contamination
        await MainActor.run {
            var conv: Conversation?
            if queuedPrompt.isPrivateConversation {
                conv = chatModel.privateConversations.first(where: { $0.id == conversationID })
                    ?? chatModel.conversations.first(where: { $0.id == conversationID })
            } else {
                conv = chatModel.conversations.first(where: { $0.id == conversationID })
                    ?? chatModel.privateConversations.first(where: { $0.id == conversationID })
            }
            guard var conv = conv else { return }

            // Ensure isPrivate flag is correct (in case conversation was found in the wrong array)
            conv.isPrivate = queuedPrompt.isPrivateConversation

            if let providerRaw = queuedPrompt.selectedProvider,
               let provider = ModelProvider(rawValue: providerRaw) {
                conv.selectedProvider = provider
                conv.selectedModel = queuedPrompt.selectedModel ?? conv.selectedModel
                print("📤 Remote dispatch: applying sender model settings — \(provider.rawValue)/\(conv.selectedModel)")
            }

            chatModel.update(conv)
            conversation = conv
        }

        // Determine override provider/model from QueuedPrompt for background execution
        let overrideProvider: ModelProvider? = queuedPrompt.selectedProvider.flatMap { ModelProvider(rawValue: $0) }
        let overrideModel: String? = queuedPrompt.selectedModel

        // Apply video settings from QueuedPrompt (save originals, apply overrides, restore after)
        // Video gen handlers read from AppStorage, so we temporarily override them
        var origVideoSettings: (String, String, Int, String, String, Int)? = nil
        if let vs = queuedPrompt.videoSettings {
            await MainActor.run {
                origVideoSettings = (grokVideoAspectRatio, grokVideoResolution, grokVideoDuration, veoAspectRatio, veoResolution, veoDuration)
                if let v = vs.grokVideoAspectRatio { self.grokVideoAspectRatio = v }
                if let v = vs.grokVideoResolution { self.grokVideoResolution = v }
                if let v = vs.grokVideoDuration { self.grokVideoDuration = v }
                if let v = vs.veoAspectRatio { self.veoAspectRatio = v }
                if let v = vs.veoResolution { self.veoResolution = v }
                if let v = vs.veoDuration { self.veoDuration = v }
                print("📤 Remote dispatch: applied video settings override")
            }
        }

        // A picture model named by the sender: make this prompt's picture with
        // it, then put the device's own choice back.
        var origPictureModel: String?? = nil
        if let pictureModelID = queuedPrompt.pictureModelID {
            origPictureModel = .some(UserDefaults.standard.string(forKey: LocalDiffusion.preferredModelKey))
            UserDefaults.standard.set(pictureModelID, forKey: LocalDiffusion.preferredModelKey)
        }

        // If Draw Things provider is selected, temporarily set the selected model via AppStorage
        // (image generation reads from selectedDrawThingsModel AppStorage, not Bot instance)
        var origDrawThingsModel: String? = nil
        if overrideProvider == .drawThings, let model = overrideModel {
            await MainActor.run {
                origDrawThingsModel = self.selectedDrawThingsModel
                self.selectedDrawThingsModel = model
                print("📤 Remote dispatch: applied Draw Things model override → \(model)")
            }
        }

        // Apply Draw Things generation settings via UserDefaults (read by ModelClients).
        // Snapshot every key we touch so the device's own settings survive the
        // dispatch, including ones the sender left unset.
        var drawThingsScope: DefaultsOverrideScope?
        if let dts = queuedPrompt.drawThingsSettings {
            drawThingsScope = DefaultsOverrideScope.apply(RemoteDispatchOverrides.drawThings(dts))
            print("📤 Remote dispatch: applied Draw Things settings override (steps:\(dts.steps ?? 20), guidance:\(dts.guidanceScale ?? 7.0), \(dts.width ?? 1024)x\(dts.height ?? 1024), frames:\(dts.numFrames ?? 1))")
        }

        // Apply image generation settings via UserDefaults (read by ModelClients)
        var imageScope: DefaultsOverrideScope?
        if let imgSettings = queuedPrompt.imageSettings {
            imageScope = DefaultsOverrideScope.apply(RemoteDispatchOverrides.image(imgSettings))
            print("📤 Remote dispatch: applied image settings override")
        }

        // Activate code session if the sender had one active and this device can execute code
        #if os(macOS)
        var savedCodeSessionState: CodeSessionManager.CodeSessionState? = nil
        if queuedPrompt.codeSessionIsActive,
           let paths = queuedPrompt.codeSessionWorkspacePaths,
           !paths.isEmpty {
            await MainActor.run {
                // Don't pre-filter with fileExists — sandbox can't see paths until
                // activateForPaths starts the security-scoped browsable root access
                savedCodeSessionState = codeSessionManager.saveCurrentState()
                codeSessionManager.activateForPaths(paths)
                codeSessionManager.activeConversationID = conversationID
                codeSessionManager.remoteDispatchSourceDeviceID = queuedPrompt.sourceDeviceID
                if codeSessionManager.isActive {
                    print("📤 Remote dispatch: activated code session with \(codeSessionManager.workspaceURLs.count) workspace(s)")
                } else {
                    print("📤 Remote dispatch: code session activation failed — no accessible paths from: \(paths)")
                    // Restore previous state if activation failed
                    if let saved = savedCodeSessionState {
                        codeSessionManager.restoreState(saved)
                    }
                }
            }
        }
        #endif

        // Execute in background — set target conversation ID and use message: parameter
        // This follows the same pattern as template/repeat background execution
        await MainActor.run {
            remoteDispatchTargetConversationID = conversationID
            // Arm the live text channel. Until endStreaming below, every growth
            // of this conversation's assistant message is pushed to the
            // dispatching device instead of only landing in an iCloud Drive file
            // it may not read for a minute.
            AssistantStreamSync.shared.beginStreaming(
                conversationID: conversationID,
                isPrivate: queuedPrompt.isPrivateConversation
            )
        }

        // Route explicitly. Relying on `remoteDispatchTargetConversationID` meant a
        // dispatched prompt could be resolved against a template's conversation
        // instead of its own — the same view-global-state collision that broke
        // cross-conversation queueing, which is why remote runs never joined the
        // rotation alongside local batches.
        // Note: executeQuery(message:) appends the user message to the conversation internally
        // Pass image data from QueuedPrompt if present (for vision-capable model dispatch)
        // Tell the scheduler this conversation has queued work waiting.
        //
        // Local template/repeat loops call declareRemaining; the dispatch queue
        // never did. The rotation's yield rule only defers to conversations
        // that have *declared* pending work, so a local batch saw no reason to
        // yield and re-took the slot the instant it freed — before the dispatch
        // processor had submitted its next item. The dispatched conversation
        // therefore never got a turn until every local batch had drained.
        let pendingForConversation = dispatchProcessor.queueItems.filter {
            $0.conversationID == conversationID
                && ($0.status == .queued || $0.status == .assigned || $0.status == .processing)
        }.count
        LocalRunScheduler.shared.declareRemaining(
            provider: overrideProvider ?? chatModel.current?.selectedProvider ?? .local,
            conversationID: conversationID,
            count: max(1, pendingForConversation)
        )

        executeQuery(
            message: queuedPrompt.prompt,
            overrideProvider: overrideProvider,
            overrideModel: overrideModel,
            imageData: queuedPrompt.imageData,
            forceImageGeneration: queuedPrompt.pictureModelID != nil
                || ChatSendPolicy.dispatchedPromptMakesPicture(
                    queuedPrompt.prompt, provider: overrideProvider, model: overrideModel),
            dispatchedPictureModelID: queuedPrompt.pictureModelID,
            targetConversationID: conversationID,
            negativePromptOverride: queuedPrompt.drawThingsSettings?.negativePrompt
        )

        // Wait for the response to complete
        // Poll until the conversation is no longer loading
        // Write sync files periodically so the sender can see progress in real-time
        var attempts = 0
        let maxAttempts = 600 // 10 minutes max (600 * 1 second)
        while attempts < maxAttempts {
            try? await Task.sleep(nanoseconds: 1_000_000_000) // 1 second
            attempts += 1

            // Write sync file every 3 seconds for real-time visibility on sender
            if attempts % 3 == 0 {
                await MainActor.run {
                    if let conv = chatModel.conversations.first(where: { $0.id == conversationID })
                        ?? chatModel.privateConversations.first(where: { $0.id == conversationID }) {
                        writeConversationSyncFile(conv)
                    }
                    #if os(macOS)
                    writeCodeSessionSyncFile(conversationID: conversationID)
                    #endif
                }
            }

            let stillBusy = await MainActor.run {
                let inLoadingSet = conversationsLoading.contains(conversationID)
                #if os(macOS)
                // Also check agentic loop and pending tool calls — the agentic loop
                // briefly removes from conversationsLoading between iterations
                let agenticLoopRunning = codeSessionManager.agenticLoopTask != nil
                let hasPendingToolCalls = !codeSessionManager.pendingToolCalls.isEmpty
                return inLoadingSet || agenticLoopRunning || hasPendingToolCalls
                #else
                return inLoadingSet
                #endif
            }

            if !stillBusy {
                break
            }
        }

        // Restore code session state if we activated one for this dispatch
        #if os(macOS)
        if let savedState = savedCodeSessionState {
            await MainActor.run {
                // Write a final "inactive" sync file so iOS knows session ended
                removeCodeSessionSyncFile(conversationID: conversationID)
                codeSessionManager.restoreState(savedState)
                print("📤 Remote dispatch: restored previous code session state")
            }
        }
        #endif

        // Cleanup target ID and restore video settings
        await MainActor.run {
            if remoteDispatchTargetConversationID == conversationID {
                remoteDispatchTargetConversationID = nil
            }

            // Restore original video settings
            if let orig = origVideoSettings {
                self.grokVideoAspectRatio = orig.0
                self.grokVideoResolution = orig.1
                self.grokVideoDuration = orig.2
                self.veoAspectRatio = orig.3
                self.veoResolution = orig.4
                self.veoDuration = orig.5
            }

            // Restore this device's own picture model choice
            if let orig = origPictureModel {
                if let value = orig {
                    UserDefaults.standard.set(value, forKey: LocalDiffusion.preferredModelKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: LocalDiffusion.preferredModelKey)
                }
            }

            // Restore original Draw Things model
            if let orig = origDrawThingsModel {
                self.selectedDrawThingsModel = orig
            }

            // Restore original Draw Things generation settings
            drawThingsScope?.restore()

            // Restore original image generation settings
            imageScope?.restore()
        }

        // Get the response and also update the QueuedPrompt with image/video URLs
        // so the sender device can display them without waiting for full conversation sync
        let response: String? = await MainActor.run {
            guard let conv = chatModel.conversations.first(where: { $0.id == conversationID })
                ?? chatModel.privateConversations.first(where: { $0.id == conversationID }) else {
                // Conversation not found — mark prompt as failed
                var updatedPrompt = queuedPrompt
                updatedPrompt.status = .failed
                updatedPrompt.error = "Conversation not found on executor device"
                updatedPrompt.completedAt = Date()
                dispatchProcessor.updatePrompt(updatedPrompt)
                return nil
            }

            // Find the last AI message (bot response, error message, etc.)
            if let lastAIMessage = conv.messages.last(where: { !$0.isCurrentUser }) {
                var updatedPrompt = queuedPrompt
                // Always include imageFilename — this is what syncs via iCloud Documents
                if let imgFilename = lastAIMessage.imageFilename {
                    updatedPrompt.resultImageFilename = imgFilename
                }
                // Also include remote URL if it's a publicly-accessible HTTP(S) URL
                // (Skip localhost URLs like Draw Things which aren't reachable from other devices)
                if let imgURL = lastAIMessage.remoteImageURL {
                    let urlStr = imgURL.absoluteString
                    if urlStr.hasPrefix("http") && !urlStr.contains("localhost") && !urlStr.contains("127.0.0.1") {
                        updatedPrompt.resultImageURL = urlStr
                    }
                }
                if let vidFilename = lastAIMessage.videoFilename {
                    updatedPrompt.resultVideoURL = vidFilename
                }
                updatedPrompt.result = lastAIMessage.content
                updatedPrompt.status = .completed
                updatedPrompt.completedAt = Date()
                dispatchProcessor.updatePrompt(updatedPrompt)

                return lastAIMessage.content
            } else {
                // No AI message found — could be an API error that was handled differently
                // Mark as failed so the sender knows something went wrong
                var updatedPrompt = queuedPrompt
                updatedPrompt.status = .failed
                updatedPrompt.error = "No response received from model"
                updatedPrompt.completedAt = Date()
                dispatchProcessor.updatePrompt(updatedPrompt)
                return nil
            }
        }

        // ALWAYS write per-conversation sync file so the sender device can pick up changes
        // (including error responses — the sender needs to see what happened)
        await MainActor.run {
            if let conv = chatModel.conversations.first(where: { $0.id == conversationID })
                ?? chatModel.privateConversations.first(where: { $0.id == conversationID }) {
                // Final delta first: it bypasses the throttle, so the last words
                // land immediately rather than waiting on the file.
                if let lastAI = conv.messages.last(where: { !$0.isCurrentUser }) {
                    AssistantStreamSync.shared.publish(
                        conversationID: conversationID,
                        message: lastAI,
                        isFinal: true
                    )
                }
                writeConversationSyncFile(conv, isFinal: true)
            }
            AssistantStreamSync.shared.endStreaming(conversationID: conversationID)
        }

        print("📤 Remote dispatch completed in background for conversation \(conversationID): \(response?.prefix(50) ?? "nil")")
        return response
    }

    /// Write a per-conversation sync file to iCloud for cross-device sync
    /// The sender device reads this file to pick up conversation changes faster than waiting for conversations.json
    ///
    /// `isFinal` marks the last write of a dispatched run, which publishes its
    /// LAN payload past the throttle — the finished answer has to ship even if
    /// it lands inside the interval that follows the previous progress write.
    private func writeConversationSyncFile(_ conversation: Conversation, isFinal: Bool = false) {
        let cloudURL = Storage.getCloudURL()
        let syncDir = cloudURL.appendingPathComponent("ConversationSync")

        // Create sync directory if needed
        if !FileManager.default.fileExists(atPath: syncDir.path) {
            try? FileManager.default.createDirectory(at: syncDir, withIntermediateDirectories: true)
        }

        // Use .encrypted extension for private conversations so reader knows to decrypt
        let filename = conversation.isPrivate
            ? "sync_\(conversation.id.uuidString).encrypted"
            : "sync_\(conversation.id.uuidString).json"
        let syncURL = syncDir.appendingPathComponent(filename)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data = try encoder.encode(conversation)
            if conversation.isPrivate {
                // Encrypt private conversation data before writing to iCloud
                let encryptedData = try EncryptionManager.shared.encrypt(data)
                try encryptedData.write(to: syncURL, options: [.atomic, .completeFileProtection])
                print("📤 Wrote encrypted conversation sync file: \(filename) (\(conversation.messages.count) messages)")
            } else {
                try data.write(to: syncURL, options: .atomic)
                print("📤 Wrote conversation sync file: \(filename) (\(conversation.messages.count) messages)")
            }

            // Poke the dispatching device.
            //
            // This write is the ONLY carrier of actual message content, and it
            // used to signal nothing at all — while `writeCodeSessionSyncFile`
            // right below pushed its metrics on every tick. That asymmetry is
            // why a dispatch showed live token counts next to a message that
            // stayed empty until iCloud Drive got round to it.
            //
            // The CloudKit signal stays deliberately payload-free: a whole
            // conversation blows the 90KB record budget as soon as it has any
            // history. It says "your copy is stale, read the file now".
            CloudKitSignalService.shared.sendSignal(
                type: "conversationSync",
                contextID: conversation.id.uuidString,
                payloadJSON: nil
            )
            // The LAN has no such budget, so it carries the conversation
            // itself — the point of this write was always the content, and the
            // poke alone left the peer knowing instantly that it was stale and
            // still with nothing to show until iCloud Drive caught up.
            ConversationPayloadSync.shared.publish(conversation, isFinal: isFinal)
            // The poke ships regardless, so a peer that can't apply the payload
            // (older build, locked private section, oversized conversation)
            // still knows to re-read the file.
            LANPeerTransport.shared.broadcast(
                type: "conversationSync",
                payload: conversation.id.uuidString.data(using: .utf8)
            )
        } catch {
            print("❌ Failed to write conversation sync file: \(error)")
        }
    }

    /// Write code session metadata sync file for remote monitoring (macOS → iOS).
    /// Called alongside writeConversationSyncFile during remote dispatch execution.
    #if os(macOS)
    private func writeCodeSessionSyncFile(conversationID: UUID) {
        let codeSession = codeSessionManager
        guard codeSession.isActive, codeSession.remoteDispatchSourceDeviceID != nil else { return }

        // Build recent tool activity list (last 5 completed + currently running)
        var recentActivity: [CodeSessionSyncPayload.ToolActivityItem] = codeSession.executedResults.suffix(5).map {
            .init(tool: $0.tool, paramSummary: $0.paramSummary, success: $0.success, isRunning: false)
        }
        if let currentTool = codeSession.currentToolName {
            recentActivity.append(.init(
                tool: currentTool,
                paramSummary: codeSession.currentToolSummary,
                success: true,
                isRunning: true
            ))
        }

        let payload = CodeSessionSyncPayload(
            conversationID: conversationID,
            executorDeviceID: DeviceIdentification.deviceID,
            isActive: codeSession.isActive,
            sessionMode: codeSession.sessionMode == .plan ? "plan" : "code",
            currentIterationCount: codeSession.currentIterationCount,
            maxIterations: CodeSessionManager.maxAgenticIterations,
            currentToolName: codeSession.currentToolName,
            currentToolSummary: codeSession.currentToolSummary,
            totalTokens: codeSession.sessionMetrics.totalTokens,
            totalCost: codeSession.sessionMetrics.totalCost,
            promptTokens: codeSession.sessionMetrics.promptTokens,
            completionTokens: codeSession.sessionMetrics.completionTokens,
            toolCallCount: codeSession.sessionMetrics.toolCallCount,
            filesModifiedCount: codeSession.filesModifiedCount,
            commandsRunCount: codeSession.commandsRunCount,
            workspacePaths: codeSession.workspaceURLs.map { $0.path },
            recentToolResults: recentActivity.isEmpty ? nil : recentActivity,
            updatedAt: Date()
        )

        let cloudURL = Storage.getCloudURL()
        let syncDir = cloudURL.appendingPathComponent("ConversationSync")
        if !FileManager.default.fileExists(atPath: syncDir.path) {
            try? FileManager.default.createDirectory(at: syncDir, withIntermediateDirectories: true)
        }
        let fileURL = syncDir.appendingPathComponent("CodeSessionSync_\(conversationID.uuidString).json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(payload) {
            try? data.write(to: fileURL, options: [.atomic, .completeFileProtection])
            // Signal dispatcher device via CloudKit push with embedded payload for instant delivery
            CloudKitSignalService.shared.sendSignal(type: "codeSession", contextID: conversationID.uuidString, payloadJSON: data)
        }
    }

    /// Remove the code session sync file when dispatch completes.
    private func removeCodeSessionSyncFile(conversationID: UUID) {
        let cloudURL = Storage.getCloudURL()
        let syncDir = cloudURL.appendingPathComponent("ConversationSync")
        let fileURL = syncDir.appendingPathComponent("CodeSessionSync_\(conversationID.uuidString).json")
        try? FileManager.default.removeItem(at: fileURL)
    }
    #endif

    /// Read and merge a per-conversation sync file from iCloud
    /// Returns the synced conversation if found, nil otherwise
    private func readConversationSyncFile(conversationID: UUID, requireEncrypted: Bool = false) -> Conversation? {
        let cloudURL = Storage.getCloudURL()
        let syncDir = cloudURL.appendingPathComponent("ConversationSync")
        let encryptedURL = syncDir.appendingPathComponent("sync_\(conversationID.uuidString).encrypted")
        let plaintextURL = syncDir.appendingPathComponent("sync_\(conversationID.uuidString).json")

        // Trigger iCloud download for all possible files
        for url in [encryptedURL, plaintextURL, syncDir] {
            do {
                let resourceValues = try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .isUbiquitousItemKey])
                if resourceValues.isUbiquitousItem == true {
                    let status = resourceValues.ubiquitousItemDownloadingStatus
                    if status != .current {
                        try FileManager.default.startDownloadingUbiquitousItem(at: url)
                    }
                }
            } catch {}
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        // Try encrypted file first (private conversations)
        if FileManager.default.fileExists(atPath: encryptedURL.path) {
            do {
                let encryptedData = try Data(contentsOf: encryptedURL)
                let decryptedData = try EncryptionManager.shared.decrypt(encryptedData)
                let conversation = try decoder.decode(Conversation.self, from: decryptedData)
                return conversation
            } catch {
                print("⚠️ Failed to read encrypted conversation sync file: \(error)")
            }
        }

        // Fall back to plaintext file (normal conversations). Never for a private one: its snapshot is the encrypted
        // file, and a plaintext sync_<id>.json dropped next to it is not from this account's private path.
        if !requireEncrypted, FileManager.default.fileExists(atPath: plaintextURL.path) {
            do {
                let data = try Data(contentsOf: plaintextURL)
                let conversation = try decoder.decode(Conversation.self, from: data)
                return conversation
            } catch {
                print("⚠️ Failed to read conversation sync file: \(error)")
            }
        }

        return nil
    }

    /// Read a conversation's sync file and merge it into the local copy.
    ///
    /// Returns true when something actually changed.
    ///
    /// The merge is by message ID (`ConversationMerge`), NOT by message count.
    /// Every caller here used to compare `synced.messages.count > local.count`,
    /// which cannot see a streaming assistant reply — that's one message being
    /// rewritten in place, so the count never moves and the update was thrown
    /// away. It also meant an edited or repaired message never propagated.
    @discardableResult
    private func mergeConversationSyncFile(
        conversationID: UUID,
        assumePrivate: Bool,
        chatModel: ChatModel?
    ) -> Bool {
        guard let chatModel else { return false }
        let local = chatModel.conversations.first(where: { $0.id == conversationID })
            ?? chatModel.privateConversations.first(where: { $0.id == conversationID })
        let localIsPrivate = assumePrivate || (local?.isPrivate ?? false)
            || chatModel.privateConversations.contains(where: { $0.id == conversationID })
        guard let synced = readConversationSyncFile(conversationID: conversationID, requireEncrypted: localIsPrivate) else { return false }
        // The snapshot must be the conversation it is named for, with the privacy of the local copy.
        guard synced.id == conversationID, ConversationMerge.privacyMatches(syncedIsPrivate: synced.isPrivate, localIsPrivate: local?.isPrivate, assumePrivate: assumePrivate) else {
            DispatchDiagnosticLog.log("sync file for \(conversationID.uuidString.prefix(8)) refused: id or privacy does not match the local conversation")
            return false
        }

        guard let outcome = ConversationMerge.mergedWithSignificance(incoming: synced, into: local) else {
            return false // nothing new — don't churn SwiftUI
        }
        let merged = outcome.conversation

        // A content-only difference is two devices rewriting the same in-flight
        // message. Applying it republishes the conversation and rebuilds the
        // chat view — and it landed several times a second during a dispatch,
        // which is what flashed the media gallery and made the status line
        // oscillate. Live assistant text arrives through its own
        // sequence-numbered path, so nothing is lost by declining it here.
        if outcome.significance == .contentOnly {
            return false
        }

        print("📥 Sync file merged for \(conversationID) (\(local?.messages.count ?? 0) → \(merged.messages.count) messages)")
        // Every applied merge republishes the conversation and rebuilds the
        // chat view, so a merge firing on each 3s poll is a redraw source.
        // Record what actually changed rather than inferring it.
        DispatchDiagnosticLog.log("sync merge applied conv=\(conversationID.uuidString.prefix(8)): \(local?.messages.count ?? 0) → \(merged.messages.count) messages")

        if let index = chatModel.conversations.firstIndex(where: { $0.id == conversationID }) {
            chatModel.conversations[index] = merged
        } else if let index = chatModel.privateConversations.firstIndex(where: { $0.id == conversationID }) {
            chatModel.privateConversations[index] = merged
        } else if assumePrivate || merged.isPrivate {
            chatModel.privateConversations.insert(merged, at: 0)
        } else {
            chatModel.conversations.insert(merged, at: 0)
        }

        if chatModel.current?.id == conversationID {
            chatModel.current = merged
            chatModel.objectWillChange.send()
        }
        return true
    }

    /// Clean up a conversation sync file after it's been consumed
    private func cleanupConversationSyncFile(conversationID: UUID) {
        let cloudURL = Storage.getCloudURL()
        // Remove both plaintext and encrypted variants
        let plaintextURL = cloudURL.appendingPathComponent("ConversationSync/sync_\(conversationID.uuidString).json")
        let encryptedURL = cloudURL.appendingPathComponent("ConversationSync/sync_\(conversationID.uuidString).encrypted")
        try? FileManager.default.removeItem(at: plaintextURL)
        try? FileManager.default.removeItem(at: encryptedURL)
    }

    /// When the picture picker names a model on another device and this
    /// conversation would make pictures on-device, queue the request to that
    /// device (the normal dispatch path: same transport, same privacy rules
    /// for private conversations). Returns true when it was sent.
    @discardableResult
    private func sendPictureToRemoteModelIfChosen(_ text: String) -> Bool {
        guard let conv = chatModel.current,
              conv.selectedProvider == .local || conv.selectedProvider == .appleIntelligence,
              selectedImages.isEmpty,
              !text.isEmpty,
              let remote = LocalDiffusion.shared.remotePictureModel(for: conv)
        else { return false }
        if inputText.isEmpty { inputText = text }
        queuePromptForRemoteDispatch(
            deviceID: remote.deviceID,
            executionType: .single,
            repeatCount: 1,
            modelProvider: conv.selectedProvider.rawValue,
            modelID: conv.selectedModel,
            disableTemplate: true,
            pictureModelID: remote.modelID
        )
        return true
    }

    // MARK: - Image Generation Dialog Handlers

    /// Dismiss without sending anything, restoring the user's text so a
    /// mis-detected prompt does not cost them their typing.
    private func handleImageGenerationDialogCancel() {
        if inputText.isEmpty { inputText = pendingImageGenerationText }
        pendingImageGenerationText = ""
        pendingIsImageRequest = false
        pendingUserMessage = ""
        skipKeywordImageDetection = false
    }

    private func handleImageGenerationDialogContinueText() {
        // Remember this answer for the conversation so we stop asking every turn.
        if let conv = chatModel.current {
            rememberedImageChoice[conv.id] = ImageGenerationChoice(model: conv.selectedModel, generateImage: false)
        }
        // User wants to use text LLM, proceed without image generation
        pendingIsImageRequest = false
        skipKeywordImageDetection = true  // Prevent re-detection in executeQuery
        pendingUserMessage = pendingImageGenerationText
        pendingImageGenerationText = ""
        executeQuery()
    }

    private func handleImageGenerationDialogGenerate() {
        // Remember this answer BEFORE the provider/model switch below, so the memo
        // is tagged with the model the user was actually answering about.
        if let conv = chatModel.current {
            rememberedImageChoice[conv.id] = ImageGenerationChoice(model: conv.selectedModel, generateImage: true)
        }
        if sendPictureToRemoteModelIfChosen(pendingImageGenerationText) {
            pendingImageGenerationText = ""
            return
        }
        // User confirmed image generation - switch to image model for current provider
        pendingIsImageRequest = true
        pendingUserMessage = pendingImageGenerationText
        pendingImageGenerationText = ""

        // Auto-switch to image model based on current provider
        if var currentConv = chatModel.current {
            let provider = currentConv.selectedProvider

            if provider == .comfyUI || provider == .localAI {
                // Already on a self-hosted media server — keep it.
            } else if provider == .drawThings {
                // Already on Draw Things — it IS the image generator. Falling
                // through to the default below switched the conversation to
                // Gemini, silently moving image generation off the user's local
                // model after they explicitly chose "generate image".
                // Keep the provider and whatever Draw Things model is selected.
                if currentConv.selectedModel.isEmpty {
                    currentConv.selectedModel = selectedDrawThingsModel.isEmpty ? "draw-things" : selectedDrawThingsModel
                }
            } else if provider == .local || provider == .appleIntelligence, selectedImages.isEmpty,
                      LocalDiffusion.shared.pictureModel(for: chatModel.current) != nil {
                // An on-device image model is installed: the picture is made
                // here, so the conversation keeps its local selection.
            } else if provider == .local || provider == .ollama || provider == .openAICompatible {
                // For local/Ollama/self-hosted endpoints, use Draw Things for image generation
                currentConv.selectedProvider = .drawThings
                currentConv.selectedModel = selectedDrawThingsModel.isEmpty ? "draw-things" : selectedDrawThingsModel
                useSelectedModel = true
                selectedCloudProvider = .drawThings
            } else if provider == .grok {
                // Switch to grok-imagine-image
                currentConv.selectedModel = "grok-imagine-image"
            } else if provider == .openai {
                // Switch to gpt-image-2
                currentConv.selectedModel = "gpt-image-2"
            } else if provider == .gemini {
                // Switch to gemini-3.1-flash-image
                currentConv.selectedModel = "gemini-3.1-flash-image"
            } else if provider == .anthropic {
                // Anthropic doesn't have image gen - use Gemini image gen
                currentConv.selectedProvider = .gemini
                currentConv.selectedModel = "gemini-3.1-flash-image"
                useSelectedModel = true
                selectedCloudProvider = .gemini
            } else {
                // Default to Gemini image gen for other providers
                currentConv.selectedProvider = .gemini
                currentConv.selectedModel = "gemini-3.1-flash-image"
                useSelectedModel = true
                selectedCloudProvider = .gemini
            }

            chatModel.update(currentConv)
            chatModel.current = currentConv
        }

        executeQuery()
    }

    private func handleBotResponse() {
        // SIMPLE RULE: Always find the last AI message and update it
        // If there's no AI message after the last user message, create one

        #if os(iOS)
        updateIdleTimerState()
        #endif

        // During ephemeral agentic loop iterations, suppress streaming UI updates.
        // runAgenticLoop writes the final response to conv.messages directly when done.
        #if os(macOS)
        if codeSessionManager.agenticLoopTask != nil && codeSessionManager.isActive {
            return
        }
        #endif

        // Check if we're still on the same conversation that the response was requested from
        var targetConversation: Conversation?
        let isCurrentConversation: Bool
        var conversationID: UUID?

        if let targetID = responseTargetConversationID {
            conversationID = targetID
            // Try to find the target conversation
            if let current = chatModel.current, current.id == targetID {
                // Still on the same conversation
                targetConversation = current
                isCurrentConversation = true
            } else {
                // User switched conversations - find the original conversation
                if let original = chatModel.conversations.first(where: { $0.id == targetID }) {
                    targetConversation = original
                    isCurrentConversation = false
                } else if let original = chatModel.privateConversations.first(where: { $0.id == targetID }) {
                    targetConversation = original
                    isCurrentConversation = false
                } else {
                    print("🤖 WARNING: Could not find target conversation, falling back to current")
                    targetConversation = chatModel.current
                    isCurrentConversation = true
                }
            }
        } else {
            // No target ID set, use current conversation
            targetConversation = chatModel.current
            conversationID = chatModel.current?.id
            isCurrentConversation = true
        }

        guard var conversation = targetConversation, let convID = conversationID else {
            print("🤖 ERROR: No target conversation!")
            return
        }

        // Get the Bot instance for this specific conversation
        guard let conversationBot = conversationBots[convID] else {
            print("🤖 ERROR: No bot found for conversation \(convID)")
            return
        }

        // Use the bot's actual used provider/model (accurate for remote dispatch overrides).
        // Fall back to getCurrentModelInfo() only if bot hasn't reported yet (early streaming).
        let provider: ModelProvider
        let model: String
        if !conversationBot.lastUsedModel.isEmpty {
            provider = conversationBot.lastUsedProvider
            model = conversationBot.lastUsedModel
        } else {
            (provider, model) = getCurrentModelInfo()
        }

        // When code session is active and tool-call JSON has appeared in the stream, suppress
        // further streaming updates to conv.messages. handleBotResponseForConversation (called
        // after bot.respond() completes) will set the "🔧 Running code session..." placeholder
        // and launch the agentic loop. This prevents raw tool-call JSON from being written to
        // and persisted in the conversation history during the streaming phase.
        if codeSessionManager.isActive && codeSessionManager.agenticLoopTask == nil {
            let r = conversationBot.response
            // Match tool-first {"tool":…} and tool-last {"path":…,"tool":"…"} (Grok native merge)
            if r.contains("\"tool\"") || r.contains("<function_calls>") || r.contains("<tool_call>") {
                return
            }
        }

        // Find the last AI message to update (for streaming responses)
        // Exclude the default "How can I help?" message
        // IMPORTANT: Only update if there are no user messages after the last AI message
        var lastAIMessageIndex: Int? = nil
        var hasUserMessageAfterLastAI = false

        for i in (0..<conversation.messages.count).reversed() {
            if !conversation.messages[i].isCurrentUser &&
               conversation.messages[i].content != defaultMessage.content {
                lastAIMessageIndex = i

                // Check if there are any user messages after this AI message
                for j in (i+1)..<conversation.messages.count {
                    if conversation.messages[j].isCurrentUser {
                        hasUserMessageAfterLastAI = true
                        break
                    }
                }
                break
            }
        }

        if let index = lastAIMessageIndex, !hasUserMessageAfterLastAI {
            // Update existing AI message (streaming) - only if no user messages came after it
            conversation.messages[index].content = conversationBot.response
            conversation.messages[index].generatedByProvider = provider
            conversation.messages[index].generatedByModel = model
        } else {
            // No AI message found OR there are user messages after the last AI message, create a new one
            var newAIMessage = Message(content: conversationBot.response, isCurrentUser: false)
            newAIMessage.generatedByProvider = provider
            newAIMessage.generatedByModel = model
            conversation.messages.append(newAIMessage)
        }

        // Update in-memory ONLY — no disk save during streaming.
        // The final save happens when bot.working becomes false (handleBotResponseForConversation).
        // This prevents per-file I/O from blocking the main thread on every token.
        if isCurrentConversation {
            // Update current directly — didSet is lightweight when ID doesn't change
            self.chatModel.current = conversation
        }
        // Update the backing array (triggers @Published → SwiftUI refresh)
        if conversation.isPrivate {
            if let idx = self.chatModel.privateConversations.firstIndex(where: { $0.id == convID }) {
                self.chatModel.privateConversations[idx] = conversation
            }
        } else {
            if let idx = self.chatModel.conversations.firstIndex(where: { $0.id == convID }) {
                self.chatModel.conversations[idx] = conversation
            }
        }

        // Handle TTS in chunks - start speaking after a sentence or two for faster response
        let responseContent = conversationBot.response
        if TTS && !responseContent.isEmpty {
            let allWords = responseContent.split(separator: " ", omittingEmptySubsequences: true)
            let totalWords = allWords.count

            // Use conversation-specific bot's working state
            let isBotWorking = conversationBot.working

            if totalWords > spokenWordCount {
                let unspokenWords = allWords.dropFirst(spokenWordCount)
                let unspokenText = unspokenWords.joined(separator: " ")
                let unspokenCount = unspokenWords.count

                // Check if we have a complete sentence (ends with . ! or ?)
                let hasSentenceEnd = unspokenText.contains(".") || unspokenText.contains("!") || unspokenText.contains("?")

                // Start speaking early: after 1 sentence OR 8+ words, whichever comes first
                let shouldSpeak = (hasSentenceEnd && unspokenCount >= 3) || unspokenCount >= 8 || (!isBotWorking && unspokenCount > 0)

                if shouldSpeak {
                    var chunkToSpeak = ""
                    var wordsToMark = 0

                    if !isBotWorking {
                        // Response complete - speak everything remaining
                        chunkToSpeak = unspokenText
                        wordsToMark = unspokenCount
                    } else if hasSentenceEnd {
                        // Find the last sentence boundary and speak up to there
                        let words = Array(unspokenWords)
                        var lastSentenceEnd = 0

                        for (i, word) in words.enumerated() {
                            let wordStr = String(word)
                            if wordStr.hasSuffix(".") || wordStr.hasSuffix("!") || wordStr.hasSuffix("?") ||
                               wordStr.hasSuffix(".\"") || wordStr.hasSuffix("!\"") || wordStr.hasSuffix("?\"") {
                                lastSentenceEnd = i + 1
                            }
                        }

                        if lastSentenceEnd > 0 {
                            chunkToSpeak = words.prefix(lastSentenceEnd).joined(separator: " ")
                            wordsToMark = lastSentenceEnd
                        } else {
                            // No sentence end found, speak up to 15 words
                            let chunkSize = min(unspokenCount, 15)
                            chunkToSpeak = words.prefix(chunkSize).joined(separator: " ")
                            wordsToMark = chunkSize
                        }
                    } else {
                        // No sentence end yet, speak a small chunk to get started
                        let chunkSize = min(unspokenCount, 10)
                        chunkToSpeak = Array(unspokenWords).prefix(chunkSize).joined(separator: " ")
                        wordsToMark = chunkSize
                    }

                    if !chunkToSpeak.isEmpty && wordsToMark > 0 {
                        self.spokenText = chunkToSpeak
                        self.spokenWordCount += wordsToMark
                        self.waitingForTTSToFinish = true
                        self.speak(conversationID: conversation.id)
                    }
                }
            }
        }
    }

    // Check if any template or repeat queues are currently running
    private func hasRunningQueues() -> Bool {
        return !chatModel.templateExecutionProgress.isEmpty || !chatModel.repeatExecutionProgress.isEmpty
    }

    // Check if the current conversation has an active queue
    private func currentConversationHasQueue() -> Bool {
        guard let currentConv = chatModel.current else { return false }
        return chatModel.templateExecutionProgress[currentConv.id] != nil || chatModel.repeatExecutionProgress[currentConv.id] != nil
    }

    // Stop all running template and repeat queues
    private func stopAllQueues() {
        // Stop template execution
        // Genuinely stop everything.
        shouldStopTemplate = true
        stoppedBatchConversations.formUnion(chatModel.templateExecutionProgress.keys)
        stoppedBatchConversations.formUnion(chatModel.repeatExecutionProgress.keys)
        for id in Set(chatModel.templateExecutionProgress.keys).union(chatModel.repeatExecutionProgress.keys) {
            BatchCheckpointStore.shared.recordStop(conversationID: id)
        }
        // Cancel all template tasks
        for (convID, task) in chatModel.templateExecutionTasks {
            task.cancel()
            print("   ❌ Cancelled template task for conversation \(convID)")
        }
        chatModel.templateExecutionTasks.removeAll()
        chatModel.templateExecutionProgress.removeAll()
        chatModel.pausedTemplateExecutions.removeAll()

        // Stop repeat execution
        shouldStopRepeating = true
        // Cancel all repeat tasks
        for (convID, task) in chatModel.repeatExecutionTasks {
            task.cancel()
            print("   ❌ Cancelled repeat task for conversation \(convID)")
        }
        chatModel.repeatExecutionTasks.removeAll()
        chatModel.repeatExecutionProgress.removeAll()
        chatModel.pausedRepeatExecutions.removeAll()

        // Remove all conversations from loading set
        conversationsLoading.removeAll()
    }

    private func stopAllLocalModelConversations() {
        print("🛑 Stopping all local model conversations...")
        // Remove all conversations from local model set
        for convID in chatModel.conversationsUsingLocalModel {
            // CRITICAL: Check if this conversation has an active queue before removing from loading set
            // If it has a queue, only remove bot but keep it in loading set and preserve progress
            let hasTemplateQueue = chatModel.templateExecutionProgress[convID] != nil
            let hasRepeatQueue = chatModel.repeatExecutionProgress[convID] != nil

            if hasTemplateQueue || hasRepeatQueue {
                print("⚠️ Conversation \(convID) has active queue - preserving progress and loading state")
                // Only remove the bot, don't touch loading state or progress
                conversationBotCancellables.removeValue(forKey: convID)
                conversationBots.removeValue(forKey: convID)
            } else {
                // No queue - safe to remove completely
                conversationsLoading.remove(convID)
                conversationBotCancellables.removeValue(forKey: convID)
                conversationBots.removeValue(forKey: convID)
                print("🛑 Stopped local model for conversation: \(convID)")
            }
        }
        chatModel.conversationsUsingLocalModel.removeAll()
        loading = false
        print("✅ All local model conversations stopped")
    }

    private func resetStateAfterBotFinishes(conversationID: UUID? = nil) {
        // Get the conversation-specific bot and response content
        var responseContent = ""
        var conversationBot: Bot?

        // Use provided conversationID parameter first, then fall back to responseTargetConversationID
        let targetID = conversationID ?? responseTargetConversationID

        if let targetID = targetID {
            conversationBot = conversationBots[targetID]
            // Check selectedModelClient.output first (for cloud models), then fall back to response (for local models)
            let cloudOutput = conversationBot?.selectedModelClient.output ?? ""
            if !cloudOutput.isEmpty {
                responseContent = cloudOutput
            } else {
                responseContent = conversationBot?.response ?? ""
            }
        } else {
            // Fallback to shared bot (shouldn't happen with new architecture)
            // Check both output sources for fallback case too
            let cloudOutput = bot.selectedModelClient.output
            if !cloudOutput.isEmpty {
                responseContent = cloudOutput
            } else {
                responseContent = bot.response
            }
        }

        print("🤖 resetStateAfterBotFinishes called. Response length: \(responseContent.count)")

        // Always perform cleanup, even if response is empty (error case)

        // Handle final TTS or conversation mode resumption - only if we have content
        if TTS && !responseContent.isEmpty && responseContent != lastFullySpokenResponse {
            let allWords = responseContent.split(separator: " ", omittingEmptySubsequences: true)
            let totalWords = allWords.count

            // Force speak any remaining words
            if spokenWordCount < totalWords {
                let remainingWords = allWords.dropFirst(spokenWordCount)
                let remainingText = remainingWords.joined(separator: " ")
                if !remainingText.isEmpty {
                    self.spokenText = remainingText
                    self.spokenWordCount += remainingWords.count
                    self.speak(conversationID: conversationID)
                }
            }

            // Set AI response complete AFTER queueing final TTS chunk
            speechManager.setAIResponseComplete(true)
        }

        // Store history and update conversation
        // Find the target conversation to update
        DispatchQueue.main.async {
            var targetConversation: Conversation?
            var isCurrentlyViewed = false

            // Use the targetID from parameters
            let finalTargetID = targetID

            if let responseTargetID = finalTargetID {
                // Find the target conversation
                if let index = self.chatModel.conversations.firstIndex(where: { $0.id == responseTargetID }) {
                    targetConversation = self.chatModel.conversations[index]
                } else if let index = self.chatModel.privateConversations.firstIndex(where: { $0.id == responseTargetID }) {
                    targetConversation = self.chatModel.privateConversations[index]
                }

                // Check if we're currently viewing this conversation
                isCurrentlyViewed = self.chatModel.current?.id == responseTargetID
            } else {
                // No target ID set - use current conversation (legacy behavior)
                targetConversation = self.chatModel.current
                isCurrentlyViewed = true
            }

            // Only update history if we have content (skip for errors/empty responses)
            if !responseContent.isEmpty, var targetConv = targetConversation, let convID = finalTargetID {
                // Get the conversation-specific bot for history
                if let convBot = self.conversationBots[convID] {
                    if !self.useSelectedModel {
                        // Only update history for local models (cloud models update in Bot.swift)
                        let userChat = Chat(role: .user, content: self.lastUserQuery)
                        let assistantChat = Chat(role: .bot, content: responseContent)
                        convBot.history.append(userChat)
                        convBot.history.append(assistantChat)
                    }
                    // Update conversation history from conversation-specific bot
                    targetConv.history = convBot.history
                } else {
                    // Fallback to shared bot (shouldn't happen)
                    if !self.useSelectedModel {
                        let userChat = Chat(role: .user, content: self.lastUserQuery)
                        let assistantChat = Chat(role: .bot, content: responseContent)
                        self.bot.history.append(userChat)
                        self.bot.history.append(assistantChat)
                    }
                    targetConv.history = self.bot.history
                }

                self.chatModel.update(targetConv)

                // Only update chatModel.current and scroll if we're viewing this conversation
                if isCurrentlyViewed {
                    self.chatModel.current = targetConv
                    self.scrollID = UUID()
                }
            }

            // Reset loading state - this should be the ONLY place this happens when bot finishes
            self.loading = false

            // Remove conversation from loading set and clean up bot instance
            if let convID = finalTargetID {
                print("🟠 Removing conversation \(convID) from loading set...")
                self.conversationsLoading.remove(convID)
                print("🟢 ✅ Conversation \(convID) removed from loading set. Current set: \(self.conversationsLoading)")

                // CRITICAL: Check if conversation mode is active before cleaning up bot
                // In conversation mode, the bot will be immediately reused, so we should preserve it
                let isInConversationMode = self.voiceManager.conversationMode && isCurrentlyViewed

                if isInConversationMode {
                    print("🎤 Conversation mode active - preserving Bot instance for conversation: \(convID)")
                    // Don't remove from conversationsUsingLocalModel either - it's still active
                    print("🟢 ✅ Conversation \(convID) kept in local model set for conversation mode. Current set: \(self.chatModel.conversationsUsingLocalModel)")
                } else {
                    // Remove from local model tracking
                    if self.chatModel.conversationsUsingLocalModel.contains(convID) {
                        self.chatModel.conversationsUsingLocalModel.remove(convID)
                        print("🟢 ✅ Conversation \(convID) removed from local model set. Current set: \(self.chatModel.conversationsUsingLocalModel)")
                    }

                    // Clean up the bot instance and streaming subscription for this conversation
                    print("🗑️ Cleaning up Bot instance for conversation: \(convID)")
                    self.conversationBotCancellables.removeValue(forKey: convID)
                    self.conversationBots.removeValue(forKey: convID)
                }

                // Mark as unread if user is viewing a different conversation
                if !isCurrentlyViewed {
                    // Find and mark the target conversation as having unread messages
                    if let index = self.chatModel.conversations.firstIndex(where: { $0.id == convID }) {
                        self.chatModel.conversations[index].hasUnreadMessages = true
                        self.chatModel.objectWillChange.send()
                    } else if let index = self.chatModel.privateConversations.firstIndex(where: { $0.id == convID }) {
                        self.chatModel.privateConversations[index].hasUnreadMessages = true
                        self.chatModel.objectWillChange.send()
                    }
                }
            }

            // Clear response target conversation ID
            self.responseTargetConversationID = nil

            // Reset for next response
            // Mark this response as already voiced so the later flush in
            // resetStateAfterBotFinishes does not read the whole thing again.
            self.lastFullySpokenResponse = responseContent
            self.spokenWordCount = 0

            // DON'T reset isTTSSpeaking here - let onAllSpeechComplete handle it
            // The TTS might still be speaking the final chunks after the bot finishes
            // isTTSSpeaking will be set to false by speechManager.onAllSpeechComplete

            // Resume conversation mode if not using TTS (and TTS isn't currently speaking)
            if !self.TTS && !self.speechManager.isSpeaking && self.voiceManager.conversationMode {
                self.voiceManager.resumeListeningInConversationMode()
            }

            // Drain the next queued prompt for this conversation, if any.
            // Run on the next runloop tick so loading-state UI settles first.
            if let convID = finalTargetID {
                DispatchQueue.main.async {
                    self.drainNextQueuedPromptIfPossible(for: convID)
                }
            }
        }

        #if os(iOS)
        updateIdleTimerState()
        #endif
    }

    private func updateMessageAtIndex(_ row: Int) {
        // Find the target conversation to update
        var targetConversation: Conversation?
        var isCurrentlyViewed = false

        if let targetID = self.responseTargetConversationID {
            // Find the target conversation
            if let conv = chatModel.conversations.first(where: { $0.id == targetID }) {
                targetConversation = conv
            } else if let conv = chatModel.privateConversations.first(where: { $0.id == targetID }) {
                targetConversation = conv
            }

            // Check if we're currently viewing this conversation
            isCurrentlyViewed = self.chatModel.current?.id == targetID
        } else {
            // No target ID set - use current conversation (legacy behavior)
            targetConversation = chatModel.current
            isCurrentlyViewed = true
        }

        guard var targetChat = targetConversation,
              row < targetChat.messages.count else {
            print("🤖 Error: Invalid message index or no target chat")
            return
        }

        // Get response content from the CONVERSATION-SPECIFIC bot, not global bot
        let targetID = self.responseTargetConversationID
        let conversationBot = targetID.flatMap { conversationBots[$0] }

        // Check selectedModelClient.output first (for cloud streaming), then fall back to response (for local models)
        var responseContent = ""
        if let cBot = conversationBot {
            let cloudOutput = cBot.selectedModelClient.output
            if !cloudOutput.isEmpty {
                responseContent = cloudOutput
            } else {
                responseContent = cBot.response
            }
        } else {
            // Fallback to global bot
            let cloudOutput = bot.selectedModelClient.output
            if !cloudOutput.isEmpty {
                responseContent = cloudOutput
            } else {
                responseContent = bot.response
            }
        }

        targetChat.messages[row].content = responseContent

        // Update the conversation in the model
        chatModel.update(targetChat)

        // Only update chatModel.current if we're viewing this conversation
        if isCurrentlyViewed {
            chatModel.current = targetChat
        }

        // Force UI update for AI response - ensure it's on main thread
        DispatchQueue.main.async {
            self.chatModel.objectWillChange.send()
        }
        
        // Handle TTS in chunks - start speaking after a sentence or two for faster response
        if TTS && !responseContent.isEmpty {
            let allWords = responseContent.split(separator: " ", omittingEmptySubsequences: true)
            let totalWords = allWords.count

            // Use conversation-specific bot's working state, fall back to global bot
            let isBotWorking = conversationBot?.working ?? bot.working

            if totalWords > spokenWordCount {
                let unspokenWords = allWords.dropFirst(spokenWordCount)
                let unspokenText = unspokenWords.joined(separator: " ")
                let unspokenCount = unspokenWords.count

                // Check if we have a complete sentence (ends with . ! or ?)
                let hasSentenceEnd = unspokenText.contains(".") || unspokenText.contains("!") || unspokenText.contains("?")

                // Start speaking early: after 1 sentence OR 8+ words, whichever comes first
                // This ensures TTS starts quickly while still having natural breaks
                let shouldSpeak = (hasSentenceEnd && unspokenCount >= 3) || unspokenCount >= 8 || (!isBotWorking && unspokenCount > 0)

                if shouldSpeak {
                    var chunkToSpeak = ""
                    var wordsToMark = 0

                    if !isBotWorking {
                        // Response complete - speak everything remaining
                        chunkToSpeak = unspokenText
                        wordsToMark = unspokenCount
                    } else if hasSentenceEnd {
                        // Find the last sentence boundary and speak up to there
                        let words = Array(unspokenWords)
                        var lastSentenceEnd = 0
                        var currentText = ""

                        for (i, word) in words.enumerated() {
                            currentText += (i > 0 ? " " : "") + word
                            let wordStr = String(word)
                            if wordStr.hasSuffix(".") || wordStr.hasSuffix("!") || wordStr.hasSuffix("?") ||
                               wordStr.hasSuffix(".\"") || wordStr.hasSuffix("!\"") || wordStr.hasSuffix("?\"") {
                                lastSentenceEnd = i + 1
                            }
                        }

                        if lastSentenceEnd > 0 {
                            chunkToSpeak = words.prefix(lastSentenceEnd).joined(separator: " ")
                            wordsToMark = lastSentenceEnd
                        } else {
                            // No sentence end found, speak up to 15 words
                            let chunkSize = min(unspokenCount, 15)
                            chunkToSpeak = words.prefix(chunkSize).joined(separator: " ")
                            wordsToMark = chunkSize
                        }
                    } else {
                        // No sentence end yet, speak a small chunk to get started
                        let chunkSize = min(unspokenCount, 10)
                        chunkToSpeak = Array(unspokenWords).prefix(chunkSize).joined(separator: " ")
                        wordsToMark = chunkSize
                    }

                    if !chunkToSpeak.isEmpty && wordsToMark > 0 {
                        self.spokenText = chunkToSpeak
                        self.spokenWordCount += wordsToMark
                        self.waitingForTTSToFinish = true
                        self.speak(conversationID: targetChat.id)
                    }
                }
            }
        }
        
        // Handle completion
        if !bot.working {
            print("🤖 Bot finished working. Final response length: \(responseContent.count)")
            
            // Ensure we have a complete response before finishing
            guard !responseContent.isEmpty else {
                print("🤖 Warning: Bot finished with empty response")
                loading = false
                return
            }
            
            // Handle final TTS or conversation mode resumption
            if TTS {
                let allWords = responseContent.split(separator: " ", omittingEmptySubsequences: true)
                let totalWords = allWords.count
                
                // Force speak any remaining words
                if spokenWordCount < totalWords {
                    let remainingWords = allWords.dropFirst(spokenWordCount)
                    let remainingText = remainingWords.joined(separator: " ")
                    if !remainingText.isEmpty {
                        self.spokenText = remainingText
                        self.spokenWordCount += remainingWords.count
                        self.speak(conversationID: targetChat.id)
                    }
                }
                
                // Set AI response complete AFTER queueing final TTS chunk
                speechManager.setAIResponseComplete(true)
            } else {
                // If not using TTS and in conversation mode, resume listening immediately
                if voiceManager.conversationMode {
                    voiceManager.resumeListeningInConversationMode()
                }
            }
            
            // Store history (bot.history already updated for cloud models in Bot.swift)
            if !useSelectedModel {
                // Only update history for local models (cloud models update in Bot.swift)
                let userChat = Chat(role: .user, content: lastUserQuery)
                let assistantChat = Chat(role: .bot, content: responseContent)
                bot.history.append(userChat)
                bot.history.append(assistantChat)
            }
            // Always update conversation history
            self.chatModel.current?.history = bot.history
            
            // Update conversation and UI on main thread
            DispatchQueue.main.async {
                // Update the conversation
                self.chatModel.update(self.chatModel.current)

                // Force UI refresh after AI response
                self.scrollID = UUID()

                // Reset loading state FIRST
                self.loading = false

                // Reset for next response
                self.spokenWordCount = 0

                // Ensure conversation mode resumes if not using TTS
                if !self.TTS && self.voiceManager.conversationMode {
                        self.voiceManager.resumeListeningInConversationMode()
                } else {
                    }
            }
        }
    }

    private func updateConversationTitle(_ newText: String) {
        guard var currentConversation = chatModel.current else { return }
        // Emptying the box IS a draft change. Returning early here left the
        // old draft in the store, so backspacing a prompt away and coming back
        // to the conversation resurrected it.
        guard !newText.isEmpty else {
            if currentConversation.draftPrompt != nil {
                currentConversation.draftPrompt = nil
                chatModel.update(currentConversation)
            }
            return
        }

        // Check if this is a new conversation (only has the default message, no user messages yet)
        let isNewConversation = currentConversation.messages.count == 1 &&
            currentConversation.messages.first?.content == defaultMessage.content &&
            currentConversation.history.isEmpty

        // Update title while typing in a new conversation (before first message is sent)
        if isNewConversation {
            let maxLength = 50
            currentConversation.title = newText.count > maxLength
                ? String(newText.prefix(maxLength)) + "..."
                : newText
        }

        // Update draft in memory immediately (no disk I/O) for UI responsiveness
        currentConversation.draftPrompt = newText
        chatModel.current = currentConversation

        // Debounce the full save to disk — no need to serialize all conversations on every keystroke
        draftSaveTask?.cancel()
        let convID = currentConversation.id
        draftSaveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000) // 1.5 seconds
            guard !Task.isCancelled else { return }
            // Use the latest in-memory version (not the captured snapshot)
            if let latest = chatModel.current, latest.id == convID {
                chatModel.update(latest)
            }
        }
    }

    private func checkForUnescapedTemplateCharacters(_ newValue: String, oldValue: String) {
        // Don't check if already processing or if dialog is already showing
        guard !showingTemplateEscapeDialog else { return }

        // Don't check if user already made a choice for this draft
        guard !templateEscapeChoiceMadeForCurrentDraft else { return }

        // Only check for paste operations, not manual typing
        // A paste is detected when multiple characters are added at once (more than 1 character difference)
        // and the new text contains the old text (i.e., characters were added, not replaced entirely)
        let isPasteOperation = ChatPresentation.isPasteOperation(newValue: newValue, oldValue: oldValue)

        guard isPasteOperation else { return }

        // Check if text contains unescaped { or }
        let hasUnescapedBrackets = containsUnescapedTemplateBrackets(newValue)

        // Only show dialog if we detected unescaped characters
        if hasUnescapedBrackets {
            unescapedTextToProcess = newValue
            showingTemplateEscapeDialog = true
        }
    }

    private func containsUnescapedTemplateBrackets(_ text: String) -> Bool {
        ChatPresentation.containsUnescapedTemplateBrackets(text)
    }

    private func autoEscapeTemplateCharacters() {
        isProcessingPaste = true
        defer { isProcessingPaste = false }

        let text = unescapedTextToProcess

        // Check if text already has "templated:" prefix
        let hasTemplatedPrefix = text.lowercased().hasPrefix("templated:")

        if hasTemplatedPrefix {
            // Just escape the brackets
            let escaped = escapeTemplateBrackets(text)
            inputText = escaped
        } else {
            // Format as CSV-style templated prompt
            let formatted = formatAsTemplatedPrompt(text)
            inputText = formatted
        }

        // Update draft
        if var currentConversation = chatModel.current {
            currentConversation.draftPrompt = inputText
            chatModel.update(currentConversation)
        }
    }

    private func escapeTemplateBrackets(_ text: String) -> String {
        ChatPresentation.escapeTemplateBrackets(text)
    }

    private func formatAsTemplatedPrompt(_ text: String) -> String {
        ChatPresentation.formatAsTemplatedPrompt(text)
    }

    private var busyProviderTitle: String {
        (busyProvider?.rawValue ?? "Provider") + " is Busy"
    }

    private var busyProviderMessage: String {
        let providerName = busyProvider?.rawValue ?? "this provider"
        if let busyConvID = busyConversationID,
           let busyConv = (chatModel.conversations + chatModel.privateConversations).first(where: { $0.id == busyConvID }) {
            return "Another conversation (\"\(busyConv.title)\") is currently using \(providerName).\n\nYou can stop that conversation and start this one, or cancel and wait for it to finish."
        } else {
            return "Another conversation is currently using \(providerName).\n\nYou can stop that conversation and start this one, or cancel and wait for it to finish."
        }
    }

    private func handleStopBusyConversation() {
        guard let busyConvID = busyConversationID,
              let blockedConvID = blockedConversationID,
              let action = blockedAction else {
            print("⚠️ Missing required state to stop busy conversation")
            return
        }

        print("🛑 Stopping busy conversation: \(busyConvID)")
        print("   Will resume blocked conversation: \(blockedConvID)")

        // Cancel any running tasks for the BUSY conversation (this actually stops the queue loop)
        if let templateTask = chatModel.templateExecutionTasks[busyConvID] {
            templateTask.cancel()
            chatModel.templateExecutionTasks.removeValue(forKey: busyConvID)
            print("   ❌ Cancelled template task for conversation \(busyConvID)")
        }
        if let repeatTask = chatModel.repeatExecutionTasks[busyConvID] {
            repeatTask.cancel()
            chatModel.repeatExecutionTasks.removeValue(forKey: busyConvID)
            print("   ❌ Cancelled repeat task for conversation \(busyConvID)")
        }

        // Stop the bot for the BUSY conversation
        if let busyBot = conversationBots[busyConvID] {
            busyBot.stop()
            print("   🤖 Stopped bot for conversation \(busyConvID)")
        }

        // Clear queue progress tracking for BUSY conversation (this removes the UI indicators)
        chatModel.templateExecutionProgress.removeValue(forKey: busyConvID)
        chatModel.repeatExecutionProgress.removeValue(forKey: busyConvID)
        print("   📊 Cleared queue progress for conversation \(busyConvID)")

        // Remove from loading set
        conversationsLoading.remove(busyConvID)
        print("   ⏹️ Removed conversation \(busyConvID) from loading set")

        // Mark provider as available
        if let provider = busyProvider {
            Bot.markProviderAvailable(provider)
            print("   🔓 Marked provider \(provider.rawValue) as available")
        }

        // Switch to the BLOCKED conversation before resuming its action
        if let blockedConv = chatModel.conversations.first(where: { $0.id == blockedConvID }) ??
                             chatModel.privateConversations.first(where: { $0.id == blockedConvID }) {
            chatModel.current = blockedConv
            print("   🔄 Switched to blocked conversation: \(blockedConvID)")
        }

        // Resume the BLOCKED action for the BLOCKED conversation
        print("   🔄 Resuming blocked action...")
        switch action {
        case .repeatPrompt(let message, let count):
            print("   🔁 Resuming repeat for conversation \(blockedConvID) with count: \(count)")
            repeatPromptMessage = message
            repeatPrompt(count: count)

        case .templatePermutations(let permutations, let originalText):
            print("   📋 Resuming template for conversation \(blockedConvID) with \(permutations.count) permutations")
            templatePermutations = permutations
            originalTemplateText = originalText
            executeTemplatePermutations()

        case .normalQuery(let text):
            print("   💬 Resuming normal query for conversation \(blockedConvID)")
            inputText = text
            queryLLM()
        }

        // Clear the blocked action state
        blockedConversationID = nil
        blockedAction = nil
        print("   ✅ Blocked action resumed")
    }

    #if os(macOS)
    /// Wraps a long-lived NotificationCenter observer for
    /// `.ariAgentOpenedBrowser` so the chat's main modifier chain can
    /// react without adding yet another `.onReceive` link (which tipped
    /// the SwiftUI type-checker over its complexity budget). Attached via
    /// `.modifier(AgentBrowserOpenedListener(onFire:))`.
    private struct AgentBrowserOpenedListener: ViewModifier {
        let onFire: () -> Void
        @State private var observer: NSObjectProtocol?
        func body(content: Content) -> some View {
            content
                .onAppear {
                    guard observer == nil else { return }
                    observer = NotificationCenter.default.addObserver(
                        forName: .ariAgentOpenedBrowser,
                        object: nil,
                        queue: .main
                    ) { _ in
                        onFire()
                    }
                }
                .onDisappear {
                    if let observer = observer {
                        NotificationCenter.default.removeObserver(observer)
                    }
                    observer = nil
                }
        }
    }
    #endif

    /// Body text for the cloud-data privacy alert. Lives outside the
    /// view body's expression tree because long string ternaries inside
    /// SwiftUI .alert{...}message{...} chains exceed the Swift type-checker's
    /// expression-complexity budget.
    private func privacyAlertMessageBody() -> String {
        let providerToShow = !useSelectedModel && pendingIsImageRequest ? pendingCloudProvider : selectedCloudProvider
        if pendingIsImageRequest {
            return "Your image generation request will be sent to \(providerToShow.rawValue)'s servers and is subject to their Terms of Service and Privacy Policy. Generated images and prompts may be used for model training unless you've opted out through the provider's settings."
        }
        return "Your request will be sent to \(providerToShow.rawValue)'s servers and is subject to their Terms of Service and Privacy Policy. Your data may be used for model training unless you've opted out through the provider's settings."
    }

    /// Auto-reveal the Browser panel of the code-session sidebar when the
    /// agentic loop calls browser_open. Pulled out of the .onReceive closure
    /// because the inline body grew the SwiftUI view body past the
    /// type-checker's reasonable budget.
    #if os(macOS)
    private func handleAgentOpenedBrowser() {
        guard codeSessionManager.isActive,
              codeSessionManager.activeConversationID == chatModel.current?.id
        else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            sidebarVisible = true
            sidebarModel.focusBrowser()
            // Agent tools always use the primary browser tab
            if let primary = browserTabs.tabs.first(where: { $0.manager.isPrimary }) {
                browserTabs.select(primary.id)
            }
        }
    }
    #endif

    func stop() {
        print("🛑 Stop called - cleaning up state")
        // If the user typed prompts while the bot was responding, those
        // queued user-typed prompts should pick up where the cancelled
        // response left off — not get tossed. Capture them BEFORE we tear
        // down conversation state so we can re-fire them after cleanup.
        // Note: this batches multiple queued user-typed prompts into one
        // combined turn (per the existing drain logic). Templated and
        // repeat-execution flows live in chatModel.repeatExecutionTasks /
        // templateExecutionTasks — those WILL be cancelled here as before.
        let convToContinue: UUID? = chatModel.current?.id
        let pendingQueuedPrompts: [QueuedPromptItem] = {
            guard let id = convToContinue else { return [] }
            return queuedPrompts[id] ?? []
        }()

        bot.stop()
        bot.working = false  // Immediately mark as not working for UI update
        // Also stop any running code session agentic loop
        #if os(macOS)
        codeSessionManager.stopAgenticLoop()
        #endif

        // Also stop the conversation-specific bot if one exists
        if let currentConv = chatModel.current {
            if let conversationBot = conversationBots[currentConv.id] {
                print("🛑 Stopping conversation-specific bot for \(currentConv.id)")
                conversationBot.stop()
                conversationBot.working = false  // Immediately mark as not working for UI update
            }

            // Stop any running queues (template or repeat) for the current conversation
            stoppedBatchConversations.insert(currentConv.id)
            BatchCheckpointStore.shared.recordStop(conversationID: currentConv.id)

            // Cancel and clean up template tasks
            if let templateTask = chatModel.templateExecutionTasks[currentConv.id] {
                templateTask.cancel()
                chatModel.templateExecutionTasks.removeValue(forKey: currentConv.id)
                print("   ❌ Cancelled template task for conversation \(currentConv.id)")
            }

            // Cancel and clean up repeat tasks
            if let repeatTask = chatModel.repeatExecutionTasks[currentConv.id] {
                repeatTask.cancel()
                chatModel.repeatExecutionTasks.removeValue(forKey: currentConv.id)
                print("   ❌ Cancelled repeat task for conversation \(currentConv.id)")
            }

            // Clean up all queue-related state
            chatModel.templateExecutionProgress.removeValue(forKey: currentConv.id)
            chatModel.repeatExecutionProgress.removeValue(forKey: currentConv.id)
            chatModel.pausedTemplateExecutions.remove(currentConv.id)
            chatModel.pausedRepeatExecutions.remove(currentConv.id)
            conversationsLoading.remove(currentConv.id)
        }

        loading = false
        speechManager.stopSpeaking()

        // Reset TTS state
        spokenWordCount = 0
        spokenText = ""
        spokenAccumulated = ""
        isTTSSpeaking = false
        waitingForTTSToFinish = false

        // Resume conversation mode if needed
        if voiceManager.conversationMode && !bot.working {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.voiceManager.startListening()
            }
        }

        // If user-typed prompts were queued behind the bot we just stopped,
        // immediately fire them as the next turn (batched into one prompt).
        // Without this the queue would sit until the user manually sends
        // again. Short delay so the cancellation has settled and the
        // model client is ready to accept a new request.
        if let convID = convToContinue, !pendingQueuedPrompts.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                // Re-check: user may have cleared the queue while we were stopping.
                guard let stillQueued = self.queuedPrompts[convID], !stillQueued.isEmpty else { return }
                guard self.chatModel.current?.id == convID else { return }
                self.drainNextQueuedPromptIfPossible(for: convID)
            }
        }
    }

    func deleteMessage(_ message: Message) {
        guard var conversation = chatModel.current else { return }

        // Remove the message from the conversation
        conversation.messages.removeAll { $0.id == message.id }

        // Clean up any associated images or attachments
        #if os(iOS)
        cleanupMessageAttachments(message)
        #endif
        ImageEncryptionHelper.shared.cleanupMessageImages(message: message, isPrivate: conversation.isPrivate)

        // If this leaves the conversation empty, add the default message
        if conversation.messages.isEmpty {
            conversation.messages = [defaultMessage]
        }

        // Update the conversation
        chatModel.update(conversation)
    }

    private func cleanupMessageAttachments(_ message: Message) {
        // Clean up attached documents
        if let documentURLs = message.attachedDocumentURLs {
            for url in documentURLs {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private func getModelDisplayName(provider: ModelProvider, model: String) -> String {
        ChatPresentation.modelDisplayName(provider: provider, model: model)
    }

    private func switchToModel(provider: ModelProvider, model: String) {
        print("🔄 switchToModel called: \(provider) \(model)")
        print("🔄 Current conversation: \(chatModel.current?.id.uuidString ?? "nil")")
        print("🔄 Template progress: \(chatModel.templateExecutionProgress)")
        print("🔄 Repeat progress: \(chatModel.repeatExecutionProgress)")

        // Check if current conversation has an active queue
        let hasQueue = currentConversationHasQueue()
        print("🔄 currentConversationHasQueue: \(hasQueue)")

        if hasQueue {
            print("🔄 Showing queue running warning...")
            // Store the pending model switch
            pendingModelSwitchProvider = provider
            pendingModelSwitchModel = model
            showingQueueRunningWarning = true
            return
        }

        // CRITICAL: Check if switching to a different local model while another conversation is using a local model
        if provider == .local && !chatModel.conversationsUsingLocalModel.isEmpty {
            let currentLocalModel = UserDefaults.standard.string(forKey: "SelectedLocalModel") ?? "gemma-4-e2b-it-4bit"

            // Only show warning if switching to a DIFFERENT model
            if model != currentLocalModel {
                print("🔄 Local model currently in use by \(chatModel.conversationsUsingLocalModel.count) conversation(s)")
                print("🔄 Attempting to switch from \(currentLocalModel) to \(model)")

                // Store the previous model to revert if user cancels
                previousLocalModel = currentLocalModel

                // Store the pending switch
                pendingLocalModelSwitch = model

                // Show confirmation dialog
                showingLocalModelInUseWarning = true
                return
            }
        }

        print("🔄 No conflicts detected, proceeding with model switch...")

        // Perform the actual model switch
        performModelSwitch(provider: provider, model: model)
    }

    private func performModelSwitch(provider: ModelProvider, model: String) {
        // A picture model is never a text model. Should one reach here (a
        // stale list, an old setting), make it the picture conversation it
        // was meant to be instead of writing it into the text-model slot.
        if provider == .local, PictureModelGuard.isPictureModel(model) {
            if let id = PictureModelGuard.pictureModelID(for: model) {
                choosePictureConversationModel(id)
            }
            return
        }
        // Choosing a text model makes this a text conversation again.
        leavePictureConversation()
        // CRITICAL: Log if switching away from local model while conversations are using it
        // We'll allow the UI switch but protect the model from unloading
        if provider != .local && !chatModel.conversationsUsingLocalModel.isEmpty {
            print("⚠️ Switching to \(provider) while \(chatModel.conversationsUsingLocalModel.count) conversation(s) still using local model")
            print("   Local model will remain loaded until background conversations complete")
            print("   Active conversations: \(chatModel.conversationsUsingLocalModel.map { $0.uuidString })")
        }

        // First, enable cloud models if switching to a cloud provider
        if provider != .local {
            useSelectedModel = true
        } else {
            useSelectedModel = false
        }

        // Update the selected provider
        selectedCloudProvider = provider

        // Update the selected model for the provider
        switch provider {
        case .openai:
            selectedOpenAIModel = model
        case .grok:
            selectedGrokModel = model
        case .anthropic:
            selectedAnthropicModel = model
        case .claudeAgent:
            selectedClaudeAgentModel = model
        case .gemini:
            selectedGeminiModel = model
        case .ollama:
            selectedOllamaModel = model
        case .openAICompatible:
            selectedCustomEndpointModel = model
        case .drawThings:
            selectedDrawThingsModel = model
        case .comfyUI:
            selectedComfyUIModel = model
        case .localAI:
            selectedLocalAIModel = model
        case .bedrock:
            selectedBedrockModel = model
        case .appleIntelligence:
            break // No per-provider model storage; the system model is fixed
        case .local:
            // Evict old model from shared cache before loading new one
            // Critical on iPhone: holding two 4B+ models simultaneously causes OOM crash
            let previousModel = UserDefaults.standard.string(forKey: "SelectedLocalModel") ?? ""
            if model != previousModel {
                print("🔄 Switching local model from \(previousModel) to \(model) — releasing all model containers")
                // Release modelContainer on all conversation bots first so ARC drops the weights
                for (convID, convBot) in conversationBots {
                    convBot.releaseModelContainer()
                    convBot.cleanup()
                    conversationBotCancellables.removeValue(forKey: convID)
                }
                conversationBots.removeAll()
                // Release the ContentView-level bot container too
                bot.releaseModelContainer()
                // Now clear the shared cache and GPU allocator pool
                LLM.clearSharedModelCache()
            }
            UserDefaults.standard.set(model, forKey: "SelectedLocalModel")
        }

        // CRITICAL: Also update the CURRENT CONVERSATION's settings
        // This ensures the model indicator and executeQuery use the correct model immediately
        if var currentConv = chatModel.current {
            currentConv.selectedProvider = provider
            currentConv.selectedModel = model
            chatModel.update(currentConv)
            print("✅ Updated conversation settings to match model switch")
        }

        // Show a brief notification that model was switched (optional)
        print("✅ Switched to \(getModelDisplayName(provider: provider, model: model))")
    }

    func retryMessage(_ message: Message) {
        // Set the prompt text
        inputText = message.content
        // …and the negative prompt this message was generated against, so a
        // retry steers away from the same things. Older messages recorded
        // none, so the conversation's current one stands in.
        negativeInputText = NegativePromptPolicy.restored(
            messageNegative: message.negativePrompt,
            conversationNegative: chatModel.current?.negativePromptOverride
        )
        composerField = .prompt
        
        // Restore user images if present
        selectedImages.removeAll()
        #if os(iOS)
        if let userImageURLs = message.userImageURLs {
            for userImageURL in userImageURLs {
                if FileManager.default.fileExists(atPath: userImageURL.path),
                   let imageData = try? Data(contentsOf: userImageURL),
                   let image = UIImage(data: imageData) {
                    selectedImages.append(image)
                }
            }
        }
        #else
        if let userImageURLs = message.userImageURLs {
            for userImageURL in userImageURLs {
                if FileManager.default.fileExists(atPath: userImageURL.path),
                   let image = NSImage(contentsOf: userImageURL) {
                    selectedImages.append(image)
                }
            }
        }
        #endif
        
        // Restore attached documents if present
        if let documentURLs = message.attachedDocumentURLs {
            attachedDocumentURLs = []
            attachedDocumentContents = []
            
            for url in documentURLs {
                if FileManager.default.fileExists(atPath: url.path) {
                    attachedDocumentURLs.append(url)
                    if let content = try? String(contentsOf: url, encoding: .utf8) {
                        let name = url.lastPathComponent
                        attachedDocumentContents.append((name: name, content: content))
                    }
                }
            }
        }
        
        // Force image/text confirmation dialog when retrying with images
        if !selectedImages.isEmpty {
            forceImageConfirmation = true
        }

        // Route through remote dispatch if sticky session is active
        if chatModel.current?.remoteDispatchIsSticky == true,
           let targetDeviceID = chatModel.current?.remoteDispatchTargetDeviceID {
            let modelInfo = getCurrentModelInfo()
            queuePromptForRemoteDispatch(
                deviceID: targetDeviceID,
                executionType: .single,
                repeatCount: 1,
                modelProvider: modelInfo.provider.rawValue,
                modelID: modelInfo.model,
                workspacePath: chatModel.current?.remoteDispatchWorkspacePath
            )
        } else {
            queryLLM()
        }

        #if os(iOS)
        updateIdleTimerState()
        #endif
    }

    /// - Parameter startIndex: how many sends already happened, when resuming an
    ///   interrupted repeat (see BatchCheckpoint.swift).
    func repeatPrompt(count: Int, asImageGeneration: Bool = false, startingAt startIndex: Int = 0) {
        guard let message = repeatPromptMessage else { return }
        guard let targetConvID = chatModel.current?.id else { return }

        // Repeat what was actually sent, negative prompt included.
        negativeInputText = NegativePromptPolicy.restored(
            messageNegative: message.negativePrompt,
            conversationNegative: chatModel.current?.negativePromptOverride
        )

        // Repeating a template means running the whole permutation set again,
        // not sending the raw "{a,b}" text N times.
        if count > 1, PromptTemplateParser.isTemplatedPrompt(message.content) {
            guard AriSuite.shared.require(.promptTemplates) else { return }
            let template = PromptTemplateParser.extractTemplate(message.content)
            if let permutations = try? PromptTemplateParser.generatePermutations(template),
               permutations.count > 1 {
                repeatPromptMessage = nil
                if inputText == message.content { inputText = "" }
                templateConfirmation = TemplateConfirmation(
                    permutations: permutations,
                    originalText: message.content,
                    repeatCount: count,
                    tree: TemplateTree.parse(template)
                )
                return
            }
        }

        // Route through remote dispatch if sticky session is active
        if chatModel.current?.remoteDispatchIsSticky == true,
           let targetDeviceID = chatModel.current?.remoteDispatchTargetDeviceID {
            inputText = message.content
            let modelInfo = getCurrentModelInfo()
            queuePromptForRemoteDispatch(
                deviceID: targetDeviceID,
                executionType: .repeat,
                repeatCount: count,
                modelProvider: modelInfo.provider.rawValue,
                modelID: modelInfo.model,
                workspacePath: chatModel.current?.remoteDispatchWorkspacePath
            )
            repeatPromptMessage = nil
            return
        }

        let task = Task {
            // Find the target conversation by ID (don't rely on chatModel.current which may have changed)
            guard var targetConversation = await MainActor.run(body: {
                self.chatModel.conversations.first(where: { $0.id == targetConvID }) ??
                self.chatModel.privateConversations.first(where: { $0.id == targetConvID })
            }) else {
                print("⚠️ Target conversation not found for repeat execution: \(targetConvID)")
                await MainActor.run {
                    repeatPromptMessage = nil
                }
                return
            }

            print("✅ Found target conversation for repeat: \(targetConversation.id)")

            // CRITICAL: Sync current global settings to conversation BEFORE starting execution
            // This ensures the repeat uses the currently selected model, not old defaults
            await MainActor.run {
                targetConversation.selectedProvider = self.useSelectedModel ? self.selectedCloudProvider : .local

                targetConversation.selectedModel = self.modelSelections.model(for: targetConversation.selectedProvider)

                chatModel.update(targetConversation)
                print("🔄 Synced global settings to conversation BEFORE repeat execution")
                print("   - provider: \(targetConversation.selectedProvider.rawValue)")
                print("   - model: \(targetConversation.selectedModel)")
            }

            // A busy backend no longer refuses the run — each prompt waits for
            // its turn in the rotation instead.
            let providerToUse = targetConversation.selectedProvider

            // The slot is taken per prompt inside executeQuery rather than held
            // across the whole batch — that's what lets other conversations
            // interleave. Declaring the run count lets every waiting
            // conversation work out how long the cycle will take.
            await MainActor.run {
                LocalRunScheduler.shared.declareRemaining(
                    provider: providerToUse,
                    conversationID: targetConversation.id,
                    count: count
                )
            }
            defer {
                Task { @MainActor in
                    LocalRunScheduler.shared.declareRemaining(
                        provider: providerToUse,
                        conversationID: targetConversation.id,
                        count: 0
                    )
                }
            }

            // Use conversation's ISOLATED model settings (not global UI settings)
            let conversationProvider = targetConversation.selectedProvider
            let conversationModel = targetConversation.selectedModel

            print("📸 Using conversation's ISOLATED model settings for repeat execution:")
            print("   - provider: \(conversationProvider.rawValue)")
            print("   - model: \(conversationModel)")

            // The negative prompt this batch was started with, held for every
            // item. Each run used to read the composer's live field instead, so
            // opening another conversation (which loads ITS negative prompt into
            // the composer) silently dropped it for the rest of the batch.
            let batchNegativePrompt = await MainActor.run { currentNegativePrompt }
            await MainActor.run {
                isRepeating = true
                shouldStopRepeating = false
                // Clear any stale stop from a previous run, or this
                // conversation can never start a batch again.
                stoppedBatchConversations.remove(targetConversation.id)
                repeatTargetConversationID = targetConversation.id
                // Initialize progress tracking (guard check has passed, so we can show progress now)
                chatModel.repeatExecutionProgress[targetConversation.id] = (startIndex, count)
                BatchCheckpointStore.shared.begin(PendingBatch(
                    conversationID: targetConversation.id, kind: .repeatPrompt,
                    isPrivate: targetConversation.isPrivate, repeatMessage: message.content,
                    repeatAsImageGeneration: asImageGeneration, total: count, completed: startIndex,
                    negativePrompt: batchNegativePrompt
                ))
                print("🔒 Repeat progress initialized for conversation: \(targetConversation.id)")
                #if os(iOS)
                updateIdleTimerState()
                #endif
            }

            print("🎯 Repeat execution targeting conversation: \(targetConversation.id)")

            var completedCount = startIndex
            for i in 1...count {
                // Already sent before the app closed.
                if i <= startIndex { continue }
                // Check if task was cancelled (e.g., via Stop Other Conversation)
                if Task.isCancelled {
                    print("🛑 Repeat task cancelled at iteration \(i) of \(count)")
                    break
                }

                // Check if we should stop (e.g., app went to background)
                if stoppedBatchConversations.contains(targetConversation.id) {
                    print("🛑 Stopped repeating prompts at iteration \(i) of \(count)")
                    break
                }

                // Wait while paused
                while await MainActor.run(body: { chatModel.pausedRepeatExecutions.contains(targetConversation.id) }) && !stoppedBatchConversations.contains(targetConversation.id) && !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 200_000_000) // 0.2 second
                }

                // Check again if we should stop after being paused
                if stoppedBatchConversations.contains(targetConversation.id) || Task.isCancelled {
                    print("🛑 Stopped repeating prompts while/after paused at iteration \(i) of \(count)")
                    break
                }

                print("🔄 Repeating prompt \(i) of \(count)")

                // Update progress
                await MainActor.run {
                    chatModel.repeatExecutionProgress[targetConversation.id] = (i, count)
                    print("📈 Repeat progress updated: \(i)/\(count) for conversation: \(targetConversation.id)")
                }

                // Retry the message using conversation's model settings
                await MainActor.run {

                    // Restore user images if present
                    selectedImages.removeAll()
                    #if os(iOS)
                    if let userImageURLs = message.userImageURLs {
                        for userImageURL in userImageURLs {
                            if FileManager.default.fileExists(atPath: userImageURL.path),
                               let imageData = try? Data(contentsOf: userImageURL),
                               let image = UIImage(data: imageData) {
                                selectedImages.append(image)
                            }
                        }
                    }
                    #else
                    if let userImageURLs = message.userImageURLs {
                        for userImageURL in userImageURLs {
                            if FileManager.default.fileExists(atPath: userImageURL.path),
                               let image = NSImage(contentsOf: userImageURL) {
                                selectedImages.append(image)
                            }
                        }
                    }
                    #endif

                    // Restore attached documents if present
                    if let documentURLs = message.attachedDocumentURLs {
                        attachedDocumentURLs = []
                        attachedDocumentContents = []

                        for url in documentURLs {
                            if FileManager.default.fileExists(atPath: url.path) {
                                attachedDocumentURLs.append(url)
                                if let content = try? String(contentsOf: url, encoding: .utf8) {
                                    let name = url.lastPathComponent
                                    attachedDocumentContents.append((name: name, content: content))
                                }
                            }
                        }
                    }

                }

                // Same submit path as templates: wait for the run to genuinely
                // finish, however long it sits queued behind other
                // conversations, and retry a transient refusal instead of
                // silently burning an iteration.
                let ranIteration = await runBatchPrompt(
                    message.content,
                    provider: conversationProvider,
                    model: conversationModel,
                    conversationID: targetConversation.id,
                    forceImageGeneration: asImageGeneration,
                    negativePrompt: batchNegativePrompt
                )
                if !ranIteration {
                    print("⚠️ Repeat iteration \(i) of \(count) could not be started — stopping")
                    break
                }
                completedCount = i
                BatchCheckpointStore.shared.markCompleted(conversationID: targetConversation.id, completed: i)

                // Check if cancelled while waiting
                if stoppedBatchConversations.contains(targetConversation.id) || Task.isCancelled {
                    print("🛑 Stopped repeating prompts at iteration \(i) of \(count)")
                    break
                }

                // Check if we should stop immediately after waiting for the bot to finish
                if stoppedBatchConversations.contains(targetConversation.id) || Task.isCancelled {
                    print("🛑 Stopped repeating prompts after bot finished at iteration \(i) of \(count)")
                    break
                }

                // Small delay between requests
                if i < count && !stoppedBatchConversations.contains(targetConversation.id) {
                    try? await Task.sleep(nanoseconds: 500_000_000) // 0.5 second
                }
            }

            let repeatStopFlag = await MainActor.run {
                stoppedBatchConversations.contains(targetConversation.id)
                    && !interruptedBatchConversations.contains(targetConversation.id)
            }
            BatchCheckpointStore.shared.finish(
                conversationID: targetConversation.id,
                ranToEnd: completedCount >= count,
                userStopped: Task.isCancelled || repeatStopFlag
            )

            await MainActor.run {
                interruptedBatchConversations.remove(targetConversation.id)
                isRepeating = false
                repeatPromptMessage = nil
                repeatTargetConversationID = nil
                // Clear progress tracking and task
                print("🏁 Repeat queue COMPLETED for conversation: \(targetConversation.id) - clearing progress")
                chatModel.repeatExecutionProgress.removeValue(forKey: targetConversation.id)
                chatModel.repeatExecutionTasks.removeValue(forKey: targetConversation.id)
                #if os(iOS)
                updateIdleTimerState()
                #endif
            }

            print("✅ Completed repeating prompt \(count) times")
        }

        // Store the task immediately after creation so it can be cancelled if needed
        chatModel.repeatExecutionTasks[targetConvID] = task
        print("📝 Stored repeat task for conversation: \(targetConvID)")
    }

    /// - Parameter startIndex: how many of the permutations already ran, when
    ///   resuming an interrupted batch (see BatchCheckpoint.swift).
    func executeTemplatePermutations(startingAt startIndex: Int = 0) {
        guard !templatePermutations.isEmpty else { return }
        guard let targetConvID = chatModel.current?.id else { return }

        let task = Task {
            // Find the target conversation by ID (don't rely on chatModel.current which may have changed)
            guard var targetConversation = await MainActor.run(body: {
                self.chatModel.conversations.first(where: { $0.id == targetConvID }) ??
                self.chatModel.privateConversations.first(where: { $0.id == targetConvID })
            }) else {
                print("⚠️ Target conversation not found for template execution: \(targetConvID)")
                await MainActor.run {
                    templatePermutations = []
                }
                return
            }

            print("✅ Found target conversation for template: \(targetConversation.id)")

            // CRITICAL: Sync current global settings to conversation BEFORE starting execution
            // This ensures the template uses the currently selected model, not old defaults
            await MainActor.run {
                targetConversation.selectedProvider = self.useSelectedModel ? self.selectedCloudProvider : .local
            }

            // Templates queue into the rotation like anything else — each
            // permutation waits its turn rather than the batch being refused.
            let providerToUse = targetConversation.selectedProvider

            // CRITICAL: Mark provider as busy IMMEDIATELY to prevent race conditions
            // Don't wait for bot.respond() to mark it - by then another conversation might have passed the check
            await MainActor.run {
                LocalRunScheduler.shared.declareRemaining(
                    provider: providerToUse,
                    conversationID: targetConversation.id,
                    count: templatePermutations.count
                )
            }
            defer {
                Task { @MainActor in
                    LocalRunScheduler.shared.declareRemaining(
                        provider: providerToUse,
                        conversationID: targetConversation.id,
                        count: 0
                    )
                }
            }

            await MainActor.run {

                targetConversation.selectedModel = self.modelSelections.model(for: targetConversation.selectedProvider)

                chatModel.update(targetConversation)
                print("🔄 Synced global settings to conversation BEFORE template execution")
                print("   - provider: \(targetConversation.selectedProvider.rawValue)")
                print("   - model: \(targetConversation.selectedModel)")
            }

            // Use conversation's ISOLATED model settings (not global UI settings)
            let conversationProvider = targetConversation.selectedProvider
            let conversationModel = targetConversation.selectedModel

            print("📸 Using conversation's ISOLATED model settings for template execution:")
            print("   - provider: \(conversationProvider.rawValue)")
            print("   - model: \(conversationModel)")

            // The negative prompt this batch was started with, held for every
            // item. Each run used to read the composer's live field instead, so
            // opening another conversation (which loads ITS negative prompt into
            // the composer) silently dropped it for the rest of the batch.
            let batchNegativePrompt = await MainActor.run { currentNegativePrompt }
            await MainActor.run {
                isExecutingTemplate = true
                shouldStopTemplate = false
                // Clear any stale stop from a previous run, or this
                // conversation can never start a batch again.
                stoppedBatchConversations.remove(targetConversation.id)
                templateTargetConversationID = targetConversation.id
                // Initialize progress tracking (guard check has passed, so we can show progress now)
                chatModel.templateExecutionProgress[targetConversation.id] = (startIndex, templatePermutations.count)
                templateRunStartedAt[targetConversation.id] = Date()
                // Checkpoint, so the run can be picked up if the app closes.
                BatchCheckpointStore.shared.begin(PendingBatch(
                    conversationID: targetConversation.id, kind: .templateList,
                    isPrivate: targetConversation.isPrivate, prompts: templatePermutations,
                    total: templatePermutations.count, completed: startIndex,
                    negativePrompt: batchNegativePrompt, originalText: originalTemplateText
                ))
                print("🔒 Template progress initialized for conversation: \(targetConversation.id)")
                #if os(iOS)
                updateIdleTimerState()
                #endif
            }

            print("🎯 Template execution targeting conversation: \(targetConversation.id)")

            let totalItems = templatePermutations.count
            var completedCount = startIndex

            for (index, permutation) in templatePermutations.enumerated() {
                // Already ran before the app closed.
                if index < startIndex { continue }

                // Check if task was cancelled (e.g., via Stop Other Conversation)
                if Task.isCancelled {
                    print("🛑 Template task cancelled at permutation \(index + 1) of \(templatePermutations.count)")
                    break
                }

                // Check if we should stop (must check on MainActor since shouldStopTemplate is @State)
                let shouldStop = await MainActor.run { stoppedBatchConversations.contains(targetConversation.id) }
                if shouldStop {
                    print("🛑 Stopped template execution at permutation \(index + 1) of \(templatePermutations.count)")
                    break
                }

                // Wait while paused
                while await MainActor.run(body: { chatModel.pausedTemplateExecutions.contains(targetConversation.id) && !stoppedBatchConversations.contains(targetConversation.id) }) {
                    try? await Task.sleep(nanoseconds: 200_000_000) // 0.2 second
                }

                // Check again if we should stop after being paused (must check on MainActor)
                let shouldStopAfterPause = await MainActor.run { stoppedBatchConversations.contains(targetConversation.id) }
                if shouldStopAfterPause {
                    print("🛑 Stopped template execution while paused at permutation \(index + 1) of \(templatePermutations.count)")
                    break
                }

                print("🔄 Executing template permutation \(index + 1) of \(templatePermutations.count): \(permutation)")

                // Update progress
                await MainActor.run {
                    chatModel.templateExecutionProgress[targetConversation.id] = (index + 1, templatePermutations.count)
                    print("📈 Template progress updated: \(index + 1)/\(templatePermutations.count) for conversation: \(targetConversation.id)")
                }

                // Execute this permutation and wait for it to actually finish,
                // however long it spends queued behind other conversations.
                        convoStoreLog.notice("BATCH-SUBMIT conv=\(targetConversation.id.uuidString.prefix(8), privacy: .public) item=\(index + 1, privacy: .public)")
                print("📤 Submitting permutation \(index + 1) with conversation's model settings")
                let ranPermutation = await runBatchPrompt(
                    permutation,
                    provider: conversationProvider,
                    model: conversationModel,
                    conversationID: targetConversation.id,
                    negativePrompt: batchNegativePrompt
                )
                if ranPermutation {
                    print("✅ Conversation finished processing permutation \(index + 1)")
                } else {
                    print("⚠️ Permutation \(index + 1) was refused before starting")
                }
                completedCount = index + 1
                BatchCheckpointStore.shared.markCompleted(conversationID: targetConversation.id, completed: completedCount)


                // Small delay between requests (check stop flag on MainActor)
                let shouldStopBeforeDelay = await MainActor.run { stoppedBatchConversations.contains(targetConversation.id) }
                if index < templatePermutations.count - 1 && !shouldStopBeforeDelay {
                    try? await Task.sleep(nanoseconds: 500_000_000) // 0.5 second
                }
            }

            // Decide the checkpoint's fate BEFORE the stop flag is cleared below:
            // finished or deliberately stopped ends the batch; anything else
            // (app closed or backgrounded, a prompt refused) leaves it to resume.
            let listStopFlag = await MainActor.run {
                stoppedBatchConversations.contains(targetConversation.id)
                    && !interruptedBatchConversations.contains(targetConversation.id)
            }
            BatchCheckpointStore.shared.finish(
                conversationID: targetConversation.id,
                ranToEnd: completedCount >= totalItems,
                userStopped: Task.isCancelled || listStopFlag
            )

            await MainActor.run {
                // Only clear shared state if it still belongs to this run —
                // another conversation may have started a batch in the meantime.
                stoppedBatchConversations.remove(targetConversation.id)
                interruptedBatchConversations.remove(targetConversation.id)
                if templateTargetConversationID == targetConversation.id {
                    isExecutingTemplate = false
                    templatePermutations = []
                    originalTemplateText = ""
                    templateTargetConversationID = nil
                }
                // Clear progress tracking and task
                print("🏁 Template queue COMPLETED for conversation: \(targetConversation.id) - clearing progress")
                chatModel.templateExecutionProgress.removeValue(forKey: targetConversation.id)
                chatModel.templateExecutionTasks.removeValue(forKey: targetConversation.id)
                #if os(iOS)
                updateIdleTimerState()
                #endif
            }

            print("✅ Completed executing template permutations")
        }

        // Store the task immediately after creation so it can be cancelled if needed
        chatModel.templateExecutionTasks[targetConvID] = task
        print("📝 Stored template task for conversation: \(targetConvID)")
    }

    /// - Parameter startIndex: how many permutations already ran, when resuming.
    func executeTemplatePermutationsLazy(template: String, startingAt startIndex: Int = 0) {
        guard let targetConvID = chatModel.current?.id else { return }

        let task = Task {
            // Find the target conversation by ID (don't rely on chatModel.current which may have changed)
            guard var targetConversation = await MainActor.run(body: {
                self.chatModel.conversations.first(where: { $0.id == targetConvID }) ??
                self.chatModel.privateConversations.first(where: { $0.id == targetConvID })
            }) else {
                print("⚠️ Target conversation not found for lazy template execution: \(targetConvID)")
                return
            }

            print("✅ Found target conversation for lazy template: \(targetConversation.id)")

            // CRITICAL: Sync current global settings to conversation BEFORE starting execution
            await MainActor.run {
                targetConversation.selectedProvider = self.useSelectedModel ? self.selectedCloudProvider : .local
            }

            let providerToUse = targetConversation.selectedProvider

            // Lazy templates don't know their total up front, but they must
            // still be visible as pending work — otherwise a conversation that
            // just finished a run sees nobody else waiting and takes the slot
            // straight back, and this batch never gets its turn.
            await MainActor.run {
                LocalRunScheduler.shared.declarePending(
                    provider: providerToUse,
                    conversationID: targetConversation.id,
                    active: true
                )
            }
            defer {
                Task { @MainActor in
                    LocalRunScheduler.shared.declarePending(
                        provider: providerToUse,
                        conversationID: targetConversation.id,
                        active: false
                    )
                }
            }

            await MainActor.run {

                targetConversation.selectedModel = self.modelSelections.model(for: targetConversation.selectedProvider)

                chatModel.update(targetConversation)
                print("🔄 Synced global settings to conversation BEFORE lazy template execution")
                print("   - provider: \(targetConversation.selectedProvider.rawValue)")
                print("   - model: \(targetConversation.selectedModel)")
            }

            // Use conversation's ISOLATED model settings
            let conversationProvider = targetConversation.selectedProvider
            let conversationModel = targetConversation.selectedModel

            print("📸 Using conversation's ISOLATED model settings for lazy template execution:")
            print("   - provider: \(conversationProvider.rawValue)")
            print("   - model: \(conversationModel)")

            // Create lazy sequence
            let sequence = PromptTemplateParser.permutationSequence(template)

            // The negative prompt this batch was started with, held for every
            // item. Each run used to read the composer's live field instead, so
            // opening another conversation (which loads ITS negative prompt into
            // the composer) silently dropped it for the rest of the batch.
            let batchNegativePrompt = await MainActor.run { currentNegativePrompt }
            await MainActor.run {
                isExecutingTemplate = true
                shouldStopTemplate = false
                // Clear any stale stop from a previous run, or this
                // conversation can never start a batch again.
                stoppedBatchConversations.remove(targetConversation.id)
                templateTargetConversationID = targetConversation.id
                // Initialize with unknown total (0 means unknown/lazy mode)
                chatModel.templateExecutionProgress[targetConversation.id] = (startIndex, 0)
                templateRunStartedAt[targetConversation.id] = Date()
                BatchCheckpointStore.shared.begin(PendingBatch(
                    conversationID: targetConversation.id, kind: .templateLazy,
                    isPrivate: targetConversation.isPrivate, template: template,
                    total: 0, completed: startIndex,
                    negativePrompt: batchNegativePrompt, originalText: originalTemplateText
                ))
                print("🔒 Lazy template progress initialized for conversation: \(targetConversation.id)")
                #if os(iOS)
                updateIdleTimerState()
                #endif
            }

            print("🎯 Lazy template execution targeting conversation: \(targetConversation.id)")

            var index = 0
            var stoppedEarly = false
            for permutation in sequence {
                index += 1
                // Already ran before the app closed.
                if index <= startIndex { continue }

                // Check if task was cancelled (e.g., via Stop Other Conversation)
                if Task.isCancelled {
                    print("🛑 Lazy template task cancelled at permutation \(index)")
                    stoppedEarly = true
                    break
                }

                // Check if we should stop (must check on MainActor since shouldStopTemplate is @State)
                let shouldStop = await MainActor.run { stoppedBatchConversations.contains(targetConversation.id) }
                if shouldStop {
                    print("🛑 Stopped lazy template execution at permutation \(index)")
                    stoppedEarly = true
                    break
                }

                // Wait while paused
                while await MainActor.run(body: { chatModel.pausedTemplateExecutions.contains(targetConversation.id) && !stoppedBatchConversations.contains(targetConversation.id) }) {
                    try? await Task.sleep(nanoseconds: 200_000_000) // 0.2 second
                }

                // Check again if we should stop after being paused (must check on MainActor)
                let shouldStopAfterPause = await MainActor.run { stoppedBatchConversations.contains(targetConversation.id) }
                if shouldStopAfterPause {
                    print("🛑 Stopped lazy template execution while paused at permutation \(index)")
                    stoppedEarly = true
                    break
                }

                print("🔄 Executing lazy template permutation \(index): \(permutation.prefix(50))...")

                // Update progress (total=0 signals unknown count)
                await MainActor.run {
                    chatModel.templateExecutionProgress[targetConversation.id] = (index, 0)
                    print("📈 Lazy template progress updated: \(index)/∞ for conversation: \(targetConversation.id)")
                }

                // Execute this permutation and wait for it to actually finish.
                // A run can sit queued behind other conversations for minutes;
                // the loop is told when it ends rather than polling for it.
                print("📤 Submitting lazy permutation \(index)")
                let ranPermutation = await runBatchPrompt(
                    permutation,
                    provider: conversationProvider,
                    model: conversationModel,
                    conversationID: targetConversation.id,
                    negativePrompt: batchNegativePrompt
                )

                if ranPermutation {
                    print("✅ Conversation finished processing lazy permutation \(index)")
                    BatchCheckpointStore.shared.markCompleted(conversationID: targetConversation.id, completed: index)
                } else {
                    // Refused before starting — stop rather than spinning through
                    // permutations that produce no output.
                    print("⚠️ Lazy permutation \(index) was refused — stopping the template run")
                    await MainActor.run {
                        let notice = Message(
                            content: String(localized: "⚠️ Template stopped: a prompt couldn't be started."),
                            isCurrentUser: false
                        )
                        if var conversation = self.chatModel.conversations.first(where: { $0.id == targetConversation.id })
                            ?? self.chatModel.privateConversations.first(where: { $0.id == targetConversation.id }) {
                            conversation.messages.append(notice)
                            self.chatModel.update(conversation)
                        }
                    }
                    stoppedEarly = true
                    break
                }

                // Small delay between requests (check stop flag on MainActor)
                let shouldStopBeforeDelay = await MainActor.run { stoppedBatchConversations.contains(targetConversation.id) }
                if !shouldStopBeforeDelay {
                    try? await Task.sleep(nanoseconds: 500_000_000) // 0.5 second
                }
            }

            // Decide the checkpoint's fate BEFORE the stop flag is cleared below:
            // finished or deliberately stopped ends the batch; anything else
            // (app closed or backgrounded, a prompt refused) leaves it to resume.
            let listStopFlag = await MainActor.run {
                stoppedBatchConversations.contains(targetConversation.id)
                    && !interruptedBatchConversations.contains(targetConversation.id)
            }
            BatchCheckpointStore.shared.finish(
                conversationID: targetConversation.id,
                ranToEnd: !stoppedEarly,
                userStopped: Task.isCancelled || listStopFlag
            )

            await MainActor.run {
                // Only clear shared state if it still belongs to this run —
                // another conversation may have started a batch in the meantime.
                stoppedBatchConversations.remove(targetConversation.id)
                interruptedBatchConversations.remove(targetConversation.id)
                if templateTargetConversationID == targetConversation.id {
                    isExecutingTemplate = false
                    templatePermutations = []
                    originalTemplateText = ""
                    templateTargetConversationID = nil
                }
                print("🏁 Lazy template queue COMPLETED for conversation: \(targetConversation.id) - processed \(index) permutations")
                chatModel.templateExecutionProgress.removeValue(forKey: targetConversation.id)
                chatModel.templateExecutionTasks.removeValue(forKey: targetConversation.id)
                #if os(iOS)
                updateIdleTimerState()
                #endif
            }

            print("✅ Completed executing lazy template permutations (\(index) total)")
        }

        // Store the task immediately after creation so it can be cancelled if needed
        chatModel.templateExecutionTasks[targetConvID] = task
        print("📝 Stored lazy template task for conversation: \(targetConvID)")
    }

    // MARK: - Retrying failed and cancelled prompts (PromptRetry.swift)

    /// Named in the dialog, because the selected model is what these will run on.
    private var promptRetryModelName: String {
        if let conversation = chatModel.current, conversation.makesPictures,
           let pictureModel = conversation.picturesOnlyModelID {
            return PictureConversationRouter.displayName(for: pictureModel)
        }
        let info = getCurrentModelInfo()
        return getModelDisplayName(provider: info.provider, model: info.model)
    }

    private func preparePromptRetry() {
        guard let conversation = chatModel.current else { return }
        // A conversation holds one local batch at a time. Anything else that is
        // running can carry on: the retries wait their turn behind it.
        if chatModel.templateExecutionProgress[conversation.id] != nil
            || chatModel.repeatExecutionProgress[conversation.id] != nil
            || chatModel.retryQueueConversations.contains(conversation.id) {
            promptRetryNotice = .queueRunning
            return
        }
        var stopped = BatchCheckpointStore.shared.stoppedBatches(conversationID: conversation.id)
        if let interruptedBatch, interruptedBatch.conversationID == conversation.id {
            stopped.append(interruptedBatch)
        }
        let plan = PromptRetry.plan(
            messages: conversation.messages,
            stoppedBatches: stopped,
            dispatchPrompts: dispatchProcessor.queueItems.filter { $0.conversationID == conversation.id },
            isAwaitingReply: conversationsLoading.contains(conversation.id)
        )
        guard !plan.items.isEmpty else {
            promptRetryNotice = .nothingToRetry
            return
        }
        promptRetryPlan = plan
        showingPromptRetryDialog = true
    }

    private func startPromptRetry(_ selection: PromptRetry.Selection) {
        defer { promptRetryPlan = nil }
        guard let conversation = chatModel.current, let plan = promptRetryPlan else { return }
        var items = plan.items(for: selection)
        guard !items.isEmpty else { return }

        let hasInterruptedBatch = interruptedBatch?.conversationID == conversation.id
        BatchCheckpointStore.shared.settleForRetry(
            conversationID: conversation.id, selection: selection, hasInterruptedBatch: hasInterruptedBatch
        )
        if hasInterruptedBatch { interruptedBatch = nil }
        dispatchProcessor.forgetFinishedPrompts(items.compactMap(\.dispatchPromptID))

        // A stopped prompt doesn't say what it was making. Read it the way a
        // send would, against the model it is about to run on.
        let info = getCurrentModelInfo()
        var selected = conversation
        selected.selectedProvider = info.provider
        selected.selectedModel = info.model
        for index in items.indices where items[index].outcome == .cancelled && !items[index].forceImage {
            items[index].forceImage = isImageGenerationRequest(items[index].prompt, conversation: selected)
        }

        if conversation.makesPictures,
           case .remote(let deviceID, let modelID) = PictureConversationRouter.route(for: conversation, hasAttachments: false) {
            enqueuePromptRetryForDispatch(
                items, conversation: conversation, deviceID: deviceID,
                provider: conversation.selectedProvider.rawValue, model: conversation.selectedModel,
                pictureModelID: modelID
            )
        } else if conversation.remoteDispatchIsSticky,
                  let deviceID = conversation.remoteDispatchTargetDeviceID {
            enqueuePromptRetryForDispatch(
                items, conversation: conversation, deviceID: deviceID,
                provider: info.provider.rawValue, model: info.model, pictureModelID: nil
            )
        } else {
            runPromptRetryQueue(items, conversationID: conversation.id)
        }
    }

    /// The queue itself: one prompt at a time on the selected model, waiting its
    /// turn with other conversations, with the same pause, stop and resume as a
    /// repeat. It has its own loop and list rather than sharing a template's
    /// `templatePermutations`, which is one slot across the whole view.
    private func runPromptRetryQueue(_ items: [PromptRetry.Item], conversationID: UUID, startingAt startIndex: Int = 0) {
        guard !items.isEmpty else { return }

        let task = Task {
            let setup: (provider: ModelProvider, model: String, isPrivate: Bool)? = await MainActor.run {
                guard var conversation = chatModel.conversations.first(where: { $0.id == conversationID })
                    ?? chatModel.privateConversations.first(where: { $0.id == conversationID }) else { return nil }
                conversation.selectedProvider = useSelectedModel ? selectedCloudProvider : .local
                conversation.selectedModel = modelSelections.model(for: conversation.selectedProvider)
                chatModel.update(conversation)

                stoppedBatchConversations.remove(conversationID)
                chatModel.retryQueueConversations.insert(conversationID)
                chatModel.repeatExecutionProgress[conversationID] = (startIndex, items.count)
                LocalRunScheduler.shared.declareRemaining(
                    provider: conversation.selectedProvider, conversationID: conversationID, count: items.count - startIndex
                )
                BatchCheckpointStore.shared.begin(PendingBatch(
                    conversationID: conversationID, kind: .promptRetry,
                    isPrivate: conversation.isPrivate, total: items.count, completed: startIndex,
                    retryItems: items
                ))
                #if os(iOS)
                updateIdleTimerState()
                #endif
                return (conversation.selectedProvider, conversation.selectedModel, conversation.isPrivate)
            }
            guard let setup else { return }

            var completed = startIndex
            for (index, item) in items.enumerated() where index >= startIndex {
                if Task.isCancelled { break }
                while await MainActor.run(body: {
                    chatModel.pausedRepeatExecutions.contains(conversationID) && !stoppedBatchConversations.contains(conversationID)
                }) {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
                let stopped = await MainActor.run { stoppedBatchConversations.contains(conversationID) }
                if stopped || Task.isCancelled { break }

                let attachments: PromptRetry.Attachments? = await MainActor.run {
                    chatModel.repeatExecutionProgress[conversationID] = (index + 1, items.count)
                    guard let conversation = chatModel.conversations.first(where: { $0.id == conversationID })
                        ?? chatModel.privateConversations.first(where: { $0.id == conversationID }) else { return nil }
                    let attachments = PromptRetry.attachments(of: item, in: conversation)
                    // A run picks up whatever is in the composer unless told
                    // otherwise, so this prompt's attachments are all it may see.
                    selectedImages.removeAll()
                    attachedDocumentURLs = []
                    attachedDocumentContents = attachments?.documents ?? []
                    return attachments
                }
                // Leave it where it is, error and all, and carry on with the rest.
                guard let attachments else {
                    print("⚠️ Retry \(index + 1) of \(items.count) skipped: its attachments are no longer available")
                    completed = index + 1
                    BatchCheckpointStore.shared.markCompleted(conversationID: conversationID, completed: completed)
                    continue
                }

                let ran = await runBatchPrompt(
                    item.prompt,
                    provider: setup.provider,
                    model: setup.model,
                    conversationID: conversationID,
                    forceImageGeneration: item.forceImage,
                    negativePrompt: item.negativePrompt,
                    imageData: attachments.images.isEmpty ? nil : attachments.images
                )
                // Refused before it started: the old messages are still the only
                // record of this prompt, and the checkpoint keeps the rest.
                if !ran { break }

                await MainActor.run {
                    attachedDocumentContents = []
                    let removed = chatModel.removeMessages(replacedBy: item, fromConversationID: conversationID)
                    // The new run saved its own copies of anything attached.
                    for message in removed {
                        ImageEncryptionHelper.shared.cleanupMessageImages(message: message, isPrivate: setup.isPrivate)
                    }
                }
                completed = index + 1
                BatchCheckpointStore.shared.markCompleted(conversationID: conversationID, completed: completed)

                let stoppedAfterRun = await MainActor.run { stoppedBatchConversations.contains(conversationID) }
                if !stoppedAfterRun, index < items.count - 1 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }

            let userStopped = await MainActor.run {
                stoppedBatchConversations.contains(conversationID)
                    && !interruptedBatchConversations.contains(conversationID)
            }
            BatchCheckpointStore.shared.finish(
                conversationID: conversationID,
                ranToEnd: completed >= items.count,
                userStopped: Task.isCancelled || userStopped
            )
            await MainActor.run {
                LocalRunScheduler.shared.declareRemaining(provider: setup.provider, conversationID: conversationID, count: 0)
                stoppedBatchConversations.remove(conversationID)
                interruptedBatchConversations.remove(conversationID)
                chatModel.retryQueueConversations.remove(conversationID)
                chatModel.repeatExecutionProgress.removeValue(forKey: conversationID)
                chatModel.repeatExecutionTasks.removeValue(forKey: conversationID)
                refreshInterruptedBatch()
                #if os(iOS)
                updateIdleTimerState()
                #endif
            }
        }
        chatModel.repeatExecutionTasks[conversationID] = task
    }

    /// In a remote session the executing device works the batch, so a retry is
    /// queued there. Its queue file is the record from here on, so the old
    /// messages go now. Their prompts and results come back tagged to the new
    /// prompts, like any dispatched batch.
    private func enqueuePromptRetryForDispatch(
        _ items: [PromptRetry.Item],
        conversation: Conversation,
        deviceID: String?,
        provider: String,
        model: String,
        pictureModelID: String?
    ) {
        let batch = PromptRetry.dispatchBatch(
            items, conversation: conversation, deviceID: deviceID,
            provider: provider, model: model, pictureModelID: pictureModelID
        )
        batch.prompts.forEach(dispatchProcessor.enqueue)
        for item in batch.sent {
            chatModel.removeMessages(replacedBy: item, fromConversationID: conversation.id)
        }
        if !batch.sent.isEmpty { conversationsAwaitingDispatch.insert(conversation.id) }
    }

    // MARK: - Remote Dispatch

    func queuePromptForRemoteDispatch(
        deviceID: String?,
        executionType: QueuedPrompt.ExecutionType,
        repeatCount: Int,
        modelProvider: String,
        modelID: String,
        disableTemplate: Bool = false,
        videoSettings: QueuedPrompt.VideoSettings? = nil,
        imageSettings: QueuedPrompt.ImageSettings? = nil,
        drawThingsSettings: QueuedPrompt.DrawThingsSettings? = nil,
        workspacePath: String? = nil,
        pictureModelID: String? = nil
    ) {
        guard AriSuite.shared.require(.remoteDispatch) else { return }
        guard !inputText.isEmpty else { return }
        guard let conversationID = chatModel.current?.id else { return }
        let isPrivateConversation = chatModel.current?.isPrivate ?? false

        // Compress selected images for remote transmission (if any)
        var compressedImages: [Data]? = nil
        #if os(iOS)
        if !selectedImages.isEmpty {
            let compressed = selectedImages.compactMap { $0.compressedForAPI() }
            if !compressed.isEmpty {
                compressedImages = compressed
                print("📤 Compressed \(compressed.count) images for remote dispatch")
            }
            selectedImages.removeAll()
        }
        #else
        if !selectedImages.isEmpty {
            let compressed = selectedImages.compactMap { $0.compressedForAPI() }
            if !compressed.isEmpty {
                compressedImages = compressed
                print("📤 Compressed \(compressed.count) images for remote dispatch")
            }
            selectedImages.removeAll()
        }
        #endif

        // Detect templates and expand permutations (unless user disabled template detection)
        let plan = ChatSendPolicy.remoteDispatchPrompts(
            for: inputText, disableTemplate: disableTemplate,
            executionType: executionType, repeatCount: repeatCount
        )
        let isTemplate = plan.isTemplate
        let prompts = plan.prompts

        // Queue prompts — use batch grouping if more than one
        let batchID = prompts.count > 1 ? UUID() : nil
        let batchTotal = prompts.count > 1 ? prompts.count : nil

        // Record the TEMPLATE itself in the conversation before its expansions.
        //
        // A template is expanded here into N independent prompts and only the
        // expansions were ever written to history — so the log showed a pile of
        // permutations with nothing that produced them, and the template could
        // not be re-run from the conversation. Post the source first, the way
        // the user typed it, so the run has a visible parent and something to
        // retry from.
        if isTemplate, prompts.count > 1 {
            var templateMessage = Message(content: inputText, isCurrentUser: true)
            templateMessage.timestamp = Date()
            templateMessage.negativePrompt = currentNegativePrompt
            if let conv = chatModel.current {
                // Written through `appendMessage`, which finds the conversation
                // in whichever array actually holds it. Choosing the array from
                // `conv.isPrivate` meant a private conversation still sitting in
                // `conversations` — the placement bug — silently dropped this
                // message, which is exactly the case here: the batch that lost
                // its template was a private one.
                let stored = chatModel.appendMessage(templateMessage, toConversationID: conv.id)
                DispatchDiagnosticLog.log("template recorded=\(stored) conv=\(conv.id.uuidString.prefix(8)) expansions=\(prompts.count)")
            } else {
                DispatchDiagnosticLog.log("template NOT recorded: no current conversation")
            }
        }

        for (index, promptText) in prompts.enumerated() {
            var qp = QueuedPrompt(prompt: promptText)
            qp.targetDeviceID = deviceID
            qp.executionType = .single  // Each queued item is a single execution
            qp.repeatCount = 1
            qp.conversationID = conversationID
            qp.isPrivateConversation = isPrivateConversation
            qp.selectedProvider = modelProvider
            qp.selectedModel = modelID
            qp.batchID = batchID
            qp.batchIndex = prompts.count > 1 ? index + 1 : nil
            qp.batchTotal = batchTotal
            qp.imageData = compressedImages  // Attach images to each prompt in batch
            qp.videoSettings = videoSettings  // Attach video settings for video-capable models
            qp.imageSettings = imageSettings  // Attach image settings (size, quality)
            qp.drawThingsSettings = drawThingsSettings  // Attach Draw Things settings (steps, guidance, etc.)
            qp.pictureModelID = pictureModelID  // A picture model on the target device
            // The negative prompt travels with the prompt, so the executing
            // device steers away from the same things this one would have.
            // It rides in the Draw Things settings, which is the field the
            // wire format already has for it; the executor applies it to
            // whichever engine makes the picture.
            if let negative = currentNegativePrompt {
                var dtSettings = qp.drawThingsSettings ?? QueuedPrompt.DrawThingsSettings()
                dtSettings.negativePrompt = negative
                qp.drawThingsSettings = dtSettings
            }

            // Attach code session state for remote macOS execution
            if let conv = chatModel.current {
                // If a workspace path was selected from the remote device's project list, use it
                if let wp = workspacePath {
                    qp.codeSessionIsActive = true
                    qp.codeSessionWorkspacePaths = [wp]
                } else {
                    qp.codeSessionIsActive = conv.codeSessionIsActive
                    if conv.codeSessionIsActive && !conv.codeSessionWorkspacePaths.isEmpty {
                        qp.codeSessionWorkspacePaths = conv.codeSessionWorkspacePaths
                    }
                }
            }

            dispatchProcessor.enqueue(qp)
        }

        // Save device selection and enable sticky mode for this conversation
        chatModel.current?.lastSelectedDeviceID = deviceID
        chatModel.current?.remoteDispatchIsSticky = true
        chatModel.current?.remoteDispatchTargetDeviceID = deviceID
        chatModel.current?.remoteDispatchWorkspacePath = workspacePath
        // Sync current back into conversations array so save() picks up sticky fields
        if let current = chatModel.current,
           let idx = chatModel.conversations.firstIndex(where: { $0.id == current.id }) {
            chatModel.conversations[idx] = current
        }
        chatModel.save()

        // Start remote code session monitoring if workspace path is set
        if let convID = chatModel.current?.id, workspacePath != nil {
            remoteCodeSessionMonitor.startMonitoring(conversationID: convID)
        }

        // Append user message locally so it shows immediately in the conversation
        // (don't wait for the round-trip through the remote device)
        if prompts.count == 1, var conv = chatModel.current {
            var userMessage = Message(content: prompts[0], isCurrentUser: true)
            userMessage.negativePrompt = currentNegativePrompt
            // Save attached images locally if any
            #if os(iOS)
            if let images = compressedImages, !images.isEmpty {
                let uiImages = images.compactMap { UIImage(data: $0) }
                if !uiImages.isEmpty {
                    Task {
                        let filenames = await saveUserImages(uiImages)
                        if !filenames.isEmpty {
                            // Update the message we already appended
                            if let lastIdx = chatModel.current?.messages.indices.last,
                               chatModel.current?.messages[lastIdx].isCurrentUser == true {
                                chatModel.current?.messages[lastIdx].userImageFilenames = filenames
                                chatModel.save()
                            }
                        }
                    }
                }
            }
            #endif
            conv.messages.append(userMessage)
            chatModel.update(conv)
            chatModel.current = conv
            chatModel.objectWillChange.send()
            scrollID = UUID()
        } else if prompts.count > 1, var conv = chatModel.current {
            // For batch/template, show a summary message
            var batchMsg = Message(content: prompts[0], isCurrentUser: true)
            batchMsg.negativePrompt = currentNegativePrompt
            conv.messages.append(batchMsg)
            chatModel.update(conv)
            chatModel.current = conv
            chatModel.objectWillChange.send()
            scrollID = UUID()
        }

        // Spinner only — NOT `conversationsLoading`. See
        // `conversationsAwaitingDispatch`: this prompt may well run on another
        // device, and marking the conversation as locally in-flight would block
        // every later batch here for good.
        if let convID = chatModel.current?.id {
            conversationsAwaitingDispatch.insert(convID)
        }

        // Clear input and draft so it doesn't persist across app relaunch.
        // Goes through `update` so the private list is covered too — writing
        // only `chatModel.conversations` left a private conversation's stored
        // draft in place, and it came straight back on the next switch.
        inputText = ""
        if var conv = chatModel.current {
            conv.draftPrompt = nil
            // The negative prompt is sticky — it is not a draft, so it stays in
            // the field — but the conversation records what it now holds.
            conv.negativePromptOverride = currentNegativePrompt
            chatModel.update(conv)
        }
        print("📤 Queued \(prompts.count) prompt(s) for remote dispatch to device: \(deviceID ?? "any") using \(modelProvider)/\(modelID), images: \(compressedImages?.count ?? 0)")
    }

    // MARK: - Prompt queue helpers

    /// Returns whether the currently-viewed conversation has an active response in flight.
    private func isCurrentConversationProcessing() -> Bool {
        guard let convID = chatModel.current?.id else { return false }
        let isGloballyProcessing = loading && responseTargetConversationID == convID
        let isBotWorking = conversationBots[convID]?.working ?? false
        return isGloballyProcessing || isBotWorking
    }

    /// Append a prompt to the per-conversation queue.
    private func enqueuePrompt(_ text: String, for conversationID: UUID) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let item = QueuedPromptItem(id: UUID(), text: text)
        var queue = queuedPrompts[conversationID] ?? []
        queue.append(item)
        queuedPrompts[conversationID] = queue
        print("📝 Enqueued prompt for conversation \(conversationID): \(text.prefix(40))")
    }

    /// Remove a queued prompt (cross button).
    private func removeQueuedPrompt(_ itemID: UUID, for conversationID: UUID) {
        guard var queue = queuedPrompts[conversationID] else { return }
        queue.removeAll { $0.id == itemID }
        if queue.isEmpty {
            queuedPrompts.removeValue(forKey: conversationID)
        } else {
            queuedPrompts[conversationID] = queue
        }
    }

    /// Move a queued prompt back into the input field for editing (pencil button).
    private func editQueuedPrompt(_ itemID: UUID, for conversationID: UUID) {
        guard let item = queuedPrompts[conversationID]?.first(where: { $0.id == itemID }) else { return }
        inputText = item.text
        removeQueuedPrompt(itemID, for: conversationID)
        inputFocused = true
    }

    /// Drain user-typed queued prompts and send them as ONE combined turn.
    /// Only fires when the user is still viewing the same conversation.
    ///
    /// Batching applies ONLY to this queue (user-typed text submitted while
    /// the bot was responding). Templated and repeat-execution flows use
    /// chatModel.repeatExecutionProgress / templateExecutionProgress, which
    /// are entirely separate task-based systems we don't touch here — so
    /// "batch all" can't accidentally collapse a user's intentional sequence
    /// of templated runs.
    private func drainNextQueuedPromptIfPossible(for conversationID: UUID) {
        guard chatModel.current?.id == conversationID else { return }
        guard let queue = queuedPrompts[conversationID], !queue.isEmpty else { return }
        // Don't clobber something the user is actively typing.
        guard inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        // Combine every queued item into a single prompt. Two newlines per
        // item read as separate paragraphs without a heavy divider. Drop
        // empties just in case.
        let combined = queue
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        guard !combined.isEmpty else {
            queuedPrompts.removeValue(forKey: conversationID)
            return
        }

        queuedPrompts.removeValue(forKey: conversationID)
        inputText = combined
        print("▶️ Draining \(queue.count) queued prompt\(queue.count == 1 ? "" : "s") for conversation \(conversationID) as one turn")
        queryLLM()
    }

    func queryLLM() {
        print("🟢 queryLLM() called - inputText: \(inputText.prefix(50)), current conversation: \(chatModel.current?.id.uuidString ?? "nil")")
        print("🟢 conversationsLoading: \(conversationsLoading.map { $0.uuidString })")

        guard chatModel.current != nil else { return }

        // A picture conversation whose model is on another device: the prompt
        // goes there as it was typed (dispatch expands nothing for it).
        if let conv = chatModel.current, conv.makesPictures,
           case .remote = PictureConversationRouter.route(for: conv, hasAttachments: !selectedImages.isEmpty) {
            sendInPictureConversation(conv)
            return
        }

        // Free tier: a saved cloud or server provider falls back to the on-device model, with an explanation.
        // Wait for the first entitlement answer first, so an existing buyer is never switched by a slow launch.
        if useSelectedModel, selectedCloudProvider.requiresAriPaidTier, !AriSuite.shared.hasFullAccess {
            if !AriSuite.shared.hasRefreshed {
                Task { @MainActor in
                    await AriSuite.shared.refresh()
                    queryLLM()
                }
                return
            }
            let blockedProvider = selectedCloudProvider
            useSelectedModel = false
            selectedCloudProvider = .local
            AriSuite.shared.announceProviderFallback(from: blockedProvider)
        }

        // CRITICAL: Determine which provider will ACTUALLY be used (from global UI settings, not conversation settings)
        // This matches what will happen in executeQuery when it syncs settings
        let providerToUse = useSelectedModel ? selectedCloudProvider : .local

        print("🔍 Provider check - useSelectedModel: \(useSelectedModel), providerToUse: \(providerToUse.rawValue)")

        // A busy single-slot backend is no longer a refusal. The prompt is
        // submitted normally and waits for its turn in the rotation, so several
        // conversations can queue against Ollama or Draw Things at once.

        print("✅ Provider \(providerToUse.rawValue) is available, continuing...")

        // Check if this is a templated prompt
        if PromptTemplateParser.isTemplatedPrompt(inputText) {
            // Prompt templates are paid. The text stays in the box so nothing is lost.
            guard AriSuite.shared.require(.promptTemplates) else { return }
            let template = PromptTemplateParser.extractTemplate(inputText)

            // Try to generate permutations upfront for simple templates
            do {
                let permutations = try PromptTemplateParser.generatePermutations(template)

                if permutations.count > 1 {
                    // Show confirmation dialog. The sheet reads its count from
                    // this payload, not from `templatePermutations`, so it can't
                    // race the state update.
                    originalTemplateText = inputText
                    templatePermutations = permutations
                    templateConfirmation = TemplateConfirmation(
                        permutations: permutations,
                        originalText: inputText,
                        repeatCount: pendingTemplateRepeatCount,
                        tree: TemplateTree.parse(template)
                    )
                    pendingTemplateRepeatCount = 1
                    return
                } else {
                    // Single permutation, just use it directly
                    inputText = permutations[0]
                }
            } catch let error as PromptTemplateParser.TemplateError {
                // Template is too complex - use lazy streaming instead
                print("⚠️ Template too complex for upfront generation, using lazy streaming")
                print("   Error: \(error.localizedDescription)")

                // Use lazy sequence for complex templates
                originalTemplateText = inputText

                // Add the original template text to conversation history
                if var currentConversation = chatModel.current {
                    var templateMessage = Message(content: originalTemplateText, isCurrentUser: true)
                    templateMessage.negativePrompt = currentNegativePrompt
                    currentConversation.messages.append(templateMessage)

                    // CRITICAL: Clear draft after submission
                    currentConversation.draftPrompt = nil
                    chatModel.update(currentConversation)
                    print("🗑️ Cleared draft for lazy template in conversation: \(currentConversation.id)")
                }

                // Clear input text now that it's been added to history
                inputText = ""

                // Reset template escape choice for next draft
                templateEscapeChoiceMadeForCurrentDraft = false

                // Store empty array to signal lazy mode
                templatePermutations = []
                // Execute immediately without dialog (since we don't know count)
                executeTemplatePermutationsLazy(template: template)
                return
            } catch {
                print("❌ Unexpected template parsing error: \(error)")
                return
            }
        }

        // A picture conversation: every send makes a picture with its picture
        // model. No text model, no keyword guessing, no cloud switch.
        if let conv = chatModel.current, conv.makesPictures {
            sendInPictureConversation(conv)
            return
        }

        // Check if input is an image or video generation request
        // CRITICAL: Sync global UI model selection to conversation BEFORE detection,
        // so we don't use stale provider from a previous image generation
        guard var currentConv = chatModel.current else { return }
        currentConv.selectedProvider = useSelectedModel ? selectedCloudProvider : .local
        currentConv.selectedModel = self.modelSelections.model(for: currentConv.selectedProvider)
        let imageDetectionType = detectImageGenerationType(inputText, conversation: currentConv)
        let isImageRequest = imageDetectionType != .none
        let isVideoRequest = isVideoGenerationRequest(inputText, conversation: currentConv)

        // Show confirmation dialog when:
        // - keyword-based detection triggers (ambiguous text prompt)
        // - model-based detection triggers but text has no image keywords (e.g. "Hello?" sent to Draw Things)
        // - retrying a message with images (user should choose image gen vs chat with vision)
        let needsConfirmation: Bool
        if forceImageConfirmation && (isImageRequest || !selectedImages.isEmpty) {
            forceImageConfirmation = false
            needsConfirmation = true
        } else if imageDetectionType == .keywordBased {
            needsConfirmation = true
        } else if imageDetectionType == .modelBased {
            let lowered = inputText.lowercased()
            let imageKeywords = ["generate", "create", "draw", "make", "produce", "design", "render", "paint", "sketch", "illustrate"]
            let imageNouns = ["image", "picture", "photo", "artwork", "illustration", "drawing", "painting", "graphic", "portrait", "landscape", "scene"]
            let hasAction = imageKeywords.contains { lowered.contains($0) }
            let hasNoun = imageNouns.contains { lowered.contains($0) }
            needsConfirmation = !(hasAction && hasNoun)
        } else {
            needsConfirmation = false
        }

        // Already answered for this conversation on this model? Replay that answer
        // instead of asking again. Switching models clears the shortcut, because
        // the right answer genuinely differs between a text model and an image one.
        if needsConfirmation,
           let memo = rememberedImageChoice[currentConv.id],
           memo.model == currentConv.selectedModel {
            pendingImageGenerationText = inputText
            if memo.generateImage {
                handleImageGenerationDialogGenerate()
            } else {
                handleImageGenerationDialogContinueText()
            }
            return
        }

        if needsConfirmation {
            pendingImageGenerationText = inputText
            // Calculate target image model based on current provider
            let provider = currentConv.selectedProvider
            if provider == .local || provider == .appleIntelligence, selectedImages.isEmpty,
               let onDevice = LocalDiffusion.shared.pictureModel(for: currentConv) {
                pendingImageGenerationTargetModel = String(localized: "\(onDevice.displayName) on this device")
            } else if provider == .comfyUI || provider == .localAI {
                pendingImageGenerationTargetModel = provider.rawValue
            } else if provider == .local || provider == .ollama || provider == .openAICompatible || provider == .drawThings {
                pendingImageGenerationTargetModel = "Draw Things"
            } else if provider == .grok {
                pendingImageGenerationTargetModel = "Grok Imagine (grok-imagine-image)"
            } else if provider == .openai {
                pendingImageGenerationTargetModel = "GPT Image (gpt-image-2)"
            } else if provider == .gemini {
                pendingImageGenerationTargetModel = "Gemini Image (gemini-3.1-flash-image)"
            } else if provider == .anthropic {
                pendingImageGenerationTargetModel = "GPT Image (gpt-image-2)"
            } else {
                pendingImageGenerationTargetModel = "GPT Image (gpt-image-2)"
            }
            showImageGenerationConfirmDialog = true
            return
        }

        // Use CONVERSATION-SPECIFIC settings to determine model type
        let currentConvProvider = currentConv.selectedProvider

        // A picture model on another of the person's devices was chosen: send
        // the request there through dispatch; the picture and its progress
        // come back to this conversation.
        if isImageRequest && !isVideoRequest && sendPictureToRemoteModelIfChosen(inputText) {
            return
        }

        // A local picture request stays on the device when an on-device image
        // model is installed — no cloud switch, no privacy warning. Only text
        // to image: an attached picture is an edit, which these pipelines
        // can't do, so that still goes to Draw Things or the cloud.
        if (currentConvProvider == .local || currentConvProvider == .appleIntelligence)
            && isImageRequest && !isVideoRequest
            && selectedImages.isEmpty && LocalDiffusion.shared.pictureModel(for: currentConv) != nil {
            hasUsedNonCloudModel = true
            hasShownPrivacyWarningThisSession = false
            pendingIsImageRequest = true
            executeQuery()
            return
        }

        // If using local model but requesting image/video generation, warn about cloud API usage
        if currentConvProvider == .local && (isImageRequest || isVideoRequest) {
            // Image/video generation always requires cloud API
            pendingUserMessage = inputText
            pendingIsImageRequest = isImageRequest
            pendingIsVideoRequest = isVideoRequest

            // Choose provider based on request type and available API keys
            if isVideoRequest {
                // Video generation - prefer Gemini Omni Flash, then Grok Imagine.
                // OpenAI's Sora was the last resort until OpenAI shut the Videos
                // API down on September 24, 2026; with no key at all the Gemini
                // handler is the one that explains which key is missing.
                if let grokKey = GrokCredentialResolver.bearerTokenSync(), !grokKey.isEmpty,
                   (KeychainManager.shared.getString(forKey: KeychainManager.geminiAPIKey) ?? "").isEmpty {
                    pendingCloudProvider = .grok
                    pendingCloudModel = "grok-imagine-video"
                } else {
                    pendingCloudProvider = .gemini
                    pendingCloudModel = ModelSelectionHelper.geminiDefaultVideoModel
                }
            } else if let grokKey = GrokCredentialResolver.bearerTokenSync(), !grokKey.isEmpty {
                pendingCloudProvider = .grok
                pendingCloudModel = selectedGrokModel
            } else {
                pendingCloudProvider = .openai
                pendingCloudModel = selectedOpenAIModel
            }

            // Only show privacy warning if we haven't shown it since using a non-cloud model
            if hasUsedNonCloudModel && !hasShownPrivacyWarningThisSession {
                showCloudRequestPrivacyWarning = true
                hasShownPrivacyWarningThisSession = true
                return
            } else {
                // Switch to cloud model and execute directly
                useSelectedModel = true
                selectedCloudProvider = pendingCloudProvider
                executeQuery()
                return
            }
        }

        // Check if using cloud model and show privacy warning only on first use after local/self-hosted
        // Exclude Ollama and Draw Things as they are self-hosted like local models.
        // A custom OpenAI-compatible endpoint counts as self-hosted only while
        // it points at the user's own network — the same test Fortress Mode uses.
        let selfHostedEndpoint = selectedCloudProvider == .openAICompatible && CustomEndpointSettings.isPrivateEndpoint
        let selfHostedMedia = (selectedCloudProvider == .comfyUI || selectedCloudProvider == .localAI) && selectedCloudProvider.isPrivateProvider
        if useSelectedModel && selectedCloudProvider != .ollama && selectedCloudProvider != .drawThings && !selfHostedEndpoint && !selfHostedMedia {
            // Only show warning if we haven't shown it since using a non-cloud model
            if hasUsedNonCloudModel && !hasShownPrivacyWarningThisSession {
                pendingUserMessage = inputText
                pendingIsImageRequest = isImageRequest
                pendingIsVideoRequest = isVideoRequest
                showCloudRequestPrivacyWarning = true
                hasShownPrivacyWarningThisSession = true
                return
            }
        } else {
            // User is using local, Ollama, or Draw Things model (all self-hosted), reset privacy warning flag
            hasUsedNonCloudModel = true
            hasShownPrivacyWarningThisSession = false
        }

        // Continue with execution
        executeQuery()
    }
    
    /// A send in a picture conversation (Select Model › Picture Models): a
    /// picture, made here, or on the device that has the model through
    /// dispatch. Never the text path.
    private func sendInPictureConversation(_ conv: Conversation) {
        guard !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        switch PictureConversationRouter.route(for: conv, hasAttachments: !selectedImages.isEmpty) {
        case .remote(let deviceID, let modelID):
            queuePromptForRemoteDispatch(
                deviceID: deviceID,
                executionType: .single,
                repeatCount: 1,
                modelProvider: conv.selectedProvider.rawValue,
                modelID: conv.selectedModel,
                disableTemplate: true,
                pictureModelID: modelID
            )
        case .text, .onDevice, .unavailable, .cannotEdit:
            // Made on this device. An unreachable model or an attached
            // picture is explained in the reply by handleImageGeneration.
            hasUsedNonCloudModel = true
            hasShownPrivacyWarningThisSession = false
            pendingIsImageRequest = true
            executeQuery()
        }
    }

    /// - Parameter onFinished: called exactly once when this run is over,
    ///   whether it completed, failed or was refused before starting. Batch
    ///   loops use it instead of polling `conversationsLoading`, which raced:
    ///   with the fair scheduler a run can sit queued for minutes, and a loop
    ///   that gave up after 2.5s skipped straight to the next permutation
    ///   without ever generating anything.
    /// - Parameter targetConversationID: the conversation this run belongs to.
    ///   Batch loops MUST pass it. `templateTargetConversationID` and
    ///   `repeatTargetConversationID` are single `@State` slots shared by the
    ///   whole view, so two conversations running batches at once overwrote each
    ///   other and both loops resolved to the same conversation — every prompt
    ///   from the loser was refused as "already-loading" against the winner's
    ///   in-flight run. That is why cross-conversation queueing never worked.
    /// - Parameter dispatchedPictureModelID: a dispatched prompt named one of
    ///   this device's picture models: make the picture here with it,
    ///   whatever the text provider.
    /// - Parameter negativePromptOverride: the negative prompt a DISPATCHED
    ///   prompt arrived with (the sender's). A local send passes nil and the
    ///   composer's Negative tab is used.
    private func executeQuery(message: String? = nil, overrideProvider: ModelProvider? = nil, overrideModel: String? = nil, imageData: [Data]? = nil, forceImageGeneration: Bool = false, dispatchedPictureModelID: String? = nil, targetConversationID: UUID? = nil, negativePromptOverride: String? = nil, onFinished: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        // The negative prompt in force for THIS run, captured before the Task
        // so a later edit of the composer can't change what was sent.
        let runNegativePrompt = NegativePromptPolicy.normalized(negativePromptOverride)
            ?? currentNegativePrompt
        print("🔵 executeQuery() called - message: \(message?.prefix(50) ?? "nil"), inputText: \(inputText.prefix(50)), pendingUserMessage: \(pendingUserMessage.prefix(50))")
        print("🔵 Current conversation: \(chatModel.current?.id.uuidString ?? "nil")")
        print("🔵 Model overrides - provider: \(overrideProvider?.rawValue ?? "nil"), model: \(overrideModel ?? "nil")")
        print("🔵 isExecutingTemplate: \(isExecutingTemplate), templateTargetConversationID: \(templateTargetConversationID?.uuidString ?? "nil")")
        print("🔵 isRepeating: \(isRepeating), repeatTargetConversationID: \(repeatTargetConversationID?.uuidString ?? "nil")")
        Task {
            print("🔵 executeQuery Task started")

            // Whoever is driving a batch must be told when this run ends, on
            // every exit path — otherwise the loop stalls or races ahead.
            var didStartRun = false
            // Captured once the conversation is known, so the completion
            // handler can clear its loading state before anyone is told the run
            // is over.
            var runConversationID: UUID?
            defer {
                let started = didStartRun
                let finishedID = runConversationID
                Task { @MainActor in
                    // The loading flag is cleared by several downstream paths at
                    // different times. A batch loop that submits the moment this
                    // callback fires would otherwise be rejected as "already
                    // processing" — which is what stopped templates and repeats
                    // dead after their first run.
                    if let finishedID {
                        conversationsLoading.remove(finishedID)
                        interactiveConversations.remove(finishedID)
                    }
                    onFinished?(started)
                }
            }

            // Determine if this is a background execution (template/repeat queue)
            let isBackgroundExecution = message != nil

            // Only affect UI state for direct user submissions, not background executions
            if !isBackgroundExecution {
                await MainActor.run {
                    #if os(macOS)
                    // Keep focus in the prompt field so the user can type the next prompt immediately
                    self.inputFocused = true
                    #else
                    self.inputFocused = false
                    #endif
                }
            }

            // Use provided message, or fall back to pendingUserMessage/inputText
            let messageToProcess: String
            if let providedMessage = message {
                messageToProcess = providedMessage
                print("🔵 Using provided message (background): \(messageToProcess.prefix(50))")
            } else {
                messageToProcess = pendingUserMessage.isEmpty ? inputText : pendingUserMessage
                print("🔵 Using inputText/pendingUserMessage (user submission): \(messageToProcess.prefix(50))")
            }

            // Reset agentic loop iteration counter on genuine user messages (not tool result re-queries)
            #if os(macOS)
            let isToolResultMessage = ToolCallParser.isToolResultMessage(messageToProcess)
            if !isToolResultMessage && !isBackgroundExecution {
                await MainActor.run {
                    codeSessionManager.resetIterationCount()
                }
            }
            // Check iteration limit before executing
            if isToolResultMessage && codeSessionManager.isActive {
                let atLimit = await MainActor.run { codeSessionManager.isAtIterationLimit }
                if atLimit {
                    await MainActor.run {
                        conversationsLoading.remove(chatModel.current?.id ?? UUID())
                        loading = false
                    }
                    print("🛠️ [CodeSession] Stopping: reached max iterations (\(CodeSessionManager.maxAgenticIterations))")
                    // Inject a stop message to the conversation
                    await MainActor.run {
                        if var conv = chatModel.current {
                            let stopMsg = Message(
                                content: "⚠️ **Agentic loop stopped**: reached the maximum of \(CodeSessionManager.maxAgenticIterations) tool-call iterations. Please review the changes made so far and send a new message to continue.",
                                isCurrentUser: false
                            )
                            conv.messages.append(stopMsg)
                            chatModel.update(conv)
                            chatModel.current = conv
                            conversationsLoading.remove(conv.id)
                            loading = false
                        }
                    }
                    return
                }
            }
            #endif

            // Capture current conversation reference early
            // If called from template/repeat execution (message parameter provided), use the target conversation
            // Otherwise, use the current conversation (this allows parallel execution in other conversations)
            var currentConversation: Conversation
            if message != nil {
                // Any background run without an explicit target is a bug waiting
                // to happen: it falls back to view-global @State that a second
                // conversation can overwrite. Shout rather than mis-route
                // silently, so a new call site is caught the first time it runs.
                if targetConversationID == nil {
                    convoStoreLog.error("BACKGROUND-RUN-WITHOUT-TARGET — falling back to shared state; this call site needs targetConversationID")
                }
                // An explicit target always wins over the shared @State slots.
                if let explicitID = targetConversationID {
                    if let targetConv = chatModel.conversations.first(where: { $0.id == explicitID })
                        ?? chatModel.privateConversations.first(where: { $0.id == explicitID }) {
                        currentConversation = targetConv
                    } else {
                        print("💬 ERROR: Explicit target conversation \(explicitID) not found!")
                        return
                    }
                }
                // This is a background template/repeat execution - use target conversation
                else if isExecutingTemplate, let templateTargetID = templateTargetConversationID {
                    print("🔵 Template execution - finding target conversation \(templateTargetID)")
                    // Find the template target conversation
                    if let targetConv = chatModel.conversations.first(where: { $0.id == templateTargetID }) {
                        currentConversation = targetConv
                    } else if let targetConv = chatModel.privateConversations.first(where: { $0.id == templateTargetID }) {
                        currentConversation = targetConv
                    } else {
                        print("💬 ERROR: Template target conversation not found!")
                        return
                    }
                } else if isRepeating, let repeatTargetID = repeatTargetConversationID {
                    // Find the repeat target conversation
                    print("🔵 Repeat execution - finding target conversation \(repeatTargetID)")
                    if let targetConv = chatModel.conversations.first(where: { $0.id == repeatTargetID }) {
                        currentConversation = targetConv
                    } else if let targetConv = chatModel.privateConversations.first(where: { $0.id == repeatTargetID }) {
                        currentConversation = targetConv
                    } else {
                        print("💬 ERROR: Repeat target conversation not found!")
                        return
                    }
                } else if let remoteTarget = remoteDispatchTargetConversationID {
                    // Remote dispatch background execution
                    print("🔵 Remote dispatch execution - finding target conversation \(remoteTarget)")
                    if let targetConv = chatModel.conversations.first(where: { $0.id == remoteTarget }) {
                        currentConversation = targetConv
                    } else if let targetConv = chatModel.privateConversations.first(where: { $0.id == remoteTarget }) {
                        currentConversation = targetConv
                    } else {
                        print("💬 ERROR: Remote dispatch target conversation not found!")
                        return
                    }
                } else {
                    print("💬 ERROR: Message provided but no template/repeat/dispatch target!")
                    return
                }
            } else {
                // This is a direct user submission - ALWAYS use current conversation for parallel execution
                guard let current = chatModel.current else {
                    print("💬 ERROR: No current conversation!")
                    return
                }
                print("🔵 Direct user submission - using current conversation: \(current.id)")
                currentConversation = current
            }

            // CRITICAL: Use conversation's OWN model settings, not global UI settings
            // This ensures each conversation maintains its own isolated state
            // If this is a direct user submission (not background), sync global UI settings to conversation first
            if !isBackgroundExecution {
                await MainActor.run {
                    currentConversation.selectedProvider = self.useSelectedModel ? self.selectedCloudProvider : .local

                    // CRITICAL: Also sync the model selection based on provider
                    currentConversation.selectedModel = self.modelSelections.model(for: currentConversation.selectedProvider)

                    chatModel.update(currentConversation)
                    print("🔵 Synced conversation settings - provider: \(currentConversation.selectedProvider.rawValue), model: \(currentConversation.selectedModel)")
                }
            }

            // Use conversation-specific settings OR overrides (NEVER global settings for background)
            var conversationProvider = overrideProvider ?? currentConversation.selectedProvider
            let conversationModel = overrideModel ?? currentConversation.selectedModel

            // A picture made on this device: a picture conversation, or a
            // dispatched prompt naming one of this device's picture models.
            // The text provider plays no part — no LLM is loaded for it.
            let picturesOnly = dispatchedPictureModelID != nil || currentConversation.makesPictures

            // Fortress Mode: block requests to non-compliant providers and fall back to local
            if !picturesOnly && FortressMode.shared.isEnabled && !FortressMode.shared.isProviderAllowed(conversationProvider) {
                let blockedProvider = conversationProvider
                conversationProvider = .local
                await MainActor.run {
                    currentConversation.selectedProvider = .local
                    chatModel.update(currentConversation)
                    // Show a warning message in the conversation
                    var conv = currentConversation
                    let warningMsg = Message(
                        content: FortressMode.shared.blockedMessage(for: blockedProvider),
                        isCurrentUser: false
                    )
                    conv.messages.append(warningMsg)
                    chatModel.update(conv)
                    chatModel.current = conv
                    conversationsLoading.remove(conv.id)
                    loading = false
                }
                return
            }

            // Free tier: a conversation saved with a cloud or server provider runs on the on-device model instead,
            // with an explanation, until Ari Pro or Miller Suite is active. The saved provider keys are kept.
            if !picturesOnly, conversationProvider.requiresAriPaidTier, !(await AriSuite.shared.isEntitled()) {
                let blockedProvider = conversationProvider
                conversationProvider = .local
                await MainActor.run {
                    currentConversation.selectedProvider = .local
                    chatModel.update(currentConversation)
                    AriSuite.shared.announceProviderFallback(from: blockedProvider)
                }
            }

            print("🔵 🎯 Using CONVERSATION-SPECIFIC settings:")
            print("   - provider: \(conversationProvider.rawValue)")
            print("   - model: \(conversationModel)")

            // Determine if using local model (provider = .local) or cloud model
            let isUsingLocalModel = (conversationProvider == .local) && !picturesOnly

            // The LLM never gets a picture model. Should one be in the text
            // slot (an old setting, another device's stale copy), say so
            // plainly instead of "Local Model is not available".
            if isUsingLocalModel,
               case .pictureModel(let pictureName) = await MainActor.run(body: { LocalTextModelResolver.resolve(conversationModel) }) {
                await MainActor.run {
                    currentConversation.messages.append(Message(content: messageToProcess, isCurrentUser: true))
                    currentConversation.messages.append(Message(
                        content: LocalTextModelResolver.pictureModelMessage(
                            PictureConversationRouter.displayName(for: PictureModelGuard.pictureModelID(for: pictureName) ?? pictureName)
                        ),
                        isCurrentUser: false
                    ))
                    chatModel.update(currentConversation)
                    if !isBackgroundExecution {
                        inputText = ""
                        pendingUserMessage = ""
                    }
                }
                return
            }

            // Create or get a dedicated Bot instance for this conversation
            // This ensures parallel executions don't interfere with each other
            let targetConversationID = currentConversation.id
            await MainActor.run {
                if conversationBots[targetConversationID] == nil {
                    print("🤖 Creating new Bot instance for conversation: \(targetConversationID)")
                    // Create a new bot with the conversation's history
                    let newBot: Bot
                    if isUsingLocalModel {
                        // Local model - need to provide model path
                        // Use conversationModel (which may be overridden for remote dispatch) instead of global selectedLocalModel
                        let modelPath = getModelPath(for: conversationModel)
                        print("🤖 Creating Bot with LOCAL model at path: \(modelPath) (model: \(conversationModel))")
                        newBot = Bot(modelPath, false, nil, false, history: currentConversation.history, forceCloudModel: false)
                    } else {
                        // Cloud model - no path needed
                        print("🤖 Creating Bot with CLOUD model: \(conversationProvider.rawValue)")
                        newBot = Bot(nil, false, nil, false, history: currentConversation.history, forceCloudModel: true)
                    }
                    conversationBots[targetConversationID] = newBot

                    // Apply remote dispatch model overrides to the Bot instance
                    // Without this, Bot uses macOS global AppStorage settings instead of sender's model
                    if let overrideProvider = overrideProvider {
                        newBot.applyOverrideSettings(provider: overrideProvider, model: overrideModel)
                    }

                    // Set up Combine subscription for streaming updates
                    // This monitors the bot's response and triggers UI updates in real-time
                    let convID = targetConversationID
                    conversationBotCancellables[convID] = newBot.$response
                        .receive(on: DispatchQueue.main)
                        .sink { [weak newBot] newResponse in
                            guard newBot != nil, !newResponse.isEmpty else { return }
                            // Only update if this is the currently viewed conversation
                            if self.chatModel.current?.id == convID {
                                self.handleBotResponse()
                            }
                        }
                    print("🔗 Set up streaming subscription for conversation: \(targetConversationID)")
                } else {
                    print("🤖 Reusing existing Bot instance for conversation: \(targetConversationID)")
                    // Reusing existing Bot — still apply overrides in case model changed between prompts
                    if let overrideProvider = overrideProvider, let existingBot = conversationBots[targetConversationID] {
                        existingBot.applyOverrideSettings(provider: overrideProvider, model: overrideModel)
                    }
                }
                // Set responseTargetConversationID for this specific execution
                // This is set inside MainActor.run to ensure thread safety
                responseTargetConversationID = targetConversationID
            }

            // Check if trying to use local model while another conversation is using local model
            // Only one local model can run at a time
            // Calculate this for all executions (needed for tracking)
            // Use conversation-specific settings, not global UI settings
            let isRequestingLocalModel = isUsingLocalModel

            // IMPORTANT: Don't apply guard to background executions (template/repeat queues)
            // as they manage their own execution flow and should be allowed to continue
            if !isBackgroundExecution && isRequestingLocalModel {
                let hasOtherLocalModelRunning = await MainActor.run {
                    !chatModel.conversationsUsingLocalModel.isEmpty && !chatModel.conversationsUsingLocalModel.contains(targetConversationID)
                }

                if hasOtherLocalModelRunning {
                    print("🔴 ⚠️ Another conversation is already using a local model - showing inline warning")
                    await MainActor.run {
                        let warningMsg = Message(content: String(localized: "⚠️ Another conversation is currently using a local model. Only one local model can run at a time.\n\nPlease:\n• Wait for it to complete\n• Switch to a cloud/network model instead (in Settings)\n• Or stop the running local model conversation"), isCurrentUser: false)
                        currentConversation.messages.append(warningMsg)
                        chatModel.update(currentConversation)
                        inputText = ""
                        pendingUserMessage = ""
                    }
                    return
                }
            }

            // Check if this conversation is already loading
            print("🔵 Checking if conversation \(currentConversation.id) is already loading... conversationsLoading = \(conversationsLoading)")
            if conversationsLoading.contains(currentConversation.id) {
                #if os(macOS)
                // If an agentic loop is running, capture the message as an interrupt
                // instead of silently dropping it — it will be injected into the loop
                if codeSessionManager.agenticLoopTask != nil && !isBackgroundExecution {
                    let capturedMsg = messageToProcess
                    await MainActor.run {
                        codeSessionManager.pendingInterruptMessage = capturedMsg
                        inputText = ""
                        pendingUserMessage = ""
                    }
                    print("🛠️ [AgenticLoop] Captured user interrupt: \(capturedMsg.prefix(60))")
                    return
                }
                #endif
                convoStoreLog.error("REFUSED conv=\(currentConversation.id.uuidString.prefix(8), privacy: .public) reason=already-loading loadingSet=\(conversationsLoading.count, privacy: .public)")
                print("🔴 ⚠️ Conversation \(currentConversation.id) is already processing a request - REJECTING")
                // Only clear inputText for direct user submissions, not background executions
                if !isBackgroundExecution {
                    await MainActor.run {
                        inputText = ""
                        pendingUserMessage = ""
                    }
                }
                return
            }
            print("🔵 Conversation not already loading, continuing...")

            // Check if we're at the parallel execution limit
            if conversationsLoading.count >= maxParallelConversations {
                convoStoreLog.error("REFUSED reason=max-parallel loadingSet=\(conversationsLoading.count, privacy: .public)")
                print("🔴 ⚠️ Maximum parallel conversations (\(maxParallelConversations)) reached - REJECTING")
                // Show user feedback
                await MainActor.run {
                    let warningMsg = Message(content: String(localized: "⚠️ Maximum parallel conversations reached. Please wait for another conversation to complete."), isCurrentUser: false)
                    currentConversation.messages.append(warningMsg)
                    chatModel.update(currentConversation)
                    // Only clear inputText for direct user submissions, not background executions
                    if !isBackgroundExecution {
                        inputText = ""
                        pendingUserMessage = ""
                    }
                }
                return
            }

            // Mark this conversation as loading
            runConversationID = currentConversation.id
            print("🔵 Adding conversation \(currentConversation.id) to loading set...")
            await MainActor.run {
                conversationsLoading.insert(currentConversation.id)
                // Only a direct submission counts as "the local user is
                // prompting" for DispatchGate. Template/repeat permutations and
                // dispatched work arrive with a `message`, and gating the queue
                // on those let one local batch park every other conversation
                // indefinitely.
                if !isBackgroundExecution {
                    interactiveConversations.insert(currentConversation.id)
                }
                print("🟢 ✅ Conversation \(currentConversation.id) added to loading set. Current set: \(conversationsLoading)")

                // Track if this conversation is using a local model
                if isRequestingLocalModel {
                    chatModel.conversationsUsingLocalModel.insert(currentConversation.id)
                    print("🟢 ✅ Conversation \(currentConversation.id) added to local model set. Current set: \(chatModel.conversationsUsingLocalModel)")
                }
            }

            // Guard against empty messages
            guard !messageToProcess.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                print("🔴 ⚠️ Message is empty - REJECTING")
                // Only clear inputText for direct user submissions, not background executions
                if !isBackgroundExecution {
                    await MainActor.run {
                        inputText = ""
                        pendingUserMessage = ""
                    }
                }
                return
            }

            // Only apply content filter for cloud APIs (not for local, Ollama,
            // Draw Things, or an endpoint on the user's own network — none of
            // those have third-party terms of use to violate)
            // CRITICAL: Use conversation-specific settings
            let selfHostedConversationEndpoint = conversationProvider == .openAICompatible && CustomEndpointSettings.isPrivateEndpoint
            if !picturesOnly && conversationProvider != .local && conversationProvider != .ollama && conversationProvider != .drawThings && !selfHostedConversationEndpoint && !((conversationProvider == .comfyUI || conversationProvider == .localAI) && conversationProvider.isPrivateProvider) {
                if containsInappropriateContent(messageToProcess) {
                    await MainActor.run {
                        let warningMessage = Message(content: String(localized: "⚠️ Your request appears to contain content that may violate API terms of use."), isCurrentUser: false)
                        currentConversation.messages.append(warningMessage)
                        chatModel.update(currentConversation)
                        // Only clear inputText for direct user submissions, not background executions
                        if !isBackgroundExecution {
                            inputText = ""
                            pendingUserMessage = ""
                        }
                    }
                    return
                }
            }
            
            // Save user attachments to iCloud/Documents
            var _: String? = nil
            var documentSavedURLs: [URL]? = nil
            
            // Store images temporarily for bot.respond before clearing from UI
            // For remote dispatch, images arrive as pre-compressed Data from QueuedPrompt
            #if os(iOS)
            let imagesToProcess: [UIImage]
            if let remoteImages = imageData, !remoteImages.isEmpty {
                imagesToProcess = remoteImages.compactMap { UIImage(data: $0) }
                print("📸 Remote dispatch: decoded \(imagesToProcess.count) images from QueuedPrompt data")
            } else {
                imagesToProcess = selectedImages
            }
            #else
            let imagesToProcess: [NSImage]
            if let remoteImages = imageData, !remoteImages.isEmpty {
                imagesToProcess = remoteImages.compactMap { NSImage(data: $0) }
                print("📸 Remote dispatch: decoded \(imagesToProcess.count) images from QueuedPrompt data")
            } else {
                imagesToProcess = selectedImages
            }
            #endif

            // Save images if present and clear from UI
            // For remote dispatch images (imageData), save them but don't touch selectedImages
            var userImageSavedURLs: [String] = []
            #if os(iOS)
            if imageData != nil && !imagesToProcess.isEmpty {
                userImageSavedURLs = await saveUserImages(imagesToProcess)
            } else if !selectedImages.isEmpty {
                userImageSavedURLs = await saveUserImages(selectedImages)
                selectedImages.removeAll()  // Clear immediately after saving
            }
            #elseif os(macOS)
            if imageData != nil && !imagesToProcess.isEmpty {
                userImageSavedURLs = await saveUserImagesMacOS(imagesToProcess)
            } else if !selectedImages.isEmpty {
                userImageSavedURLs = await saveUserImagesMacOS(selectedImages)
                selectedImages.removeAll()  // Clear immediately after saving
            }
            #endif
            
            // Save attached documents if present
            if !attachedDocumentContents.isEmpty {
                documentSavedURLs = await saveAttachedDocuments(attachedDocumentContents)
            }
            
            var userMessage = Message(content: messageToProcess, isCurrentUser: true)
            // Record what this prompt was generated against, so the history can
            // show it and a retry can restore it.
            userMessage.negativePrompt = runNegativePrompt
            if !userImageSavedURLs.isEmpty {
                userMessage.userImageFilenames = userImageSavedURLs  // Store multiple filenames
            }
            if let docURLs = documentSavedURLs {
                userMessage.attachedDocumentFilenames = docURLs.map { $0.lastPathComponent }
            }

            // Add user message to the captured conversation
            currentConversation.messages.append(userMessage)
            // Keep the conversation's own negative prompt in step with what was
            // just sent, so the Negative tab and Picture Settings both show it.
            if runNegativePrompt != currentConversation.negativePromptOverride {
                currentConversation.negativePromptOverride = runNegativePrompt
            }

            // IMMEDIATELY save after adding user message using the same conversation reference
            chatModel.update(currentConversation)

            
            // Force UI update immediately
            await MainActor.run {
                // A background run must never steal the user's view. This used to
                // be inferred from view-global flags (isExecutingTemplate /
                // isRepeating / remoteDispatchTargetConversationID), so a queued
                // run for one conversation was judged by whether a *different*
                // conversation happened to be templating — and taking a turn in
                // the cross-conversation rotation jumped the user to it.
                // `isBackgroundExecution` is per-run and already correct.
                let shouldSwitchToConversation = !isBackgroundExecution

                if shouldSwitchToConversation || self.chatModel.current?.id == currentConversation.id {
                    // Force SwiftUI to detect the conversation change by reassigning current
                    self.chatModel.current = currentConversation
                    self.chatModel.objectWillChange.send()
                    // Force scroll to show the user's message immediately
                    self.scrollID = UUID()
                } else {
                    // Background update - just trigger objectWillChange to update the conversation list
                    self.chatModel.objectWillChange.send()
                }
            }

            let temporaryInput = messageToProcess
            lastUserQuery = temporaryInput

            // Only clear UI state for direct user submissions, not background executions
            await MainActor.run {
                if !isBackgroundExecution {
                    inputText = ""
                    pendingUserMessage = ""
                    self.spokenText = ""
                    self.spokenWordCount = 0
                    // New turn: forget what was voiced for the previous reply,
                    // otherwise speak() would dedupe this response against it.
                    self.spokenAccumulated = ""

                    // Reset template escape choice for next draft
                    templateEscapeChoiceMadeForCurrentDraft = false

                    // CRITICAL: Clear draft from conversation after submission
                    currentConversation.draftPrompt = nil
                    chatModel.update(currentConversation)
                    print("🗑️ Cleared draft for conversation: \(currentConversation.id)")
                }
                self.loading = true
            }
            
            // Save current model to conversation — only for foreground (user-initiated) queries
            // For background execution (remote dispatch), the conversation already has correct settings from QueuedPrompt
            if !isBackgroundExecution {
                if useSelectedModel {
                    currentConversation.lastUsedProvider = selectedCloudProvider
                    currentConversation.lastUsedModel = self.modelSelections.lastUsedModel(for: selectedCloudProvider)
                } else {
                    currentConversation.lastUsedProvider = .local
                    currentConversation.lastUsedModel = selectedLocalModel
                }
            }

            // Auto-generate title if it's still "New Chat" and this is the first real message
            if currentConversation.title == "New Chat" && currentConversation.messages.count == 2 {  // Default message + user message
                // Use first message as title (truncated to 50 chars)
                let firstMessage = temporaryInput
                let maxLength = 50
                if firstMessage.count > maxLength {
                    currentConversation.title = String(firstMessage.prefix(maxLength)) + "..."
                } else {
                    currentConversation.title = firstMessage
                }
            }

            // Update the conversation
            chatModel.update(currentConversation)

            speechManager.setAIResponseComplete(false)

            // Add AI response message when bot starts responding
            await MainActor.run {
                // Check if we need to add a new AI message
                // Only add if the last message is from the user (we don't want to create duplicate AI messages)
                if let lastMessage = currentConversation.messages.last, lastMessage.isCurrentUser {
                    let aiMessage = Message(content: "", isCurrentUser: false)
                    currentConversation.messages.append(aiMessage)
                    self.chatModel.objectWillChange.send()
                    self.scrollID = UUID()
                }
            }

            // IMPORTANT: Save the AI message to chatModel before proceeding
            // This ensures handleImageGeneration/handleVideoGeneration can find and update the AI message
            chatModel.update(currentConversation)

            // Check if this is an image or video request - preserve pending flags
            // CRITICAL: Use conversation-specific settings, not global settings
            // Skip keyword detection if user explicitly chose "Continue with Text" from dialog
            // Skip keyword detection and stale pending flags for background executions (remote dispatch)
            let shouldCheckKeywords = !skipKeywordImageDetection && !isBackgroundExecution
            skipKeywordImageDetection = false  // Reset flag
            // Image detection: use pending flag (set by confirmation dialog) or keyword detection
            // Draw Things during background execution (remote dispatch) still forces image generation
            let isDrawThingsBackground = (conversationProvider == .drawThings || conversationProvider == .comfyUI || conversationProvider == .localAI) && isBackgroundExecution
            let isImageReq = picturesOnly || forceImageGeneration || isDrawThingsBackground || (!isBackgroundExecution && pendingIsImageRequest) || (shouldCheckKeywords && isImageGenerationRequest(temporaryInput, conversation: currentConversation))
            let isVideoReq = !picturesOnly && ((!isBackgroundExecution && pendingIsVideoRequest) || isVideoGenerationRequest(temporaryInput, conversation: currentConversation))

            print("🤖 About to process query - conversation provider: \(conversationProvider.rawValue), model: \(conversationModel)")

            // Take the backend's single slot for exactly one prompt. Every path
            // — plain submit, repeat iteration, template permutation, remote
            // dispatch execution — funnels through here, so this is the one
            // place that has to be fair. Conversations rotate one prompt at a
            // time instead of one batch at a time.
            let slotProvider: ModelProvider = picturesOnly ? .local : conversationProvider
            let slotConversationID = currentConversation.id
            await LocalRunScheduler.shared.acquire(
                provider: slotProvider,
                conversationID: slotConversationID
            )
            didStartRun = true
            let slotStartedAt = Date()
            defer {
                Task { @MainActor in
                    LocalRunScheduler.shared.release(
                        provider: slotProvider,
                        conversationID: slotConversationID,
                        duration: Date().timeIntervalSince(slotStartedAt)
                    )
                }
            }

            if isVideoReq {
                #if os(iOS)
                let videoImageData = imagesToProcess.compactMap { $0.jpegDataUpright(compressionQuality: 0.9) }
                #else
                let videoImageData = imagesToProcess.compactMap { img -> Data? in
                    guard let tiff = img.tiffRepresentation else { return nil }
                    return NSBitmapImageRep(data: tiff)?.representation(using: .jpeg, properties: [.compressionFactor: 0.9])
                }
                #endif
                await handleVideoGeneration(temporaryInput, conversationID: currentConversation.id, inputImageData: videoImageData.first)
            } else if isImageReq {
                #if DEBUG
                print("🖼️ [Route] imageReq=true provider=\(currentConversation.selectedProvider.rawValue) attached=\(imagesToProcess.count)")
                #endif
                #if os(iOS)
                let editImageData = imagesToProcess.compactMap { $0.jpegDataUpright(compressionQuality: 0.9) }
                #else
                let editImageData = imagesToProcess.compactMap { img -> Data? in
                    guard let tiff = img.tiffRepresentation else { return nil }
                    return NSBitmapImageRep(data: tiff)?.representation(using: .jpeg, properties: [.compressionFactor: 0.9])
                }
                #endif
                await handleImageGeneration(temporaryInput, conversationID: currentConversation.id, inputImageDataArray: editImageData, picturesOnly: picturesOnly, dispatchedPictureModelID: dispatchedPictureModelID, negativePrompt: runNegativePrompt)
            } else {
                #if DEBUG
                print("🖼️ [Route] imageReq=FALSE provider=\(currentConversation.selectedProvider.rawValue) attached=\(imagesToProcess.count) — going to TEXT path")
                #endif
                await handleTextGeneration(temporaryInput, with: imagesToProcess, conversationID: currentConversation.id)
            }

            pendingIsImageRequest = false
            pendingIsVideoRequest = false

            // Note: loading = false is now handled in handleBotResponse when bot finishes
        }
    }
    
    func retryLastQuery() {
        guard !lastUserQuery.isEmpty else { return }
        inputText = lastUserQuery
        queryLLM()
    }
    
    /// - Parameters:
    ///   - picturesOnly: a picture made on this device with a picture model —
    ///     a picture conversation, or a dispatched prompt — never another
    ///     provider in its place.
    ///   - dispatchedPictureModelID: the model a dispatched prompt named.
    ///   - negativePrompt: what to steer away from, from the conversation's
    ///     Negative tab (or a dispatched prompt's settings). Overrides the
    ///     stored Draw Things / picture-model setting for this run only.
    private func handleImageGeneration(_ prompt: String, conversationID: UUID, inputImageDataArray: [Data] = [], picturesOnly: Bool = false, dispatchedPictureModelID: String? = nil, negativePrompt: String? = nil) async {
        // Start from a clean preview. A run that was interrupted or cancelled
        // never emits `.finished`, so its last latent frame would otherwise
        // stay on screen and the new generation would appear to be showing the
        // previous one's picture.
        await MainActor.run {
            DrawThingsProgressStore.shared.clear(for: conversationID)
            ImageProgressSync.shared.clear(conversationID: conversationID)
        }

        // CRITICAL: Get the target conversation and use ITS settings, NEVER modify global state
        guard let targetResult = getTargetConversation(conversationID: conversationID) else {
            print("⚠️ Cannot find target conversation for image generation")
            await MainActor.run {
                self.loading = false
            }
            return
        }

        var targetConversation = targetResult.conversation
        let conversationProvider = targetConversation.selectedProvider
        let conversationModel = targetConversation.selectedModel

        print("🖼️ ======== IMAGE GENERATION DEBUG ========")
        print("🖼️ Conversation provider: \(conversationProvider.rawValue)")
        print("🖼️ Conversation model: \(conversationModel)")
        print("🖼️ Global useSelectedModel: \(useSelectedModel)")
        print("🖼️ Image generation: provider=\(selectedCloudProvider.rawValue) model=\(selectedGrokModel)")

        // Determine which provider to use for image generation
        var imageProvider: ModelProvider = .openai
        var imageModel: String = "gpt-image-2" // Track the actual model used
        var apiKey: String? = nil
        var providerExplicitlySelected = false  // Track if user explicitly selected a provider

        // The picture model this picture is made with, when it is made here.
        var onDevicePictureModelID: String? = nil

        if picturesOnly {
            // A picture conversation (or a dispatched picture): its model, on
            // this device, or a plain explanation. Never a cloud or Draw
            // Things fallback, and never a language model.
            let pictureConversation = targetConversation
            let resolved: (model: LocalDiffusionModel?, name: String) = await MainActor.run {
                let model = dispatchedPictureModelID.flatMap { LocalDiffusion.shared.pictureModel(forID: $0) }
                    ?? LocalDiffusion.shared.pictureModel(for: pictureConversation)
                let tag = dispatchedPictureModelID ?? pictureConversation.effectivePictureModelID
                return (model, tag.map { PictureConversationRouter.displayName(for: $0) } ?? String(localized: "The picture model"))
            }
            let notice: String?
            if !inputImageDataArray.isEmpty {
                notice = PictureConversationRouter.cannotEditMessage
            } else if resolved.model == nil {
                notice = PictureConversationRouter.unavailableMessage(resolved.name)
            } else {
                notice = nil
            }
            if let notice {
                if let lastMessage = targetConversation.messages.last, !lastMessage.isCurrentUser {
                    targetConversation.messages[targetConversation.messages.count - 1].content = notice
                } else {
                    targetConversation.messages.append(Message(content: notice, isCurrentUser: false))
                }
                await MainActor.run {
                    chatModel.update(targetConversation)
                    if targetResult.isCurrentlyViewed {
                        chatModel.current = targetConversation
                        scrollID = UUID()
                    }
                    self.loading = false
                }
                return
            }
            imageProvider = .local
            imageModel = resolved.model?.displayName ?? resolved.name
            apiKey = "local"
            providerExplicitlySelected = true
            onDevicePictureModelID = resolved.model?.id
        }
        else {
            let askedForOnDeviceModel = inputImageDataArray.isEmpty
                && (conversationProvider == .local || conversationProvider == .appleIntelligence)
            let onDeviceName: String? = askedForOnDeviceModel
                ? await MainActor.run(body: { [pictureConversation = targetConversation] in
                    LocalDiffusion.shared.pictureModel(for: pictureConversation)?.displayName
                })
                : nil
            if let route = ImageGenerationRouting.explicitRoute(
                provider: conversationProvider, model: conversationModel,
                onDeviceModelName: onDeviceName, drawThingsModel: selectedDrawThingsModel,
                grokKey: { GrokCredentialResolver.bearerTokenSync() },
                openAIKey: { KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey) },
                geminiKey: { KeychainManager.shared.getString(forKey: KeychainManager.geminiAPIKey) }
            ) {
                imageProvider = route.provider
                imageModel = route.model
                apiKey = route.apiKey
                providerExplicitlySelected = route.isExplicit
                print("🖼️ Using \(route.provider.rawValue) (explicitly selected): \(route.model)")
            } else if conversationProvider == .grok {
                print("⚠️ Grok selected but API key not configured")
            }
        }

        // ONLY fall back to other providers if NO provider was explicitly selected (e.g., using local model)
        // If user explicitly selected a provider but API key is missing, show error instead of falling back
        if apiKey == nil || apiKey!.isEmpty {
            if providerExplicitlySelected {
                // User explicitly chose a provider but API key is missing - show error
                print("🔴 Explicitly selected provider \(conversationProvider.rawValue) but API key missing")
                if let lastMessage = targetConversation.messages.last, !lastMessage.isCurrentUser {
                    let lastIndex = targetConversation.messages.count - 1
                    targetConversation.messages[lastIndex].content = "⚠️ Please configure API key for \(conversationProvider.rawValue) in Settings"
                    await MainActor.run {
                        chatModel.update(targetConversation)
                        if targetResult.isCurrentlyViewed {
                            chatModel.current = targetConversation
                            scrollID = UUID()
                        }
                        self.loading = false
                    }
                }
                return
            }
            if let fallback = ImageGenerationRouting.fallbackRoute(
                drawThingsServerURL: UserDefaults.standard.string(forKey: "DrawThings_Server_URL") ?? "",
                drawThingsModel: selectedDrawThingsModel,
                grokKey: { GrokCredentialResolver.bearerTokenSync() }, grokModel: selectedGrokModel,
                openAIKey: { KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey) },
                openAIModel: selectedOpenAIModel,
                comfyUIServerURL: comfyUIServerURL, comfyUIModel: selectedComfyUIModel,
                localAIServerURL: localAIServerURL, localAIModel: selectedLocalAIModel
            ) {
                imageProvider = fallback.provider
                imageModel = fallback.model
                apiKey = fallback.apiKey
                // Update CONVERSATION settings
                targetConversation.selectedProvider = fallback.provider
                targetConversation.selectedModel = fallback.model
            }
        }

        // Free tier: cloud and server picture providers need Ari Pro or Miller Suite. Use an on-device picture
        // model when there is one; otherwise say so in the conversation instead of failing.
        if imageProvider.requiresAriPaidTier, !(await AriSuite.shared.isEntitled()) {
            let blockedProvider = imageProvider
            let pictureConversation = targetConversation
            let onDevice: LocalDiffusionModel? = await MainActor.run {
                LocalDiffusion.shared.pictureModel(for: pictureConversation) ?? LocalDiffusion.shared.preferredInstalledModel
            }
            if let onDevice {
                imageProvider = .local
                imageModel = onDevice.displayName
                apiKey = "local"
                providerExplicitlySelected = true
                onDevicePictureModelID = onDevice.id
                await MainActor.run { AriSuite.shared.announceProviderFallback(from: blockedProvider) }
            } else {
                let explanation = String(localized: "\(blockedProvider.rawValue) pictures need Ari Pro or Miller Suite. Install an on-device picture model in Settings to make pictures for free.")
                if let lastMessage = targetConversation.messages.last, !lastMessage.isCurrentUser {
                    targetConversation.messages[targetConversation.messages.count - 1].content = explanation
                } else {
                    targetConversation.messages.append(Message(content: explanation, isCurrentUser: false))
                }
                await MainActor.run {
                    chatModel.update(targetConversation)
                    if targetResult.isCurrentlyViewed {
                        chatModel.current = targetConversation
                        scrollID = UUID()
                    }
                    self.loading = false
                    AriSuite.shared.paywallRequestedFor = .networkedModels
                }
                return
            }
        }

        print("🖼️ Image generation: provider=\(imageProvider.rawValue) model=\(imageModel)")
        print("🖼️ ==================================================")

        // Check if we have a valid API key or local service
        guard let finalApiKey = apiKey, !finalApiKey.isEmpty else {
            // Update target conversation with error message
            if let lastMessage = targetConversation.messages.last, !lastMessage.isCurrentUser {
                let lastIndex = targetConversation.messages.count - 1
                targetConversation.messages[lastIndex].content = "⚠️ Please configure Draw Things, OpenAI, or Grok for image generation"
                await MainActor.run {
                    chatModel.update(targetConversation)
                    if targetResult.isCurrentlyViewed {
                        chatModel.current = targetConversation
                        scrollID = UUID()
                    }
                }
            }
            await MainActor.run {
                self.loading = false
            }
            return
        }

        // Save the updated conversation settings if provider was auto-selected
        await MainActor.run {
            chatModel.update(targetConversation)
        }

        // Update AI message with generation status using target conversation
        let isCurrentlyViewed = targetResult.isCurrentlyViewed

        if let lastMessage = targetConversation.messages.last,
           !lastMessage.isCurrentUser {
            let lastIndex = targetConversation.messages.count - 1
            targetConversation.messages[lastIndex].content = imageProvider == .local
                ? String(localized: "Generating image on this device…")
                : "Generating image with \(imageProvider.rawValue)..."

            await MainActor.run {
                chatModel.update(targetConversation)
                if isCurrentlyViewed {
                    chatModel.current = targetConversation
                    scrollID = UUID()
                }
            }
        }

        // Draw Things streams its progress, so replace the static status line
        // with the live step count, ETA and preview as they arrive.
        if imageProvider == .drawThings || imageProvider == .comfyUI || imageProvider == .localAI {
            let progressConversationID = targetConversation.id
            bot.selectedModelClient.drawThingsProgressHandler = { progress in
                Task { @MainActor in
                    updateDrawThingsProgress(progress, conversationID: progressConversationID)
                }
            }
        }
        // An on-device picture shows its steps in the same live row.
        if imageProvider == .local {
            let progressConversationID = targetConversation.id
            let context = LocalDiffusion.PictureContext(
                modelID: onDevicePictureModelID ?? targetConversation.effectivePictureModelID,
                overrides: targetConversation.pictureOverrides
            )
            await MainActor.run {
                // This conversation's picture model and settings.
                LocalDiffusion.shared.generationContext = context
                LocalDiffusion.shared.progressHandler = { local in
                    var progress = DrawThingsProgress()
                    progress.isOnDevice = true
                    progress.stage = local.isDecoding ? .decoding : .sampling
                    progress.step = local.step
                    progress.totalSteps = local.totalSteps
                    progress.fractionCompleted = local.totalSteps > 0 ? Double(local.step) / Double(local.totalSteps) : 0
                    progress.estimatedTimeRemaining = local.estimatedTimeRemaining
                    progress.stepDuration = local.stepDuration
                    progress.previewPNG = local.previewPNG
                    updateDrawThingsProgress(progress, conversationID: progressConversationID)
                }
            }
        }
        defer {
            if imageProvider == .local {
                Task { @MainActor in
                    LocalDiffusion.shared.progressHandler = nil
                    LocalDiffusion.shared.generationContext = nil
                }
            }
            bot.selectedModelClient.drawThingsProgressHandler = nil
            // Drop the live row on every exit, not just a clean finish. A run
            // that fails mid-stream emits no `.finished`, and the staleness
            // window now stretches to a video step's cadence — long enough for
            // a dead generation to sit there claiming to be working.
            let finishedConversationID = targetConversation.id
            Task { @MainActor in
                DrawThingsProgressStore.shared.clear(for: finishedConversationID)
                ImageProgressSync.shared.clear(conversationID: finishedConversationID)
            }
        }

        // Generate the image (conversation status already updated above)
        if let imageURL = await bot.selectedModelClient.generateImage(
            from: prompt,
            apiKey: finalApiKey,
            provider: imageProvider,
            inputImageDataArray: inputImageDataArray,
            negativePrompt: negativePrompt
        ) {
            // Download and save image locally
            do {
                let (data, _) = try await PinnedSession.shared.data(from: imageURL)

                // Use iCloud documents if available, otherwise local documents
                if let iCloudURL = FileManager.default.url(forUbiquityContainerIdentifier: "iCloud.Ari")?.appendingPathComponent("Documents") {
                    // Ensure iCloud Documents directory exists
                    try FileManager.default.createDirectory(at: iCloudURL, withIntermediateDirectories: true)
                }
                
                // Save image with encryption if private conversation - use target conversation
                guard let targetResult = getTargetConversation(conversationID: conversationID) else {
                    print("⚠️ Cannot find target conversation for image")
                    // Don't update bot output - would pollute other conversations
                    await MainActor.run {
                        self.loading = false
                    }
                    return
                }

                var targetConversation = targetResult.conversation
                let isCurrentlyViewed = targetResult.isCurrentlyViewed

                let isPrivate = targetConversation.isPrivate

                // A video model returns frames muxed into an mp4, so it has to
                // land in the video store rather than the image store.
                if imageURL.pathExtension.lowercased() == "mp4" {
                    let videoFilename = try ImageEncryptionHelper.shared.saveGeneratedVideo(
                        data: data,
                        isPrivate: isPrivate,
                        userPrompt: prompt,
                        modelName: imageModel
                    )
                    if imageURL.isFileURL { TempFileManager.shared.cleanup(imageURL) }
                    AutoExporter.exportVideoInBackground(data, conversationID: conversationID)

                    if let lastMessage = targetConversation.messages.last, !lastMessage.isCurrentUser {
                        let lastIndex = targetConversation.messages.count - 1
                        targetConversation.messages[lastIndex].videoFilename = videoFilename
                        targetConversation.messages[lastIndex].content = "✨ Video generated and saved successfully!"
                        targetConversation.messages[lastIndex].generatedByProvider = imageProvider
                        targetConversation.messages[lastIndex].generatedByModel = imageModel
                        await MainActor.run {
                            chatModel.update(targetConversation)
                            if isCurrentlyViewed {
                                chatModel.current = targetConversation
                                scrollID = UUID()
                            }
                        }
                    }
                    await MainActor.run { self.loading = false }
                    return
                }

                // Optional auto-export to the folder the user chose for this
                // conversation. `data` is the picture as generated — plaintext,
                // before it is encrypted for storage — so a private
                // conversation exports decrypted, which choosing a folder for
                // it asks for. Off the main path: a slow or missing folder must
                // never delay the picture appearing.
                // Marked before either copy is written, so the auto-exported
                // file carries the same mark the stored one does — an export
                // is the copy most likely to be the one somebody checks.
                // Idempotent: a provider that marked its own temp file already
                // is left as it is.
                let marked = InvisibleWatermark.markIfEnabled(data)
                let exportConversationID = conversationID
                Task.detached(priority: .utility) {
                    AutoExporter.exportIfConfigured(
                        marked,
                        extensionHint: InvisibleWatermark.isPNG(marked) ? "png"
                            : (imageURL.pathExtension.isEmpty ? "png" : imageURL.pathExtension),
                        conversationID: exportConversationID
                    )
                }

                let filename = try ImageEncryptionHelper.shared.saveGeneratedImage(
                    data: marked,
                    isPrivate: isPrivate,
                    userPrompt: prompt,
                    modelName: imageModel
                )

                // Clean up temp file if this was a local file (from Draw Things or base64 response)
                if imageURL.isFileURL {
                    TempFileManager.shared.cleanup(imageURL)
                }

                // Update the last AI message with the image
                if let lastMessage = targetConversation.messages.last,
                   !lastMessage.isCurrentUser {

                    let lastIndex = targetConversation.messages.count - 1

                    // Update the message in the target conversation
                    targetConversation.messages[lastIndex].imageFilename = filename
                    targetConversation.messages[lastIndex].remoteImageURL = imageURL
                    targetConversation.messages[lastIndex].content = String(localized: "✨ Image generated and saved successfully!")
                    targetConversation.messages[lastIndex].generatedByProvider = imageProvider
                    targetConversation.messages[lastIndex].generatedByModel = imageModel

                    // Update on main thread to ensure UI updates and save
                    await MainActor.run {
                        // Update conversation in ChatModel
                        chatModel.update(targetConversation)

                        // Only update UI if still viewing this conversation
                        if isCurrentlyViewed {
                            chatModel.current = targetConversation
                            scrollID = UUID()
                        }
                    }
                    // Success - no need to update bot output
                } else {
                    print("⚠️ Cannot update message: no last message or last message is user message")
                    print("⚠️ Image saved to: \(filename) but cannot be linked to conversation")
                    // Don't update bot output - it would pollute other conversations
                }
            } catch {
                print("Failed to save image locally: \(error)")

                // Clean up temp file even on error if this was a local file
                if imageURL.isFileURL {
                    TempFileManager.shared.cleanup(imageURL)
                }

                // Fall back to using remote URL - use target conversation
                if let targetResult = getTargetConversation(conversationID: conversationID) {
                    var targetConversation = targetResult.conversation
                    let isCurrentlyViewed = targetResult.isCurrentlyViewed

                    if let lastMessage = targetConversation.messages.last,
                       !lastMessage.isCurrentUser {

                        let lastIndex = targetConversation.messages.count - 1

                        // Update the message in the target conversation with remote URL
                        targetConversation.messages[lastIndex].remoteImageURL = imageURL
                        targetConversation.messages[lastIndex].content = "✨ Image generated successfully!"
                        targetConversation.messages[lastIndex].generatedByProvider = imageProvider
                        targetConversation.messages[lastIndex].generatedByModel = imageModel

                        await MainActor.run {
                            chatModel.update(targetConversation)
                            if isCurrentlyViewed {
                                chatModel.current = targetConversation
                                scrollID = UUID()
                            }
                        }
                        // Success - no need to update bot output
                    } else {
                        print("⚠️ Cannot update message with remote URL: last message is user message")
                        // Don't update bot output
                    }
                } else {
                    print("⚠️ Cannot update message with remote URL: no target conversation")
                    // Don't update bot output
                }
            }
        } else {
            // Image generation failed - update conversation with error
            if let targetResult = getTargetConversation(conversationID: conversationID) {
                var targetConversation = targetResult.conversation
                if let lastMessage = targetConversation.messages.last, !lastMessage.isCurrentUser {
                    let lastIndex = targetConversation.messages.count - 1
                    let apiError = bot.selectedModelClient.lastImageGenerationError
                    let errorDetail = apiError != nil ? "\n\n\(apiError!)" : " Please check your internet connection and try again."
                    targetConversation.messages[lastIndex].content = "❌ Failed to generate image.\(errorDetail)"
                    targetConversation.messages[lastIndex].generatedByProvider = imageProvider
                    targetConversation.messages[lastIndex].generatedByModel = imageModel
                    await MainActor.run {
                        chatModel.update(targetConversation)
                        if targetResult.isCurrentlyViewed {
                            chatModel.current = targetConversation
                            scrollID = UUID()
                        }
                    }
                }
            }
        }

        // Set loading to false and clean up
        await MainActor.run {
            self.loading = false

            // CRITICAL: Remove conversation from loading set
            print("🟠 [IMAGE GEN] Removing conversation \(conversationID) from loading set...")
            self.conversationsLoading.remove(conversationID)
            print("🟢 ✅ [IMAGE GEN] Conversation \(conversationID) removed from loading set. Current set: \(self.conversationsLoading)")

            // Resume conversation mode if needed
            if self.voiceManager.conversationMode {
                self.voiceManager.resumeListeningInConversationMode()
            }
            
            
            #if os(iOS)
            updateIdleTimerState()
            #endif
        }
    }

    // MARK: - Video Generation
    private func handleVideoGeneration(_ prompt: String, conversationID: UUID, inputImageData: Data? = nil) async {
        // CRITICAL: Get the target conversation and use ITS settings
        guard let targetResult = getTargetConversation(conversationID: conversationID) else {
            print("⚠️ Cannot find target conversation for video generation")
            await MainActor.run {
                self.loading = false
            }
            return
        }

        var targetConversation = targetResult.conversation
        let conversationModel = targetConversation.selectedModel
        let conversationProvider = targetConversation.selectedProvider
        let isCurrentlyViewed = targetResult.isCurrentlyViewed

        print("🎬 ======== VIDEO GENERATION DEBUG ========")
        print("🎬 Conversation provider: \(conversationProvider.rawValue)")
        print("🎬 Conversation model: \(conversationModel)")
        print("🎬 ========================================")

        // Check if this is Grok video generation (grok-imagine-video, grok-imagine-video-1.5)
        if conversationProvider == .grok && conversationModel.hasPrefix("grok-imagine-video") {
            await handleGrokVideoGeneration(prompt: prompt, conversationID: conversationID, targetConversation: targetConversation, isCurrentlyViewed: isCurrentlyViewed, grokVideoModel: conversationModel, inputImageData: inputImageData)
            return
        }

        // Check if this is Gemini video generation (Omni Flash, or a legacy Veo id)
        if conversationProvider == .gemini && ModelSelectionHelper.isGeminiVideoModel(conversationModel) {
            await handleGeminiVideoGeneration(prompt: prompt, conversationID: conversationID, targetConversation: targetConversation, isCurrentlyViewed: isCurrentlyViewed, veoModel: conversationModel)
            return
        }

        // Nothing else makes video. OpenAI's Sora used to be the fallback
        // here until OpenAI shut the Videos API down on September 24, 2026.
        print("⚠️ \(conversationProvider.rawValue)/\(conversationModel) does not generate video")
        if let lastMessage = targetConversation.messages.last, !lastMessage.isCurrentUser {
            let lastIndex = targetConversation.messages.count - 1
            targetConversation.messages[lastIndex].videoGenerationStatus = .failed
            targetConversation.messages[lastIndex].content = String(localized: "⚠️ This model does not generate video. Choose Gemini Omni Flash or Grok Imagine Video.")
            await MainActor.run {
                chatModel.update(targetConversation)
                if isCurrentlyViewed {
                    chatModel.current = targetConversation
                    scrollID = UUID()
                }
            }
        }
        await MainActor.run {
            self.loading = false
            self.conversationsLoading.remove(conversationID)
            #if os(iOS)
            updateIdleTimerState()
            #endif
        }
    }

    private func handleGrokVideoGeneration(prompt: String, conversationID: UUID, targetConversation: Conversation, isCurrentlyViewed: Bool, grokVideoModel: String = "grok-imagine-video", inputImageData: Data? = nil) async {
        var targetConversation = targetConversation

        // Get Grok API key
        guard let apiKey = GrokCredentialResolver.bearerTokenSync(), !apiKey.isEmpty else {
            if let lastMessage = targetConversation.messages.last, !lastMessage.isCurrentUser {
                let lastIndex = targetConversation.messages.count - 1
                targetConversation.messages[lastIndex].content = "⚠️ Please configure Grok API key for video generation"
                await MainActor.run {
                    chatModel.update(targetConversation)
                    if isCurrentlyViewed {
                        chatModel.current = targetConversation
                        scrollID = UUID()
                    }
                    self.loading = false
                }
            }
            return
        }

        // Update message to show video generation is starting
        if let lastMessage = targetConversation.messages.last, !lastMessage.isCurrentUser {
            let lastIndex = targetConversation.messages.count - 1
            targetConversation.messages[lastIndex].content = "🎬 Generating video with Grok Imagine Video..."
            targetConversation.messages[lastIndex].videoGenerationStatus = .queued
            targetConversation.messages[lastIndex].videoGenerationProgress = 0

            await MainActor.run {
                chatModel.update(targetConversation)
                if isCurrentlyViewed {
                    chatModel.current = targetConversation
                    scrollID = UUID()
                }
            }
        }

        // Use passed-in image data or fall back to selectedImages
        var inputImage: Data? = inputImageData
        if inputImage == nil && !selectedImages.isEmpty {
            #if os(iOS)
            inputImage = selectedImages.first?.jpegDataUpright(compressionQuality: 0.9)
            #elseif os(macOS)
            if let tiffData = selectedImages.first?.tiffRepresentation,
               let bitmap = NSBitmapImageRep(data: tiffData) {
                inputImage = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.9])
            }
            #endif
        }

        let client = CloudModelClient()

        do {
            // Use the Grok video generation with polling
            let (videoData, _) = try await client.generateGrokVideoAndWait(
                prompt: prompt,
                apiKey: apiKey,
                model: grokVideoModel,
                duration: grokVideoDuration,
                aspectRatio: grokVideoAspectRatio,
                resolution: grokVideoResolution,
                inputImageData: inputImage,
                onProgress: { status in
                    Task { @MainActor in
                        if var targetConv = self.getTargetConversation(conversationID: conversationID)?.conversation {
                            if let lastMessage = targetConv.messages.last, !lastMessage.isCurrentUser {
                                let lastIndex = targetConv.messages.count - 1
                                targetConv.messages[lastIndex].videoGenerationStatus = .inProgress
                                targetConv.messages[lastIndex].content = "🎬 Generating video... (\(status))"
                                self.chatModel.update(targetConv)
                                if self.chatModel.current?.id == conversationID {
                                    self.chatModel.current = targetConv
                                }
                            }
                        }
                    }
                }
            )

            // Save video locally
            guard var targetConv = getTargetConversation(conversationID: conversationID)?.conversation else {
                print("⚠️ Cannot find target conversation for saving video")
                await MainActor.run { self.loading = false }
                return
            }
            let isPrivate = targetConv.isPrivate
            let isCurrentlyViewedNow = chatModel.current?.id == conversationID

            // Create GeneratedVideos directory
            let docsDir = iCloudManager.shared.getDocumentsDirectory()
            let videosDir = docsDir.appendingPathComponent(isPrivate ? "PrivateGeneratedVideos" : "GeneratedVideos")
            try FileManager.default.createDirectory(at: videosDir, withIntermediateDirectories: true)

            // Save video file
            let videoFilename = "\(UUID().uuidString).mp4"
            let videoURL = videosDir.appendingPathComponent(videoFilename)

            let finalVideoData: Data
            if isPrivate {
                finalVideoData = try EncryptionManager.shared.encrypt(videoData)
            } else {
                finalVideoData = videoData
            }
            try finalVideoData.write(to: videoURL, options: [.atomic, .completeFileProtection])
            AutoExporter.exportVideoInBackground(videoData, conversationID: conversationID)

            // Update message with video info
            if let lastMessage = targetConv.messages.last, !lastMessage.isCurrentUser {
                let lastIndex = targetConv.messages.count - 1
                targetConv.messages[lastIndex].videoFilename = videoFilename
                targetConv.messages[lastIndex].videoGenerationStatus = .completed
                targetConv.messages[lastIndex].videoGenerationProgress = 100
                targetConv.messages[lastIndex].content = "✨ Video generated successfully!"
                targetConv.messages[lastIndex].generatedByProvider = .grok
                targetConv.messages[lastIndex].generatedByModel = grokVideoModel

                await MainActor.run {
                    chatModel.update(targetConv)
                    if isCurrentlyViewedNow {
                        chatModel.current = targetConv
                        scrollID = UUID()
                    }
                }
            }

            print("🎬 Grok video saved to: \(videoFilename)")

        } catch {
            print("🔴 Grok video generation error: \(error)")
            // Update message with error
            if var targetConv = getTargetConversation(conversationID: conversationID)?.conversation {
                if let lastMessage = targetConv.messages.last, !lastMessage.isCurrentUser {
                    let lastIndex = targetConv.messages.count - 1
                    targetConv.messages[lastIndex].videoGenerationStatus = .failed
                    targetConv.messages[lastIndex].content = "❌ Video generation failed: \(error.localizedDescription)"
                    await MainActor.run {
                        chatModel.update(targetConv)
                        if chatModel.current?.id == conversationID {
                            chatModel.current = targetConv
                            scrollID = UUID()
                        }
                    }
                }
            }
        }

        // Clean up
        await MainActor.run {
            self.loading = false
            self.conversationsLoading.remove(conversationID)
            self.selectedImages = []

            if self.voiceManager.conversationMode {
                self.voiceManager.resumeListeningInConversationMode()
            }

            #if os(iOS)
            updateIdleTimerState()
            #endif
        }
    }

    private func handleGeminiVideoGeneration(prompt: String, conversationID: UUID, targetConversation: Conversation, isCurrentlyViewed: Bool, veoModel: String) async {
        var targetConversation = targetConversation

        // Get Gemini API key
        guard let apiKey = KeychainManager.shared.getString(forKey: KeychainManager.geminiAPIKey), !apiKey.isEmpty else {
            if let lastMessage = targetConversation.messages.last, !lastMessage.isCurrentUser {
                let lastIndex = targetConversation.messages.count - 1
                targetConversation.messages[lastIndex].content = "⚠️ Please configure Gemini API key for video generation"
                await MainActor.run {
                    chatModel.update(targetConversation)
                    if isCurrentlyViewed {
                        chatModel.current = targetConversation
                        scrollID = UUID()
                    }
                    self.loading = false
                }
            }
            return
        }

        // Get display name for the Veo model
        let modelDisplayName = ModelSelectionHelper.getDisplayName(for: veoModel, provider: .gemini)

        // Update message to show video generation is starting
        if let lastMessage = targetConversation.messages.last, !lastMessage.isCurrentUser {
            let lastIndex = targetConversation.messages.count - 1
            targetConversation.messages[lastIndex].content = "🎬 Generating video with \(modelDisplayName)..."
            targetConversation.messages[lastIndex].videoGenerationStatus = .queued
            targetConversation.messages[lastIndex].videoGenerationProgress = 0

            await MainActor.run {
                chatModel.update(targetConversation)
                if isCurrentlyViewed {
                    chatModel.current = targetConversation
                    scrollID = UUID()
                }
            }
        }

        // Get attached image for image-to-video if present
        var inputImage: Data? = nil
        if !selectedImages.isEmpty {
            #if os(iOS)
            inputImage = selectedImages.first?.jpegDataUpright(compressionQuality: 0.9)
            #elseif os(macOS)
            if let tiffData = selectedImages.first?.tiffRepresentation,
               let bitmap = NSBitmapImageRep(data: tiffData) {
                inputImage = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.9])
            }
            #endif
        }

        let client = CloudModelClient()

        do {
            // Use the Gemini Veo video generation with polling
            let videoData = try await client.generateGeminiVideoAndWait(
                prompt: prompt,
                model: veoModel,
                apiKey: apiKey,
                aspectRatio: veoAspectRatio,
                resolution: veoResolution,
                durationSeconds: veoDuration,
                inputImageData: inputImage,
                onProgress: { status in
                    Task { @MainActor in
                        if var targetConv = self.getTargetConversation(conversationID: conversationID)?.conversation {
                            if let lastMessage = targetConv.messages.last, !lastMessage.isCurrentUser {
                                let lastIndex = targetConv.messages.count - 1
                                targetConv.messages[lastIndex].videoGenerationStatus = .inProgress
                                targetConv.messages[lastIndex].content = "🎬 Generating video... (\(status))"
                                self.chatModel.update(targetConv)
                                if self.chatModel.current?.id == conversationID {
                                    self.chatModel.current = targetConv
                                }
                            }
                        }
                    }
                }
            )

            // Save video locally
            guard var targetConv = getTargetConversation(conversationID: conversationID)?.conversation else {
                print("⚠️ Cannot find target conversation for saving video")
                await MainActor.run { self.loading = false }
                return
            }
            let isPrivate = targetConv.isPrivate
            let isCurrentlyViewedNow = chatModel.current?.id == conversationID

            // Create GeneratedVideos directory
            let docsDir = iCloudManager.shared.getDocumentsDirectory()
            let videosDir = docsDir.appendingPathComponent(isPrivate ? "PrivateGeneratedVideos" : "GeneratedVideos")
            try FileManager.default.createDirectory(at: videosDir, withIntermediateDirectories: true)

            // Save video file
            let videoFilename = "\(UUID().uuidString).mp4"
            let videoURL = videosDir.appendingPathComponent(videoFilename)

            let finalVideoData: Data
            if isPrivate {
                finalVideoData = try EncryptionManager.shared.encrypt(videoData)
            } else {
                finalVideoData = videoData
            }
            try finalVideoData.write(to: videoURL, options: [.atomic, .completeFileProtection])
            AutoExporter.exportVideoInBackground(videoData, conversationID: conversationID)

            // Update message with video info
            if let lastMessage = targetConv.messages.last, !lastMessage.isCurrentUser {
                let lastIndex = targetConv.messages.count - 1
                targetConv.messages[lastIndex].videoFilename = videoFilename
                targetConv.messages[lastIndex].videoGenerationStatus = .completed
                targetConv.messages[lastIndex].videoGenerationProgress = 100
                targetConv.messages[lastIndex].content = "✨ Video generated successfully!"
                targetConv.messages[lastIndex].generatedByProvider = .gemini
                targetConv.messages[lastIndex].generatedByModel = veoModel

                await MainActor.run {
                    chatModel.update(targetConv)
                    if isCurrentlyViewedNow {
                        chatModel.current = targetConv
                        scrollID = UUID()
                    }
                }
            }

            print("🎬 Gemini Veo video saved to: \(videoFilename)")

        } catch {
            print("🔴 Gemini video generation error: \(error)")
            // Update message with error
            if var targetConv = getTargetConversation(conversationID: conversationID)?.conversation {
                if let lastMessage = targetConv.messages.last, !lastMessage.isCurrentUser {
                    let lastIndex = targetConv.messages.count - 1
                    targetConv.messages[lastIndex].videoGenerationStatus = .failed
                    targetConv.messages[lastIndex].content = "❌ Video generation failed: \(error.localizedDescription)"

                    await MainActor.run {
                        chatModel.update(targetConv)
                        if chatModel.current?.id == conversationID {
                            chatModel.current = targetConv
                        }
                    }
                }
            }
        }

        // Clean up
        await MainActor.run {
            self.loading = false
            self.conversationsLoading.remove(conversationID)
            self.selectedImages = []

            if self.voiceManager.conversationMode {
                self.voiceManager.resumeListeningInConversationMode()
            }

            #if os(iOS)
            updateIdleTimerState()
            #endif
        }
    }

    private func handleTextGeneration(_ prompt: String, with images: Any, conversationID: UUID) async {
        var finalPrompt = prompt

        // Inject Code Session tool definitions when Code Mode is active.
        // Cross-platform: iOS catalog omits shell/LSP and leads with a native-tools banner.
        if codeSessionManager.isActive {
            let codeSession = codeSessionManager
            let toolPrompt = codeSession.getSystemPromptAddition()
            if !toolPrompt.isEmpty {
                // Check if tool instructions are already in the conversation history
                let conversationBot = await MainActor.run(body: { conversationBots[conversationID] })
                let historyAlreadyHasTools = conversationBot?.history.contains(where: {
                    $0.content.contains("read_file") && $0.content.contains("write_file")
                        && ($0.content.contains("Tool Usage Format") || $0.content.contains("Tool calling (native)"))
                }) ?? false

                if !historyAlreadyHasTools {
                    // First message with code mode — prepend full tool definitions
                    finalPrompt = toolPrompt + "\n\n" + finalPrompt
                    print("🛠️ Injected Code Session tool definitions into prompt")
                }
            }
        }

        // Songs: when Suno is connected, tell the assistant once per conversation how
        // to propose one. The person still taps Make, and agrees to the credits.
        if SoundboardModel.shared.sunoIsReady,
           let bot = await MainActor.run(body: { conversationBots[conversationID] }) {
            let hinted = bot.history.contains { $0.content.contains("[Soundboard]") }
            if !hinted { finalPrompt = SongProposal.assistantHint + "\n\n" + finalPrompt }
        }

        // Add document contents to the prompt if any are attached
        if !attachedDocumentContents.isEmpty {
            var documentContext = "\n\nAttached documents:\n"
            for document in attachedDocumentContents {
                documentContext += "\n--- File: \(document.name) ---\n"
                documentContext += document.content
                documentContext += "\n--- End of \(document.name) ---\n"
            }
            finalPrompt += documentContext
        }

        // Get the conversation-specific bot for this execution
        guard let conversationBot = await MainActor.run(body: { conversationBots[conversationID] }) else {
            print("❌ ERROR: No bot found for conversation \(conversationID)")
            await MainActor.run {
                self.loading = false
            }
            return
        }

        print("🤖 Using conversation-specific bot for conversation: \(conversationID)")
        print("🤖 Bot settings - useSelectedModel: \(conversationBot.useSelectedModel), provider: \(conversationBot.selectedCloudProvider.rawValue)")

        #if os(iOS)
        if let imageArray = images as? [UIImage] {
            print("🤖 Calling bot.respond() with \(imageArray.count) images, isUsingSpeech: \(voiceManager.conversationMode)")
            await conversationBot.respond(to: finalPrompt, with: imageArray, isUsingSpeech: voiceManager.conversationMode, conversationID: conversationID)
        } else {
            print("🤖 Calling bot.respond() with no images, isUsingSpeech: \(voiceManager.conversationMode)")
            await conversationBot.respond(to: finalPrompt, with: [], isUsingSpeech: voiceManager.conversationMode, conversationID: conversationID)
        }
        #else
        if let imageArray = images as? [NSImage] {
            print("🤖 Calling bot.respond() with \(imageArray.count) images")
            await conversationBot.respond(to: finalPrompt, with: imageArray, conversationID: conversationID)
        } else {
            print("🤖 Calling bot.respond() with no images")
            await conversationBot.respond(to: finalPrompt, with: [], conversationID: conversationID)
        }
        #endif

        print("🤖 Bot.respond() completed. Bot.response length: \(conversationBot.response.count)")
        print("🤖 Bot.response preview: '\(conversationBot.response.prefix(100))'")
        print("🤖 Bot.selectedModelClient.output length: \(conversationBot.selectedModelClient.output.count)")
        print("🤖 Bot.selectedModelClient.output preview: '\(conversationBot.selectedModelClient.output.prefix(100))'")

        // Handle the response directly for this conversation
        await handleBotResponseForConversation(conversationID: conversationID, bot: conversationBot)

        // Clear attached documents after sending
        await MainActor.run {
            self.attachedDocumentContents = []
            self.attachedDocumentURLs = []
        }
    }
    
    /// - Parameter conversationID: The conversation the text answers, when known.
    func speak(conversationID: UUID? = nil) {
        guard !spokenText.isEmpty else { return }

        // Dedupe here rather than at the call sites. Two completion handlers
        // flush TTS — the streaming path (which speaks sentence by sentence and
        // then zeroes spokenWordCount) and resetStateAfterBotFinishes (which
        // flushes dropFirst(spokenWordCount), i.e. EVERYTHING once the counter
        // has been zeroed). Guarding one of them was not enough: which path runs
        // depends on the respond() variant, so the whole reply still got read a
        // second time. Comparing against what has actually been voiced works
        // regardless of the route taken.
        guard let toSay = ChatSendPolicy.textToSpeak(spokenText, alreadySaid: spokenAccumulated) else {
            spokenText = ""
            return
        }
        spokenText = toSay

        spokenAccumulated += (spokenAccumulated.isEmpty ? "" : " ") + spokenText
        isTTSSpeaking = true
        // Either one being private keeps the text on the device: the reply's own
        // conversation, or the one on screen when the reply's is not known.
        let isPrivate = chatModel.current?.isPrivate == true
            || chatModel.privateConversations.contains { $0.id == conversationID }
        speechManager.speak(spokenText, isPrivate: isPrivate)
        spokenText = ""
    }

    
    private func containsInappropriateContent(_ text: String) -> Bool {
        ChatSendPolicy.containsInappropriateContent(text)
    }
    
    enum ImageDetectionResult {
        case none           // Not an image generation request
        case modelBased     // User explicitly selected an image model
        case keywordBased   // Detected via keywords (needs confirmation)
    }

    private func detectImageGenerationType(_ text: String, conversation: Conversation) -> ImageDetectionResult {
        // CRITICAL: Use CONVERSATION-SPECIFIC settings, never global settings
        ChatSendPolicy.imageGenerationType(
            text,
            provider: conversation.selectedProvider,
            model: conversation.selectedModel,
            codeModeActive: codeSessionManager.isActive
        )
    }

    private func isImageGenerationRequest(_ text: String, conversation: Conversation) -> Bool {
        return detectImageGenerationType(text, conversation: conversation) != .none
    }

    private func isVideoGenerationRequest(_ text: String, conversation: Conversation) -> Bool {
        // CRITICAL: Use CONVERSATION-SPECIFIC settings, never global settings
        ChatSendPolicy.isVideoGenerationRequest(
            provider: conversation.selectedProvider, model: conversation.selectedModel
        )
    }

    /// Refresh the model list from the user's OpenAI-compatible endpoint.
    /// Caches the result so Shortcuts, the watch catalog and remote dispatch
    /// see the same list without each having to hit the server.
    private func fetchCustomEndpointModels() async {
        CustomEndpointRegistry.migrateSingleEndpointIfNeeded()
        guard CustomEndpointSettings.isConfigured else {
            await MainActor.run {
                if !availableCustomEndpointModels.isEmpty { availableCustomEndpointModels = [] }
                if !customEndpoints.isEmpty { customEndpoints = [] }
            }
            return
        }

        // Probe EVERY configured endpoint, off the main actor: this is on a 60s
        // refresh timer and touches the Keychain (synchronous XPC) plus the
        // network for each one.
        let configured = CustomEndpointRegistry.endpoints.filter(\.isConfigured)
        let probed: [CustomEndpoint] = await Task.detached(priority: .utility) {
            var updated: [CustomEndpoint] = []
            for var endpoint in configured {
                let found = await CloudModelClient().fetchOpenAICompatibleModels(
                    baseURL: endpoint.baseURL,
                    apiKey: CustomEndpointRegistry.apiKey(for: endpoint)
                )
                // Keep the last good list when a server is momentarily down,
                // so its models don't vanish from the picker mid-session.
                if !found.isEmpty { endpoint.cachedModels = found }
                updated.append(endpoint)
            }
            return updated
        }.value

        for endpoint in probed { CustomEndpointRegistry.upsert(endpoint) }
        let models = CustomEndpointRegistry.allComposedModelIDs()

        await MainActor.run {
            if availableCustomEndpointModels != models {
                availableCustomEndpointModels = models
            }
            if customEndpoints != probed {
                customEndpoints = probed
            }
            if !models.isEmpty {
                // Adopt a model when none is chosen, or when the chosen one is
                // no longer served (LM Studio users swap loaded models often).
                if selectedCustomEndpointModel.isEmpty || !models.contains(selectedCustomEndpointModel) {
                    selectedCustomEndpointModel = models[0]
                }
            }
        }
    }

    private func fetchOllamaModels() async {
        let baseURL = UserDefaults.standard.string(forKey: "Ollama_Base_URL") ?? ""
        guard !baseURL.isEmpty else { return }

        let client = CloudModelClient()
        let models = await client.fetchOllamaModels(baseURL: baseURL)

        await MainActor.run {
            // Only update if changed to avoid unnecessary re-renders (dismisses open menus)
            if availableOllamaModels != models {
                availableOllamaModels = models
            }
            if !models.isEmpty && selectedOllamaModel.isEmpty {
                selectedOllamaModel = models[0]
            }
        }
    }

    /// Submits one prompt and waits for it to actually finish.
    ///
    /// A refusal is almost always transient — the conversation's previous run
    /// hasn't finished clearing its loading flag yet — so it retries briefly
    /// rather than treating it as fatal. Killing a 24-prompt batch because one
    /// submit landed a few hundred milliseconds early is not acceptable.
    private func runBatchPrompt(
        _ prompt: String,
        provider: ModelProvider,
        model: String,
        conversationID: UUID,
        forceImageGeneration: Bool = false,
        negativePrompt: String? = nil,
        imageData: [Data]? = nil
    ) async -> Bool {
        // Never submit while this conversation is still busy. executeQuery
        // refuses an overlapping run outright ("already-loading"), and the log
        // showed a batch burning through its whole permutation list doing
        // exactly that — granted the slot, then refusing its own next prompt
        // every 0.7s. Waiting here is the difference between a queue and a spin.
        var waited: TimeInterval = 0
        var loggedWait = false
        while await MainActor.run(body: { conversationsLoading.contains(conversationID) }) {
            if !loggedWait {
                loggedWait = true
                convoStoreLog.notice("BATCH-WAIT conv=\(conversationID.uuidString.prefix(8), privacy: .public) — busy, holding submit")
                // Also to the file log: the unified log has repeatedly come
                // back empty for this subsystem when diagnosing queue reports,
                // and this line is the one that says WHY a conversation never
                // reached the scheduler.
                DispatchDiagnosticLog.log("BATCH-WAIT conv=\(conversationID.uuidString.prefix(8)) — conversation still marked in-flight, holding submit")
            }
            if Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 250_000_000)
            waited += 0.25
            // A run legitimately takes minutes when queued behind other
            // conversations; only bail if it's clearly never going to clear.
            if waited > 1_800 {
                print("⚠️ Conversation \(conversationID) never cleared its loading flag after 30m")
                return false
            }
        }

        for attempt in 1...4 {
            let started: Bool = await withCheckedContinuation { continuation in
                Task { @MainActor in
                    var resumed = false
                    executeQuery(
                        message: prompt,
                        overrideProvider: provider,
                        overrideModel: model,
                        imageData: imageData,
                        forceImageGeneration: forceImageGeneration,
                        targetConversationID: conversationID,
                        negativePromptOverride: negativePrompt
                    ) { didStart in
                        guard !resumed else { return }
                        resumed = true
                        continuation.resume(returning: didStart)
                    }
                }
            }
            if started { return true }
            convoStoreLog.notice("BATCH-REFUSED conv=\(conversationID.uuidString.prefix(8), privacy: .public) attempt=\(attempt, privacy: .public)/4")
            print("⏳ Prompt was refused (attempt \(attempt)/4) — retrying shortly")
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        return false
    }

    /// True while a conversation still has a prompt in flight — running, or
    /// waiting its turn on a shared backend.
    ///
    /// The template loops used to decide this from `conversationsLoading` alone,
    /// with a 2.5s window to appear. That was fine when a conversation either
    /// started immediately or had been refused, but with the fair scheduler a
    /// run legitimately sits queued behind other conversations for minutes, and
    /// the loop read that as "rejected" and raced on to the next permutation.
    @MainActor
    private func hasWorkInFlight(_ conversationID: UUID, provider: ModelProvider) -> Bool {
        if conversationsLoading.contains(conversationID) { return true }
        let status = LocalRunScheduler.shared.status(provider: provider, conversationID: conversationID)
        return status.isRunning || status.positionInLine > 0
    }

    private func ordinal(_ value: Int) -> String { ChatPresentation.ordinal(value) }

    /// Seconds left in a local template run.
    ///
    /// When the backend is shared, the scheduler's estimate wins — it counts the
    /// turns other conversations take between ours, which is the difference
    /// between "12 runs left" and "12 runs left while two other conversations
    /// each take a turn in between". Otherwise fall back to our own average.
    private func templateETA(
        conversationID: UUID,
        progress: (current: Int, total: Int),
        now: Date
    ) -> TimeInterval? {
        if let conversation = chatModel.current,
           conversation.id == conversationID,
           let shared = runScheduler.estimatedCompletion(
                provider: conversation.selectedProvider,
                conversationID: conversationID
           ) {
            return shared
        }

        return ChatPresentation.templateETA(
            current: progress.current, total: progress.total,
            startedAt: templateRunStartedAt[conversationID], now: now)
    }

    /// Runs whatever is in the input box `count` times, before it has ever been
    /// sent. A templated prompt repeats the entire permutation set; a plain one
    /// goes through the existing repeat path.
    private func startRepeatFromInput(count: Int) {
        let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, count > 1 else { return }

        // Remote dispatch already expands templates and multiplies by the repeat
        // count on the sending side, so hand it the raw text and let it do both.
        if chatModel.current?.remoteDispatchIsSticky == true,
           let targetDeviceID = chatModel.current?.remoteDispatchTargetDeviceID {
            let modelInfo = getCurrentModelInfo()
            queuePromptForRemoteDispatch(
                deviceID: targetDeviceID,
                executionType: .repeat,
                repeatCount: count,
                modelProvider: modelInfo.provider.rawValue,
                modelID: modelInfo.model,
                workspacePath: chatModel.current?.remoteDispatchWorkspacePath
            )
            return
        }

        if PromptTemplateParser.isTemplatedPrompt(text) {
            // Let the normal template flow build the permutations and show the
            // confirmation, but with the repeat factor already applied.
            pendingTemplateRepeatCount = count
            queryLLM()
            return
        }

        repeatPromptMessage = Message(content: text, isCurrentUser: true)
        inputText = ""
        repeatPrompt(count: count)
    }

    /// The conversation whose in-flight preview belongs to this message — the
    /// trailing assistant message, and only while it has no image yet.
    ///
    /// Returns an id rather than the image: MessageView subscribes to the
    /// progress store itself, so a new preview repaints one bubble instead of
    /// invalidating the whole chat.
    private func livePreviewConversationID(for message: Message, in messages: [Message]) -> UUID? {
        guard let conversationID = chatModel.current?.id else { return nil }
        return ChatPresentation.livePreviewConversationID(
            message: message, in: messages, conversationID: conversationID,
            hasRemoteProgress: ImageProgressSync.shared.remote[conversationID] != nil
        )
    }

    /// True when the selected Draw Things model produces frames rather than a
    /// single image, which is what gates the video controls.
    private var selectedDrawThingsModelIsVideo: Bool {
        availableDrawThingsModels.first { $0.file == selectedDrawThingsModel }?.isVideo ?? false
    }

    /// The published configuration for the selected model, when Ari knows it.
    private var selectedDrawThingsProfile: DrawThingsModelProfile? {
        DrawThingsModelProfiles.profile(
            for: availableDrawThingsModels.first { $0.file == selectedDrawThingsModel }
        )
    }

    /// "33 frames · 1.4s" — a frame count means nothing without the rate.
    private func drawThingsClipLength(_ frames: Int, fps: Int) -> String {
        ChatPresentation.clipLength(frames, fps: fps)
    }

    /// One line describing what the profile will actually do, so the settings
    /// menu isn't silent about the values it is choosing.
    private func drawThingsProfileSummary(_ profile: DrawThingsModelProfile) -> String {
        let aspect = DrawThingsAspect(rawValue: dtAspect) ?? profile.defaultAspect
        let size = profile.size(for: aspect)
        var parts = ["\(size.width)×\(size.height)", "\(profile.steps) steps"]
        if profile.isVideo {
            let frames = profile.nearestFrameCount(to: dtNumFrames > 1 ? dtNumFrames : profile.defaultFrames)
            parts.insert("\(frames) frames at \(profile.framesPerSecond) fps", at: 0)
        }
        return parts.joined(separator: " · ")
    }


    /// Conversations whose prompts are being executed on another device, so we
    /// poll for their progress rather than showing a bare queue position.
    @MainActor
    /// Opens the viewfinder: a window on the Mac, the whole screen on iOS.
    private func presentLiveLook() {
        #if os(macOS)
        openWindow(id: LiveLookCoordinator.windowID)
        #else
        showingLiveCamera = true
        #endif
    }

    private func presentFilms() {
        guard AriSuite.shared.require(.filmStudio) else { return }
        #if os(macOS)
        openWindow(id: FilmStudioWindow.windowID)
        #else
        showingStoryboards = true
        #endif
    }

    private func presentSoundboard() {
        guard AriSuite.shared.require(.soundboard) else { return }
        #if os(macOS)
        openWindow(id: SoundboardWindow.windowID)
        #else
        showingSoundboard = true
        #endif
    }

    /// Opens the picture editor with nothing in it, so it can be reached
    /// without first having a picture to right-click. It offers to open one.
    private func presentPhotoStudio() {
        #if os(macOS)
        openWindow(id: PhotoStudioWindow.windowID)
        #else
        showingPhotoStudio = true
        #endif
    }

    /// Whether a reply is in flight, which is what paces the camera's loop.
    private var isAnsweringNow: Bool {
        loading || (chatModel.current.map { conversationBots[$0.id]?.working ?? false } ?? false)
    }

    /// The most recent thing the assistant said, for the camera's caption.
    private var latestAssistantReply: String? {
        guard let message = chatModel.current?.messages.last(where: { !$0.isCurrentUser }) else {
            return nil
        }
        let text = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Sends a camera frame and a question through the ordinary chat path.
    ///
    /// Deliberately not a second route to the models: attaching the frame the
    /// way the image picker does and calling `queryLLM()` means the camera
    /// inherits the selected provider, the conversation's history, spoken
    /// replies and everything else, and none of it has to be repeated here.
    private func askAboutFrame(_ frame: CGImage, question: String) {
        #if os(macOS)
        let attachment = NSImage(
            cgImage: frame, size: NSSize(width: frame.width, height: frame.height)
        )
        #else
        let attachment = UIImage(cgImage: frame)
        #endif
        selectedImages = [attachment]
        inputText = question
        queryLLM()
    }

    private func refreshImageProgressWatch() {
        let remoteConversations = Set(
            dispatchProcessor.queueItems
                .filter { $0.status == .processing || $0.status == .assigned }
                .filter { $0.assignedDeviceID != nil && $0.assignedDeviceID != DeviceIdentification.deviceID }
                .compactMap(\.conversationID)
        )
        ImageProgressSync.shared.watch(remoteConversations)
    }

    /// Mirrors a Draw Things progress event into the placeholder assistant
    /// message so the user sees the step count and ETA rather than a spinner.
    @MainActor
    private func updateDrawThingsProgress(_ progress: DrawThingsProgress, conversationID: UUID) {
        DrawThingsProgressStore.shared.update(
            progress.stage == .finished ? nil : progress,
            for: conversationID
        )

        // Mirror it to iCloud so the device that dispatched this prompt can show
        // the same preview and ETA instead of just a queue position.
        let target = getTargetConversation(conversationID: conversationID)
        if progress.stage == .finished {
            ImageProgressSync.shared.finish(conversationID: conversationID)
        } else {
            ImageProgressSync.shared.publish(
                progress,
                conversationID: conversationID,
                isPrivate: target?.conversation.isPrivate ?? false
            )
        }

        // The progress text is NOT written into the message any more.
        //
        // It used to rewrite the placeholder assistant message and reassign
        // `chatModel.current` on every sampling step — twenty times an image —
        // so the model itself republished continuously, ChatView rebuilt, and
        // the media gallery was torn down and reloaded with it. Isolating the
        // views could never fix that while the model changed underneath them.
        //
        // `DrawThingsProgressStore` already holds this, and only
        // `LiveGenerationPreview` observes it, so the status renders next to
        // the preview and nothing else in the conversation is touched.
    }

    private func fetchDrawThingsModels() async {
        let client = CloudModelClient()
        guard let catalog = try? await client.fetchDrawThingsCatalog() else { return }
        let models = catalog.models

        await MainActor.run {
            // Only update if changed to avoid unnecessary re-renders (dismisses open menus)
            if availableDrawThingsModels != models {
                availableDrawThingsModels = models
            }
            guard let first = models.first else { return }
            // Older builds stored the display name here; re-point it at the file.
            if let resolved = catalog.resolve(selectedDrawThingsModel), resolved.file != selectedDrawThingsModel {
                selectedDrawThingsModel = resolved.file
                UserDefaults.standard.set(resolved.file, forKey: "SelectedDrawThingsModel")
            } else if selectedDrawThingsModel.isEmpty {
                selectedDrawThingsModel = first.file
                UserDefaults.standard.set(first.file, forKey: "SelectedDrawThingsModel")
            }
        }
    }

    private func refreshAllModels() async {
        // Prevent concurrent refreshes
        guard !isRefreshingModels else { return }

        // Track refresh state without triggering re-render if possible
        isRefreshingModels = true

        defer {
            Task { @MainActor in
                self.isRefreshingModels = false
            }
        }

        // Refresh all model lists concurrently
        async let ollamaTask: () = fetchOllamaModels()
        async let customEndpointTask: () = fetchCustomEndpointModels()
        async let drawThingsTask: () = fetchDrawThingsModels()
        async let bedrockTask: () = fetchBedrockModels()

        // Also refresh downloaded models (only update if changed)
        await MainActor.run {
            let newDownloaded = getDownloadedModels()
            if downloadedModels != newDownloaded {
                downloadedModels = newDownloaded
            }
        }

        // Wait for all tasks to complete
        await ollamaTask
        await customEndpointTask
        await drawThingsTask
        await bedrockTask
    }

    private func fetchBedrockModels() async {
        // Bedrock is asked what it serves; the answer lives in
        // BedrockModelCatalog, which Shortcuts, the watch catalog and remote
        // dispatch read too. A failed fetch keeps the last good list.
        await BedrockModelCatalog.refresh()
        let models = BedrockModelInfo.availableModels
        await MainActor.run {
            if availableBedrockModels != models {
                availableBedrockModels = models
            }
        }
    }
    
    private func getCurrentModelName() -> String {
        // Screenshot mode never shows the owner's real provider/model — the Mac
        // rig runs the real app in the real container. Always Apple Intelligence.
        // A picture conversation shows its picture model, not the text model
        // it isn't using. (Before the screenshot pin: only a picture model
        // chosen in that very session can be here, never the owner's provider.)
        if let picture = chatModel.current?.picturesOnlyModelID {
            return String(localized: "Picture: \(PictureConversationRouter.displayName(for: picture))")
        }
        if AriScreenshotMode.isActive { return "Apple Intelligence" }
        guard let currentConv = chatModel.current else {
            // Fallback to global settings if no conversation
            return useSelectedModel ? String(localized: "Cloud") : String(localized: "Local")
        }

        // CRITICAL: Determine if conversation has active queue
        // If idle, show GLOBAL settings (what WILL be used for next query, since queryLLM syncs global→conversation)
        // If active, show CONVERSATION settings (what queue is CURRENTLY using)
        let hasActiveQueue = chatModel.templateExecutionProgress[currentConv.id] != nil ||
                             chatModel.repeatExecutionProgress[currentConv.id] != nil
        let isBotGenerating = conversationsLoading.contains(currentConv.id)
        let isIdle = !hasActiveQueue && !isBotGenerating

        let provider: ModelProvider
        let model: String

        if isIdle {
            // Idle conversation: Show global settings (what WILL be used for next query)
            // This matches the behavior in queryLLM where global settings sync to conversation
            provider = useSelectedModel ? selectedCloudProvider : .local
            model = switch provider {
            case .openai: selectedOpenAIModel
            case .grok: selectedGrokModel
            case .anthropic: selectedAnthropicModel
            case .claudeAgent: selectedClaudeAgentModel
            case .gemini: selectedGeminiModel
            case .ollama: selectedOllamaModel
            case .openAICompatible: selectedCustomEndpointModel
            case .drawThings: selectedDrawThingsModel
            case .comfyUI: selectedComfyUIModel
            case .localAI: selectedLocalAIModel
            case .bedrock: selectedBedrockModel
            case .appleIntelligence: "Apple Intelligence"
            case .local: selectedLocalModel
            }
        } else {
            // Active queue: Show conversation settings (what queue is CURRENTLY using)
            provider = currentConv.selectedProvider
            model = currentConv.selectedModel
        }

        // For auto-select, use global settings since conversations don't store this
        // But only show auto-select label when conversation is idle
        let shouldUseAutoSelect: Bool
        if isIdle {
            // Only show auto-select when idle
            switch provider {
            case .openai:
                shouldUseAutoSelect = autoSelectOpenAI
            case .grok:
                shouldUseAutoSelect = autoSelectGrok
            case .anthropic:
                shouldUseAutoSelect = autoSelectAnthropic
            case .claudeAgent:
                shouldUseAutoSelect = autoSelectClaudeAgent
            case .gemini:
                shouldUseAutoSelect = autoSelectGemini
            default:
                shouldUseAutoSelect = false
            }
        } else {
            // Don't show auto-select during queue execution for clarity
            shouldUseAutoSelect = false
        }

        // Display logic based on provider and auto-select
        switch provider {
        case .openai:
            if shouldUseAutoSelect {
                let suggestedModel = ModelSelectionHelper.selectOptimalModel(for: inputText, provider: .openai)
                return String(localized: "OpenAI: Auto (\(ModelSelectionHelper.getDisplayName(for: suggestedModel, provider: .openai)))")
            }
            return "OpenAI: \(ModelSelectionHelper.getDisplayName(for: model, provider: .openai))"
        case .grok:
            if shouldUseAutoSelect {
                let suggestedModel = ModelSelectionHelper.selectOptimalModel(for: inputText, provider: .grok)
                return String(localized: "Grok: Auto (\(ModelSelectionHelper.getDisplayName(for: suggestedModel, provider: .grok)))")
            }
            return "Grok: \(ModelSelectionHelper.getDisplayName(for: model, provider: .grok))"
        case .anthropic:
            if shouldUseAutoSelect {
                let suggestedModel = ModelSelectionHelper.selectOptimalModel(for: inputText, provider: .anthropic)
                return String(localized: "Anthropic: Auto (\(ModelSelectionHelper.getDisplayName(for: suggestedModel, provider: .anthropic)))")
            }
            return "Anthropic: \(ModelSelectionHelper.getDisplayName(for: model, provider: .anthropic))"
        case .claudeAgent:
            if shouldUseAutoSelect {
                let suggestedModel = ModelSelectionHelper.selectOptimalModel(for: inputText, provider: .claudeAgent)
                return String(localized: "Claude Agent: Auto (\(ModelSelectionHelper.getDisplayName(for: suggestedModel, provider: .claudeAgent)))")
            }
            return "Claude Agent: \(ModelSelectionHelper.getDisplayName(for: model, provider: .claudeAgent))"
        case .gemini:
            if shouldUseAutoSelect {
                let suggestedModel = ModelSelectionHelper.selectOptimalModel(for: inputText, provider: .gemini)
                return String(localized: "Gemini: Auto (\(ModelSelectionHelper.getDisplayName(for: suggestedModel, provider: .gemini)))")
            }
            return "Gemini: \(ModelSelectionHelper.getDisplayName(for: model, provider: .gemini))"
        case .appleIntelligence:
            return "Apple Intelligence"
        case .ollama:
            return "Ollama: \(model)"
        case .openAICompatible:
            return "\(CustomEndpointSettings.displayLabel): \(model)"
        case .local:
            return String(localized: "Local: \(getLocalModelDisplayName(model))")
        case .drawThings:
            return "Draw Things: \(model)"
        case .comfyUI:
            return "ComfyUI: \(ComfyUISettings.displayName(for: model))"
        case .localAI:
            return "LocalAI: \(model)"
        case .bedrock:
            return "Bedrock: \(model)"
        }
    }

    private func getLocalModelDisplayName(_ modelFilename: String) -> String {
        ChatPresentation.localModelDisplayName(modelFilename)
    }
    
    private func getCurrentModelIcon() -> String {
        // Screenshot mode never shows the owner's real provider/model — the Mac
        // rig runs the real app in the real container. Always Apple Intelligence.
        if chatModel.current?.makesPictures == true { return "photo" }
        if AriScreenshotMode.isActive { return "apple.intelligence" }
        guard let currentConv = chatModel.current else {
            return useSelectedModel ? "cloud" : "desktopcomputer"
        }

        // Determine if conversation is active (same logic as getCurrentModelName)
        let hasActiveQueue = chatModel.templateExecutionProgress[currentConv.id] != nil ||
                             chatModel.repeatExecutionProgress[currentConv.id] != nil
        let isBotGenerating = conversationsLoading.contains(currentConv.id)
        let isIdle = !hasActiveQueue && !isBotGenerating

        let provider: ModelProvider
        if isIdle {
            // Idle: show global settings (what WILL be used)
            provider = useSelectedModel ? selectedCloudProvider : .local
        } else {
            // Active: show conversation settings (what IS being used)
            provider = currentConv.selectedProvider
        }

        switch provider {
        case .openai:
            return "cloud"
        case .grok:
            return "bolt.fill"
        case .anthropic:
            return "brain.head.profile"
        case .claudeAgent:
            return "terminal.fill"
        case .gemini:
            return "sparkles"
        case .ollama, .openAICompatible:
            return "server.rack"
        case .appleIntelligence:
            return "apple.intelligence"
        case .local:
            return "desktopcomputer"
        case .drawThings:
            return "paintbrush.fill"
        case .comfyUI:
            return "point.3.filled.connected.trianglepath.dotted"
        case .localAI:
            return "cpu"
        case .bedrock:
            return "cloud.fill"
        }
    }

    private func getCurrentModelColor() -> Color {
        // Screenshot mode never shows the owner's real provider/model — the Mac
        // rig runs the real app in the real container. Always Apple Intelligence.
        if chatModel.current?.makesPictures == true { return .pink }
        if AriScreenshotMode.isActive { return .indigo }
        guard let currentConv = chatModel.current else {
            return useSelectedModel ? .green : .gray
        }

        // Determine if conversation is active (same logic as getCurrentModelName)
        let hasActiveQueue = chatModel.templateExecutionProgress[currentConv.id] != nil ||
                             chatModel.repeatExecutionProgress[currentConv.id] != nil
        let isBotGenerating = conversationsLoading.contains(currentConv.id)
        let isIdle = !hasActiveQueue && !isBotGenerating

        let provider: ModelProvider
        if isIdle {
            // Idle: show global settings (what WILL be used)
            provider = useSelectedModel ? selectedCloudProvider : .local
        } else {
            // Active: show conversation settings (what IS being used)
            provider = currentConv.selectedProvider
        }

        switch provider {
        case .openai:
            return .green
        case .grok:
            return .purple
        case .anthropic:
            return .orange
        case .claudeAgent:
            return .teal
        case .gemini:
            return .blue
        case .ollama:
            return .cyan
        case .openAICompatible:
            return .purple
        case .appleIntelligence:
            return .indigo
        case .local:
            return .gray
        case .drawThings:
            return .pink
        case .comfyUI:
            return .orange
        case .localAI:
            return .teal
        case .bedrock:
            return .orange
        }
    }
    
    private func getConversationTitle(_ conversation: Conversation) -> String {
        ChatPresentation.conversationTitle(conversation)
    }

    /// Conversation opened from Spotlight / OpenConversation intent —
    /// ChatModel already selected it; mirror the conversationRow tap work
    /// (history sync, close drawer, clear unread badge).
    private func handleExternalConversationOpen() {
        bot.history = chatModel.current?.history ?? []
        isDrawerOpen = false
        if let current = chatModel.current, current.hasUnreadMessages {
            clearUnreadMessages(for: current.id)
        }
    }

    private func clearUnreadMessages(for conversationID: UUID) {
        // Clear unread flag in regular conversations
        if let index = chatModel.conversations.firstIndex(where: { $0.id == conversationID }) {
            chatModel.conversations[index].hasUnreadMessages = false
            chatModel.objectWillChange.send()
        }
        // Clear unread flag in private conversations
        else if let index = chatModel.privateConversations.firstIndex(where: { $0.id == conversationID }) {
            chatModel.privateConversations[index].hasUnreadMessages = false
            chatModel.objectWillChange.send()
        }
    }

    #if os(iOS)
    // MARK: - Attachment Storage Functions
    
    private func saveUserImage(_ image: UIImage) async -> String? {
        let isPrivate = chatModel.current?.isPrivate ?? false
        do {
            return try await ImageEncryptionHelper.shared.saveUserImage(image, isPrivate: isPrivate)
        } catch {
            print("Failed to save user image: \(error)")
            return nil
        }
    }

    private func saveUserImages(_ images: [UIImage]) async -> [String] {
        let isPrivate = chatModel.current?.isPrivate ?? false
        do {
            return try await ImageEncryptionHelper.shared.saveUserImages(images, isPrivate: isPrivate)
        } catch {
            print("Failed to save user images: \(error)")
            return []
        }
    }


    private func cleanupConversationAttachments(_ conversation: Conversation) {
        // Clean up all attachments for a conversation
        for message in conversation.messages {
            // Clean up user images
            if let userImageURL = message.userImageURL {
                try? FileManager.default.removeItem(at: userImageURL)
            }
            
            // Clean up attached documents
            if let documentURLs = message.attachedDocumentURLs {
                for url in documentURLs {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            
            // Clean up AI-generated images
            if let imageURL = message.imageURL, !imageURL.absoluteString.contains("http") {
                try? FileManager.default.removeItem(at: imageURL)
            }
        }
    }
    #endif
    
    // MARK: - Cross-platform Helper Functions
    private func getDocumentsDirectory() -> URL {
        // Use iCloud Documents if available, otherwise local documents
        // Specify the correct container identifier
        if let iCloudURL = FileManager.default.url(forUbiquityContainerIdentifier: "iCloud.Ari")?.appendingPathComponent("Documents") {
            // Ensure iCloud Documents directory exists
            do {
                try FileManager.default.createDirectory(at: iCloudURL, withIntermediateDirectories: true, attributes: nil)
            } catch {
                print("Failed to create iCloud Documents directory: \(error)")
            }
            return iCloudURL
        } else {
            // Fall back to local documents
            print("iCloud container not available, using local documents")
            return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        }
    }
    
    private func saveAttachedDocuments(_ documents: [(name: String, content: String)]) async -> [URL]? {
        let isPrivate = chatModel.current?.isPrivate ?? false
        var savedFilenames: [String] = []
        let documentsURL = getDocumentsDirectory()

        do {
            for document in documents {
                // Use ImageEncryptionHelper for encryption support
                let filename = try ImageEncryptionHelper.shared.saveAttachedDocument(
                    name: document.name,
                    content: document.content,
                    isPrivate: isPrivate
                )
                savedFilenames.append(filename)
            }

            // Convert filenames to URLs for compatibility
            let subdirectory = isPrivate ? "PrivateAttachedDocuments" : "AttachedDocuments"
            let savedURLs = savedFilenames.map { filename in
                documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(filename)
            }

            return savedURLs.isEmpty ? nil : savedURLs
        } catch {
            print("Failed to save attached documents: \(error)")
            return nil
        }
    }
    
    // MARK: - macOS File Selection
    #if os(macOS)
    private func saveUserImageMacOS(_ image: NSImage) async -> String? {
        let isPrivate = chatModel.current?.isPrivate ?? false
        do {
            return try await ImageEncryptionHelper.shared.saveUserImage(image, isPrivate: isPrivate)
        } catch {
            print("Failed to save user image: \(error)")
            return nil
        }
    }

    private func saveUserImagesMacOS(_ images: [NSImage]) async -> [String] {
        let isPrivate = chatModel.current?.isPrivate ?? false
        do {
            return try await ImageEncryptionHelper.shared.saveUserImages(images, isPrivate: isPrivate)
        } catch {
            print("Failed to save user images: \(error)")
            return []
        }
    }

    private func selectImageOnMacOS() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.title = "Choose Images (up to 30)"

        if panel.runModal() == .OK {
            var newImages: [NSImage] = []
            let urlsToProcess = Array(panel.urls.prefix(30)) // Limit to 30 images

            for url in urlsToProcess {
                if let image = NSImage(contentsOf: url) {
                    newImages.append(image)
                }
            }

            // Add to existing images, but keep total under 30
            let combinedImages = selectedImages + newImages
            selectedImages = Array(combinedImages.prefix(30))
        }
    }

    @MainActor
    private func handleOpenCodeAction() {
        // Gather API keys from Keychain
        var apiKeys: [String: String] = [:]

        if let openaiKey = KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey) {
            apiKeys["OpenAI_API_Key"] = openaiKey
        }
        if let anthropicKey = KeychainManager.shared.getString(forKey: KeychainManager.anthropicAPIKey) {
            apiKeys["Anthropic_API_Key"] = anthropicKey
        }
        if let grokKey = GrokCredentialResolver.bearerTokenSync() {
            apiKeys["Grok_API_Key"] = grokKey
        }
        if let googleKey = KeychainManager.shared.getString(forKey: KeychainManager.geminiAPIKey) {
            apiKeys["Google_API_Key"] = googleKey
        }

        // Setup OpenCode - always show setup commands
        OpenCodeManager.shared.setupOpenCode(apiKeys: apiKeys, ollamaModels: availableOllamaModels) { success, message in
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = success ? "OpenCode Setup" : "Setup Error"
                alert.informativeText = message
                alert.alertStyle = success ? .informational : .warning

                if success {
                    alert.addButton(withTitle: "Open Terminal")
                    alert.addButton(withTitle: "Close")

                    let response = alert.runModal()
                    if response == .alertFirstButtonReturn {
                        // User clicked "Open Terminal"
                        OpenCodeManager.shared.openTerminal()
                    }
                } else {
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                }
            }
        }
    }

    private func capturePhotoOnMacOS() {
        // Create camera capture window with proper lifecycle management
        let captureWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 580),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        captureWindow.title = "Take Photo"
        captureWindow.center()
        captureWindow.isReleasedWhenClosed = false // Prevent premature deallocation
        
        let captureView = CameraCaptureView { capturedImage in
            if self.selectedImages.count < 30 {
                self.selectedImages.append(capturedImage)
            }
            self.cameraWindowController?.close()
            self.cameraWindowController = nil
            self.cameraWindowDelegate = nil
        }
        
        captureWindow.contentView = NSHostingView(rootView: captureView)
        
        // Create window controller to properly manage window lifecycle
        let controller = NSWindowController(window: captureWindow)
        cameraWindowController = controller
        controller.showWindow(nil)
        
        // Add window delegate to handle close button
        let windowDelegate = WindowDelegate {
            self.cameraWindowController = nil
            self.cameraWindowDelegate = nil
        }
        cameraWindowDelegate = windowDelegate
        captureWindow.delegate = windowDelegate
    }
    
    private func selectDocumentOnMacOS() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.text, .plainText, .pdf, .data]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.title = "Choose Documents"

        if panel.runModal() == .OK {
            attachedDocumentURLs = panel.urls

            // Read document contents
            attachedDocumentContents = []
            for url in panel.urls {
                if let content = try? String(contentsOf: url, encoding: .utf8) {
                    let name = url.lastPathComponent
                    attachedDocumentContents.append((name: name, content: content))
                }
            }
        }
    }

    private func selectExportFolderOnMacOS() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.title = "Choose Export Folder"
        panel.prompt = "Export"

        if panel.runModal() == .OK, let url = panel.url {
            Task {
                await exportGeneratedImages(to: url)
            }
        }
        showingExportFolderPicker = false
    }
    #endif

    // MARK: - Export Functions

    private func exportGeneratedImages(to folderURL: URL) async {
        guard let currentConversation = chatModel.current else { return }
        let isPrivate = currentConversation.isPrivate

        let media = GeneratedMedia.items(in: currentConversation.messages, isPrivate: isPrivate)
        guard !media.isEmpty else { return }

        isExportingImages = true

        // Start accessing security-scoped resource
        let didStartAccessing = folderURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                folderURL.stopAccessingSecurityScopedResource()
            }
        }

        // Off the main thread: videos are large, and may need downloading.
        let result = await Task.detached(priority: .userInitiated) {
            GeneratedMedia.export(media, isPrivate: isPrivate, to: folderURL)
        }.value

        isExportingImages = false

        // Show result alert
        await MainActor.run {
            let message: String
            if result.errors.isEmpty {
                message = String(localized: "Successfully exported \(result.exported) file(s)")
            } else {
                message = String(localized: "Exported \(result.exported) of \(media.count) files")
                    + "\n\n" + result.errors.joined(separator: "\n")
            }

            #if os(iOS)
            // Show alert for iOS
            let alert = UIAlertController(title: String(localized: "Export Complete"), message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
               let rootViewController = windowScene.windows.first?.rootViewController {
                rootViewController.present(alert, animated: true)
            }
            #else
            // Show alert for macOS
            let alert = NSAlert()
            alert.messageText = String(localized: "Export Complete")
            alert.informativeText = message
            alert.alertStyle = .informational
            alert.addButton(withTitle: "OK")
            alert.runModal()
            #endif
        }
    }

    // MARK: - Media Gallery Multi-Select Functions

    private func shareSelectedMedia(_ selectedItems: [any MediaItem]) {
        print("📤 Sharing \(selectedItems.count) media items")

        Task {
            var urls: [URL] = []

            for item in selectedItems {
                // Get the shareable item for each media item
                if let shareableItem = await item.getShareableItem() {
                    if let url = shareableItem as? URL {
                        urls.append(url)
                    } else if let image = shareableItem as? PlatformImage {
                        // Save image to temp file
                        let tempDir = FileManager.default.temporaryDirectory
                        let filename = "share_\(UUID().uuidString).png"
                        let tempURL = tempDir.appendingPathComponent(filename)

                        #if canImport(UIKit)
                        if let data = image.pngData() {
                            try? data.write(to: tempURL)
                            urls.append(tempURL)
                        }
                        #elseif canImport(AppKit)
                        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                           let dest = CGImageDestinationCreateWithURL(tempURL as CFURL, UTType.png.identifier as CFString, 1, nil) {
                            CGImageDestinationAddImage(dest, cgImage, nil)
                            CGImageDestinationFinalize(dest)
                            urls.append(tempURL)
                        }
                        #endif
                    }
                }
            }

            await MainActor.run {
                if !urls.isEmpty {
                    // Register temp files for cleanup after sharing
                    TempFileManager.shared.registerForShareCleanup(urls)

                    #if os(iOS)
                    let activityVC = UIActivityViewController(activityItems: urls, applicationActivities: nil)
                    if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
                       let rootViewController = windowScene.windows.first?.rootViewController {
                        rootViewController.present(activityVC, animated: true)
                    }
                    #elseif os(macOS)
                    let picker = NSSharingServicePicker(items: urls)
                    if let view = NSApp.keyWindow?.contentView {
                        picker.show(relativeTo: .zero, of: view, preferredEdge: .minY)
                    }
                    #endif
                }
            }
        }
    }

    private func deleteSelectedMedia(_ selectedItems: [any MediaItem]) {
        print("📸 Deleting \(selectedItems.count) media items")

        guard var conversation = chatModel.current else { return }

        // Extract filenames from the selected items (gallery items arrive
        // wrapped in the sensitive-content guard — unwrap before casting).
        var filenames: Set<String> = []
        for item in selectedItems {
            let resolved = (item as? SensitiveGuardedMediaItem)?.base ?? item
            if let ariItem = resolved as? AriMessageMediaItem {
                filenames.insert(ariItem.filename)
            }
        }

        guard !filenames.isEmpty else { return }

        // Delete the files from disk (use .cloud to match where files are stored)
        let documentsURL = Storage.getURL(for: .cloud)
        for filename in filenames {
            // Try all possible locations
            let locations = [
                documentsURL
                    .appendingPathComponent(conversation.isPrivate ? "PrivateGeneratedImages" : "GeneratedImages")
                    .appendingPathComponent(filename),
                documentsURL
                    .appendingPathComponent(conversation.isPrivate ? "PrivateUserImages" : "UserImages")
                    .appendingPathComponent(filename)
            ]

            for location in locations {
                if FileManager.default.fileExists(atPath: location.path) {
                    do {
                        try FileManager.default.removeItem(at: location)
                        print("✅ Deleted file: \(filename)")
                    } catch {
                        print("❌ Failed to delete file \(filename): \(error)")
                    }
                }
            }
        }

        // Update messages to remove the deleted images
        for i in 0..<conversation.messages.count {
            var message = conversation.messages[i]
            var modified = false

            // Check and remove imageFilename
            if let imageFilename = message.imageFilename, filenames.contains(imageFilename) {
                message.imageFilename = nil
                modified = true
                print("📝 Removed imageFilename from message \(i)")
            }

            // Check and remove userImageFilename
            if let userImageFilename = message.userImageFilename, filenames.contains(userImageFilename) {
                message.userImageFilename = nil
                modified = true
                print("📝 Removed userImageFilename from message \(i)")
            }

            // Check and remove from userImageFilenames array
            if let userImageFilenames = message.userImageFilenames {
                let filtered = userImageFilenames.filter { !filenames.contains($0) }
                if filtered.count != userImageFilenames.count {
                    message.userImageFilenames = filtered.isEmpty ? nil : filtered
                    modified = true
                    print("📝 Removed \(userImageFilenames.count - filtered.count) images from userImageFilenames in message \(i)")
                }
            }

            // If we modified this message and it was a bot message with only an image, delete the entire message
            if modified {
                let isEmptyBotMessage = !message.isCurrentUser &&
                    (message.content.isEmpty || message.content == "Here's the generated image:" || message.content.starts(with: "Here's")) &&
                    message.imageFilename == nil &&
                    message.userImageFilename == nil &&
                    (message.userImageFilenames ?? []).isEmpty

                if isEmptyBotMessage {
                    // Mark for deletion instead of modifying
                    print("📝 Marking empty bot message \(i) for deletion")
                    message.content = "[DELETED]" // Mark for deletion
                }

                conversation.messages[i] = message
            }
        }

        // Remove messages marked for deletion
        conversation.messages = conversation.messages.filter { $0.content != "[DELETED]" }

        // Update the conversation in the model
        chatModel.current = conversation
        chatModel.save()

        // Refresh the gallery
        withAnimation {
            // Force refresh by toggling the gallery
            showingMediaGallery = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                self.showingMediaGallery = true
            }
        }

        print("✅ Deleted \(filenames.count) media items and updated messages")
    }

    private func openMediaGalleryAtImage(filename: String) {
        openMediaGalleryAtMedia(filename: filename)
    }

    private func openMediaGalleryAtVideo(filename: String) {
        openMediaGalleryAtMedia(filename: filename)
    }

    private func openMediaGalleryAtMedia(filename: String) {
        guard let conversation = chatModel.current else {
            print("📸 openMediaGalleryAtMedia: No current conversation!")
            return
        }

        // GALLERY-BYPASS GUARD (ari.guards.gallery-bypass-via-menu): a chat image
        // tap that jumps straight into the gallery is another direct-media route.
        // While the conversation cover is up and UNREVEALED, refuse to open it so
        // this path can't bypass the guard either. (The cover itself, drawn over
        // the chat, normally prevents the tap; this is belt-and-suspenders for the
        // jump-to-gallery callbacks.) The gallery's own bulk block is the final
        // backstop if it is somehow reached anyway.
        if currentConversationGalleryBlocked {
            print("🛡️ [gallery] open suppressed — conversation sensitive cover is unrevealed")
            return
        }

        // Build media items directly here to ensure videos are included
        var mediaItems: [any MediaItem] = []

        for (index, message) in conversation.messages.enumerated() {
            // Add generated images
            if let imageFilename = message.imageFilename {
                // Find user prompt from previous message
                var userPrompt: String? = nil
                for i in stride(from: index - 1, through: 0, by: -1) {
                    if conversation.messages[i].isCurrentUser {
                        userPrompt = conversation.messages[i].content
                        break
                    }
                }
                mediaItems.append(AriMessageMediaItem(
                    filename: imageFilename,
                    isPrivate: conversation.isPrivate,
                    isUserImage: false,
                    userPrompt: userPrompt,
                    modelName: message.generatedByModel
                ))
            }

            // Add user images
            if let userImageFilename = message.userImageFilename {
                mediaItems.append(AriMessageMediaItem(
                    filename: userImageFilename,
                    isPrivate: conversation.isPrivate,
                    isUserImage: true
                ))
            }

            if let userImageFilenames = message.userImageFilenames {
                for imgFilename in userImageFilenames {
                    mediaItems.append(AriMessageMediaItem(
                        filename: imgFilename,
                        isPrivate: conversation.isPrivate,
                        isUserImage: true
                    ))
                }
            }

            // Add videos
            if let videoFilename = message.videoFilename {
                var userPrompt: String? = nil
                for i in stride(from: index - 1, through: 0, by: -1) {
                    if conversation.messages[i].isCurrentUser {
                        userPrompt = conversation.messages[i].content
                        break
                    }
                }
                mediaItems.append(ChatViewVideoMediaItem(
                    filename: videoFilename,
                    isPrivate: conversation.isPrivate,
                    userPrompt: userPrompt,
                    modelName: message.generatedByModel
                ))
            }
        }

        print("📸 Built \(mediaItems.count) media items directly")

        // Find the index of this filename
        if let index = mediaItems.firstIndex(where: { item in
            let mirror = Mirror(reflecting: item)
            for child in mirror.children {
                if child.label == "filename", let itemFilename = child.value as? String {
                    return itemFilename == filename
                }
            }
            return false
        }) {
            // Set the last viewed index and open directly in full view (not grid)
            if var conv = chatModel.current {
                conv.lastViewedMediaIndex = index
                chatModel.update(conv)
            }
            showMediaGrid = false
            showingMediaGallery = true
        } else {
            print("📸 Could not find media item with filename: \(filename)")
        }
    }

    // MARK: - Share Conversation Functions

    private func shareConversation(asImage: Bool) async {
        guard let currentConversation = chatModel.current else { return }
        let isPrivate = currentConversation.isPrivate

        // Generate filename from first user message
        var fileName = "conversation"
        if let firstUserMessage = currentConversation.messages.first(where: { $0.isCurrentUser }) {
            // Truncate and sanitize the message content for filename
            let sanitized = firstUserMessage.content
                .prefix(50)
                .replacingOccurrences(of: "[^a-zA-Z0-9 ]", with: "", options: .regularExpression)
                .replacingOccurrences(of: " ", with: "_")
                .lowercased()
            if !sanitized.isEmpty {
                fileName = sanitized
            }
        }

        let tempDir = FileManager.default.temporaryDirectory

        if asImage {
            // Generate and share image - use share_ prefix for cleanup tracking
            let fileURL = tempDir.appendingPathComponent("share_\(fileName).png")

            if let image = await generateConversationImage(conversation: currentConversation, isPrivate: isPrivate) {
                do {
                    #if os(iOS)
                    if let pngData = image.pngData() {
                        try pngData.write(to: fileURL)
                        print("📷 Saved conversation image to: \(fileURL.path)")
                        TempFileManager.shared.registerForShareCleanup([fileURL])
                        await MainActor.run {
                            self.shareItemURL = fileURL
                        }
                    }
                    #else
                    if let tiffData = image.tiffRepresentation,
                       let bitmap = NSBitmapImageRep(data: tiffData),
                       let pngData = bitmap.representation(using: .png, properties: [:]) {
                        try pngData.write(to: fileURL)
                        print("📷 Saved conversation image to: \(fileURL.path)")
                        TempFileManager.shared.registerForShareCleanup([fileURL])
                        await MainActor.run {
                            self.shareItemURL = fileURL
                        }
                    }
                    #endif
                } catch {
                    print("Failed to save image file: \(error)")
                }
            }
        } else {
            // Generate and share HTML - use share_ prefix for cleanup tracking
            let fileURL = tempDir.appendingPathComponent("share_\(fileName).html")

            let html = await generateConversationHTML(conversation: currentConversation, isPrivate: isPrivate)

            do {
                try html.write(to: fileURL, atomically: true, encoding: .utf8)
                print("📄 Saved conversation HTML to: \(fileURL.path)")
                TempFileManager.shared.registerForShareCleanup([fileURL])

                // Present share sheet by setting shareItemURL
                await MainActor.run {
                    self.shareItemURL = fileURL
                }
            } catch {
                print("Failed to save HTML file: \(error)")
            }
        }
    }

    private func generateConversationHTML(conversation: Conversation, isPrivate: Bool) async -> String {
        // Load template from bundle
        guard let templatePath = Bundle.main.path(forResource: "template", ofType: "html"),
              let template = try? String(contentsOfFile: templatePath, encoding: .utf8) else {
            print("ERROR: Could not load template.html from Resources folder")
            return "<html><body><h1>Error: Template not found</h1></body></html>"
        }
        
        // Generate conversation title
        let conversationTitle = conversation.title
        
        // Load Ari logo as data URI
        var ariLogoDataURI = ""
        #if os(iOS)
        if let logoImage = UIImage(named: "Ari-logo"),
           let pngData = logoImage.pngData() {
            ariLogoDataURI = "data:image/png;base64,\(pngData.base64EncodedString())"
        }
        #else
        if let logoImage = NSImage(named: "Ari-logo"),
           let tiffData = logoImage.tiffRepresentation,
           let bitmap = NSBitmapImageRep(data: tiffData),
           let pngData = bitmap.representation(using: .png, properties: [:]) {
            ariLogoDataURI = "data:image/png;base64,\(pngData.base64EncodedString())"
        }
        #endif
        
        // Generate messages HTML
        var messagesHTML = ""
        for message in conversation.messages {
            let isUser = message.isCurrentUser
            let bubbleClass = isUser ? "user-bubble" : "assistant-bubble"
            let messageAlignment = isUser ? "end": "start";

            let messageContent = ChatPresentation.exportedMessageContent(message.content, isUser: isUser)

            messagesHTML += """
                <div class="message" style="justify-content: flex-\(messageAlignment);">
                    <div class="\(bubbleClass)">
                        <div class="message-content">\(messageContent)</div>
            """

            // Add model info badge for AI messages
            if !isUser, let provider = message.generatedByProvider, let model = message.generatedByModel {
                let modelDisplayName = getModelDisplayName(provider: provider, model: model)
                messagesHTML += """
                        <div style="font-size: 0.75em; color: #666; margin-top: 8px; padding-top: 8px; border-top: 1px solid #eee;">
                            Generated by: <strong>\(ChatPresentation.htmlEscaped(modelDisplayName))</strong>
                        </div>
                """
            }

            messagesHTML += """
            """
            
            // Add user images if present
            if isUser, let userImageURLs = message.getUserImageURLs(isPrivate: isPrivate), !userImageURLs.isEmpty {
                for imageURL in userImageURLs {
                    if let imageDataURI = await loadImageAsDataURI(url: imageURL, isPrivate: isPrivate) {
                        messagesHTML += "<img src=\"\(imageDataURI)\" class=\"message-image\">"
                    }
                }
            }
            
            // Add AI-generated image if present
            if let imageURL = message.getImageURL(isPrivate: isPrivate) {
                if let imageDataURI = await loadImageAsDataURI(url: imageURL, isPrivate: isPrivate) {
                    messagesHTML += "<img src=\"\(imageDataURI)\" class=\"message-image\">"
                }
            }

            // Add AI-generated video if present
            if let videoURL = message.getVideoURL(isPrivate: isPrivate) {
                if let videoDataURI = await loadVideoAsDataURI(url: videoURL, isPrivate: isPrivate) {
                    messagesHTML += """
                        <video controls class="message-video" style="max-width: 100%; border-radius: 8px; margin-top: 8px;">
                            <source src="\(videoDataURI)" type="video/mp4">
                            Your browser does not support the video tag.
                        </video>
                    """
                }
            }

            messagesHTML += """
                    </div>
                </div>
            """
        }
        
        // Add custom CSS for responsive width and table scrolling
        let customCSS = """
        <style>
        /* Make conversation width fully responsive to window size */
        .container {
            width: 90vw !important;
        }

        /* Add horizontal scrolling for tables that overflow */
        table {
            display: block;
            overflow-x: auto;
            white-space: nowrap;
            max-width: 100%;
        }

        /* Ensure table cells don't break the layout */
        table td, table th {
            max-width: 300px;
            overflow: hidden;
            text-overflow: ellipsis;
        }

        /* Make message bubbles responsive */
        .user-bubble, .assistant-bubble {
            max-width: 75% !important;
        }

        /* On smaller screens, allow tables to scroll */
        @media (max-width: 768px) {
            .container {
                width: 95vw !important;
            }

            .user-bubble, .assistant-bubble {
                max-width: 85% !important;
            }

            table {
                font-size: 0.9em;
            }
        }
        </style>
        """

        // Replace placeholders in template and inject custom CSS before </head>
        let initialHTML = template
            .replacingOccurrences(of: "{{CONVERSATION_TITLE}}", with: ChatPresentation.htmlEscaped(conversationTitle))
            .replacingOccurrences(of: "{{LOGO_DATA_URI}}", with: ariLogoDataURI)
            .replacingOccurrences(of: "{{MESSAGES}}", with: messagesHTML)
            .replacingOccurrences(of: "</head>", with: "\(customCSS)\n</head>")

        // Pre-render HTML in WKWebView so JavaScript executes
        // This allows QuickLook previews to show rendered markdown and syntax highlighting
        let renderedHTML = await renderHTMLInWebView(initialHTML)
        return renderedHTML
    }

    @MainActor
    private func renderHTMLInWebView(_ html: String) async -> String {
        // Use a helper class to maintain strong references to webview and delegate
        let renderer = HTMLRenderer()
        return await renderer.render(html: html)
    }

    // Helper class to manage WKWebView lifecycle and rendering
    @MainActor
    private class HTMLRenderer: NSObject, WKNavigationDelegate {
        private var webView: WKWebView?
        private var continuation: CheckedContinuation<String, Never>?
        private var htmlToReturn: String = ""

        func render(html: String) async -> String {
            return await withCheckedContinuation { continuation in
                self.continuation = continuation
                self.htmlToReturn = html

                // Create WKWebView with configuration
                let configuration = WKWebViewConfiguration()
                let preferences = WKWebpagePreferences()
                preferences.allowsContentJavaScript = true
                configuration.defaultWebpagePreferences = preferences

                let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
                webView.navigationDelegate = self
                self.webView = webView

                // Load HTML
                webView.loadHTMLString(html, baseURL: nil)
            }
        }

        nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in
                // Wait for JavaScript to execute
                try? await Task.sleep(nanoseconds: 2_000_000_000) // 2 seconds

                // Extract rendered HTML
                do {
                    if let renderedHTML = try await webView.evaluateJavaScript("document.documentElement.outerHTML") as? String {
                        self.continuation?.resume(returning: renderedHTML)
                    } else {
                        print("WARNING: Could not extract HTML, returning original")
                        self.continuation?.resume(returning: self.htmlToReturn)
                    }
                } catch {
                    print("ERROR: Failed to evaluate JavaScript: \(error)")
                    self.continuation?.resume(returning: self.htmlToReturn)
                }

                // Cleanup
                self.continuation = nil
                self.webView = nil
            }
        }

        nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            Task { @MainActor in
                print("ERROR: WKWebView navigation failed: \(error)")
                self.continuation?.resume(returning: self.htmlToReturn)
                self.continuation = nil
                self.webView = nil
            }
        }
    }

    // MARK: - Image Generation

    #if os(iOS)
    @MainActor
    private func generateConversationImage(conversation: Conversation, isPrivate: Bool) async -> UIImage? {
        // Clear any existing helper first - let it deallocate naturally
        imageGenerationHelper = nil

        // Brief wait to allow previous helper to deallocate
        try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 seconds

        // Use the existing HTML generation that already works perfectly
        let html = await generateConversationHTML(conversation: conversation, isPrivate: isPrivate)

        // Create a helper and store it to keep it alive during share operation
        // It will be cleared when shareItemURL is set to nil (share sheet dismisses)
        let helper = ImageGenerationHelper()
        self.imageGenerationHelper = helper

        return await helper.generateImage(from: html)
    }
    #else
    @MainActor
    private func generateConversationImage(conversation: Conversation, isPrivate: Bool) async -> NSImage? {
        // Clear any existing helper first - let it deallocate naturally
        imageGenerationHelper = nil

        // Brief wait to allow previous helper to deallocate
        try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 seconds

        // Use the existing HTML generation that already works perfectly
        let html = await generateConversationHTML(conversation: conversation, isPrivate: isPrivate)

        // Create a helper and store it to keep it alive during share operation
        // It will be cleared when shareItemURL is set to nil (share sheet dismisses)
        let helper = ImageGenerationHelper()
        self.imageGenerationHelper = helper

        return await helper.generateImage(from: html)
    }
    #endif

    // Helper class to properly wait for WKWebView to finish loading before capturing
    @MainActor
    private class ImageGenerationHelper: NSObject, WKNavigationDelegate {
        private var webView: WKWebView?
        private var continuation: CheckedContinuation<PlatformImage?, Never>?
        #if os(macOS)
        private var offscreenWindow: NSWindow?
        #endif

        #if os(iOS)
        typealias PlatformImage = UIImage
        #else
        typealias PlatformImage = NSImage
        #endif

        func generateImage(from html: String) async -> PlatformImage? {
            return await withCheckedContinuation { continuation in
                self.continuation = continuation

                // Create and configure web view
                let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 1))
                webView.navigationDelegate = self

                #if os(iOS)
                webView.isOpaque = true
                webView.backgroundColor = .white
                #else
                // On macOS, we need to add the webView to an off-screen window for proper rendering
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 800, height: 1),
                    styleMask: [.borderless],
                    backing: .buffered,
                    defer: false
                )
                window.contentView = webView
                window.setIsVisible(false)
                self.offscreenWindow = window
                webView.configuration.defaultWebpagePreferences.allowsContentJavaScript = true

                webView.setValue(true, forKey: "drawsBackground")
                #endif

                self.webView = webView

                // Load the HTML
                webView.loadHTMLString(html, baseURL: nil)
            }
        }

        nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor [weak self] in   // weak here too: this Task sleeps ~4s holding self
                // Wait for JavaScript (marked.js) to fully execute and render markdown
                try? await Task.sleep(nanoseconds: 3_000_000_000) // 3 seconds

                // Get the content height
                let contentHeight = try? await webView.evaluateJavaScript("document.documentElement.scrollHeight") as? CGFloat ?? 2000

                // Resize to fit content
                webView.frame = CGRect(x: 0, y: 0, width: 800, height: contentHeight ?? 2000)

                // Wait for layout to complete after resize
                try? await Task.sleep(nanoseconds: 1_000_000_000) // 1 second

                // Capture the image - use takeSnapshot on both platforms
                webView.takeSnapshot(with: nil) { image, error in
                    guard let self else { return }

                    self.continuation?.resume(returning: image)
                    self.continuation = nil

                    // Don't explicitly close/nil resources - let them deinit naturally
                    // This prevents EXC_BAD_ACCESS when share sheet is still using them
                }
            }
        }

        nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            Task { @MainActor in
                continuation?.resume(returning: nil)
                continuation = nil

                // Don't explicitly close/nil resources - let them deinit naturally
            }
        }

        deinit {
            // Don't do any cleanup in deinit - it causes crashes
            // Cleanup must be done explicitly before setting helper to nil
        }
    }

    func loadImageAsDataURI(url: URL, isPrivate: Bool) async -> String? {
        // Only a local file. `Data(contentsOf:)` on an http(s) URL is a synchronous, unbounded, redirect-following fetch:
        // a remote image URL in a (synced or hostile-endpoint) conversation that redirects to http://169.254.169.254/ or a
        // LAN admin page would be embedded, base64, in the exported file. Remote images are left out of an export.
        guard url.isFileURL,
              let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 64 * 1024 * 1024 else { return nil }
        do {
            var imageData: Data

            // Load and decrypt if private
            if isPrivate {
                let encryptedData = try Data(contentsOf: url)
                imageData = try EncryptionManager.shared.decrypt(encryptedData)
            } else {
                imageData = try Data(contentsOf: url)
            }

            // Determine MIME type from image data
            let mimeType: String
            if imageData.count >= 8 {
                let bytes = [UInt8](imageData.prefix(8))
                if bytes[0] == 0xFF && bytes[1] == 0xD8 {
                    mimeType = "image/jpeg"
                } else if bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47 {
                    mimeType = "image/png"
                } else if bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 {
                    mimeType = "image/gif"
                } else if bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46 {
                    mimeType = "image/webp"
                } else {
                    return nil // not a recognised image: never embed unknown bytes under an image type
                }
            } else {
                return nil
            }

            let base64String = imageData.base64EncodedString()
            return "data:\(mimeType);base64,\(base64String)"

        } catch {
            print("Failed to load image as data URI: \(error)")
            return nil
        }
    }

    func loadVideoAsDataURI(url: URL, isPrivate: Bool) async -> String? {
        do {
            // Round 12: the same 64 MB cap as images. A multi-GB generated video was read whole, base64-expanded and embedded in one HTML
            // string, which can run the app out of memory on export or share.
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber, size.int64Value > 64 * 1024 * 1024 {
                print("Video too large to embed (\(size.int64Value) bytes)")
                return nil
            }
            var videoData: Data

            // Load and decrypt if private
            if isPrivate {
                let encryptedData = try Data(contentsOf: url)
                videoData = try EncryptionManager.shared.decrypt(encryptedData)
            } else {
                videoData = try Data(contentsOf: url)
            }

            // Determine MIME type from file extension and magic bytes
            let mimeType: String
            let ext = url.pathExtension.lowercased()
            if ext == "mp4" || ext == "m4v" {
                mimeType = "video/mp4"
            } else if ext == "mov" {
                mimeType = "video/quicktime"
            } else if ext == "webm" {
                mimeType = "video/webm"
            } else if videoData.count >= 12 {
                // Check for ftyp box (MP4/MOV)
                let bytes = [UInt8](videoData.prefix(12))
                if bytes[4] == 0x66 && bytes[5] == 0x74 && bytes[6] == 0x79 && bytes[7] == 0x70 {
                    mimeType = "video/mp4"
                } else {
                    mimeType = "video/mp4" // Default
                }
            } else {
                mimeType = "video/mp4"
            }

            let base64String = videoData.base64EncodedString()
            return "data:\(mimeType);base64,\(base64String)"

        } catch {
            print("Failed to load video as data URI: \(error)")
            return nil
        }
    }

    #if os(macOS)
    private func presentShareSheetMacOS(url: URL) {
        let picker = NSSharingServicePicker(items: [url])

        // Find the main window
        if let window = NSApplication.shared.windows.first(where: { $0.isKeyWindow }) {
            // Get the view's bounds for positioning
            if let contentView = window.contentView {
                let rect = NSRect(x: contentView.bounds.midX, y: contentView.bounds.maxY - 50, width: 1, height: 1)
                picker.show(relativeTo: rect, of: contentView, preferredEdge: .minY)
            }
        }

        // Clear the URL to allow sharing again
        shareItemURL = nil
    }
    #endif
}

#if os(iOS)
// MARK: - iOS Share Sheet
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif

#if os(macOS)
// MARK: - macOS Share Sheet Presenter
// Invisible anchor view that pops NSSharingServicePicker whenever `item`
// becomes non-nil, then clears the binding so the next share re-triggers.
// (AppKit has no share *sheet*; the picker is its native equivalent.)
struct ShareSheetPresenter: NSViewRepresentable {
    @Binding var item: URL?

    func makeNSView(context: Context) -> NSView { NSView(frame: .zero) }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let url = item, !context.coordinator.isPresenting else { return }
        context.coordinator.isPresenting = true
        DispatchQueue.main.async {
            let picker = NSSharingServicePicker(items: [url])
            picker.delegate = context.coordinator
            picker.show(relativeTo: nsView.bounds, of: nsView, preferredEdge: .minY)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, NSSharingServicePickerDelegate {
        var parent: ShareSheetPresenter
        var isPresenting = false
        init(_ parent: ShareSheetPresenter) { self.parent = parent }

        func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?) {
            isPresenting = false
            parent.item = nil
        }
    }
}
#endif

#if os(macOS)
// MARK: - Camera Capture View for macOS

class CameraManager: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate {
    @Published var devices: [AVCaptureDevice] = []
    @Published var selectedDeviceID: String?
    @Published var previewLayer: AVCaptureVideoPreviewLayer?
    @Published var isSessionRunning = false
    
    private var captureSession: AVCaptureSession?
    private var photoOutput: AVCapturePhotoOutput?
    private var captureCompletion: ((NSImage?) -> Void)?
    private let sessionQueue = DispatchQueue(label: "camera.session.queue")
    
    override init() {
        super.init()
        loadDevices()
    }
    
    deinit {
        // Stop the session asynchronously to avoid deadlock
        if let session = captureSession {
            sessionQueue.async {
                session.stopRunning()
            }
        }
    }
    
    func loadDevices() {
        devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external],
            mediaType: .video,
            position: .unspecified
        ).devices
        
        if !devices.isEmpty {
            selectedDeviceID = devices.first?.uniqueID
            setupSession()
        }
    }
    
    func stopSession() {
        sessionQueue.async { [weak self] in
            self?.captureSession?.stopRunning()
            DispatchQueue.main.async {
                self?.isSessionRunning = false
                self?.previewLayer = nil
            }
        }
    }
    
    func setupSession() {
        sessionQueue.async { [weak self] in
            guard let self = self,
                  let deviceID = self.selectedDeviceID,
                  let device = self.devices.first(where: { $0.uniqueID == deviceID }) else { return }
            
            // Stop and clean up existing session
            if let session = self.captureSession {
                session.stopRunning()
                session.inputs.forEach { session.removeInput($0) }
                session.outputs.forEach { session.removeOutput($0) }
            }
            
            let session = AVCaptureSession()
            session.beginConfiguration()
            
            do {
                let input = try AVCaptureDeviceInput(device: device)
                if session.canAddInput(input) {
                    session.addInput(input)
                }
            } catch {
                print("Error setting up input: \(error)")
                session.commitConfiguration()
                return
            }
            
            let output = AVCapturePhotoOutput()
            if session.canAddOutput(output) {
                session.addOutput(output)
                self.photoOutput = output
            }
            
            session.commitConfiguration()
            self.captureSession = session
            
            // Create and publish preview layer on main thread
            DispatchQueue.main.async {
                let layer = AVCaptureVideoPreviewLayer(session: session)
                layer.videoGravity = .resizeAspect
                self.previewLayer = layer
                self.isSessionRunning = true
            }
            
            session.startRunning()
        }
    }
    
    func switchCamera(to deviceID: String) {
        selectedDeviceID = deviceID
        setupSession()
    }
    
    func capturePhoto(completion: @escaping (NSImage?) -> Void) {
        sessionQueue.async { [weak self] in
            guard let self = self,
                  let photoOutput = self.photoOutput else {
                DispatchQueue.main.async {
                    completion(nil)
                }
                return
            }
            
            self.captureCompletion = completion
            let settings = AVCapturePhotoSettings()
            photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }
    
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error = error {
            print("Capture error: \(error)")
            DispatchQueue.main.async { [weak self] in
                self?.captureCompletion?(nil)
                self?.captureCompletion = nil
            }
            return
        }
        
        guard let data = photo.fileDataRepresentation(),
              let image = NSImage(data: data) else {
            DispatchQueue.main.async { [weak self] in
                self?.captureCompletion?(nil)
                self?.captureCompletion = nil
            }
            return
        }
        
        DispatchQueue.main.async { [weak self] in
            self?.captureCompletion?(image)
            self?.captureCompletion = nil
        }
    }
}

struct PreviewView: NSViewRepresentable {
    var previewLayer: AVCaptureVideoPreviewLayer
    
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer = CALayer()
        previewLayer.frame = view.bounds
        previewLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer?.addSublayer(previewLayer)
        return view
    }
    
    func updateNSView(_ nsView: NSView, context: Context) {
        // Remove old layers and add new one when preview layer changes
        nsView.layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
        previewLayer.frame = nsView.bounds
        nsView.layer?.addSublayer(previewLayer)
    }
}

struct CameraCaptureView: View {
    @StateObject private var manager = CameraManager()
    let onCapture: (NSImage) -> Void
    @Environment(\.dismiss) var dismiss
    
    var body: some View {
        VStack(spacing: 0) {
            // Top controls bar
            HStack {
                // Camera selector
                if manager.devices.count > 1 {
                    Picker("", selection: Binding(
                        get: { manager.selectedDeviceID ?? "" },
                        set: { manager.switchCamera(to: $0) }
                    )) {
                        ForEach(manager.devices, id: \.uniqueID) { device in
                            Text(device.localizedName).tag(device.uniqueID)
                        }
                    }
                    .pickerStyle(MenuPickerStyle())
                    .frame(width: 200)
                }
                
                Spacer()
                
                // Close button
                Button(action: { 
                    manager.stopSession()
                    dismiss() 
                }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundColor(.secondary)
                }
                .glassEffect(.regular, in: .circle)
                .buttonStyle(PlainButtonStyle())
            }
            .padding()
            .background(Color(NSColor.controlBackgroundColor))
            
            // Camera preview
            ZStack {
                if manager.isSessionRunning, let layer = manager.previewLayer {
                    PreviewView(previewLayer: layer)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Color.black
                        .overlay(
                            Text("No camera available")
                                .foregroundColor(.white)
                        )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            
            // Bottom capture button bar
            HStack {
                Spacer()
                
                Button(action: {
                    manager.capturePhoto { image in
                        if let image = image {
                            onCapture(image)
                            manager.stopSession()
                            dismiss()
                        }
                    }
                }) {
                    ZStack {
                        Circle()
                            .fill(Color.white)
                            .frame(width: 60, height: 60)
                        Circle()
                            .stroke(Color.gray, lineWidth: 3)
                            .frame(width: 66, height: 66)
                    }
                }
                .buttonStyle(PlainButtonStyle())
                
                Spacer()
            }
            .padding()
            .frame(height: 100)
            .background(Color(NSColor.controlBackgroundColor))
        }
        .frame(minWidth: 640, minHeight: 580)
        .onDisappear {
            manager.stopSession()
        }
        .onAppear {
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                break // Already loaded in init
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .video) { granted in
                    if granted {
                        DispatchQueue.main.async {
                            manager.loadDevices()
                        }
                    }
                }
            default:
                print("Camera access denied")
            }
        }
    }
}

// Window delegate to handle proper cleanup
class WindowDelegate: NSObject, NSWindowDelegate {
    private let onClose: () -> Void
    
    init(onClose: @escaping () -> Void) {
        self.onClose = onClose
        super.init()
    }
    
    func windowWillClose(_ notification: Notification) {
        onClose()
    }
}
#endif

// MARK: - Repeat Prompt Dialog

struct RepeatPromptDialogView: View {
    @Binding var repeatCount: Double
    var showImageChoice: Bool = false
    var onConfirm: (_ asImageGeneration: Bool) -> Void
    var onCancel: () -> Void
    @State private var repeatAsImageGeneration = true

    var body: some View {
        VStack(spacing: 20) {
            Text("Repeat Prompt")
                .font(.headline)

            Text("How many times do you want to repeat this prompt?")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            VStack(spacing: 10) {
                Text("\(Int(repeatCount)) times")
                    .font(.title2)
                    .fontWeight(.bold)

                Slider(value: $repeatCount, in: 1...1000, step: 1)
                    .accentColor(.blue)

                HStack {
                    Text("1")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text("1000")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding()

            if showImageChoice {
                Picker("Repeat as", selection: $repeatAsImageGeneration) {
                    Text("Image Generation").tag(true)
                    Text("Chat with Vision").tag(false)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
            }

            HStack(spacing: 15) {
                Button("Cancel") {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)

                Button("Repeat") {
                    onConfirm(showImageChoice ? repeatAsImageGeneration : false)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(30)
        .frame(width: 400)
    }
}

// MARK: - Template Confirm Dialog

struct TemplateConfirmDialogView: View {
    var permutationCount: Int
    var repeatCount: Int = 1
    var tree: TemplateTree?
    var onConfirm: () -> Void
    /// Called instead of `onConfirm` when there is a tree, with the prompts
    /// left after the user switched parts of it off.
    var onConfirmSelected: (([String]) -> Void)?
    var onCancel: () -> Void

    /// Option ids the user has switched off.
    @State private var disabled: Set<String> = []

    init(
        permutationCount: Int,
        repeatCount: Int = 1,
        tree: TemplateTree? = nil,
        onConfirm: @escaping () -> Void,
        onConfirmSelected: (([String]) -> Void)? = nil,
        onCancel: @escaping () -> Void
    ) {
        self.permutationCount = permutationCount
        self.repeatCount = repeatCount
        self.tree = tree
        self.onConfirm = onConfirm
        self.onConfirmSelected = onConfirmSelected
        self.onCancel = onCancel
    }

    /// What will actually run: the tree's count once the user has toggled
    /// things, else the count the dialog was opened with.
    var effectivePermutationCount: Int {
        tree.map { $0.count(disabled: disabled) } ?? permutationCount
    }

    var totalRuns: Int { effectivePermutationCount * max(1, repeatCount) }

    private var hasTree: Bool { tree.map { !$0.rows().isEmpty } ?? false }

    var body: some View {
        VStack(spacing: 16) {
            Text("Template Prompt")
                .font(.headline)

            Text(repeatCount > 1
                 ? "This template will generate \(effectivePermutationCount) different prompts, repeated \(repeatCount) times."
                 : "This template will generate \(effectivePermutationCount) different prompts.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            Text(repeatCount > 1 ? "\(totalRuns) runs" : "\(effectivePermutationCount) permutations")
                .font(.title2)
                .fontWeight(.bold)
                .foregroundColor(effectivePermutationCount == 0 ? .red : .blue)
                .contentTransition(.numericText())
                .animation(.easeInOut(duration: 0.15), value: effectivePermutationCount)

            if repeatCount > 1 {
                Text("\(effectivePermutationCount) permutations × \(repeatCount)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if let tree, hasTree {
                treeSection(tree)
            }

            Text("Each permutation will be executed in series, one after another, in the same conversation.")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            HStack(spacing: 15) {
                Button("Cancel") {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)

                Button(repeatCount > 1 ? "Run \(totalRuns)" : "Execute All") {
                    if let tree, let onConfirmSelected, !disabled.isEmpty {
                        onConfirmSelected(tree.permutations(disabled: disabled))
                    } else {
                        onConfirm()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(effectivePermutationCount == 0)
            }
        }
        .padding(30)
        .frame(width: 450)
    }

    // MARK: - Tree

    @ViewBuilder
    private func treeSection(_ tree: TemplateTree) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Turn parts of the template on or off")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                if !disabled.isEmpty {
                    Button("Reset") {
                        withAnimation(.easeInOut(duration: 0.15)) { disabled.removeAll() }
                    }
                    .font(.caption)
                    .buttonStyle(.plain)
                    .foregroundColor(.accentColor)
                    .accessibilityIdentifier("template.tree.reset")
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(tree.rows(disabled: disabled)) { row in
                        rowView(row)
                    }
                }
                .padding(8)
            }
            .frame(maxHeight: 280)
            .background(Color.secondary.opacity(0.08))
            .cornerRadius(10)
        }
    }

    private static let indentWidth: CGFloat = 18

    @ViewBuilder
    private func rowView(_ row: TemplateTree.Row) -> some View {
        switch row.kind {
        case .group(let enabled, let total, let count):
            // A `{…}` section: a quiet label, not a control. Its options below
            // are what toggle.
            HStack(spacing: 6) {
                Text(enabled == 0
                     ? "No choices left in this section"
                     : "Pick one of \(total) · \(enabled) on")
                    .font(.caption2)
                    .foregroundColor(enabled == 0 ? .red : .secondary)
                Spacer()
                Text("×\(count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(count == 0 ? .red : .secondary)
            }
            .padding(.leading, CGFloat(row.depth) * Self.indentWidth)
            .padding(.top, row.depth == 0 ? 4 : 2)

        case .option(let text, let isOn, let isReachable, let count):
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    if isOn { disabled.insert(row.id) } else { disabled.remove(row.id) }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                        .foregroundColor(isOn ? .accentColor : .secondary)
                    Text(verbatim: text)
                        .font(.callout)
                        .foregroundColor(isOn ? .primary : .secondary)
                        .strikethrough(!isOn)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 8)
                    if isOn && isReachable {
                        Text("×\(count)")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Under an option that is off: still toggleable, but visibly moot.
            .opacity(isReachable ? 1 : 0.45)
            .padding(.leading, CGFloat(row.depth) * Self.indentWidth)
            .padding(.vertical, 2)
            .accessibilityIdentifier("template.tree.option.\(row.id)")
            .accessibilityValue(isOn ? "on" : "off")
        }
    }
}

// MARK: - Template Escape Dialog

struct TemplateEscapeDialogView: View {
    let unescapedText: String
    let onAutoEscape: () -> Void
    let onKeepAsIs: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            // Header
            HStack {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.largeTitle)
                    .foregroundColor(.orange)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Unescaped Template Characters Detected")
                        .font(.headline)
                    Text("Your text contains {, }, or , characters")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }

                Spacer()
            }
            .padding()

            Divider()

            // Preview
            VStack(alignment: .leading, spacing: 8) {
                Text("Preview of pasted text:")
                    .font(.subheadline)
                    .foregroundColor(.secondary)

                ScrollView {
                    Text(unescapedText)
                        .font(.system(.body, design: .monospaced))
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.secondary.opacity(0.1))
                        .cornerRadius(8)
                }
                .frame(maxHeight: 200)
            }
            .padding(.horizontal)

            Divider()

            // Explanation
            VStack(alignment: .leading, spacing: 8) {
                Text("What would you like to do?")
                    .font(.headline)

                Text("• Auto-escape: Wraps each line in brackets as a templated prompt")
                    .font(.subheadline)
                Text("• Keep as-is: Use the text exactly as pasted")
                    .font(.subheadline)
            }
            .padding(.horizontal)
            .foregroundColor(.secondary)

            // Action buttons
            HStack(spacing: 12) {
                Button(action: onKeepAsIs) {
                    Text("Keep As-Is")
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(Color.secondary.opacity(0.2))
                        .cornerRadius(8)
                }
                .buttonStyle(.plain)

                Button(action: onAutoEscape) {
                    Text("Auto-Escape")
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(Color.accentColor)
                        .foregroundColor(.white)
                        .cornerRadius(8)
                }
                .buttonStyle(.plain)
            }
            .padding()
        }
        #if os(macOS)
        .frame(width: 500)
        #else
        .frame(maxWidth: .infinity)
        #endif
        .padding()
    }
}

// MARK: - Send decisions

/// The decisions a send makes that don't need the view: whether it is a
/// picture or video request, whether the model takes pictures, what to
/// voice, and what a remote dispatch queues. ChatView holds the state and
/// passes it in, so each decision can be table-tested on its own.
enum ChatSendPolicy {

    /// Whether the selected model can take an attached picture. ChatView
    /// passes its own selection; the decision itself is here so it can be
    /// table-tested without a view.
    static func modelSupportsVision(
        provider: ModelProvider,
        openAIModel: String,
        grokModel: String,
        localModel: String,
        localVisionEnabled: Bool,
        appleIntelligenceAvailable: Bool = ChatBackendSelector.supportsFoundationModels,
        llamaHasVision: (String) -> Bool
    ) -> Bool {
        switch provider {
        case .openai:
            // Every current OpenAI catalog model accepts image input
            return ModelSelectionHelper.openAIModels.contains(openAIModel)
        case .grok:
            // Chat/vision Grok models only — exclude Imagine image/video generators
            return ModelSelectionHelper.grokVisionChatModels.contains(grokModel)
        case .anthropic:
            return true // All Claude 3 and 4 models support vision
        case .claudeAgent:
            return true // Same Claude models, reached through the CLI
        case .gemini:
            return true // All Gemini 2.x models support vision
        case .ollama:
            return true // Ollama supports vision with multimodal models like llava, llava-phi3, bakllava, etc.
        case .openAICompatible:
            // Can't know the server's model catalogue — offer vision and let
            // the endpoint reject an image it can't take. Same stance as Ollama.
            return true
        case .local:
            // Check if this MLX model is a VLM (has built-in vision support)
            let mn = localModel.lowercased()
            let isGemma3n = mn.contains("gemma-3n") || mn.contains("gemma3n")
            let isMLXVLM = mn.contains("-vlm") || mn.contains("vlm-") ||
                           mn.contains("vl-") || mn.contains("-vl-") ||
                           mn.contains("smolvlm") || mn.contains("qwen2.5-vl") ||
                           mn.contains("qwen2-vl") ||
                           mn.contains("qwen3.5") || mn.contains("qwen3_5") ||
                           (!isGemma3n && (mn.contains("gemma-3") || mn.contains("gemma3"))) ||
                           mn.contains("gemma-4") || mn.contains("gemma4") ||
                           mn.contains("paligemma")
            if isMLXVLM { return true }
            // Also check the model registry's isVLM flag
            if let registryModel = MLXModelRegistry.availableModels.first(where: { $0.name == localModel }),
               registryModel.isVLM { return true }
            // Legacy llama.cpp vision support
            guard localVisionEnabled else { return false }
            return llamaHasVision(localModel)
        case .drawThings:
            // Draw Things accepts an attached image as the SOURCE for
            // image-to-image and inpainting. It is not "vision" in the
            // read-the-picture-and-describe-it sense, but the attachment is
            // used, so warning the user that images are unsupported is wrong.
            return true
        case .comfyUI, .localAI:
            // Same: an attached picture becomes the image-to-image source or
            // a clip's first frame.
            return true
        case .bedrock:
            return false
        case .appleIntelligence:
            // The OS 26 FoundationModels SDK has no image-input API, but images
            // are still usable: they're analyzed on-device with Vision and the
            // description is passed to the model as text (see
            // VisionImageContext.swift). That works whether Apple Intelligence
            // itself is available or Ari has degraded to the local engine, so
            // the affordance is never dead — only reduced, and `appleIntelligenceImageNote`
            // tells the user exactly how.
            return appleIntelligenceAvailable
        }
    }

    static func containsInappropriateContent(_ text: String) -> Bool {
        let lowercaseText = text.lowercased()
        let inappropriateKeywords = [
            "murder", "suicide", "terrorist",
            "cocaine", "heroin",
            "nsfw", "porn", "nude", "yiff"
        ]
        
        for keyword in inappropriateKeywords {
            if lowercaseText.contains(keyword) {
                let safeContexts = ["prevent", "avoid", "protect", "safety", "security", 
                                   "fiction", "story", "movie", "book", "game", "history"]
                let hasSafeContext = safeContexts.contains { lowercaseText.contains($0) }
                if !hasSafeContext {
                    return true
                }
            }
        }
        return false
    }
    
    /// Whether a prompt dispatched from another device is a picture request.
    ///
    /// A dispatched run is a background run, and background runs skip the
    /// image detection a typed prompt gets (it can ask the person to confirm
    /// and a background run cannot). That left a prompt sent with an
    /// image-only model (gpt-image-*, grok-imagine-*, an Imagen/Gemini image
    /// model) on the executing device's TEXT path, which quietly swaps the
    /// image model for a chat model and answers in words — the sender asked
    /// for a picture and got a paragraph. The sender's choice of an image-only
    /// model is unambiguous, so it is enough: wording is still never used.
    static func dispatchedPromptMakesPicture(_ prompt: String, provider: ModelProvider?, model: String?) -> Bool {
        guard let provider, let model else { return false }
        return imageGenerationType(prompt, provider: provider, model: model, codeModeActive: false) == .modelBased
    }

    /// Whether a send is a picture request: by the conversation's own model
    /// (an image-only model always is) or by its wording (needs confirming).
    static func imageGenerationType(
        _ text: String, provider conversationProvider: ModelProvider, model conversationModel: String,
        codeModeActive: Bool
    ) -> ChatView.ImageDetectionResult {
        let lowercaseText = text.lowercased()

        // EXCLUSION: If user is asking to write/create a PROMPT, not generate actual image/video
        let promptWritingPatterns = [
            "write a prompt", "write me a prompt", "write a video prompt", "write an image prompt",
            "create a prompt", "create me a prompt", "make a prompt",
            "generate a prompt", "come up with a prompt", "suggest a prompt",
            "video ai prompt", "image ai prompt", "video prompt",
            "prompt for video", "prompt for image", "prompt that will",
            "dalle prompt", "dall-e prompt", "midjourney prompt"
        ]
        let isAskingForPrompt = promptWritingPatterns.contains { lowercaseText.contains($0) }
        if isAskingForPrompt {
            return .none
        }

        // Check if an image-only model is selected FOR THIS CONVERSATION
        if conversationProvider == .drawThings || conversationProvider == .comfyUI || conversationProvider == .localAI {
            return .modelBased
        } else if conversationProvider == .openai {
            if conversationModel.hasPrefix("gpt-image-") {
                return .modelBased
            }
        } else if conversationProvider == .grok {
            if conversationModel.hasPrefix("grok-imagine-") {
                return .modelBased
            }
        } else if conversationProvider == .gemini {
            if ModelSelectionHelper.isGeminiImageModel(conversationModel) {
                return .modelBased
            }
        }

        // Skip keyword-based image detection when Code Mode is active —
        // code prompts routinely contain words like "create", "generate", "image"
        // without intending to produce an actual image.
        if codeModeActive {
            return .none
        }

        // Check for keyword-based detection
        let imageKeywords = ["generate", "create", "draw", "make", "produce", "design"]
        let imageNouns = ["image", "picture", "photo", "artwork", "illustration", "drawing", "painting", "graphic"]

        let hasImageAction = imageKeywords.contains { lowercaseText.contains($0) }
        let hasImageNoun = imageNouns.contains { lowercaseText.contains($0) }

        if hasImageAction && hasImageNoun {
            return .keywordBased
        }

        return .none
    }

    /// Video is only ever made by an explicitly selected video model.
    static func isVideoGenerationRequest(provider conversationProvider: ModelProvider, model conversationModel: String) -> Bool {
        // ONLY trigger video generation when a video model is explicitly selected
        // Video generation is expensive and should never auto-trigger based on keywords
        // OpenAI makes no video: Sora and the Videos API were shut down on
        // September 24, 2026, so a conversation still carrying "sora-2" is a
        // plain chat with whatever OpenAI answers.

        // Check for Grok video models (grok-imagine-video, grok-imagine-video-1.5)
        if conversationProvider == .grok {
            if conversationModel.hasPrefix("grok-imagine-video") {
                return true
            }
        }

        // Check for Gemini video models (Omni Flash, or a legacy Veo id)
        if conversationProvider == .gemini {
            if ModelSelectionHelper.isGeminiVideoModel(conversationModel) {
                return true
            }
        }

        // Never trigger video generation automatically based on keywords
        // User must explicitly select a video model to generate videos
        return false
    }

    /// What is left to voice of `spokenText`, given everything already
    /// spoken; nil when nothing is.
    ///
    /// Two completion handlers flush TTS — the streaming path (which speaks
    /// sentence by sentence and then zeroes spokenWordCount) and
    /// resetStateAfterBotFinishes (which flushes EVERYTHING once the counter
    /// has been zeroed). Comparing against what has actually been voiced works
    /// regardless of the route taken.
    static func textToSpeak(_ spokenText: String, alreadySaid accumulated: String) -> String? {
        let candidate = collapseWhitespace(spokenText)
        let alreadySaid = collapseWhitespace(accumulated)

        if !candidate.isEmpty, !alreadySaid.isEmpty {
            if candidate.hasPrefix(alreadySaid) {
                // The final flush hands over the WHOLE response, which starts
                // with everything the incremental path already voiced. Speak
                // only the tail. A plain "is it contained?" test was not enough:
                // when the full text carried even a few characters the fragments
                // missed, the check failed and the entire reply was read again.
                let remainder = String(candidate.dropFirst(alreadySaid.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return remainder.isEmpty ? nil : remainder
            } else if alreadySaid.contains(candidate) {
                return nil
            }
        }
        return spokenText
    }

    /// Whitespace-insensitive comparison: the incremental path splits on spaces
    /// and rejoins, so fragment spacing does not match the original exactly.
    static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
    /// The prompts a remote dispatch queues for one send: a template's
    /// permutations (with or without the "templated:" prefix), or the text
    /// itself, repeated `repeatCount` times for a repeat.
    static func remoteDispatchPrompts(
        for inputText: String, disableTemplate: Bool,
        executionType: QueuedPrompt.ExecutionType, repeatCount: Int
    ) -> (isTemplate: Bool, prompts: [String]) {
        let hasPrefix = PromptTemplateParser.isTemplatedPrompt(inputText)
        let isTemplate = !disableTemplate && (hasPrefix || {
            // Also check for raw template syntax ({text,text} pattern) without "templated:" prefix
            let regex = try? NSRegularExpression(pattern: "\\{[^}]*,[^}]*\\}", options: [])
            let range = NSRange(inputText.startIndex..., in: inputText)
            return regex?.firstMatch(in: inputText, options: [], range: range) != nil
        }())
        var prompts: [String] = []

        if isTemplate {
            // For prompts with "templated:" prefix, extract the template content
            // For raw template syntax, use the text as-is for parsing
            let templateText = hasPrefix ? PromptTemplateParser.extractTemplate(inputText) : inputText
            if let permutations = try? PromptTemplateParser.generatePermutations(templateText), permutations.count > 1 {
                prompts = permutations
                print("📤 Template detected: \(permutations.count) permutations")
            } else {
                // Template parsing failed or single result — treat as single prompt
                prompts = [inputText]
            }
        } else {
            prompts = [inputText]
        }

        // For repeats, duplicate the prompt list
        if executionType == .repeat && repeatCount > 1 {
            var repeated: [String] = []
            for _ in 1...repeatCount {
                repeated.append(contentsOf: prompts)
            }
            prompts = repeated
        }
        return (isTemplate, prompts)
    }

}

/// The NotificationCenter observers ChatView registers in onAppear: held here, per owning view instance, so a second appearance of the same view replaces
/// its own set instead of adding a duplicate (round 17) and a second window leaves the first window's set alone (round 18).
final class ChatViewObservers: @unchecked Sendable {
    static let shared = ChatViewObservers()
    private let lock = NSLock()
    private var tokens: [UUID: [NSObjectProtocol]] = [:]
    func add(owner: UUID, _ token: NSObjectProtocol) { lock.lock(); tokens[owner, default: []].append(token); lock.unlock() }
    func removeAll(owner: UUID) {
        lock.lock(); let old = tokens.removeValue(forKey: owner) ?? []; lock.unlock()
        for t in old { NotificationCenter.default.removeObserver(t) }
    }
    /// How many observers `owner` holds (tests).
    func count(owner: UUID) -> Int { lock.lock(); defer { lock.unlock() }; return tokens[owner]?.count ?? 0 }
}

// MARK: - Remote dispatch settings overrides

/// Keys set in UserDefaults for the length of one job and put back after:
/// a key that was unset is removed again, not left at the job's value.
struct DefaultsOverrideScope {
    private var saved: [(key: String, value: Any?)] = []

    static func apply(_ overrides: [String: Any], defaults: UserDefaults = .standard) -> DefaultsOverrideScope {
        var scope = DefaultsOverrideScope()
        for key in overrides.keys.sorted() {
            scope.saved.append((key, defaults.object(forKey: key)))
            defaults.set(overrides[key], forKey: key)
        }
        return scope
    }

    func restore(defaults: UserDefaults = .standard) {
        for (key, value) in saved {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
    }
}

/// The UserDefaults a sender's generation settings stand in for on the
/// executing device. Only what the sender set is included.
enum RemoteDispatchOverrides {

    static func drawThings(_ settings: QueuedPrompt.DrawThingsSettings) -> [String: Any] {
        var overrides: [String: Any] = [:]
        if let v = settings.steps { overrides["DrawThings_Steps"] = v }
        if let v = settings.guidanceScale { overrides["DrawThings_GuidanceScale"] = v }
        if let v = settings.width { overrides["DrawThings_Width"] = v }
        if let v = settings.height { overrides["DrawThings_Height"] = v }
        if let v = settings.seed { overrides["DrawThings_Seed"] = v }
        if let v = settings.sampler { overrides["DrawThings_Sampler"] = v }
        if let v = settings.strength { overrides["DrawThings_Strength"] = v }
        if let v = settings.numFrames { overrides["DrawThings_NumFrames"] = v }
        if let v = settings.framesPerSecond { overrides["DrawThings_FPS"] = v }
        if let v = settings.negativePrompt { overrides["DrawThings_NegativePrompt"] = v }
        return overrides
    }

    static func image(_ settings: QueuedPrompt.ImageSettings) -> [String: Any] {
        var overrides: [String: Any] = [:]
        if let v = settings.size { overrides["ImageGeneration_Size"] = v }
        if let v = settings.quality { overrides["ImageGeneration_Quality"] = v }
        if let v = settings.geminiAspectRatio { overrides["GeminiImage_AspectRatio"] = v }
        if let v = settings.geminiImageSize { overrides["GeminiImage_Size"] = v }
        if let v = settings.geminiPersonGeneration { overrides["GeminiImage_PersonGeneration"] = v }
        if let v = settings.grokAspectRatio { overrides["GrokImage_AspectRatio"] = v }
        if let v = settings.grokResolution { overrides["GrokImage_Resolution"] = v }
        return overrides
    }
}

// MARK: - Which engine makes a picture

/// A choice of engine for one picture request.
struct ImageGenerationRoute: Equatable {
    var provider: ModelProvider
    var model: String
    /// "local" for on-device engines, which need no key.
    var apiKey: String?
    /// The conversation asked for this provider by name, so a missing key is
    /// an error to report rather than a reason to try another provider.
    var isExplicit: Bool
}

enum ImageGenerationRouting {

    /// The engine a conversation's own provider calls for, or nil when its
    /// provider doesn't make pictures (or Grok has no credentials), in which
    /// case the fallbacks apply.
    static func explicitRoute(
        provider: ModelProvider, model: String, onDeviceModelName: String?, drawThingsModel: String,
        grokKey: () -> String?, openAIKey: () -> String?, geminiKey: () -> String?
    ) -> ImageGenerationRoute? {
        switch provider {
        case .local, .appleIntelligence:
            guard let onDeviceModelName else { return nil }
            return ImageGenerationRoute(provider: .local, model: onDeviceModelName, apiKey: "local", isExplicit: true)
        case .drawThings:
            return ImageGenerationRoute(
                provider: .drawThings, model: drawThingsModel.isEmpty ? "draw-things" : drawThingsModel,
                apiKey: "local", isExplicit: true)
        case .comfyUI:
            return ImageGenerationRoute(
                provider: .comfyUI, model: model.isEmpty ? "comfyui" : model, apiKey: "local", isExplicit: true)
        case .localAI:
            return ImageGenerationRoute(
                provider: .localAI, model: model.isEmpty ? "localai" : model, apiKey: "local", isExplicit: true)
        case .grok:
            guard let key = grokKey(), !key.isEmpty else { return nil }
            return ImageGenerationRoute(provider: .grok, model: model, apiKey: key, isExplicit: true)
        case .openai:
            return ImageGenerationRoute(provider: .openai, model: model, apiKey: openAIKey(), isExplicit: true)
        case .gemini:
            return ImageGenerationRoute(provider: .gemini, model: model, apiKey: geminiKey(), isExplicit: true)
        case .anthropic, .claudeAgent, .ollama, .openAICompatible, .bedrock:
            return nil
        }
    }

    /// Where a request goes when its conversation named no usable engine:
    /// Draw Things when a server is set, else Grok, else OpenAI; nil when
    /// none has what it needs.
    static func fallbackRoute(
        drawThingsServerURL: String, drawThingsModel: String,
        grokKey: () -> String?, grokModel: String,
        openAIKey: () -> String?, openAIModel: String,
        comfyUIServerURL: String = "", comfyUIModel: String = "",
        localAIServerURL: String = "", localAIModel: String = ""
    ) -> ImageGenerationRoute? {
        if !drawThingsServerURL.isEmpty {
            return ImageGenerationRoute(
                provider: .drawThings, model: drawThingsModel.isEmpty ? "draw-things" : drawThingsModel,
                apiKey: "local", isExplicit: false)
        }
        if !comfyUIServerURL.isEmpty {
            return ImageGenerationRoute(
                provider: .comfyUI, model: comfyUIModel.isEmpty ? "comfyui" : comfyUIModel,
                apiKey: "local", isExplicit: false)
        }
        if !localAIServerURL.isEmpty, !localAIModel.isEmpty {
            return ImageGenerationRoute(provider: .localAI, model: localAIModel, apiKey: "local", isExplicit: false)
        }
        if let key = grokKey(), !key.isEmpty {
            return ImageGenerationRoute(provider: .grok, model: grokModel, apiKey: key, isExplicit: false)
        }
        if let key = openAIKey(), !key.isEmpty {
            return ImageGenerationRoute(provider: .openai, model: openAIModel, apiKey: key, isExplicit: false)
        }
        return nil
    }
}

// MARK: - Model selections

/// The model picked for each provider. A send copies the one for its
/// provider onto the conversation, so the mapping lives in one place.
struct ChatModelSelections: Equatable {
    var openAI = ""
    var grok = ""
    var anthropic = ""
    var claudeAgent = ""
    var gemini = ""
    var ollama = ""
    var customEndpoint = ""
    var drawThings = ""
    var comfyUI = ""
    var localAI = ""
    var bedrock = ""
    var local = ""

    /// What a conversation on `provider` should have as its model.
    func model(for provider: ModelProvider) -> String {
        switch provider {
        case .openai: return openAI
        case .grok: return grok
        case .anthropic: return anthropic
        case .claudeAgent: return claudeAgent
        case .gemini: return gemini
        case .ollama: return ollama
        case .openAICompatible: return customEndpoint
        case .drawThings: return drawThings
        case .comfyUI: return comfyUI.isEmpty ? "comfyui" : comfyUI
        case .localAI: return localAI
        case .bedrock: return bedrock
        case .appleIntelligence: return "Apple Intelligence"
        case .local: return local
        }
    }

    /// What is remembered as the last model used. Draw Things is remembered
    /// by a fixed tag rather than its checkpoint.
    func lastUsedModel(for provider: ModelProvider) -> String {
        provider == .drawThings ? "draw-things" : model(for: provider)
    }

    /// The provider and model a send will use: the chosen cloud provider
    /// when "use selected model" is on, otherwise the local model.
    static func current(
        useSelectedModel: Bool, cloudProvider: ModelProvider, selections: ChatModelSelections
    ) -> (provider: ModelProvider, model: String) {
        guard useSelectedModel else { return (.local, selections.local) }
        return (cloudProvider, selections.model(for: cloudProvider))
    }
}

// MARK: - Chat presentation

/// Wording, icons and template escaping the chat screen needs, kept out of
/// the view so each can be table-tested. ChatView's own helpers delegate here.
enum ChatPresentation {

    /// Icon beside a tool call in the chat transcript.
    static func inlineToolIcon(for tool: String) -> String {
        switch tool {
        case "read_file": return "doc.text"
        case "write_file": return "doc.text.fill"
        case "edit_file": return "pencil"
        case "list_files": return "folder"
        case "run_command": return "terminal"
        case "web_search": return "magnifyingglass"
        case "web_fetch": return "globe"
        default: return "wrench"
        }
    }

    /// Icon beside a tool call in a remote approval card.
    static func approvalToolIcon(for tool: String) -> String {
        switch tool {
        case "read_file": return "doc.text"
        case "write_file": return "doc.badge.plus"
        case "edit_file": return "pencil"
        case "run_command": return "terminal"
        case "web_search", "search": return "magnifyingglass"
        case "git_diff": return "arrow.left.arrow.right"
        case "list_files": return "folder"
        default: return "wrench"
        }
    }

    /// Whether text has a `{`, `}` or `,` that is not escaped with a
    /// backslash. Text opening with "templated:" is deliberate syntax.
    static func containsUnescapedTemplateBrackets(_ text: String) -> Bool {
        if text.lowercased().hasPrefix("templated:") {
            return false
        }
        var index = text.startIndex
        while index < text.endIndex {
            let char = text[index]
            if char == "{" || char == "}" || char == "," {
                if index > text.startIndex, text[text.index(before: index)] == "\\" {
                    index = text.index(after: index)
                    continue
                }
                return true
            }
            index = text.index(after: index)
        }
        return false
    }

    /// Puts a backslash before every unescaped `{`, `}` and `,`.
    static func escapeTemplateBrackets(_ text: String) -> String {
        var result = ""
        var index = text.startIndex
        while index < text.endIndex {
            let char = text[index]
            if char == "{" || char == "}" || char == "," {
                if index > text.startIndex, text[text.index(before: index)] == "\\" {
                    result.append(char)
                    index = text.index(after: index)
                    continue
                }
                result.append("\\")
                result.append(char)
            } else {
                result.append(char)
            }
            index = text.index(after: index)
        }
        return result
    }

    /// Turns pasted lines into a "templated:" prompt with one `{…}` group per
    /// line, escaping what is inside each.
    static func formatAsTemplatedPrompt(_ text: String) -> String {
        // `isNewline`, not "\n": Swift reads CRLF as a single character, so
        // splitting on "\n" alone left a Windows-style paste as one group.
        let lines = text.split(whereSeparator: \.isNewline)
        if lines.isEmpty {
            return text
        }
        var result = "templated: "
        for (index, line) in lines.enumerated() {
            let cleanedLine = line.replacingOccurrences(of: "\r", with: " ")
                                 .replacingOccurrences(of: "\n", with: " ")
                                 .trimmingCharacters(in: .whitespaces)
            result += "{\(escapeTemplateBrackets(cleanedLine))}"
            if index < lines.count - 1 {
                result += " "
            }
        }
        return result
    }

    /// A change to the input box counts as a paste when more than one
    /// character arrived at once around the old text.
    static func isPasteOperation(newValue: String, oldValue: String) -> Bool {
        let addedLength = newValue.count - oldValue.count
        return addedLength > 1 && (oldValue.isEmpty || newValue.hasPrefix(oldValue)
                                   || newValue.hasSuffix(oldValue) || newValue.contains(oldValue))
    }

    static func modelDisplayName(provider: ModelProvider, model: String) -> String {
        switch provider {
        case .openai:
            return "OpenAI \(model)"
        case .grok:
            return "Grok \(model)"
        case .anthropic:
            return "Claude \(model)"
        case .claudeAgent:
            return "Claude Agent \(model)"
        case .gemini:
            return "Gemini \(model)"
        case .ollama:
            return "Ollama \(model)"
        case .openAICompatible:
            return "\(CustomEndpointSettings.displayLabel) \(model)"
        case .drawThings:
            return "Draw Things \(model)"
        case .comfyUI:
            return "ComfyUI \(ComfyUISettings.displayName(for: model))"
        case .localAI:
            return "LocalAI \(model)"
        case .bedrock:
            return "Bedrock \(model)"
        case .appleIntelligence:
            return "Apple Intelligence"
        case .local:
            return "Local \(model)"
        }
    }

    static func ordinal(_ value: Int) -> String {
        switch value {
        case 1: return "1st"
        case 2: return "2nd"
        case 3: return "3rd"
        default: return "\(value)th"
        }
    }

    static func clipLength(_ frames: Int, fps: Int) -> String {
        let seconds = Double(frames) / Double(max(1, fps))
        return String(format: "%d frames · %.1fs", frames, seconds)
    }

    static func localModelDisplayName(_ modelFilename: String) -> String {
        if modelFilename == "gemma-4-e2b-it-4bit" {
            return "Gemma 4 E2B"
        }
        return modelFilename.replacingOccurrences(of: ".gguf", with: "")
    }

    /// The drawer row title: a "New Chat" borrows its first user message.
    static func conversationTitle(_ conversation: Conversation) -> String {
        if conversation.title == "New Chat" {
            if let firstUserMessage = conversation.messages.first(where: { $0.isCurrentUser }) {
                let content = firstUserMessage.content
                let maxLength = 50
                if content.count > maxLength {
                    return String(content.prefix(maxLength)) + "..."
                } else {
                    return content
                }
            }
            // "New Chat" is the stored default and is compared against all
            // over the app, so it stays English on disk and is translated
            // only here.
            return String(localized: "New Chat")
        }
        return conversation.title
    }

    /// A message's text as it goes into the exported HTML page. The user's
    /// is escaped in full with line breaks kept; an assistant reply is left
    /// as markdown for the page to render, with `&` and every `<` escaped.
    ///
    /// The reply is first PARSED as HTML by the page (and run with scripts on)
    /// and only then read back with `textContent` for marked, so any tag left
    /// in it is a live element for that first parse: a block list of tag names
    /// and handler spellings (`<details open/ontoggle=...>` has no space before
    /// `on`) cannot be complete. With no `<` left there is nothing to parse;
    /// `textContent` gives marked the original text, and the page's renderer
    /// shows raw HTML as text and keeps only web / mail links.
    static func exportedMessageContent(_ content: String, isUser: Bool) -> String {
        if isUser {
            return content
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
                .replacingOccurrences(of: "\n", with: "<br>")
        }
        return content
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
    }

    /// Text placed inside the exported page's HTML (title, model badge).
    static func htmlEscaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// Tokens for one agentic turn: what the API reported, or a quarter of
    /// the characters (never less than one) when it reported nothing.
    static func tokenCount(reported: Int, text: String) -> Int {
        reported > 0 ? reported : max(1, text.count / 4)
    }

    /// The status line a remote code session shows while it works.
    static func codeSessionProgress(step: Int, of maxSteps: Int, tool: String, tokens: Int, cost: Double) -> String {
        let tokenStr = tokens >= 1000 ? String(format: "~%.1fk tokens", Double(tokens) / 1000.0) : "\(tokens) tokens"
        let costStr = cost > 0.0001 ? String(format: " · $%.3f", cost) : ""
        return "🔧 Running code session...\nStep \(step)/\(maxSteps) · \(tool) · \(tokenStr)\(costStr)"
    }

    /// Whether a message should show a live picture preview, and for which
    /// conversation: only the trailing message, only while it has no picture.
    /// The preview normally belongs to the assistant's placeholder bubble; on
    /// the device that dispatched the prompt there is none, so it attaches to
    /// the user's message, and only while the executing device reports progress.
    static func livePreviewConversationID(
        message: Message, in messages: [Message], conversationID: UUID, hasRemoteProgress: Bool
    ) -> UUID? {
        guard message.imageFilename == nil, messages.last?.id == message.id else { return nil }
        if message.isCurrentUser {
            return hasRemoteProgress ? conversationID : nil
        }
        return conversationID
    }

    /// Seconds left in a local template run from its own average, nil until
    /// it has a measurable pace.
    static func templateETA(current: Int, total: Int, startedAt: Date?, now: Date) -> TimeInterval? {
        guard total > 0, current > 0, current < total, let started = startedAt else {
            return nil
        }
        let elapsed = now.timeIntervalSince(started)
        guard elapsed > 0 else { return nil }
        return elapsed / Double(current) * Double(total - current)
    }
}

// MARK: - Prompt Template Parser

class PromptTemplateParser {
    static let magicPrefix = "templated:"
    static let maxPermutations = 10_000  // Maximum allowed permutations to prevent overflow

    enum TemplateError: Error {
        case tooManyPermutations(estimated: Int, limit: Int)
        case arithmeticOverflow

        var localizedDescription: String {
            switch self {
            case .tooManyPermutations(let estimated, let limit):
                return "Template would generate \(estimated) permutations, exceeding the limit of \(limit). Please simplify your template."
            case .arithmeticOverflow:
                return "Template complexity caused arithmetic overflow. Please simplify your template by reducing the number of options or nesting levels."
            }
        }
    }

    /// Check if a prompt uses templating
    static func isTemplatedPrompt(_ prompt: String) -> Bool {
        return prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .hasPrefix(magicPrefix)
    }

    /// Extract the template content (removes the magic prefix)
    static func extractTemplate(_ prompt: String) -> String {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix(magicPrefix) {
            let startIndex = trimmed.index(trimmed.startIndex, offsetBy: magicPrefix.count)
            return String(trimmed[startIndex...]).trimmingCharacters(in: .whitespaces)
        }
        return trimmed
    }

    /// Create a lazy sequence that generates permutations on-demand (recommended for complex templates)
    /// This avoids arithmetic overflow and memory issues by generating one permutation at a time
    static func permutationSequence(_ template: String) -> TemplatePermutationSequence {
        return TemplatePermutationSequence(template: template)
    }

    /// Parse template and generate all permutations (with recursive support)
    /// Use permutationSequence() for complex templates to avoid overflow
    /// Throws TemplateError if the template would generate too many permutations
    static func generatePermutations(_ template: String) throws -> [String] {
        let results = try expandTemplate(template)
        return results.map { unescapeString($0) }
    }

    /// Recursively expand template patterns with overflow protection
    private static func expandTemplate(_ template: String) throws -> [String] {
        // Parse the template to find all {choice} patterns at this level
        var results: [String] = [""]
        var currentIndex = template.startIndex

        while currentIndex < template.endIndex {
            let char = template[currentIndex]

            // Check for escape sequences
            if char == "\\" && template.index(after: currentIndex) < template.endIndex {
                let nextChar = template[template.index(after: currentIndex)]
                if nextChar == "{" || nextChar == "}" || nextChar == "," || nextChar == "\\" {
                    // Escaped character - add to all current results
                    let escapedPair = String(char) + String(nextChar)
                    results = results.map { $0 + escapedPair }
                    currentIndex = template.index(currentIndex, offsetBy: 2)
                    continue
                }
            }

            // Check for template pattern start
            if char == "{" {
                // Find matching closing brace
                guard let closingIndex = findMatchingBrace(in: template, startingAt: currentIndex) else {
                    // No matching brace, treat as literal
                    results = results.map { $0 + String(char) }
                    currentIndex = template.index(after: currentIndex)
                    continue
                }

                // Extract content between braces
                let contentStart = template.index(after: currentIndex)
                let content = String(template[contentStart..<closingIndex])

                // Split by commas (respecting escaping and nesting)
                let options = splitByComma(content)

                // Recursively expand each option
                var expandedOptions: [[String]] = []
                for option in options {
                    let trimmed = option.trimmingCharacters(in: .whitespaces)
                    let expanded = try expandTemplate(trimmed)
                    expandedOptions.append(expanded)
                }

                // Calculate total permutations that will be generated.
                // The options of one group are alternatives, so the group
                // contributes the SUM of its options' expansions, and that
                // multiplies what came before it. (Multiplying the options'
                // counts together made every flat group count as one, so the
                // limit never applied to an ordinary "{a,b,c}{d,e,f}…"
                // template and a huge one was generated eagerly.)
                // Checked arithmetic, so a giant template reports overflow
                // instead of trapping.
                var alternatives = 0
                for optionGroup in expandedOptions {
                    let (sum, overflowed) = alternatives.addingReportingOverflow(optionGroup.count)
                    if overflowed { throw TemplateError.arithmeticOverflow }
                    alternatives = sum
                }
                let (estimatedPermutations, overflowed) = results.count.multipliedReportingOverflow(by: alternatives)
                if overflowed { throw TemplateError.arithmeticOverflow }

                // Check if we exceed the limit
                if estimatedPermutations > maxPermutations {
                    throw TemplateError.tooManyPermutations(estimated: estimatedPermutations, limit: maxPermutations)
                }

                // Generate Cartesian product: current results × expanded options
                var newResults: [String] = []
                for currentResult in results {
                    for optionGroup in expandedOptions {
                        for expandedOption in optionGroup {
                            newResults.append(currentResult + expandedOption)
                        }
                    }
                }
                results = newResults

                // Move past the closing brace
                currentIndex = template.index(after: closingIndex)
            } else {
                // Regular character - add to all current results
                results = results.map { $0 + String(char) }
                currentIndex = template.index(after: currentIndex)
            }
        }

        return results
    }

    /// Find the matching closing brace for an opening brace (respecting nesting and escaping)
    static func findMatchingBrace(in template: String, startingAt openIndex: String.Index) -> String.Index? {
        var depth = 0
        var currentIndex = openIndex

        while currentIndex < template.endIndex {
            let char = template[currentIndex]

            // Check for escape sequences
            if char == "\\" && template.index(after: currentIndex) < template.endIndex {
                let nextChar = template[template.index(after: currentIndex)]
                if nextChar == "{" || nextChar == "}" || nextChar == "," || nextChar == "\\" {
                    // Skip escaped character
                    currentIndex = template.index(currentIndex, offsetBy: 2)
                    continue
                }
            }

            if char == "{" {
                depth += 1
            } else if char == "}" {
                depth -= 1
                if depth == 0 {
                    return currentIndex
                }
            }

            currentIndex = template.index(after: currentIndex)
        }

        return nil // No matching brace found
    }

    /// Split string by comma, respecting escaping and brace nesting
    static func splitByComma(_ content: String) -> [String] {
        var parts: [String] = []
        var currentPart = ""
        var braceDepth = 0
        var index = content.startIndex

        while index < content.endIndex {
            let char = content[index]

            // Check for escape sequences
            if char == "\\" && content.index(after: index) < content.endIndex {
                let nextChar = content[content.index(after: index)]
                if nextChar == "{" || nextChar == "}" || nextChar == "," || nextChar == "\\" {
                    // Add escaped pair to current part
                    currentPart.append(char)
                    currentPart.append(nextChar)
                    index = content.index(index, offsetBy: 2)
                    continue
                }
            }

            // Track brace depth
            if char == "{" {
                braceDepth += 1
                currentPart.append(char)
            } else if char == "}" {
                braceDepth -= 1
                currentPart.append(char)
            } else if char == "," && braceDepth == 0 {
                // Top-level comma - split here
                parts.append(currentPart)
                currentPart = ""
            } else {
                currentPart.append(char)
            }

            index = content.index(after: index)
        }

        // Add the last part
        if !currentPart.isEmpty || !parts.isEmpty {
            parts.append(currentPart)
        }

        return parts.isEmpty ? [""] : parts
    }

    /// Unescape backslash sequences in final output
    static func unescapeString(_ escaped: String) -> String {
        var result = ""
        var index = escaped.startIndex

        while index < escaped.endIndex {
            let char = escaped[index]

            if char == "\\" && escaped.index(after: index) < escaped.endIndex {
                let nextChar = escaped[escaped.index(after: index)]
                if nextChar == "{" || nextChar == "}" || nextChar == "," || nextChar == "\\" {
                    // Unescape: \{ -> {, \} -> }, \, -> ,, \\ -> \
                    result.append(nextChar)
                    index = escaped.index(index, offsetBy: 2)
                    continue
                }
            }

            result.append(char)
            index = escaped.index(after: index)
        }

        return result
    }

    /// Get count of permutations without generating them all
    /// Throws TemplateError if the template would generate too many permutations
    static func countPermutations(_ template: String) throws -> Int {
        let permutations = try generatePermutations(template)
        return permutations.count
    }
}

// MARK: - Template Tree

/// A templated prompt as a tree the user can switch parts of on and off.
///
/// `{a,b,c}` is a GROUP of three OPTIONS; an option's body can itself contain
/// groups (`{red {big,small} car,blue truck}`), which is what makes it a tree.
/// The permutation count follows directly from the shape: a group contributes
/// the SUM of its enabled options' counts, and things side by side multiply.
/// Switching an option off removes its subtree, so the count shrinks or grows
/// as the user toggles — and the permutations that finally run are generated
/// from the same tree, so what the dialog counted is what is sent.
///
/// Parsing mirrors `PromptTemplateParser.expandTemplate` exactly (same escapes,
/// same comma/brace rules, same option trimming), so with nothing switched off
/// the tree yields precisely the permutations the parser would have.
struct TemplateTree: Equatable {

    struct Sequence: Equatable {
        var parts: [Part] = []
    }

    enum Part: Equatable {
        /// Text with escape sequences still in place; unescaped on output.
        case literal(String)
        case group(Group)
    }

    struct Group: Equatable, Identifiable {
        let id: String
        var options: [Option]
    }

    struct Option: Equatable, Identifiable {
        let id: String
        var body: Sequence
    }

    var root: Sequence

    // MARK: Parsing

    static func parse(_ template: String) -> TemplateTree {
        TemplateTree(root: parseSequence(template, idPrefix: "r"))
    }

    private static func parseSequence(_ template: String, idPrefix: String) -> Sequence {
        var parts: [Part] = []
        var literal = ""
        var groupNumber = 0
        var index = template.startIndex

        func flushLiteral() {
            if !literal.isEmpty { parts.append(.literal(literal)); literal = "" }
        }

        while index < template.endIndex {
            let char = template[index]

            // Escape pairs stay in the literal verbatim; they are unescaped
            // once, on output, exactly as the parser does.
            if char == "\\", template.index(after: index) < template.endIndex {
                let next = template[template.index(after: index)]
                if next == "{" || next == "}" || next == "," || next == "\\" {
                    literal.append(char)
                    literal.append(next)
                    index = template.index(index, offsetBy: 2)
                    continue
                }
            }

            if char == "{",
               let closing = PromptTemplateParser.findMatchingBrace(in: template, startingAt: index) {
                flushLiteral()
                let content = String(template[template.index(after: index)..<closing])
                let groupID = "\(idPrefix).g\(groupNumber)"
                groupNumber += 1
                let options = PromptTemplateParser.splitByComma(content).enumerated().map { offset, raw in
                    let optionID = "\(groupID).o\(offset)"
                    let trimmed = raw.trimmingCharacters(in: .whitespaces)
                    return Option(id: optionID, body: parseSequence(trimmed, idPrefix: optionID))
                }
                parts.append(.group(Group(id: groupID, options: options)))
                index = template.index(after: closing)
                continue
            }

            literal.append(char)
            index = template.index(after: index)
        }
        flushLiteral()
        return Sequence(parts: parts)
    }

    // MARK: Counting

    /// How many prompts the template makes with `disabled` options switched
    /// off. Saturates instead of trapping, like the lazy path.
    func count(disabled: Set<String> = []) -> Int {
        Self.count(root, disabled: disabled)
    }

    private static func multiply(_ a: Int, _ b: Int) -> Int {
        let (product, overflow) = a.multipliedReportingOverflow(by: b)
        return overflow ? Int.max : product
    }

    private static func add(_ a: Int, _ b: Int) -> Int {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? Int.max : sum
    }

    static func count(_ sequence: Sequence, disabled: Set<String>) -> Int {
        var total = 1
        for part in sequence.parts {
            if case .group(let group) = part {
                total = multiply(total, count(group, disabled: disabled))
            }
        }
        return total
    }

    static func count(_ group: Group, disabled: Set<String>) -> Int {
        group.options.reduce(0) { sum, option in
            disabled.contains(option.id) ? sum : add(sum, count(option.body, disabled: disabled))
        }
    }

    // MARK: Generating

    /// The prompts the template makes with `disabled` options switched off, in
    /// the same order the parser produces them, stopping at `limit`.
    func permutations(disabled: Set<String> = [], limit: Int = PromptTemplateParser.maxPermutations) -> [String] {
        Self.expand(root, disabled: disabled, limit: limit).map(PromptTemplateParser.unescapeString)
    }

    private static func expand(_ sequence: Sequence, disabled: Set<String>, limit: Int) -> [String] {
        var results = [""]
        for part in sequence.parts {
            switch part {
            case .literal(let text):
                results = results.map { $0 + text }
            case .group(let group):
                var alternatives: [String] = []
                for option in group.options where !disabled.contains(option.id) {
                    alternatives += expand(option.body, disabled: disabled, limit: limit)
                    if alternatives.count >= limit { break }
                }
                var next: [String] = []
                outer: for prefix in results {
                    for alternative in alternatives {
                        next.append(prefix + alternative)
                        if next.count >= limit { break outer }
                    }
                }
                results = next
            }
            if results.isEmpty { return [] }
        }
        return results
    }

    // MARK: Rows (what the dialog draws)

    struct Row: Identifiable, Equatable {
        enum Kind: Equatable {
            /// A `{…}` section: how many of its options are on, and the
            /// permutations it contributes.
            case group(enabledOptions: Int, totalOptions: Int, count: Int)
            /// One choice. `text` is its body with nested groups shown as "…".
            /// `isOn` is its own switch; `isReachable` is false when an
            /// ancestor option is off (so this row can't matter right now).
            case option(text: String, isOn: Bool, isReachable: Bool, count: Int)
        }
        let id: String
        let depth: Int
        let kind: Kind
    }

    /// The tree flattened to indented rows, depth-first, in template order.
    func rows(disabled: Set<String> = []) -> [Row] {
        var rows: [Row] = []
        Self.appendRows(of: root, depth: 0, reachable: true, disabled: disabled, into: &rows)
        return rows
    }

    private static func appendRows(
        of sequence: Sequence, depth: Int, reachable: Bool, disabled: Set<String>, into rows: inout [Row]
    ) {
        for part in sequence.parts {
            guard case .group(let group) = part else { continue }
            let enabled = group.options.filter { !disabled.contains($0.id) }.count
            rows.append(Row(
                id: group.id,
                depth: depth,
                kind: .group(
                    enabledOptions: enabled,
                    totalOptions: group.options.count,
                    count: count(group, disabled: disabled)
                )
            ))
            for option in group.options {
                let isOn = !disabled.contains(option.id)
                rows.append(Row(
                    id: option.id,
                    depth: depth + 1,
                    kind: .option(
                        text: summary(of: option.body),
                        isOn: isOn,
                        isReachable: reachable,
                        count: count(option.body, disabled: disabled)
                    )
                ))
                appendRows(
                    of: option.body, depth: depth + 2,
                    reachable: reachable && isOn, disabled: disabled, into: &rows
                )
            }
        }
    }

    /// An option's own words, with each nested group shown as "…" — the
    /// nested group's options are their own rows underneath.
    static func summary(of sequence: Sequence) -> String {
        var text = ""
        for part in sequence.parts {
            switch part {
            case .literal(let literal): text += PromptTemplateParser.unescapeString(literal)
            case .group: text += "…"
            }
        }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? String(localized: "(empty)") : trimmed
    }

    /// Every option id, for "turn everything back on" and tests.
    var allOptionIDs: [String] {
        var ids: [String] = []
        func walk(_ sequence: Sequence) {
            for case .group(let group) in sequence.parts {
                for option in group.options { ids.append(option.id); walk(option.body) }
            }
        }
        walk(root)
        return ids
    }
}

// MARK: - Lazy Permutation Sequence

/// Generates template permutations lazily, one at a time, to avoid overflow and memory issues
struct TemplatePermutationSequence: Sequence {
    let template: String

    func makeIterator() -> TemplatePermutationIterator {
        return TemplatePermutationIterator(template: template)
    }
}

/// Iterator that generates permutations on-demand using index-based Cartesian product
struct TemplatePermutationIterator: IteratorProtocol {
    private let structure: TemplateStructure
    private var currentIndex: Int = 0

    init(template: String) {
        self.structure = TemplateStructure.parse(template)
    }

    mutating func next() -> String? {
        guard currentIndex < structure.totalPermutations else { return nil }

        let permutation = structure.generatePermutation(at: currentIndex)
        currentIndex += 1
        return permutation
    }
}

/// Represents the parsed structure of a template for efficient permutation generation
private struct TemplateStructure {
    let parts: [Part]
    let totalPermutations: Int

    enum Part {
        case literal(String)
        case options([String])
    }

    /// Most options one `{...}` group may flatten to (the eager path refuses a template past 10,000 permutations anyway).
    static let maxFlatOptions = 10_000

    static func parse(_ template: String) -> TemplateStructure {
        var parts: [Part] = []
        var currentIndex = template.startIndex

        while currentIndex < template.endIndex {
            let char = template[currentIndex]

            // Check for escape sequences
            if char == "\\" && template.index(after: currentIndex) < template.endIndex {
                let nextChar = template[template.index(after: currentIndex)]
                if nextChar == "{" || nextChar == "}" || nextChar == "," || nextChar == "\\" {
                    // Collect escaped character as literal
                    let unescaped = String(nextChar)
                    if case .literal(let existing) = parts.last {
                        parts[parts.count - 1] = .literal(existing + unescaped)
                    } else {
                        parts.append(.literal(unescaped))
                    }
                    currentIndex = template.index(currentIndex, offsetBy: 2)
                    continue
                }
            }

            // Check for template pattern start
            if char == "{" {
                // Find matching closing brace
                if let closingIndex = findMatchingBrace(in: template, startingAt: currentIndex) {
                    // Extract content between braces
                    let contentStart = template.index(after: currentIndex)
                    let content = String(template[contentStart..<closingIndex])

                    // Split by commas (respecting escaping and nesting)
                    let options = splitByComma(content).map { option in
                        // Recursively parse each option
                        let trimmed = option.trimmingCharacters(in: .whitespaces)
                        return parse(trimmed)
                    }

                    // Flatten nested structures into a single options list
                    var flatOptions: [String] = []
                    // Round 17: bounded. A nested group of 23 two-way choices has 2^23 combinations and 63 saturate Int, so flattening them all
                    // materialised gigabytes (or looped until the app was killed). Beyond `maxFlatOptions` per group the rest is not generated.
                    for optionStructure in options {
                        let room = maxFlatOptions - flatOptions.count
                        guard room > 0 else { break }
                        for i in 0..<min(optionStructure.totalPermutations, room) {
                            flatOptions.append(optionStructure.generatePermutation(at: i))
                        }
                    }

                    parts.append(.options(flatOptions))
                    currentIndex = template.index(after: closingIndex)
                    continue
                }
            }

            // Regular character - add to literals
            let charStr = String(char)
            if case .literal(let existing) = parts.last {
                parts[parts.count - 1] = .literal(existing + charStr)
            } else {
                parts.append(.literal(charStr))
            }
            currentIndex = template.index(after: currentIndex)
        }

        // Calculate total permutations safely. Saturates rather than
        // trapping: this lazy path is exactly where templates too big to
        // expand up front end up, and `*=` on a few dozen groups overflowed
        // Int and crashed the app.
        var total = 1
        for part in parts {
            if case .options(let opts) = part {
                let (product, overflowed) = total.multipliedReportingOverflow(by: opts.count)
                total = overflowed ? Int.max : product
            }
        }

        return TemplateStructure(parts: parts, totalPermutations: total)
    }

    func generatePermutation(at index: Int) -> String {
        var result = ""
        var remainingIndex = index

        // Extract the choice for each options part
        var choices: [String] = []
        var optionCounts: [Int] = []

        for part in parts {
            if case .options(let opts) = part {
                optionCounts.append(opts.count)
            }
        }

        // Convert linear index to multi-dimensional indices
        for count in optionCounts.reversed() {
            choices.insert(String(remainingIndex % count), at: 0)
            remainingIndex /= count
        }

        // Build the permutation
        var choiceIndex = 0
        for part in parts {
            switch part {
            case .literal(let text):
                result += text
            case .options(let opts):
                let optIndex = Int(choices[choiceIndex]) ?? 0
                result += opts[optIndex]
                choiceIndex += 1
            }
        }

        return result
    }

    private static func findMatchingBrace(in template: String, startingAt openIndex: String.Index) -> String.Index? {
        var depth = 0
        var currentIndex = openIndex

        while currentIndex < template.endIndex {
            let char = template[currentIndex]

            // Check for escape sequences
            if char == "\\" && template.index(after: currentIndex) < template.endIndex {
                let nextChar = template[template.index(after: currentIndex)]
                if nextChar == "{" || nextChar == "}" || nextChar == "," || nextChar == "\\" {
                    currentIndex = template.index(currentIndex, offsetBy: 2)
                    continue
                }
            }

            if char == "{" {
                depth += 1
            } else if char == "}" {
                depth -= 1
                if depth == 0 {
                    return currentIndex
                }
            }

            currentIndex = template.index(after: currentIndex)
        }

        return nil
    }

    private static func splitByComma(_ content: String) -> [String] {
        var parts: [String] = []
        var currentPart = ""
        var braceDepth = 0
        var index = content.startIndex

        while index < content.endIndex {
            let char = content[index]

            // Check for escape sequences
            if char == "\\" && content.index(after: index) < content.endIndex {
                let nextChar = content[content.index(after: index)]
                if nextChar == "{" || nextChar == "}" || nextChar == "," || nextChar == "\\" {
                    currentPart.append(char)
                    currentPart.append(nextChar)
                    index = content.index(index, offsetBy: 2)
                    continue
                }
            }

            // Track brace depth
            if char == "{" {
                braceDepth += 1
                currentPart.append(char)
            } else if char == "}" {
                braceDepth -= 1
                currentPart.append(char)
            } else if char == "," && braceDepth == 0 {
                parts.append(currentPart)
                currentPart = ""
            } else {
                currentPart.append(char)
            }

            index = content.index(after: index)
        }

        if !currentPart.isEmpty || !parts.isEmpty {
            parts.append(currentPart)
        }

        return parts.isEmpty ? [""] : parts
    }
}

// MARK: - Model Switch Alerts Modifier
struct ModelSwitchAlertsModifier: ViewModifier {
    @Binding var showingQueueRunningWarning: Bool
    @Binding var pendingModelSwitchProvider: ModelProvider?
    @Binding var pendingModelSwitchModel: String?
    @Binding var showingLocalModelInUseWarning: Bool
    @Binding var pendingLocalModelSwitch: String?
    @Binding var previousLocalModel: String
    let conversationsUsingLocalModel: Set<UUID>
    let onStopQueue: () -> Void
    let onStopLocalModel: () -> Void
    // Image generation confirmation
    @Binding var showImageGenerationConfirm: Bool
    let imageGenerationTargetModel: String
    let onContinueWithText: () -> Void
    let onGenerateImage: () -> Void
    let onCancelRequest: () -> Void

    func body(content: Content) -> some View {
        content
            .alert("Queue Running in Current Conversation", isPresented: $showingQueueRunningWarning) {
                Button("Cancel", role: .cancel) {
                    pendingModelSwitchProvider = nil
                    pendingModelSwitchModel = nil
                }
                Button("Stop Queue", role: .destructive) {
                    onStopQueue()
                    pendingModelSwitchProvider = nil
                    pendingModelSwitchModel = nil
                }
            } message: {
                Text("This conversation is currently running a template or repeat prompt queue. You must stop the queue before switching models.\n\nWould you like to stop the queue now?")
            }
            .alert("Local Model Currently In Use", isPresented: $showingLocalModelInUseWarning) {
                Button("Cancel", role: .cancel) {
                    if !previousLocalModel.isEmpty {
                        UserDefaults.standard.set(previousLocalModel, forKey: "SelectedLocalModel")
                    }
                    pendingLocalModelSwitch = nil
                    previousLocalModel = ""
                }
                Button("Stop & Switch", role: .destructive) {
                    onStopLocalModel()
                    pendingLocalModelSwitch = nil
                    previousLocalModel = ""
                }
            } message: {
                Text("\(conversationsUsingLocalModel.count) \(conversationsUsingLocalModel.count == 1 ? "conversation is" : "conversations are") currently using the local model. Only one local model can run at a time.\n\nWould you like to stop the current local model processing and switch to the new model?")
            }
            .alert("Generate Image?", isPresented: $showImageGenerationConfirm) {
                Button("Generate Image") {
                    onGenerateImage()
                }
                Button("Continue with Text") {
                    onContinueWithText()
                }
                // Neither answer is always right: sometimes the prompt was a
                // mistake, or the wrong model is selected. Without this the only
                // way out of the dialog was to send something.
                Button("Cancel", role: .cancel) {
                    onCancelRequest()
                }
            } message: {
                Text("Your message looks like an image request. Switch to \(imageGenerationTargetModel) to generate an image, or continue with the current text model?")
            }
    }
}

// MARK: - Media Gallery Window Manager

#if os(macOS)
class MediaGalleryWindowManager: NSObject, ObservableObject, NSWindowDelegate {
    private var window: NSWindow?
    private var showMediaGrid: Binding<Bool>?
    var onWindowClose: (() -> Void)?

    func openWindow<Content: View>(with content: Content, showMediaGrid: Binding<Bool>) {
        self.showMediaGrid = showMediaGrid

        // Close existing window if any
        closeWindow()

        let newWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )

        newWindow.title = "Media Gallery"
        newWindow.center()
        newWindow.isReleasedWhenClosed = false
        newWindow.delegate = self
        newWindow.minSize = NSSize(width: 800, height: 600)
        newWindow.contentMinSize = NSSize(width: 800, height: 600)

        // Create hosting view with keyboard support
        let hostingView = KeyboardAwareHostingView(rootView: content, showMediaGrid: showMediaGrid)
        newWindow.contentView = hostingView

        newWindow.makeKeyAndOrderFront(nil)

        // Set focus for keyboard events - ensure view is in window first
        DispatchQueue.main.async { [weak newWindow, weak hostingView] in
            guard let window = newWindow,
                  let view = hostingView,
                  view.window == window else { return }
            window.makeFirstResponder(view)
        }

        self.window = newWindow
    }

    func updateContent<Content: View>(_ content: Content) {
        guard let window = window, let showMediaGrid = showMediaGrid else { return }

        // Preserve the current window frame
        let currentFrame = window.frame

        // Remove old first responder before replacing content
        window.makeFirstResponder(nil)

        let hostingView = KeyboardAwareHostingView(rootView: content, showMediaGrid: showMediaGrid)
        window.contentView = hostingView

        // Restore the frame if it changed
        if window.frame != currentFrame {
            window.setFrame(currentFrame, display: true, animate: false)
        }

        // Restore focus only if view is properly in window
        DispatchQueue.main.async { [weak window, weak hostingView] in
            guard let window = window,
                  let view = hostingView,
                  view.window == window else { return }
            window.makeFirstResponder(view)
        }
    }

    func closeWindow() {
        window?.close()
        window = nil
    }

    // NSWindowDelegate methods
    func windowWillClose(_ notification: Notification) {
        window = nil
        onWindowClose?()
    }
}

class KeyboardAwareHostingView<Content: View>: NSHostingView<Content> {
    private var showMediaGrid: Binding<Bool>

    init(rootView: Content, showMediaGrid: Binding<Bool>) {
        self.showMediaGrid = showMediaGrid
        super.init(rootView: rootView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    required init(rootView: Content) {
        fatalError("init(rootView:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool {
        return true
    }

    override func keyDown(with event: NSEvent) {
        // Only handle in slideshow view
        guard !showMediaGrid.wrappedValue else {
            super.keyDown(with: event)
            return
        }

        let handled: Bool
        switch event.keyCode {
        case 49: // Space bar
            NotificationCenter.default.post(name: .mediaGalleryToggleSlideshow, object: nil)
            handled = true
        case 123: // Left arrow
            NotificationCenter.default.post(name: .mediaGalleryPreviousSlide, object: nil)
            handled = true
        case 124: // Right arrow
            NotificationCenter.default.post(name: .mediaGalleryNextSlide, object: nil)
            handled = true
        default:
            handled = false
        }

        if !handled {
            super.keyDown(with: event)
        }
    }
}

extension Notification.Name {
    static let mediaGalleryToggleSlideshow = Notification.Name("mediaGalleryToggleSlideshow")
    static let mediaGalleryPreviousSlide = Notification.Name("mediaGalleryPreviousSlide")
    static let mediaGalleryNextSlide = Notification.Name("mediaGalleryNextSlide")
}
#endif

// MARK: - Media Gallery Sheet Modifier

struct MediaGallerySheetModifier: ViewModifier {
    @Binding var showingMediaGallery: Bool
    @Binding var showMediaGrid: Bool
    let chatModel: ChatModel
    let slideshowDuration: Double
    let shareSelectedMedia: ([any MediaItem]) -> Void
    let deleteSelectedMedia: ([any MediaItem]) -> Void

    /// Sensitive-content guard (USER QA build 554): observed so a verified
    /// adult revealing an item rebuilds the gallery with the real pixels.
    @ObservedObject private var sensitiveGuard = SensitiveMediaGuard.shared

    #if os(macOS)
    @StateObject private var windowManager = MediaGalleryWindowManager()
    #endif

    /// Stable bulk-block key for the open conversation's gallery (distinct
    /// namespace from per-item / conversation keys so revealing the bulk block
    /// doesn't collide with anything else).
    @MainActor
    private var galleryBulkBlockKey: String {
        "gallery-bulk:\(chatModel.current?.id.uuidString ?? "none")"
    }

    /// True when the open gallery must show ONE bulk block instead of (or on top
    /// of) per-item shields. Cache-read only — never triggers analysis.
    ///
    /// Two reasons to bulk-block:
    ///  1. Enough of the gallery's items have already analyzed sensitive to cross
    ///     the shared SensitiveBulkPolicy threshold (flips on as items scroll in).
    ///  2. DEFENSE IN DEPTH (ari.guards.gallery-bypass-via-menu): the conversation
    ///     is in the sensitive-cover, UNREVEALED state. If the gallery is reached
    ///     by ANY route while the conversation cover is up — even before the
    ///     gallery's own items have been re-analyzed — it must show the block, not
    ///     raw media. This closes the window where a fresh gallery open (its items
    ///     not yet analyzed) would briefly under-count and skip the bulk block.
    ///     Once a verified adult reveals (revealedAllInSession), this goes false
    ///     and the gallery un-blocks with the rest of the session.
    @MainActor
    private var galleryShouldBulkBlock: Bool {
        guard sensitiveGuard.isGuardActive, let conversation = chatModel.current else { return false }
        let keys = buildMediaItems(for: conversation).compactMap {
            ($0 as? SensitiveGuardedMediaItem)?.shieldKey
        }
        let sensitiveCount = keys.filter { sensitiveGuard.anySensitive(in: [$0]) }.count
        if SensitiveBulkPolicy.shouldBulkBlock(sensitiveCount: sensitiveCount,
                                               totalCount: keys.count) {
            return true
        }
        // Conversation-level cover up + unrevealed → block the gallery wholesale.
        return sensitiveGuard.conversationDirectMediaBlocked(
            conversationID: conversation.id,
            flaggedSensitive: sensitiveCount > 0
        )
    }

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .fullScreenCover(isPresented: $showingMediaGallery) {
                PrivacyBlurWrapper {
                    galleryContent
                        // GALLERY BULK-BLOCK (shared MediaStream policy): when a
                        // non-trivial fraction of the open gallery's items are
                        // sensitive, cover the WHOLE gallery with one block; a
                        // verified adult's single Reveal bulk-reveals every item
                        // (one block key), minors never get bulk reveal.
                        .sensitiveSurfaceBlock(
                            blockKey: galleryBulkBlockKey,
                            policy: sensitiveGuard,
                            flaggedSensitive: galleryShouldBulkBlock
                        )
                        // ari.guards.gallery-cover-dismiss (USER QA build 575):
                        // the gallery-bulk surface block covers the gallery's OWN
                        // nav (its Done / back-to-grid bar) and itself offers ONLY
                        // "Reveal All" — no way out. A user who does NOT want to
                        // reveal was STUCK on a blurred full screen. Layer a
                        // persistent Done control ABOVE the surface block, in this
                        // presenting layer, that dismisses the fullScreenCover —
                        // wired to the SAME `showingMediaGallery = false` the
                        // gallery's own onDismiss uses. Shown ONLY while the cover
                        // is actually up + unrevealed (so it never adds chrome when
                        // the gallery's own nav is visible). Reveal-gating is
                        // untouched: this exits the gallery, it never reveals media.
                        .overlay(alignment: .topLeading) {
                            if galleryShouldBulkBlock
                                && !(sensitiveGuard.isRevealed(galleryBulkBlockKey)
                                     && sensitiveGuard.canRevealSensitiveContent) {
                                Button {
                                    showingMediaGallery = false
                                } label: {
                                    Label("Done", systemImage: "chevron.backward")
                                        .font(.body.weight(.semibold))
                                        .labelStyle(.titleAndIcon)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 8)
                                        .background(.ultraThinMaterial, in: Capsule())
                                }
                                .tint(.primary)
                                .padding(.leading, 16)
                                .padding(.top, 12)
                                .accessibilityIdentifier("gallery.sensitiveCover.done")
                                .accessibilityLabel("Done, close media gallery")
                            }
                        }
                        // ari.guards.gallery-bypass-via-menu: a queryable marker so
                        // the XCUITest can assert the gallery shows the BLOCK (not raw
                        // media) whenever it is reached while the bulk block is up.
                        // Mirrors the conversation cover's `chat.sensitiveCover`
                        // marker; 1pt, non-hit-testing so it never blocks the gallery's
                        // own Reveal / Done controls.
                        .overlay(alignment: .top) {
                            if galleryShouldBulkBlock
                                && !(sensitiveGuard.isRevealed(galleryBulkBlockKey)
                                     && sensitiveGuard.canRevealSensitiveContent) {
                                Color.clear
                                    .frame(width: 1, height: 1)
                                    .allowsHitTesting(false)
                                    .accessibilityElement()
                                    .accessibilityIdentifier("chat.sensitiveCover")
                                    .accessibilityLabel("Sensitive content cover shown")
                            }
                        }
                        // FIRST-TAP REVEAL FIX (build 566): the identity keys ONLY
                        // on showMediaGrid (grid↔slideshow switch). It must NOT
                        // key on reveal state. Under the OVERLAY-not-baked arch a
                        // reveal removes the SwiftUI blur overlay IN PLACE — the
                        // shared overlay controller publishes and the cell un-blurs
                        // instantly with no rebuild. The old id (which folded in
                        // revealedKeys.count / revealedAllInSession / ageStatus)
                        // tore down + recreated the whole gallery subtree on the
                        // FIRST reveal tap, swallowing that tap's state change and
                        // resetting the bulk-block's transition @State — which is
                        // exactly the reported "Reveal All only works on the 2nd
                        // tap" bug. Keying on showMediaGrid alone keeps grid state
                        // switching while letting the first tap propagate.
                        .id("gallery-\(showMediaGrid)")
                }
            }
        #else
        content
            .onAppear {
                windowManager.onWindowClose = {
                    showingMediaGallery = false
                    // Don't reset showMediaGrid - preserve state for next open
                }
            }
            .onChange(of: showingMediaGallery) { _, isShowing in
                if isShowing {
                    windowManager.openWindow(with: galleryContent, showMediaGrid: $showMediaGrid)
                } else {
                    windowManager.closeWindow()
                }
            }
            .onChange(of: showMediaGrid) { _, _ in
                if showingMediaGallery {
                    windowManager.updateContent(galleryContent)
                }
            }
            .onDisappear {
                windowManager.closeWindow()
            }
        #endif
    }

    @MainActor
    @ViewBuilder
    private var galleryContent: some View {
        if let conversation = chatModel.current {
            let mediaItems = buildMediaItems(for: conversation)

            // Decide which view to show based on showMediaGrid state
            // showMediaGrid is now properly preserved between opens
            let _ = print("🐛 [galleryContent] Building with showMediaGrid = \(showMediaGrid), lastViewedMediaIndex = \(conversation.lastViewedMediaIndex?.description ?? "nil")")

            // CRASH GUARD (build 553 USER QA crash): never hand the
            // MediaStream gallery an empty item list — its internal index
            // clamps to -1 and traps on mediaItems[currentIndex]
            // (MediaGalleryView.swift:350). A persisted lastViewedMediaIndex
            // is also clamped against the CURRENT count so deletions can't
            // leave a stale out-of-range index. See MediaGalleryIndexPolicy.
            if let safeInitialIndex = MediaGalleryIndexPolicy.initialIndex(
                storedIndex: conversation.lastViewedMediaIndex,
                itemCount: mediaItems.count
            ) {
            #if os(iOS)
            if showMediaGrid {
                NavigationStack {
                    MediaGalleryGridView(
                        mediaItems: mediaItems,
                        configuration: MediaGalleryConfiguration(
                            slideshowDuration: slideshowDuration,
                            customActions: sensitiveRevealActions(for: mediaItems) + [
                                MediaGalleryAction(icon: "trash") { index in
                                    if index < mediaItems.count {
                                        deleteSelectedMedia([mediaItems[index]])
                                    }
                                }
                            ],
                            // OVERLAY-not-baked (build 566): real image + blur overlay; no
                            // sensitive thumbnail is written to the disk cache.
                            sensitiveOverlay: sensitiveGuard.sharedOverlayController()
                        ),
                        filterConfig: MediaGalleryFilterConfig(),
                        multiSelectActions: [
                            MediaGalleryMultiSelectAction(
                                title: "Delete",
                                icon: "trash"
                            ) { selectedItems in
                                deleteSelectedMedia(selectedItems)
                            }
                        ],
                        initialScrollIndex: safeInitialIndex,
                        onSelect: { index in
                            if var conversation = chatModel.current {
                                conversation.lastViewedMediaIndex = index
                                chatModel.update(conversation)
                            }
                            showMediaGrid = false
                        },
                        onDismiss: {
                            print("🐛 [iOS Grid] Dismissing")
                            showingMediaGallery = false
                            // Don't reset showMediaGrid here - let it persist for next open
                        }
                    )
                }
            } else {
                MediaGalleryView(
                    mediaItems: mediaItems,
                    initialIndex: safeInitialIndex,
                    configuration: MediaGalleryConfiguration(
                        slideshowDuration: slideshowDuration,
                        customActions: sensitiveRevealActions(for: mediaItems) + [
                            MediaGalleryAction(icon: "trash") { index in
                                if index < mediaItems.count {
                                    deleteSelectedMedia([mediaItems[index]])
                                }
                            }
                        ],
                        // OVERLAY-not-baked (build 566): real image + blur overlay; no
                        // sensitive thumbnail is written to the disk cache.
                        sensitiveOverlay: sensitiveGuard.sharedOverlayController()
                    ),
                    onDismiss: {
                        print("🐛 [iOS Slideshow] Dismissing")
                        showingMediaGallery = false
                        // Don't reset showMediaGrid here - let it persist for next open
                    },
                    onBackToGrid: {
                        print("🐛 [iOS Slideshow] Back to grid")
                        showMediaGrid = true
                    },
                    onIndexChange: { index in
                        print("🐛 [iOS Slideshow] Index changed to: \(index)")
                        if var conversation = chatModel.current {
                            conversation.lastViewedMediaIndex = index
                            chatModel.update(conversation)
                            print("🐛 [iOS Slideshow] Updated lastViewedMediaIndex = \(index)")
                        }
                    }
                )
                // Rebuild gallery state ONLY when a reveal changes what the
                // guarded items hold, so they re-load with the real pixels.
                //
                // The item COUNT is deliberately NOT in this id. It used to be,
                // as a guard against a stale index outliving a shrink of the
                // list — but it also meant every picture generated into this
                // conversation tore the open slideshow down and rebuilt it from
                // the persisted `lastViewedMediaIndex`, which is how the viewer
                // ended up on some other slide the moment a generation landed.
                // MediaStream 2.15.0 holds the user's place itself: it anchors
                // on the current item's identity and follows it when the array
                // changes (clamping only when that item is really gone).
                .id("\(sensitiveGuard.revealedKeys.count)-\(sensitiveGuard.revealedAllInSession)-\(sensitiveGuard.ageStatus.rawValue)")
            }
            #else
            // macOS: No NavigationStack - window has native controls, grid uses overlay toolbar
            if showMediaGrid {
                MediaGalleryGridView(
                    mediaItems: mediaItems,
                    configuration: MediaGalleryConfiguration(
                        slideshowDuration: slideshowDuration,
                        customActions: sensitiveRevealActions(for: mediaItems) + [
                            MediaGalleryAction(icon: "trash") { index in
                                if index < mediaItems.count {
                                    deleteSelectedMedia([mediaItems[index]])
                                }
                            }
                        ],
                        // OVERLAY-not-baked (build 566): real image + blur overlay; no
                        // sensitive thumbnail is written to the disk cache.
                        sensitiveOverlay: sensitiveGuard.sharedOverlayController()
                    ),
                    filterConfig: MediaGalleryFilterConfig(),
                    multiSelectActions: [
                        MediaGalleryMultiSelectAction(
                            title: "Delete",
                            icon: "trash"
                        ) { selectedItems in
                            deleteSelectedMedia(selectedItems)
                        }
                    ],
                    initialScrollIndex: safeInitialIndex,
                    onSelect: { index in
                        if var conversation = chatModel.current {
                            conversation.lastViewedMediaIndex = index
                            chatModel.update(conversation)
                        }
                        showMediaGrid = false
                    },
                    onDismiss: {
                        showingMediaGallery = false
                        // Don't reset showMediaGrid - preserve state for next open
                    }
                )
            } else {
                MediaGalleryView(
                    mediaItems: mediaItems,
                    initialIndex: safeInitialIndex,
                    configuration: MediaGalleryConfiguration(
                        slideshowDuration: slideshowDuration,
                        customActions: sensitiveRevealActions(for: mediaItems) + [
                            MediaGalleryAction(icon: "trash") { index in
                                if index < mediaItems.count {
                                    deleteSelectedMedia([mediaItems[index]])
                                }
                            }
                        ],
                        // OVERLAY-not-baked (build 566): real image + blur overlay; no
                        // sensitive thumbnail is written to the disk cache.
                        sensitiveOverlay: sensitiveGuard.sharedOverlayController()
                    ),
                    onDismiss: {
                        showingMediaGallery = false
                        // Don't reset showMediaGrid here - let it persist for next open
                    },
                    onBackToGrid: {
                        showMediaGrid = true
                    },
                    onIndexChange: { index in
                        if var conversation = chatModel.current {
                            conversation.lastViewedMediaIndex = index
                            chatModel.update(conversation)
                        }
                    }
                )
                // Rebuild gallery state ONLY when a reveal changes what the
                // guarded items hold, so they re-load with the real pixels.
                //
                // The item COUNT is deliberately NOT in this id. It used to be,
                // as a guard against a stale index outliving a shrink of the
                // list — but it also meant every picture generated into this
                // conversation tore the open slideshow down and rebuilt it from
                // the persisted `lastViewedMediaIndex`, which is how the viewer
                // ended up on some other slide the moment a generation landed.
                // MediaStream 2.15.0 holds the user's place itself: it anchors
                // on the current item's identity and follows it when the array
                // changes (clamping only when that item is really gone).
                .id("\(sensitiveGuard.revealedKeys.count)-\(sensitiveGuard.revealedAllInSession)-\(sensitiveGuard.ageStatus.rawValue)")
            }
            #endif
            } else {
                emptyMediaGalleryState
            }
        }
    }

    /// Shown instead of the gallery when the conversation has no locally
    /// stored media — the state that crashed build 553 when it reached the
    /// MediaStream package (see MediaGalleryIndexPolicy).
    private var emptyMediaGalleryState: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.largeTitle)
                .foregroundColor(.secondary)
            Text("No Media in This Conversation")
                .font(.headline)
            Text("Images and videos shared here will appear in this gallery.")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Button("Done") {
                showingMediaGallery = false
            }
            .buttonStyle(.bordered)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(iOS)
        .background(Color(UIColor.systemBackground))
        #endif
    }

    /// "Show Sensitive Content" toolbar action for the gallery/slideshow.
    /// Exists ONLY for Declared-Age-Range-verified 18+ users while the guard
    /// is active (SensitiveGalleryPolicy) — minors and undetermined users get
    /// no reveal affordance, and SensitiveMediaGuard.reveal() would no-op for
    /// them anyway (defense in depth). Reveals are per-item and session-only.
    @MainActor
    private func sensitiveRevealActions(for mediaItems: [any MediaItem]) -> [MediaGalleryAction] {
        let center = sensitiveGuard
        guard center.isGuardActive else { return [] }
        // Verified adult → the per-item "Show Anyway" reveal ("eye").
        if SensitiveGalleryPolicy.offersRevealAction(center: center) {
            return [
                MediaGalleryAction(icon: "eye") { index in
                    guard index >= 0, index < mediaItems.count,
                          let guarded = mediaItems[index] as? SensitiveGuardedMediaItem else { return }
                    Task { @MainActor in
                        center.reveal(guarded.shieldKey)
                    }
                }
            ]
        }
        // UNVERIFIED-but-VERIFIABLE adult (age undetermined + verifier available)
        // → "Verify Age to Reveal" (build 565). Previously this case had NO
        // toolbar affordance at all — the gallery grid/slideshow showed a baked
        // blur with no reveal AND no verify button (the reported dead-end). The
        // toolbar action runs the SAME Declared Age Range request the Settings
        // "Verify Age (18+)" row uses; on a verified-18+ result the whole session
        // reveals (revealAll) and the gallery rebuilds (its .id keys on ageStatus).
        if center.canRequestAgeVerificationFromShield {
            return [
                MediaGalleryAction(icon: "person.badge.shield.checkmark") { _ in
                    Task { @MainActor in
                        let verified = await center.requestAdultVerification()
                        if verified { center.revealAll() }
                    }
                }
            ]
        }
        return []
    }

    // Build media items directly to ensure videos are included.
    // Every item is wrapped in the sensitive-content guard (USER QA build
    // 554): the MediaStream gallery/slideshow only obtains pixels through
    // the MediaItem protocol, so the wrapper analyzes BEFORE any pixel
    // route returns data and serves a blurred interstitial when flagged.
    @MainActor
    /// Media items for the gallery, CACHED on the conversation's content.
    ///
    /// This is called from several places in the body and the gallery sheet
    /// modifier, so it ran three to five times for every single ChatView pass —
    /// measured on device — each call allocating a fresh array. SwiftUI saw new
    /// identity every time and reloaded the gallery, which is what made it
    /// flicker and lose the user's place while a queue ran. Recomputing is also
    /// not cheap: it walks every message and wraps each item in the sensitive
    /// guard.
    ///
    /// Cached against a fingerprint of what the items are actually derived
    /// from, so a rebuild happens when the conversation's media changes and not
    /// merely because a view re-evaluated.
    private func buildMediaItems(for conversation: Conversation) -> [any MediaItem] {
        let fingerprint = Self.mediaFingerprint(for: conversation)
        if let cached = MediaItemsCache.shared.items(for: conversation.id, fingerprint: fingerprint) {
            return cached
        }
        ChatModel.noteRebuild("buildMediaItems")
        let built = buildMediaItemsUncached(for: conversation)
        MediaItemsCache.shared.store(built, for: conversation.id, fingerprint: fingerprint)
        return built
    }

    /// Cheap summary of everything `buildMediaItemsUncached` reads.
    private static func mediaFingerprint(for conversation: Conversation) -> String {
        var hasher = Hasher()
        hasher.combine(conversation.messages.count)
        for message in conversation.messages {
            hasher.combine(message.id)
            hasher.combine(message.imageFilename)
            hasher.combine(message.videoFilename)
            hasher.combine(message.remoteImageURL)
        }
        return String(hasher.finalize())
    }

    private func buildMediaItemsUncached(for conversation: Conversation) -> [any MediaItem] {
        var items: [any MediaItem] = []

        for (index, message) in conversation.messages.enumerated() {
            // Add generated images
            if let imageFilename = message.imageFilename {
                var userPrompt: String? = nil
                for i in stride(from: index - 1, through: 0, by: -1) {
                    if conversation.messages[i].isCurrentUser {
                        userPrompt = conversation.messages[i].content
                        break
                    }
                }
                items.append(AriMessageMediaItem(
                    filename: imageFilename,
                    isPrivate: conversation.isPrivate,
                    isUserImage: false,
                    userPrompt: userPrompt,
                    modelName: message.generatedByModel
                ))
            }

            // Add user images
            if let userImageFilename = message.userImageFilename {
                items.append(AriMessageMediaItem(
                    filename: userImageFilename,
                    isPrivate: conversation.isPrivate,
                    isUserImage: true
                ))
            }

            if let userImageFilenames = message.userImageFilenames {
                for imgFilename in userImageFilenames {
                    items.append(AriMessageMediaItem(
                        filename: imgFilename,
                        isPrivate: conversation.isPrivate,
                        isUserImage: true
                    ))
                }
            }

            // Add videos
            if let videoFilename = message.videoFilename {
                var userPrompt: String? = nil
                for i in stride(from: index - 1, through: 0, by: -1) {
                    if conversation.messages[i].isCurrentUser {
                        userPrompt = conversation.messages[i].content
                        break
                    }
                }
                items.append(ChatViewVideoMediaItem(
                    filename: videoFilename,
                    isPrivate: conversation.isPrivate,
                    userPrompt: userPrompt,
                    modelName: message.generatedByModel
                ))
            }
        }

        print("📸 buildMediaItems: Built \(items.count) media items")
        return SensitiveGalleryPolicy.wrap(items, center: sensitiveGuard)
    }
}

// MARK: - Privacy Blur Wrapper

/// Wraps content with privacy blur that activates when app goes to background
struct PrivacyBlurWrapper<Content: View>: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var showPrivacyBlur: Bool = false
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .blur(radius: showPrivacyBlur ? 50 : 0)
            .overlay {
                if showPrivacyBlur {
                    Rectangle()
                        .fill(.black.opacity(0.5))
                        .ignoresSafeArea()
                        .blur(radius: 30)
                        .transition(.opacity)
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                switch newPhase {
                case .background, .inactive:
                    withAnimation(.easeInOut(duration: 0.1)) {
                        showPrivacyBlur = true
                    }
                case .active:
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showPrivacyBlur = false
                    }
                @unknown default:
                    break
                }
            }
    }
}

// MARK: - Code Session Live Activity View
/// Shows the last 5 tool actions inline at the bottom of the conversation while the agentic loop is running.
struct CodeSessionLiveActivityView: View {
    @ObservedObject var sessionManager: CodeSessionManager
    @ObservedObject private var subagents = SubAgentRegistry.shared

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            // Avatar — terminal on macOS, phone on iOS (no shell)
            ZStack {
                Circle()
                    .fill(sessionManager.sessionMode == .plan ? Color.orange : Color.green)
                    .frame(width: 26, height: 26)
                #if os(macOS)
                Image(systemName: "terminal.fill")
                    .font(.system(size: 11))
                    .foregroundColor(.white)
                #else
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 11))
                    .foregroundColor(.white)
                #endif
            }

            VStack(alignment: .leading, spacing: 4) {
                // Header row
                HStack(spacing: 8) {
                    Text(sessionManager.sessionMode == .plan ? "Plan Session" : "Code Session")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundColor(.secondary)

                    if let startTime = sessionManager.agenticLoopStartTime {
                        CodeSessionElapsedLabel(startTime: startTime)
                    }

                    Spacer()

                    if sessionManager.currentIterationCount > 0 {
                        Text("iter \(sessionManager.currentIterationCount)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }

                // Last 5 completed tool results + currently running
                let recent = Array(sessionManager.executedResults.suffix(5))
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(recent) { result in
                        HStack(spacing: 5) {
                            Image(systemName: result.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .font(.system(size: 9))
                                .foregroundColor(result.success ? .green : .red)
                            let label = result.paramSummary.map { "\(result.tool) \($0)" } ?? result.tool
                            Text(label)
                                .font(.caption)
                                .foregroundColor(result.success ? .primary : .red)
                                .lineLimit(1)
                        }
                    }

                    // Currently executing tool
                    if let current = sessionManager.currentToolName {
                        HStack(spacing: 5) {
                            ProgressView()
                                .scaleEffect(0.55)
                                .frame(width: 9, height: 9)
                            let label = sessionManager.currentToolSummary.map { "\(current) \($0)" } ?? current
                            Text(label)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    } else if recent.isEmpty {
                        HStack(spacing: 5) {
                            ProgressView()
                                .scaleEffect(0.55)
                                .frame(width: 9, height: 9)
                            Text("Starting…")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    // Nested subagents (research / implement worktrees)
                    let runningSubs = subagents.active.filter { $0.status == .running }
                    if !runningSubs.isEmpty {
                        Divider().padding(.vertical, 2)
                        ForEach(runningSubs) { sub in
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 5) {
                                    ProgressView()
                                        .scaleEffect(0.5)
                                        .frame(width: 9, height: 9)
                                    Image(systemName: sub.mode == .implement ? "point.3.connected.trianglepath.dotted" : "person.crop.circle.badge.clock")
                                        .font(.system(size: 9))
                                        .foregroundColor(sub.mode == .implement ? .orange : .secondary)
                                    Text("\(sub.mode.rawValue): \(sub.description)")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                    if let tool = sub.currentTool {
                                        Text("· \(tool) · \(sub.iteration)")
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                ForEach(sub.steps.suffix(3)) { step in
                                    Text("  \(step.success ? "✓" : "✗") \(step.tool) \(step.summary)")
                                        .font(.system(size: 10))
                                        .foregroundColor(step.success ? .secondary : .red)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
            .padding(10)
            #if os(macOS)
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(10)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color(NSColor.separatorColor), lineWidth: 0.5)
            )
            #else
            .background(Color(.secondarySystemBackground))
            .cornerRadius(10)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color(.separator), lineWidth: 0.5)
            )
            #endif

            Spacer()
        }
    }
}

/// iOS remote code session live activity — mirrors the macOS CodeSessionLiveActivityView
/// using data synced via CodeSessionSyncPayload from the executor device.
#if os(iOS)
struct RemoteCodeSessionLiveActivityView: View {
    let session: CodeSessionSyncPayload
    let activity: [CodeSessionSyncPayload.ToolActivityItem]

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            // Terminal avatar
            ZStack {
                Circle()
                    .fill(session.sessionMode == "plan" ? Color.orange : Color.green)
                    .frame(width: 26, height: 26)
                Image(systemName: "terminal.fill")
                    .font(.system(size: 11))
                    .foregroundColor(.white)
            }

            VStack(alignment: .leading, spacing: 4) {
                // Header row
                HStack(spacing: 8) {
                    Text(session.sessionMode == "plan" ? "Plan Session" : "Code Session")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundColor(.secondary)

                    Spacer()

                    if session.currentIterationCount > 0 {
                        Text("iter \(session.currentIterationCount)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }

                // Tool activity list
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(activity.enumerated()), id: \.offset) { _, item in
                        HStack(spacing: 5) {
                            if item.isRunning {
                                ProgressView()
                                    .scaleEffect(0.55)
                                    .frame(width: 9, height: 9)
                            } else {
                                Image(systemName: item.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .font(.system(size: 9))
                                    .foregroundColor(item.success ? .green : .red)
                            }
                            let label = item.paramSummary.map { "\(item.tool) \($0)" } ?? item.tool
                            Text(label)
                                .font(.caption)
                                .foregroundColor(item.isRunning ? .secondary : (item.success ? .primary : .red))
                                .lineLimit(1)
                        }
                    }
                }
            }
            .padding(10)
            .background(Color(UIColor.secondarySystemBackground))
            .cornerRadius(10)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color(UIColor.separator), lineWidth: 0.5)
            )

            Spacer()
        }
    }
}
#endif

/// Simple elapsed time label that updates every second.
struct CodeSessionElapsedLabel: View {
    let startTime: Date
    @State private var elapsed: TimeInterval = 0
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Text(formatElapsed(elapsed))
            .font(.caption2)
            .foregroundColor(.secondary)
            .onReceive(timer) { _ in
                elapsed = Date().timeIntervalSince(startTime)
            }
            .onAppear { elapsed = Date().timeIntervalSince(startTime) }
    }

    func formatElapsed(_ t: TimeInterval) -> String {
        let s = Int(t)
        if s < 60 { return "\(s)s" }
        return "\(s / 60)m \(s % 60)s"
    }
}

// MARK: - Extensions

extension ChatView {

    /// Extracted from the privacy-notice alert's action closure: inline, the
    /// provider switch pushed this view body past what the type checker can
    /// solve in reasonable time. Same code, just somewhere it can be checked
    /// on its own.
    private func applyPendingCloudSelection() {
        leavePictureConversation()
        switch pendingCloudProvider {
        case .openai:
            if pendingCloudModel == "auto" {
                autoSelectOpenAI = true
            } else {
                autoSelectOpenAI = false
                selectedOpenAIModel = pendingCloudModel
            }
        case .grok:
            if pendingCloudModel == "auto" {
                autoSelectGrok = true
            } else {
                autoSelectGrok = false
                selectedGrokModel = pendingCloudModel
            }
        case .anthropic:
            if pendingCloudModel == "auto" {
                autoSelectAnthropic = true
            } else {
                autoSelectAnthropic = false
                selectedAnthropicModel = pendingCloudModel
            }
        case .claudeAgent:
            if pendingCloudModel == "auto" {
                autoSelectClaudeAgent = true
            } else {
                autoSelectClaudeAgent = false
                selectedClaudeAgentModel = pendingCloudModel
            }
        case .gemini:
            if pendingCloudModel == "auto" {
                autoSelectGemini = true
            } else {
                autoSelectGemini = false
                selectedGeminiModel = pendingCloudModel
            }
        case .ollama:
            selectedOllamaModel = pendingCloudModel
        case .openAICompatible:
            selectedCustomEndpointModel = pendingCloudModel
        case .local, .appleIntelligence:
            break
        case .drawThings:
            // Draw Things doesn't have model selection in the same way
            break
        case .comfyUI:
            selectedComfyUIModel = pendingCloudModel
        case .localAI:
            selectedLocalAIModel = pendingCloudModel
        case .bedrock:
            break
        }
        selectedCloudProvider = pendingCloudProvider
        useSelectedModel = true
    }
}
