//
//  LiveLookCoordinator.swift
//  Ari
//
//  The seam between the camera and the chat.
//
//  On macOS the camera lives in its own window, which is a different scene from
//  the one holding the conversation — so the two can no longer be wired by
//  passing values down a view tree. This is the object they both hold instead:
//  the chat pushes its state in, the camera pulls it out and hands questions
//  back. It carries no opinion about models or providers; the question still
//  goes through the ordinary chat path, exactly as before.
//

import Foundation
import CoreGraphics
import Combine

@MainActor
final class LiveLookCoordinator: ObservableObject {

    static let shared = LiveLookCoordinator()

    /// Identifier of the macOS window, and the value that makes the iOS cover
    /// appear. One name for one concept.
    static let windowID = "ari.live-look"

    private init() {}

    // MARK: State the chat publishes

    /// True while a reply is in flight. This is what paces the loop: a question
    /// is never asked while the last one is still being answered.
    @Published var isAnswering = false
    /// The most recent thing the assistant said, shown as the caption.
    @Published var latestAnswer: String?
    /// True while the camera surface is on screen. The chat reads this to stay
    /// out of the way — when the camera owns the microphone turn, the chat's own
    /// transcription handler must not also submit the same words.
    @Published var isPresented = false

    // MARK: Route back to the chat

    /// Set by the chat. Takes a frame and a question and does what the image
    /// picker plus the send button would have done.
    var onAsk: ((CGImage, String) -> Void)?

    func ask(frame: CGImage, question: String) {
        onAsk?(frame, question)
    }
}
