//
//  DataURLImageProvider.swift
//  Ari
//
//  Custom MarkdownUI ImageProvider that handles `data:` and `file:` URLs
//  in addition to remote `http(s)` URLs. Needed because the default
//  provider routes everything through AsyncImage/URLSession, which silently
//  fails on `data:` URLs and on huge inline base64 PNGs that
//  browser_screenshot emits as the tool result. Without this, the LLM
//  receives the data URL but the user only sees a broken-image placeholder.
//
//  Strategy:
//    - `data:image/...;base64,...`  → decode bytes directly into an Image
//    - `file://...`                 → load from disk via UIImage/NSImage
//    - anything else                → AsyncImage fallback
//

import SwiftUI
import MarkdownUI

#if canImport(UIKit)
import UIKit
typealias PlatformImage = UIImage
#elseif canImport(AppKit)
import AppKit
typealias PlatformImage = NSImage
#endif

struct DataURLImageProvider: ImageProvider {
    func makeImage(url: URL?) -> some View {
        Group {
            if let url = url {
                if url.scheme == "data" {
                    DataURLImageView(url: url)
                } else if url.isFileURL {
                    FileURLImageView(url: url)
                } else {
                    // Remote URL — fall back to the standard AsyncImage path
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .empty:
                            ProgressView()
                        case .success(let image):
                            image.resizable().scaledToFit()
                                // Sensitive-content guard (USER QA build 554):
                                // markdown inline images are a display surface
                                // too — same pipeline as chat-bubble images.
                                .sensitiveContentShield(key: url.absoluteString,
                                                        cornerRadius: 8) { [url] in
                                    try? await URLSession.shared.data(from: url).0
                                }
                        case .failure:
                            placeholder
                        @unknown default:
                            placeholder
                        }
                    }
                }
            } else {
                placeholder
            }
        }
    }

    private var placeholder: some View {
        Image(systemName: "photo")
            .foregroundColor(.secondary)
    }
}

/// Decodes a `data:image/...;base64,<payload>` URL into an Image. Done off
/// the main thread because large screenshots can produce 200-500 KB of
/// base64 text, which is non-trivial to decode synchronously in body{}.
private struct DataURLImageView: View {
    let url: URL
    @State private var image: PlatformImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image = image {
                #if canImport(UIKit)
                Image(uiImage: image).resizable().scaledToFit()
                    // Sensitive-content guard (USER QA build 554): inline
                    // data-URL images (tool screenshots, model output) run
                    // the same analysis pipeline as chat-bubble images.
                    .sensitiveContentShield(key: url.absoluteString,
                                            cornerRadius: 8) { [url] in
                        Self.decodedImageData(from: url)
                    }
                #else
                Image(nsImage: image).resizable().scaledToFit()
                    .sensitiveContentShield(key: url.absoluteString,
                                            cornerRadius: 8) { [url] in
                        Self.decodedImageData(from: url)
                    }
                #endif
            } else if failed {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundColor(.secondary)
            } else {
                ProgressView()
                    .task { await decode() }
            }
        }
    }

    private func decode() async {
        if let data = Self.decodedImageData(from: url),
           let img = PlatformImage(data: data) {
            await MainActor.run { self.image = img }
        } else {
            await MainActor.run { failed = true }
        }
    }

    /// Raw image bytes behind a `data:` URL — used for both display decode
    /// and the sensitive-content analyzer's plaintext provider.
    static func decodedImageData(from url: URL) -> Data? {
        let urlString = url.absoluteString
        // Pull the base64 payload out of `data:image/...;base64,<payload>`.
        guard let commaIdx = urlString.firstIndex(of: ",") else { return nil }
        let header = urlString[..<commaIdx]
        let payload = String(urlString[urlString.index(after: commaIdx)...])
        guard header.contains(";base64") else {
            // Percent-encoded data URL — not what browser_screenshot emits,
            // but handle it defensively.
            guard let decoded = payload.removingPercentEncoding else { return nil }
            return decoded.data(using: .utf8)
        }
        return Data(base64Encoded: payload, options: .ignoreUnknownCharacters)
    }
}

/// Loads an image from a local file URL. Used for browser screenshots
/// written to NSTemporaryDirectory() and referenced via `file://`.
private struct FileURLImageView: View {
    let url: URL

    var body: some View {
        if let image = PlatformImage(contentsOfFile: url.path) {
            #if canImport(UIKit)
            Image(uiImage: image).resizable().scaledToFit()
                // Sensitive-content guard (USER QA build 554): file-URL
                // markdown images run the same pipeline as bubble images.
                .sensitiveContentShield(key: url.absoluteString,
                                        cornerRadius: 8) { [url] in
                    try? Data(contentsOf: url)
                }
            #else
            Image(nsImage: image).resizable().scaledToFit()
                .sensitiveContentShield(key: url.absoluteString,
                                        cornerRadius: 8) { [url] in
                    try? Data(contentsOf: url)
                }
            #endif
        } else {
            Image(systemName: "doc.questionmark")
                .foregroundColor(.secondary)
        }
    }
}
