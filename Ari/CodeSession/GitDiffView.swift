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
    let id = UUID()
    let filename: String
    let hunks: [GitDiffHunk]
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
    static func parse(_ diffText: String) -> [GitDiffFile] {
        var files: [GitDiffFile] = []
        let lines = diffText.components(separatedBy: "\n")
        var i = 0

        while i < lines.count {
            let line = lines[i]

            // Detect file header: "diff --git a/path b/path"
            if line.hasPrefix("diff --git") {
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

                files.append(GitDiffFile(filename: filename, hunks: hunks))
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

    @State private var expandedFiles: Set<UUID> = []
    @State private var isAllExpanded = true

    private var parsed: (summary: String, files: [GitDiffFile]) {
        let (summary, diffText) = GitDiffParser.extractDiffContent(from: result)
        let files = GitDiffParser.parse(diffText)
        return (summary, files)
    }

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
