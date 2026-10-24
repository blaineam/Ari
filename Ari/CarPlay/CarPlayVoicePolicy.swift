//
//  CarPlayVoicePolicy.swift
//  Ari
//
//  The pure decisions behind Ari in the car: how the question is framed, which
//  model may answer, and how the answer is made fit to be heard. No UIKit, no
//  CarPlay, no I/O — hermetic-testable from AriTests.
//

#if os(iOS)
import Foundation

enum CarPlayVoicePolicy {

    // MARK: Prompt

    static let brevitySuffix = "\n\n[The driver is talking to you hands-free through CarPlay and hears your answer read aloud. Answer in one to three short spoken sentences in plain words. No lists, headings, markdown, code, tables or links. Never ask the driver to look at or touch anything. If a good answer needs a screen or is long, give the one-sentence version and offer to go deeper when they are parked.]"

    static func decorate(_ utterance: String) -> String {
        utterance + brevitySuffix
    }

    /// Output cap handed to providers that honor it (Anthropic, Gemini). Spoken
    /// answers are short, and a long generation is dead air in a car.
    static let maxOutputTokens = 300

    /// History entries sent as context — a car conversation is short.
    static let historyCap = 8

    // MARK: Model choice

    /// UserDefaults key for an optional CarPlay-specific model (entity id).
    static let preferredModelDefaultsKey = "CarPlayVoiceModelID"

    /// Lower is tried first when nothing is chosen explicitly: a self-hosted
    /// endpoint on the LAN/tailnet is the quickest and most private remote
    /// path, then the system model, then hosted APIs, and on-device MLX last
    /// (it is the slowest to first word and cannot run with the iPhone locked).
    static func rank(_ provider: ModelProvider) -> Int {
        switch provider {
        case .openAICompatible: return 0
        case .ollama: return 1
        case .appleIntelligence: return 2
        case .anthropic: return 3
        case .openai: return 4
        case .gemini: return 5
        case .grok: return 6
        case .bedrock: return 7
        case .local: return 8
        case .claudeAgent, .drawThings: return 99
        }
    }

    /// Picks the model that answers in the car, or nil when none can.
    ///
    /// - Parameters:
    ///   - catalog: models currently available (Fortress-filtered).
    ///   - preferredID: the CarPlay-specific choice, if the user made one.
    ///   - defaultID: the app's current selection.
    ///   - requiresMetal: whether running this provider would touch the GPU.
    ///   - canRunMetal: false when Ari is not the foreground, unlocked app —
    ///     iOS aborts GPU work then (see reference_ios_no_background_gpu).
    static func chooseModel(
        catalog: [ModelEntity],
        preferredID: String?,
        defaultID: String?,
        requiresMetal: (ModelProvider) -> Bool,
        canRunMetal: Bool
    ) -> ModelEntity? {
        let candidates = catalog.filter { entity in
            guard let provider = entity.provider else { return false }
            guard rank(provider) < 99 else { return false }
            guard !ModelCatalog.isImageGenerationModel(provider: provider, modelID: entity.modelID) else { return false }
            return canRunMetal || !requiresMetal(provider)
        }
        if let preferredID, let match = candidates.first(where: { $0.id == preferredID }) {
            return match
        }
        if let defaultID, let match = candidates.first(where: { $0.id == defaultID }) {
            return match
        }
        // Stable sort by rank; the catalog's own order breaks ties.
        return candidates.enumerated()
            .sorted { lhs, rhs in
                let l = rank(lhs.element.provider ?? .local), r = rank(rhs.element.provider ?? .local)
                return l == r ? lhs.offset < rhs.offset : l < r
            }
            .first?.element
    }

    static let noModelMessage = "Ari needs an online model to talk in the car while your iPhone is locked. Set up Ollama, an OpenAI-compatible server or a cloud model in Ari on your iPhone."

    // MARK: Spoken text

    /// Longest reply read aloud. Anything past this is trimmed at a sentence
    /// boundary — the full text is still saved in the conversation.
    static let maxSpokenCharacters = 600

    /// Strips what sounds wrong aloud (markdown, code, URLs) and trims length.
    static func spokenText(from reply: String) -> String {
        var text = reply

        // Fenced code is never read to a driver.
        let fence = "```"
        var hadCode = false
        while let open = text.range(of: fence) {
            let afterOpen = open.upperBound
            if let close = text.range(of: fence, range: afterOpen..<text.endIndex) {
                text.replaceSubrange(open.lowerBound..<close.upperBound, with: " ")
            } else {
                text.replaceSubrange(open.lowerBound..<text.endIndex, with: " ")
            }
            hadCode = true
        }

        // [label](url) → label, then bare URLs out.
        text = text.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
        // Headings, bullets and quotes at line start, then emphasis and inline-code marks.
        text = text.replacingOccurrences(of: #"(?m)^\s{0,3}(#{1,6}|[-*+>]|\d+[.)])\s+"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"[*`~|]"#, with: "", options: .regularExpression)
        // Line breaks become sentence pauses.
        text = text.replacingOccurrences(of: #"\s*\n+\s*"#, with: ". ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\.\s*\."#, with: ".", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        // A reply that was only whitespace or markup leaves stray full stops.
        text = text.replacingOccurrences(of: #"^[.\s]+"#, with: "", options: .regularExpression)
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if text.count > maxSpokenCharacters {
            let head = String(text.prefix(maxSpokenCharacters))
            if let cut = head.lastIndex(where: { ".!?".contains($0) }) {
                text = String(head[...cut])
            } else {
                text = head
            }
        }
        if hadCode {
            text += (text.isEmpty ? "" : " ") + "I left some code on your iPhone."
        }
        return text
    }
}
#endif
