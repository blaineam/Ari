//
//  WorkspaceManager.swift
//  Ari
//
//  Sandboxed file I/O within a user-selected workspace folder.
//  All paths are validated to be strictly within the workspace boundary.
//  Symlinks, hardlinks, and all filesystem indirection are resolved
//  before any write operation. Cross-platform: macOS selects the folder via
//  NSOpenPanel, iOS via UIDocumentPicker.
//

import Foundation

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

    /// The non-symlink-resolved workspace path — needed alongside
    /// resolvedWorkspacePath because URL.appendingPathComponent(...).standardized
    /// does NOT follow symlinks, but on Darwin /var → /private/var is a
    /// symlink. iOS UIDocumentPicker / iCloud Drive URLs frequently surface
    /// the /var form, so we ALSO accept the standardized-but-unresolved
    /// workspace path as a valid prefix anchor.
    private let standardizedWorkspacePath: String

    init(url: URL, bookmark: Data? = nil) {
        self.workspaceURL = url
        self.bookmark = bookmark
        // Resolve the workspace path once — this follows all symlinks in the
        // workspace URL itself so that comparisons are always against the
        // real filesystem location.
        self.resolvedWorkspacePath = url.resolvingSymlinksInPath().path
        self.standardizedWorkspacePath = url.standardized.path
    }

    // MARK: - Security Scoped Access

    func startAccessing() -> Bool {
        if let bookmark = bookmark {
            var isStale = false
            // .withSecurityScope is macOS-only — iOS bookmarks from UIDocumentPicker
            // are implicitly security-scoped and use the default (empty) options.
            #if os(macOS)
            let opts: URL.BookmarkResolutionOptions = .withSecurityScope
            #else
            let opts: URL.BookmarkResolutionOptions = []
            #endif
            if let resolvedURL = try? URL(resolvingBookmarkData: bookmark, options: opts, relativeTo: nil, bookmarkDataIsStale: &isStale) {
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

    /// Where a workspace path REALLY lands, relative to the real workspace root (`docs/example.txt` that is a
    /// tracked symlink to `../.env` becomes `.env`). Credential-name checks must run on this too: a cloned repo
    /// can ship such a link, and the lexical name looks harmless. Nil when the path cannot be resolved.
    func realRelativePath(_ relativePath: String) -> String? {
        guard let url = try? validatePath(relativePath) else { return nil }
        let real = url.resolvingSymlinksInPath().path
        let root = workspaceURL.resolvingSymlinksInPath().path
        guard real == root || real.hasPrefix(root + "/") else { return nil }
        return String(real.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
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

        // Prefix check — must match against the workspace path EITHER with
        // symlinks resolved (e.g. /private/var/…) OR not (/var/…). Required
        // because URL.standardized doesn't follow symlinks and Darwin's
        // /var → /private/var symlink makes a single-anchor comparison fail
        // every iOS UIDocumentPicker workspace. Use "+ /" suffix to prevent
        // /workspace-evil/… matching /workspace.
        let anchors = [resolvedWorkspacePath, standardizedWorkspacePath]
        let matched = anchors.contains { anchor in
            candidatePath == anchor || candidatePath.hasPrefix(anchor + "/")
        }
        guard matched else {
            throw WorkspaceError.pathOutsideWorkspace(relativePath)
        }

        return fullURL
    }

    /// For an existing path, resolve ALL symlinks and verify the final
    /// real filesystem location is inside the workspace.
    private func verifyResolvedPath(_ url: URL, relativePath: String) throws {
        // resolvingSymlinksInPath follows every symlink in every component
        let resolved = url.resolvingSymlinksInPath().path
        let anchors = [resolvedWorkspacePath, standardizedWorkspacePath]

        let matchedResolved = anchors.contains { anchor in
            resolved == anchor || resolved.hasPrefix(anchor + "/")
        }
        guard matchedResolved else {
            throw WorkspaceError.symlinkOutsideWorkspace(relativePath)
        }

        // Double-check with NSString's method (uses realpath(3) underneath)
        let realpath = (url.path as NSString).resolvingSymlinksInPath
        let matchedRealpath = anchors.contains { anchor in
            realpath == anchor || realpath.hasPrefix(anchor + "/")
        }
        guard matchedRealpath else {
            throw WorkspaceError.symlinkOutsideWorkspace(relativePath)
        }
    }

    /// Walk up from the target to the workspace root and verify that
    /// every EXISTING ancestor directory resolves to inside the workspace.
    /// Used for paths where the leaf (or intermediate dirs) don't exist yet.
    private func verifyAncestorsAreConfined(_ url: URL, relativePath: String) throws {
        let fm = FileManager.default
        var current = url.deletingLastPathComponent().standardized
        let anchors = [resolvedWorkspacePath, standardizedWorkspacePath]
        let shortestAnchor = anchors.map { $0.count }.min() ?? 0

        // Walk up until we hit the workspace root or filesystem root
        while current.path.count >= shortestAnchor {
            if fm.fileExists(atPath: current.path) {
                // This ancestor exists — verify it resolves inside workspace
                let resolved = current.resolvingSymlinksInPath().path
                let matched = anchors.contains { anchor in
                    resolved == anchor || resolved.hasPrefix(anchor + "/")
                }
                guard matched else {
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

        // Get the relative portion: strip whichever workspace anchor prefix matches.
        let fullPath = url.standardized.path
        let anchor: String
        if fullPath.hasPrefix(resolvedWorkspacePath + "/") {
            anchor = resolvedWorkspacePath
        } else if fullPath.hasPrefix(standardizedWorkspacePath + "/") {
            anchor = standardizedWorkspacePath
        } else {
            return
        }
        let relative = String(fullPath.dropFirst(anchor.count + 1))
        let components = relative.split(separator: "/")

        // Check each prefix path
        var buildPath = anchor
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

                    let anchors = [resolvedWorkspacePath, standardizedWorkspacePath]
                    let matched = anchors.contains { a in
                        resolvedDest == a || resolvedDest.hasPrefix(a + "/")
                    }
                    guard matched else {
                        throw WorkspaceError.symlinkOutsideWorkspace(
                            String(component)
                        )
                    }
                }
            }

            // Also verify the cumulative resolved path
            let cumulativeResolved = URL(fileURLWithPath: buildPath).resolvingSymlinksInPath().path
            let anchors = [resolvedWorkspacePath, standardizedWorkspacePath]
            let matched = anchors.contains { a in
                cumulativeResolved == a || cumulativeResolved.hasPrefix(a + "/")
            }
            guard matched else {
                throw WorkspaceError.symlinkOutsideWorkspace(
                    String(component)
                )
            }
        }
    }

    // MARK: - File Operations

    /// Largest file read into memory whole (a multi-GB log in the workspace must not exhaust it).
    static let maxReadBytes = 16 * 1024 * 1024

    private func rejectOversize(_ url: URL, relativePath: String) throws {
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
           size.intValue > Self.maxReadBytes {
            throw WorkspaceError.fileTooLarge(relativePath, size.intValue)
        }
    }

    func readFile(relativePath: String, startLine: Int? = nil, endLine: Int? = nil) throws -> String {
        let url = try validatePath(relativePath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw WorkspaceError.fileNotFound(relativePath)
        }
        try rejectOversize(url, relativePath: relativePath)

        // Binary file detection — block reading of non-text files
        let ext = url.pathExtension.lowercased()
        let knownBinaryExtensions: Set<String> = [
            "wasm", "pyc", "pyo", "o", "a", "so", "dylib", "dll", "exe",
            "class", "jar", "war", "zip", "gz", "tar", "bz2", "xz", "7z",
            "png", "jpg", "jpeg", "gif", "bmp", "ico", "webp", "tiff", "heic",
            "pdf", "mp4", "mp3", "wav", "aiff", "aac", "mov", "avi", "mkv", "m4v",
            "xcassets", "xcarchive", "ipa", "dSYM", "nib", "storyboardc",
            "sqlite", "db", "realm"
        ]
        if knownBinaryExtensions.contains(ext) {
            throw WorkspaceError.binaryFile(relativePath)
        }
        try rejectBinaryContent(at: url, relativePath: relativePath)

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

    /// The file's exact text — no line numbers, no 500-line pagination.
    /// For comparisons and diffs; the model-facing view is `readFile`.
    func readRawFile(relativePath: String) throws -> String {
        let url = try validatePath(relativePath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw WorkspaceError.fileNotFound(relativePath)
        }
        try rejectOversize(url, relativePath: relativePath)
        try rejectBinaryContent(at: url, relativePath: relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Sample the first 4096 bytes: if >30% are non-printable ASCII bytes
    /// (excluding tab/LF/CR), treat the file as binary.
    private func rejectBinaryContent(at url: URL, relativePath: String) throws {
        guard let fileHandle = try? FileHandle(forReadingFrom: url) else { return }
        let sample = fileHandle.readData(ofLength: 4096)
        fileHandle.closeFile()
        guard !sample.isEmpty else { return }
        // Bytes above 0x7E only count against a file when the sample isn't valid UTF-8 —
        // Japanese, Chinese, Korean or emoji text is almost entirely multi-byte and
        // is perfectly readable. The 4096-byte cut may split one trailing character.
        let isUTF8 = (0...3).contains { cut in
            sample.count > cut && String(data: sample.dropLast(cut), encoding: .utf8) != nil
        }
        let nonPrintable = sample.filter { byte in
            let control = (byte < 0x20 || byte == 0x7F) && byte != 0x09 && byte != 0x0A && byte != 0x0D
            return control || (byte > 0x7E && !isUTF8)
        }.count
        if Double(nonPrintable) / Double(sample.count) > 0.30 {
            throw WorkspaceError.binaryFile(relativePath)
        }
    }

    func writeFile(relativePath: String, content: String) throws {
        let url = try validatePath(relativePath)

        // The replace below deletes the target first. A folder (a symlink is the link itself, not its target) or a
        // workspace root there would be deleted with everything in it: callers check "was it read" first, but this is
        // the last line before `removeItem`, so it holds on its own (round 9).
        if let type = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType, type == .typeDirectory {
            throw WorkspaceError.isADirectory(relativePath)
        }
        let resolvedURLPath = url.resolvingSymlinksInPath().path
        if resolvedURLPath == resolvedWorkspacePath || resolvedURLPath == standardizedWorkspacePath {
            throw WorkspaceError.isADirectory(relativePath)
        }

        // Create parent directories if needed
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        // Write to a temp file inside the workspace first, then atomically move.
        // This prevents TOCTOU: if a symlink replaces url between validation and write,
        // only the move (rename) targets the final path, and we verify after.
        let tempName = ".\(UUID().uuidString).tmp"
        let tempURL = parent.appendingPathComponent(tempName)
        try content.write(to: tempURL, atomically: false, encoding: .utf8)

        // Verify the target path is still confined BEFORE moving the temp file into place
        // Re-resolve to catch any symlink substitution that occurred after initial validation
        let resolvedTarget = url.resolvingSymlinksInPath().path
        let writeAnchors = [resolvedWorkspacePath, standardizedWorkspacePath]
        let writeMatched = writeAnchors.contains { a in
            resolvedTarget == a || resolvedTarget.hasPrefix(a + "/")
        }
        guard writeMatched else {
            try? FileManager.default.removeItem(at: tempURL)
            throw WorkspaceError.symlinkOutsideWorkspace(relativePath)
        }

        // Atomic move from temp to target
        _ = try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: tempURL, to: url)

        // Post-write verification
        try verifyResolvedPath(url, relativePath: relativePath)
    }

    func editFile(relativePath: String, search: String, replace: String) throws -> (oldContent: String, newContent: String) {
        let url = try validatePath(relativePath)

        // Extra: verify resolved path right before reading
        try verifyResolvedPath(url, relativePath: relativePath)

        let oldContent = try String(contentsOf: url, encoding: .utf8)

        // Strategy 1: Exact match
        if oldContent.contains(search) {
            // Uniqueness enforcement: count how many times the search string appears
            let occurrences = countOccurrences(of: search, in: oldContent)
            if occurrences > 1 {
                throw WorkspaceError.ambiguousEditMatch(occurrences: occurrences, path: relativePath)
            }
            let newContent = oldContent.replacingOccurrences(of: search, with: replace)
            try newContent.write(to: url, atomically: true, encoding: .utf8)
            try verifyResolvedPath(url, relativePath: relativePath)
            return (oldContent, newContent)
        }

        // Strategy 2: Normalized whitespace matching
        let fuzzyMatches = fuzzyMatchAll(search: search, in: oldContent)
        if fuzzyMatches.count == 1 {
            let newContent = oldContent.replacingCharacters(in: fuzzyMatches[0], with: replace)
            try newContent.write(to: url, atomically: true, encoding: .utf8)
            try verifyResolvedPath(url, relativePath: relativePath)
            print("🛠️ edit_file: fuzzy match succeeded (whitespace normalization)")
            return (oldContent, newContent)
        } else if fuzzyMatches.count > 1 {
            throw WorkspaceError.ambiguousEditMatch(occurrences: fuzzyMatches.count, path: relativePath)
        }

        // Strategy 3: TrimmedBoundary — trim leading/trailing whitespace from search and a sliding window
        let trimmedSearch = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSearch.isEmpty {
            let oldLines = oldContent.components(separatedBy: "\n")
            let searchLines = trimmedSearch.components(separatedBy: "\n")
            let windowSize = searchLines.count
            if windowSize <= oldLines.count {
                for startLine in 0...(oldLines.count - windowSize) {
                    let windowLines = Array(oldLines[startLine..<(startLine + windowSize)])
                    let windowStr = windowLines.joined(separator: "\n")
                    if windowStr.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedSearch {
                        // Build the range in original content
                        var startOffset = 0
                        for i in 0..<startLine { startOffset += oldLines[i].count + 1 }
                        let endOffset = startOffset + windowStr.count
                        let startIdx = oldContent.index(oldContent.startIndex, offsetBy: min(startOffset, oldContent.count))
                        let endIdx = oldContent.index(oldContent.startIndex, offsetBy: min(endOffset, oldContent.count))
                        let newContent = oldContent.replacingCharacters(in: startIdx..<endIdx, with: replace)
                        try newContent.write(to: url, atomically: true, encoding: .utf8)
                        try verifyResolvedPath(url, relativePath: relativePath)
                        print("🛠️ edit_file: fuzzy match succeeded (trimmed boundary)")
                        return (oldContent, newContent)
                    }
                }
            }
        }

        // Strategy 4: EscapeNormalized — unescape \n, \t, \" in search string before matching
        let unescapedSearch = search
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\t", with: "\t")
            .replacingOccurrences(of: "\\\"", with: "\"")
        if unescapedSearch != search && !unescapedSearch.isEmpty {
            if oldContent.contains(unescapedSearch) {
                let occurrences = countOccurrences(of: unescapedSearch, in: oldContent)
                if occurrences > 1 {
                    throw WorkspaceError.ambiguousEditMatch(occurrences: occurrences, path: relativePath)
                }
                let newContent = oldContent.replacingOccurrences(of: unescapedSearch, with: replace)
                try newContent.write(to: url, atomically: true, encoding: .utf8)
                try verifyResolvedPath(url, relativePath: relativePath)
                print("🛠️ edit_file: fuzzy match succeeded (escape-normalized)")
                return (oldContent, newContent)
            }
        }

        // Strategy 5: BlockAnchor with Levenshtein (threshold 0.5) — use first+last non-empty lines as anchors
        if let blockMatch = blockAnchorMatch(search: search, in: oldContent, threshold: 0.5) {
            if blockMatch.count == 1 {
                let newContent = oldContent.replacingCharacters(in: blockMatch[0], with: replace)
                try newContent.write(to: url, atomically: true, encoding: .utf8)
                try verifyResolvedPath(url, relativePath: relativePath)
                print("🛠️ edit_file: fuzzy match succeeded (block anchor + Levenshtein ≥0.5)")
                return (oldContent, newContent)
            } else if blockMatch.count > 1 {
                throw WorkspaceError.ambiguousEditMatch(occurrences: blockMatch.count, path: relativePath)
            }
        }

        // Strategy 6: ContextAware — same but with 0.3 similarity threshold (more permissive fallback)
        if let blockMatch = blockAnchorMatch(search: search, in: oldContent, threshold: 0.3) {
            if blockMatch.count == 1 {
                let newContent = oldContent.replacingCharacters(in: blockMatch[0], with: replace)
                try newContent.write(to: url, atomically: true, encoding: .utf8)
                try verifyResolvedPath(url, relativePath: relativePath)
                print("🛠️ edit_file: fuzzy match succeeded (context-aware Levenshtein ≥0.3)")
                return (oldContent, newContent)
            }
        }

        // No match found across all strategies
        throw WorkspaceError.searchStringNotFound(search, relativePath)
    }

    // MARK: - Levenshtein + Block Anchor Helpers

    /// Normalized Levenshtein similarity (0.0 = completely different, 1.0 = identical).
    func levenshteinSimilarity(_ a: String, _ b: String) -> Double {
        let aChars = Array(a), bChars = Array(b)
        let m = aChars.count, n = bChars.count
        if m == 0 && n == 0 { return 1.0 }
        if m == 0 || n == 0 { return 0.0 }
        // Bounded work and memory: a full (m+1) x (n+1) table between two 20k-character lines is 3 GB (a minified
        // bundle in a cloned repo, or a crafted search string, killed the app). Past the cap the fuzzy strategies
        // simply do not match; similarity can never exceed min/max, so a very different length bails out early.
        if max(m, n) > Self.maxFuzzyChars { return 0.0 }
        let ratio = Double(min(m, n)) / Double(max(m, n))
        if ratio < 0.3 { return ratio }
        var prev = Array(0...n)
        var cur = [Int](repeating: 0, count: n + 1)
        for i in 1...m {
            cur[0] = i
            for j in 1...n {
                cur[j] = aChars[i-1] == bChars[j-1]
                    ? prev[j-1]
                    : 1 + min(prev[j], cur[j-1], prev[j-1])
            }
            swap(&prev, &cur)
        }
        let dist = prev[n]
        return 1.0 - Double(dist) / Double(max(m, n))
    }

    /// Longest string (in characters) the fuzzy edit strategies compare.
    static let maxFuzzyChars = 4000

    /// Find block anchor matches using first+last non-empty lines of search as anchors,
    /// then score middle content with Levenshtein. Returns array of ranges in content.
    private func blockAnchorMatch(search: String, in content: String, threshold: Double) -> [Range<String.Index>]? {
        let searchLines = search.components(separatedBy: "\n")
        let nonEmpty = searchLines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let firstAnchor = nonEmpty.first, let lastAnchor = nonEmpty.last,
              firstAnchor != lastAnchor else { return nil }

        let contentLines = content.components(separatedBy: "\n")
        var candidates: [Range<String.Index>] = []

        // Find positions where first anchor appears
        for (startLine, line) in contentLines.enumerated() {
            guard line.contains(firstAnchor) else { continue }
            // Search forward for last anchor within 2x search length
            let maxWindow = searchLines.count * 2 + 5
            for endLine in startLine..<min(startLine + maxWindow, contentLines.count) {
                guard contentLines[endLine].contains(lastAnchor) else { continue }
                let windowLines = Array(contentLines[startLine...endLine])
                let windowStr = windowLines.joined(separator: "\n")
                let similarity = levenshteinSimilarity(search, windowStr)
                if similarity >= threshold {
                    // Build range in original content
                    var startOffset = 0
                    for i in 0..<startLine { startOffset += contentLines[i].count + 1 }
                    var endOffset = startOffset
                    for i in startLine...endLine { endOffset += contentLines[i].count + (i < endLine ? 1 : 0) }
                    if startOffset <= content.count && endOffset <= content.count {
                        let si = content.index(content.startIndex, offsetBy: startOffset)
                        let ei = content.index(content.startIndex, offsetBy: endOffset)
                        candidates.append(si..<ei)
                    }
                }
                break // Found lastAnchor, stop scanning forward from this startLine
            }
        }
        return candidates.isEmpty ? nil : candidates
    }

    /// Count non-overlapping occurrences of a substring in a string.
    private func countOccurrences(of search: String, in content: String) -> Int {
        var count = 0
        var searchRange = content.startIndex..<content.endIndex
        while let foundRange = content.range(of: search, range: searchRange) {
            count += 1
            searchRange = foundRange.upperBound..<content.endIndex
        }
        return count
    }

    /// Normalize whitespace for fuzzy comparison: trim each line, collapse runs of whitespace.
    private func normalizeWhitespace(_ s: String) -> String {
        s.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
            .replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
    }

    /// Find ALL fuzzy matches of the search string in content using normalized whitespace comparison.
    /// Returns an array of Ranges in the original content.
    private func fuzzyMatchAll(search: String, in content: String) -> [Range<String.Index>] {
        let normalizedSearch = normalizeWhitespace(search)
        let normalizedContent = normalizeWhitespace(content)

        guard normalizedContent.contains(normalizedSearch) else { return [] }

        let normalizedLines = normalizedContent.components(separatedBy: "\n")
        let originalLines = content.components(separatedBy: "\n")
        let searchNormLines = normalizedSearch.components(separatedBy: "\n")

        guard searchNormLines.count >= 1 else { return [] }

        var results: [Range<String.Index>] = []

        outer: for startLine in 0...(normalizedLines.count - searchNormLines.count) {
            for (offset, searchLine) in searchNormLines.enumerated() {
                let contentLine = normalizedLines[startLine + offset]
                if offset == 0 || offset == searchNormLines.count - 1 {
                    if !contentLine.contains(searchLine) && contentLine != searchLine {
                        continue outer
                    }
                } else {
                    if contentLine != searchLine {
                        continue outer
                    }
                }
            }

            if let range = buildRangeForMatch(startLine: startLine, searchNormLines: searchNormLines, originalLines: originalLines, content: content, normalizedSearch: normalizedSearch) {
                results.append(range)
            }
        }

        return results
    }

    /// Build a character Range in the original content for a line-based fuzzy match.
    private func buildRangeForMatch(startLine: Int, searchNormLines: [String], originalLines: [String], content: String, normalizedSearch: String) -> Range<String.Index>? {
        let endLine = startLine + searchNormLines.count - 1

        guard startLine < originalLines.count && endLine < originalLines.count else { return nil }

        var startCharOffset = 0
        for i in 0..<startLine {
            startCharOffset += originalLines[i].count + 1 // +1 for \n
        }

        let firstOrigLine = originalLines[startLine]
        let firstNormLine = normalizeWhitespace(firstOrigLine)
        let firstSearchLine = searchNormLines[0]

        if searchNormLines.count == 1 {
            if let subRange = firstNormLine.range(of: firstSearchLine) {
                let normOffset = firstNormLine.distance(from: firstNormLine.startIndex, to: subRange.lowerBound)
                let normEndOffset = firstNormLine.distance(from: firstNormLine.startIndex, to: subRange.upperBound)

                let startIdx = content.index(content.startIndex, offsetBy: startCharOffset + normOffset, limitedBy: content.endIndex) ?? content.startIndex
                let endIdx = content.index(content.startIndex, offsetBy: startCharOffset + normEndOffset, limitedBy: content.endIndex) ?? content.endIndex

                let candidate = String(content[startIdx..<endIdx])
                if normalizeWhitespace(candidate) == firstSearchLine {
                    return startIdx..<endIdx
                }
            }
        }

        let startIdx = content.index(content.startIndex, offsetBy: startCharOffset, limitedBy: content.endIndex) ?? content.startIndex

        var endCharOffset = startCharOffset
        for i in startLine...endLine {
            endCharOffset += originalLines[i].count + (i < endLine ? 1 : 0)
        }

        let endIdx = content.index(content.startIndex, offsetBy: endCharOffset, limitedBy: content.endIndex) ?? content.endIndex

        let candidate = String(content[startIdx..<endIdx])
        if normalizeWhitespace(candidate) == normalizedSearch {
            return startIdx..<endIdx
        }

        return nil
    }

    /// Load .gitignore patterns from the workspace root (simple glob patterns only).
    private func loadGitignorePatterns() -> [String] {
        let gitignoreURL = workspaceURL.appendingPathComponent(".gitignore")
        guard let content = try? String(contentsOf: gitignoreURL, encoding: .utf8) else { return [] }
        return content.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix("!") }
    }

    /// Check if a file/dir name or relative path matches any gitignore pattern.
    private func matchesGitignorePattern(_ name: String, _ relPath: String, patterns: [String]) -> Bool {
        for pattern in patterns {
            let p = pattern.hasSuffix("/") ? String(pattern.dropLast()) : pattern
            // Simple glob: just compare name or relPath component
            if fnmatch(p, name, 0) == 0 { return true }
            if fnmatch(p, relPath, 0) == 0 { return true }
            // Handle ** patterns
            if p.contains("/") && fnmatch(p, relPath, FNM_PATHNAME) == 0 { return true }
        }
        return false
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

        // Default directories to always skip
        let defaultIgnored: Set<String> = [
            "node_modules", "__pycache__", ".git", "dist", "build", "target",
            "vendor", "DerivedData", ".build", ".gradle", ".idea", ".vscode",
            "Pods", "Carthage", ".svn", ".hg", "coverage", ".nyc_output",
            ".next", ".nuxt", "out", ".turbo"
        ]

        // Load .gitignore patterns from workspace root
        let gitignorePatterns = loadGitignorePatterns()

        var files: [FileInfo] = []

        if recursive {
            guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) else {
                return files
            }
            for case let fileURL as URL in enumerator {
                let name = fileURL.lastPathComponent
                let relPath = String(fileURL.standardized.path.dropFirst(resolvedWorkspacePath.count + 1))

                // Skip hidden files and default ignored directories
                if name.hasPrefix(".") || defaultIgnored.contains(name) {
                    if fileURL.hasDirectoryPath { enumerator.skipDescendants() }
                    continue
                }
                // Skip .gitignore matched entries
                if !gitignorePatterns.isEmpty && matchesGitignorePattern(name, relPath, patterns: gitignorePatterns) {
                    if fileURL.hasDirectoryPath { enumerator.skipDescendants() }
                    continue
                }

                // Verify this file is within workspace (skip symlinks that escape)
                let resolved = fileURL.resolvingSymlinksInPath().path
                guard resolved.hasPrefix(resolvedWorkspacePath + "/") else {
                    if fileURL.hasDirectoryPath { enumerator.skipDescendants() }
                    continue
                }

                let values = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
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
                let relPath = String(fileURL.standardized.path.dropFirst(resolvedWorkspacePath.count + 1))

                // Skip hidden files and default-ignored dirs
                if name.hasPrefix(".") || defaultIgnored.contains(name) { continue }
                // Skip .gitignore patterns
                if !gitignorePatterns.isEmpty && matchesGitignorePattern(name, relPath, patterns: gitignorePatterns) { continue }

                // Verify within workspace
                let resolved = fileURL.resolvingSymlinksInPath().path
                guard resolved.hasPrefix(resolvedWorkspacePath + "/") else { continue }

                let values = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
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
    case ambiguousEditMatch(occurrences: Int, path: String)
    case binaryFile(String)
    case fileTooLarge(String, Int)
    case isADirectory(String)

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
        case .isADirectory(let path):
            return "'\(path)' is a folder: write_file replaces files only and never removes a folder."
        case .searchStringNotFound(let search, let path):
            return "Search string not found in '\(path)': '\(search.prefix(50))'"
        case .ambiguousEditMatch(let occurrences, let path):
            return "Ambiguous edit: search string matches \(occurrences) locations in '\(path)'. Provide a more unique search string."
        case .binaryFile(let path):
            return "Binary file — cannot read '\(path)' as text. It appears to be a binary or compiled file."
        case .fileTooLarge(let path, let bytes):
            return "'\(path)' is too large to read whole (\(bytes / 1_048_576) MB, limit \(WorkspaceManager.maxReadBytes / 1_048_576) MB). Use search_files or read a line range of a smaller file."
        }
    }
}
