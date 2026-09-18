//
//  LiveCameraView.swift
//  Ari
//
//  Point the camera at something and ask about it.
//
//  The questions go through the ordinary chat path — the same providers, the
//  same conversation, the same history. A second route to the models would be a
//  second place for provider behaviour to drift, and this view has no business
//  knowing which model is selected or how to reach it. It hands over a frame
//  and a question; everything else is already built.
//
//  The layout is a viewfinder, not a form: the frame fills the surface and
//  everything else floats over it. On macOS that surface is a window of its own
//  (see `LiveLookScene`), so the camera can sit beside the conversation rather
//  than on top of it.
//

import SwiftUI
import AVFoundation
import ImageIO
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct LiveCameraView: View {

    /// The app's one speech manager, passed in rather than made here: a second
    /// instance would be a second thing holding the microphone.
    @ObservedObject var voice: VoiceManager

    @Environment(\.dismiss) private var dismiss
    @StateObject private var camera = LiveCameraSession()
    @ObservedObject private var look = LiveLookCoordinator.shared

    @AppStorage("LiveCamera_Continuous") private var continuous = false
    @AppStorage("LiveCamera_Question") private var standingQuestion = String(localized: "What am I looking at?")

    // MARK: Turn taking
    //
    // Three rules, and every one of them exists because breaking it produced a
    // loop:
    //
    //  1. A spoken question is submitted when the speaker *stops*, never while
    //     they are still talking. Partial recognition results arrive a dozen
    //     times a sentence; submitting on each one submits a dozen fragments.
    //  2. Nothing is submitted while an answer is in flight. A question that
    //     arrives mid-answer waits its turn rather than being dropped or piled
    //     on top.
    //  3. An answer coming back is not, by itself, permission to ask again.
    //     Something new has to have been said first — or "keep looking" has to
    //     be on, which is the explicit opt-in to exactly that behaviour.

    /// A finished utterance waiting for the model to stop talking.
    @State private var pending: VoiceManager.Utterance?
    /// The last utterance acted on, so the same turn is never taken twice.
    @State private var handled: UUID?
    /// The question currently being answered, shown above the caption so the
    /// answer has something to be an answer *to*.
    @State private var askedQuestion: String?

    var body: some View {
        ZStack {
            viewfinder
            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                bottomStack
            }
        }
        .background(Color.black)
        #if os(macOS)
        // A window's minimum. On a phone this forced the view wider than the
        // screen and pushed the captions and controls past both edges.
        .frame(minWidth: 520, minHeight: 560)
        #endif
        .task {
            look.isPresented = true
            if AriScreenshotMode.isActive {
                // App Store screenshots: a still in place of the camera, and a
                // question already answered. No camera, no microphone.
                // The standing question is stored, so a capture run in one
                // language would otherwise show what the previous language
                // left behind.
                standingQuestion = String(localized: "What am I looking at?")
                askedQuestion = String(localized: "What kind of rock is this?")
                look.latestAnswer = String(localized: "Most likely weathered sandstone. The rounded, layered shape comes from waves wearing away the softer bands, and at low tide rocks like this often hold tide pools with anemones and small crabs.")
                return
            }
            await camera.start()
        }
        .onDisappear {
            camera.stop()
            look.isPresented = false
            if voice.conversationMode { voice.stopConversationMode() }
        }
        // Rule 1: a *finished* utterance, not a transcript that keeps changing.
        .onChange(of: voice.completedUtterance) { _, utterance in
            guard let utterance, utterance.id != handled else { return }
            handled = utterance.id
            let text = utterance.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            pending = utterance
            flush()
        }
        // Rules 2 and 3: the answer landing releases a held question, and only
        // re-asks on its own when the user has asked for that.
        .onChange(of: look.isAnswering) { _, answering in
            guard !answering else { return }
            if pending != nil {
                flush()
            } else if continuous, !voice.conversationMode {
                ask(standingQuestion)
            }
        }
    }

    // MARK: Viewfinder

    private var viewfinder: some View {
        ZStack {
            if AriScreenshotMode.isActive, let still = Self.screenshotStill {
                // In an overlay, so filling the screen cannot widen the view
                // and push the controls off it.
                Color.black
                    .overlay {
                        Image(decorative: still, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    }
                    .clipped()
                    .ignoresSafeArea()
            }
            CameraPreview(session: camera.session)
                .opacity(camera.hasFrame ? 1 : 0)
                .animation(.easeOut(duration: 0.35), value: camera.hasFrame)

            if !camera.hasFrame && !AriScreenshotMode.isActive { placeholder }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// On an iPad the pill sits inside the strip the capture rig checks for a
    /// clean status bar, and its text reads as a leak there.
    private static var hidesStatusForScreenshots: Bool {
        #if os(iOS)
        AriScreenshotMode.isActive && UIDevice.current.userInterfaceIdiom == .pad
        #else
        false
        #endif
    }

    private static let screenshotStill: CGImage? = {
        guard let url = Bundle.main.url(forResource: "showcase-beach_rock", withExtension: "jpg"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }()

    private var placeholder: some View {
        VStack(spacing: 10) {
            switch camera.availability {
            case .denied:
                Image(systemName: "video.slash.fill").font(.system(size: 40, weight: .light))
                Text("Ari doesn't have permission to use the camera.")
                    .font(.headline)
                #if os(macOS)
                Text("Grant it in System Settings › Privacy & Security › Camera.")
                    .font(.callout)
                #else
                Text("Grant it in Settings › Privacy & Security › Camera.")
                    .font(.callout)
                #endif
            case .unavailable(let reason):
                Image(systemName: "video.slash.fill").font(.system(size: 40, weight: .light))
                Text(reason).font(.headline)
            default:
                ProgressView().controlSize(.large)
                Text("Starting the camera…").font(.callout)
            }
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(.white.opacity(0.65))
        .padding(32)
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack(spacing: 10) {
            if !Self.hidesStatusForScreenshots { statusPill }
            Spacer(minLength: 0)
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 30, height: 30)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .glassEffect(.regular, in: .circle)
            .help("Close")
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
    }

    private var statusPill: some View {
        HStack(spacing: 7) {
            if look.isAnswering {
                ProgressView().controlSize(.small).tint(.white)
                Text("Looking…")
            } else if voice.conversationMode {
                Image(systemName: voice.isListening ? "waveform" : "waveform.slash")
                    .symbolEffect(.variableColor.iterative, isActive: voice.isListening)
                Text(voice.isListening ? "Listening" : "Your turn in a moment")
            } else if continuous {
                Image(systemName: "eye")
                Text("Keeping watch")
            } else if camera.hasFrame || AriScreenshotMode.isActive {
                Image(systemName: "camera.viewfinder")
                Text("Ready")
            } else {
                // Never an empty capsule while the camera starts.
                ProgressView().controlSize(.small).tint(.white)
                Text("Starting camera…")
            }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .glassEffect(.regular, in: .capsule)
        .animation(.easeInOut(duration: 0.2), value: look.isAnswering)
        .animation(.easeInOut(duration: 0.2), value: voice.isListening)
    }

    // MARK: Bottom

    private var bottomStack: some View {
        VStack(spacing: 12) {
            if voice.conversationMode, voice.isListening, !voice.transcribedText.isEmpty {
                heardSoFar
            }
            caption
            controls
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }

    /// What the microphone has picked up so far. Shown while it is still being
    /// spoken so the user can see they are being heard — and deliberately not
    /// treated as a question until they stop.
    private var heardSoFar: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform")
                .symbolEffect(.variableColor.iterative)
            Text(voice.transcribedText)
                .lineLimit(2)
        }
        .font(.callout)
        .foregroundStyle(.white.opacity(0.8))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .rect(cornerRadius: 14))
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var caption: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let askedQuestion {
                Text(askedQuestion)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
            }
            ScrollView {
                Text(look.latestAnswer ?? String(localized: "Ask about whatever is in front of the camera."))
                    .font(.system(size: 15))
                    .foregroundStyle(look.latestAnswer == nil ? .white.opacity(0.5) : .white)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 132)
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .animation(.easeInOut(duration: 0.25), value: look.latestAnswer)
    }

    private var controls: some View {
        HStack(spacing: 10) {
            TextField("Ask about what you see", text: $standingQuestion)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: .capsule)
                .onSubmit { ask(standingQuestion) }

            pill("eye", label: "Keep looking", on: continuous) {
                continuous.toggle()
                if continuous {
                    // "Keep looking" and a spoken conversation are two different
                    // ways of deciding when to ask; running both means each one
                    // interrupting the other's turn.
                    if voice.conversationMode { voice.stopConversationMode() }
                    if !look.isAnswering { ask(standingQuestion) }
                }
            }
            .help("Asks again each time an answer comes back, rather than on a timer.")

            pill("mic.fill", label: "Talk to it", on: voice.conversationMode) {
                if voice.conversationMode {
                    voice.stopConversationMode()
                } else {
                    continuous = false
                    voice.requestPermissionsIfNeeded()
                    voice.startConversationMode()
                }
            }
            .help("Speak a question instead of typing it. Ari answers, then listens again.")

            Button {
                ask(standingQuestion)
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 38, height: 38)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(canAsk ? .white : .white.opacity(0.35))
            .glassEffect(.regular, in: .circle)
            .disabled(!canAsk)
            .help("Ask now")
        }
    }

    private func pill(
        _ symbol: String,
        label: LocalizedStringKey,
        on: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 12, weight: .semibold))
                Text(label).font(.system(size: 13, weight: .medium))
            }
            .padding(.horizontal, 13)
            .frame(height: 38)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(on ? Color.black : Color.white)
        .background {
            if on { Capsule().fill(.white) }
        }
        .glassEffect(on ? .clear : .regular, in: .capsule)
        .animation(.easeInOut(duration: 0.15), value: on)
    }

    // MARK: Asking

    private var canAsk: Bool {
        camera.hasFrame
            && !look.isAnswering
            && !standingQuestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Releases a held question once the model has stopped answering.
    private func flush() {
        guard !look.isAnswering, let utterance = pending else { return }
        pending = nil
        ask(utterance.text)
    }

    private func ask(_ question: String) {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !look.isAnswering, let frame = camera.currentFrame() else { return }
        askedQuestion = trimmed
        look.ask(frame: frame, question: trimmed)
    }
}

// MARK: - Preview layer

/// The camera's own preview layer, which is the only way to show frames at
/// capture rate — rendering each one through SwiftUI would spend more time in
/// layout than in the camera.
private struct CameraPreview {
    let session: AVCaptureSession
}

#if os(macOS)
extension CameraPreview: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        view.layer = layer
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view.layer as? AVCaptureVideoPreviewLayer)?.session = session
    }
}
#else
extension CameraPreview: UIViewRepresentable {
    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        view.previewLayer.session = session
    }
}
#endif
