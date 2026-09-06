//
//  Storage.swift
//  Ari
//
//  Created by Blaine Miller on 2/8/25.
//


import Foundation
#if canImport(UIKit)
import UIKit
#endif

public class Storage {
    
    fileprivate init() { }
    
    enum Directory {
        // Only documents and other data that is user-generated, or that cannot otherwise be recreated by your application, should be stored in the <Application_Home>/Documents directory and will be automatically backed up by iCloud.
        case documents
        
        // Data that can be downloaded again or regenerated should be stored in the <Application_Home>/Library/Caches directory. Examples of files you should put in the Caches directory include database cache files and downloadable content, such as that used by magazine, newspaper, and map applications.
        case caches
        
        // Data that is synced to the users iCloud directory. Some capabilities must be setup for this to work
        case cloud
    }
    
    /// Returns URL constructed from specified directory
    static func getURL(for directory: Directory) -> URL {
        var targetUrl: URL?
        switch directory {
            case .documents:
                targetUrl = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            case .caches:
                targetUrl = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            case .cloud:
                // Use iCloudManager to get appropriate directory (iCloud if available, local otherwise)
                targetUrl = iCloudManager.shared.getDocumentsDirectory()
        }

        if let url = targetUrl {
            return url
        } else {
            fatalError("Could not create URL for specified directory!")
        }
    }
    
    
    /// Store an encodable struct to the specified directory on disk
    ///
    /// - Parameters:
    ///   - object: the encodable struct to store
    ///   - directory: where to store the struct
    ///   - fileName: what to name the file where the struct data will be stored
    static func store<T: Encodable>(_ object: T, to directory: Directory, as fileName: String) {
        let url = getURL(for: directory).appendingPathComponent(fileName, isDirectory: false)

        let encoder = JSONEncoder()
        do {
            let data = try encoder.encode(object)
            // Atomic write (temp file + rename) replaces any existing file in
            // one step, so concurrent store/retrieve on the same file never
            // observe a missing or partially-written file. The previous
            // exists-check + remove + create sequence raced between threads
            // and crashed in the fatalError below.
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])

        } catch {
            fatalError(error.localizedDescription)
        }
    }
    
    /// Retrieve and convert a struct from a file on disk
    ///
    /// - Parameters:
    ///   - fileName: name of the file where struct data is stored
    ///   - directory: directory where struct data is stored
    ///   - type: struct type (i.e. Message.self)
    /// - Returns: decoded struct model(s) of data
    static func retrieve<T: Decodable>(_ fileName: String, from directory: Directory, as type: T.Type) -> T? {
        let url = getURL(for: directory).appendingPathComponent(fileName, isDirectory: false)
        
        if !FileManager.default.fileExists(atPath: url.path) {
            return nil
            //fatalError("File at path \(url.path) does not exist!")
        }
        
        if let data = FileManager.default.contents(atPath: url.path) {
            let decoder = JSONDecoder()
            do {
                let model = try decoder.decode(type, from: data)
                return model
            } catch {
                return nil
                //fatalError(error.localizedDescription)
            }
        } else {
            return nil
            //fatalError("No data at \(url.path)!")
        }
    }
    
    /// Remove all files at specified directory
    static func clear(_ directory: Directory) {
        let url = getURL(for: directory)
        do {
            let contents = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [])
            for fileUrl in contents {
                try FileManager.default.removeItem(at: fileUrl)
            }
        } catch {
            fatalError(error.localizedDescription)
        }
    }
    
    /// Remove specified file from specified directory
    static func remove(_ fileName: String, from directory: Directory) {
        let url = getURL(for: directory).appendingPathComponent(fileName, isDirectory: false)
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                fatalError(error.localizedDescription)
            }
        }
    }
    
    /// Returns iCloud Documents URL for conversation file version checking
    /// Note: This now returns local documents if iCloud is not available
    static func getCloudURL() -> URL {
        return getURL(for: .cloud)
    }

    /// Returns the local documents directory (never iCloud)
    static func getLocalURL() -> URL {
        return iCloudManager.shared.getLocalDocumentsDirectory()
    }
    
    /// Returns BOOL indicating whether file exists at specified directory with specified file name
    static func fileExists(_ fileName: String, in directory: Directory) -> Bool {
        let url = getURL(for: directory).appendingPathComponent(fileName, isDirectory: false)
        return FileManager.default.fileExists(atPath: url.path)
    }
}


/// Runs blocking file/iCloud work off BOTH the main actor and the Swift
/// cooperative thread pool.
///
/// `Task.detached` is the obvious way to get off the main actor, and it is the
/// wrong tool here. Detached tasks run on the cooperative pool, which is sized
/// to roughly one thread per core and assumes work yields rather than blocks.
/// FileProvider/iCloud calls block for as long as the sync daemon takes, so a
/// couple of 3-second pollers can occupy the whole pool. The main thread stays
/// responsive — nothing shows up in a main-thread stall detector — while every
/// other async task (response streaming, speech callbacks) is starved behind
/// them. That reads to a user as "the app is fine but everything it does is
/// choppy", which is exactly the symptom this caused.
///
/// A dedicated concurrent DispatchQueue has no such contract: blocking a thread
/// there costs only that thread.
///
/// But "only that thread" is not free, and an UNBOUNDED concurrent queue is its
/// own way to die. Four pollers tick every 3 seconds; when FileProvider stalls,
/// each tick enqueues another read that blocks, and GCD answers a blocked
/// concurrent queue by widening it. The 5.13.0 (build 652) crash report shows
/// exactly that: 64 threads on `com.ari.cloud-io`, every one of them parked in
/// `read` inside `Data(contentsOf:)`, 30.9s of wall-clock CPU against 0.57s of
/// application CPU — the app was not busy, it was 64-deep in blocked I/O — and
/// FRONTBOARD killed it with 0x8BADF00D, a scene-update watchdog transgression,
/// while backgrounded. `concurrentPerform`-style width is the fix: the gate
/// below admits a handful of blocking reads at a time and makes the rest wait
/// in the Swift runtime (which costs a continuation, not a thread).
/// Whether the timer-driven iCloud pollers should do any work right now.
///
/// iOS ONLY. Backgrounded, iOS suspends the app's timers within seconds
/// anyway, so a 3-second poll buys nothing there — but the window between
/// backgrounding and suspension is exactly where a stalled FileProvider read
/// piles up and the scene-update watchdog kills the app (build 652). Polling
/// stops on the way out and catches up on the way back in.
///
/// macOS deliberately keeps polling with no windows open — a Mac launched at
/// login must still claim dispatched prompts and heartbeat as available. That
/// is why this is not simply "is the app frontmost".
@MainActor
enum PollingPolicy {
    #if os(iOS)
    private(set) static var appIsBackgrounded = false
    private static var observing = false

    /// Foreground work to run once the app comes back, so nothing waits for the
    /// next tick. The monitor for a code session is per-view and resumes with
    /// its own timer, so it is not listed here.
    static func startObserving() {
        guard !observing else { return }
        observing = true

        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main
        ) { _ in
            Task { @MainActor in appIsBackgrounded = true }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                appIsBackgrounded = false
                // Catch up immediately rather than waiting out a tick.
                await DispatchQueueProcessor.shared.checkForWork()
                await RemoteApprovalManager.shared.checkForPendingRequests()
                await AriHelpersRegistry.shared.refreshRegistry()
            }
        }
    }
    #endif

    /// False only while an iOS app is backgrounded.
    static var allowsPolling: Bool {
        #if os(iOS)
        return !appIsBackgrounded
        #else
        return true
        #endif
    }
}

enum CloudIO {
    static let queue = DispatchQueue(label: "com.ari.cloud-io",
                                     qos: .utility,
                                     attributes: .concurrent)

    /// How many blocking iCloud reads may be in flight at once.
    ///
    /// Deliberately small. Every caller is a poller reading one directory, so
    /// there is nothing to gain from more parallelism, and each extra slot is
    /// another thread that a stalled sync daemon can pin indefinitely.
    private static let maxConcurrentReads = 4

    /// Counting semaphore that suspends rather than blocks. A `DispatchSemaphore`
    /// would be simpler and wrong: waiting on one here would occupy the very
    /// thread the limit exists to protect.
    private actor Gate {
        private let limit: Int
        private var active = 0
        private var waiters: [CheckedContinuation<Void, Never>] = []

        init(limit: Int) { self.limit = limit }

        func acquire() async {
            if active < limit {
                active += 1
                return
            }
            await withCheckedContinuation { waiters.append($0) }
        }

        func release() {
            // Hand the slot straight to whoever is next rather than dropping
            // `active` and re-racing for it.
            if waiters.isEmpty {
                active -= 1
            } else {
                waiters.removeFirst().resume()
            }
        }
    }

    private static let gate = Gate(limit: maxConcurrentReads)

    static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await gate.acquire()
        let result = await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
        await gate.release()
        return result
    }
}
