//
//  FileVersionStore.swift
//  Ari
//
//  In-memory file version history for undo support during code editing sessions.
//  Stores before-state of files prior to each edit/write so they can be reverted.
//  Cleared on conversation switch — not persisted to disk.
//

import Foundation

#if os(macOS)

struct FileVersion {
    let path: String            // Relative path within workspace
    let content: String         // File content BEFORE the mutation
    let timestamp: Date
    let operation: String       // "write_file", "edit_file", "patch"
    let toolCallID: UUID
}

class FileVersionStore {
    /// path → ordered array of versions (oldest first, most recent last)
    private var versions: [String: [FileVersion]] = [:]

    /// Record the state of a file BEFORE a mutation (edit/write/patch).
    /// Call this with the file's current content just before overwriting it.
    func recordBeforeState(path: String, content: String, operation: String, toolCallID: UUID) {
        let version = FileVersion(
            path: path,
            content: content,
            timestamp: Date(),
            operation: operation,
            toolCallID: toolCallID
        )
        versions[path, default: []].append(version)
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

    /// Clear all versions (call on conversation switch, state restore, etc.).
    func clear() {
        versions.removeAll()
    }
}

#endif
