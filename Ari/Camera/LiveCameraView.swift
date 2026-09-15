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

import SwiftUI
import AVFoundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct LiveCameraView: View {

    /// The most recent thing the model said, shown as the caption.
    let latestAnswer: String?
    /// True while an answer is in flight, which is also what paces the loop.
    let isAnswering: Bool
    /// Hands a frame and a question to whatever is already wired up.
    var onAsk: (CGImage, String) -> Void
    /// The app's one speech manager, passed in rather than made here: a second
    /// instance would be a second thing holding the microphone.
    @ObservedObject var voice: VoiceManager

    @Environment(\.dismiss) private var dismiss
    @StateObject private var camera = LiveCameraSession()

    @AppStorage("LiveCamera_Continuous") private var continuous = false
    @AppStorage("LiveCamera_Question") private var standingQuestion = "What am I looking at?"

    @State private var spokenQuestion = ""

    var body: some View {
        VStack(spacing: 0) {
            preview
            caption
            controls
        }
        .frame(minWidth: 480, minHeight: 520)
        .task { await camera.start() }
        .onDisappear {
            camera.stop()
            if voice.conversationMode { voice.stopConversationMode() }
        }
        // The loop is paced by the answers, not by a timer: the next question
        // is asked when the last one has been answered, so a slow model looks
        // rarely and a fast one looks often without either falling behind.
        .onChange(of: isAnswering) { _, answering in
            guard !answering, continuous else { return }
            ask(standingQuestion)
        }
        .onChange(of: voice.transcribedText) { _, text in
            let spoken = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard voice.conversationMode, !spoken.isEmpty, spoken != spokenQuestion else { return }
            spokenQuestion = spoken
            ask(spoken)
        }
    }

    // MARK: Pieces

    private var preview: some View {
        ZStack {
            CameraPreview(session: camera.session)
                .aspectRatio(4 / 3, contentMode: .fit)
                .background(Color.black)

            if !camera.hasFrame {
                VStack(spacing: 8) {
                    if case .denied = camera.availability {
                        Image(systemName: "video.slash").font(.largeTitle)
                        Text("Ari doesn't have permission to use the camera.")
                        Text("Grant it in System Settings › Privacy & Security › Camera.")
                            .font(.caption)
                    } else if case .unavailable(let reason) = camera.availability {
                        Image(systemName: "video.slash").font(.largeTitle)
                        Text(reason)
                    } else {
                        ProgressView()
                        Text("Starting the camera…").font(.caption)
                    }
                }
                .foregroundColor(.secondary)
                .padding()
            }
        }
    }

    private var caption: some View {
        ScrollView {
            HStack(alignment: .top, spacing: 8) {
                if isAnswering {
                    ProgressView().controlSize(.small)
                }
                Text(latestAnswer ?? "Ask about whatever is in front of the camera.")
                    .font(.callout)
                    .foregroundColor(latestAnswer == nil ? .secondary : .primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
        }
        .frame(height: 120)
    }

    private var controls: some View {
        VStack(spacing: 10) {
            HStack {
                TextField("What should Ari look for?", text: $standingQuestion)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { ask(standingQuestion) }
                Button("Ask") { ask(standingQuestion) }
                    .disabled(!camera.hasFrame || isAnswering)
            }

            HStack {
                Toggle("Keep looking", isOn: $continuous)
                    .help("Asks again each time an answer comes back, rather than on a timer.")
                    .onChange(of: continuous) { _, on in
                        if on, !isAnswering { ask(standingQuestion) }
                    }

                Spacer()

                Toggle("Talk to it", isOn: Binding(
                    get: { voice.conversationMode },
                    set: { on in
                        if on { voice.startConversationMode() } else { voice.stopConversationMode() }
                    }
                ))
                .help("Speak a question instead of typing it.")

                Button("Done") { dismiss() }
            }

            if voice.conversationMode, voice.isListening {
                HStack(spacing: 6) {
                    Image(systemName: "waveform")
                    Text(voice.transcribedText.isEmpty ? "Listening…" : voice.transcribedText)
                        .lineLimit(1)
                }
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
    }

    private func ask(_ question: String) {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isAnswering, let frame = camera.currentFrame() else { return }
        onAsk(frame, trimmed)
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
        layer.videoGravity = .resizeAspect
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
        view.previewLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        view.previewLayer.session = session
    }
}
#endif
