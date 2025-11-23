import Foundation
import SwiftUI
import MediaGallery

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Ari-specific MediaItem implementation for message images
struct AriMessageMediaItem: MediaItem {
    let id: UUID
    let type: MediaType
    let filename: String
    let isPrivate: Bool
    let isUserImage: Bool
    let userPrompt: String?
    let modelName: String?
    let messageIndex: Int? // Index of message in conversation for fallback caption lookup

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
                try data.write(to: tempURL, options: [.atomic])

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

            // Write the decrypted data to temporary file
            try decryptedData.write(to: tempURL, options: [.atomic])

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
                    try? decryptedData.write(to: tempURL)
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
                print("📸 MediaGallery: Adding generated image '\(imageFilename)' with prompt: '\(userPrompt ?? "nil")' and model: '\(modelName ?? "nil")'")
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
        }

        print("📸 Gathered \(items.count) media items from conversation")
        return items
    }
}
