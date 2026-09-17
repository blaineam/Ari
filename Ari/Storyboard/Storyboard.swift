//
//  Storyboard.swift
//  Ari
//
//  A film as a list of shots, each of which can be redone on its own.
//
//  The thing that makes generated video usable is not a longer clip — it is
//  being able to keep the nine shots that worked and regenerate the tenth. So a
//  storyboard is segments with stable identities: regenerating one replaces its
//  own clip and touches nothing else, and the assembled film is rebuilt from
//  whatever each segment currently holds.
//
//  Each segment also remembers the settings it was generated with, which is
//  what makes "the same but slower" or "the same but wider" a single change
//  rather than a reconstruction from memory.
//

import Foundation

/// One render of one shot.
///
/// Kept rather than overwritten, because the second attempt at a shot is very
/// often worse than the first and there was no way back: each render wrote to
/// the same filename, so the previous version was gone the moment a new one
/// finished. Keeping them is nearly free — the file is already on disk — and
/// turns "try it again" from a gamble into a comparison.
struct ShotTake: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    /// Relative to the storyboard's folder.
    var filename: String
    var createdAt: Date = Date()
    /// What made it, and what it was asked for, so a take you like can be
    /// recreated or varied rather than merely admired.
    var engine: String?
    var seed: Int?
    var prompt: String?

    /// "Take 3 · Grok Imagine" — what the list shows.
    func label(number: Int) -> String {
        guard let engine else { return String(localized: "Take \(number)") }
        return String(localized: "Take \(number) · \(engine)")
    }
}

/// One shot.
struct StoryboardSegment: Identifiable, Codable, Equatable, Sendable {

    enum State: String, Codable, Sendable {
        case draft
        case queued
        case generating
        case ready
        case failed
    }

    var id: UUID = UUID()

    /// What is in the shot.
    var description: String
    /// What happens or how the camera moves — kept apart from the description
    /// because it is the half people forget, and because a redo usually changes
    /// only one of the two.
    var action: String = ""
    /// Spoken or written narration for this shot. What becomes of it is the
    /// film's `narrationMode`: read aloud over the shot, handed to the video
    /// model as dialogue, or kept as notes.
    var narration: String = ""
    /// The spoken narration as generated, relative to the storyboard's folder.
    /// Regenerated whenever the line or the chosen voice changes.
    var narrationFilename: String?

    var frames: Int = 33
    var framesPerSecond: Int = 16

    var state: State = .draft
    /// The clip currently in the cut, relative to the storyboard's folder.
    ///
    /// Always one of `takes`' filenames once anything has been rendered; kept as
    /// its own field because everything downstream — the player, the timeline,
    /// the assembler — asks "what is in this shot right now" and should not
    /// have to know that a shot has a history.
    var clipFilename: String?

    /// Every render of this shot that is still on disk, oldest first.
    ///
    /// Optional in storage, like the other fields added after the format
    /// existed: Swift's synthesized decoder throws on a missing key for a
    /// non-optional, and `load()` swallows that, so a plain default would empty
    /// the library on the first launch after this update.
    var takesStorage: [ShotTake]?
    var takes: [ShotTake] {
        get {
            if let takesStorage, !takesStorage.isEmpty { return takesStorage }
            // A shot rendered before takes existed has exactly one, and it is
            // whatever is in the cut.
            guard let clipFilename else { return [] }
            return [ShotTake(filename: clipFilename, createdAt: Date.distantPast)]
        }
        set { takesStorage = newValue }
    }
    /// Why it failed, when it did.
    var failureReason: String?
    /// The seed that produced the current clip, so a shot someone likes can be
    /// varied deliberately rather than lost to the next random draw.
    var seed: Int?

    var duration: Double { Double(frames) / Double(max(1, framesPerSecond)) }

    /// What actually gets sent to the model: the shot and its action read as
    /// one sentence, because a video model has no notion of separate fields.
    var prompt: String {
        let trimmedAction = action.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAction.isEmpty else { return description }
        return "\(description), \(trimmedAction)"
    }

    /// The prompt with the narration attached as dialogue, for engines that
    /// generate speech.
    ///
    /// Quoted, because that is the convention these models are trained on — a
    /// line in quotes is spoken, the same line without them is described.
    func prompt(includingNarration include: Bool) -> String {
        let line = narration.trimmingCharacters(in: .whitespacesAndNewlines)
        guard include, !line.isEmpty else { return prompt }
        return "\(prompt). Spoken aloud: \"\(line)\""
    }

    var isReady: Bool { state == .ready && clipFilename != nil }
}

/// An ordered set of shots and the settings they share.
struct Storyboard: Identifiable, Codable, Equatable, Sendable {

    var id: UUID = UUID()
    var title: String = "Untitled"
    var createdAt: Date = Date()
    var modifiedAt: Date = Date()

    /// The idea the storyboard was drafted from, kept so it can be redrafted.
    var premise: String = ""

    var segments: [StoryboardSegment] = []

    /// Shots share a model and a shape — a film that changes aspect ratio
    /// halfway through is not what anyone meant, and the assembler would have
    /// to letterbox something.
    var modelFile: String?
    var aspect: DrawThingsAspect = .landscape

    /// What renders the shots. `followsChat` — the default — means whatever the
    /// app's model selection says, so picking Veo in the menu is picking it
    /// here too.
    ///
    /// Optional in storage, and only in storage. Swift's synthesized decoder
    /// calls `decode` rather than `decodeIfPresent` for a non-optional property
    /// and throws when the key is absent — so giving this a plain default would
    /// have made every film saved before engines existed fail to decode, and
    /// `load()` swallows that with `try?`. The whole library would have come
    /// back empty on the first launch after the update.
    var engineSelection: FilmEngine?
    var engine: FilmEngine {
        get { engineSelection ?? .followsChat }
        set { engineSelection = newValue }
    }

    /// What happens to each shot's narration. Optional in storage for the same
    /// reason `engineSelection` is: a film saved before this existed has no
    /// value for the key, and a non-optional would fail to decode.
    /// The model within the engine — the Draw Things checkpoint, the Veo
    /// variant. Nil means "whatever the engine resolves to by default".
    var engineModel: String?

    var narrationModeSelection: FilmNarrationMode?
    var narrationMode: FilmNarrationMode {
        get { narrationModeSelection ?? .spoken }
        set { narrationModeSelection = newValue }
    }

    /// True when any shot has something to say.
    var hasNarration: Bool {
        segments.contains { !$0.narration.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// Carries the last frame of each shot into the next as its opening frame.
    ///
    /// This is what makes a sequence read as one film rather than as unrelated
    /// clips — and it is the image-to-video path, so it only means anything on
    /// a model that accepts a starting frame.
    var continuous: Bool = true

    var totalDuration: Double { segments.reduce(0) { $0 + $1.duration } }
    var readyCount: Int { segments.filter(\.isReady).count }
    var isAssemblable: Bool { readyCount > 0 }

    /// True when every shot has a clip, which is when assembling produces the
    /// film somebody actually described rather than a subset of it.
    var isComplete: Bool { !segments.isEmpty && readyCount == segments.count }

    mutating func replace(_ segment: StoryboardSegment) {
        guard let index = segments.firstIndex(where: { $0.id == segment.id }) else { return }
        segments[index] = segment
        modifiedAt = Date()
    }

    func segment(before id: UUID) -> StoryboardSegment? {
        guard let index = segments.firstIndex(where: { $0.id == id }), index > 0 else { return nil }
        return segments[index - 1]
    }
}

// MARK: - Drafting from an idea

/// Turns a model's answer into segments.
///
/// The model is asked for JSON, and usually returns it wrapped in prose or a
/// fenced block whatever the instructions said. Rather than fail on that — and
/// make the feature feel unreliable for a reason that has nothing to do with
/// the idea — the parser finds the array and reads it.
enum StoryboardDrafter {

    /// The instruction sent to the model. Kept here beside the parser so the
    /// two cannot drift apart.
    static func instruction(premise: String, shots: Int) -> String {
        """
        Break this idea into \(shots) short shots for a generated film.

        Idea: \(premise)

        Reply with only a JSON array. Each element must be an object with:
          "description" — what is visible in the shot, as a single sentence
          "action"      — what moves, or how the camera moves, as a short phrase
          "narration"   — one sentence of narration, or "" if the shot is silent

        Each shot is a couple of seconds long, so keep each one to a single
        continuous moment. Do not include any text outside the JSON array.
        """
    }

    struct DraftedShot: Codable, Equatable {
        var description: String
        var action: String?
        var narration: String?
    }

    static func parse(_ reply: String) -> [StoryboardSegment] {
        guard let json = extractArray(from: reply),
              let data = json.data(using: .utf8),
              let shots = try? JSONDecoder().decode([DraftedShot].self, from: data)
        else { return [] }

        return shots.compactMap { shot in
            let description = shot.description.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !description.isEmpty else { return nil }
            return StoryboardSegment(
                description: description,
                action: shot.action?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                narration: shot.narration?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            )
        }
    }

    /// The outermost bracketed array in the reply, fenced or not.
    private static func extractArray(from reply: String) -> String? {
        guard let start = reply.firstIndex(of: "["),
              let end = reply.lastIndex(of: "]"),
              start < end
        else { return nil }
        return String(reply[start...end])
    }
}
