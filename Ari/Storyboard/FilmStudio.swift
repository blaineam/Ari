//
//  FilmStudio.swift
//  Ari
//
//  A film, laid out the way a film is worked on.
//
//  The shots were always independent — that is the whole reason the model keeps
//  them apart — but the first interface for them was a list of text fields,
//  which is a way of describing a film rather than a way of making one. What is
//  actually needed is the arrangement every editor has: the cut playing in the
//  middle, the shots in order underneath it, the details of the selected shot
//  off to one side, and somewhere a straight answer to "how much longer".
//
//  Nothing here generates anything. Rendering still belongs to StoryboardStore,
//  assembly to StoryboardAssembler; this is the room they are used in.
//

import SwiftUI
import UniformTypeIdentifiers
import AVFoundation
import Combine
#if os(macOS)
import AppKit
#else
import UIKit
#endif

enum FilmStudioWindow {
    static let windowID = "ari.film-studio"
}

// MARK: - The room

struct FilmStudioView: View {

    @ObservedObject private var store = StoryboardStore.shared
    @StateObject private var projector = FilmProjector()

    @State private var selectedFilmID: UUID?
    @State private var selectedShotID: UUID?
    @State private var columns = NavigationSplitViewVisibility.all
    @State private var note: String?
    @State private var inspecting = InspectorScope.film
    /// Set from the library, where cleaning up a file is reachable without
    /// having a film open at all.
    @State private var cleaningAFile = false
    @State private var importedFile: URL?

    enum InspectorScope: Hashable { case film, shot }

    private var film: Storyboard? {
        guard let selectedFilmID else { return nil }
        return store.storyboards.first { $0.id == selectedFilmID }
    }

    private var shot: StoryboardSegment? {
        guard let selectedShotID else { return nil }
        return film?.segments.first { $0.id == selectedShotID }
    }

    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    /// App Store screenshots on a phone: the film itself. A phone's split view
    /// opens on the list of films and only a tap moves past it.
    private var screenshotStage: Storyboard? {
        #if os(iOS)
        guard AriScreenshotMode.isActive, horizontalSizeClass == .compact else { return nil }
        return store.storyboards.first
        #else
        return nil
        #endif
    }

    var body: some View {
        if let film = screenshotStage {
            NavigationStack {
                FilmStage(film: film, selectedShotID: $selectedShotID, projector: projector, note: $note)
                    .navigationTitle(film.title)
            }
        } else {
            studio
        }
    }

    private var studio: some View {
        NavigationSplitView(columnVisibility: $columns) {
            FilmLibrary(selection: $selectedFilmID, onCleanUpFile: { cleaningAFile = true })
                .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 300)
        } content: {
            Group {
                if let film {
                    FilmStage(
                        film: film,
                        selectedShotID: $selectedShotID,
                        projector: projector,
                        note: $note
                    )
                } else {
                    EmptyStage()
                }
            }
            .navigationSplitViewColumnWidth(min: 460, ideal: 720)
        } detail: {
            Group {
                if let film {
                    // Which of the two the inspector shows is a choice, not a
                    // consequence of the last thing tapped: selecting a shot used
                    // to replace the film's settings with no way back, so the
                    // engine and the premise became unreachable for the rest of
                    // the session.
                    VStack(spacing: 0) {
                        Picker("", selection: $inspecting) {
                            Text("Film").tag(InspectorScope.film)
                            Text("Shot").tag(InspectorScope.shot)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .disabled(shot == nil)
                        .padding(.horizontal, 12)
                        .padding(.top, 10)

                        if inspecting == .shot, let shot {
                            ShotInspector(film: film, shot: shot)
                        } else {
                            FilmInspector(film: film, note: $note)
                        }
                    }
                } else {
                    Text("Pick a film")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 380)
        }
        .navigationTitle(film?.title ?? "Film Studio")
        .fileImporter(
            isPresented: $cleaningAFile,
            allowedContentTypes: [.movie, .video],
            allowsMultipleSelection: false
        ) { result in
            guard let url = try? result.get().first else { return }
            // Copied in before the picker's grant lapses: the pipeline reads the
            // file repeatedly and over a long time.
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("import-\(UUID().uuidString).\(url.pathExtension)")
            guard (try? FileManager.default.copyItem(at: url, to: copy)) != nil else { return }
            importedFile = copy
        }
        .sheet(item: $importedFile) { source in
            VideoPipelineSheet(source: source) { finished in
                note = "Cleaned up — saved as \(finished.lastPathComponent)"
                #if os(macOS)
                NSWorkspace.shared.activateFileViewerSelecting([finished])
                #endif
            }
        }
        #if os(macOS)
        .frame(minWidth: 900, minHeight: 600)
        #endif
        .onAppear {
            store.refresh()
            if selectedFilmID == nil { selectedFilmID = store.storyboards.first?.id }
        }
        // What the other device did: on the way back to the app, and every so
        // often while the studio is open.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { store.refresh() }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                store.refresh()
            }
        }
        .onChange(of: selectedFilmID) { _, _ in
            selectedShotID = nil
            inspecting = .film
            projector.reset()
        }
        .onChange(of: selectedShotID) { _, id in
            inspecting = id == nil ? .film : .shot
        }
    }
}

private struct EmptyStage: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "film.stack")
                .font(.system(size: 44, weight: .thin))
            Text("No film selected")
                .font(.title3)
            Text("A film is a list of shots. Each one renders on its own, so the ones that work can be kept while the rest are redone.")
                .font(.callout)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Library

private struct FilmLibrary: View {

    @Binding var selection: UUID?
    var onCleanUpFile: () -> Void
    @ObservedObject private var store = StoryboardStore.shared
    @State private var newTitle = ""
    @State private var showingShowcase = false

    var body: some View {
        List(selection: $selection) {
            Section("Films") {
                ForEach(store.storyboards) { film in
                    FilmRow(film: film)
                        .tag(film.id)
                        .contextMenu {
                            Button("Delete", role: .destructive) {
                                if selection == film.id { selection = nil }
                                store.delete(film)
                            }
                        }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                // Restoring an existing video is half of what this room is for,
                // and it was reachable only from a submenu behind a toolbar icon
                // — so somebody who came here to clean up a home movie had to
                // make a film first to find it.
                Button {
                    onCleanUpFile()
                } label: {
                    Label("Clean up a video…", systemImage: "wand.and.sparkles")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.small)
                .help("Upscale, de-grain, de-interlace, denoise, color and smooth any video file")

                Button {
                    showingShowcase = true
                } label: {
                    Label("See what each tool does", systemImage: "sparkles.rectangle.stack")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.small)
                .buttonStyle(.borderless)
                .sheet(isPresented: $showingShowcase) {
                    ModelShowcaseView()
                }

                HStack(spacing: 6) {
                    TextField("New film", text: $newTitle)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(create)
                    Button {
                        create()
                    } label: {
                        Image(systemName: "plus")
                    }
                    .disabled(newTitle.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(10)
            .background(.bar)
        }
    }

    private func create() {
        let title = newTitle.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return }
        selection = store.create(title: title).id
        newTitle = ""
    }
}

private struct FilmRow: View {
    let film: Storyboard
    @ObservedObject private var store = StoryboardStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(film.title)
                .lineLimit(1)
            HStack(spacing: 5) {
                if store.run?.storyboardID == film.id {
                    Image(systemName: "record.circle")
                        .foregroundStyle(.red)
                        .symbolEffect(.pulse)
                }
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private var summary: String {
        guard !film.segments.isEmpty else { return "No shots yet" }
        return "\(film.readyCount)/\(film.segments.count) shots · \(FilmTime.short(film.totalDuration))"
    }
}

// MARK: - Stage: player, transport, timeline, render bar

private struct FilmStage: View {

    let film: Storyboard
    @Binding var selectedShotID: UUID?
    @ObservedObject var projector: FilmProjector
    @Binding var note: String?

    @ObservedObject private var store = StoryboardStore.shared
    @State private var exporting = false
    /// What the clean-up pipeline is being pointed at, if anything.
    @State private var cleaning: CleanupTarget?
    @State private var importingVideo = false

    /// A clip to run through the restoration pipeline, and what to do with the
    /// result. One type rather than a boolean plus three optionals, so the
    /// sheet cannot be presented without knowing which of the three it is.
    struct CleanupTarget: Identifiable {
        let id = UUID()
        let url: URL
        /// The shot to replace, when cleaning one shot of the film rather than
        /// the whole cut or a file from elsewhere.
        let shotID: UUID?
    }

    /// Changes whenever a shot's clip changes, which is exactly when the cut
    /// needs rebuilding — and never when someone is only editing text.
    private var cutSignature: String {
        film.segments.map { "\($0.id.uuidString):\($0.clipFilename ?? "-")" }.joined(separator: "|")
    }

    var body: some View {
        VStack(spacing: 0) {
            player
            transport
            failureBanner
            Divider()
            FilmTimeline(
                film: film,
                selectedShotID: $selectedShotID,
                projector: projector
            )
            if store.run?.storyboardID == film.id {
                Divider()
                RenderStatusBar(film: film)
            }
        }
        .task(id: cutSignature) {
            await projector.load(film)
        }
        .toolbar {
            ToolbarItemGroup {
                Button {
                    if store.generating == nil {
                        store.beginGenerate(film)
                    } else {
                        store.cancel()
                    }
                } label: {
                    Label(
                        store.generating == nil ? "Render" : "Stop",
                        systemImage: store.generating == nil ? "play.rectangle.fill" : "stop.fill"
                    )
                }
                .disabled(film.segments.isEmpty)
                .help(store.generating == nil ? "Renders every shot that doesn't have a clip" : "Stops after the current shot")

                Menu {
                    Button("Clean up this shot…") { cleanSelectedShot() }
                        .disabled(selectedShot?.isReady != true)
                    Button("Clean up the whole film…") { cleanWholeFilm() }
                        .disabled(!film.isAssemblable)
                    Divider()
                    Button("Clean up a video file…") { importingVideo = true }
                } label: {
                    Label("Clean up", systemImage: "wand.and.sparkles")
                } primaryAction: {
                    if selectedShot?.isReady == true { cleanSelectedShot() } else { cleanWholeFilm() }
                }
                .disabled(exporting || store.generating != nil)
                .help("Upscale, de-grain, de-interlace, denoise, colour and smooth — stacked in one pass")

                Button {
                    export()
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .disabled(!film.isAssemblable || exporting)
                .help("Writes the current cut out as one file")
            }
        }
        .sheet(item: $cleaning) { target in
            VideoPipelineSheet(source: target.url) { finished in
                adopt(finished, for: target)
            }
        }
        .fileImporter(
            isPresented: $importingVideo,
            allowedContentTypes: [.movie, .video],
            allowsMultipleSelection: false
        ) { result in
            guard let url = try? result.get().first else { return }
            // A file from elsewhere is copied in first: the pipeline reads it
            // repeatedly and a security-scoped URL is only good for as long as
            // the picker's grant lasts.
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("import-\(UUID().uuidString).\(url.pathExtension)")
            guard (try? FileManager.default.copyItem(at: url, to: copy)) != nil else { return }
            cleaning = CleanupTarget(url: copy, shotID: nil)
        }
    }

    private var selectedShot: StoryboardSegment? {
        guard let selectedShotID else { return nil }
        return film.segments.first { $0.id == selectedShotID }
    }

    private func cleanSelectedShot() {
        guard let shot = selectedShot, let url = store.clipURL(for: shot, in: film) else { return }
        cleaning = CleanupTarget(url: url, shotID: shot.id)
    }

    private func cleanWholeFilm() {
        exporting = true
        note = "Assembling the cut…"
        Task {
            defer { exporting = false }
            do {
                let url = try await store.assemble(film)
                note = nil
                cleaning = CleanupTarget(url: url, shotID: nil)
            } catch {
                note = error.localizedDescription
            }
        }
    }

    /// Takes the pipeline's output back.
    ///
    /// A cleaned shot replaces the shot's clip under a NEW filename rather than
    /// overwriting the old one: the player keys its rebuild on the filename, so
    /// writing the same path would leave it showing the version from before the
    /// clean-up until something else forced a reload.
    private func adopt(_ finished: URL, for target: CleanupTarget) {
        guard let shotID = target.shotID,
              var shot = film.segments.first(where: { $0.id == shotID }) else {
            note = "Cleaned up — saved as \(finished.lastPathComponent)"
            #if os(macOS)
            NSWorkspace.shared.activateFileViewerSelecting([finished])
            #endif
            return
        }
        let take = ShotTake(
            filename: "shot-\(shotID.uuidString)-clean-\(UUID().uuidString.prefix(8)).mp4",
            engine: "Cleaned up",
            prompt: shot.prompt
        )
        let destination = store.folder(for: film).appendingPathComponent(take.filename)
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: finished, to: destination)
        } catch {
            note = error.localizedDescription
            return
        }
        // Kept alongside the render it came from rather than replacing it: a
        // clean-up can overdo it, and the version before is the only honest
        // way to tell.
        var takes = shot.takes
        takes.append(take)
        shot.takes = takes
        shot.clipFilename = take.filename
        shot.state = .ready
        var updated = film
        updated.replace(shot)
        store.update(updated)
        note = "Cleaned up shot \((film.segments.firstIndex { $0.id == shotID } ?? 0) + 1)."
    }

    // MARK: Player

    private var player: some View {
        ZStack {
            Color.black
            if projector.hasCut {
                FilmPlayerLayer(player: projector.player)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "film")
                        .font(.system(size: 34, weight: .thin))
                    Text(film.segments.isEmpty
                         ? "Add some shots to get started."
                         : "Nothing has been rendered yet.")
                        .font(.callout)
                }
                .foregroundStyle(.white.opacity(0.4))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .layoutPriority(1)
    }

    private var transport: some View {
        HStack(spacing: 12) {
            Button {
                projector.togglePlay()
            } label: {
                Image(systemName: projector.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 22)
            }
            .buttonStyle(.plain)
            .disabled(!projector.hasCut)
            .keyboardShortcut(.space, modifiers: [])

            Text(FilmTime.clock(projector.playhead))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)

            Slider(
                value: Binding(
                    get: { projector.playhead },
                    set: { projector.scrub(to: $0) }
                ),
                in: 0...max(0.01, projector.duration)
            )
            .disabled(!projector.hasCut)

            Text(FilmTime.clock(projector.duration))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)

            // Shots carry sound now — the generator's, and the narration laid
            // over it — so there has to be a way to turn it down without
            // turning the whole machine down.
            Button {
                projector.toggleMute()
            } label: {
                Image(systemName: projector.volumeSymbol)
                    .frame(width: 16)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(projector.isMuted ? "Unmute" : "Mute")

            Slider(
                value: Binding(
                    get: { Double(projector.volume) },
                    set: { projector.setVolume(Float($0)) }
                ),
                in: 0...1
            )
            .frame(width: 80)
            .help("Volume")

            if let note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    /// The last failure, which used to vanish with the thing that reported it.
    ///
    /// A render error was only ever shown inside the progress bar, and the
    /// progress bar is drawn only while a run is in flight — so a shot that
    /// failed cleared the run, took the bar with it, and left a red border on a
    /// timeline card with no way to find out what happened.
    @ViewBuilder
    private var failureBanner: some View {
        if let error = store.lastError {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(error)
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button {
                    store.clearError()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.orange.opacity(0.12))
        }
    }

    private func export() {
        exporting = true
        note = "Exporting…"
        Task {
            defer { exporting = false }
            do {
                let url = try await store.assemble(film)
                note = "Exported to \(url.lastPathComponent)"
                #if os(macOS)
                NSWorkspace.shared.activateFileViewerSelecting([url])
                #endif
            } catch {
                note = error.localizedDescription
            }
        }
    }
}

// MARK: - Timeline

private struct FilmTimeline: View {

    let film: Storyboard
    @Binding var selectedShotID: UUID?
    @ObservedObject var projector: FilmProjector

    @ObservedObject private var store = StoryboardStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Timeline")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    var updated = film
                    updated.segments.append(StoryboardSegment(description: ""))
                    store.update(updated)
                    selectedShotID = updated.segments.last?.id
                } label: {
                    Label("Add shot", systemImage: "plus")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)

            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(Array(film.segments.enumerated()), id: \.element.id) { index, shot in
                        TimelineShot(
                            index: index + 1,
                            shot: shot,
                            film: film,
                            isSelected: selectedShotID == shot.id,
                            isPlaying: projector.shotUnderPlayhead == shot.id
                        )
                        .onTapGesture {
                            selectedShotID = shot.id
                            projector.seek(toShot: shot.id)
                        }
                        .contextMenu {
                            Button(shot.isReady ? "Re-render this shot" : "Render this shot") {
                                store.beginGenerate(film, only: shot.id)
                            }
                            .disabled(store.generating != nil || shot.description.trimmingCharacters(in: .whitespaces).isEmpty)
                            Divider()
                            Button("Duplicate") { duplicate(shot) }
                            Button("Delete", role: .destructive) { delete(shot) }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(height: 148)
    }

    private func duplicate(_ shot: StoryboardSegment) {
        guard let index = film.segments.firstIndex(where: { $0.id == shot.id }) else { return }
        var copy = shot
        copy.id = UUID()
        copy.clipFilename = nil
        copy.state = .draft
        copy.failureReason = nil
        var updated = film
        updated.segments.insert(copy, at: index + 1)
        store.update(updated)
    }

    private func delete(_ shot: StoryboardSegment) {
        var updated = film
        updated.segments.removeAll { $0.id == shot.id }
        store.update(updated)
        if selectedShotID == shot.id { selectedShotID = nil }
    }
}

private struct TimelineShot: View {

    let index: Int
    let shot: StoryboardSegment
    let film: Storyboard
    let isSelected: Bool
    let isPlaying: Bool

    @ObservedObject private var store = StoryboardStore.shared
    @StateObject private var poster = PosterFrame()

    /// Width tracks duration, so the strip reads as time rather than as a row
    /// of equal boxes — a four-second shot should look like twice a two.
    private var width: CGFloat {
        min(210, max(92, 52 * CGFloat(shot.duration)))
    }

    private var isRendering: Bool { store.generating == shot.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 7)
                    .fill(Color.black.opacity(0.85))

                if let image = poster.image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                }

                if isRendering {
                    renderingOverlay
                } else if !shot.isReady {
                    Image(systemName: stateSymbol)
                        .font(.system(size: 17, weight: .light))
                        .foregroundStyle(.white.opacity(0.5))
                }

                VStack {
                    HStack {
                        Text("\(index)")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(.black.opacity(0.55)))
                        Spacer()
                        Text(FilmTime.short(shot.duration))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(.black.opacity(0.55)))
                    }
                    Spacer()
                }
                .padding(5)
            }
            .frame(width: width, height: 84)
            .overlay {
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(border, lineWidth: isSelected || isPlaying ? 2 : 1)
            }

            Text(shot.description.isEmpty ? String(localized: "Untitled shot") : shot.description)
                .font(.system(size: 11))
                .foregroundStyle(shot.description.isEmpty ? .secondary : .primary)
                .lineLimit(2)
                .frame(width: width, alignment: .leading)
        }
        .contentShape(Rectangle())
        .task(id: shot.clipFilename) {
            await poster.load(store.clipURL(for: shot, in: film), ready: shot.isReady)
        }
        .animation(.easeInOut(duration: 0.2), value: isPlaying)
    }

    private var border: Color {
        if isSelected { return .accentColor }
        if isPlaying { return .white.opacity(0.75) }
        if shot.state == .failed { return .red.opacity(0.6) }
        return .primary.opacity(0.12)
    }

    private var stateSymbol: String {
        switch shot.state {
        case .failed: return "exclamationmark.triangle"
        case .queued: return "clock"
        default: return "rectangle.dashed"
        }
    }

    /// The shot's own progress, drawn on the shot. A render bar somewhere else
    /// tells you something is happening; this tells you to which shot.
    private var renderingOverlay: some View {
        VStack(spacing: 5) {
            ProgressView(value: store.progress?.fractionCompleted ?? 0)
                .progressViewStyle(.linear)
                .tint(.white)
                .frame(width: width - 22)
            Text(shotStatus)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7).fill(.black.opacity(0.55)))
    }

    private var shotStatus: String {
        if let remaining = store.currentShotRemaining {
            return "\(DrawThingsProgress.format(remaining)) left"
        }
        return store.progress?.stage.label ?? "Rendering"
    }
}

/// One poster frame, fetched once per clip.
@MainActor
private final class PosterFrame: ObservableObject {
    @Published private(set) var image: CGImage?

    func load(_ url: URL?, ready: Bool) async {
        guard ready, let url, await FilmLibraryStorage.downloaded(url, timeout: 180) else {
            image = nil
            return
        }
        image = await StoryboardAssembler.posterFrame(of: url)
    }
}

// MARK: - Render status

private struct RenderStatusBar: View {

    let film: Storyboard
    @ObservedObject private var store = StoryboardStore.shared
    /// Estimates are arithmetic on a start time, so they only move if something
    /// asks them to. A second is finer than anyone reads them anyway.
    @State private var tick = Date()
    private let clock = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var currentShotIndex: Int? {
        guard let current = store.run?.current else { return nil }
        return film.segments.firstIndex { $0.id == current }.map { $0 + 1 }
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                ProgressView(value: store.runFraction)
                    .progressViewStyle(.linear)

                Text(overall)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .fixedSize()

                Button("Stop") { store.cancel() }
                    .controlSize(.small)
            }

            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if let error = store.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red.opacity(0.8))
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.bar)
        .onReceive(clock) { tick = $0 }
        .id(tick)
    }

    private var overall: String {
        guard let run = store.run else { return "" }
        let count = "\(min(run.completed + 1, run.total)) of \(run.total)"
        guard let remaining = store.runRemaining else { return count }
        return "\(count) · \(DrawThingsProgress.format(remaining)) left"
    }

    private var detail: String {
        var parts: [String] = []
        if let index = currentShotIndex { parts.append("Shot \(index)") }
        if let progress = store.progress { parts.append(progress.statusText) }
        return parts.isEmpty ? "Starting…" : parts.joined(separator: " · ")
    }
}

// MARK: - Inspectors

/// A field for prose.
///
/// The inspector used a `Form`, which puts the label on the left and pushes the
/// value into a narrow right-hand column — so "the camera follows the gryphon
/// almost as if it is another bird" came out as three clipped lines ending in
/// "as if it is an". A shot description is a paragraph, not a setting, and it
/// gets the width of the pane and room to grow.
private struct ProseField: View {

    let title: String
    let placeholder: String
    @Binding var text: String
    var minHeight: CGFloat = 76

    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 7)
                    .fill(.quaternary.opacity(0.5))

                if text.isEmpty {
                    Text(placeholder)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 9)
                        .allowsHitTesting(false)
                }

                // TextEditor rather than a TextField with `axis: .vertical`: a
                // vertical TextField grows without bound and never scrolls, so a
                // long description pushes everything below it off the pane.
                TextEditor(text: $text)
                    .focused($focused)
                    .font(.system(size: 13))
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
            }
            .frame(minHeight: minHeight, maxHeight: minHeight * 2.4)
            .overlay {
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(
                        focused ? Color.accentColor : .primary.opacity(0.12),
                        lineWidth: focused ? 2 : 1
                    )
            }
        }
    }
}

private struct ShotInspector: View {

    let film: Storyboard
    let shot: StoryboardSegment

    @ObservedObject private var store = StoryboardStore.shared
    @State private var importing = false

    private var index: Int {
        (film.segments.firstIndex { $0.id == shot.id } ?? 0) + 1
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Shot \(index)")
                    .font(.headline)

                ProseField(
                    title: "What's in the shot",
                    placeholder: "A gryphon flying over the setting sun behind a mountain range",
                    text: text(\.description),
                    minHeight: 92
                )
                ProseField(
                    title: "What moves, or how the camera moves",
                    placeholder: "The camera follows the gryphon, drifting slowly right",
                    text: text(\.action)
                )
                ProseField(
                    title: "Narration",
                    placeholder: "Spoken over the shot. Optional.",
                    text: text(\.narration),
                    minHeight: 62
                )

                // The voice belongs beside the line it reads. Previewing here
                // uses this shot's own words rather than a stock sentence,
                // which is the only way to judge whether a voice suits it.
                if film.narrationMode == .spoken {
                    NarrationVoiceControl(
                        sample: shot.narration.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? "The gryphon turned once, and the valley opened up beneath it."
                            : shot.narration
                    )

                    if !shot.narration.trimmingCharacters(in: .whitespaces).isEmpty {
                        Button {
                            Task { await store.narrate(film, only: shot.id) }
                        } label: {
                            Label("Re-record this line", systemImage: "waveform")
                        }
                        .controlSize(.small)
                        .disabled(store.generating != nil)
                    }
                }

                group("Length") {
                    LabeledContent("Frames") {
                        Picker("", selection: number(\.frames)) {
                            ForEach([17, 33, 49, 65, 81], id: \.self) { Text("\($0)").tag($0) }
                        }
                        .labelsHidden()
                        .frame(width: 92)
                    }
                    LabeledContent("Frame rate") {
                        Picker("", selection: number(\.framesPerSecond)) {
                            ForEach([8, 12, 16, 24], id: \.self) { Text("\($0) fps").tag($0) }
                        }
                        .labelsHidden()
                        .frame(width: 92)
                    }
                    LabeledContent("Duration", value: FilmTime.short(shot.duration))
                        .foregroundStyle(.secondary)
                }

                group("Takes") {
                    if shot.takes.count <= 1 {
                        Text("Every render is kept from now on. A clip you already have elsewhere can be brought in as a take.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button {
                        importing = true
                    } label: {
                        Label("Add a take from a file…", systemImage: "square.and.arrow.down")
                    }
                    .controlSize(.small)
                }

                if shot.takes.count > 1 {
                    group("Renders") {
                        Text("Every render is kept. Pick the one that goes in the film.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(Array(shot.takes.enumerated().reversed()), id: \.element.id) { index, take in
                            TakeRow(
                                take: take,
                                number: index + 1,
                                isCurrent: take.filename == shot.clipFilename,
                                url: store.url(of: take, in: film)
                            ) {
                                store.select(take: take, of: shot.id, in: film)
                            } discard: {
                                store.discard(take: take, of: shot.id, in: film)
                            }
                        }
                    }
                }

                group("Seed") {
                    // A shot someone likes is worth being able to vary on
                    // purpose rather than losing to the next random draw.
                    TextField("Random", text: seedText)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                    Text("Leave blank for a new random seed each render.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Button {
                    store.beginGenerate(film, only: shot.id)
                } label: {
                    Label(shot.isReady ? "Re-render this shot" : "Render this shot",
                          systemImage: "arrow.trianglehead.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(store.generating != nil
                          || shot.description.trimmingCharacters(in: .whitespaces).isEmpty)

                if let reason = shot.failureReason {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(16)
        }
        .fileImporter(
            isPresented: $importing,
            allowedContentTypes: [.movie, .video],
            allowsMultipleSelection: false
        ) { result in
            guard let url = try? result.get().first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            store.importTake(from: url, into: shot.id, of: film)
        }
    }

    @ViewBuilder
    private func group<Content: View>(
        _ title: String, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
    }

    // MARK: Bindings that write straight through to the store

    private func text(_ path: WritableKeyPath<StoryboardSegment, String>) -> Binding<String> {
        Binding(
            get: { shot[keyPath: path] },
            set: { value in
                var updated = shot
                updated[keyPath: path] = value
                var board = film
                board.replace(updated)
                store.update(board)
            }
        )
    }

    private func number(_ path: WritableKeyPath<StoryboardSegment, Int>) -> Binding<Int> {
        Binding(
            get: { shot[keyPath: path] },
            set: { value in
                var updated = shot
                updated[keyPath: path] = value
                var board = film
                board.replace(updated)
                store.update(board)
            }
        )
    }

    private var seedText: Binding<String> {
        Binding(
            get: { shot.seed.map(String.init) ?? "" },
            set: { value in
                var updated = shot
                updated.seed = Int(value.trimmingCharacters(in: .whitespaces))
                var board = film
                board.replace(updated)
                store.update(board)
            }
        )
    }
}

/// One render in the takes list.
private struct TakeRow: View {

    let take: ShotTake
    let number: Int
    let isCurrent: Bool
    let url: URL
    let choose: () -> Void
    let discard: () -> Void

    @StateObject private var poster = PosterFrame()

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.85))
                    if let image = poster.image {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    }
                }
                .frame(width: 54, height: 34)
                .overlay {
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(
                            isCurrent ? Color.accentColor : .primary.opacity(0.12),
                            lineWidth: isCurrent ? 2 : 1
                        )
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(take.label(number: number))
                        .font(.caption.weight(isCurrent ? .semibold : .regular))
                    Text(take.createdAt == .distantPast
                         ? "Before takes were kept"
                         : take.createdAt.formatted(date: .omitted, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)

                if isCurrent {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.accentColor)
                        .font(.caption)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Put this one in the film", action: choose)
            Divider()
            Button("Delete this take", role: .destructive, action: discard)
        }
        .task(id: take.filename) { await poster.load(url, ready: true) }
    }
}

private struct FilmInspector: View {

    let film: Storyboard
    @Binding var note: String?

    @ObservedObject private var store = StoryboardStore.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ProseField(
                    title: "Premise",
                    placeholder: "What is this film about?",
                    text: premise,
                    minHeight: 110
                )

                // Drafting goes through the chat rather than through a second
                // model path of its own: every text call in Ari is streaming and
                // provider-specific, and a parallel one-shot path would be a
                // second place for provider behaviour to drift.
                VStack(alignment: .leading, spacing: 6) {
                    Button("Copy the drafting prompt", action: copyInstruction)
                        .disabled(film.premise.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Paste a shot list", action: pasteShots)
                    Text("Ask Ari the copied question in any conversation, then paste its answer back here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Divider()

                VStack(alignment: .leading, spacing: 7) {
                    Text("Rendered by")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Picker("", selection: engine) {
                        ForEach(FilmEngine.allCases) { option in
                            Text(option == .followsChat
                                 ? FilmEngineResolver.description(of: .followsChat)
                                 : option.label)
                                .tag(option)
                        }
                    }
                    .labelsHidden()
                    // The model inside the engine. A film's Draw Things
                    // checkpoint used to be fixed at creation with no way back.
                    let models = FilmModelCatalog.choices(for: film.engine)
                    if models.count > 1 {
                        Picker("", selection: engineModel(among: models)) {
                            ForEach(models) { model in
                                Text(model.name).tag(model.id)
                            }
                        }
                        .labelsHidden()
                    } else if models.isEmpty,
                              FilmEngineResolver.resolve(film.engine) == .comfyUI {
                        Text("No ComfyUI video workflows yet — import one under Settings › Self-Hosted.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if models.isEmpty,
                              FilmEngineResolver.resolve(film.engine) == .drawThings {
                        Text("No Draw Things models found — open Draw Things, or check the server address in Settings.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text(engineNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Toggle("Carry each shot's last frame into the next", isOn: continuous)
                    .help("Makes the shots read as one film rather than as separate clips.")

                Divider()

                VStack(alignment: .leading, spacing: 7) {
                    Text("Narration")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Picker("", selection: narration) {
                        ForEach(FilmNarrationMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .labelsHidden()
                    Text(film.narrationMode.explanation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    // Said plainly rather than left to be discovered by
                    // rendering a shot and hearing nothing.
                    if film.narrationMode == .prompted,
                       !FilmEngineResolver.resolve(film.engine).speaksFromPrompt {
                        Label(
                            "\(FilmEngineResolver.resolve(film.engine).label) doesn't take spoken direction — the line will be ignored. Choose \"Spoken by Ari\" to hear it.",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    }

                    if film.narrationMode == .spoken {
                        Divider()
                        // Choosing who reads the line belongs beside the line,
                        // not in another window. Same defaults as the Settings
                        // page, so the two cannot disagree.
                        NarrationVoiceControl(
                            sample: film.segments.first(where: {
                                !$0.narration.trimmingCharacters(in: .whitespaces).isEmpty
                            })?.narration ?? "The gryphon turned once, and the valley opened up beneath it."
                        )

                        if film.hasNarration {
                            Button {
                                Task { await store.narrate(film) }
                            } label: {
                                Label("Re-record the narration", systemImage: "waveform")
                            }
                            .help("Speaks every shot's line again — after editing one, or choosing a different voice.")
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 5) {
                    LabeledContent("Shots", value: "\(film.segments.count)")
                    LabeledContent("Rendered", value: "\(film.readyCount)")
                    LabeledContent("Length", value: FilmTime.short(film.totalDuration))
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            .padding(16)
        }
    }

    private var engineNote: String {
        let resolved = FilmEngineResolver.resolve(film.engine)
        if resolved == .drawThings {
            return String(localized: "Draw Things renders locally, and takes the frame count and rate above literally.")
        }
        if resolved == .comfyUI {
            return String(localized: "ComfyUI renders on your own server with the video workflow chosen above. The workflow sets each clip's length and size.")
        }
        return String(localized: "\(resolved.label) renders in the cloud with your own API key, and takes each shot's length in whole seconds.")
    }

    private var engine: Binding<FilmEngine> {
        Binding(
            get: { film.engine },
            set: { value in
                var updated = film
                updated.engine = value
                // A model from the previous engine means nothing to the new
                // one, so it goes rather than being sent somewhere it will be
                // rejected.
                updated.engineModel = nil
                store.update(updated)
            }
        )
    }

    private func engineModel(among models: [FilmModelCatalog.Choice]) -> Binding<String> {
        Binding(
            get: {
                // Only a value that is actually in this engine's list. A film
                // created against Draw Things carries a checkpoint name in
                // `modelFile`, and handing that to a Picker full of Veo models
                // selects nothing at all — which is why the control came up
                // blank rather than showing a sensible default.
                let candidates = [film.engineModel, film.modelFile]
                for candidate in candidates {
                    if let candidate, models.contains(where: { $0.id == candidate }) {
                        return candidate
                    }
                }
                return models.first?.id ?? ""
            },
            set: { value in
                var updated = film
                updated.engineModel = value
                store.update(updated)
            }
        )
    }

    private var premise: Binding<String> {
        Binding(
            get: { film.premise },
            set: { value in
                var updated = film
                updated.premise = value
                store.update(updated)
            }
        )
    }

    private var narration: Binding<FilmNarrationMode> {
        Binding(
            get: { film.narrationMode },
            set: { value in
                var updated = film
                updated.narrationMode = value
                store.update(updated)
                // Choosing "spoken" with lines already written should produce
                // the voice-over, not wait for the next render of the picture.
                if value == .spoken, updated.hasNarration {
                    Task { await store.narrate(updated) }
                }
            }
        )
    }

    private var continuous: Binding<Bool> {
        Binding(
            get: { film.continuous },
            set: { value in
                var updated = film
                updated.continuous = value
                store.update(updated)
            }
        )
    }

    private func copyInstruction() {
        let instruction = StoryboardDrafter.instruction(premise: film.premise, shots: 6)
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(instruction, forType: .string)
        #else
        UIPasteboard.general.string = instruction
        #endif
        note = "Copied. Ask Ari that in a conversation, then paste the answer back."
    }

    private func pasteShots() {
        #if os(macOS)
        let pasted = NSPasteboard.general.string(forType: .string) ?? ""
        #else
        let pasted = UIPasteboard.general.string ?? ""
        #endif
        let shots = StoryboardDrafter.parse(pasted)
        guard !shots.isEmpty else {
            note = "Couldn't find a shot list in what was pasted. It should be the JSON array the model replied with."
            return
        }
        var updated = film
        updated.segments.append(contentsOf: shots)
        store.update(updated)
        note = "Added \(shots.count) shots."
    }
}

// MARK: - Player surface

/// The cut, on an `AVPlayerLayer`.
///
/// AVKit's `VideoPlayer` would be one line, and it crashed the app on open:
/// instantiating its representable's generic metadata hit a `getSuperclassMetadata`
/// fatal error inside `_AVKit_SwiftUI`, which is unrecoverable and takes the
/// process with it. Nothing here needed AVKit anyway — the transport row below
/// the player is Ari's own, so the only thing `VideoPlayer` was contributing was
/// a second set of controls the studio deliberately does not show.
private struct FilmPlayerLayer {
    let player: AVPlayer
}

#if os(macOS)
extension FilmPlayerLayer: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        view.layer = layer
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view.layer as? AVPlayerLayer)?.player = player
    }
}
#else
extension FilmPlayerLayer: UIViewRepresentable {
    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        view.backgroundColor = .black
        return view
    }

    func updateUIView(_ view: PlayerView, context: Context) {
        view.playerLayer.player = player
    }
}
#endif

// MARK: - Projector

/// Plays the current cut, and knows which shot the playhead is inside.
///
/// The cut is an `AVComposition` built in memory rather than an exported file,
/// so re-rendering one shot updates what the player shows without anyone
/// waiting on an export — which is the difference between an editor and a
/// preview.
@MainActor
final class FilmProjector: ObservableObject {

    @Published private(set) var isPlaying = false
    @Published private(set) var playhead: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var hasCut = false
    @Published private(set) var shotUnderPlayhead: UUID?

    let player = AVPlayer()

    /// Remembered across films and launches: someone who turned the sound down
    /// meant it, and a player that comes back at full volume every time is one
    /// they have to keep correcting.
    @Published private(set) var volume: Float = {
        let stored = UserDefaults.standard.object(forKey: volumeKey) as? Float
        return stored ?? 1
    }()
    @Published private(set) var isMuted = false

    private static let volumeKey = "FilmStudio_Volume"

    var volumeSymbol: String {
        if isMuted || volume == 0 { return "speaker.slash.fill" }
        if volume < 0.34 { return "speaker.fill" }
        if volume < 0.67 { return "speaker.wave.1.fill" }
        return "speaker.wave.2.fill"
    }

    func setVolume(_ value: Float) {
        volume = min(1, max(0, value))
        // Moving the slider off zero is itself an unmute; leaving someone
        // dragging a live slider against a muted player is a puzzle.
        if volume > 0 { isMuted = false }
        applyVolume()
        UserDefaults.standard.set(volume, forKey: Self.volumeKey)
    }

    func toggleMute() {
        isMuted.toggle()
        applyVolume()
    }

    private func applyVolume() {
        player.volume = isMuted ? 0 : volume
        player.isMuted = isMuted
    }

    private var ranges: [(id: UUID, range: CMTimeRange)] = []
    private var observer: Any?

    init() {
        player.volume = volume
        observer = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.playhead = time.seconds.isFinite ? time.seconds : 0
                self.shotUnderPlayhead = self.ranges.first { $0.range.containsTime(time) }?.id
            }
        }
    }

    deinit {
        if let observer { player.removeTimeObserver(observer) }
    }

    func reset() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        hasCut = false
        ranges = []
        duration = 0
        playhead = 0
        shotUnderPlayhead = nil
    }

    func load(_ film: Storyboard) async {
        let store = StoryboardStore.shared
        var clips: [UUID: URL] = [:]
        var narrations: [UUID: URL] = [:]
        for segment in film.segments {
            if let url = store.clipURL(for: segment, in: film) { clips[segment.id] = url }
            if film.narrationMode == .spoken,
               let url = store.narrationURL(for: segment, in: film) {
                narrations[segment.id] = url
            }
        }

        await FilmLibraryStorage.downloadAll(Array(clips.values) + Array(narrations.values), timeout: 300)
        guard let cut = try? await StoryboardAssembler.compose(
            film, clips: clips, narrations: narrations
        ) else {
            reset()
            return
        }

        // Keep the playhead where it was across a rebuild: re-rendering shot
        // four should not throw you back to the top of the film.
        let resume = min(playhead, cut.duration.seconds)
        ranges = cut.ranges
        duration = cut.duration.seconds
        hasCut = true
        player.replaceCurrentItem(with: AVPlayerItem(asset: cut.composition))
        await player.seek(
            to: CMTime(seconds: resume, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
        if isPlaying { player.play() }
    }

    func togglePlay() {
        guard hasCut else { return }
        if isPlaying {
            player.pause()
        } else {
            // Restart from the top when the last play ran to the end, rather
            // than appearing to do nothing.
            if duration > 0, playhead >= duration - 0.05 {
                player.seek(to: .zero)
            }
            player.play()
        }
        isPlaying.toggle()
    }

    func scrub(to seconds: Double) {
        guard hasCut else { return }
        playhead = seconds
        player.seek(
            to: CMTime(seconds: seconds, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    func seek(toShot id: UUID) {
        guard let entry = ranges.first(where: { $0.id == id }) else { return }
        scrub(to: entry.range.start.seconds)
    }
}

// MARK: - Time

enum FilmTime {

    /// "4.2s" / "1m 04s" — for durations read at a glance.
    static func short(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0s" }
        if seconds < 60 { return String(format: "%.1fs", seconds) }
        return String(format: "%dm %02ds", Int(seconds) / 60, Int(seconds) % 60)
    }

    /// "0:04" — for a playhead, where the digits must not jump about.
    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
