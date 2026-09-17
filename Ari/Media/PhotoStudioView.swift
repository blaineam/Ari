//
//  PhotoStudioView.swift
//  Ari
//
//  A room for working on one picture.
//
//  The arrangement is the ordinary one — tools down the left, the picture in
//  the middle, what you can do to it on the right, what you have already done
//  along the bottom — for the ordinary reason: it is the one where marking an
//  area and running something on it is two gestures rather than a trip through
//  a menu per attempt. The work here is iterative by nature, so the cost that
//  matters is the cost of the second attempt, not the first.
//

import SwiftUI
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import PhotosUI
import Photos
#if os(macOS)
import AppKit
#else
import UIKit
#endif

enum PhotoStudioWindow {
    static let windowID = "ari.photo-studio"
}

/// A picture with an identity, so it can be handed to `.sheet(item:)`.
///
/// Presenting on a boolean and reading the picture from a separate optional is
/// a race that shows an empty sheet whenever the optional lands second.
struct EditablePicture: Identifiable {
    let id = UUID()
    let image: CGImage
    let onSave: (CGImage) -> Void
    /// Where saving sends the picture, when that is somewhere in particular —
    /// "Luma Editor" for a picture handed over from Luma. Nil saves in place.
    var returnsTo: String?
}

/// Holds the picture the macOS studio window is meant to open.
///
/// A window scene cannot be handed a `CGImage` the way a sheet can — the value
/// a `WindowGroup` carries has to be codable, and an image is not. So the
/// window reads the pending picture from here instead.
@MainActor
final class PhotoStudioCoordinator: ObservableObject {
    static let shared = PhotoStudioCoordinator()
    private init() {}

    @Published private(set) var pending: EditablePicture?

    func open(_ image: CGImage, returningTo destination: String? = nil,
              onSave: @escaping (CGImage) -> Void) {
        pending = EditablePicture(image: image, onSave: onSave, returnsTo: destination)
    }

    /// Lets go of the picture once the studio closes.
    ///
    /// iOS presents the studio as a sheet bound to `pending`, so dismissing
    /// it has to clear this or the sheet cannot be closed — and the image
    /// would be held for the life of the process.
    func clear() {
        pending = nil
    }
}

struct PhotoStudioView: View {

    @StateObject private var canvas: PhotoCanvas
    @Environment(\.dismiss) private var dismiss

    /// Where an edited picture goes when the user keeps it.
    private let onSave: ((CGImage) -> Void)?
    /// Told about every step, including undo back to the original (nil).
    ///
    /// For a host that has its own idea of "done" — the Photos extension,
    /// whose checkmark is the save. It was wired to `onSave`, which only the
    /// studio's Save button calls, and that button lives in a toolbar the
    /// extension never shows: the checkmark had nothing to write.
    private let onEdit: ((CGImage?) -> Void)?
    /// Set when saving hands the picture back to the app it came from. The
    /// only save offered is then that one — "Save As" has nowhere else to go
    /// on iOS, and two buttons that do the same thing read as two outcomes.
    private let returnsTo: String?

    @State private var tool: Tool = .brush
    @State private var brushRadius: Double = 28
    /// Pulls a hand-drawn stroke onto the nearest strong edge.
    @AppStorage("PhotoStudio_SnapToEdges") private var snapToEdges = false
    @State private var zoom: Double = 1
    @State private var pan: CGSize = .zero
    @State private var panAnchor: CGSize = .zero
    /// The model chosen in this window. Nil means "whatever the catalog
    /// resolves to", which is how it starts.
    /// Where the cursor is over the canvas, for drawing the brush outline.
    @State private var hover: CGPoint?
    /// Where this picture was last written, so ⌘S after the first save writes
    /// straight back there instead of asking again.
    @State private var savedTo: URL?
    @State private var saving = false
    @State private var overlay: CGImage?
    @State private var showingOperations = false

    #if os(macOS)
    private var isCompact: Bool { false }
    #else
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// A phone, in either orientation. An iPad or a Mac keeps the panel.
    private var isCompact: Bool { horizontalSizeClass == .compact }
    #endif
    /// The stroke being drawn right now, in image coordinates. Drawn directly
    /// rather than baked into the mask per touch: baking is a pass over a
    /// megabyte and the overlay it produces is a second one, neither of which
    /// belongs at gesture rate.
    @State private var live: [CGPoint] = []
    @State private var dragStart: CGPoint?

    enum Tool: String, CaseIterable, Identifiable {
        case subject, brush, erase, rectangle, lasso, pan
        var id: String { rawValue }

        var symbol: String {
            switch self {
            case .subject: return "person.and.background.dotted"
            case .brush: return "paintbrush.pointed.fill"
            case .erase: return "eraser.fill"
            case .rectangle: return "rectangle.dashed"
            case .lasso: return "lasso"
            case .pan: return "hand.draw"
            }
        }

        var label: String {
            switch self {
            case .subject: return String(localized: "Select a subject — click the thing you want")
            case .brush: return String(localized: "Brush")
            case .erase: return String(localized: "Erase")
            case .rectangle: return String(localized: "Rectangle")
            case .lasso: return String(localized: "Lasso")
            case .pan: return String(localized: "Pan")
            }
        }

        var erases: Bool { self == .erase }
        var paints: Bool { self == .brush || self == .erase }
    }

    init(image: CGImage,
         onSave: ((CGImage) -> Void)? = nil,
         onEdit: ((CGImage?) -> Void)? = nil,
         returnsTo: String? = nil) {
        _canvas = StateObject(wrappedValue: PhotoCanvas(image: image))
        self.onSave = onSave
        self.onEdit = onEdit
        self.returnsTo = returnsTo
    }

    /// How strongly Colorize applies its colour. Shared with the film
    /// pipeline through the same setting.
    @AppStorage(Colorizer.strengthKey) private var colorStrengthValue = Double(Colorizer.defaultStrength)

    private var colorStrength: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Color strength")
                Spacer()
                Text(colorStrengthValue, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .font(.caption)
            Slider(
                value: $colorStrengthValue,
                in: Double(Colorizer.strengthRange.lowerBound)...Double(Colorizer.strengthRange.upperBound)
            )
            .controlSize(.small)
            .accessibilityLabel(Text("Color strength"))
        }
        .padding(.leading, 28)
    }

    /// App Store screenshots: a stroke already brushed over the visitor on
    /// the right of the sample picture, so the shot shows what the studio is
    /// for. Only for the `photo-studio` screenshot scene.
    private func stageScreenshot() {
        // The capture rig picks the scene through defaults, a hand run through
        // launch arguments; this view is also compiled into the Photos
        // extension, so it reads both itself rather than through Ari's
        // screenshot helper.
        let arguments = ProcessInfo.processInfo.arguments
        let defaults = UserDefaults.standard
        guard arguments.contains("-AriScreenshotMode") || defaults.bool(forKey: "AriScreenshotMode") else { return }
        let scene: String?
        if let index = arguments.firstIndex(of: "-AriScreenshotScene"), index + 1 < arguments.count {
            scene = arguments[index + 1]
        } else {
            scene = defaults.string(forKey: "AriScreenshotScene")
        }
        guard scene == "photo-studio" else { return }
        let width = Double(canvas.image.width), height = Double(canvas.image.height)
        let path: [(Double, Double)] = [
            (0.86, 0.27), (0.84, 0.36), (0.89, 0.40), (0.83, 0.47), (0.90, 0.52),
            (0.85, 0.60), (0.91, 0.66), (0.86, 0.72), (0.90, 0.76),
        ]
        canvas.paint(along: path.map { CGPoint(x: $0.0 * width, y: $0.1 * height) },
                     radius: width * 0.045, erasing: false)
        // A hand run can open the edits panel too, to check its wording.
        if arguments.contains("-AriScreenshotShowEdits") {
            showingOperations = true
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                toolRail
                Divider()
                stage
                // The operations column is 250 points of mostly text. Beside
                // a Mac window that is a panel; on a phone it is most of the
                // screen, and the picture — the thing being edited — came out
                // a couple of hundred points wide. On a narrow screen it is a
                // sheet you open when you want it.
                if !isCompact {
                    Divider()
                    operations
                        .frame(width: 250)
                }
            }
            Divider()
            historyStrip
        }
        .onAppear(perform: stageScreenshot)
        #if os(iOS)
        // Only a phone is ever compact; a Mac always shows the panel.
        .sheet(isPresented: $showingOperations) {
            NavigationStack {
                operations
                    .navigationTitle(Text("Edits"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showingOperations = false }
                        }
                    }
            }
            .presentationDetents([.medium, .large])
        }
        #endif
        #if os(macOS)
        .frame(minWidth: 940, minHeight: 620)
        #endif
        .task(id: canvas.maskVersion) { await refreshOverlay() }
        .onChange(of: canvas.history[canvas.cursor].id) {
            onEdit?(canvas.canUndo ? canvas.image : nil)
        }
        .task(id: canvas.cursor) { await refreshOverlay() }
        .toolbar {
            ToolbarItemGroup {
                // On a phone these are on the canvas instead (see
                // compactControls), because a host may have no toolbar at all.
                if !isCompact {
                    Button { canvas.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                        .disabled(!canvas.canUndo)
                        .keyboardShortcut("z", modifiers: .command)
                    Button { canvas.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                        .disabled(!canvas.canRedo)
                        .keyboardShortcut("z", modifiers: [.command, .shift])
                }
                // Save is not "finish". An editor that closes on save turns
                // "keep this, then carry on" into "keep this, reopen, find the
                // file, start again" — and every edit after the first one is
                // the point of having a history.
                if let returnsTo {
                    Button {
                        onSave?(canvas.image)
                    } label: {
                        Text("Save to \(returnsTo)").fontWeight(.semibold)
                    }
                    .disabled(!canvas.canUndo || saving)
                    .keyboardShortcut("s", modifiers: .command)
                } else {
                    Button("Save") { save(askingWhere: savedTo == nil) }
                        .disabled(!canvas.canUndo || saving)
                        .keyboardShortcut("s", modifiers: .command)
                    Button("Save As…") { save(askingWhere: true) }
                        .disabled(saving)
                        .keyboardShortcut("s", modifiers: [.command, .shift])
                }
            }
        }
    }

    // MARK: Tools

    /// The rail scrolls.
    ///
    /// It was a fixed column with a Spacer holding the selection tools to
    /// the bottom, which fits a Mac window and does not fit a phone: the
    /// brush size slider alone is 150 points tall, and on an iPhone in
    /// either orientation the lower half of the rail was simply off-screen
    /// and unreachable.
    private var toolRail: some View {
        ScrollView(.vertical, showsIndicators: false) {
            railContents
        }
        .frame(width: 52)
        .background(.background)
    }

    private var railContents: some View {
        VStack(spacing: 12) {
            ForEach(Tool.allCases) { option in
                Button {
                    tool = option
                } label: {
                    Image(systemName: option.symbol)
                        .font(.system(size: 15))
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(tool == option ? Color.accentColor : Color.secondary)
                .background {
                    if tool == option {
                        RoundedRectangle(cornerRadius: 7).fill(Color.accentColor.opacity(0.15))
                    }
                }
                .help(option.label)
            }

            if tool.paints {
                Divider().frame(width: 28)
                VStack(spacing: 4) {
                    Slider(value: $brushRadius, in: 4...240)
                        .frame(width: 150)
                        .rotationEffect(.degrees(-90))
                        .frame(width: 34, height: 150)
                    Text("\(Int(brushRadius))")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.primary)
                        .frame(width: 34)
                }
                .help("Brush size — hold ⌥ and scroll over the picture to change it without coming back here")

                Button {
                    snapToEdges.toggle()
                } label: {
                    Image(systemName: snapToEdges ? "point.topleft.filled.down.to.point.bottomright.curvepath" : "point.topleft.down.to.point.bottomright.curvepath")
                        .font(.system(size: 13))
                        .frame(width: 30, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(snapToEdges ? Color.accentColor : Color.secondary)
                .help("Snap the stroke to the nearest edge — for tracing a boundary rather than painting freely")
            }

            // A divider rather than a Spacer: inside a scroll view a Spacer
            // has nothing to push against.
            Divider().frame(width: 28).padding(.vertical, 2)

            Button { Task { await canvas.selectSubjects() } } label: {
                Image(systemName: "person.and.background.striped.horizontal")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Select every subject in the picture")

            Button { canvas.selectAll() } label: { Image(systemName: "square.dashed.inset.filled") }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Select the whole picture")
            Button { canvas.invertSelection() } label: { Image(systemName: "arrow.triangle.2.circlepath") }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Invert the selection")
            Button { canvas.selectNone() } label: { Image(systemName: "xmark.square") }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Clear the selection")
        }
        .padding(.vertical, 12)
    }

    // MARK: Stage

    private var stage: some View {
        GeometryReader { geometry in
            let layout = CanvasLayout(
                image: canvas.image, container: geometry.size, zoom: zoom, pan: pan
            )

            ZStack {
                Color(white: 0.12)

                Image(decorative: canvas.preview, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: layout.rect.width, height: layout.rect.height)
                    .position(x: layout.rect.midX, y: layout.rect.midY)

                if let overlay {
                    Image(decorative: overlay, scale: 1)
                        .resizable()
                        .interpolation(.none)
                        .frame(width: layout.rect.width, height: layout.rect.height)
                        .position(x: layout.rect.midX, y: layout.rect.midY)
                        .allowsHitTesting(false)
                }

                livePreview(layout)

                // The brush, drawn where the cursor is and at the size it will
                // actually paint. A number beside a slider does not tell anyone
                // whether 28 is the right radius for this crease at this zoom;
                // a ring over the picture does, and it scales with the zoom
                // because the brush works in image pixels and the eye does not.
                if tool.paints, let hover {
                    Circle()
                        .strokeBorder(Color.white.opacity(0.9), lineWidth: 1)
                        .background(Circle().strokeBorder(Color.black.opacity(0.55), lineWidth: 2.5))
                        .frame(
                            width: brushRadius * 2 * layout.scale,
                            height: brushRadius * 2 * layout.scale
                        )
                        .position(hover)
                        .allowsHitTesting(false)
                }

                if let busy = canvas.busy {
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.large)
                        Text("\(busy)…").font(.callout)
                    }
                    .padding(22)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
            // Clipped to its own column. A zoomed picture is drawn at whatever
            // size the zoom asks for, and without this it painted straight over
            // the tool rail and the panel either side — at 500% the tools were
            // underneath the photograph and unreachable.
            .clipped()
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location): hover = location
                case .ended: hover = nil
                }
            }
            .gesture(drag(layout))
            .onTapGesture(count: 2) { zoom = 1; pan = .zero }
            .onTapGesture { location in
                guard tool == .subject else { return }
                let point = layout.imagePoint(from: location)
                Task { await canvas.selectSubject(at: point) }
            }
        }
        .clipped()
        // Stacked on a phone: the canvas is under 300 points wide there, and
        // side by side the two capsules overlap.
        .overlay(alignment: .bottomTrailing) {
            VStack(alignment: .trailing, spacing: 0) {
                if isCompact { compactControls }
                zoomControls
            }
        }
        .overlay(alignment: .top) { noteBanner }
    }

    @ViewBuilder
    private func livePreview(_ layout: CanvasLayout) -> some View {
        if !live.isEmpty {
            Path { path in
                let points = live.map(layout.point(fromImage:))
                switch tool {
                case .brush, .erase:
                    path.addLines(points)
                case .lasso:
                    path.addLines(points)
                    path.closeSubpath()
                case .rectangle:
                    if let first = points.first, let last = points.last {
                        path.addRect(CGRect(
                            x: min(first.x, last.x), y: min(first.y, last.y),
                            width: abs(last.x - first.x), height: abs(last.y - first.y)
                        ))
                    }
                case .pan, .subject:
                    break
                }
            }
            .stroke(
                tool.erases ? Color.white.opacity(0.9) : Color.red.opacity(0.75),
                style: StrokeStyle(
                    lineWidth: tool.paints ? brushRadius * 2 * layout.scale : 1.5,
                    lineCap: .round,
                    lineJoin: .round,
                    dash: tool.paints ? [] : [5, 4]
                )
            )
            .allowsHitTesting(false)
        }
    }

    /// The phone's way into the operations sheet, plus undo and redo.
    ///
    /// On the canvas rather than in a toolbar: the Photos extension hosts the
    /// studio with no navigation bar, and a toolbar button there simply never
    /// appears — you could brush a selection and have no way to heal it.
    private var compactControls: some View {
        HStack(spacing: 14) {
            Button { canvas.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(!canvas.canUndo)
                .accessibilityLabel(Text("Undo"))
            Button { canvas.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .disabled(!canvas.canRedo)
                .accessibilityLabel(Text("Redo"))
            Button {
                showingOperations = true
            } label: {
                Label("Edits", systemImage: "wand.and.stars")
                    .labelStyle(.titleAndIcon)
                    .fontWeight(.semibold)
            }
        }
        .font(.body)
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(minHeight: 44)
        .glassEffect(.regular.tint(.accentColor.opacity(0.35)).interactive(), in: .capsule)
        .padding([.horizontal, .top], 12)
    }

    private var zoomControls: some View {
        HStack(spacing: 6) {
            Button { zoom = max(0.2, zoom / 1.4) } label: { Image(systemName: "minus.magnifyingglass") }
            Text("\(Int(zoom * 100))%")
                .font(.system(size: 11, design: .monospaced))
                .frame(width: 44)
            Button { zoom = min(8, zoom * 1.4) } label: { Image(systemName: "plus.magnifyingglass") }
            Button("Fit") { zoom = 1; pan = .zero }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .glassEffect(.regular, in: .capsule)
        .padding(12)
    }

    @ViewBuilder
    private var noteBanner: some View {
        if let note = canvas.note {
            Text(note)
                .font(.callout)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(.regularMaterial, in: Capsule())
                .padding(.top, 12)
                .onTapGesture { canvas.note = nil }
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private func drag(_ layout: CanvasLayout) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard canvas.busy == nil else { return }
                if tool == .subject { return }
                if tool == .pan {
                    pan = CGSize(
                        width: panAnchor.width + value.translation.width,
                        height: panAnchor.height + value.translation.height
                    )
                    return
                }
                let point = layout.imagePoint(from: value.location)
                if live.isEmpty { dragStart = point }
                if tool == .rectangle {
                    live = [dragStart ?? point, point]
                } else {
                    live.append(point)
                }
            }
            .onEnded { _ in
                defer { live = []; dragStart = nil }
                if tool == .pan {
                    panAnchor = pan
                    return
                }
                bake()
            }
    }

    /// Turns the gesture just finished into mask bytes. Done once, at the end,
    /// for the reason given where `live` is declared.
    private func bake() {
        guard !live.isEmpty else { return }
        switch tool {
        case .subject:
            break
        case .brush, .erase:
            if snapToEdges {
                let points = live
                let radius = brushRadius
                let erasing = tool.erases
                Task { await canvas.paint(alongSnapped: points, radius: radius, erasing: erasing) }
            } else {
                canvas.paint(along: live, radius: brushRadius, erasing: tool.erases)
            }
        case .rectangle:
            guard let first = live.first, let last = live.last else { return }
            canvas.select(
                rect: CGRect(
                    x: min(first.x, last.x), y: min(first.y, last.y),
                    width: abs(last.x - first.x), height: abs(last.y - first.y)
                ),
                erasing: false
            )
        case .lasso:
            canvas.select(polygon: live, erasing: false)
        case .pan:
            break
        }
    }

    /// Writes the picture out, asking where when it needs to.
    private func save(askingWhere: Bool) {
        let image = canvas.image
        guard askingWhere || savedTo == nil else {
            write(image, to: savedTo!)
            return
        }
        #if os(macOS)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = savedTo?.lastPathComponent ?? "Edited.png"
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        write(image, to: url)
        #else
        // iOS has no save panel; the caller's own handler decides where an
        // edited picture belongs.
        onSave?(image)
        canvas.note = String(localized: "Saved.")
        #endif
    }

    private func write(_ image: CGImage, to url: URL) {
        saving = true
        defer { saving = false }
        guard let png = PhotoCompositor.png(image) else {
            canvas.note = String(localized: "Couldn't encode the picture.")
            return
        }
        do {
            try png.write(to: url, options: .atomic)
            savedTo = url
            canvas.note = String(localized: "Saved to \(url.lastPathComponent). Keep editing — ⌘S writes here again.")
            // The conversation's own handler still runs, so an image edited from
            // a message lands back in the chat as well as on disk.
            onSave?(image)
        } catch {
            canvas.note = error.localizedDescription
        }
    }

    private func refreshOverlay() async {
        let mask = canvas.mask
        overlay = await Task.detached(priority: .userInitiated) {
            mask.isEmpty ? nil : mask.overlayImage()
        }.value
    }

    // MARK: Operations

    private var operations: some View {
        // Opaque, deliberately. This sat over the canvas with enough
        // transparency that a busy photograph showed through the labels and
        // made them unreadable — a control surface has to be legible against
        // whatever happens to be behind it, and the picture is exactly what is
        // behind it.
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                selectionSummary

                group("Repair") {
                    action(.heal, detail: "Fills in what you've brushed over, from what surrounds it.")
                    action(.autoRepair, detail: "Finds scratches and spots itself, across the whole picture.")
                }

                group("Clean up") {
                    action(.denoise, detail: "Removes sensor noise and compression speckle.")
                    action(.deblur, detail: "Sharpens a picture blurred by camera shake.")
                }

                group("Whole picture") {
                    action(.colorize, detail: "Gives a black-and-white photograph natural color.")
                    colorStrength
                    action(.upscale, detail: "Four times the size, with detail invented to match.")
                }

                if let panel = PhotoGenerativeInfill.panel {
                    group("Generate") { panel(canvas) }
                }
            }
            .padding(14)
        }
        .background(.background)
    }

    private var selectionSummary: some View {
        HStack(spacing: 6) {
            Image(systemName: canvas.mask.isEmpty ? "square.dashed" : "square.dashed.inset.filled")
            Group {
                if canvas.mask.isEmpty {
                    Text("Nothing selected — edits apply to the whole picture")
                } else {
                    Text("\(Int(canvas.mask.coverage * 100))% selected")
                }
            }
            .font(.caption)
            Spacer()
        }
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func group<Content: View>(
        _ title: LocalizedStringKey, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
    }

    private func action(_ operation: PhotoCanvas.Operation, detail: LocalizedStringKey) -> some View {
        Button {
            Task { await canvas.apply(operation) }
        } label: {
            HStack(spacing: 9) {
                Image(systemName: operation.symbol)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(operation.label)
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(canvas.busy != nil)
    }

    // MARK: History

    private var historyStrip: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(Array(canvas.history.enumerated()), id: \.element.id) { index, step in
                    Button {
                        canvas.revert(to: step)
                    } label: {
                        VStack(spacing: 3) {
                            Image(decorative: step.thumbnail, scale: 1)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 62, height: 44)
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 5)
                                        .strokeBorder(
                                            index == canvas.cursor ? Color.accentColor : .primary.opacity(0.12),
                                            lineWidth: index == canvas.cursor ? 2 : 1
                                        )
                                }
                                .opacity(index <= canvas.cursor ? 1 : 0.4)
                            Text(step.label)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        }
        .frame(height: 78)
        .scrollBounceBehavior(.basedOnSize)
        .background(.background)
    }
}

// MARK: - Coordinates

/// Where the picture sits on screen, and how to get between the two spaces.
///
/// One struct rather than scattered arithmetic because every gesture needs the
/// mapping in both directions, and a pan offset applied in one place and not
/// the other is a brush that paints somewhere other than the cursor.
private struct CanvasLayout {

    let rect: CGRect
    let scale: Double

    init(image: CGImage, container: CGSize, zoom: Double, pan: CGSize) {
        let fit = min(
            container.width / Double(max(1, image.width)),
            container.height / Double(max(1, image.height))
        )
        let scale = max(0.001, fit * zoom)
        let width = Double(image.width) * scale
        let height = Double(image.height) * scale
        self.scale = scale
        self.rect = CGRect(
            x: (container.width - width) / 2 + pan.width,
            y: (container.height - height) / 2 + pan.height,
            width: width,
            height: height
        )
    }

    func imagePoint(from view: CGPoint) -> CGPoint {
        CGPoint(x: (view.x - rect.minX) / scale, y: (view.y - rect.minY) / scale)
    }

    func point(fromImage point: CGPoint) -> CGPoint {
        CGPoint(x: point.x * scale + rect.minX, y: point.y * scale + rect.minY)
    }
}

/// The contents of the editor: whichever picture was last handed to the
/// coordinator, or a way to open one.
///
/// Keyed by the picture's identity so opening a second picture rebuilds the
/// canvas — without that, the window would keep the first picture's history and
/// quietly apply the next edit to the wrong photograph.
struct PhotoStudioHost: View {

    @ObservedObject private var coordinator = PhotoStudioCoordinator.shared
    @State private var choosing = false
    @State private var failure: String?
    /// A picture chosen from the Photos library.
    ///
    /// The studio used to offer only a file importer, which on a phone means
    /// the Files app — and almost nobody's photographs live there. The
    /// library is where they are, so it is the first choice; Files stays
    /// for the pictures that genuinely are files.
    @State private var libraryItem: PhotosPickerItem?
    @State private var loadingFromLibrary = false
    @State private var showingShowcase = false

    var body: some View {
        if let picture = coordinator.pending {
            PhotoStudioView(image: picture.image, onSave: picture.onSave)
                .id(picture.id)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "photo.badge.plus")
                    .font(.system(size: 38, weight: .thin))
                Text("No picture open")
                    .font(.title3)
                Text(emptyHint)
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 340)

                PhotosPicker(selection: $libraryItem, matching: .images) {
                    Label("Choose from Photos", systemImage: "photo.on.rectangle")
                        .frame(minWidth: 200)
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, 4)
                .disabled(loadingFromLibrary)

                Button {
                    choosing = true
                } label: {
                    Label("Open from Files…", systemImage: "folder")
                        .frame(minWidth: 200)
                }
                .buttonStyle(.bordered)

                // What each tool does, before anyone has to find a picture
                // that needs it.
                Button {
                    showingShowcase = true
                } label: {
                    Label("See what each tool does", systemImage: "sparkles.rectangle.stack")
                }
                .buttonStyle(.borderless)
                .padding(.top, 6)

                if loadingFromLibrary {
                    ProgressView().padding(.top, 4)
                }
                if let failure {
                    Text(failure).font(.caption).foregroundStyle(.red.opacity(0.8))
                }
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .fileImporter(
                isPresented: $choosing,
                allowedContentTypes: [.image],
                allowsMultipleSelection: false
            ) { result in
                open(result)
            }
            .onChange(of: libraryItem) { _, item in
                guard let item else { return }
                Task { await openFromLibrary(item) }
            }
            .sheet(isPresented: $showingShowcase) {
                ModelShowcaseView()
            }
        }
    }

    private var emptyHint: String {
        #if os(macOS)
        "Open one here, or right-click any image in a conversation and choose Edit."
        #else
        "Choose one here, or touch and hold any image in a conversation and choose Edit."
        #endif
    }

    /// Reads a picture from the library.
    ///
    /// Saved back to the library as a new picture, not written over the
    /// original — the same rule as a file: what someone opened is theirs,
    /// and an editor that replaces it makes undo meaningless once the studio
    /// is closed.
    private func openFromLibrary(_ item: PhotosPickerItem) async {
        failure = nil
        loadingFromLibrary = true
        defer {
            loadingFromLibrary = false
            libraryItem = nil
        }
        guard let data = try? await item.loadTransferable(type: Data.self),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [
                  kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else {
            failure = "Couldn't read that picture. It may still be downloading from iCloud."
            return
        }
        coordinator.open(Self.upright(image, source: source)) { edited in
            PhotoLibrarySaver.add(edited)
        }
    }

    /// Applies the EXIF orientation, which CGImageSourceCreateImageAtIndex
    /// does not. A portrait photo from the library would otherwise open on
    /// its side.
    private static func upright(_ image: CGImage, source: CGImageSource) -> CGImage {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let raw = properties[kCGImagePropertyOrientation] as? UInt32,
              raw != 1 else { return image }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(image.width, image.height)
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) ?? image
    }

    /// Reads a picture the user picked from disk.
    ///
    /// Edits are saved back beside the original rather than over it, the same
    /// rule the conversation path follows: the file someone opened is theirs,
    /// and an editor that rewrites it in place makes "undo" mean nothing once
    /// the window is closed.
    private func open(_ result: Result<[URL], Error>) {
        failure = nil
        guard let url = try? result.get().first else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        guard let image = PhotoLoader.image(at: url) else {
            failure = "Couldn't read that picture."
            return
        }
        coordinator.open(image) { edited in save(edited, beside: url) }
    }

    private func save(_ image: CGImage, beside original: URL) {
        guard let png = PhotoCompositor.png(image) else { return }
        let destination = original
            .deletingLastPathComponent()
            .appendingPathComponent(
                original.deletingPathExtension().lastPathComponent + "-edited.png"
            )
        try? png.write(to: destination, options: .atomic)
        #if os(macOS)
        NSWorkspace.shared.activateFileViewerSelecting([destination])
        #endif
    }
}


/// Adds a finished picture to the Photos library as a new asset.
///
/// Lives beside the studio rather than with the Luma handoff because the
/// studio is compiled into the Photos editing extension too, and that target
/// has no business carrying the cross-app handoff to get at a save.
enum PhotoLibrarySaver {
    static func add(_ image: CGImage) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else { return }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                data, UTType.heic.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { return }
            PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset()
                    .addResource(with: .photo, data: data as Data, options: nil)
            }
        }
    }
}
