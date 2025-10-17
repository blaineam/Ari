//
//  ImageEncryptionHelper.swift
//  Ari
//
//  Helper methods for encrypting/decrypting images in private conversations
//

import Foundation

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
            try encryptedData.write(to: fileURL)
        } else {
            // Save normally
            try imageData.write(to: fileURL)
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
            try encryptedData.write(to: fileURL)
        } else {
            // Save normally
            try imageData.write(to: fileURL)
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
    func saveGeneratedImage(data: Data, isPrivate: Bool) throws -> String {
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

        if isPrivate {
            // Encrypt the image data
            let encryptedData = try EncryptionManager.shared.encrypt(data)
            try encryptedData.write(to: fileURL)
        } else {
            // Save normally
            try data.write(to: fileURL)
        }

        return filename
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
            try encryptedData.write(to: fileURL)
        } else {
            // Save normally
            try contentData.write(to: fileURL)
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

    // MARK: - Cleanup

    /// Cleans up image files for a message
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
        // Use iCloud Documents if available
        if let iCloudURL = FileManager.default.url(forUbiquityContainerIdentifier: "iCloud.Ari")?.appendingPathComponent("Documents") {
            return iCloudURL
        } else {
            // Fall back to local documents
            return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        }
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
