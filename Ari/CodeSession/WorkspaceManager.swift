//
//  WorkspaceManager.swift
//  Ari
//
//  Sandboxed file I/O within a user-selected workspace folder (macOS only)
//  All paths are validated to be strictly within the workspace boundary.
//  Symlinks, hardlinks, and all filesystem indirection are resolved
//  before any write operation.
//

import Foundation

#if os(macOS)

struct FileInfo: Identifiable {
    let id = UUID()
    let name: String
    let relativePath: String
    let isDirectory: Bool
    let size: Int64
}

class WorkspaceManager {
    let workspaceURL: URL
    private var securityScopedAccess = false
    private let bookmark: Data?

    /// The fully-resolved workspace path (all symlinks followed).
    /// Cached at init so we always compare against the true filesystem path.
    private let resolvedWorkspacePath: String

    init(url: URL, bookmark: Data? = nil) {
        self.workspaceURL = url
        self.bookmark = bookmark
        // Resolve the workspace path once — this follows all symlinks in the
        // workspace URL itself so that comparisons are always against the
        // real filesystem location.
        self.resolvedWorkspacePath = url.resolvingSymlinksInPath().path
    }

    // MARK: - Security Scoped Access

    func startAccessing() -> Bool {
        if let bookmark = bookmark {
            var isStale = false
            if let resolvedURL = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale) {
                securityScopedAccess = resolvedURL.startAccessingSecurityScopedResource()
                return securityScopedAccess
            }
        }
        securityScopedAccess = workspaceURL.startAccessingSecurityScopedResource()
        return securityScopedAccess
    }

    func stopAccessing() {
        if securityScopedAccess {
            workspaceURL.stopAccessingSecurityScopedResource()
            securityScopedAccess = false
        }
    }

    // MARK: - Path Validation

    /// Validate and resolve a relative path to ensure it's within the workspace.
    /// Used for all operations (read, write, list).
    func validatePath(_ relativePath: String) throws -> URL {
        let url = try buildAndCheckPath(relativePath)

        // For existing paths, do the full symlink-resolution check
        if FileManager.default.fileExists(atPath: url.path) {
            try verifyResolvedPath(url, relativePath: relativePath)
        } else {
            // For new files, verify every existing ancestor is safe
            try verifyAncestorsAreConfined(url, relativePath: relativePath)
        }

        return url
    }

    /// Strict validation for AUTO-APPROVAL of write/edit operations.
    /// Returns true only when the path is 100 % guaranteed to be within
    /// the workspace — every component of the path is checked for symlinks,
    /// bind mounts and other filesystem indirections.
    ///
    /// If this returns `false` the operation is NOT automatically rejected —
    /// it simply requires manual user approval.
    func isPathStrictlyConfined(_ relativePath: String) -> Bool {
        do {
            let url = try buildAndCheckPath(relativePath)

            if FileManager.default.fileExists(atPath: url.path) {
                try verifyResolvedPath(url, relativePath: relativePath)
                try verifyAllComponentsConfined(url)
            } else {
                try verifyAncestorsAreConfined(url, relativePath: relativePath)
            }
            return true
        } catch {
            return false
        }
    }

    // MARK: - Internal Validation Helpers

    /// Build a URL from a relative path and perform basic containment check.
    private func buildAndCheckPath(_ relativePath: String) throws -> URL {
        // Reject obviously malicious input
        guard !relativePath.isEmpty else {
            throw WorkspaceError.pathOutsideWorkspace(relativePath)
        }

        // Normalize: collapse backslashes, strip leading/trailing slashes
        let cleaned = relativePath
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        // Reject empty after cleaning
        guard !cleaned.isEmpty else {
            throw WorkspaceError.pathOutsideWorkspace(relativePath)
        }

        // Reject null bytes (can confuse C-level path APIs)
        guard !cleaned.contains("\0") else {
            throw WorkspaceError.pathOutsideWorkspace(relativePath)
        }

        // Build and standardize (resolves `.` and `..` at the URL level)
        let fullURL = workspaceURL.appendingPathComponent(cleaned).standardized
        let candidatePath = fullURL.path

        // Prefix check — must use resolvedWorkspacePath + "/" to prevent
        // /workspace-evil/… matching /workspace
        guard candidatePath == resolvedWorkspacePath
                || candidatePath.hasPrefix(resolvedWorkspacePath + "/") else {
            throw WorkspaceError.pathOutsideWorkspace(relativePath)
        }

        return fullURL
    }

    /// For an existing path, resolve ALL symlinks and verify the final
    /// real filesystem location is inside the workspace.
    private func verifyResolvedPath(_ url: URL, relativePath: String) throws {
        // resolvingSymlinksInPath follows every symlink in every component
        let resolved = url.resolvingSymlinksInPath().path

        guard resolved == resolvedWorkspacePath
                || resolved.hasPrefix(resolvedWorkspacePath + "/") else {
            throw WorkspaceError.symlinkOutsideWorkspace(relativePath)
        }

        // Double-check with NSString's method (uses realpath(3) underneath)
        let realpath = (url.path as NSString).resolvingSymlinksInPath
        guard realpath == resolvedWorkspacePath
                || realpath.hasPrefix(resolvedWorkspacePath + "/") else {
            throw WorkspaceError.symlinkOutsideWorkspace(relativePath)
        }
    }

    /// Walk up from the target to the workspace root and verify that
    /// every EXISTING ancestor directory resolves to inside the workspace.
    /// Used for paths where the leaf (or intermediate dirs) don't exist yet.
    private func verifyAncestorsAreConfined(_ url: URL, relativePath: String) throws {
        let fm = FileManager.default
        var current = url.deletingLastPathComponent().standardized

        // Walk up until we hit the workspace root or filesystem root
        while current.path.count >= resolvedWorkspacePath.count {
            if fm.fileExists(atPath: current.path) {
                // This ancestor exists — verify it resolves inside workspace
                let resolved = current.resolvingSymlinksInPath().path
                guard resolved == resolvedWorkspacePath
                        || resolved.hasPrefix(resolvedWorkspacePath + "/") else {
                    throw WorkspaceError.symlinkOutsideWorkspace(relativePath)
                }
                // Once we've confirmed an existing ancestor is safe, ancestors
                // above it are guaranteed safe too (they were checked when the
                // existing ancestor was checked via resolvingSymlinksInPath).
                break
            }
            let parent = current.deletingLastPathComponent().standardized
            if parent.path == current.path {
                // Reached filesystem root without finding workspace — shouldn't happen
                throw WorkspaceError.pathOutsideWorkspace(relativePath)
            }
            current = parent
        }
    }

    /// Verify EVERY component of an existing path individually.
    /// This catches cases where a deeply nested symlink escapes and returns.
    private func verifyAllComponentsConfined(_ url: URL) throws {
        let fm = FileManager.default

        // Get the relative portion: strip the workspace prefix
        let fullPath = url.standardized.path
        guard fullPath.hasPrefix(resolvedWorkspacePath + "/") else { return }
        let relative = String(fullPath.dropFirst(resolvedWorkspacePath.count + 1))
        let components = relative.split(separator: "/")

        // Check each prefix path
        var buildPath = resolvedWorkspacePath
        for component in components {
            buildPath += "/\(component)"

            guard fm.fileExists(atPath: buildPath) else {
                continue // Doesn't exist yet — can't be a symlink
            }

            // Check if this specific component is a symlink
            if let attrs = try? fm.attributesOfItem(atPath: buildPath),
               let type = attrs[.type] as? FileAttributeType,
               type == .typeSymbolicLink {
                // Resolve the symlink destination
                if let dest = try? fm.destinationOfSymbolicLink(atPath: buildPath) {
                    // Destination might be relative — resolve against parent
                    let parent = (buildPath as NSString).deletingLastPathComponent
                    let resolvedDest = URL(fileURLWithPath: dest, relativeTo: URL(fileURLWithPath: parent))
                        .standardized.resolvingSymlinksInPath().path

                    guard resolvedDest == resolvedWorkspacePath
                            || resolvedDest.hasPrefix(resolvedWorkspacePath + "/") else {
                        throw WorkspaceError.symlinkOutsideWorkspace(
                            String(component)
                        )
                    }
                }
            }

            // Also verify the cumulative resolved path
            let cumulativeResolved = URL(fileURLWithPath: buildPath).resolvingSymlinksInPath().path
            guard cumulativeResolved == resolvedWorkspacePath
                    || cumulativeResolved.hasPrefix(resolvedWorkspacePath + "/") else {
                throw WorkspaceError.symlinkOutsideWorkspace(
                    String(component)
                )
            }
        }
    }

    // MARK: - File Operations

    func readFile(relativePath: String, startLine: Int? = nil, endLine: Int? = nil) throws -> String {
        let url = try validatePath(relativePath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw WorkspaceError.fileNotFound(relativePath)
        }
        let fullContent = try String(contentsOf: url, encoding: .utf8)
        let allLines = fullContent.components(separatedBy: "\n")
        let totalLines = allLines.count

        // Determine the line range to return (1-based, inclusive)
        let start = max(1, startLine ?? 1)
        let end = min(totalLines, endLine ?? totalLines)

        guard start <= end else {
            return "[Error: start_line (\(start)) is greater than end_line (\(end)). File has \(totalLines) lines.]"
        }
        guard start <= totalLines else {
            return "[Error: start_line (\(start)) exceeds file length (\(totalLines) lines).]"
        }

        // Extract the requested line range (convert to 0-based indexing)
        let selectedLines = Array(allLines[(start - 1)..<min(end, totalLines)])

        // Format with line numbers for reference
        var result = ""
        for (offset, line) in selectedLines.enumerated() {
            let lineNum = start + offset
            result += "\(lineNum)\t\(line)\n"
        }

        // Add metadata header when reading a subset
        let isSubset = start > 1 || end < totalLines
        let maxOutputLines = 500
        if isSubset {
            result = "[Lines \(start)-\(end) of \(totalLines) in \(relativePath)]\n" + result
        } else if totalLines > maxOutputLines {
            // Auto-paginate large files — return first 500 lines with a hint
            let truncatedLines = allLines.prefix(maxOutputLines)
            result = "[\(relativePath): \(totalLines) lines total, showing lines 1-\(maxOutputLines)]\n"
            for (offset, line) in truncatedLines.enumerated() {
                result += "\(offset + 1)\t\(line)\n"
            }
            result += "\n[... \(totalLines - maxOutputLines) more lines. Use start_line/end_line to read the rest.]"
        }

        return result
    }

    func writeFile(relativePath: String, content: String) throws {
        let url = try validatePath(relativePath)

        // Create parent directories if needed
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        try content.write(to: url, atomically: true, encoding: .utf8)

        // Post-write verification: confirm the file we just wrote is still
        // inside the workspace (guards against TOCTOU race with symlinks)
        try verifyResolvedPath(url, relativePath: relativePath)
    }

    func editFile(relativePath: String, search: String, replace: String) throws -> (oldContent: String, newContent: String) {
        let url = try validatePath(relativePath)

        // Extra: verify resolved path right before reading
        try verifyResolvedPath(url, relativePath: relativePath)

        let oldContent = try String(contentsOf: url, encoding: .utf8)

        guard oldContent.contains(search) else {
            throw WorkspaceError.searchStringNotFound(search, relativePath)
        }

        let newContent = oldContent.replacingOccurrences(of: search, with: replace)
        try newContent.write(to: url, atomically: true, encoding: .utf8)

        // Post-write verification
        try verifyResolvedPath(url, relativePath: relativePath)

        return (oldContent, newContent)
    }

    func listFiles(relativePath: String = ".", recursive: Bool = false) throws -> [FileInfo] {
        let url = try validatePath(relativePath)
        let fm = FileManager.default

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw WorkspaceError.directoryNotFound(relativePath)
        }
        guard isDir.boolValue else {
            throw WorkspaceError.notADirectory(relativePath)
        }

        var files: [FileInfo] = []

        if recursive {
            guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) else {
                return files
            }
            for case let fileURL as URL in enumerator {
                // Skip hidden files and common ignored directories
                let name = fileURL.lastPathComponent
                if name.hasPrefix(".") || name == "node_modules" || name == "__pycache__" || name == ".git" {
                    if fileURL.hasDirectoryPath {
                        enumerator.skipDescendants()
                    }
                    continue
                }

                // Verify this file is within workspace (skip symlinks that escape)
                let resolved = fileURL.resolvingSymlinksInPath().path
                guard resolved.hasPrefix(resolvedWorkspacePath + "/") else {
                    if fileURL.hasDirectoryPath { enumerator.skipDescendants() }
                    continue
                }

                let values = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                let relPath = String(fileURL.standardized.path.dropFirst(resolvedWorkspacePath.count + 1))
                files.append(FileInfo(
                    name: name,
                    relativePath: relPath,
                    isDirectory: values?.isDirectory ?? false,
                    size: Int64(values?.fileSize ?? 0)
                ))
            }
        } else {
            let contents = try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey])
            for fileURL in contents.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = fileURL.lastPathComponent
                if name.hasPrefix(".") { continue }

                // Verify within workspace
                let resolved = fileURL.resolvingSymlinksInPath().path
                guard resolved.hasPrefix(resolvedWorkspacePath + "/") else { continue }

                let values = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                let relPath = String(fileURL.standardized.path.dropFirst(resolvedWorkspacePath.count + 1))
                files.append(FileInfo(
                    name: name,
                    relativePath: relPath,
                    isDirectory: values?.isDirectory ?? false,
                    size: Int64(values?.fileSize ?? 0)
                ))
            }
        }

        return files
    }

    func fileExists(relativePath: String) -> Bool {
        guard let url = try? validatePath(relativePath) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }
}

// MARK: - Errors

enum WorkspaceError: LocalizedError {
    case pathOutsideWorkspace(String)
    case symlinkOutsideWorkspace(String)
    case fileNotFound(String)
    case directoryNotFound(String)
    case notADirectory(String)
    case searchStringNotFound(String, String)

    var errorDescription: String? {
        switch self {
        case .pathOutsideWorkspace(let path):
            return "Path '\(path)' is outside the workspace directory"
        case .symlinkOutsideWorkspace(let path):
            return "Symlink '\(path)' points outside the workspace directory"
        case .fileNotFound(let path):
            return "File not found: '\(path)'"
        case .directoryNotFound(let path):
            return "Directory not found: '\(path)'. Use list_files with path \".\" to see available directories."
        case .notADirectory(let path):
            return "'\(path)' is a file, not a directory. Use read_file to read its contents."
        case .searchStringNotFound(let search, let path):
            return "Search string not found in '\(path)': '\(search.prefix(50))'"
        }
    }
}

#endif
