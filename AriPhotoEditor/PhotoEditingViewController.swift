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

/// Stamped into the asset so a second edit can reopen where the first stopped.
///
/// Photos hands this back as an opaque blob and asks whether we can handle it.
/// Saying yes to our own and no to everyone else's is the whole contract: a
/// picture already edited by another app arrives flattened, which is correct —
/// we cannot reverse an adjustment we do not understand.
private enum AriAdjustment {
    static let formatIdentifier = "com.blaineam.Ari.photostudio"
    static let formatVersion = "1"
}

final class PhotoEditingViewController: EditorViewController, PHContentEditingController {

    private var input: PHContentEditingInput?

    /// The edited frame, once there is one. Nil means nothing was changed, and
    /// finishing then hands Photos back the input untouched rather than
    /// re-encoding the original for no reason.
    private var editedImage: CGImage?
    /// The processed movie, for a video edit.
    private var editedVideo: URL?

    // MARK: PHContentEditingController

    func canHandle(_ adjustmentData: PHAdjustmentData) -> Bool {
        adjustmentData.formatIdentifier == AriAdjustment.formatIdentifier
    }

    func startContentEditing(with contentEditingInput: PHContentEditingInput,
                             placeholderImage: EditorImage) {
        input = contentEditingInput

        if contentEditingInput.mediaType == .video {
            presentVideoEditor(contentEditingInput)
        } else {
            presentPhotoEditor(contentEditingInput, placeholder: placeholderImage)
        }
    }

    func finishContentEditing(completionHandler: @escaping (PHContentEditingOutput?) -> Void) {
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
                data: Data()
            )

            do {
                if let video = self.editedVideo {
                    try? FileManager.default.removeItem(at: output.renderedContentURL)
                    try FileManager.default.copyItem(at: video, to: output.renderedContentURL)
                } else if let image = self.editedImage {
                    try Self.writeJPEG(image, to: output.renderedContentURL,
                                       matching: input.fullSizeImageURL)
                } else {
                    // Nothing changed.
                    return completionHandler(nil)
                }
                completionHandler(output)
            } catch {
                logger.error("Couldn't write the edit back: \(error.localizedDescription)")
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
        guard let url = input.fullSizeImageURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            logger.error("Photos handed over a picture that couldn't be read")
            embed(AnyView(EditorUnavailable(
                reason: "That picture couldn't be opened for editing."
            )))
            return
        }

        embed(AnyView(
            PhotoStudioView(image: image) { [weak self] edited in
                self?.editedImage = edited
            }
        ))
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
    private static func writeJPEG(_ image: CGImage, to destination: URL,
                                  matching original: URL?) throws {
        var metadata: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.95]
        if let original,
           let source = CGImageSourceCreateWithURL(original as CFURL, nil),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            for (key, value) in properties where key != kCGImagePropertyPixelWidth
                && key != kCGImagePropertyPixelHeight {
                metadata[key] = value
            }
        }
        guard let out = CGImageDestinationCreateWithURL(
            destination as CFURL, UTType.jpeg.identifier as CFString, 1, nil
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(out, image, metadata as CFDictionary)
        guard CGImageDestinationFinalize(out) else {
            throw CocoaError(.fileWriteUnknown)
        }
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
