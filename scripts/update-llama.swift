#!/usr/bin/env swift

import Foundation
import CryptoKit

// Usage: swift update-llama.swift b5046
guard CommandLine.arguments.count > 1 else {
    print("❌ Usage: swift update-llama.swift <build-number>")
    print("   Example: swift update-llama.swift b5046")
    exit(1)
}

let buildNumber = CommandLine.arguments[1]
let xcframeworkURL = "https://github.com/ggml-org/llama.cpp/releases/download/\(buildNumber)/llama-\(buildNumber)-xcframework.zip"

print("📦 Updating llama.cpp to \(buildNumber)...")
print("🔗 URL: \(xcframeworkURL)")

// Download the file
print("⬇️  Downloading...")
guard let url = URL(string: xcframeworkURL) else {
    print("❌ Invalid URL")
    exit(1)
}

let semaphore = DispatchSemaphore(value: 0)
var downloadedData: Data?
var downloadError: Error?

let task = URLSession.shared.dataTask(with: url) { data, response, error in
    downloadedData = data
    downloadError = error
    semaphore.signal()
}
task.resume()
semaphore.wait()

if let error = downloadError {
    print("❌ Download failed: \(error.localizedDescription)")
    exit(1)
}

guard let data = downloadedData else {
    print("❌ No data downloaded")
    exit(1)
}

print("✅ Downloaded \(data.count) bytes")

// Calculate SHA256 checksum
print("🔐 Calculating checksum...")
let hash = SHA256.hash(data: data)
let checksum = hash.compactMap { String(format: "%02x", $0) }.joined()
print("✅ Checksum: \(checksum)")

// Update Package.swift
print("📝 Updating Package.swift...")
let packagePath = "Package.swift"
guard let packageContent = try? String(contentsOfFile: packagePath, encoding: .utf8) else {
    print("❌ Could not read Package.swift")
    exit(1)
}

// Replace URL and checksum
var updatedContent = packageContent
    .replacingOccurrences(
        of: #/url: "https://github\.com/ggml-org/llama\.cpp/releases/download/[^"]+"/,
        with: "url: \"\(xcframeworkURL)\"",
        options: .regularExpression
    )
    .replacingOccurrences(
        of: #/checksum: "[^"]+"/,
        with: "checksum: \"\(checksum)\"",
        options: .regularExpression
    )

// Write updated content
do {
    try updatedContent.write(toFile: packagePath, atomically: true, encoding: .utf8)
    print("✅ Package.swift updated successfully!")
    print("")
    print("🎉 llama.cpp updated to \(buildNumber)")
    print("   URL: \(xcframeworkURL)")
    print("   Checksum: \(checksum)")
} catch {
    print("❌ Failed to write Package.swift: \(error)")
    exit(1)
}
