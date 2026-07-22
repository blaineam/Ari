//
//  FileVersionStore.swift
//  Ari
//
//  In-memory file version history for undo + visual session timeline.
//  Stores before/after content of each edit/write so we can show GitHub-style
//  diffs for any change during the session. Cleared on conversation switch.
//

import Foundation

struct FileVersion: Identifiable {
    let id: UUID
    let path: String            // Relative path within workspace
    let beforeContent: String   // File content BEFORE the mutation
    var afterContent: String?   // Content AFTER mutation (filled when available)
    let timestamp: Date
    let operation: String       // "write_file", "edit_file", "patch"
    let toolCallID: UUID

    /// Legacy alias used by older call sites / undo.
    var content: String { beforeContent }

    /// Unified diff (GitHub-style) between before and after, or empty if after unknown.
    var unifiedDiff: String {
        guard let after = afterContent else { return "" }
        return FileVersionStore.unifiedDiff(path: path, before: beforeContent, after: after)
    }

    var additionCount: Int {
        unifiedDiff.split(separator: "\n").filter { $0.hasPrefix("+") && !$0.hasPrefix("+++") }.count
    }

    var deletionCount: Int {
        unifiedDiff.split(separator: "\n").filter { $0.hasPrefix("-") && !$0.hasPrefix("---") }.count
    }
}

/// Chronological edit for the session timeline UI.
struct SessionEditEvent: Identifiable {
    let id: UUID
    let path: String
    let operation: String
    let timestamp: Date
    let version: FileVersion
    var hasDiff: Bool { version.afterContent != nil }
}

class FileVersionStore {
    /// path → ordered array of versions (oldest first, most recent last)
    private var versions: [String: [FileVersion]] = [:]

    /// Global chronological log (newest last) for the session timeline.
    private var timeline: [FileVersion] = []

    /// Record the state of a file BEFORE a mutation (edit/write/patch).
    /// Call this with the file's current content just before overwriting it.
    /// Returns the version id so callers can attach after-content.
    @discardableResult
    func recordBeforeState(path: String, content: String, operation: String, toolCallID: UUID) -> UUID {
        let version = FileVersion(
            id: UUID(),
            path: path,
            beforeContent: content,
            afterContent: nil,
            timestamp: Date(),
            operation: operation,
            toolCallID: toolCallID
        )
        versions[path, default: []].append(version)
        timeline.append(version)
        return version.id
    }

    /// Attach the post-mutation content so the timeline can show a real diff.
    func recordAfterState(path: String, content: String, versionID: UUID? = nil) {
        // Prefer matching version id; else last version for path
        if let versionID, let idx = timeline.firstIndex(where: { $0.id == versionID }) {
            timeline[idx].afterContent = content
            if var stack = versions[path],
               let sidx = stack.firstIndex(where: { $0.id == versionID }) {
                stack[sidx].afterContent = content
                versions[path] = stack
            }
            return
        }
        guard var stack = versions[path], !stack.isEmpty else { return }
        var last = stack.removeLast()
        last.afterContent = content
        stack.append(last)
        versions[path] = stack
        if let tidx = timeline.lastIndex(where: { $0.path == path && $0.afterContent == nil }) {
            timeline[tidx].afterContent = content
        }
    }

    /// Get the most recent recorded version for a path (peek, doesn't remove).
    func lastVersion(for path: String) -> FileVersion? {
        versions[path]?.last
    }

    /// Pop the most recent version (used during undo — removes it from stack).
    /// Returns nil if no versions recorded.
    func popLastVersion(for path: String) -> FileVersion? {
        guard var stack = versions[path], !stack.isEmpty else { return nil }
        let version = stack.removeLast()
        if stack.isEmpty {
            versions.removeValue(forKey: path)
        } else {
            versions[path] = stack
        }
        // Keep timeline for audit, but mark popped as "undone" by leaving it
        return version
    }

    /// Number of recorded versions for a path.
    func versionCount(for path: String) -> Int {
        versions[path]?.count ?? 0
    }

    /// All paths that have recorded versions (sorted).
    var trackedPaths: [String] {
        Array(versions.keys).sorted()
    }

    /// Total number of versions across all files.
    var totalVersionCount: Int {
        versions.values.reduce(0) { $0 + $1.count }
    }

    /// Chronological session edits (oldest first).
    var chronologicalEdits: [SessionEditEvent] {
        timeline.map {
            SessionEditEvent(
                id: $0.id,
                path: $0.path,
                operation: $0.operation,
                timestamp: $0.timestamp,
                version: $0
            )
        }
    }

    /// Newest-first for UI.
    var recentEditsNewestFirst: [SessionEditEvent] {
        chronologicalEdits.reversed()
    }

    /// Clear all versions (call on conversation switch, state restore, etc.).
    func clear() {
        versions.removeAll()
        timeline.removeAll()
    }

    // MARK: - Unified diff

    /// Minimal unified diff suitable for GitDiffView / display.
    static func unifiedDiff(path: String, before: String, after: String) -> String {
        if before == after { return "" }
        let oldLines = before.components(separatedBy: "\n")
        let newLines = after.components(separatedBy: "\n")
        // Simple LCS-based line diff (fine for session-scale files)
        let ops = lineDiff(old: oldLines, new: newLines)
        var body: [String] = []
        body.append("diff --git a/\(path) b/\(path)")
        body.append("--- a/\(path)")
        body.append("+++ b/\(path)")
        body.append("@@ session edit @@")
        for op in ops {
            switch op {
            case .equal(let s): body.append(" \(s)")
            case .delete(let s): body.append("-\(s)")
            case .insert(let s): body.append("+\(s)")
            }
        }
        return body.joined(separator: "\n")
    }

    private enum DiffOp {
        case equal(String)
        case delete(String)
        case insert(String)
    }

    /// Myers-ish simple LCS line diff (O(nm) — ok for typical source files).
    private static func lineDiff(old: [String], new: [String]) -> [DiffOp] {
        let n = old.count
        let m = new.count
        // Cap pathological sizes
        if n * m > 2_000_000 {
            // Fallback: whole-file replace
            var ops: [DiffOp] = old.map { .delete($0) }
            ops.append(contentsOf: new.map { .insert($0) })
            return ops
        }
        var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in 0..<n {
            for j in 0..<m {
                if old[i] == new[j] {
                    dp[i + 1][j + 1] = dp[i][j] + 1
                } else {
                    dp[i + 1][j + 1] = max(dp[i + 1][j], dp[i][j + 1])
                }
            }
        }
        var ops: [DiffOp] = []
        var i = n, j = m
        while i > 0 || j > 0 {
            if i > 0, j > 0, old[i - 1] == new[j - 1] {
                ops.append(.equal(old[i - 1]))
                i -= 1; j -= 1
            } else if j > 0, (i == 0 || dp[i][j - 1] >= dp[i - 1][j]) {
                ops.append(.insert(new[j - 1]))
                j -= 1
            } else {
                ops.append(.delete(old[i - 1]))
                i -= 1
            }
        }
        return ops.reversed()
    }
}
