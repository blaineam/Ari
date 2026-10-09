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
                        showcase.runEverything()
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
            .onAppear {
                // The automatic part is per card now: a demo whose models are
                // already here runs when its card comes on screen (see
                // ShowcaseCard). `-AriShowcaseRunAll` runs everything,
                // downloads included — for producing the website's
                // before/afters unattended.
                if ProcessInfo.processInfo.arguments.contains("-AriShowcaseRunAll") {
                    showcase.runEverything()
                }
            }
            // Closing the sheet stops what it started. A model left running
            // behind whatever was opened next is how "the app locked up" kept
            // outliving the sheet that caused it.
            .onDisappear { showcase.cancelAll() }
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
        .onAppear { showcase.cardAppeared(demo) }
        .onDisappear { showcase.cardDisappeared(demo) }
        .task(id: demo.id) {
            guard !demo.isFilm else { return }
            let pair = await Task.detached(priority: .userInitiated) {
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
            output = await Task.detached(priority: .userInitiated) { ShowcaseMedia.load(url) }.value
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
                    Button("Run again") { showcase.run(demo) }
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
                    Button("Retry") { showcase.run(demo) }
                        .controlSize(.small)
                }
            case nil:
                let download = showcase.downloadMegabytes(for: [demo])
                Button(download > 0 ? "Download \(download) MB & Run" : "Run") {
                    showcase.run(demo)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
    }
}

/// A picture with a draggable divider: the left side is before, the right is
/// after.
///
/// The corner labels go through `cornerLabel`, never a helper called `tag`:
/// inside a View, `tag("After")` with a string literal resolves to SwiftUI's
/// `View.tag(_:)` (String is the literal's default type), not to a private
/// `tag(_: LocalizedStringKey)`. That made this view its own overlay, which
/// contained it again, without end. It only happened once a result existed
/// (`if after != nil`), so the sheet opened fine, the first demo finished,
/// and the main thread then built copies of the card forever until
/// AttributeGraph ran out of space ("exhausted data space"): the freeze in
/// "What each tool does" on 7.1.0, builds 725–731.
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
                        .modifier(DividerDrag(space: Self.space) { x in
                            split = min(max(x / max(width, 1), 0), 1)
                        })
                        .accessibilityHidden(true)
                }
            }
            .coordinateSpace(.named(Self.space))
            .overlay(alignment: .topLeading) { cornerLabel(beforeLabel) }
            .overlay(alignment: .topTrailing) { if after != nil { cornerLabel("After") } }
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

    private func cornerLabel(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(8)
    }
}

/// Moves the divider. On iPhone and iPad it only ever starts for a sideways
/// drag: SwiftUI's DragGesture on the strip claimed every touch that began
/// there, so a vertical swipe starting on the divider — the middle of the
/// picture, where a thumb lands — never scrolled the sheet, and a sheet that
/// won't move reads as a frozen app. A UIKit pan can decline to begin, which
/// leaves the touch to the scroll view.
private struct DividerDrag: ViewModifier {
    let space: String
    let onChange: (CGFloat) -> Void

    func body(content: Content) -> some View {
        #if os(iOS)
        content.gesture(SidewaysPan(space: space, onChange: onChange))
        #else
        content.gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(space))
            .onChanged { onChange($0.location.x) })
        #endif
    }
}

#if os(iOS)
private struct SidewaysPan: UIGestureRecognizerRepresentable {
    let space: String
    let onChange: (CGFloat) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        guard recognizer.state == .began || recognizer.state == .changed else { return }
        onChange(context.converter.location(in: .named(space)).x)
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
            let velocity = pan.velocity(in: pan.view)
            return abs(velocity.x) > abs(velocity.y)
        }
    }
}
#endif

/// A muted clip that plays on a loop.
private struct LoopingClip: View {
    let url: URL
    let label: String
    @State private var player: AVQueuePlayer?
    @State private var looper: AVPlayerLooper?

    var body: some View {
        Group {
            if let player {
                PlatformVideoPlayer(player: player)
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
