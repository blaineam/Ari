//
//  iCloudRetry.swift
//  Ari
//
//  Shared utility for reading iCloud Drive files with retry-after-download.
//  When a file is a cloud-only stub, triggers download and retries with
//  exponential backoff instead of immediately returning nil.
//

import Foundation

enum iCloudRetry {
    /// Attempts to read an iCloud Drive file, retrying with exponential backoff
    /// if the file is not yet downloaded. Waits up to ~1.4s total.
    ///
    /// Attempt schedule: immediate read, then 200ms, 400ms, 800ms delays.
    /// Returns nil if the file is still unavailable after all attempts.
    static func readWithRetry(url: URL, maxAttempts: Int = 4) async -> Data? {
        var delay: UInt64 = 200_000_000 // 200ms in nanoseconds

        for attempt in 0..<maxAttempts {
            // Check if file needs to be downloaded from iCloud
            if let rv = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .isUbiquitousItemKey]),
               rv.isUbiquitousItem == true,
               rv.ubiquitousItemDownloadingStatus != .current {
                // Trigger iCloud download
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)

                if attempt < maxAttempts - 1 {
                    try? await Task.sleep(nanoseconds: delay)
                    delay = min(delay * 2, 1_000_000_000) // Cap at 1s
                    continue
                }
            }

            // Try to read the file
            if let data = try? Data(contentsOf: url), !data.isEmpty {
                if attempt > 0 {
                    print("☁️ [iCloudRetry] Read succeeded on attempt \(attempt + 1) for \(url.lastPathComponent)")
                }
                return data
            }

            // File doesn't exist or is empty — retry if we have attempts left
            if attempt < maxAttempts - 1 {
                try? await Task.sleep(nanoseconds: delay)
                delay = min(delay * 2, 1_000_000_000)
            }
        }

        return nil
    }
}
