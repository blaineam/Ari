import Foundation

/// Round 20: the one approved, unconfined way to clean dependency folders. Since round 12 the agent's confined shell can no longer
/// `rm -rf node_modules` / `.build` (a dependency folder can hold repositories whose `.git` the profile protects), and handing the shell an
/// exception would have re-opened the hole. This helper takes NO arguments from the model: it removes a FIXED list of folder names, found only
/// at the root of a workspace or directly in one of its immediate subfolders, never a symlink, never inside `.git`, and only after the person
/// approved a card (in this app, not in bulk, not remotely) that listed exactly those folders. The executor re-plans at run time and removes
/// only folders that are still on the card. No process is spawned: removal is `FileManager.removeItem` in the app, which unlinks a symlink
/// inside a folder without following it.
enum DependencyCleaner {
    /// Folder names (relative to a workspace root or an immediate subfolder). Fixed; the model cannot add to it.
    static let names = ["node_modules", ".build", "Pods", "Carthage/Build"]
    /// Subfolders listed per workspace, entries counted per folder and the time spent sizing a plan.
    static let maxSubfolders = 2_000
    static let maxEntriesPerFolder = 200_000
    static let maxSeconds: TimeInterval = 2.0

    struct Item: Equatable, Hashable {
        /// Absolute, symlink-resolved path of the folder.
        var path: String
        /// Path relative to the workspace root, for the card.
        var relative: String
        /// Bytes found (a lower bound when `truncated`).
        var bytes: Int64
        var entries: Int
        var truncated: Bool
    }

    struct Plan: Equatable {
        var items: [Item] = []
        /// Matching names that were NOT planned, with why (symlink, outside the workspace, ...).
        var skipped: [String] = []
        var isEmpty: Bool { items.isEmpty }
    }

    private static func isSymlink(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }
    private static func isRealDirectory(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }
    private static func real(_ p: String) -> String { (p as NSString).resolvingSymlinksInPath }
    private static func inside(_ child: String, _ parent: String) -> Bool {
        child.hasPrefix(parent.hasSuffix("/") ? parent : parent + "/")
    }

    /// What would be removed from `roots` (workspace folders). Pure reads.
    static func plan(roots: [String]) -> Plan {
        var plan = Plan()
        var seen = Set<String>()
        let deadline = ProcessInfo.processInfo.systemUptime + maxSeconds
        for root in roots {
            let realRoot = real(root)
            var bases: [(String, String)] = [(realRoot, "")]
            if let kids = try? FileManager.default.contentsOfDirectory(atPath: realRoot) {
                for k in kids.sorted().prefix(maxSubfolders) where k.lowercased() != ".git" && !["node_modules", ".build", "Pods", "Carthage"].contains(k) {
                    let sub = realRoot + "/" + k
                    if isRealDirectory(sub) { bases.append((sub, k + "/")) }   // a symlinked subfolder is never entered
                }
            }
            for (base, prefix) in bases {
                for name in names {
                    let path = base + "/" + name
                    var st = stat()
                    guard lstat(path, &st) == 0 else { continue }
                    let rel = prefix + name
                    if (st.st_mode & S_IFMT) == S_IFLNK { plan.skipped.append("\(rel) (a symlink)"); continue }
                    guard (st.st_mode & S_IFMT) == S_IFDIR else { continue }
                    // Every parent between the root and the folder must be a real folder, and the result must stay inside the workspace.
                    let r = real(path)
                    guard r == path, inside(r, realRoot), !r.split(separator: "/").contains(".git") else { plan.skipped.append("\(rel) (outside the workspace)"); continue }
                    guard seen.insert(r).inserted else { continue }
                    let (bytes, entries, truncated) = measure(r, deadline: deadline)
                    plan.items.append(Item(path: r, relative: rel, bytes: bytes, entries: entries, truncated: truncated))
                }
            }
        }
        return plan
    }

    /// Bounded size walk (does not follow symlinks).
    private static func measure(_ path: String, deadline: TimeInterval) -> (Int64, Int, Bool) {
        var bytes: Int64 = 0, entries = 0
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isSymbolicLinkKey]
        guard let en = FileManager.default.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true }) else { return (0, 0, true) }
        for case let url as URL in en {
            entries += 1
            if entries > maxEntriesPerFolder || ProcessInfo.processInfo.systemUptime > deadline { return (bytes, entries, true) }
            if let v = try? url.resourceValues(forKeys: Set(keys)), v.isSymbolicLink != true { bytes += Int64(v.totalFileAllocatedSize ?? 0) }
        }
        return (bytes, entries, false)
    }

    static func formatBytes(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

    /// The text on the approval card: exactly the folders that will be deleted.
    static func describe(_ plan: Plan) -> String {
        guard !plan.items.isEmpty else { return "Nothing to clean: no node_modules, .build, Pods or Carthage/Build folder in the workspace." + (plan.skipped.isEmpty ? "" : " Skipped: " + plan.skipped.joined(separator: ", ")) }
        var lines = ["Permanently deletes these \(plan.items.count) folder(s) and everything in them (not moved to the Trash):"]
        for i in plan.items { lines.append("• \(i.relative)  (\(i.truncated ? "at least " : "")\(formatBytes(i.bytes)), \(i.truncated ? "over " : "")\(i.entries) items)  \(i.path)") }
        if !plan.skipped.isEmpty { lines.append("Left alone: " + plan.skipped.joined(separator: ", ")) }
        lines.append("Runs in Ari itself, with no shell. Approve only in this app: Approve All and remote approval do not run it.")
        return lines.joined(separator: "\n")
    }

    enum CleanError: Error, LocalizedError {
        case notApproved
        var errorDescription: String? { "clean_dependencies needs the person's own approval of its card in this app (Approve All and remote approval do not run it)." }
    }

    /// Remove the folders of `approved` that are STILL planned now (same real path, still a real folder). Anything that appeared since the card
    /// was shown is left alone, and so is anything that became a symlink. Returns a report.
    static func execute(approved: [Item], roots: [String]) -> String {
        let now = Set(plan(roots: roots).items.map(\.path))
        var removed: [String] = [], failed: [String] = [], gone: [String] = []
        for item in approved {
            guard now.contains(item.path), isRealDirectory(item.path), !isSymlink(item.path) else { gone.append(item.relative); continue }
            // Last check immediately before the unlink: the folder's real parent must still be inside a workspace root. This narrows a swap of
            // a parent for a symlink (by a process still running in the workspace) to the instant between this line and the removal.
            let realParent = real((item.path as NSString).deletingLastPathComponent)
            guard roots.contains(where: { realParent == real($0) || inside(realParent, real($0)) }) else { gone.append(item.relative); continue }
            do { try FileManager.default.removeItem(atPath: item.path); removed.append(item.relative) }
            catch { failed.append("\(item.relative): \(error.localizedDescription)") }
        }
        var out = removed.isEmpty ? "Removed nothing." : "Removed: " + removed.joined(separator: ", ")
        if !gone.isEmpty { out += "\nNot removed (changed since the card was shown): " + gone.joined(separator: ", ") }
        if !failed.isEmpty { out += "\nFailed: " + failed.joined(separator: "; ") }
        return out
    }
}
