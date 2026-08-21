//
//  DispatchDiagnosticLog.swift
//  Ari
//
//  Remote dispatch decides things silently — which directory it watches, why a
//  prompt was or wasn't claimed, why one failed. Those decisions were only ever
//  `print()`, which goes nowhere for a GUI app, so a stall was indistinguishable
//  from an idle queue and could only be diagnosed by reading source and guessing.
//
//  This writes the same lines to a file the user (or a support request) can
//  actually read: ~/Library/Logs/Ari/dispatch.log on macOS, the app's
//  Library/Logs on iOS. Capped and rotated so it can't grow without bound —
//  this subsystem has already been bitten once by a directory nobody pruned.
//

import Foundation

enum DispatchDiagnosticLog {
    private static let queue = DispatchQueue(label: "com.ari.dispatch-log", qos: .utility)
    private static let maxBytes = 512 * 1024

    static var fileURL: URL? = {
        guard let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = base.appendingPathComponent("Logs/Ari", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("dispatch.log")
    }()

    /// Log a dispatch decision. Also mirrored to stdout so an Xcode run shows it.
    static func log(_ message: String) {
        print("📮 [Dispatch] \(message)")
        guard let url = fileURL else { return }
        let stamped = "\(Self.timestamp()) \(message)\n"
        queue.async {
            guard let data = stamped.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
            rotateIfNeeded(url)
        }
    }

    private static func rotateIfNeeded(_ url: URL) {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > maxBytes else { return }
        // Keep the newest half; a rotated-away tail is fine for diagnostics.
        guard let data = try? Data(contentsOf: url) else { return }
        let kept = data.suffix(maxBytes / 2)
        try? kept.write(to: url)
    }

    private static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date())
    }
}
