//
//  PhotoGenerativeInfill.swift
//  Ari
//
//  The one thing the studio does that reaches outside itself.
//
//  Everything else on the canvas is Core ML and Core Graphics: heal, denoise,
//  deblur, restore faces, colorize, upscale. Those run anywhere the frameworks
//  run, which is what lets the Photos editing extension host the same studio
//  the app does. Repainting a marked area from a description does not — it
//  needs stored credentials, four providers' request building, and a Draw
//  Things connection, and pulling that into an extension would pull most of
//  the app in behind it.
//
//  So it is a hole with a defined shape. The app fills it at launch; the Photos
//  extension does not, and the studio hides the generative tool there rather
//  than offering a button that cannot work. The enum stays on this side of the
//  line because both hosts need to name the engines — only the half that knows
//  how to reach them is app-only.
//

import Foundation
import CoreGraphics
import SwiftUI

enum PhotoInfillEngine: String, Codable, CaseIterable, Identifiable, Sendable {

    case followsChat
    case drawThings
    case openAI
    case grok
    case gemini

    var id: String { rawValue }

    var label: String {
        switch self {
        case .followsChat: return String(localized: "Selected model")
        case .drawThings: return "Draw Things"
        case .openAI: return "GPT Image"
        case .grok: return "Grok Imagine"
        case .gemini: return "Gemini Image"
        }
    }

    /// Whether the provider repaints inside a mask, or replaces what it is sent.
    ///
    /// The difference is not cosmetic: a masked repaint sees the whole region
    /// and changes only the marked part of it, so a patched sky matches the sky
    /// around it. A whole-image edit sees only what it is given, so the crop is
    /// the entire world as far as the model is concerned.
    var takesAMask: Bool {
        switch self {
        case .drawThings, .openAI: return true
        case .grok, .gemini, .followsChat: return false
        }
    }
}

/// What a host has to supply for the generative tool to appear.
///
/// A set of closures rather than a protocol with a conforming type: the
/// implementation is four provider paths that each want different things from
/// the app, and the only thing the canvas needs from them is the four
/// questions below. A type would be a name for a bag of functions.
@MainActor
enum PhotoGenerativeInfill {

    /// Repaints `area` of `source` from `prompt`, returning the whole picture.
    typealias Repaint = @MainActor (
        _ prompt: String, _ source: CGImage, _ area: CGRect,
        _ mask: PhotoMask, _ engine: PhotoInfillEngine
    ) async throws -> CGImage

    static var repaint: Repaint?

    /// Turns `.followsChat` into whatever it currently follows.
    static var resolve: (@MainActor (PhotoInfillEngine) -> PhotoInfillEngine)?

    /// A sentence about what this engine will do to the selection.
    static var describe: (@MainActor (PhotoInfillEngine) -> String)?

    /// Why this engine cannot run right now, if it cannot.
    static var unavailableReason: (@MainActor (PhotoInfillEngine) -> String?)?

    /// The controls for it — the prompt field, the engine and model pickers,
    /// and the button. Host-supplied for the same reason the work is: the
    /// pickers are populated from the app's own model catalogue and its stored
    /// credentials, neither of which exists in the extension.
    static var panel: (@MainActor (PhotoCanvas) -> AnyView)?

    /// Whether to offer the tool at all.
    static var isAvailable: Bool { repaint != nil && panel != nil }
}
