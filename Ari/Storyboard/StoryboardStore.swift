//
//  StoryboardStore.swift
//  Ari
//
//  Keeping storyboards, and generating their shots one at a time.
//
//  Shots are generated in sequence rather than together for a plain reason:
//  the server renders one at a time anyway, and a queue that pretends otherwise
//  only produces requests that sit silent until they time out. Running them in
//  order also means each shot can take the last frame of the one before it.
//

import Foundation
import CoreGraphics
import ImageIO

@MainActor
final class StoryboardStore: ObservableObject {

    static let shared = StoryboardStore()

    @Published private(set) var storyboards: [Storyboard] = []
    /// The shot being generated, if any, so the interface can show where it is.
    @Published private(set) var generating: UUID?
    @Published private(set) var progress: DrawThingsProgress?
    @Published private(set) var lastError: String?
    /// What a hosted engine says it is doing — "queued", "processing" — since
    /// they report a state rather than a step count.
    @Published private(set) var cloudStage: String?
    /// A word for whatever the run is doing that isn't sampling.
    @Published private(set) var stage: String?
    /// The run in flight, which is what a progress bar for the whole film is
    /// drawn from. Nil when nothing is rendering.
    @Published private(set) var run: RenderRun?

    private var cancelled = false
    /// The run in flight, held so Stop can actually stop it.
    private var renderTask: Task<Void, Never>?

    // MARK: - What a render run knows about itself

    /// Enough bookkeeping to answer "how long until the film is done".
    ///
    /// The server reports progress for one shot at a time, which answers a
    /// smaller question than the one people actually ask. Estimating the rest
    /// needs two more things: how many shots are still queued, and how long a
    /// shot of this storyboard's shape has been taking — so both are kept here,
    /// measured rather than assumed, and the estimate improves as the run goes.
    struct RenderRun: Equatable {
        var storyboardID: UUID
        /// The shots this run will render, in the order it will render them.
        var queue: [UUID]
        /// Shots this run has finished, successfully or not.
        var finished: Set<UUID> = []
        var current: UUID?
        var currentStartedAt: Date?
        /// Wall-clock time each finished shot took, which is the only honest
        /// basis for predicting the next one.
        var observed: [TimeInterval] = []

        var total: Int { queue.count }
        var completed: Int { finished.count }

        /// Time a shot of this storyboard tends to take, or nil before any
        /// have finished.
        var typicalShotDuration: TimeInterval? {
            guard !observed.isEmpty else { return nil }
            return observed.reduce(0, +) / Double(observed.count)
        }
    }

    // MARK: Estimates

    /// Seconds left on the shot being rendered, when the server has said enough
    /// to know. Nil rather than a guess: a made-up number that keeps moving is
    /// worse than no number.
    var currentShotRemaining: TimeInterval? {
        guard let eta = progress?.estimatedTimeRemaining, eta > 0.5 else { return nil }
        return eta
    }

    /// Seconds left on the whole run.
    ///
    /// The shot in flight contributes its own estimate; the ones still queued
    /// contribute the average of what finished shots actually took, falling back
    /// to however long the current shot is turning out to be when nothing has
    /// finished yet.
    var runRemaining: TimeInterval? {
        guard let run else { return nil }
        let remainingShots = max(0, run.total - run.completed)
        guard remainingShots > 0 else { return nil }

        let current = currentShotRemaining
        let elapsedOnCurrent = run.currentStartedAt.map { Date().timeIntervalSince($0) }

        // What a whole shot costs: measured if any have finished, otherwise
        // inferred from the one in flight (elapsed plus what's left).
        let perShot: TimeInterval?
        if let typical = run.typicalShotDuration {
            perShot = typical
        } else if let current, let elapsedOnCurrent {
            perShot = elapsedOnCurrent + current
        } else {
            perShot = nil
        }

        let queuedAfterCurrent = max(0, remainingShots - (run.current == nil ? 0 : 1))
        guard let perShot else { return current }
        return (current ?? perShot) + Double(queuedAfterCurrent) * perShot
    }

    /// How far through the run we are, counting the shot in flight by its own
    /// progress rather than as all-or-nothing — otherwise a three-shot film
    /// sits at 0% for a third of its life.
    var runFraction: Double {
        guard let run, run.total > 0 else { return 0 }
        let partial = run.current == nil ? 0 : (progress?.fractionCompleted ?? 0)
        return min(1, (Double(run.completed) + partial) / Double(run.total))
    }

    private init() {
        load()
        // iCloud resolves its container a moment after launch. Until it has,
        // the library is the device-only one; once it has, move that across
        // and read the shared one.
        resolvedObserver = NotificationCenter.default.addObserver(
            forName: iCloudManager.iCloudURLResolvedNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in StoryboardStore.shared.adoptSharedLibrary() }
        }
        if sharedDirectory != nil {
            adoptSharedLibrary()
        }
    }

    private var resolvedObserver: NSObjectProtocol?

    // MARK: Storage

    /// Films live in Ari's iCloud Drive container, so a film started on one
    /// device opens on the others — beside the conversations rather than in
    /// them, since a film outlives the chat it was thought up in. Each film is
    /// a folder with its own `film.json`; see FilmLibraryStorage for why there
    /// is no shared index.
    private var sharedDirectory: URL? {
        iCloudManager.shared.getICloudContainerURL()?
            .appendingPathComponent("FilmStudio", isDirectory: true)
    }

    /// Where films lived before they synced, and still live without iCloud.
    private var localDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ari/Storyboards", isDirectory: true)
    }

    /// Screenshot mode's library: a scratch folder, so a demo film never
    /// lands in anyone's iCloud Drive.
    private var screenshotDirectory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("AriScreenshotFilms", isDirectory: true)
    }

    /// Test seam: a stand-in library folder. Always nil in the app.
    var directoryOverride: URL?

    /// Test seam: renders a shot in place of the engine — given the shot, the
    /// engine it resolved to and its starting frame, returns the movie it
    /// made. Always nil in the app.
    var engineOverride: ((StoryboardSegment, FilmEngine, Data?) async throws -> URL)?

    /// Test seam: speaks a line to a file in place of FilmNarrator. Always
    /// nil in the app.
    var narratorOverride: ((String, URL) async throws -> URL?)?

    private var directory: URL {
        if let directoryOverride {
            try? FileManager.default.createDirectory(at: directoryOverride, withIntermediateDirectories: true)
            return directoryOverride
        }
        let base = AriScreenshotMode.isActive
            ? screenshotDirectory
            : (sharedDirectory ?? localDirectory)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    func folder(for storyboard: Storyboard) -> URL {
        let url = directory.appendingPathComponent(storyboard.id.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func clipURL(for segment: StoryboardSegment, in storyboard: Storyboard) -> URL? {
        guard let name = segment.clipFilename else { return nil }
        return folder(for: storyboard).appendingPathComponent(name)
    }

    func load() {
        FilmLibraryStorage.splitLegacyIndex(in: directory)
        storyboards = FilmLibraryStorage.films(in: directory)
    }

    /// Picks up what other devices changed.
    ///
    /// A film is replaced only by a newer copy, so an edit or a render in
    /// progress here is never rolled back by an older one arriving; a film
    /// whose folder is gone was deleted elsewhere — unless it is the one
    /// rendering now.
    func refresh() {
        let onDisk = FilmLibraryStorage.films(in: directory)
        var merged: [Storyboard] = []
        let current = Dictionary(uniqueKeysWithValues: storyboards.map { ($0.id, $0) })
        for film in onDisk {
            if let mine = current[film.id], mine.modifiedAt >= film.modifiedAt {
                merged.append(mine)
            } else {
                merged.append(film)
            }
        }
        let seen = Set(onDisk.map(\.id))
        for film in storyboards where !seen.contains(film.id) && (film.id == run?.storyboardID) {
            merged.append(film)
        }
        storyboards = merged.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    /// Moves a device-only library into iCloud, once there is one.
    private func adoptSharedLibrary() {
        guard !AriScreenshotMode.isActive, let shared = sharedDirectory else { return }
        let local = localDirectory
        Task.detached(priority: .utility) {
            // `setUbiquitous` is how a file enters iCloud Drive, and it must
            // not run on the main thread.
            FilmLibraryStorage.migrate(from: local, to: shared) { source, destination in
                try FileManager.default.setUbiquitous(true, itemAt: source, destinationURL: destination)
            }
            await MainActor.run {
                StoryboardStore.shared.refresh()
            }
        }
    }

    private func save(_ film: Storyboard) {
        do {
            try FilmLibraryStorage.write(film, in: directory)
        } catch {
            lastError = "Couldn't save \(film.title): \(error.localizedDescription)"
        }
    }

    /// A finished-looking film for App Store screenshots, built from the
    /// public-domain Apollo 11 clip that ships for the showcase. Only in
    /// screenshot mode, whose library is a scratch folder.
    func seedScreenshotFilm() {
        guard AriScreenshotMode.isActive,
              let clip = Bundle.main.url(forResource: "showcase-apollo11", withExtension: "mp4")
        else { return }
        // Rebuilt on every launch: the scratch folder outlives a relaunch, and
        // the capture rig relaunches once per language — a film kept from the
        // first run would stay in that run's language.
        try? FileManager.default.removeItem(at: screenshotDirectory)
        storyboards = []
        var film = Storyboard(title: String(localized: "One Small Step"))
        film.premise = String(localized: "The last minutes before the first step on the Moon, told in four shots.")
        let shots: [(String, String, String, Bool)] = [
            (String(localized: "The lunar module on the grey plain, Earth low on the horizon"),
             String(localized: "slow push in"),
             String(localized: "Four days from home, and a quarter of a million miles."), true),
            (String(localized: "A boot on the bottom rung of the ladder"),
             String(localized: "the camera holds still"),
             String(localized: "One more step."), true),
            (String(localized: "The surface up close, fine dust in hard sunlight"),
             String(localized: "a slow tilt down"),
             "", true),
            (String(localized: "Two figures planting a flag"),
             String(localized: "wide, locked off"),
             String(localized: "And then there were footprints."), false),
        ]
        let folder = folder(for: film)
        let name = "shot-apollo.mp4"
        try? FileManager.default.copyItem(at: clip, to: folder.appendingPathComponent(name))
        film.segments = shots.map { description, action, narration, rendered in
            var segment = StoryboardSegment(description: description)
            segment.action = action
            segment.narration = narration
            segment.frames = 81
            segment.framesPerSecond = 16
            if rendered {
                segment.state = .ready
                segment.clipFilename = name
                segment.takes = [ShotTake(filename: name, engine: "Wan 2.2")]
            }
            return segment
        }
        storyboards = [film]
        save(film)
    }

    // MARK: Editing

    @discardableResult
    func create(title: String, premise: String = "") -> Storyboard {
        var storyboard = Storyboard(title: title, premise: premise)
        storyboard.modelFile = UserDefaults.standard.string(forKey: "SelectedDrawThingsModel")
        storyboards.insert(storyboard, at: 0)
        save(storyboard)
        return storyboard
    }

    func update(_ storyboard: Storyboard) {
        guard let index = storyboards.firstIndex(where: { $0.id == storyboard.id }) else { return }
        var updated = storyboard
        updated.modifiedAt = Date()
        storyboards[index] = updated
        storyboards.sort { $0.modifiedAt > $1.modifiedAt }
        save(updated)
    }

    func delete(_ storyboard: Storyboard) {
        try? FileManager.default.removeItem(at: folder(for: storyboard))
        storyboards.removeAll { $0.id == storyboard.id }
    }

    // MARK: Generating

    /// Starts a run and keeps hold of it.
    ///
    /// Callers used to spawn their own `Task { await generate(...) }`, which
    /// left nothing to cancel: `cancel()` set a flag that is only read between
    /// shots, so pressing Stop during a cloud render — a single await that can
    /// last minutes — did nothing at all, and the shot arrived and was billed
    /// long after the user had asked for it to stop.
    func beginGenerate(_ storyboard: Storyboard, only segmentID: UUID? = nil) {
        renderTask?.cancel()
        renderTask = Task { [weak self] in
            await self?.generate(storyboard, only: segmentID)
            await MainActor.run { self?.renderTask = nil }
        }
    }

    /// Stops the run: the flag for the gap between shots, and the task itself
    /// for the request in flight. `Task.sleep` in a provider's poll loop throws
    /// the moment the task is cancelled, so a hosted render stops at its next
    /// suspension rather than running to completion unwatched.
    func cancel() {
        cancelled = true
        renderTask?.cancel()
    }

    func clearError() { lastError = nil }

    /// Generates the shots that need it, in order.
    ///
    /// `only` regenerates a single shot, which is the case this whole structure
    /// exists for: keeping nine shots and redoing the tenth.
    func generate(_ storyboard: Storyboard, only segmentID: UUID? = nil) async {
        cancelled = false
        lastError = nil
        var working = storyboard

        let targets = working.segments.filter { segment in
            if let segmentID { return segment.id == segmentID }
            return !segment.isReady
        }

        run = RenderRun(storyboardID: working.id, queue: targets.map(\.id))

        // Shots not yet reached are marked queued up front, so the timeline
        // shows the whole plan rather than revealing it one shot at a time.
        for target in targets where target.id != targets.first?.id {
            if var segment = working.segments.first(where: { $0.id == target.id }) {
                segment.state = .queued
                segment.failureReason = nil
                working.replace(segment)
            }
        }
        update(working)

        for target in targets {
            if cancelled { break }
            guard var segment = working.segments.first(where: { $0.id == target.id }) else { continue }

            segment.state = .generating
            segment.failureReason = nil
            working.replace(segment)
            update(working)
            generating = segment.id
            run?.current = segment.id
            let startedAt = Date()
            run?.currentStartedAt = startedAt

            do {
                let take = try await render(segment, in: working)
                var takes = segment.takes
                takes.append(take)
                segment.takes = takes
                segment.clipFilename = take.filename
                segment.state = .ready
            } catch is CancellationError {
                segment.state = .draft
                working.replace(segment)
                update(working)
                break
            } catch let error as URLError where error.code == .cancelled {
                // URLSession reports a cancelled request as its own error
                // rather than as CancellationError, and it was being shown as a
                // failed render with a networking message.
                segment.state = .draft
                working.replace(segment)
                update(working)
                break
            } catch {
                segment.state = .failed
                // `localizedDescription` on an un-localised error is the useless
                // "The operation couldn't be completed" string, which is exactly
                // what a failed cloud render was reporting. Say which engine, and
                // fall back to the raw error when there is no description worth
                // showing.
                let engine = FilmEngineResolver.resolve(working.engine)
                let detail = (error as? LocalizedError)?.errorDescription
                    ?? String(describing: error)
                let message = "\(engine.label): \(detail)"
                segment.failureReason = message
                lastError = message
            }

            working.replace(segment)
            update(working)
            run?.finished.insert(segment.id)
            if segment.state == .ready {
                run?.observed.append(Date().timeIntervalSince(startedAt))
            }
            run?.current = nil
            run?.currentStartedAt = nil
        }

        // The voice-over is made after the pictures, because it does not depend
        // on them and a failed render should not cost the narration too.
        if working.narrationMode == .spoken, !cancelled {
            stage = String(localized: "Narrating")
            _ = await narrate(working, only: segmentID)
            working = storyboards.first { $0.id == working.id } ?? working
        }

        // Anything the run never reached goes back to draft rather than sitting
        // marked "queued" forever after a cancel.
        for id in run?.queue ?? [] where !(run?.finished.contains(id) ?? true) {
            if var segment = working.segments.first(where: { $0.id == id }), segment.state == .queued {
                segment.state = .draft
                working.replace(segment)
            }
        }
        update(working)

        generating = nil
        progress = nil
        cloudStage = nil
        stage = nil
        run = nil
    }

    /// One shot, on whichever engine the film resolves to.
    ///
    /// The starting frame is worked out once, here, because every engine takes
    /// one and continuity is a property of the film rather than of the
    /// generator — a shot that opens on the last frame of the one before it
    /// reads as the same film whether Draw Things or Veo made it.
    private func render(_ segment: StoryboardSegment, in storyboard: Storyboard) async throws -> ShotTake {
        var startFrame: Data?
        if storyboard.continuous,
           let previous = storyboard.segment(before: segment.id),
           previous.isReady,
           let previousClip = clipURL(for: previous, in: storyboard),
           let frame = try await StoryboardAssembler.lastFrame(of: previousClip) {
            let handoff = folder(for: storyboard)
                .appendingPathComponent("handoff-\(segment.id.uuidString).png")
            try StoryboardAssembler.write(frame, to: handoff)
            startFrame = try? Data(contentsOf: handoff)
        }

        let engine = FilmEngineResolver.resolve(storyboard.engine)
        let movie: URL
        if let engineOverride {
            movie = try await engineOverride(segment, engine, startFrame)
        } else {
            switch engine {
            case .drawThings, .followsChat:
                movie = try await renderWithDrawThings(segment, in: storyboard, startFrame: startFrame)
            case .comfyUI:
                movie = try await renderWithComfyUI(
                    segment, startFrame: startFrame,
                    narrating: storyboard.narrationMode == .prompted,
                    workflow: storyboard.engineModel
                )
            case .veo, .grokImagine:
                movie = try await renderInTheCloud(
                    segment, engine: engine, startFrame: startFrame,
                    narrating: storyboard.narrationMode == .prompted,
                    storyboardModel: storyboard.engineModel
                )
            }
        }

        // A filename per take, not per shot. Writing every render to
        // shot-<id>.mp4 meant the bytes changed and the name did not — so the
        // player, which keys its rebuild on the name, kept showing the previous
        // version, and the previous version was gone anyway because the new one
        // had just overwritten it. Unique names fix both at once.
        let take = ShotTake(
            filename: "shot-\(segment.id.uuidString)-\(UUID().uuidString.prefix(8)).mp4",
            engine: engine == .drawThings ? FilmEngine.drawThings.label : engine.label,
            seed: segment.seed,
            prompt: segment.prompt
        )
        let destination = folder(for: storyboard).appendingPathComponent(take.filename)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: movie, to: destination)
        return take
    }

    /// Speaks a shot's narration to a file beside its clip.
    ///
    /// Separate from the render, and cheap, so changing a line or the chosen
    /// voice re-narrates without re-rendering the picture — which is the whole
    /// reason a storyboard keeps its shots apart in the first place.
    @discardableResult
    func narrate(_ storyboard: Storyboard, only segmentID: UUID? = nil) async -> Int {
        guard storyboard.narrationMode == .spoken else { return 0 }
        var working = storyboard
        var spoken = 0

        for segment in working.segments where segmentID == nil || segment.id == segmentID {
            let line = segment.narration.trimmingCharacters(in: .whitespacesAndNewlines)
            var updated = segment
            guard !line.isEmpty else {
                if let stale = segment.narrationFilename {
                    try? FileManager.default.removeItem(
                        at: folder(for: working).appendingPathComponent(stale)
                    )
                    updated.narrationFilename = nil
                    working.replace(updated)
                }
                continue
            }

            let name = "narration-\(segment.id.uuidString).caf"
            let destination = folder(for: working).appendingPathComponent(name)
            do {
                let spokenTo: URL?
                if let narratorOverride {
                    spokenTo = try await narratorOverride(line, destination)
                } else {
                    spokenTo = try await FilmNarrator.speak(line, to: destination)
                }
                if spokenTo != nil {
                    updated.narrationFilename = name
                    working.replace(updated)
                    spoken += 1
                }
            } catch {
                lastError = "Couldn't speak the narration: \(error.localizedDescription)"
            }
        }

        update(working)
        return spoken
    }

    /// Puts a different take of a shot into the cut.
    func select(take: ShotTake, of segmentID: UUID, in storyboard: Storyboard) {
        guard var segment = storyboard.segments.first(where: { $0.id == segmentID }),
              segment.takes.contains(where: { $0.id == take.id }) else { return }
        segment.clipFilename = take.filename
        segment.state = .ready
        var updated = storyboard
        updated.replace(segment)
        update(updated)
    }

    /// Throws a take away, and its file with it.
    ///
    /// Refuses to remove the last one: a shot with no takes is a shot with no
    /// clip, and "delete" should not quietly mean "un-render".
    func discard(take: ShotTake, of segmentID: UUID, in storyboard: Storyboard) {
        guard var segment = storyboard.segments.first(where: { $0.id == segmentID }) else { return }
        var takes = segment.takes
        guard takes.count > 1, let index = takes.firstIndex(where: { $0.id == take.id }) else { return }
        takes.remove(at: index)
        segment.takes = takes
        if segment.clipFilename == take.filename {
            segment.clipFilename = takes.last?.filename
        }
        try? FileManager.default.removeItem(
            at: folder(for: storyboard).appendingPathComponent(take.filename)
        )
        var updated = storyboard
        updated.replace(segment)
        update(updated)
    }

    /// Brings a clip from elsewhere in as a take of a shot.
    ///
    /// Written because renders made before takes existed were overwritten in
    /// place and are simply gone — but anything that was exported, shared or
    /// copied out still exists somewhere, and there was no way to put it back.
    @discardableResult
    func importTake(from source: URL, into segmentID: UUID, of storyboard: Storyboard) -> Bool {
        guard var segment = storyboard.segments.first(where: { $0.id == segmentID }) else { return false }
        let take = ShotTake(
            filename: "shot-\(segmentID.uuidString)-imported-\(UUID().uuidString.prefix(8)).\(source.pathExtension.isEmpty ? "mp4" : source.pathExtension)",
            engine: "Imported",
            prompt: segment.prompt
        )
        let destination = folder(for: storyboard).appendingPathComponent(take.filename)
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.copyItem(at: source, to: destination)
        } catch {
            lastError = "Couldn't import that clip: \(error.localizedDescription)"
            return false
        }
        var takes = segment.takes
        takes.append(take)
        segment.takes = takes
        segment.clipFilename = take.filename
        segment.state = .ready
        var updated = storyboard
        updated.replace(segment)
        update(updated)
        return true
    }

    func url(of take: ShotTake, in storyboard: Storyboard) -> URL {
        folder(for: storyboard).appendingPathComponent(take.filename)
    }

    func narrationURL(for segment: StoryboardSegment, in storyboard: Storyboard) -> URL? {
        guard let name = segment.narrationFilename else { return nil }
        let url = folder(for: storyboard).appendingPathComponent(name)
        // Still in iCloud counts: the assembler waits for it rather than
        // quietly cutting the film without its narration.
        return FilmLibraryStorage.existsHereOrInCloud(url) ? url : nil
    }

    private func renderWithDrawThings(
        _ segment: StoryboardSegment, in storyboard: Storyboard, startFrame: Data?
    ) async throws -> URL {
        var request = CloudModelClient.drawThingsRequest(
            prompt: segment.prompt(includingNarration: storyboard.narrationMode == .prompted),
            model: storyboard.engineModel ?? storyboard.modelFile,
            inputImage: startFrame
        )
        request.numFrames = segment.frames
        request.framesPerSecond = segment.framesPerSecond
        if let seed = segment.seed { request.seed = seed }

        let client = CloudModelClient.drawThingsClient()
        var frames: [Data] = []
        for try await event in client.generate(request) {
            try Task.checkCancellation()
            switch event {
            case .progress(let update):
                progress = update
            case .completed(let result):
                frames = result.frames
            }
        }
        guard frames.count > 1 else {
            throw StoryboardError.segmentUnreadable(segment.description)
        }
        guard let movie = await DrawThingsVideoWriter.write(
            frames: frames, framesPerSecond: segment.framesPerSecond
        ) else {
            throw StoryboardError.exportFailed("couldn't write the shot")
        }
        return movie
    }

    /// A shot rendered by one of the person's own ComfyUI video workflows.
    ///
    /// The workflow decides the clip's length, size and frame rate, so a shot's
    /// own frames and rate are not sent; its prompt, and the previous shot's last
    /// frame when the film is continuous, go in through the placeholders the
    /// workflow was imported with. Fortress Mode allows it only while the
    /// server is on the person's own network.
    private func renderWithComfyUI(
        _ segment: StoryboardSegment, startFrame: Data?, narrating: Bool, workflow: String?
    ) async throws -> URL {
        guard !FortressMode.shared.isEnabled || ComfyUISettings.isPrivateEndpoint else {
            throw StoryboardError.exportFailed("Fortress Mode only allows ComfyUI on your own network")
        }
        // The film's own workflow, else the app's selection, else the only video
        // workflow there is.
        let firstVideo = ComfyUISettings.workflows.first(where: \.producesVideo)
            .map { ComfyUISettings.workflowPrefix + $0.id }
        let selection = [workflow, ComfyUISettings.selectedModel, firstVideo]
            .compactMap { $0 }
            .first(where: ComfyUISettings.selectionLooksLikeVideo) ?? ""
        guard ComfyUISettings.selectionLooksLikeVideo(selection) else {
            throw StoryboardError.exportFailed(
                "import a ComfyUI video workflow in Settings first")
        }
        let client = CloudModelClient()
        client.drawThingsProgressHandler = { [weak self] update in
            Task { @MainActor in self?.progress = update }
        }
        guard let url = await client.generateComfyUIMedia(
            prompt: segment.prompt(includingNarration: narrating),
            selection: selection,
            inputImage: startFrame
        ) else {
            throw StoryboardError.exportFailed(
                client.lastImageGenerationError ?? "ComfyUI did not return a clip")
        }
        guard url.pathExtension.lowercased() == "mp4" else {
            try? FileManager.default.removeItem(at: url)
            throw StoryboardError.exportFailed("that workflow made a picture, not a clip")
        }
        return url
    }

    /// A shot on one of the hosted video models.
    ///
    /// These return a finished file rather than frames, and take a length in
    /// seconds rather than a frame count — so the shot's frames and rate are
    /// read as the duration they describe, rounded to what the service accepts.
    /// Their progress is a state name, not a step count, so the bar shows an
    /// indeterminate stage rather than inventing a fraction.
    private func renderInTheCloud(
        _ segment: StoryboardSegment, engine: FilmEngine, startFrame: Data?,
        narrating: Bool, storyboardModel: String?
    ) async throws -> URL {
        // Said before anything is prepared; the client refuses as well.
        let provider: ModelProvider = engine == .veo ? .gemini : .grok
        guard FortressMode.shared.isProviderAllowed(provider) else {
            throw StoryboardError.exportFailed("Fortress Mode is on, and \(engine.label) sends your prompt and pictures to a cloud service")
        }
        let defaults = UserDefaults.standard
        let client = CloudModelClient()
        // The film's own choice first; the app's selection only when it has
        // not made one.
        let model = storyboardModel ?? FilmEngineResolver.modelIdentifier(for: engine)
        let seconds = max(1, Int(segment.duration.rounded()))
        let prompt = segment.prompt(includingNarration: narrating)

        let report: @Sendable (String) -> Void = { [weak self] stage in
            Task { @MainActor in
                guard let self else { return }
                var update = DrawThingsProgress()
                update.stage = .sampling
                update.isVideo = true
                self.progress = update
                self.cloudStage = stage
            }
        }

        let data: Data
        switch engine {
        case .veo:
            guard let key = KeychainManager.shared.getString(forKey: KeychainManager.geminiAPIKey),
                  !key.isEmpty else {
                throw StoryboardError.exportFailed("no Gemini API key — add one in Settings")
            }
            data = try await client.generateGeminiVideoAndWait(
                prompt: prompt,
                model: model,
                apiKey: key,
                aspectRatio: defaults.string(forKey: "VeoAspectRatio") ?? "16:9",
                resolution: defaults.string(forKey: "VeoResolution") ?? "720p",
                durationSeconds: seconds,
                inputImageData: startFrame,
                onProgress: report
            )
        case .grokImagine:
            // Through the app's own resolver, never straight to the keychain.
            // Grok has two credentials — a console API key and a SuperGrok
            // OAuth session — and which one applies is a setting. Reading the
            // API key directly meant anyone signed in with SuperGrok and no
            // console key was told their key was invalid, because there wasn't
            // one and the session was never consulted.
            guard let key = GrokCredentialResolver.bearerTokenSync(), !key.isEmpty else {
                throw StoryboardError.exportFailed(
                    "no xAI credentials — add a console API key or sign in with SuperGrok in Settings"
                )
            }
            data = try await client.generateGrokVideoAndWait(
                prompt: prompt,
                apiKey: key,
                model: model,
                duration: seconds,
                aspectRatio: defaults.string(forKey: "GrokVideoAspectRatio") ?? "16:9",
                resolution: defaults.string(forKey: "GrokVideoResolution") ?? "720p",
                inputImageData: startFrame,
                onProgress: report
            ).videoData
        case .drawThings, .followsChat, .comfyUI:
            throw StoryboardError.exportFailed("not a hosted engine")
        }

        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("shot-\(UUID().uuidString).mp4")
        try data.write(to: temporary, options: .atomic)
        return temporary
    }

    // MARK: Assembly

    func assemble(_ storyboard: Storyboard) async throws -> URL {
        var clips: [UUID: URL] = [:]
        var narrations: [UUID: URL] = [:]
        for segment in storyboard.segments {
            if let url = clipURL(for: segment, in: storyboard) { clips[segment.id] = url }
            if storyboard.narrationMode == .spoken,
               let url = narrationURL(for: segment, in: storyboard) {
                narrations[segment.id] = url
            }
        }
        await FilmLibraryStorage.downloadAll(Array(clips.values) + Array(narrations.values), timeout: 600)
        let destination = folder(for: storyboard).appendingPathComponent("film.mp4")
        return try await StoryboardAssembler.assemble(
            storyboard, clips: clips, narrations: narrations, to: destination
        )
    }
}
