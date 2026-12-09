import Foundation
import SwiftUI
import MediaStream
import AVFoundation

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Protocol for Ari media items that have a filename
protocol AriMediaItemWithFilename {
    var filename: String { get }
}

/// Ari-specific MediaItem implementation for message videos
struct AriVideoMediaItem: MediaItem, AriMediaItemWithFilename {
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

    /// Cache key for MediaDownloadManager offline caching.
    /// Prefixed with "priv_" for private videos so private and non-private with the same
    /// filename get distinct cache entries.
    var diskCacheKey: String? {
        let prefix = isPrivate ? "priv_" : ""
        return DiskThumbnailCache.shared.cacheKey(for: prefix + filename, modificationDate: nil)
    }

    /// Source URL for the download manager.
    /// Non-private videos can be read directly from disk.
    /// Private videos return nil so downloadAll() falls back to loadVideoURL(),
    /// which decrypts the file to a temporary location before caching.
    var sourceURL: URL? {
        guard !isPrivate else { return nil }
        let url = getVideoURL()
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func loadImage() async -> PlatformImage? {
        // Return thumbnail if available
        let thumbnailFilename = filename.replacingOccurrences(of: ".mp4", with: "_thumb.jpg")
        let thumbnailURL = getVideoDirectory().appendingPathComponent(thumbnailFilename)

        if FileManager.default.fileExists(atPath: thumbnailURL.path) {
            if isPrivate {
                if let data = try? Data(contentsOf: thumbnailURL),
                   let decryptedData = EncryptionManager.shared.decryptData(data) {
                    #if canImport(UIKit)
                    return UIImage(data: decryptedData)
                    #elseif canImport(AppKit)
                    return NSImage(data: decryptedData)
                    #endif
                }
            } else {
                #if canImport(UIKit)
                return UIImage(contentsOfFile: thumbnailURL.path)
                #elseif canImport(AppKit)
                return NSImage(contentsOfFile: thumbnailURL.path)
                #endif
            }
        }

        // Generate thumbnail from video if not available
        let videoURL = getVideoURL()
        return await generateThumbnail(from: videoURL)
    }

    /// Optimized thumbnail loading for video - uses stored thumbnail or generates efficiently
    func loadThumbnail(targetSize: CGFloat) async -> PlatformImage? {
        let thumbnailFilename = filename.replacingOccurrences(of: ".mp4", with: "_thumb.jpg")
        let thumbnailURL = getVideoDirectory().appendingPathComponent(thumbnailFilename)

        if FileManager.default.fileExists(atPath: thumbnailURL.path) {
            if isPrivate {
                if let data = try? Data(contentsOf: thumbnailURL),
                   let decryptedData = EncryptionManager.shared.decryptData(data) {
                    // Use ImageIO for efficient downsampling
                    return ThumbnailCache.createThumbnail(from: decryptedData, targetSize: targetSize)
                }
            } else {
                // Use ImageIO for efficient downsampling directly from file
                return ThumbnailCache.createThumbnail(from: thumbnailURL, targetSize: targetSize)
            }
        }

        // Fallback: generate thumbnail from video
        if let fullImage = await loadImage() {
            return ThumbnailCache.createThumbnail(from: fullImage, targetSize: targetSize)
        }
        return nil
    }

    func loadVideoURL() async -> URL? {
        let videoURL = getVideoURL()

        guard FileManager.default.fileExists(atPath: videoURL.path) else {
            print("⚠️ Video file does not exist: \(videoURL.path)")
            return nil
        }

        if isPrivate {
            // Decrypt video to temporary file
            do {
                let encryptedData = try Data(contentsOf: videoURL)
                guard let decryptedData = EncryptionManager.shared.decryptData(encryptedData) else {
                    print("⚠️ Failed to decrypt video: \(filename)")
                    return nil
                }

                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("gallery_video_\(UUID().uuidString).mp4")
                try decryptedData.write(to: tempURL, options: [.atomic, .completeFileProtection])
                return tempURL
            } catch {
                print("⚠️ Failed to prepare video for gallery: \(error)")
                return nil
            }
        } else {
            return videoURL
        }
    }

    func getAnimatedImageDuration() async -> TimeInterval? {
        nil
    }

    func getVideoDuration() async -> TimeInterval? {
        guard let url = await loadVideoURL() else { return nil }
        // Round 17: the decrypted copy of a private video is removed once the duration is read.
        defer { if isPrivate { try? FileManager.default.removeItem(at: url) } }
        let asset = AVURLAsset(url: url)
        do {
            let duration = try await asset.load(.duration)
            return CMTimeGetSeconds(duration)
        } catch {
            print("⚠️ Failed to get video duration: \(error)")
            return nil
        }
    }

    func getShareableItem() async -> Any? {
        guard let url = await loadVideoURL() else { return nil }

        // For non-private, return the URL directly
        // For private, loadVideoURL already returns a decrypted temp file
        return url
    }

    func getCaption() async -> String? {
        var prompt = userPrompt
        var model = modelName

        // Format caption
        if let prompt = prompt {
            if let model = model {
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
        do {
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            return !audioTracks.isEmpty
        } catch {
            return false
        }
    }

    private func getVideoURL() -> URL {
        let documentsURL = Storage.getURL(for: .cloud)
        let subdirectory = isPrivate ? "PrivateGeneratedVideos" : "GeneratedVideos"
        return documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(filename)
    }

    private func getVideoDirectory() -> URL {
        let documentsURL = Storage.getURL(for: .cloud)
        let subdirectory = isPrivate ? "PrivateGeneratedVideos" : "GeneratedVideos"
        return documentsURL.appendingPathComponent(subdirectory)
    }

    private func generateThumbnail(from videoURL: URL) async -> PlatformImage? {
        let asset = AVURLAsset(url: videoURL)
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
            print("⚠️ Failed to generate video thumbnail: \(error)")
            return nil
        }
    }
}

/// Ari-specific MediaItem implementation for message images
struct AriMessageMediaItem: MediaItem, AriMediaItemWithFilename {
    let id: UUID
    let type: MediaType
    let filename: String
    let isPrivate: Bool
    let isUserImage: Bool
    let userPrompt: String?
    let modelName: String?
    let messageIndex: Int? // Index of message in conversation for fallback caption lookup

    /// Cache key for disk persistence - based on filename for stable caching
    var diskCacheKey: String? {
        // Don't cache animated images (they lose animation data when saved as JPEG)
        guard type != .animatedImage else { return nil }
        // Use filename as the cache key base - it's unique per image
        return DiskThumbnailCache.shared.cacheKey(for: filename, modificationDate: nil)
    }

    /// Source URL for WebView-based animated image display
    /// Returns nil for encrypted images (they need decryption first)
    var sourceURL: URL? {
        // Only return URL for non-private images (encrypted needs decryption)
        guard !isPrivate else { return nil }
        return getImageURL()
    }

    init(id: UUID = UUID(), filename: String, isPrivate: Bool, isUserImage: Bool = false, isAnimated: Bool = false, userPrompt: String? = nil, modelName: String? = nil, messageIndex: Int? = nil) {
        self.id = id
        self.filename = filename
        self.isPrivate = isPrivate
        self.isUserImage = isUserImage
        self.type = isAnimated ? .animatedImage : .image
        self.userPrompt = userPrompt
        self.modelName = modelName
        self.messageIndex = messageIndex
    }

    func loadImage() async -> PlatformImage? {
        // Check if running in preview environment
        let isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
        guard !isPreview else {
            print("📸 Running in preview mode, skipping image load")
            return nil
        }

        let url = getImageURL()

        // Check if file exists first
        guard FileManager.default.fileExists(atPath: url.path) else {
            print("⚠️ Image file does not exist: \(url.path)")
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

            if isPrivate {
                guard let data = try? Data(contentsOf: fileURL) else {
                    print("⚠️ Failed to read encrypted image data from: \(fileURL.path)")
                    return nil
                }

                guard let decryptedData = EncryptionManager.shared.decryptData(data) else {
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

    /// Optimized thumbnail loading using ImageIO for efficient downsampling
    /// This avoids loading full-resolution images into memory for gallery thumbnails
    func loadThumbnail(targetSize: CGFloat) async -> PlatformImage? {
        let url = getImageURL()

        guard FileManager.default.fileExists(atPath: url.path) else {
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
                return nil
            }

            if isPrivate {
                // For encrypted images, decrypt first then use ImageIO
                guard let data = try? Data(contentsOf: fileURL),
                      let decryptedData = EncryptionManager.shared.decryptData(data) else {
                    return nil
                }
                return ThumbnailCache.createThumbnail(from: decryptedData, targetSize: targetSize)
            } else {
                // Use ImageIO for efficient file-based downsampling
                return ThumbnailCache.createThumbnail(from: fileURL, targetSize: targetSize)
            }
        }
    }

    func getAnimatedImageDuration() async -> TimeInterval? {
        guard type == .animatedImage else { return nil }

        let url = getImageURL()

        do {
            if isPrivate {
                guard let data = try? Data(contentsOf: url),
                      let decryptedData = EncryptionManager.shared.decryptData(data) else {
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
                  let decryptedData = EncryptionManager.shared.decryptData(data) else {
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
    /// Non-private images use sourceURL (the plain file on disk).
    /// Private images are decrypted to a temporary file first so the download
    /// manager can re-encrypt with the AriEncryptionProvider cache key.
    func loadImageURL() async -> URL? {
        let url = getImageURL()
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }

        if isPrivate {
            guard let data = try? Data(contentsOf: url),
                  let decryptedData = EncryptionManager.shared.decryptData(data) else {
                return nil
            }
            let ext = url.pathExtension.isEmpty ? "jpg" : url.pathExtension
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("gallery_img_\(UUID().uuidString).\(ext)")
            do {
                try decryptedData.write(to: tempURL, options: [.atomic, .completeFileProtection])
                return tempURL
            } catch {
                return nil
            }
        } else {
            // Plain file — return directly (default sourceURL behaviour)
            return url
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

/// Extension to gather all media items from a conversation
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

        print("📸 getAllMediaItems: conversation has \(messages.count) messages, isPrivate=\(isPrivate)")

        for (index, message) in messages.enumerated() {
            // Debug: log video filenames
            if let videoFilename = message.videoFilename {
                print("📸 Found video in message \(index): \(videoFilename)")
            }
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
                // Extract model name from message if available
                if message.content.contains("Model:") {
                    let lines = message.content.components(separatedBy: "\n")
                    for line in lines {
                        if line.contains("Model:") {
                            modelName = line.replacingOccurrences(of: "Model:", with: "").trimmingCharacters(in: .whitespaces)
                            break
                        }
                    }
                }
            }

            if let imageFilename = message.imageFilename {
                let documentsURL = Storage.getURL(for: .documents)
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
                let documentsURL = Storage.getURL(for: .documents)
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
                let documentsURL = Storage.getURL(for: .documents)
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

            // Add video if present
            if let videoFilename = message.videoFilename {
                // Find the user prompt for the video
                var videoUserPrompt: String? = nil
                var videoModelName: String? = nil

                if !message.isCurrentUser {
                    // Find the most recent user message before this bot message
                    for i in stride(from: index - 1, through: 0, by: -1) {
                        if messages[i].isCurrentUser {
                            videoUserPrompt = messages[i].content
                            break
                        }
                    }

                    // Get model name from message metadata
                    if let model = message.generatedByModel {
                        videoModelName = model
                    }
                }

                items.append(AriVideoMediaItem(
                    filename: videoFilename,
                    isPrivate: isPrivate,
                    userPrompt: videoUserPrompt,
                    modelName: videoModelName
                ))
            }
        }

        print("📸 Gathered \(items.count) media items from conversation (including videos)")
        return items
    }
}
