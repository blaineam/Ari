//
//  PhotoStudioHandoff.swift
//  Ari
//
//  Receiving a photograph from Luma Editor.
//
//  The two apps do different jobs, and the split is deliberate. Luma is a
//  developing room: every edit there is a parameter that can be read back,
//  changed and reversed, and nothing it does invents content. Taking a whole
//  object out of a picture means inventing what was behind it, which makes
//  the photograph a different kind of object — so that operation lives here,
//  on the other side of an app boundary, where the distinction is visible
//  rather than buried in a slider.
//
//  Luma writes the frame and a manifest into a container both apps carry and
//  opens `ari://photo-studio?handoff=<id>`. This reads the pair, copies it
//  somewhere Ari owns, and hands it to the studio.
//
//  The contract lives in Luma's repo as docs-photo-studio-handoff.md.
//

import Foundation
import CoreGraphics
import ImageIO
import Photos
import os

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.blainemiller.Ari",
                            category: "PhotoStudioHandoff")

enum PhotoStudioHandoff {

    /// The container both apps carry.
    ///
    /// Neither app's own group would do — Ari's belongs to Mi Speaks and
    /// Luma's is its own — so this is a third, named for what it carries.
    static let sharedGroup = "group.com.blainemiller.photostudio"
    /// What Luma writes beside the image.
    struct Manifest: Codable {
        init() {}

        /// Field by field, and a date in either shape.
        ///
        /// Decoding the struct in one go meant a single field in the wrong
        /// form failed everything, and the fallback to defaults then threw
        /// away the return URL along with it. Luma wrote `createdAt` as a
        /// number, this read it as a string, and every save went to the
        /// library. A field this side does not need must not be able to cost
        /// one it does.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            sourceApp = try? c.decodeIfPresent(String.self, forKey: .sourceApp)
            assetIdentifier = try? c.decodeIfPresent(String.self, forKey: .assetIdentifier)
            intent = try? c.decodeIfPresent(Intent.self, forKey: .intent)
            returnURL = try? c.decodeIfPresent(String.self, forKey: .returnURL)
            if let text = try? c.decodeIfPresent(String.self, forKey: .createdAt) {
                createdAt = ISO8601DateFormatter().date(from: text)
            } else if let seconds = try? c.decodeIfPresent(Double.self, forKey: .createdAt) {
                createdAt = Date(timeIntervalSinceReferenceDate: seconds)
            }
        }

        private enum CodingKeys: String, CodingKey {
            case sourceApp, assetIdentifier, intent, createdAt, returnURL
        }

        var sourceApp: String?
        /// The Photos asset it came from, when it came from the library.
        /// A hint: the frame already has Luma's edit baked in, so writing
        /// back replaces that asset's rendered content.
        var assetIdentifier: String?
        var intent: Intent?
        var createdAt: Date?
        /// Where the finished picture goes back to. Luma supplies this; when
        /// it is absent the picture came from somewhere with no way home.
        var returnURL: String?

        enum Intent: String, Codable {
            case removeObject
            case open
        }
    }

    struct Delivery {
        let image: CGImage
        let manifest: Manifest
        /// Kept so the result can be written back beside the original.
        let id: String
    }

    /// Whichever handover is currently open in the studio.
    ///
    /// The studio takes a CGImage and knows nothing about where it came
    /// from, so this remembers on its behalf — otherwise Save has no way to
    /// tell a picture that should go home from one that should go to the
    /// library.
    @MainActor
    static var openDelivery: Delivery?

    /// Reads a handover and takes ownership of it.
    ///
    /// The files are removed once read, not left for Luma's sweep: a shared
    /// container is the user's disk, and photographs are large. Reading
    /// first and deleting after means a failure here leaves the pair for a
    /// retry rather than losing the picture.
    /// Test seam: stands in for the App Group container, which an unsigned
    /// test build does not have. Always nil in the app.
    static var containerOverride: URL?

    private static var sharedContainer: URL? {
        containerOverride ?? FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: sharedGroup)
    }

    static func claim(_ id: String) -> Delivery? {
        guard isSafe(id) else {
            logger.error("Refused a handoff id that is not a plain identifier")
            return nil
        }
        guard let container = sharedContainer else {
            logger.error("Shared container is missing — is the App Group on this target?")
            return nil
        }

        let directory = container.appendingPathComponent(folder, isDirectory: true)
        let imageURL = directory.appendingPathComponent("\(id).heic")
        let manifestURL = directory.appendingPathComponent("\(id).json")

        guard let data = try? Data(contentsOf: imageURL),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              // Header first: a tiny file can declare an enormous canvas (decompression bomb).
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, width <= 12_000, height <= 12_000, width * height <= 80_000_000,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            logger.error("Handoff image could not be read")
            return nil
        }

        // A missing or unreadable manifest is not fatal: the picture is the
        // part that matters, and defaults cover the rest.
        let manifest = (try? Data(contentsOf: manifestURL))
            .flatMap { try? JSONDecoder.handoff.decode(Manifest.self, from: $0) }
            ?? Manifest()

        try? FileManager.default.removeItem(at: imageURL)
        try? FileManager.default.removeItem(at: manifestURL)

        return Delivery(image: image, manifest: manifest, id: id)
    }

    /// URL schemes a finished picture may be handed back to.
    static let allowedReturnSchemes: Set<String> = ["luma"]

    /// Only a plain identifier, never a path.
    ///
    /// The id arrives from a URL that any app on the device can open, so it
    /// is untrusted input. Without this check a crafted `handoff=../../…`
    /// would read and then DELETE a file elsewhere in the container.
    private static func isSafe(_ id: String) -> Bool {
        !id.isEmpty
            && id.count <= 64
            && id.allSatisfy { $0.isHexDigit || $0 == "-" }
    }
}

// MARK: - Giving it back

extension PhotoStudioHandoff {

    /// Sends the finished picture back where it came from.
    ///
    /// Returns the URL to open, or nil when this picture has no way home —
    /// in which case the library is the right destination after all.
    ///
    /// Writing to Photos and stopping there was the original design and it
    /// was wrong: you come here from the middle of an edit, and finishing in
    /// a different app leaves you with a new asset in the library and the
    /// edit you left still waiting. The point of the trip is to carry on.
    @MainActor
    static func sendBack(_ image: CGImage, for delivery: Delivery) -> URL? {
        guard let returnURL = delivery.manifest.returnURL,
              let url = URL(string: returnURL),
              // The manifest is a file in a shared container that any app of the group can
              // write; the return URL may only be the one partner app's scheme. A deny-list let
              // `shortcuts://run-shortcut?name=…`, `ari://…`, `prefs:` and `facetime:` through.
              let scheme = url.scheme?.lowercased(),
              Self.allowedReturnSchemes.contains(scheme),
              let container = sharedContainer else { return nil }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, "public.heic" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }

        let directory = container.appendingPathComponent(folder, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try (data as Data).write(to: directory.appendingPathComponent("\(delivery.id)-result.heic"))
        } catch {
            logger.error("Couldn't write the picture back: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        return url
    }

    private static let folder = "PhotoStudioHandoff"

    /// Writes an edited handover back to the Photos library.
    ///
    /// A new asset rather than a replacement, even when the manifest names
    /// the original. The picture that arrived already had Luma's edit baked
    /// into it, so writing over the source would collapse two apps' work
    /// into one irreversible result — and neither app asked the person
    /// whether they wanted to lose the version they came from.
    static func saveToPhotos(_ image: CGImage) {
        PhotoLibrarySaver.add(image)
    }
}

private extension JSONDecoder {
    static let handoff: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
