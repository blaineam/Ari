//
//  ModelShowcaseView.swift
//  Ari
//
//  A before/after for every photo and film model.
//

import SwiftUI
import AVKit

struct ModelShowcaseView: View {

    @ObservedObject private var showcase = ModelShowcase.shared
    @ObservedObject private var models = MediaModelStore.shared
    @Environment(\.dismiss) private var dismiss

    /// Only what Run All would still run: a demo that already has a result
    /// needs no model, whether or not its model is on this device.
    private var remainingDownload: Int {
        _ = models.installedRevision
        let pending = ShowcaseDemo.all.filter { demo in
            switch showcase.outcomes[demo.id] {
            case .done: return false
            default: return true
            }
        }
        return showcase.downloadMegabytes(for: pending)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 28) {
                    Text("Every result below was made on this device, from public-domain pictures that ship with Ari. Where a sample had nothing to fix, the flaw was added first — the untouched original is there to compare against.")
                        .font(.callout)
                        .foregroundStyle(.secondary)

                    ForEach(ShowcaseDemo.all) { demo in
                        ShowcaseCard(demo: demo)
                    }
                }
                .padding()
                .frame(maxWidth: 900)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle(Text("What each tool does"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await showcase.runEverything() }
                    } label: {
                        if remainingDownload > 0 {
                            Text("Run All (\(remainingDownload) MB)")
                        } else {
                            Text("Run All")
                        }
                    }
                    .disabled(showcase.running != nil)
                    .help(remainingDownload > 0
                          ? "Downloads the models that aren't on this device yet, then runs every example"
                          : "Runs every example that hasn't been run")
                }
            }
            .task {
                // The automatic part: whatever can run without a download does.
                // `-AriShowcaseRunAll` runs everything, downloads included — for
                // producing the website's before/afters unattended.
                if ProcessInfo.processInfo.arguments.contains("-AriShowcaseRunAll") {
                    await showcase.runEverything()
                } else {
                    await showcase.runWhatIsReady()
                }
            }
        }
    }
}

private struct ShowcaseCard: View {

    let demo: ShowcaseDemo
    @ObservedObject private var showcase = ModelShowcase.shared
    @ObservedObject private var models = MediaModelStore.shared

    @State private var original: CGImage?
    @State private var input: CGImage?
    @State private var output: CGImage?
    @State private var comparing = Comparison.input

    enum Comparison: Hashable { case input, original }

    private var outcome: ModelShowcase.Outcome? { showcase.outcomes[demo.id] }
    private var isRunning: Bool { showcase.running == demo.id }
    private var isQueued: Bool { showcase.queued.contains(demo.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(demo.title).font(.title3.weight(.semibold))
                    Text(demo.models.map(\.displayName).joined(separator: " + "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                status
            }

            Text(demo.detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if demo.isFilm {
                filmComparison
            } else {
                pictureComparison
            }

            Text(demo.credit)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .task(id: demo.id) {
            guard !demo.isFilm else { return }
            let pair = await Task.detached(priority: .utility) {
                (ShowcaseMedia.original(for: demo), ShowcaseMedia.input(for: demo))
            }.value
            original = pair.0
            input = pair.1
        }
        .task(id: outcome) {
            guard case .done(let url, _) = outcome, !demo.isFilm else {
                output = nil
                return
            }
            output = await Task.detached(priority: .utility) { ShowcaseMedia.load(url) }.value
        }
    }

    // MARK: Pictures

    @ViewBuilder
    private var pictureComparison: some View {
        let hasFault = demo.fault != .asIs
        let before = comparing == .original ? original : input

        if hasFault {
            Picker("Compare with", selection: $comparing) {
                Text("Given to the model").tag(Comparison.input)
                Text("Original").tag(Comparison.original)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }

        if let before {
            BeforeAfter(before: before, after: output,
                        beforeLabel: comparing == .original ? "Original" : "Before")
        } else {
            RoundedRectangle(cornerRadius: 12)
                .fill(.quaternary)
                .aspectRatio(4 / 3, contentMode: .fit)
                .overlay { ProgressView() }
        }
    }

    // MARK: Film

    @ViewBuilder
    private var filmComparison: some View {
        let after: URL? = {
            if case .done(let url, _) = outcome { return url }
            return nil
        }()
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { filmPanes(after: after) }
            VStack(spacing: 8) { filmPanes(after: after) }
        }
    }

    @ViewBuilder
    private func filmPanes(after: URL?) -> some View {
        if let source = demo.sampleURL {
            LoopingClip(url: source, label: "Before")
                .frame(minWidth: 320)
        }
        if let after {
            LoopingClip(url: after, label: "After")
                .frame(minWidth: 320)
        } else {
            RoundedRectangle(cornerRadius: 12)
                .fill(.quaternary)
                .aspectRatio(16 / 9, contentMode: .fit)
                .frame(minWidth: 320)
                .overlay {
                    Text(isRunning ? "Cleaning up…" : "Not run yet")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
        }
    }

    // MARK: Status

    @ViewBuilder
    private var status: some View {
        if isRunning {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Running").font(.caption).foregroundStyle(.secondary)
            }
        } else if isQueued {
            Text("Waiting").font(.caption).foregroundStyle(.secondary)
        } else {
            switch outcome {
            case .done(_, let seconds):
                HStack(spacing: 8) {
                    if seconds > 0 {
                        Text("\(seconds, specifier: "%.1f") s")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Button("Run again") { Task { await showcase.run(demo) } }
                        .controlSize(.small)
                        .disabled(showcase.running != nil)
                }
            case .failed(let reason):
                HStack(spacing: 8) {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                        .frame(maxWidth: 220, alignment: .trailing)
                    Button("Retry") { Task { await showcase.run(demo) } }
                        .controlSize(.small)
                }
            case nil:
                let download = showcase.downloadMegabytes(for: [demo])
                Button(download > 0 ? "Download \(download) MB & Run" : "Run") {
                    Task { await showcase.run(demo) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
    }
}

/// A picture with a draggable divider: the left side is before, the right is
/// after.
private struct BeforeAfter: View {
    let before: CGImage
    let after: CGImage?
    let beforeLabel: LocalizedStringKey
    @State private var split: CGFloat = 0.5
    private static let space = "showcase.beforeAfter"

    var body: some View {
        let aspect = CGFloat(before.width) / CGFloat(max(before.height, 1))
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                picture(before)
                if let after {
                    picture(after)
                        .mask(alignment: .leading) {
                            Rectangle().frame(width: width * (1 - split))
                                .offset(x: width * split)
                        }
                    Rectangle()
                        .fill(.white)
                        .frame(width: 2)
                        .shadow(radius: 2)
                        .offset(x: width * split - 1)
                    Circle()
                        .fill(.white)
                        .frame(width: 28, height: 28)
                        .overlay {
                            Image(systemName: "arrow.left.and.right")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.black)
                        }
                        .shadow(radius: 3)
                        .offset(x: width * split - 14)
                    // The handle: a 44-point strip along the divider is the only
                    // place a drag moves it. The whole picture used to take the
                    // drag, and on an iPhone the pictures are most of the sheet,
                    // so a swipe almost always landed on one and the sheet would
                    // not scroll — a page that won't move reads as a frozen app.
                    Color.clear
                        .frame(width: 44)
                        .contentShape(Rectangle())
                        .offset(x: width * split - 22)
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space))
                            .onChanged { value in
                                split = min(max(value.location.x / max(width, 1), 0), 1)
                            })
                        .accessibilityHidden(true)
                }
            }
            .coordinateSpace(.named(Self.space))
            .overlay(alignment: .topLeading) { tag(beforeLabel) }
            .overlay(alignment: .topTrailing) { if after != nil { tag("After") } }
            // A tap anywhere puts the divider there; it never claims a swipe.
            .onTapGesture(coordinateSpace: .named(Self.space)) { location in
                guard after != nil else { return }
                split = min(max(location.x / max(width, 1), 0), 1)
            }
        }
        .aspectRatio(aspect, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func picture(_ image: CGImage) -> some View {
        Image(decorative: image, scale: 1)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
    }

    private func tag(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(8)
    }
}

/// A muted clip that plays on a loop.
private struct LoopingClip: View {
    let url: URL
    let label: String
    @State private var player: AVQueuePlayer?
    @State private var looper: AVPlayerLooper?

    var body: some View {
        Group {
            if let player {
                VideoPlayer(player: player)
            } else {
                Color.black
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .topLeading) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(8)
        }
        .onAppear {
            let queue = AVQueuePlayer()
            queue.isMuted = true
            looper = AVPlayerLooper(player: queue, templateItem: AVPlayerItem(url: url))
            player = queue
            queue.play()
        }
        .onDisappear {
            player?.pause()
            player = nil
            looper = nil
        }
    }
}
