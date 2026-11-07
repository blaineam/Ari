//
//  ImageEncryptionHelper.swift
//  Ari
//
//  Helper methods for encrypting/decrypting images in private conversations
//

import Foundation
import ImageIO
import UniformTypeIdentifiers

#if os(iOS)
import UIKit
#else
import AppKit
#endif

class ImageEncryptionHelper {
    static let shared = ImageEncryptionHelper()

    private init() {}

    // MARK: - User Images (iOS)

    #if os(iOS)
    /// Saves user image with encryption if in private conversation
    func saveUserImage(_ image: UIImage, isPrivate: Bool) async throws -> String {
        guard let imageData = image.jpegData(compressionQuality: 0.8) else {
            throw ImageEncryptionError.invalidImageData
        }

        let documentsURL = getDocumentsDirectory()
        let fileName = "user_image_\(UUID().uuidString).jpg"
        let subdirectory = isPrivate ? "PrivateUserImages" : "UserImages"
        let fileURL = documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(fileName)

        // Create directory if it doesn't exist
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        if isPrivate {
            // Encrypt the image data
            let encryptedData = try EncryptionManager.shared.encrypt(imageData)
            try encryptedData.write(to: fileURL, options: [.atomic, .completeFileProtection])
        } else {
            // Save normally
            try imageData.write(to: fileURL, options: [.atomic, .completeFileProtection])
        }

        return fileName
    }

    /// Saves multiple user images with encryption if in private conversation
    func saveUserImages(_ images: [UIImage], isPrivate: Bool) async throws -> [String] {
        var savedFilenames: [String] = []

        for image in images {
            do {
                let filename = try await saveUserImage(image, isPrivate: isPrivate)
                savedFilenames.append(filename)
            } catch {
                print("Failed to save user image: \(error)")
            }
        }

        return savedFilenames
    }

    /// Loads and decrypts user image if needed
    func loadUserImage(filename: String, isPrivate: Bool) throws -> UIImage? {
        let documentsURL = getDocumentsDirectory()
        let subdirectory = isPrivate ? "PrivateUserImages" : "UserImages"
        let fileURL = documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(filename)

        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }

        let data: Data
        if isPrivate {
            let encryptedData = try Data(contentsOf: fileURL)
            data = try EncryptionManager.shared.decrypt(encryptedData)
        } else {
            data = try Data(contentsOf: fileURL)
        }

        return UIImage(data: data)
    }
    #endif

    // MARK: - User Images (macOS)

    #if os(macOS)
    /// Saves user image with encryption if in private conversation (macOS)
    func saveUserImage(_ image: NSImage, isPrivate: Bool) async throws -> String {
        guard let tiffData = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiffData),
              let imageData = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else {
            throw ImageEncryptionError.invalidImageData
        }

        let documentsURL = getDocumentsDirectory()
        let fileName = "user_image_\(UUID().uuidString).jpg"
        let subdirectory = isPrivate ? "PrivateUserImages" : "UserImages"
        let fileURL = documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(fileName)

        // Create directory if it doesn't exist
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        if isPrivate {
            // Encrypt the image data
            let encryptedData = try EncryptionManager.shared.encrypt(imageData)
            try encryptedData.write(to: fileURL, options: [.atomic, .completeFileProtection])
        } else {
            // Save normally
            try imageData.write(to: fileURL, options: [.atomic, .completeFileProtection])
        }

        return fileName
    }

    /// Saves multiple user images with encryption if in private conversation (macOS)
    func saveUserImages(_ images: [NSImage], isPrivate: Bool) async throws -> [String] {
        var savedFilenames: [String] = []

        for image in images {
            do {
                let filename = try await saveUserImage(image, isPrivate: isPrivate)
                savedFilenames.append(filename)
            } catch {
                print("Failed to save user image: \(error)")
            }
        }

        return savedFilenames
    }

    /// Loads and decrypts user image if needed (macOS)
    func loadUserImage(filename: String, isPrivate: Bool) throws -> NSImage? {
        let documentsURL = getDocumentsDirectory()
        let subdirectory = isPrivate ? "PrivateUserImages" : "UserImages"
        let fileURL = documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(filename)

        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }

        let data: Data
        if isPrivate {
            let encryptedData = try Data(contentsOf: fileURL)
            data = try EncryptionManager.shared.decrypt(encryptedData)
        } else {
            data = try Data(contentsOf: fileURL)
        }

        return NSImage(data: data)
    }
    #endif

    // MARK: - Generated Images

    /// Saves AI-generated image with encryption if in private conversation
    func saveGeneratedImage(data: Data, isPrivate: Bool, userPrompt: String? = nil, modelName: String? = nil) throws -> String {
        let documentsURL = getDocumentsDirectory()
        let timestamp = Int(Date().timeIntervalSince1970)
        let filename = "generated_\(timestamp).png"
        let subdirectory = isPrivate ? "PrivateGeneratedImages" : "GeneratedImages"
        let fileURL = documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(filename)

        // Create directory if it doesn't exist
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        // The backstop for the invisible mark. The providers that hand back a
        // remote URL, the Shortcuts intent and the agentic image tool share no
        // earlier step with each other — storage is the one place they all
        // reach — so marking only at the generators keeps missing some of them.
        // Idempotent, so a path that already marked its own file is left alone.
        let marked = InvisibleWatermark.markIfEnabled(data)

        // Add EXIF metadata if user prompt is provided
        let imageDataWithMetadata: Data
        if let userPrompt = userPrompt {
            imageDataWithMetadata = addEXIFMetadata(to: marked, userPrompt: userPrompt, modelName: modelName) ?? marked
        } else {
            imageDataWithMetadata = marked
        }

        if isPrivate {
            // Encrypt the image data (with metadata)
            let encryptedData = try EncryptionManager.shared.encrypt(imageDataWithMetadata)
            try encryptedData.write(to: fileURL, options: [.atomic, .completeFileProtection])
        } else {
            // Save normally
            try imageDataWithMetadata.write(to: fileURL, options: [.atomic, .completeFileProtection])
        }

        return filename
    }

    /// Adds EXIF metadata to image data including user prompt and "Made with AI" tag
    private func addEXIFMetadata(to imageData: Data, userPrompt: String, modelName: String?) -> Data? {
        guard let imageSource = CGImageSourceCreateWithData(imageData as CFData, nil),
              let imageType = CGImageSourceGetType(imageSource),
              let cgImage = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
            print("⚠️ Failed to create image source for EXIF metadata")
            return nil
        }

        // Create mutable data for output
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(mutableData, imageType, 1, nil) else {
            print("⚠️ Failed to create image destination for EXIF metadata")
            return nil
        }

        // Prepare EXIF metadata
        let exifDict: [String: Any] = [
            kCGImagePropertyExifUserComment as String: userPrompt,
            kCGImagePropertyExifDateTimeOriginal as String: ISO8601DateFormatter().string(from: Date())
        ]

        // Add software/model information
        let softwareString = modelName.map { "Ari - \($0)" } ?? "Ari"

        // Prepare metadata dictionary
        let metadata: [String: Any] = [
            kCGImagePropertyExifDictionary as String: exifDict,
            kCGImagePropertyTIFFDictionary as String: [
                kCGImagePropertyTIFFSoftware as String: softwareString,
                kCGImagePropertyTIFFArtist as String: "AI Generated",
                kCGImagePropertyTIFFCopyright as String: "Made with AI",
                kCGImagePropertyTIFFImageDescription as String: userPrompt
            ],
            kCGImagePropertyIPTCDictionary as String: [
                kCGImagePropertyIPTCCaptionAbstract as String: userPrompt,
                kCGImagePropertyIPTCKeywords as String: ["AI Generated", "Made with AI"]
            ],
            // Generated images are PNGs, and ImageIO does not write the TIFF
            // dictionary into a PNG at all: the model name (carried only by
            // TIFF Software) was silently dropped, so the gallery could never
            // show which model made a picture. PNG has its own text chunks.
            kCGImagePropertyPNGDictionary as String: [
                kCGImagePropertyPNGSoftware as String: softwareString,
                kCGImagePropertyPNGAuthor as String: "AI Generated",
                kCGImagePropertyPNGCopyright as String: "Made with AI",
                kCGImagePropertyPNGDescription as String: userPrompt
            ]
        ]

        // Add the image with metadata
        CGImageDestinationAddImage(destination, cgImage, metadata as CFDictionary)

        guard CGImageDestinationFinalize(destination) else {
            print("⚠️ Failed to finalize image with EXIF metadata")
            return nil
        }

        print("✅ Added EXIF metadata to image: prompt length=\(userPrompt.count), model=\(modelName ?? "none")")
        return mutableData as Data
    }

    /// Loads and decrypts generated image if needed
    func loadGeneratedImage(filename: String, isPrivate: Bool) throws -> Data {
        let documentsURL = getDocumentsDirectory()
        let subdirectory = isPrivate ? "PrivateGeneratedImages" : "GeneratedImages"
        let fileURL = documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(filename)

        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw ImageEncryptionError.fileNotFound
        }

        if isPrivate {
            let encryptedData = try Data(contentsOf: fileURL)
            return try EncryptionManager.shared.decrypt(encryptedData)
        } else {
            return try Data(contentsOf: fileURL)
        }
    }

    // MARK: - Document Encryption

    /// Saves an attached document with encryption if in private conversation
    func saveAttachedDocument(name: String, content: String, isPrivate: Bool) throws -> String {
        guard let contentData = content.data(using: .utf8) else {
            throw ImageEncryptionError.invalidImageData
        }

        let documentsURL = getDocumentsDirectory()
        let fileName = "\(UUID().uuidString)_\(name)"
        let subdirectory = isPrivate ? "PrivateAttachedDocuments" : "AttachedDocuments"
        let fileURL = documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(fileName)

        // Create directory if it doesn't exist
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        if isPrivate {
            // Encrypt the document data
            let encryptedData = try EncryptionManager.shared.encrypt(contentData)
            try encryptedData.write(to: fileURL, options: [.atomic, .completeFileProtection])
        } else {
            // Save normally
            try contentData.write(to: fileURL, options: [.atomic, .completeFileProtection])
        }

        return fileName
    }

    /// Loads and decrypts attached document if needed
    func loadAttachedDocument(filename: String, isPrivate: Bool) throws -> String {
        let documentsURL = getDocumentsDirectory()
        let subdirectory = isPrivate ? "PrivateAttachedDocuments" : "AttachedDocuments"
        let fileURL = documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(filename)

        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw ImageEncryptionError.fileNotFound
        }

        let data: Data
        if isPrivate {
            let encryptedData = try Data(contentsOf: fileURL)
            data = try EncryptionManager.shared.decrypt(encryptedData)
        } else {
            data = try Data(contentsOf: fileURL)
        }

        guard let content = String(data: data, encoding: .utf8) else {
            throw ImageEncryptionError.invalidImageData
        }

        return content
    }

    // MARK: - Video Storage

    /// Saves AI-generated video with encryption if in private conversation
    func saveGeneratedVideo(data: Data, isPrivate: Bool, userPrompt: String? = nil, modelName: String? = nil) throws -> String {
        let documentsURL = getDocumentsDirectory()
        let timestamp = Int(Date().timeIntervalSince1970)
        let filename = "generated_\(timestamp).mp4"
        let subdirectory = isPrivate ? "PrivateGeneratedVideos" : "GeneratedVideos"
        let fileURL = documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(filename)

        // Create directory if it doesn't exist
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        if isPrivate {
            // Encrypt the video data
            let encryptedData = try EncryptionManager.shared.encrypt(data)
            try encryptedData.write(to: fileURL, options: [.atomic, .completeFileProtection])
        } else {
            // Save normally
            try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
        }

        print("🎬 Saved video: \(filename) (encrypted: \(isPrivate))")
        return filename
    }

    /// Saves video thumbnail with encryption if in private conversation
    func saveVideoThumbnail(data: Data, isPrivate: Bool) throws -> String {
        let documentsURL = getDocumentsDirectory()
        let timestamp = Int(Date().timeIntervalSince1970)
        let filename = "thumbnail_\(timestamp).webp"
        let subdirectory = isPrivate ? "PrivateGeneratedVideos" : "GeneratedVideos"
        let fileURL = documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(filename)

        // Create directory if it doesn't exist
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        if isPrivate {
            // Encrypt the thumbnail data
            let encryptedData = try EncryptionManager.shared.encrypt(data)
            try encryptedData.write(to: fileURL, options: [.atomic, .completeFileProtection])
        } else {
            // Save normally
            try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
        }

        print("🎬 Saved video thumbnail: \(filename) (encrypted: \(isPrivate))")
        return filename
    }

    /// Loads and decrypts generated video if needed
    func loadGeneratedVideo(filename: String, isPrivate: Bool) throws -> Data {
        let documentsURL = getDocumentsDirectory()
        let subdirectory = isPrivate ? "PrivateGeneratedVideos" : "GeneratedVideos"
        let fileURL = documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(filename)

        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw ImageEncryptionError.fileNotFound
        }

        if isPrivate {
            let encryptedData = try Data(contentsOf: fileURL)
            return try EncryptionManager.shared.decrypt(encryptedData)
        } else {
            return try Data(contentsOf: fileURL)
        }
    }

    /// Loads and decrypts video thumbnail if needed
    func loadVideoThumbnail(filename: String, isPrivate: Bool) throws -> Data {
        return try loadGeneratedVideo(filename: filename, isPrivate: isPrivate)
    }

    /// Gets the URL for a video file (for playback)
    /// Note: For private videos, this returns the encrypted file URL.
    /// Use loadGeneratedVideo() to get decrypted data for playback.
    func getVideoURL(filename: String, isPrivate: Bool) -> URL? {
        let documentsURL = getDocumentsDirectory()
        let subdirectory = isPrivate ? "PrivateGeneratedVideos" : "GeneratedVideos"
        let fileURL = documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(filename)

        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }

        return fileURL
    }

    /// Creates a temporary decrypted video file for playback (for private videos)
    /// Returns the temporary file URL that should be cleaned up after playback
    func createTemporaryVideoForPlayback(filename: String, isPrivate: Bool) throws -> URL {
        guard isPrivate else {
            // For non-private videos, return the original URL
            if let url = getVideoURL(filename: filename, isPrivate: false) {
                return url
            }
            throw ImageEncryptionError.fileNotFound
        }

        // Decrypt the video
        let decryptedData = try loadGeneratedVideo(filename: filename, isPrivate: true)

        // Write to a temporary file
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("temp_video_\(UUID().uuidString).mp4")
        try decryptedData.write(to: tempURL, options: [.atomic, .completeFileProtection])

        return tempURL
    }

    /// Cleans up temporary video file after playback
    func cleanupTemporaryVideo(at url: URL) {
        if url.path.contains(FileManager.default.temporaryDirectory.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Privacy Migration

    /// Moves all media/attachments referenced by a message between the
    /// plaintext and encrypted storage directories when a conversation's
    /// Private flag is toggled (encrypting on the way in, decrypting on the
    /// way out). Best-effort: missing files are skipped, failures leave the
    /// source file in place so nothing is lost.
    func migrateMessageMedia(message: Message, toPrivate: Bool) {
        var userImageFilenames: [String] = []
        if let filename = message.userImageFilename { userImageFilenames.append(filename) }
        if let filenames = message.userImageFilenames { userImageFilenames.append(contentsOf: filenames) }
        for filename in userImageFilenames {
            migrateFile(filename: filename, regularSubdirectory: "UserImages",
                        privateSubdirectory: "PrivateUserImages", toPrivate: toPrivate)
        }

        if let filename = message.imageFilename {
            migrateFile(filename: filename, regularSubdirectory: "GeneratedImages",
                        privateSubdirectory: "PrivateGeneratedImages", toPrivate: toPrivate)
        }

        if let filename = message.videoFilename {
            migrateFile(filename: filename, regularSubdirectory: "GeneratedVideos",
                        privateSubdirectory: "PrivateGeneratedVideos", toPrivate: toPrivate)
        }

        if let filename = message.videoThumbnailFilename {
            migrateFile(filename: filename, regularSubdirectory: "GeneratedVideos",
                        privateSubdirectory: "PrivateGeneratedVideos", toPrivate: toPrivate)
        }

        if let filenames = message.attachedDocumentFilenames {
            for filename in filenames {
                migrateFile(filename: filename, regularSubdirectory: "AttachedDocuments",
                            privateSubdirectory: "PrivateAttachedDocuments", toPrivate: toPrivate)
            }
        }
    }

    /// Moves a single file between the regular (plaintext) and private
    /// (encrypted) subdirectories, transforming its contents to match.
    private func migrateFile(filename: String, regularSubdirectory: String,
                             privateSubdirectory: String, toPrivate: Bool) {
        // Screenshot demo assets live in the asset catalog, not on disk
        guard !filename.hasPrefix("\(ariScreenshotAssetScheme)://") else { return }

        let documentsURL = getDocumentsDirectory()
        let sourceURL = documentsURL
            .appendingPathComponent(toPrivate ? regularSubdirectory : privateSubdirectory)
            .appendingPathComponent(filename)
        let destinationURL = documentsURL
            .appendingPathComponent(toPrivate ? privateSubdirectory : regularSubdirectory)
            .appendingPathComponent(filename)

        guard FileManager.default.fileExists(atPath: sourceURL.path) else { return }

        do {
            try FileManager.default.createDirectory(
                at: destinationURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try Data(contentsOf: sourceURL)
            let transformed: Data = toPrivate
                ? try EncryptionManager.shared.encrypt(data)
                : try EncryptionManager.shared.decrypt(data)
            try transformed.write(to: destinationURL, options: [.atomic, .completeFileProtection])
            try FileManager.default.removeItem(at: sourceURL)
        } catch {
            print("⚠️ [PrivacyMigration] Failed to migrate \(filename): \(error)")
        }
    }

    // MARK: - Cleanup

    /// Cleans up image and video files for a message
    func cleanupMessageImages(message: Message, isPrivate: Bool) {
        let documentsURL = getDocumentsDirectory()

        // Clean up user images
        if let filename = message.userImageFilename {
            let subdirectory = isPrivate ? "PrivateUserImages" : "UserImages"
            let fileURL = documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(filename)
            try? FileManager.default.removeItem(at: fileURL)
        }

        if let filenames = message.userImageFilenames {
            let subdirectory = isPrivate ? "PrivateUserImages" : "UserImages"
            for filename in filenames {
                let fileURL = documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(filename)
                try? FileManager.default.removeItem(at: fileURL)
            }
        }

        // Clean up generated images
        if let filename = message.imageFilename {
            let subdirectory = isPrivate ? "PrivateGeneratedImages" : "GeneratedImages"
            let fileURL = documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(filename)
            try? FileManager.default.removeItem(at: fileURL)
        }

        // Clean up generated videos
        if let filename = message.videoFilename {
            let subdirectory = isPrivate ? "PrivateGeneratedVideos" : "GeneratedVideos"
            let fileURL = documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(filename)
            try? FileManager.default.removeItem(at: fileURL)
        }

        // Clean up video thumbnails
        if let filename = message.videoThumbnailFilename {
            let subdirectory = isPrivate ? "PrivateGeneratedVideos" : "GeneratedVideos"
            let fileURL = documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(filename)
            try? FileManager.default.removeItem(at: fileURL)
        }

        // Clean up attached documents
        if let filenames = message.attachedDocumentFilenames {
            let subdirectory = isPrivate ? "PrivateAttachedDocuments" : "AttachedDocuments"
            for filename in filenames {
                let fileURL = documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(filename)
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    // MARK: - Helper

    private func getDocumentsDirectory() -> URL {
        // Test seam: tests point the app's documents at a scratch folder.
        if let override = iCloudManager.shared.documentsDirectoryOverride { return override }
        // Use iCloud Documents if available
        if let iCloudURL = FileManager.default.url(forUbiquityContainerIdentifier: "iCloud.Ari")?.appendingPathComponent("Documents") {
            return iCloudURL
        } else {
            // Fall back to local documents
            return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        }
    }

    // MARK: - EXIF Reading

    /// Reads the user prompt from EXIF metadata
    func readUserPromptFromEXIF(imageURL: URL) -> String? {
        guard let imageSource = CGImageSourceCreateWithURL(imageURL as CFURL, nil) else {
            print("⚠️ Failed to create image source for EXIF reading")
            return nil
        }

        guard let imageProperties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [String: Any] else {
            print("⚠️ Failed to read image properties")
            return nil
        }

        // Try EXIF UserComment first
        if let exifDict = imageProperties[kCGImagePropertyExifDictionary as String] as? [String: Any],
           let userComment = exifDict[kCGImagePropertyExifUserComment as String] as? String,
           !userComment.isEmpty {
            print("✅ Read user prompt from EXIF UserComment: \(userComment.prefix(50))...")
            return userComment
        }

        // Try TIFF ImageDescription
        if let tiffDict = imageProperties[kCGImagePropertyTIFFDictionary as String] as? [String: Any],
           let imageDescription = tiffDict[kCGImagePropertyTIFFImageDescription as String] as? String,
           !imageDescription.isEmpty {
            print("✅ Read user prompt from TIFF ImageDescription: \(imageDescription.prefix(50))...")
            return imageDescription
        }

        // Try PNG Description
        if let pngDict = imageProperties[kCGImagePropertyPNGDictionary as String] as? [String: Any],
           let description = pngDict[kCGImagePropertyPNGDescription as String] as? String,
           !description.isEmpty {
            return description
        }

        // Try IPTC Caption
        if let iptcDict = imageProperties[kCGImagePropertyIPTCDictionary as String] as? [String: Any],
           let caption = iptcDict[kCGImagePropertyIPTCCaptionAbstract as String] as? String,
           !caption.isEmpty {
            print("✅ Read user prompt from IPTC Caption: \(caption.prefix(50))...")
            return caption
        }

        print("📝 No user prompt found in EXIF metadata")
        return nil
    }

    /// Reads the model name from EXIF metadata
    func readModelNameFromEXIF(imageURL: URL) -> String? {
        guard let imageSource = CGImageSourceCreateWithURL(imageURL as CFURL, nil) else {
            return nil
        }

        guard let imageProperties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [String: Any] else {
            return nil
        }

        // Try TIFF Software field
        if let tiffDict = imageProperties[kCGImagePropertyTIFFDictionary as String] as? [String: Any],
           let software = tiffDict[kCGImagePropertyTIFFSoftware as String] as? String,
           software.hasPrefix("Ari - ") {
            let modelName = software.replacingOccurrences(of: "Ari - ", with: "")
            print("✅ Read model name from TIFF Software: \(modelName)")
            return modelName
        }

        // PNG Software (where generated PNGs keep it)
        if let pngDict = imageProperties[kCGImagePropertyPNGDictionary as String] as? [String: Any],
           let software = pngDict[kCGImagePropertyPNGSoftware as String] as? String,
           software.hasPrefix("Ari - ") {
            return software.replacingOccurrences(of: "Ari - ", with: "")
        }

        return nil
    }
}

// MARK: - Errors

enum ImageEncryptionError: Error {
    case invalidImageData
    case fileNotFound
    case encryptionFailed
    case decryptionFailed

    var localizedDescription: String {
        switch self {
        case .invalidImageData:
            return "Invalid image data"
        case .fileNotFound:
            return "Image file not found"
        case .encryptionFailed:
            return "Failed to encrypt image"
        case .decryptionFailed:
            return "Failed to decrypt image"
        }
    }
}
