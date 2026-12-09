//
//  GitDiffView.swift
//  Ari
//
//  Visual diff viewer for git_diff tool results
//

import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Diff Parsing

struct GitDiffFile: Identifiable {
    /// Stable across re-renders (a fresh UUID per parse reset every expanded file on each redraw).
    let id: String
    let filename: String
    let hunks: [GitDiffHunk]
    init(filename: String, hunks: [GitDiffHunk], index: Int = 0) {
        self.id = "\(index)|\(filename)"
        self.filename = filename
        self.hunks = hunks
    }
    var additions: Int { hunks.reduce(0) { $0 + $1.additions } }
    var deletions: Int { hunks.reduce(0) { $0 + $1.deletions } }
}

struct GitDiffHunk: Identifiable {
    let id = UUID()
    let header: String
    let lines: [GitDiffLine]
    var additions: Int { lines.filter { $0.type == .addition }.count }
    var deletions: Int { lines.filter { $0.type == .deletion }.count }
}

struct GitDiffLine: Identifiable {
    let id = UUID()
    let type: LineType
    let content: String
    let oldLineNumber: Int?
    let newLineNumber: Int?

    enum LineType {
        case context
        case addition
        case deletion
        case header
    }
}

struct GitDiffParser {
    /// A tool result is attacker-influenced (anything carrying the GIT_DIFF marker renders as a diff): bounded so a
    /// huge or hostile result cannot hang the main thread.
    static let maxChars = 400_000
    static let maxFiles = 200
    static let maxLinesPerFile = 4_000

    static func parse(_ diffText: String) -> [GitDiffFile] {
        var files: [GitDiffFile] = []
        let lines = String(diffText.prefix(maxChars)).components(separatedBy: "\n")
        var i = 0

        while i < lines.count {
            let line = lines[i]

            // Detect file header: "diff --git a/path b/path"
            if line.hasPrefix("diff --git") {
                if files.count >= maxFiles { break }
                var filename = ""
                // Extract filename from "diff --git a/file b/file"
                if let bRange = line.range(of: " b/") {
                    filename = String(line[bRange.upperBound...])
                }

                // Skip --- and +++ lines
                i += 1
                while i < lines.count && (lines[i].hasPrefix("---") || lines[i].hasPrefix("+++") ||
                       lines[i].hasPrefix("index ") || lines[i].hasPrefix("new file") ||
                       lines[i].hasPrefix("deleted file") || lines[i].hasPrefix("old mode") ||
                       lines[i].hasPrefix("new mode") || lines[i].hasPrefix("similarity") ||
                       lines[i].hasPrefix("rename") || lines[i].hasPrefix("Binary")) {
                    if lines[i].hasPrefix("+++ b/") {
                        filename = String(lines[i].dropFirst(6))
                    }
                    i += 1
                }

                // Parse hunks for this file
                var hunks: [GitDiffHunk] = []
                while i < lines.count && !lines[i].hasPrefix("diff --git") {
                    if lines[i].hasPrefix("@@") {
                        let hunkHeader = lines[i]
                        i += 1

                        // Parse hunk start line numbers from @@ -old,count +new,count @@
                        var oldLine = 1
                        var newLine = 1
                        if let match = hunkHeader.range(of: #"@@ -(\d+)"#, options: .regularExpression) {
                            let numStr = hunkHeader[match].dropFirst(4) // drop "@@ -"
                            oldLine = Int(numStr) ?? 1
                        }
                        if let match = hunkHeader.range(of: #"\+(\d+)"#, options: .regularExpression) {
                            let numStr = hunkHeader[match].dropFirst(1) // drop "+"
                            newLine = Int(numStr) ?? 1
                        }

                        var hunkLines: [GitDiffLine] = []
                        while i < lines.count && !lines[i].hasPrefix("@@") && !lines[i].hasPrefix("diff --git") {
                            let l = lines[i]
                            if hunkLines.count >= maxLinesPerFile { i += 1; continue }
                            if l.hasPrefix("+") {
                                hunkLines.append(GitDiffLine(type: .addition, content: String(l.dropFirst()), oldLineNumber: nil, newLineNumber: newLine))
                                newLine += 1
                            } else if l.hasPrefix("-") {
                                hunkLines.append(GitDiffLine(type: .deletion, content: String(l.dropFirst()), oldLineNumber: oldLine, newLineNumber: nil))
                                oldLine += 1
                            } else if l.hasPrefix(" ") {
                                hunkLines.append(GitDiffLine(type: .context, content: String(l.dropFirst()), oldLineNumber: oldLine, newLineNumber: newLine))
                                oldLine += 1
                                newLine += 1
                            } else {
                                // No-newline-at-end-of-file or other meta
                                i += 1
                                continue
                            }
                            i += 1
                        }

                        hunks.append(GitDiffHunk(header: hunkHeader, lines: hunkLines))
                    } else {
                        i += 1
                    }
                }

                files.append(GitDiffFile(filename: filename, hunks: hunks, index: files.count))
            } else {
                i += 1
            }
        }

        return files
    }

    /// Extract diff content from a git_diff tool result (strip the marker and summary)
    static func extractDiffContent(from result: String) -> (summary: String, diffText: String) {
        var summary = ""
        var diffText = ""

        let cleaned = result.replacingOccurrences(of: "<!-- GIT_DIFF_RESULT -->\n", with: "")
        let parts = cleaned.components(separatedBy: "```diff\n")
        if parts.count >= 2 {
            summary = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            diffText = parts[1].replacingOccurrences(of: "\n```", with: "")
        } else {
            summary = cleaned
        }

        return (summary, diffText)
    }
}

// MARK: - Visual Diff View

struct GitDiffView: View {
    let result: String

    @State private var expandedFiles: Set<String> = []
    @State private var isAllExpanded = true
    /// Parsed once, not on every body evaluation.
    @State private var parsedBox: ParsedDiff

    private final class ParsedDiff {
        let summary: String
        let files: [GitDiffFile]
        init(_ result: String) {
            let (summary, diffText) = GitDiffParser.extractDiffContent(from: result)
            self.summary = summary
            self.files = GitDiffParser.parse(diffText)
        }
    }

    init(result: String) {
        self.result = result
        _parsedBox = State(initialValue: ParsedDiff(result))
    }

    private var parsed: (summary: String, files: [GitDiffFile]) { (parsedBox.summary, parsedBox.files) }

    var body: some View {
        let data = parsed
        VStack(alignment: .leading, spacing: 8) {
            // Header with stats
            HStack {
                Image(systemName: "arrow.triangle.branch")
                    .foregroundColor(.orange)
                Text("Git Diff")
                    .font(.headline)

                Spacer()

                let totalAdd = data.files.reduce(0) { $0 + $1.additions }
                let totalDel = data.files.reduce(0) { $0 + $1.deletions }
                Text("\(data.files.count) file\(data.files.count == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text("+\(totalAdd)")
                    .font(.caption.bold())
                    .foregroundColor(.green)
                Text("-\(totalDel)")
                    .font(.caption.bold())
                    .foregroundColor(.red)

                Button(action: {
                    if isAllExpanded {
                        expandedFiles.removeAll()
                    } else {
                        expandedFiles = Set(data.files.map { $0.id })
                    }
                    isAllExpanded.toggle()
                }) {
                    Image(systemName: isAllExpanded ? "rectangle.compress.vertical" : "rectangle.expand.vertical")
                        .font(.caption)
                }
                .buttonStyle(.plain)
            }

            // Summary if present
            if !data.summary.isEmpty {
                Text(data.summary.replacingOccurrences(of: "## Summary\n", with: ""))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(nil)
            }

            Divider()

            // Per-file diffs
            ForEach(data.files) { file in
                VStack(alignment: .leading, spacing: 0) {
                    // File header
                    Button(action: {
                        if expandedFiles.contains(file.id) {
                            expandedFiles.remove(file.id)
                        } else {
                            expandedFiles.insert(file.id)
                        }
                    }) {
                        HStack(spacing: 6) {
                            Image(systemName: expandedFiles.contains(file.id) ? "chevron.down" : "chevron.right")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .frame(width: 10)

                            Text(file.filename)
                                .font(.system(.caption, design: .monospaced))
                                .fontWeight(.medium)
                                .foregroundColor(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer()

                            if file.additions > 0 {
                                Text("+\(file.additions)")
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundColor(.green)
                            }
                            if file.deletions > 0 {
                                Text("-\(file.deletions)")
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundColor(.red)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.secondary.opacity(0.1))
                        .cornerRadius(4)
                    }
                    .buttonStyle(.plain)

                    // Expanded diff lines
                    if expandedFiles.contains(file.id) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(file.hunks) { hunk in
                                // Hunk header
                                Text(hunk.header)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundColor(.cyan)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.cyan.opacity(0.05))

                                // Diff lines
                                ForEach(hunk.lines) { line in
                                    HStack(spacing: 0) {
                                        // Line numbers
                                        Text(line.oldLineNumber.map { String($0) } ?? "")
                                            .font(.system(.caption2, design: .monospaced))
                                            .foregroundColor(.secondary.opacity(0.6))
                                            .frame(width: 36, alignment: .trailing)

                                        Text(line.newLineNumber.map { String($0) } ?? "")
                                            .font(.system(.caption2, design: .monospaced))
                                            .foregroundColor(.secondary.opacity(0.6))
                                            .frame(width: 36, alignment: .trailing)

                                        // Change indicator
                                        Text(line.type == .addition ? "+" : line.type == .deletion ? "-" : " ")
                                            .font(.system(.caption2, design: .monospaced))
                                            .foregroundColor(lineColor(for: line.type))
                                            .frame(width: 14)

                                        // Content
                                        Text(line.content)
                                            .font(.system(.caption2, design: .monospaced))
                                            .foregroundColor(lineColor(for: line.type))
                                            .lineLimit(1)
                                            .truncationMode(.tail)

                                        Spacer()
                                    }
                                    .padding(.horizontal, 4)
                                    .background(lineBackground(for: line.type))
                                }
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(Color.secondary.opacity(0.2), lineWidth: 0.5)
                        )
                    }
                }
                .padding(.bottom, 4)
            }

            if data.files.isEmpty && data.summary.isEmpty {
                Text("No changes detected.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .italic()
            }
        }
        .padding(10)
        #if os(macOS)
        .background(Color(NSColor.textBackgroundColor).opacity(0.5))
        #else
        .background(Color(UIColor.systemBackground).opacity(0.5))
        #endif
        .cornerRadius(8)
        .onAppear {
            // Start with all files expanded
            expandedFiles = Set(data.files.map { $0.id })
        }
        .onChange(of: result) {
            // A streaming result grows: re-parse once per change, not per body evaluation.
            parsedBox = ParsedDiff(result)
            expandedFiles = Set(parsedBox.files.map { $0.id })
        }
    }

    private func lineColor(for type: GitDiffLine.LineType) -> Color {
        switch type {
        case .addition: return .green
        case .deletion: return .red
        case .context: return .primary
        case .header: return .cyan
        }
    }

    private func lineBackground(for type: GitDiffLine.LineType) -> Color {
        switch type {
        case .addition: return Color.green.opacity(0.08)
        case .deletion: return Color.red.opacity(0.08)
        case .context: return .clear
        case .header: return Color.cyan.opacity(0.05)
        }
    }
}

// MARK: - Detection Helper

extension String {
    /// Whether this string contains a git_diff tool result that should be rendered visually
    var isGitDiffResult: Bool {
        contains("<!-- GIT_DIFF_RESULT -->")
    }
}

// MARK: - Session changes (workspace git + version stack)

/// Sheet: GitHub-style visual diffs for (1) current git working tree and
/// (2) every agent edit this session as a timeline of before/after hunks.
struct SessionChangesDiffSheet: View {
    @ObservedObject var session: CodeSessionManager
    @Environment(\.dismiss) private var dismiss
    @State private var diffText: String = ""
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var tab: Tab = .timeline
    @State private var expandedEditIDs: Set<UUID> = []

    enum Tab: String, CaseIterable, Identifiable {
        case timeline = "Edit timeline"
        case workingTree = "Git working tree"
        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("View", selection: $tab) {
                    ForEach(Tab.allCases) { t in
                        Text(t.rawValue).tag(t)
                    }
                }
                .pickerStyle(.segmented)
                .padding()

                ScrollView {
                    switch tab {
                    case .timeline:
                        timelineContent
                    case .workingTree:
                        workingTreeContent
                    }
                }
            }
            .navigationTitle("Session Changes")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await loadDiff() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Refresh git working tree")
                }
            }
            .task { await loadDiff() }
        }
        #if os(macOS)
        .frame(minWidth: 780, minHeight: 520)
        #endif
    }

    @ViewBuilder
    private var timelineContent: some View {
        let edits = session.fileVersionStore.recentEditsNewestFirst
        if edits.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("No agent edits yet this session.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text("When the agent write_file / edit_file / multiedit / patch runs, each change appears here with a GitHub-style before/after diff you can expand.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            LazyVStack(alignment: .leading, spacing: 10) {
                Text("\(edits.count) edit(s) · newest first")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal)

                ForEach(edits) { event in
                    sessionEditCard(event)
                }
            }
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private func sessionEditCard(_ event: SessionEditEvent) -> some View {
        let expanded = expandedEditIDs.contains(event.id)
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if expanded { expandedEditIDs.remove(event.id) }
                else { expandedEditIDs.insert(event.id) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Image(systemName: icon(for: event.operation))
                        .foregroundColor(.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(event.path)
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        HStack(spacing: 6) {
                            Text(event.operation)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            Text(event.timestamp, style: .time)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            if event.hasDiff {
                                Text("+\(event.version.additionCount)")
                                    .font(.caption2.monospaced())
                                    .foregroundColor(.green)
                                Text("-\(event.version.deletionCount)")
                                    .font(.caption2.monospaced())
                                    .foregroundColor(.red)
                            } else {
                                Text("snapshot only")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                if event.hasDiff {
                    let diff = event.version.unifiedDiff
                    GitDiffView(result: "<!-- GIT_DIFF_RESULT -->\n```diff\n\(diff)\n```")
                } else {
                    Text("Before snapshot only (after content not recorded for this op).")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                HStack {
                    Button("Restore before-state") {
                        Task {
                            let ok = await session.restoreFileVersion(event.version)
                            if !ok {
                                // best-effort feedback in system console
                                #if os(macOS)
                                TerminalConsole.shared.appendSystem("Could not restore \(event.path)")
                                #endif
                            }
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Write the pre-edit snapshot back to disk (creates a new timeline entry)")
                    Spacer()
                }
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.08))
        .cornerRadius(8)
        .padding(.horizontal)
    }

    @ViewBuilder
    private var workingTreeContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            if isLoading {
                ProgressView("Loading session diffs…")
                    .frame(maxWidth: .infinity)
                    .padding()
            } else if let loadError {
                Text(loadError)
                    .font(.caption)
                    .foregroundColor(.red)
                    .padding()
            } else if diffText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("No uncommitted git changes in the workspace. Edit files (or stage changes) to see a visual diff here.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding()
            } else {
                GitDiffView(result: "<!-- GIT_DIFF_RESULT -->\n" + diffText)
                    .padding(.horizontal, 8)
            }

            let paths = session.fileVersionStore.trackedPaths
            if !paths.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Label("Files versioned this session (undo stack)", systemImage: "clock.arrow.circlepath")
                        .font(.subheadline.weight(.semibold))
                    Text("Use the agent’s undo_edit tool, or open Edit timeline for per-change diffs.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    ForEach(paths, id: \.self) { path in
                        HStack {
                            Image(systemName: "doc.text")
                                .foregroundColor(.secondary)
                            Text(path)
                                .font(.system(.caption, design: .monospaced))
                            Spacer()
                            Text("\(session.fileVersionStore.versionCount(for: path)) version(s)")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .padding(.horizontal)
                .padding(.bottom)
            }
        }
    }

    private func icon(for operation: String) -> String {
        switch operation {
        case "write_file": return "square.and.pencil"
        case "edit_file", "multiedit": return "pencil"
        case "patch": return "bandage"
        case "patch-delete": return "trash"
        case "patch-rename": return "arrow.right.square"
        default: return "doc.badge.gearshape"
        }
    }

    @MainActor
    private func loadDiff() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        guard let root = session.workspaceURLs.first else {
            loadError = "No workspace active."
            diffText = ""
            return
        }
        do {
            let rootURL = root
            let (staged, unstaged): (String, String) = try await MainActor.run {
                let s = try GitService.shared.diff(at: rootURL, ref: nil, staged: true, path: nil)
                let u = try GitService.shared.diff(at: rootURL, ref: nil, staged: false, path: nil)
                return (s, u)
            }
            var combined = ""
            if !staged.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                combined += "## Staged\n" + staged + "\n"
            }
            if !unstaged.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                combined += "## Unstaged\n" + unstaged
            }
            diffText = combined
        } catch {
            loadError = error.localizedDescription
            diffText = ""
        }
    }
}
