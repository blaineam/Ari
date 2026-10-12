//
//  PhotoEditingViewController.swift
//  AriPhotoEditor
//
//  Ari's studio, inside Photos.
//
//  Photos already knows which picture you mean and where to put the result, so
//  asking someone to export it, find it in Ari, edit it and import it back is
//  four steps of clerical work around one edit. A content-editing extension
//  removes all four: the frame arrives, the studio opens on it, and what comes
//  back becomes a new version of that asset with the original kept underneath.
//
//  It hosts the same PhotoCanvas the app does, not a reimplementation of it —
//  the studio was cut loose from the app for exactly this (see
//  PhotoGenerativeInfill). What it does NOT host is the generative edit, which
//  needs credentials and four providers' request building; that stays in Ari,
//  and the studio simply doesn't show the tool here.
//
//  Video arrives through the same extension point. The clean-up operations —
//  de-interlace, de-grain, denoise, deblur, restore faces, colorize,
//  interpolate — are the same ones the Film Studio runs, driven by the same
//  VideoPipeline.
//

import Photos
import PhotosUI
import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
import os

#if ARI_UNIT_TESTS
// Only true when this file is compiled into the unit-test bundle (the extension
// target has no Ari module and compiles the shared sources directly).
@preconcurrency @testable import Ari
#endif

#if os(macOS)
import AppKit
typealias EditorViewController = NSViewController
typealias EditorImage = NSImage
#else
import UIKit
typealias EditorViewController = UIViewController
typealias EditorImage = UIImage
#endif

private let logger = Logger(subsystem: "com.blaineam.Ari.AriPhotoEditor", category: "PhotoEditor")

/// A step log the extension leaves where it can be read back from the device.
///
/// An extension that hangs produces no crash report and no jetsam entry — the
/// host just spins — so without this there is no way to tell which step it
/// stopped at. Written to the shared container's Library folder because that
/// is what `devicectl device copy from --domain-type appGroupDataContainer`
/// can reach.
enum ExtensionDiagnostics {
    private static let url: URL? = FileManager.default
        .containerURL(forSecurityApplicationGroupIdentifier: "group.com.blaineam.Mi-Speaks")?
        .appendingPathComponent("Library/photo-editor-diagnostics.log")

    static func note(_ message: String) {
        logger.info("\(message, privacy: .public)")
        guard let url else { return }
        let line = "\(ISO8601DateFormatter().string(from: Date())) [\(Thread.isMainThread ? "main" : "bg")] \(message)\n"
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }
}

/// Stamped into the asset so a second edit can reopen where the first stopped.
///
/// Photos hands this back as an opaque blob and asks whether we can handle it.
/// Saying yes to our own and no to everyone else's is the whole contract: a
/// picture already edited by another app arrives flattened, which is correct —
/// we cannot reverse an adjustment we do not understand.
enum AriAdjustment {
    static let formatIdentifier = "com.blaineam.Ari.photostudio"
    static let formatVersion = "1"
}

final class PhotoEditingViewController: EditorViewController, PHContentEditingController {

    private var input: PHContentEditingInput?

    /// The edited frame, once there is one. Nil means nothing was changed, and
    /// finishing then hands Photos back the input untouched rather than
    /// re-encoding the original for no reason.
    private var editedImage: CGImage?
    #if !os(macOS)
    private var memoryPressure: DispatchSourceMemoryPressure?
    #endif
    /// The processed movie, for a video edit.
    private var editedVideo: URL?

    // MARK: PHContentEditingController

    func canHandle(_ adjustmentData: PHAdjustmentData) -> Bool {
        adjustmentData.formatIdentifier == AriAdjustment.formatIdentifier
    }

    #if !os(macOS)
    override func viewDidLoad() {
        super.viewDidLoad()
        ExtensionDiagnostics.note("viewDidLoad")
        PhotoCanvas.checkpoint = { ExtensionDiagnostics.note($0) }
        PhotoCanvas.memoryConstrained = true
        // If the system is about to reclaim the extension for memory, it
        // says so first; logging that is the difference between knowing why
        // the extension vanished and guessing.
        let pressure = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical], queue: .global(qos: .utility))
        pressure.setEventHandler { [weak pressure] in
            let event = pressure?.data ?? []
            ExtensionDiagnostics.note("memory pressure: \(event.contains(.critical) ? "critical" : "warning") — \(os_proc_available_memory() / 1_048_576) MB available")
        }
        pressure.activate()
        memoryPressure = pressure
    }
    #endif

    func startContentEditing(with contentEditingInput: PHContentEditingInput,
                             placeholderImage: EditorImage) {
        ExtensionDiagnostics.note("startContentEditing type=\(contentEditingInput.mediaType.rawValue) uti=\(contentEditingInput.uniformTypeIdentifier ?? "-")")
        input = contentEditingInput

        if contentEditingInput.mediaType == .video {
            presentVideoEditor(contentEditingInput)
        } else {
            presentPhotoEditor(contentEditingInput, placeholder: placeholderImage)
        }
    }

    func finishContentEditing(completionHandler: @escaping (PHContentEditingOutput?) -> Void) {
        ExtensionDiagnostics.note("finish: image \(editedImage.map { "\($0.width)x\($0.height)" } ?? "none") video \(editedVideo != nil) input \(input != nil)")
        guard let input else { return completionHandler(nil) }

        // Off the main thread: this encodes a full-resolution frame, and Photos
        // is holding its own UI still until we answer.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return completionHandler(nil) }
            let output = PHContentEditingOutput(contentEditingInput: input)
            output.adjustmentData = PHAdjustmentData(
                formatIdentifier: AriAdjustment.formatIdentifier,
                formatVersion: AriAdjustment.formatVersion,
                // The recipe is not reconstructible — the studio's history is a
                // stack of rendered bitmaps, not parameters — so this records
                // that Ari made the edit and nothing more. Claiming otherwise
                // would promise a re-edit we cannot honour.
                data: Data(#"{"editor":"Ari Photo Studio"}"#.utf8)
            )

            do {
                if let video = self.editedVideo {
                    try? FileManager.default.removeItem(at: output.renderedContentURL)
                    try FileManager.default.copyItem(at: video, to: output.renderedContentURL)
                } else if let image = self.editedImage {
                    // In the format Photos asks for, at the address for that
                    // format. The default address expects whatever Photos
                    // chose — HEIC for a HEIC original — and a JPEG written
                    // there is refused with "Unable to Save Changes".
                    let type = output.defaultRenderedContentType ?? .jpeg
                    let destination = try output.renderedContentURL(for: type)
                    ExtensionDiagnostics.note("finish: writing \(type.identifier) to \(destination.lastPathComponent)")
                    try Self.write(image, as: type, to: destination,
                                   matching: input.fullSizeImageURL)
                    let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
                    ExtensionDiagnostics.note("finish: wrote \(size) bytes")
                } else {
                    // Nothing changed.
                    return completionHandler(nil)
                }
                completionHandler(output)
            } catch {
                logger.error("Couldn't write the edit back: \(error.localizedDescription)")
                ExtensionDiagnostics.note("finish: failed \(error)")
                completionHandler(nil)
            }
        }
    }

    var shouldShowCancelConfirmation: Bool {
        editedImage != nil || editedVideo != nil
    }

    func cancelContentEditing() {
        editedImage = nil
        editedVideo = nil
    }

    // MARK: Presenting

    private func presentPhotoEditor(_ input: PHContentEditingInput, placeholder: EditorImage) {
        // Something on screen straight away. The full-size decode used to
        // happen on the main thread inside this call, and for a 48-megapixel
        // photograph that is a long time for Photos to sit waiting on a view
        // that has not appeared.
        embed(AnyView(EditorLoading()))
        ExtensionDiagnostics.note("embedded loading view")

        guard let url = input.fullSizeImageURL else {
            ExtensionDiagnostics.note("no fullSizeImageURL")
            embed(AnyView(EditorUnavailable(reason: "That picture couldn't be opened for editing.")))
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            ExtensionDiagnostics.note("decoding \(url.lastPathComponent)")
            let options: [CFString: Any] = [
                kCGImageSourceShouldCacheImmediately: true,
                // Orientation applied here; a raw decode opens portraits on
                // their side.
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: Self.maxPixelSize(of: url)
            ]
            // Decoded, then moved into a file mapping, so the photograph is not
            // held against the extension's memory limit for the whole session.
            let image = CGImageSourceCreateWithURL(url as CFURL, nil)
                .flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options as CFDictionary) }
                .map { MappedBitmap.moving($0) }
            ExtensionDiagnostics.note("decoded: \(image.map { "\($0.width)x\($0.height)" } ?? "FAILED")")

            DispatchQueue.main.async {
                guard let self else { return }
                guard let image else {
                    self.embed(AnyView(EditorUnavailable(reason: "That picture couldn't be opened for editing.")))
                    return
                }
                self.embed(AnyView(
                    // Photos' checkmark is the save, so the extension keeps
                    // whatever the studio is showing, step by step.
                    PhotoStudioView(image: image, onEdit: { [weak self] edited in
                        self?.editedImage = edited
                    })
                ))
                ExtensionDiagnostics.note("embedded studio")
            }
        }
    }

    /// The image's own longest side, so the decode keeps full resolution.
    static func maxPixelSize(of url: URL) -> Int {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return 8192 }
        return max(width, height)
    }

    private func presentVideoEditor(_ input: PHContentEditingInput) {
        guard let asset = input.audiovisualAsset as? AVURLAsset else {
            embed(AnyView(EditorUnavailable(
                reason: "That video couldn't be opened for editing."
            )))
            return
        }
        embed(AnyView(
            VideoPipelineSheet(source: asset.url) { [weak self] finished in
                self?.editedVideo = finished
            }
        ))
    }

    private func embed(_ view: AnyView) {
        #if os(macOS)
        let host = NSHostingController(rootView: view)
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        self.view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: self.view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: self.view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: self.view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: self.view.bottomAnchor)
        ])
        #else
        for child in children {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        let host = UIHostingController(rootView: view)
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        self.view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: self.view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: self.view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: self.view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: self.view.bottomAnchor)
        ])
        host.didMove(toParent: self)
        #endif
    }

    #if os(macOS)
    override func loadView() {
        view = NSView()
    }
    #endif

    // MARK: Writing back

    /// Photos wants a rendered file at `renderedContentURL`.
    ///
    /// The metadata is carried over from the original rather than written
    /// fresh: the capture date, the lens, the location and the orientation all
    /// belong to the photograph, and an edit is not the moment to lose them.
    /// The same pixels, declared opaque.
    ///
    /// The studio's bitmaps are RGBA with alpha always full. JPEG drops the
    /// channel, but HEIC keeps it as an auxiliary image, and a photograph
    /// with an alpha plane is not what Photos expects back. Re-declaring the
    /// layout over the same data costs nothing; redrawing a 48-megapixel
    /// frame to drop the channel would cost 195 MB.
    static func opaque(_ image: CGImage) -> CGImage {
        guard image.bitsPerComponent == 8, image.bitsPerPixel == 32,
              image.alphaInfo == .premultipliedLast || image.alphaInfo == .last,
              let provider = image.dataProvider,
              let space = image.colorSpace,
              let copy = CGImage(width: image.width, height: image.height,
                                 bitsPerComponent: 8, bitsPerPixel: 32,
                                 bytesPerRow: image.bytesPerRow, space: space,
                                 bitmapInfo: CGBitmapInfo(rawValue:
                                    (image.bitmapInfo.rawValue & ~CGBitmapInfo.alphaInfoMask.rawValue)
                                    | CGImageAlphaInfo.noneSkipLast.rawValue),
                                 provider: provider, decode: nil,
                                 shouldInterpolate: true, intent: .defaultIntent)
        else { return image }
        return copy
    }

    static func write(_ image: CGImage, as type: UTType, to destination: URL,
                              matching original: URL?) throws {
        var metadata: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.95]
        if let original,
           let source = CGImageSourceCreateWithURL(original as CFURL, nil),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            for (key, value) in properties where key != kCGImagePropertyPixelWidth
                && key != kCGImagePropertyPixelHeight
                && key != kCGImagePropertyOrientation {
                metadata[key] = value
            }
            // The pixels were decoded upright. Carrying the original's
            // orientation tag would turn a portrait on its side a second time.
            if var tiff = metadata[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                tiff[kCGImagePropertyTIFFOrientation] = 1
                metadata[kCGImagePropertyTIFFDictionary] = tiff
            }
            metadata[kCGImagePropertyOrientation] = 1
        }
        guard let out = CGImageDestinationCreateWithURL(
            destination as CFURL, type.identifier as CFString, 1, nil
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(out, Self.opaque(image), metadata as CFDictionary)
        guard CGImageDestinationFinalize(out) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

private struct EditorLoading: View {
    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("Opening in Ari…")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Shown when the frame could not be opened at all, so the panel says something
/// rather than being blank.
private struct EditorUnavailable: View {
    let reason: String
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(reason)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
