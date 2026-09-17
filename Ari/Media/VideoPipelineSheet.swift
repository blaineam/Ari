//
//  VideoPipelineSheet.swift
//  Ari
//
//  Choosing what to do to a video, and watching it happen.
//
//  The list is deliberately not ordered by the user. Pick whatever applies and
//  the pipeline runs them in the only order that works; the sheet shows that
//  order back so nobody has to wonder whether it understood.
//

import SwiftUI
import AVKit

struct VideoPipelineSheet: View {

    let source: URL
    /// Called with the finished file, so the caller decides how to present it.
    var onFinished: (URL) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var pipeline = VideoPipeline.shared
    @ObservedObject private var models = MediaModelStore.shared

    @State private var deinterlace = false
    @State private var fieldOrder: FieldOrder = .topFieldFirst
    @State private var chosenModels: Set<String> = []
    @State private var colorize = false
    @State private var degrain = false
    @State private var interpolation = 1
    @State private var failure: String?
    @State private var running = false

    /// The model being fetched right now, if any.
    private var fetching: (name: String, fraction: Double, megabytes: Int)? {
        guard let entry = models.downloadProgress.first(where: { $0.value < 1 }),
              let model = MediaModelCatalog.model(id: entry.key) else { return nil }
        return (model.displayName, entry.value, model.approximateMegabytes)
    }

    private var operations: [VideoOperation] {
        var chosen: [VideoOperation] = []
        if deinterlace { chosen.append(.deinterlace(fieldOrder)) }
        if degrain { chosen.append(.degrain) }
        chosen.append(contentsOf: chosenModels.sorted().map { VideoOperation.model($0) })
        if colorize { chosen.append(.colorize) }
        if interpolation > 1 { chosen.append(.interpolate(multiplier: interpolation)) }
        return orderedForPipeline(chosen)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("De-interlace", isOn: $deinterlace)
                    if deinterlace {
                        Picker("Fields", selection: $fieldOrder) {
                            ForEach(FieldOrder.allCases, id: \.rawValue) { order in
                                Text(order.label).tag(order)
                            }
                        }
                        Text("Footage from tape or DVD carries half the lines of one instant and half of another. If the result looks wrong, it's the other field order.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("Fields")
                }

                Section {
                    ForEach(MediaModelCatalog.all.filter { $0.role != .colorize }) { model in
                        Toggle(isOn: Binding(
                            get: { chosenModels.contains(model.id) },
                            set: { on in
                                if on { chosenModels.insert(model.id) }
                                else { chosenModels.remove(model.id) }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(model.displayName)
                                Text(models.isInstalled(model)
                                     ? model.purpose
                                     : "\(model.purpose) Downloads \(model.approximateMegabytes) MB first.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    Toggle(isOn: $degrain) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Remove film grain")
                            Text("Compares each frame with its neighbours. Grain differs between frames and the picture doesn't, so nothing has to guess which detail is which. Nothing to download.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    Toggle(isOn: $colorize) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Add color")
                            Text("For black-and-white footage. Reads lightness and predicts the color; it does not change detail.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                } header: {
                    Text("Picture")
                }

                Section {
                    Picker("Extra frames", selection: $interpolation) {
                        Text("None").tag(1)
                        Text("Twice as many").tag(2)
                        Text("Four times as many").tag(4)
                    }
                } header: {
                    Text("Motion")
                }

                if !operations.isEmpty {
                    Section {
                        ForEach(Array(operations.enumerated()), id: \.element.id) { index, operation in
                            HStack {
                                Text("\(index + 1).").foregroundColor(.secondary).monospacedDigit()
                                Text(operation.label)
                            }
                            .font(.callout)
                        }
                    } header: {
                        Text("Running order")
                    } footer: {
                        Text("Fields are rebuilt first, damage is removed before anything magnifies it, and extra frames come last so they're made from finished ones.")
                            .font(.caption)
                    }
                }

                if running {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Text(pipeline.stage ?? String(localized: "Working"))
                                    .font(.callout)
                                if let pass = pipeline.pass, pass.total > 1 {
                                    Text("· step \(pass.index) of \(pass.total)")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                if let progress = pipeline.progress {
                                    Text("\(Int(progress * 100))%")
                                        .font(.callout)
                                        .foregroundColor(.secondary)
                                        .monospacedDigit()
                                }
                            }

                            // A real bar wherever the frame count is known, and
                            // an honest indeterminate one only while the model
                            // is still being fetched or opened — which is what
                            // the spinner used to mean for the whole run.
                            if let progress = pipeline.progress {
                                ProgressView(value: progress)
                            } else if let fetching {
                                // A model coming down is the longest part of a
                                // first run, and it has a percentage — showing
                                // a spinner instead was hiding the one number
                                // that says whether anything is happening.
                                ProgressView(value: fetching.fraction)
                            } else {
                                ProgressView()
                                    .progressViewStyle(.linear)
                            }

                            HStack {
                                if let fetching {
                                    Text("Downloading \(fetching.name) — \(Int(fetching.fraction * 100))% of \(fetching.megabytes) MB")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .monospacedDigit()
                                } else if let remaining = pipeline.remaining, remaining > 1 {
                                    Text("\(ShortDuration.text(remaining)) left in this step")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .monospacedDigit()
                                } else if pipeline.progress == nil {
                                    Text("Preparing the model…")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Button("Stop", role: .destructive) { pipeline.cancel() }
                                    .controlSize(.small)
                            }
                        }
                    }
                }

                if let failure {
                    Section { Text(failure).font(.callout).foregroundColor(.secondary) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Process video")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Run") { run() }
                        .disabled(operations.isEmpty || running)
                }
            }
        }
        .frame(minWidth: 460, minHeight: 540)
    }

    private func run() {
        running = true
        failure = nil
        Task {
            defer { running = false }
            let destination = TempFileManager.shared.createTempURL(
                filename: "processed", ext: "mp4"
            )
            do {
                let result = try await pipeline.run(
                    source: source, destination: destination, operations: operations
                )
                onFinished(result)
                dismiss()
            } catch is CancellationError {
                failure = "Stopped."
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
