//
//  StoryboardView.swift
//  Ari
//
//  The studio: shots down the page, each one redoable on its own.
//

import SwiftUI
import AVKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct StoryboardListView: View {

    @ObservedObject private var store = StoryboardStore.shared
    @State private var selected: Storyboard?
    @State private var newTitle = ""

    var body: some View {
        List {
            Section {
                HStack {
                    TextField("New film", text: $newTitle)
                        .onSubmit(create)
                    Button("Create", action: create)
                        .disabled(newTitle.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }

            if store.storyboards.isEmpty {
                Text("A film is a list of shots. Each one is generated on its own, so you can keep the ones that work and redo the rest.")
                    .font(.callout)
                    .foregroundColor(.secondary)
            }

            ForEach(store.storyboards) { storyboard in
                Button {
                    selected = storyboard
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(storyboard.title)
                        Text(summary(of: storyboard))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Delete", role: .destructive) { store.delete(storyboard) }
                }
            }
        }
        .navigationTitle("Films")
        .sheet(item: $selected) { storyboard in
            StoryboardDetailView(storyboardID: storyboard.id)
        }
    }

    private func summary(of storyboard: Storyboard) -> String {
        guard !storyboard.segments.isEmpty else { return "No shots yet" }
        let length = String(format: "%.0fs", storyboard.totalDuration)
        return "\(storyboard.readyCount) of \(storyboard.segments.count) shots · \(length)"
    }

    private func create() {
        let title = newTitle.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return }
        selected = store.create(title: title)
        newTitle = ""
    }
}

// MARK: - One film

struct StoryboardDetailView: View {

    let storyboardID: UUID

    @ObservedObject private var store = StoryboardStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var assembled: URL?
    @State private var busy = false
    @State private var note: String?

    private var storyboard: Storyboard? {
        store.storyboards.first { $0.id == storyboardID }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let storyboard {
                    content(storyboard)
                } else {
                    Text("This film is gone.").foregroundColor(.secondary)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .frame(minWidth: 520, minHeight: 560)
    }

    @ViewBuilder
    private func content(_ storyboard: Storyboard) -> some View {
        List {
            Section {
                TextField("What is this film about?", text: premise(storyboard), axis: .vertical)
                    .lineLimit(2...5)
                // Drafting goes through the chat rather than through a second
                // model path of its own: every text call in Ari is streaming
                // and provider-specific, and a parallel one-shot path would be
                // a second place for provider behaviour to drift.
                HStack {
                    Button("Copy the drafting prompt") { copyInstruction(storyboard) }
                        .disabled(storyboard.premise.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Paste a shot list") { pasteShots(storyboard) }
                }
                Text("Ask Ari the copied question in any conversation, then paste its answer back here.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Toggle("Carry each shot's last frame into the next", isOn: continuous(storyboard))
                    .help("Makes the shots read as one film rather than as separate clips.")
            } header: {
                Text("Premise")
            }

            Section {
                ForEach(storyboard.segments) { segment in
                    SegmentRow(
                        segment: segment,
                        storyboard: storyboard,
                        isGenerating: store.generating == segment.id,
                        progress: store.generating == segment.id ? store.progress : nil
                    )
                }
                .onDelete { offsets in
                    var updated = storyboard
                    updated.segments.remove(atOffsets: offsets)
                    store.update(updated)
                }
                .onMove { source, destination in
                    var updated = storyboard
                    updated.segments.move(fromOffsets: source, toOffset: destination)
                    store.update(updated)
                }

                Button("Add a shot") {
                    var updated = storyboard
                    updated.segments.append(StoryboardSegment(description: ""))
                    store.update(updated)
                }
            } header: {
                Text("Shots")
            } footer: {
                if let note {
                    Text(note).font(.caption)
                } else if let error = store.lastError {
                    Text(error).font(.caption).foregroundColor(.secondary)
                }
            }

            Section {
                Button(store.generating == nil ? "Generate what's missing" : "Stop") {
                    if store.generating == nil {
                        Task { await store.generate(storyboard) }
                    } else {
                        store.cancel()
                    }
                }
                .disabled(storyboard.segments.isEmpty)

                Button("Assemble the film") { assemble(storyboard) }
                    .disabled(!storyboard.isAssemblable || busy)

                if let assembled {
                    VideoPlayer(player: AVPlayer(url: assembled))
                        .frame(height: 220)
                    if !storyboard.isComplete {
                        Text("Some shots haven't been generated — this is the film so far.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .navigationTitle(storyboard.title)
    }

    // MARK: Bindings

    private func premise(_ storyboard: Storyboard) -> Binding<String> {
        Binding(
            get: { storyboard.premise },
            set: { value in
                var updated = storyboard
                updated.premise = value
                store.update(updated)
            }
        )
    }

    private func continuous(_ storyboard: Storyboard) -> Binding<Bool> {
        Binding(
            get: { storyboard.continuous },
            set: { value in
                var updated = storyboard
                updated.continuous = value
                store.update(updated)
            }
        )
    }

    // MARK: Actions

    private func copyInstruction(_ storyboard: Storyboard) {
        let instruction = StoryboardDrafter.instruction(premise: storyboard.premise, shots: 6)
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(instruction, forType: .string)
        #else
        UIPasteboard.general.string = instruction
        #endif
        note = "Copied. Ask Ari that in a conversation, then paste the answer back."
    }

    private func pasteShots(_ storyboard: Storyboard) {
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
        var updated = storyboard
        updated.segments.append(contentsOf: shots)
        store.update(updated)
        note = "Added \(shots.count) shots."
    }

    private func assemble(_ storyboard: Storyboard) {
        busy = true
        note = nil
        Task {
            defer { busy = false }
            do {
                assembled = try await store.assemble(storyboard)
            } catch {
                note = error.localizedDescription
            }
        }
    }
}

// MARK: - One shot

private struct SegmentRow: View {

    let segment: StoryboardSegment
    let storyboard: Storyboard
    let isGenerating: Bool
    let progress: DrawThingsProgress?

    @ObservedObject private var store = StoryboardStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("What's in the shot", text: binding(\.description), axis: .vertical)
                .lineLimit(1...3)
            TextField("What moves, or how the camera moves", text: binding(\.action))
                .font(.callout)
            TextField("Narration (optional)", text: binding(\.narration))
                .font(.callout)
                .foregroundColor(.secondary)

            HStack(spacing: 10) {
                Picker("", selection: framesBinding) {
                    ForEach([17, 33, 49, 81], id: \.self) { frames in
                        Text(String(format: "%.1fs", Double(frames) / Double(segment.framesPerSecond)))
                            .tag(frames)
                    }
                }
                .labelsHidden()
                .frame(width: 90)

                status

                Spacer()

                Button(segment.isReady ? "Redo" : "Generate") {
                    Task { await store.generate(storyboard, only: segment.id) }
                }
                .disabled(store.generating != nil
                          || segment.description.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            if let url = store.clipURL(for: segment, in: storyboard), segment.isReady {
                VideoPlayer(player: AVPlayer(url: url))
                    .frame(height: 150)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var status: some View {
        if isGenerating {
            HStack(spacing: 5) {
                ProgressView().controlSize(.small)
                Text(progress?.statusText ?? "Generating")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }
        } else if segment.state == .failed {
            Text(segment.failureReason ?? "Failed")
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
        } else if segment.isReady {
            Label("Ready", systemImage: "checkmark.circle")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private func binding(_ path: WritableKeyPath<StoryboardSegment, String>) -> Binding<String> {
        Binding(
            get: { segment[keyPath: path] },
            set: { value in
                var updated = segment
                updated[keyPath: path] = value
                var board = storyboard
                board.replace(updated)
                store.update(board)
            }
        )
    }

    private var framesBinding: Binding<Int> {
        Binding(
            get: { segment.frames },
            set: { value in
                var updated = segment
                updated.frames = value
                var board = storyboard
                board.replace(updated)
                store.update(board)
            }
        )
    }
}
