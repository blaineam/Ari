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

    /// True when the preview is hanging off the USER's message because there is
    /// no assistant bubble yet.
    ///
    /// On the device that dispatched the prompt, no assistant placeholder
    /// exists — only the user's message — so the preview attaches there. It
    /// still belongs to the assistant, though, and inheriting the user bubble's
    /// trailing alignment put an image the model is generating on the user's
    /// side of the conversation, reading as something the user had attached.
    /// In that case the preview claims the full width and hugs the leading
    /// edge, matching where the finished reply will land.
    var anchoredToUserMessage: Bool = false

    @ObservedObject private var localProgress = DrawThingsProgressStore.shared
    @ObservedObject private var remoteProgress = ImageProgressSync.shared

    /// A frame nobody has refreshed in this long is not a live generation.
    ///
    /// The executing device publishes every 3 seconds and a 1024² sampling step
    /// takes around 2, so anything this old belongs to a run that stopped —
    /// exactly the "ghost" frame of an interrupted generation that kept
    /// appearing over the real one.
    private static let staleAfter: TimeInterval = 30

    /// Local progress, if it is recent enough to be a live run.
    private var freshLocal: (progress: DrawThingsProgress, at: Date)? {
        guard let conversationID,
              let progress = localProgress.progress(for: conversationID),
              let at = localProgress.lastUpdate(for: conversationID),
              Date().timeIntervalSince(at) < Self.staleAfter else { return nil }
        return (progress, at)
    }

    /// Remote progress, if it is recent enough to be a live run.
    private var freshRemote: (payload: ImageProgressPayload, at: Date)? {
        guard let conversationID,
              let payload = remoteProgress.remote[conversationID],
              Date().timeIntervalSince(payload.updatedAt) < Self.staleAfter else { return nil }
        return (payload, payload.updatedAt)
    }

    /// True when the local run is the one to show.
    ///
    /// This used to prefer local unconditionally, so a leftover frame from a
    /// generation that was interrupted here outranked the live frames arriving
    /// from the device actually generating — the preview showed a ghost, or
    /// flipped between the two as the remote frames came and went. Whichever
    /// side reported most recently is the one generating.
    private var preferLocal: Bool {
        guard let local = freshLocal else { return false }
        guard let remote = freshRemote else { return true }
        return local.at >= remote.at
    }

    private var previewData: Data? {
        if preferLocal, let png = freshLocal?.progress.previewPNG { return png }
        if let jpeg = freshRemote?.payload.previewJPEG { return jpeg }
        // Only fall back to a local frame with no remote counterpart.
        return freshLocal?.progress.previewPNG
    }

    /// Status line, from whichever side is actually generating.
    ///
    /// This used to be written into the assistant message on every sampling
    /// step, which republished the whole conversation. It is rendered here
    /// instead, so a step costs one small view update.
    private var statusLine: String? {
        if preferLocal, let local = freshLocal?.progress {
            return "Generating image with Draw Things… \(local.statusText)"
        }
        return remoteLine
    }

    private var remoteLine: String? {
        guard let payload = freshRemote?.payload else {
            guard let local = freshLocal?.progress else { return nil }
            return "Generating image with Draw Things… \(local.statusText)"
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
            VStack(alignment: .leading, spacing: 4) {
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
            // Only when hanging off the user's bubble: claim the row and pin
            // to the assistant side. Left alone inside an assistant bubble this
            // would stretch the bubble to the full width of the chat.
            .modifier(AssistantSideAlignment(active: anchoredToUserMessage))
        }
    }
}

/// Pins a view to the leading edge of the full conversation width.
private struct AssistantSideAlignment: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        if active {
            content.frame(maxWidth: .infinity, alignment: .leading)
        } else {
            content
        }
    }
}
