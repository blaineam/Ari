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

    /// The shortest gap that still counts as a stopped run.
    ///
    /// The executing device publishes every 3 seconds and a 1024² sampling step
    /// takes around 2, so a still image that has said nothing for this long
    /// belongs to a run that stopped — exactly the "ghost" frame of an
    /// interrupted generation that kept appearing over the real one.
    private static let minimumStaleAfter: TimeInterval = 30

    /// No run is declared live past this, however slow its steps look.
    private static let maximumStaleAfter: TimeInterval = 20 * 60

    /// How long this particular run may go quiet before it reads as stopped.
    ///
    /// A video step is not two seconds — an 81-frame clip can spend minutes
    /// between signposts — so a flat 30 seconds marked every video generation
    /// dead the moment it started, and the preview and its status line vanished
    /// for the rest of the run. Three steps' worth of silence is the same
    /// judgement scaled to whatever this run is actually doing.
    private static func staleAfter(stepDuration: TimeInterval?) -> TimeInterval {
        guard let stepDuration, stepDuration > 0 else { return minimumStaleAfter }
        return min(maximumStaleAfter, max(minimumStaleAfter, stepDuration * 3))
    }

    /// Local progress, if it is recent enough to be a live run.
    private var freshLocal: (progress: DrawThingsProgress, at: Date)? {
        guard let conversationID,
              let progress = localProgress.progress(for: conversationID),
              let at = localProgress.lastUpdate(for: conversationID),
              Date().timeIntervalSince(at) < Self.staleAfter(stepDuration: progress.stepDuration)
        else { return nil }
        return (progress, at)
    }

    /// Remote progress, if it is recent enough to be a live run.
    private var freshRemote: (payload: ImageProgressPayload, at: Date)? {
        guard let conversationID,
              let payload = remoteProgress.remote[conversationID],
              Date().timeIntervalSince(payload.updatedAt)
                < Self.staleAfter(stepDuration: payload.impliedStepDuration)
        else { return nil }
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

    /// The decoded latent frame, when the server has sent one this run.
    private var previewImage: PlatformImage? {
        guard let previewData else { return nil }
        return PlatformImage(data: previewData)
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
            return Self.localLine(local)
        }
        return remoteLine
    }

    private static func localLine(_ progress: DrawThingsProgress) -> String {
        if progress.isOnDevice { return onDeviceLine(progress) }
        let subject = progress.isVideo ? "video" : "image"
        return "Generating \(subject) with Draw Things… \(progress.statusText)"
    }

    /// "Step 12 of 25 · about 30 s left", or the decode at the end.
    static func onDeviceLine(_ progress: DrawThingsProgress) -> String {
        var text: String
        if progress.stage == .decoding {
            text = String(localized: "Finishing the picture…")
        } else if progress.totalSteps > 0, progress.step > 0 {
            text = String(localized: "Step \(min(progress.step, progress.totalSteps)) of \(progress.totalSteps)")
        } else {
            text = String(localized: "Making a picture on this device…")
        }
        if let eta = progress.estimatedTimeRemaining, eta >= 1 {
            text += " · " + String(localized: "about \(DrawThingsProgress.format(eta)) left")
        }
        return text
    }

    /// The fraction for the bar, from whichever side is generating.
    private var fraction: Double? {
        if preferLocal, let local = freshLocal?.progress, local.totalSteps > 0 {
            return min(1, Double(local.step) / Double(local.totalSteps))
        }
        if let payload = freshRemote?.payload, payload.totalSteps > 0 {
            return min(1, Double(payload.step) / Double(payload.totalSteps))
        }
        return nil
    }

    /// Only an on-device run here can be stopped from this row; the chat's
    /// own stop button works for everything.
    private var canCancelHere: Bool {
        preferLocal && freshLocal?.progress.isOnDevice == true
    }

    @State private var lastAnnouncedQuarter = -1

    private var remoteLine: String? {
        guard let payload = freshRemote?.payload else {
            guard let local = freshLocal?.progress else { return nil }
            return Self.localLine(local)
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
        // The status line used to be nested inside the preview image, so a
        // generation with no latent preview yet — or one whose model is still
        // loading, or a video, which can go minutes between frames — showed
        // nothing at all. The row stands on its own now and the picture joins
        // it when there is one.
        if statusLine != nil || previewImage != nil {
            VStack(alignment: .leading, spacing: 4) {
                if let preview = previewImage {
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
                        .accessibilityLabel(Text("Preview of the picture being made"))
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
                        .accessibilityLabel(Text("Preview of the picture being made"))
                    #endif
                }

                if let fraction {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                        .frame(maxWidth: 320)
                        .accessibilityHidden(true)
                }
                if let statusLine {
                    HStack(spacing: 6) {
                        if fraction == nil {
                            ProgressView()
                                .progressViewStyle(.circular)
                                .controlSize(.small)
                        }
                        Text(statusLine)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                            .accessibilityIdentifier("liveGenerationStatus")
                        if canCancelHere {
                            Button("Cancel") { LocalDiffusion.shared.cancelGeneration() }
                                .buttonStyle(.borderless)
                                .font(.caption2)
                                .accessibilityIdentifier("cancelOnDevicePicture")
                        }
                    }
                }
            }
            .onChange(of: fraction) { _, value in
                announce(value)
            }
            // Only when hanging off the user's bubble: claim the row and pin
            // to the assistant side. Left alone inside an assistant bubble this
            // would stretch the bubble to the full width of the chat.
            .modifier(AssistantSideAlignment(active: anchoredToUserMessage))
        }
    }
}

extension LiveGenerationPreview {
    /// VoiceOver hears the progress at each quarter, not every step.
    fileprivate func announce(_ fraction: Double?) {
        guard let fraction, let line = statusLine else { return }
        let quarter = Int(fraction * 4)
        guard quarter != lastAnnouncedQuarter, quarter > 0 else { return }
        lastAnnouncedQuarter = quarter
        AccessibilityNotification.Announcement(line).post()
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
