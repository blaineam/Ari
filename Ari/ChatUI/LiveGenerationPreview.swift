//
//  LiveGenerationPreview.swift
//  Ari
//
//  The in-flight Draw Things preview, isolated so sampling progress redraws
//  ONLY the preview.
//
//  MessageView used to observe both progress stores directly. SwiftUI
//  invalidates a view whenever an observed object publishes, so a progress
//  event — one every sampling step, for one conversation — re-rendered EVERY
//  message in the list, and the MediaStream gallery hosted alongside them. The
//  gallery reloaded and lost its place continuously while an image generated.
//
//  Only this leaf observes now. A generation redraws a 320pt preview; nothing
//  else in the conversation is touched.
//

import SwiftUI

struct LiveGenerationPreview: View {
    /// The conversation whose generation this bubble is showing, or nil when
    /// this message is not the live one.
    let conversationID: UUID?

    @ObservedObject private var localProgress = DrawThingsProgressStore.shared
    @ObservedObject private var remoteProgress = ImageProgressSync.shared

    /// Prefer the locally-sampled latent; fall back to whatever the executing
    /// device last pushed. A remote run shouldn't look different from a local
    /// one just because the pixels arrived over the network.
    private var previewData: Data? {
        guard let conversationID else { return nil }
        if let local = localProgress.progress(for: conversationID)?.previewPNG {
            return local
        }
        return remoteProgress.remote[conversationID]?.previewJPEG
    }

    /// Status line, from whichever side is actually generating.
    ///
    /// This used to be written into the assistant message on every sampling
    /// step, which republished the whole conversation. It is rendered here
    /// instead, so a step costs one small view update.
    private var statusLine: String? {
        guard let conversationID else { return nil }
        if let local = localProgress.progress(for: conversationID) {
            return "Generating image with Draw Things… \(local.statusText)"
        }
        return remoteLine
    }

    private var remoteLine: String? {
        guard let conversationID,
              localProgress.progress(for: conversationID) == nil,
              let payload = remoteProgress.remote[conversationID] else {
            return nil
        }
        var text = DrawThingsStage(rawValue: payload.stage)?.label ?? payload.stage.capitalized
        if payload.totalSteps > 0, payload.step > 0 {
            text += " \(min(payload.step, payload.totalSteps))/\(payload.totalSteps)"
        }
        if let eta = payload.estimatedTimeRemaining, eta > 0.5 {
            text += " · \(DrawThingsProgress.format(eta)) left"
        }
        return text
    }

    var body: some View {
        if let previewData, let preview = PlatformImage(data: previewData) {
            #if os(macOS)
            Image(nsImage: preview)
                .resizable()
                .interpolation(.medium)
                .scaledToFit()
                .frame(maxWidth: 320, maxHeight: 320)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                )
                .transition(.opacity)
            #else
            Image(uiImage: preview)
                .resizable()
                .interpolation(.medium)
                .scaledToFit()
                .frame(maxWidth: 320, maxHeight: 320)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                )
                .transition(.opacity)
            #endif

            if let statusLine {
                Text(statusLine)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }
        }
    }
}
