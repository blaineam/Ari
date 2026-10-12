//
//  AriHelpersRegistry.swift
//  Ari
//
//  Device discovery and heartbeat system via iCloud Documents.
//  Each device writes its OWN heartbeat file (AriHelper_<deviceID>.json)
//  to avoid read-modify-write race conditions on a shared file.
//

import Foundation
import Combine
#if os(macOS)
import AppKit
#endif

@MainActor
class AriHelpersRegistry: ObservableObject {
    static let shared = AriHelpersRegistry()

    @Published var registeredDevices: [DeviceInfo] = []
    @Published var isRunning = false

    /// Device ids this account has ever registered, persisted locally.
    ///
    /// Heartbeat FILES are deleted once a device has been quiet for an hour,
    /// which is fine for "who is online" but wrong as the basis for trust: an
    /// iPhone that dispatches a batch and then goes in your pocket is suspended
    /// by iOS, stops heartbeating, gets its file reaped, and every prompt it
    /// already queued is then rejected as coming from an unknown device. That
    /// is the normal way people use dispatch, not an attack.
    ///
    /// Registration is the durable fact; being online is not. Membership here
    /// still requires having published a heartbeat under this iCloud account at
    /// some point, so the trust boundary is unchanged.
    static let knownDeviceIDsKey = "AriHelpers_KnownDeviceIDs"

    static var knownDeviceIDs: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: knownDeviceIDsKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: knownDeviceIDsKey) }
    }

    static func rememberDevice(_ id: String) {
        guard !id.isEmpty else { return }
        var known = knownDeviceIDs
        guard !known.contains(id) else { return }
        known.insert(id)
        knownDeviceIDs = known
    }

    /// Test seam: a stand-in for the iCloud container, so heartbeats can be
    /// written and the registry read in a temp directory. Always nil in the
    /// app. Set before use, never while a refresh is in flight.
    nonisolated(unsafe) var containerOverride: URL?

    private let heartbeatPrefix = "AriHelper_"
    private let heartbeatExtension = ".json"
    private var heartbeatTimer: Timer?
    private var refreshTimer: Timer?
    private var directoryWatcher: UbiquitousDirectoryWatcher?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private init() {
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    // MARK: - Lifecycle

    func start() {
        // Screenshot mode: never heartbeat a demo instance into the owner's
        // real helper registry (the Mac rig runs the REAL app on the Mac).
        if AriScreenshotMode.isActive { return }
        guard !isRunning else { return }
        isRunning = true

        // Migrate from old shared AriHelpers.json if it exists
        Task { await migrateFromSharedRegistry() }

        // Send initial heartbeat
        Task { await sendHeartbeat() }

        // Heartbeat every 30 seconds
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.sendHeartbeat()
            }
        }

        // Refresh registry every 10 seconds
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.refreshRegistry()
            }
        }

        // Be told about a new device rather than waiting for the next 10s tick
        // to enumerate a directory the sync daemon may not have refreshed.
        if let directory = heartbeatDirectory() {
            let watcher = UbiquitousDirectoryWatcher(directory: directory, filePattern: "\(heartbeatPrefix)*")
            watcher.onChange = { [weak self] in
                Task { @MainActor in await self?.refreshRegistry() }
            }
            watcher.start()
            directoryWatcher = watcher
        }

        print("📡 AriHelpersRegistry started (per-device heartbeat files)")
    }

    func stop() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        refreshTimer?.invalidate()
        refreshTimer = nil
        directoryWatcher?.stop()
        directoryWatcher = nil
        isRunning = false
        print("📡 AriHelpersRegistry stopped")
    }

    // MARK: - Per-Device File I/O

    /// Directory where heartbeat files are stored
    nonisolated private func heartbeatDirectory() -> URL? {
        guard let containerURL = containerOverride ?? iCloudManager.shared.getICloudContainerURL() else {
            return nil
        }
        let dir = containerURL.appendingPathComponent("AriHelpers")
        // Create directory if needed
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    /// URL for a specific device's heartbeat file
    private func heartbeatURL(for deviceID: String) -> URL? {
        heartbeatDirectory()?.appendingPathComponent("\(heartbeatPrefix)\(deviceID)\(heartbeatExtension)")
    }

    /// Read a single device's heartbeat file
    nonisolated private func loadDeviceInfo(from url: URL) -> DeviceInfo? {
        ensureDownloaded(url)
        do {
            let data = try Data(contentsOf: url)
            return try decoder.decode(DeviceInfo.self, from: data)
        } catch {
            return nil
        }
    }

    /// Read all device heartbeat files from the directory
    /// `nonisolated` because every call here reaches iCloud: `ensureDownloaded`
    /// and the per-file reads go through FileProvider, which is a SYNCHRONOUS XPC
    /// round-trip. On `@MainActor` that parked the UI — caught on device as
    /// xpc_connection_send_message_with_reply_sync → FileProvider →
    /// AriHelpersRegistry.loadAllDevices, blocking 1.25s.
    nonisolated private func loadAllDevices() -> [DeviceInfo] {
        guard let dir = heartbeatDirectory() else { return [] }

        // Trigger download of the directory contents
        ensureDownloaded(dir)

        var devices: [DeviceInfo] = []
        do {
            let files = try FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.ubiquitousItemDownloadingStatusKey],
                options: .skipsHiddenFiles
            )

            for file in files where file.lastPathComponent.hasPrefix(heartbeatPrefix)
                                  && file.pathExtension == "json" {
                ensureDownloaded(file)
                if let device = loadDeviceInfo(from: file) {
                    devices.append(device)
                }
            }
        } catch {
            // Directory might not exist yet on this device
        }

        return devices
    }

    /// Trigger iCloud download if the file/directory is a cloud-only stub
    nonisolated private func ensureDownloaded(_ url: URL) {
        do {
            let resourceValues = try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .isUbiquitousItemKey])
            if resourceValues.isUbiquitousItem == true {
                let status = resourceValues.ubiquitousItemDownloadingStatus
                if status != .current {
                    try FileManager.default.startDownloadingUbiquitousItem(at: url)
                }
            }
        } catch {
            // Not an iCloud file or already downloaded — fine
        }
    }

    // MARK: - Heartbeat

    func sendHeartbeat() async {
        guard let url = heartbeatURL(for: DeviceIdentification.deviceID) else { return }

        // Gather available local models for broadcasting
        let localModels = DeviceIdentification.getAvailableLocalModels()

        // Detect which cloud providers have API keys configured (broadcast availability, not keys)
        var cloudProviders: [String] = []
        if let key = KeychainManager.shared.getString(forKey: KeychainManager.openAIAPIKey), !key.isEmpty { cloudProviders.append(ModelProvider.openai.rawValue) }
        if GrokCredentialResolver.hasCredentials() { cloudProviders.append(ModelProvider.grok.rawValue) }
        if let key = KeychainManager.shared.getString(forKey: KeychainManager.anthropicAPIKey), !key.isEmpty { cloudProviders.append(ModelProvider.anthropic.rawValue) }
        if let key = KeychainManager.shared.getString(forKey: KeychainManager.geminiAPIKey), !key.isEmpty { cloudProviders.append(ModelProvider.gemini.rawValue) }

        // Fetch available Ollama models if server is configured
        var ollamaModels: [String]? = nil
        let ollamaURL = UserDefaults.standard.string(forKey: "Ollama_Base_URL") ?? "http://localhost:11434"
        if !ollamaURL.isEmpty {
            let client = CloudModelClient()
            let models = await client.fetchOllamaModels(baseURL: ollamaURL)
            if !models.isEmpty {
                ollamaModels = models
            }
        }

        // Fetch the models on this device's OpenAI-compatible endpoint, so a
        // phone can dispatch to the Mac's LM Studio without knowing its URL.
        var customEndpointModels: [String]? = nil
        if CustomEndpointSettings.isConfigured {
            // Off the main actor on purpose. This runs on the 10s heartbeat
            // timer and reaches BOTH the Keychain (a synchronous XPC hop to
            // securityd) and the network (up to a 20s timeout when the server
            // is down). Neither belongs on the actor that also drives the
            // dispatch-queue timer and the UI. Same reasoning as
            // `loadAllDevices` being nonisolated above.
            let configured = CustomEndpointRegistry.endpoints.filter(\.isConfigured)
            let probed: [CustomEndpoint] = await Task.detached(priority: .utility) {
                var updated: [CustomEndpoint] = []
                for var endpoint in configured {
                    let found = await CloudModelClient().fetchOpenAICompatibleModels(
                        baseURL: endpoint.baseURL,
                        apiKey: CustomEndpointRegistry.apiKey(for: endpoint)
                    )
                    if !found.isEmpty { endpoint.cachedModels = found }
                    updated.append(endpoint)
                }
                return updated
            }.value
            for endpoint in probed { CustomEndpointRegistry.upsert(endpoint) }

            // Advertise every endpoint's models so a peer can dispatch to any
            // of them, labelled so the picker can tell them apart.
            let all = CustomEndpointRegistry.allComposedModelIDs()
            if !all.isEmpty { customEndpointModels = all }
        }

        // Fetch available Draw Things models if server is configured
        var drawThingsModels: [String]? = nil
        let drawThingsURL = UserDefaults.standard.string(forKey: "DrawThings_Server_URL") ?? ""
        if !drawThingsURL.isEmpty {
            let client = CloudModelClient()
            let models = await client.fetchDrawThingsModels()
            if !models.isEmpty {
                // Store raw model keys for dispatch; keys are already cleaned by gRPC client
                drawThingsModels = Array(models.keys).sorted()
            }
        }

        // Discover project paths on macOS from browsable root paths and code session bookmarks
        var projectPaths: [String]? = nil
        #if os(macOS)
        projectPaths = await discoverProjectPaths()
        #endif

        // Picture models that can run here, for "on <this device>" elsewhere.
        let pictureModels = RemotePictureModel.advertised(LocalDiffusion.shared.selectableModels())

        let currentDevice = DeviceIdentification.currentDeviceInfo(
            canExecuteCode: DeviceIdentification.platform == .macOS,
            availableLocalModels: localModels.isEmpty ? nil : localModels,
            availableCloudProviders: cloudProviders.isEmpty ? nil : cloudProviders,
            availableOllamaModels: ollamaModels,
            availableCustomEndpointModels: customEndpointModels,
            customEndpointLabel: customEndpointModels == nil
                ? nil
                : CustomEndpointRegistry.endpoints.map(\.displayName).joined(separator: ", "),
            availableDrawThingsModels: drawThingsModels,
            availableProjectPaths: projectPaths,
            availablePictureModels: pictureModels.isEmpty ? nil : pictureModels
        )

        // Write ONLY this device's info — no reading/modifying shared state
        do {
            let data = try encoder.encode(currentDevice)
            try data.write(to: url, options: .atomic)
            // Signal other devices via CloudKit push with embedded payload for instant discovery
            // (receivers get device info directly from the signal without waiting for iCloud Drive file sync)
            CloudKitSignalService.shared.sendSignal(type: "heartbeat", payloadJSON: data)
            LANPeerTransport.shared.broadcast(type: "heartbeat", payload: data)
        } catch {
            print("❌ Failed to save heartbeat: \(error)")
        }
    }

    // MARK: - Refresh


    /// True while a poll is still in flight; the next tick skips.
    private var refreshInFlight = false

    func refreshRegistry() async {
        // Single-flight. A tick that is still waiting on a stalled FileProvider
        // read must not let the next 3-second tick pile another blocking read
        // on top of it — that pile-up is what reached 64 blocked threads and
        // got the app killed by the scene-update watchdog (build 652).
        // Backgrounded on iOS, this poll does nothing: the OS is about to
        // suspend the timers anyway, and a blocking iCloud read started in
        // that window is what the watchdog kills the app for. Foregrounding
        // catches up immediately — see PollingPolicy.
        guard PollingPolicy.allowsPolling else { return }
        guard !refreshInFlight else { return }
        refreshInFlight = true
        defer { refreshInFlight = false }
        // Off the main actor — see loadAllDevices.
        let allDevices = await CloudIO.run { [self] in
            loadAllDevices()
        }

        // Filter: exclude current device, exclude stale devices (offline > 5 minutes)
        let currentID = DeviceIdentification.deviceID
        let newDevices = allDevices.filter { $0.id != currentID && $0.isOnline }

        // Only update @Published if values actually changed to avoid unnecessary SwiftUI re-renders
        // (which would dismiss any open Menu/popover)
        if newDevices != registeredDevices {
            for device in newDevices { Self.rememberDevice(device.id) }
            registeredDevices = newDevices
        }

        // Cleanup stale heartbeat files (offline > 1 hour) — only for non-current devices
        await cleanupStaleHeartbeats(allDevices: allDevices)
    }

    /// Remove heartbeat files for devices that have been offline for over 1 hour
    private func cleanupStaleHeartbeats(allDevices: [DeviceInfo]) async {
        let currentID = DeviceIdentification.deviceID
        for device in allDevices {
            guard device.id != currentID else { continue }
            // Only clean up very stale devices (1 hour)
            if Date().timeIntervalSince(device.lastHeartbeat) > 3600 {
                if let url = heartbeatURL(for: device.id) {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    // MARK: - Migration

    /// Migrate from old shared AriHelpers.json to per-device files
    private func migrateFromSharedRegistry() async {
        guard let containerURL = containerOverride ?? iCloudManager.shared.getICloudContainerURL() else { return }
        let oldURL = containerURL.appendingPathComponent("AriHelpers.json")

        guard FileManager.default.fileExists(atPath: oldURL.path) else { return }

        // Try to delete the old shared file to avoid confusion
        try? FileManager.default.removeItem(at: oldURL)
        print("📡 Migrated: removed old shared AriHelpers.json")
    }

    // MARK: - CloudKit Signal Fast Path

    /// Handle a heartbeat signal with optional embedded payload.
    /// Fast path: decode DeviceInfo from payload and merge directly (no iCloud Drive read).
    /// Fallback: full refresh from iCloud Drive files.
    func handleHeartbeatSignal(_ payloadData: Data?) async {
        if let data = payloadData,
           let device = try? decoder.decode(DeviceInfo.self, from: data) {
            // Fast path: merge single device into registeredDevices
            let currentID = DeviceIdentification.deviceID
            if device.id != currentID && device.isOnline {
                var updated = registeredDevices.filter { $0.id != device.id }
                updated.append(device)
                if updated != registeredDevices {
                    for device in updated { Self.rememberDevice(device.id) }
                    registeredDevices = updated
                    print("📡 [Heartbeat] Fast path: merged \(device.name) directly from CloudKit payload")
                }
            }
            return
        }
        // Fallback: full refresh from iCloud Drive files
        await refreshRegistry()
    }

    // MARK: - Helpers

    /// Get all online devices (excluding current)
    var onlineDevices: [DeviceInfo] {
        registeredDevices.filter { $0.isOnline }
    }

    /// Check if any remote devices are available
    var hasRemoteDevices: Bool {
        !onlineDevices.isEmpty
    }

    // MARK: - Project Path Discovery (macOS)

    #if os(macOS)
    /// UserDefaults key for storing browsable root paths (security-scoped bookmark data)
    private static let browsableRootsKey = "BrowsableRootPaths"

    /// Cache of discovered project paths to avoid re-scanning every heartbeat
    private var cachedProjectPaths: [String]?
    private var lastProjectScan: Date?

    /// Add a browsable root path (user grants folder access via NSOpenPanel)
    func addBrowsableRoot(_ url: URL) {
        let roots = loadBrowsableRoots()
        // Avoid duplicates
        guard !roots.contains(where: { $0.path == url.path }) else { return }

        // Create security-scoped bookmark
        do {
            let bookmarkData = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            var bookmarks = UserDefaults.standard.array(forKey: Self.browsableRootsKey) as? [Data] ?? []
            bookmarks.append(bookmarkData)
            UserDefaults.standard.set(bookmarks, forKey: Self.browsableRootsKey)
            cachedProjectPaths = nil  // Force re-scan
            print("📂 Added browsable root: \(url.path)")
        } catch {
            print("❌ Failed to bookmark browsable root: \(error)")
        }
    }

    /// Remove a browsable root path
    func removeBrowsableRoot(at path: String) {
        _ = loadBrowsableRoots()
        var bookmarks = UserDefaults.standard.array(forKey: Self.browsableRootsKey) as? [Data] ?? []
        bookmarks.removeAll { data in
            var isStale = false
            if let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &isStale) {
                return url.path == path
            }
            return false
        }
        UserDefaults.standard.set(bookmarks, forKey: Self.browsableRootsKey)
        cachedProjectPaths = nil
    }

    /// Load all browsable root URLs from saved bookmarks
    func loadBrowsableRoots() -> [URL] {
        guard let bookmarks = UserDefaults.standard.array(forKey: Self.browsableRootsKey) as? [Data] else {
            return []
        }

        var roots: [URL] = []
        for data in bookmarks {
            var isStale = false
            if let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &isStale) {
                if !isStale {
                    roots.append(url)
                }
            }
        }
        return roots
    }

    /// Discover project directories from browsable roots and code session bookmarks
    func discoverProjectPaths() async -> [String]? {
        // Use cache if scanned within last 30 seconds
        if let cached = cachedProjectPaths, let lastScan = lastProjectScan,
           Date().timeIntervalSince(lastScan) < 30 {
            return cached.isEmpty ? nil : cached
        }

        var paths = Set<String>()

        // 1. Collect paths from existing code session bookmarks (all conversations)
        let bookmarkKeys = UserDefaults.standard.dictionaryRepresentation().keys.filter {
            $0.hasPrefix("CodeSession_Bookmark_")
        }
        for key in bookmarkKeys {
            if let data = UserDefaults.standard.data(forKey: key) {
                var isStale = false
                if let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &isStale),
                   !isStale {
                    paths.insert(url.path)
                }
            }
        }

        // 2. Scan browsable roots for project directories (1-2 levels deep)
        let roots = loadBrowsableRoots()
        let projectMarkers: Set<String> = [".git", "Package.swift", "package.json", "Cargo.toml", "go.mod", "pyproject.toml", "Makefile", "CMakeLists.txt", ".xcodeproj"]

        for root in roots {
            _ = root.startAccessingSecurityScopedResource()
            defer { root.stopAccessingSecurityScopedResource() }

            // Scan 2 levels deep
            await Task.detached {
                let fm = FileManager.default
                guard let enumerator = fm.enumerator(
                    at: root,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                ) else { return }

                var foundPaths: [String] = []
                while let fileURL = enumerator.nextObject() as? URL {
                    // Limit depth to 2 levels from root
                    let relPath = fileURL.path.dropFirst(root.path.count)
                    let depth = relPath.components(separatedBy: "/").filter { !$0.isEmpty }.count
                    if depth > 3 { enumerator.skipDescendants(); continue }

                    let isDir = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                    if isDir {
                        // Check if this directory contains any project marker
                        for marker in projectMarkers {
                            let markerPath = fileURL.appendingPathComponent(marker).path
                            if fm.fileExists(atPath: markerPath) {
                                foundPaths.append(fileURL.path)
                                enumerator.skipDescendants()
                                break
                            }
                        }
                    }
                }
                let captured = foundPaths
                await MainActor.run { paths.formUnion(captured) }
            }.value
        }

        let sorted = paths.sorted()
        cachedProjectPaths = sorted
        lastProjectScan = Date()
        return sorted.isEmpty ? nil : sorted
    }

    /// Open folder picker to add a browsable root
    func selectBrowsableRoot() {
        let openPanel = NSOpenPanel()
        openPanel.canChooseFiles = false
        openPanel.canChooseDirectories = true
        openPanel.allowsMultipleSelection = false
        openPanel.title = "Grant Project Access"
        openPanel.message = "Select a root folder (e.g., ~/Projects or ~/) to make its project directories browsable from your iPhone for remote dispatch"
        openPanel.directoryURL = FileManager.default.homeDirectoryForCurrentUser

        openPanel.begin { [weak self] response in
            guard response == .OK, let url = openPanel.url else { return }
            Task { @MainActor in
                self?.addBrowsableRoot(url)
            }
        }
    }
    #else
    // iOS stub — there's no NSOpenPanel-equivalent free-form folder browsing
    // on iOS, so callers always get an empty list. The workspace flow on iOS
    // goes through UIDocumentPicker directly via the CodeSessionView.
    func loadBrowsableRoots() -> [URL] { [] }
    #endif
}
