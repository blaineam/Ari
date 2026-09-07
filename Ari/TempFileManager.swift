//
//  TempFileManager.swift
//  Ari
//
//  Manages temporary files and ensures cleanup to prevent storage bloat.
//

import Foundation

/// Manages temporary files created by the app
/// Provides tracking, cleanup after use, and periodic cleanup of old files
public final class TempFileManager {

    public static let shared = TempFileManager()

    /// Prefix used for all Ari temp files to identify them
    private let ariPrefix = "ari_"

    /// Known prefixes used by the app for temp files
    private let knownPrefixes = [
        "share_",
        "thumb_",
        "video_",
        "gallery_video_",
        "temp_video_",
        "preview_",
        "ari_"
    ]

    /// Media file extensions that we create as temp files
    private let mediaExtensions = ["png", "jpg", "jpeg", "mp4", "mov", "gif", "webp", "html"]

    /// Maximum age for any media file before aggressive cleanup (24 hours)
    /// This catches files that might have been missed by prefix-based cleanup
    private let maxMediaFileAge: TimeInterval = 86400

    /// Maximum age for temp files before cleanup (1 hour)
    private let maxTempFileAge: TimeInterval = 3600

    private let fileManager = FileManager.default

    /// A temp directory this process can actually WRITE to.
    ///
    /// `FileManager.temporaryDirectory` is normally right, but it is not
    /// guaranteed writable — observed in the field as
    /// "You don't have permission to save the file … in the folder tmp" when
    /// generating a Draw Things image, which surfaced to the user as a bare
    /// "Failed to generate image." Resolving it once at init and never checking
    /// meant one unwritable directory broke every temp-file feature for the
    /// whole session, with an error that named none of that.
    ///
    /// Probe, and fall back to the app's own Caches directory, which is always
    /// writable inside the container.
    ///
    /// Deliberately NOT `lazy`. Caching the answer for the life of the process
    /// is the same mistake in a new place: the directory that probed clean at
    /// first use can be GONE later. A container's `tmp` is purgeable — the
    /// system reclaims it while the Mac is idle or asleep — and a windowless
    /// dispatch host can run for days across many such sweeps. That produced
    /// exactly the reported symptom: image generation failing to read or write
    /// tmp, not on every generation, and "self-recovering sporadically" as
    /// something else recreated the directory.
    ///
    /// Re-resolved per call, and the winner is created before it is handed
    /// back. The probe is a few file-system calls against a directory that is
    /// almost always already there, which is nothing next to writing an image.
    /// Guards `lastResolvedTempDirectory`. Image generation and video export
    /// both ask for temp URLs off the main thread, and this is a singleton.
    private let resolveLock = NSLock()
    private var lastResolvedTempDirectory: URL?

    private var tempDirectory: URL {
        resolveLock.lock()
        defer { resolveLock.unlock() }

        // Fast path: the previous answer, if it is still real and writable.
        if let cached = lastResolvedTempDirectory, isWritable(cached) {
            return cached
        }

        let candidates: [URL] = [
            FileManager.default.temporaryDirectory,
            (try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                          appropriateFor: nil, create: true))?
                .appendingPathComponent("AriTemp", isDirectory: true),
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
                .appendingPathComponent("AriTemp", isDirectory: true),
        ].compactMap { $0 }

        for candidate in candidates where isWritable(candidate) {
            if lastResolvedTempDirectory != candidate {
                DispatchDiagnosticLog.log("temp dir resolved to \(candidate.path)")
            }
            lastResolvedTempDirectory = candidate
            return candidate
        }
        // Nothing probed clean; return the system temp dir so behaviour is no
        // worse than before, and the write error still names a real path.
        DispatchDiagnosticLog.log("temp dir: NO writable candidate — falling back to \(FileManager.default.temporaryDirectory.path)")
        lastResolvedTempDirectory = nil
        return FileManager.default.temporaryDirectory
    }

    /// Exists (creating it if the system reclaimed it) AND accepts a write.
    /// Both halves matter: a purged container tmp fails the first, and a
    /// sandbox or permissions problem fails the second with the directory
    /// still sitting there.
    private func isWritable(_ directory: URL) -> Bool {
        if !fileManager.fileExists(atPath: directory.path) {
            guard (try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)) != nil else {
                return false
            }
        }
        let probe = directory.appendingPathComponent(".ari-write-probe-\(UUID().uuidString)")
        guard (try? Data().write(to: probe)) != nil else { return false }
        try? fileManager.removeItem(at: probe)
        return true
    }

    private init() {}

    // MARK: - Create Temp Files

    /// Create a temp file URL with tracking prefix
    /// - Parameters:
    ///   - filename: Original filename or description
    ///   - ext: File extension (e.g., "png", "mp4")
    /// - Returns: URL for the temp file
    public func createTempURL(filename: String? = nil, ext: String) -> URL {
        let name = filename ?? UUID().uuidString
        let safeName = name.replacingOccurrences(of: "/", with: "_")
        return tempDirectory.appendingPathComponent("\(ariPrefix)\(safeName).\(ext)")
    }

    /// Create a temp file URL for sharing
    public func createShareTempURL(ext: String) -> URL {
        return tempDirectory.appendingPathComponent("share_\(UUID().uuidString).\(ext)")
    }

    /// Create a temp file URL for video playback
    public func createVideoTempURL() -> URL {
        return tempDirectory.appendingPathComponent("video_\(UUID().uuidString).mp4")
    }

    /// Create a temp file URL for video thumbnails
    public func createThumbTempURL() -> URL {
        return tempDirectory.appendingPathComponent("thumb_\(UUID().uuidString).mp4")
    }

    // MARK: - Cleanup

    /// Clean up a single temp file
    /// - Parameter url: URL of the temp file to delete
    public func cleanup(_ url: URL) {
        guard url.path.hasPrefix(tempDirectory.path) else {
            print("[TempFileManager] Refusing to delete non-temp file: \(url.path)")
            return
        }

        do {
            try fileManager.removeItem(at: url)
            print("[TempFileManager] Cleaned up: \(url.lastPathComponent)")
        } catch {
            // File may already be deleted, ignore errors
        }
    }

    /// Clean up multiple temp files
    /// - Parameter urls: URLs of temp files to delete
    public func cleanup(_ urls: [URL]) {
        for url in urls {
            cleanup(url)
        }
    }

    /// Clean up all Ari-created temp files older than maxTempFileAge
    /// Call this on app launch
    public func cleanupOldTempFiles() {
        let now = Date()
        var cleanedCount = 0

        do {
            let contents = try fileManager.contentsOfDirectory(
                at: tempDirectory,
                includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )

            for fileURL in contents {
                // Skip directories
                var isDirectory: ObjCBool = false
                guard fileManager.fileExists(atPath: fileURL.path, isDirectory: &isDirectory),
                      !isDirectory.boolValue else { continue }

                let filename = fileURL.lastPathComponent
                let ext = fileURL.pathExtension.lowercased()

                // Check if this is one of our temp files (by prefix or legacy UUID pattern)
                let isOurFile = knownPrefixes.contains { filename.hasPrefix($0) } ||
                                isLegacyTempFile(filename: filename)

                // Also check if it's a media file (for aggressive cleanup of old files)
                let isMediaFile = mediaExtensions.contains(ext)

                // Check file age
                if let attributes = try? fileManager.attributesOfItem(atPath: fileURL.path),
                   let modDate = attributes[.modificationDate] as? Date {
                    let age = now.timeIntervalSince(modDate)

                    // Clean up our files after 1 hour, or any media file after 24 hours
                    let shouldClean = (isOurFile && age > maxTempFileAge) ||
                                      (isMediaFile && age > maxMediaFileAge)

                    if shouldClean {
                        try? fileManager.removeItem(at: fileURL)
                        cleanedCount += 1
                        print("[TempFileManager] Removed: \(filename) (age: \(Int(age/3600))h)")
                    }
                }
            }

            if cleanedCount > 0 {
                print("[TempFileManager] Cleaned up \(cleanedCount) old temp files")
            } else {
                print("[TempFileManager] No old temp files to clean up")
            }
        } catch {
            print("[TempFileManager] Error scanning temp directory: \(error)")
        }
    }

    /// Check if a filename matches legacy temp file patterns from before prefixes were added
    /// Matches patterns like:
    /// - "8F3E9A2B-1C4D-5E6F-7A8B-9C0D1E2F3A4B.png" (plain UUID)
    /// - "8F3E9A2B-1C4D-5E6F-7A8B-9C0D1E2F3A4B_generated_123456.png" (UUID with suffix)
    private func isLegacyTempFile(filename: String) -> Bool {
        // UUID pattern with optional suffix: UUID.ext or UUID_anything.ext
        let uuidPattern = "^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}(_[^.]+)?\\.(png|jpg|jpeg|mp4|mov|html)$"
        return filename.range(of: uuidPattern, options: .regularExpression) != nil
    }

    /// Clean up all Ari-created temp files (aggressive cleanup)
    /// Use sparingly, e.g., when app is terminating
    public func cleanupAllTempFiles() {
        var cleanedCount = 0

        do {
            let contents = try fileManager.contentsOfDirectory(
                at: tempDirectory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )

            for fileURL in contents {
                let filename = fileURL.lastPathComponent

                // Check if this is one of our temp files (by prefix or legacy UUID pattern)
                let isOurFile = knownPrefixes.contains { filename.hasPrefix($0) } ||
                                isLegacyTempFile(filename: filename)
                guard isOurFile else { continue }

                try? fileManager.removeItem(at: fileURL)
                cleanedCount += 1
            }

            if cleanedCount > 0 {
                print("[TempFileManager] Cleaned up all \(cleanedCount) temp files")
            }
        } catch {
            print("[TempFileManager] Error cleaning temp directory: \(error)")
        }
    }
}

// MARK: - Share Cleanup Helper

extension TempFileManager {

    /// Track URLs that need cleanup after sharing completes
    private static var pendingShareCleanup: [URL] = []
    private static let cleanupLock = NSLock()

    /// Register URLs for cleanup after sharing
    public func registerForShareCleanup(_ urls: [URL]) {
        Self.cleanupLock.lock()
        Self.pendingShareCleanup.append(contentsOf: urls)
        Self.cleanupLock.unlock()

        // Schedule cleanup after a delay (share sheets take time)
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
            self?.cleanupPendingShareFiles()
        }
    }

    /// Clean up files registered for share cleanup
    private func cleanupPendingShareFiles() {
        Self.cleanupLock.lock()
        let urls = Self.pendingShareCleanup
        Self.pendingShareCleanup.removeAll()
        Self.cleanupLock.unlock()

        cleanup(urls)
    }
}
