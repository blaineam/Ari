//
//  UbiquitousDirectoryWatcher.swift
//  Ari
//
//  Notifies when files in an iCloud Drive directory change.
//
//  WHY NSMetadataQuery AND NOT A TIMER
//  `FileManager.contentsOfDirectory` on a ubiquitous folder reports whatever the
//  sync daemon has already materialised locally. It does not ask for anything,
//  so polling it in a loop — which is what remote dispatch relied on — can sit
//  there returning a stale listing for as long as iCloud takes to get around to
//  the folder, with no upper bound. NSMetadataQuery is the documented way to be
//  *told*, and it also drives the daemon to notice the folder in the first place.
//
//  The timers stay in place as a floor. This is strictly an accelerator: it
//  turns "eventually, on some poll" into "as soon as iCloud knows".
//

import Foundation

final class UbiquitousDirectoryWatcher {

    /// Fired on the main queue whenever the watched directory's contents change.
    /// Coalesced — a burst of file changes produces one call.
    var onChange: (() -> Void)?

    private let directory: URL
    private let filePattern: String
    private var query: NSMetadataQuery?
    private var observers: [NSObjectProtocol] = []
    private var coalesceWorkItem: DispatchWorkItem?

    /// A single iCloud update often lands as several notifications in a row.
    /// Without this, one peer write could kick off half a dozen full directory
    /// reads.
    private let coalesceInterval: TimeInterval = 0.25

    init(directory: URL, filePattern: String = "*") {
        self.directory = directory
        self.filePattern = filePattern
    }

    deinit {
        // Can't call stop() — it touches main-actor-free state only, but the
        // observers must be removed here regardless of which thread deallocates.
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        query?.stop()
    }

    func start() {
        guard query == nil else { return }

        let query = NSMetadataQuery()
        query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        query.predicate = NSPredicate(
            format: "%K LIKE %@ AND %K BEGINSWITH %@",
            NSMetadataItemFSNameKey, filePattern,
            NSMetadataItemPathKey, directory.path
        )
        // Live updates, not a one-shot gather.
        query.notificationBatchingInterval = coalesceInterval

        for name in [
            NSNotification.Name.NSMetadataQueryDidFinishGathering,
            NSNotification.Name.NSMetadataQueryDidUpdate
        ] {
            let observer = NotificationCenter.default.addObserver(
                forName: name,
                object: query,
                queue: .main
            ) { [weak self] _ in
                self?.scheduleChange()
            }
            observers.append(observer)
        }

        self.query = query
        // NSMetadataQuery must be started from a thread with a live run loop.
        DispatchQueue.main.async {
            query.start()
        }
    }

    func stop() {
        coalesceWorkItem?.cancel()
        coalesceWorkItem = nil
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        query?.stop()
        query = nil
    }

    private func scheduleChange() {
        coalesceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.onChange?()
        }
        coalesceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + coalesceInterval, execute: work)
    }
}
