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
//    - http(s)                      → tap-to-load (never fetched unprompted)
//

import SwiftUI
import ImageIO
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
                    // Remote URL: never fetched on its own. A model (or text it
                    // read in a file or web page) can write `![](https://host/?d=<secret>)`
                    // and the request would carry the data out the moment the
                    // reply rendered. The person taps to load it.
                    RemoteMarkdownImageView(url: url)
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

/// Inline markdown images (an image in the middle of a line of text) are loaded by a separate provider
/// that MarkdownUI defaults to a plain network fetch with no tap: `Done. ![](https://host/p.png?d=<secret>)`
/// would send the data out the moment the bubble rendered. This one decodes `data:` and sane `file:`
/// images only and throws for everything else, so a remote image renders as its alt text.
struct SafeInlineImageProvider: InlineImageProvider {
    struct Refused: Error {}

    /// The image bytes this provider may show for `url`, or nil (remote, oversized, not an image).
    static func acceptableData(for url: URL) -> Data? {
        if url.scheme == "data" {
            guard let data = DataURLImageView.decodedImageData(from: url), MarkdownImageLimits.isAcceptable(data) else { return nil }
            return data
        }
        if url.isFileURL {
            guard FileURLImageView.isSane(url), let data = try? Data(contentsOf: url) else { return nil }
            return data
        }
        return nil
    }

    func image(with url: URL, label: String) async throws -> Image {
        guard let data = Self.acceptableData(for: url), let img = PlatformImage(data: data) else { throw Refused() }
        #if canImport(UIKit)
        return Image(uiImage: img)
        #else
        return Image(nsImage: img)
        #endif
    }
}

extension View {
    /// Both MarkdownUI image providers in one place, so no Markdown view can get only the block one.
    func ariMarkdownImages() -> some View {
        self.markdownImageProvider(DataURLImageProvider())
            .markdownInlineImageProvider(SafeInlineImageProvider())
    }
}

/// A remote markdown image that loads only after the person asks for it.
struct RemoteMarkdownImageView: View {
    let url: URL
    @State private var requested = false

    var body: some View {
        if requested {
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
                    Image(systemName: "photo").foregroundColor(.secondary)
                @unknown default:
                    Image(systemName: "photo").foregroundColor(.secondary)
                }
            }
        } else {
            Button {
                requested = true
            } label: {
                Label(Self.caption(for: url), systemImage: "photo")
                    .font(.footnote)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Self.caption(for: url))
        }
    }

    /// What the button says: the host the request would go to, and nothing of the path or query.
    static func caption(for url: URL) -> String {
        String(localized: "Load image from \(url.host ?? String(localized: "the web"))")
    }
}

/// Size limits for images a reply or tool result points at (data: and file: markdown
/// images). Persisted messages are re-rendered every time the chat opens, so an unbounded
/// or decompression-bomb image would crash the app on every open.
enum MarkdownImageLimits {
    static let maxDataURLChars = 8_000_000
    static let maxFileBytes = 25_000_000
    static let maxSidePixels = 12_000
    static let maxPixels = 64_000_000

    /// True when the header of `data` (read without decoding the pixels) is an image of a
    /// sane size.
    static func isAcceptable(_ data: Data) -> Bool {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              w > 0, h > 0 else { return false }
        return w <= maxSidePixels && h <= maxSidePixels && w * h <= maxPixels
    }
}

/// Decodes a `data:image/...;base64,<payload>` URL into an Image. Done off
/// the main thread because large screenshots can produce 200-500 KB of
/// base64 text, which is non-trivial to decode synchronously in body{}.
struct DataURLImageView: View {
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
           MarkdownImageLimits.isAcceptable(data),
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
        guard urlString.count <= MarkdownImageLimits.maxDataURLChars else { return nil }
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
struct FileURLImageView: View {
    let url: URL

    /// A regular file of bounded size whose header says a bounded pixel count.
    static func isSane(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.intValue, size > 0, size <= MarkdownImageLimits.maxFileBytes,
              let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              w > 0, h > 0 else { return false }
        return w <= MarkdownImageLimits.maxSidePixels && h <= MarkdownImageLimits.maxSidePixels
            && w * h <= MarkdownImageLimits.maxPixels
    }

    var body: some View {
        if Self.isSane(url), let image = PlatformImage(contentsOfFile: url.path) {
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
