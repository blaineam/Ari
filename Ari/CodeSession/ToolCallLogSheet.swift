//
//  ToolCallLogSheet.swift
//  Ari
//
//  The iOS tool-call log, as a sheet.
//
//  The Mac has a Tool Calls list you can expand row by row to see exactly what
//  the agent ran and what came back. iOS had a stub of it inside code-session
//  settings: a DisclosureGroup per result, one truncated line as the label, and
//  the whole output dumped inline into a Form row — unreadable for anything
//  longer than a sentence, and impossible to scan when a run makes forty calls.
//
//  This is the same information given room: a searchable list, newest first,
//  with a live row for whatever is running, and a push-in detail page per call
//  showing the full parameters, output and error with copy buttons. Same
//  detents as the browser sheet, so it collapses to half height while you keep
//  an eye on the chat.
//

#if os(iOS)
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ToolCallLogSheet: View {
    /// The log holds raw read_file / run_command output (.env values, tokens): it goes on this device's pasteboard only
    /// (no Universal Clipboard to the user's other devices) and expires after two minutes.
    static func copyLocalOnly(_ text: String) {
        UIPasteboard.general.setItems([[UTType.plainText.identifier: text]],
                                      options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
    }

    @ObservedObject private var sessionManager = CodeSessionManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var search = ""
    /// nil = every tool; otherwise only failures.
    @State private var failuresOnly = false

    var body: some View {
        NavigationStack {
            Group {
                if sessionManager.executedResults.isEmpty && sessionManager.currentToolName == nil {
                    ContentUnavailableView(
                        "No tool calls yet",
                        systemImage: "terminal",
                        description: Text("Calls the assistant makes in this session appear here.")
                    )
                } else {
                    list
                }
            }
            .navigationTitle("Tool Calls")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, prompt: "Filter by tool or parameters")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Menu {
                        Toggle("Failures only", isOn: $failuresOnly)
                        Divider()
                        Button {
                            ToolCallLogSheet.copyLocalOnly(transcript)
                        } label: {
                            Label("Copy whole log", systemImage: "doc.on.doc")
                        }
                        .disabled(sessionManager.executedResults.isEmpty)
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                    }
                    .accessibilityLabel("Filter and export")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var list: some View {
        List {
            if let live = sessionManager.currentToolName {
                Section {
                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.7)
                        Image(systemName: ToolCallResult.icon(for: live))
                            .foregroundColor(.blue)
                            .frame(width: 18)
                        Text(sessionManager.currentToolSummary ?? live)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(2)
                    }
                } header: {
                    Text("Running")
                }
            }

            Section {
                if filtered.isEmpty {
                    Text("Nothing matches.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    ForEach(filtered) { result in
                        NavigationLink {
                            ToolCallDetailView(result: result)
                        } label: {
                            row(result)
                        }
                    }
                }
            } header: {
                // Two keys rather than an interpolated "s": a suffix hack is
                // untranslatable outside English.
                Text(sessionManager.executedResults.count == 1
                     ? String(localized: "1 call")
                     : String(localized: "\(sessionManager.executedResults.count) calls"))
            }
        }
        .listStyle(.insetGrouped)
    }

    private func row(_ result: ToolCallResult) -> some View {
        HStack(spacing: 8) {
            Image(systemName: result.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundColor(result.success ? .green : .red)
                .font(.caption)
            Image(systemName: ToolCallResult.icon(for: result.tool))
                .foregroundColor(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(result.tool)
                    .font(.system(.caption, design: .monospaced))
                if let summary = result.paramSummary, !summary.isEmpty, summary != result.tool {
                    Text(summary)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer()
            if let d = result.duration, d > 0.001 {
                Text(Self.formatDuration(d))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
    }

    /// Newest first — the call you just watched run is the one you want.
    private var filtered: [ToolCallResult] {
        var items = Array(sessionManager.executedResults.reversed())
        if failuresOnly { items = items.filter { !$0.success } }
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return items }
        return items.filter {
            $0.tool.lowercased().contains(needle)
                || ($0.paramSummary ?? "").lowercased().contains(needle)
                || $0.output.lowercased().contains(needle)
                || ($0.error ?? "").lowercased().contains(needle)
        }
    }

    /// Plain-text dump of the whole log, for pasting into a bug report.
    private var transcript: String {
        sessionManager.executedResults.map { r in
            var out = "\(r.success ? "✓" : "✗") \(r.tool)"
            if let s = r.paramSummary, !s.isEmpty { out += "  \(s)" }
            if let d = r.duration, d > 0.001 { out += "  (\(Self.formatDuration(d)))" }
            if let e = r.error, !e.isEmpty { out += "\nerror: \(e)" }
            if !r.output.isEmpty { out += "\n\(r.output)" }
            return out
        }
        .joined(separator: "\n\n")
    }

    static func formatDuration(_ d: TimeInterval) -> String {
        if d < 1 { return String(format: "%.0fms", d * 1000) }
        if d < 60 { return String(format: "%.1fs", d) }
        return "\(Int(d / 60))m \(Int(d) % 60)s"
    }
}

/// One tool call in full: what was asked, what came back, what failed.
private struct ToolCallDetailView: View {
    let result: ToolCallResult

    var body: some View {
        List {
            Section("Tool") {
                LabeledContent("Name") {
                    Text(result.tool).font(.system(.body, design: .monospaced))
                }
                LabeledContent("Result") {
                    Label(result.success ? "Succeeded" : "Failed",
                          systemImage: result.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundColor(result.success ? .green : .red)
                }
                if let d = result.duration, d > 0.001 {
                    LabeledContent("Duration", value: ToolCallLogSheet.formatDuration(d))
                }
            }

            if let summary = result.paramSummary, !summary.isEmpty {
                block(title: "Parameters", text: summary, tint: .secondary)
            }

            if let error = result.error, !error.isEmpty {
                block(title: "Error", text: error, tint: .red)
            }

            if !result.output.isEmpty {
                block(title: "Output", text: result.output, tint: .primary)
            } else if result.error == nil || result.error!.isEmpty {
                Section("Output") {
                    Text("(no output)").font(.caption).foregroundColor(.secondary).italic()
                }
            }
        }
        .navigationTitle(result.tool)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func block(title: String, text: String, tint: Color) -> some View {
        Section {
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(tint)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        } header: {
            HStack {
                Text(title)
                Spacer()
                Button {
                    ToolCallLogSheet.copyLocalOnly(text)
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)
                .textCase(nil)
            }
        }
    }
}
#endif
