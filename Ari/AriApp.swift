//
//  AriApp.swift
//  Ari
//
//  Created by Blaine Miller on 3/25/24.
//

import SwiftUI
import StoreKit
import UserNotifications
import CloudKit
import CoreSpotlight
#if os(macOS)
import AppKit
#endif
import Tessera

// MARK: - Active Bot Tracker
// Allows the app delegate to access active Bot instances for cleanup during termination
class ActiveBotTracker {
    static let shared = ActiveBotTracker()

    /// All active Bot instances (weak references, auto-nil when deallocated)
    private var trackedBots: [WeakBot] = []

    /// Whether any tracked bot ever loaded a local model (persists through cleanup)
    private(set) var hasEverLoadedLocalModel = false

    private init() {}

    // MARK: Picture generation
    //
    // On-device picture models run MLX on a background thread, not through a
    // Bot, so the Bot checks below never saw them. Quitting while one was
    // mid-step let `exit()` tear down MLX's Metal state under the running
    // `mlx_eval`, whose error handler is `fatalError` — a crash on every quit
    // during generation, and the kind of crash App Review reports.

    private let diffusionLock = NSLock()
    private var diffusionRuns = 0
    private var diffusionEverRan = false
    private var terminating = false

    func diffusionStarted() {
        diffusionLock.lock(); defer { diffusionLock.unlock() }
        diffusionRuns += 1
        diffusionEverRan = true
    }

    func diffusionFinished() {
        diffusionLock.lock(); defer { diffusionLock.unlock() }
        diffusionRuns = max(0, diffusionRuns - 1)
    }

    var isDiffusionRunning: Bool {
        diffusionLock.lock(); defer { diffusionLock.unlock() }
        return diffusionRuns > 0
    }

    /// Whether a picture model has run (so MLX's Metal state exists) this session.
    var hasEverRunDiffusion: Bool {
        diffusionLock.lock(); defer { diffusionLock.unlock() }
        return diffusionEverRan
    }

    /// The app is quitting: a picture run stops at its next step or decode tile.
    var isTerminating: Bool {
        diffusionLock.lock(); defer { diffusionLock.unlock() }
        return terminating
    }

    func beginTermination() {
        diffusionLock.lock(); defer { diffusionLock.unlock() }
        terminating = true
    }

    /// Register a bot instance for tracking
    func register(_ bot: Bot) {
        // Clean up nil references
        trackedBots.removeAll { $0.bot == nil }
        // Add new bot
        trackedBots.append(WeakBot(bot))
    }

    /// Mark that a local model was loaded (sticky flag — survives cleanup)
    func markLocalModelLoaded() {
        hasEverLoadedLocalModel = true
    }

    /// Stop and clean up ALL tracked bots
    func stopAndCleanupAll() {
        for weakBot in trackedBots {
            weakBot.bot?.stop()
            weakBot.bot?.cleanup()
        }
    }

    /// Check if any tracked bot is currently working
    var isAnyBotWorking: Bool {
        trackedBots.contains { $0.bot?.working == true }
    }

    /// For backward compatibility
    var activeBot: Bot? {
        get { trackedBots.last(where: { $0.bot != nil })?.bot }
        set {
            if let bot = newValue {
                register(bot)
            }
        }
    }

    private struct WeakBot {
        weak var bot: Bot?
        init(_ bot: Bot) { self.bot = bot }
    }
}

#if os(macOS)
// MARK: - macOS App Delegate
// Handles graceful termination to prevent crashes when quitting during LLM inference
class AriAppDelegate: NSObject, NSApplicationDelegate {

    /// Lock private conversations and persist the flag so the next launch starts locked.
    @MainActor
    private func lockPrivateConversationsIfNeeded() {
        let chatModel = ChatModel.shared
        if let current = chatModel.current, current.isPrivate {
            UserDefaults.standard.set(current.id.uuidString, forKey: "lastActiveConversationID")
            UserDefaults.standard.set(true, forKey: "lastActiveConversationWasPrivate")
            UserDefaults.standard.synchronize()
        }
        if chatModel.isPrivateSectionUnlocked {
            chatModel.lockPrivateSection()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Remote dispatch belongs to the app, not to a window. Starting it here means a Mac
        // that is launched at login, or whose windows are all closed, still claims and runs
        // dispatched prompts and still heartbeats as an available device. Both calls are
        // idempotent (`guard !isRunning`), so ChatView's onAppear start is harmless.
        AriHelpersRegistry.shared.start()
        DispatchQueueProcessor.shared.startMonitoring()
        // Screenshot automation: size the window to 1040×700 pt (2080×1400 px on
        // a 2× display — exactly what Tools/capture_screenshots_mac.sh grabs and
        // what docs/appstore-screenshots/Ari-mac.monkr embeds into its 2880×1800
        // APP_DESKTOP frame) and center it, then skip entitlement-dependent push
        // registration. Demo UI needs nothing else.
        if AriScreenshotMode.isActive {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                if let w = NSApplication.shared.windows.first(where: { $0.isVisible }) {
                    // Compact window so the UI is dense and the text reads large once
                    // the window is scaled up to fill the App Store frame.
                    w.setContentSize(NSSize(width: 1040, height: 700))
                    w.center()
                }
            }
            return
        }

        // Register for silent push notifications (CloudKit signals)
        NSApplication.shared.registerForRemoteNotifications()

        // When all visible windows close, lock private conversations immediately.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidClose(_:)),
            name: NSWindow.willCloseNotification,
            object: nil
        )
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        Task { @MainActor in
            await CloudKitSignalService.shared.handleNotification(userInfo: userInfo)
        }
    }

    @objc private func windowDidClose(_ notification: Notification) {
        // Check if this was the last visible main window (ignore utility panels, etc.)
        DispatchQueue.main.async { [self] in
            let visibleMainWindows = NSApplication.shared.windows.filter {
                $0.isVisible && $0.canBecomeMain
            }
            if visibleMainWindows.isEmpty {
                print("🔒 All main windows closed — locking private conversations")
                lockPrivateConversationsIfNeeded()
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Lock private conversations immediately so the next launch starts locked.
        lockPrivateConversationsIfNeeded()

        let tracker = ActiveBotTracker.shared

        // Check if any local model was ever loaded during this session
        // This MUST be checked BEFORE cleanup (which sets model to nil)
        let diffusionRunning = tracker.isDiffusionRunning
        if diffusionRunning { tracker.beginTermination() }
        let needsForceExit = tracker.hasEverLoadedLocalModel || tracker.hasEverRunDiffusion || tracker.isAnyBotWorking

        if tracker.isAnyBotWorking || diffusionRunning {
            print("🛑 Termination requested during active inference - stopping all bots...")

            // Schedule cleanup and force exit
            Task {
                // Stop all bots immediately
                tracker.stopAndCleanupAll()

                // Give inference and Metal resources time to be freed
                try? await Task.sleep(nanoseconds: 300_000_000) // 300ms

                // A picture run stops at its next step; let it get out of
                // MLX before the process goes (a step can take a few seconds,
                // so don't wait on it forever — `_exit` below is safe either way).
                var waited = 0
                while tracker.isDiffusionRunning && waited < 40 {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 1
                }

                // Force immediate exit to skip C++ static destructors
                // which cause crashes in ggml_metal_device cleanup
                // _exit() skips atexit handlers and C++ destructors
                await MainActor.run {
                    fflush(nil) // Flush any buffered output
                    Darwin._exit(0)
                }
            }

            return .terminateLater
        }

        // No active inference — clean up all bots
        tracker.stopAndCleanupAll()

        // If a local model was ever loaded, force exit to avoid Metal cleanup crash
        // (C++ static destructors in ggml_metal try to free already-released resources)
        if needsForceExit {
            Task {
                try? await Task.sleep(nanoseconds: 100_000_000) // 100ms for cleanup
                await MainActor.run {
                    fflush(nil)
                    Darwin._exit(0)
                }
            }
            return .terminateLater
        }

        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Final cleanup safety net — only reached if terminateNow was returned
        // (force exit paths use _exit which skips this)
        ActiveBotTracker.shared.stopAndCleanupAll()
        // Now — and only now — stop dispatch and pull this device's heartbeat, so other
        // devices stop offering it work.
        DispatchQueueProcessor.shared.stopMonitoring()
        AriHelpersRegistry.shared.stop()
    }
}
#endif

#if os(iOS)
// MARK: - iOS App Delegate
// Handles silent push notifications from CloudKit for near-instant cross-device sync
class AriIOSAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        application.registerForRemoteNotifications()
        // Stop the iCloud pollers while backgrounded, and catch up on return.
        PollingPolicy.startObserving()
        return true
    }

    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        Task { @MainActor in
            await CloudKitSignalService.shared.handleNotification(userInfo: userInfo as? [String: Any] ?? [:])
            completionHandler(.newData)
        }
    }
}
#endif

// MARK: - URL routing

/// What an incoming `ari://` URL asks for. Parsing is separate from acting so
/// the routing table can be tested without launching the camera or Photo Studio.
enum AriURLRoute: Equatable {
    /// `ari://look` or `ari://camera`: the live camera (Lock Screen control,
    /// Action Button, Back Tap, a shortcut).
    case lookAtSomething
    /// `ari://photo-studio?handoff=<id>`: a picture handed over from Luma Editor.
    case photoStudioHandoff
    /// `ari://code-session?folder=<file URL or path>`: a folder handed over by
    /// another app (Enter Space's file browser) to become the workspace of a
    /// new Code Session.
    case codeSessionFolder
    /// `ari://luma-look?look=<words>`: write the described look as Luma
    /// sliders with the current model and open Luma with it. Optional
    /// `name`, `intensity` (0…100) and `preset=1` (keep it in Luma's
    /// Presets) ride through to Luma.
    case lumaLook

    /// Nil for another scheme or an unknown destination, which are ignored.
    init?(_ url: URL) {
        guard url.scheme == "ari" else { return nil }
        let destination = url.host() ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        switch destination {
        case "look", "camera": self = .lookAtSomething
        case "photo-studio": self = .photoStudioHandoff
        case "luma-look": self = .lumaLook
        case "code-session": self = .codeSessionFolder
        default: return nil
        }
    }

    /// The delivery id carried by a photo-studio handoff URL.
    static func handoffID(in url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "handoff" })?.value
    }

    /// The folder named by a code-session handoff URL, as a file URL.
    ///
    /// The `folder` query item holds either a `file://` URL or an absolute
    /// path; both are accepted so a shell one-liner works as well as the
    /// URL Enter Space builds. Nil when the item is missing, empty, relative,
    /// or a URL of some other scheme — nothing outside the local file system
    /// can be a workspace.
    static func folderURL(in url: URL) -> URL? {
        guard let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "folder" })?.value,
              !raw.isEmpty else { return nil }
        if let parsed = URL(string: raw), let scheme = parsed.scheme {
            guard scheme.lowercased() == "file", !parsed.path.isEmpty else { return nil }
            return URL(fileURLWithPath: parsed.path, isDirectory: true).standardizedFileURL
        }
        guard raw.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
    }
    static let maxLumaLookCharacters = 500
    /// The words, name and intensity in a luma-look URL.
    static func lumaLook(in url: URL) -> (look: String, name: String?, intensity: Double?, keepAsPreset: Bool)? {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first(where: { $0.name == name })?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        // A link from any web page or message reaches here, and the words are sent to the current model: bounded
        // (a look is a few words), and the intensity is 0...100 as Luma reads it (round 9).
        guard let look = value("look")?.trimmingCharacters(in: .whitespacesAndNewlines), !look.isEmpty,
              look.count <= maxLumaLookCharacters else { return nil }
        let preset = ["1", "true", "yes"].contains(value("preset")?.lowercased() ?? "")
        let name = value("name").map { String($0.prefix(80)) }
        let intensity = value("intensity").flatMap(Double.init).flatMap { $0.isFinite ? min(max($0, 0), 100) : nil }
        return (look, name, intensity, preset)
    }

}

// MARK: - Launch-time defaults fixes

enum AriLaunchMigrations {
    static let legacyLocalModelNames = ["gemma-3-4b-it-qat-4bit", "gemma-3-4b-it-4bit"]
    static let currentLocalModelName = "gemma-4-e2b-it-4bit"
    static let modelDefaultsKeys = ["SelectedLocalModel", "AppIntentsModel"]

    /// Points a stored reference to a retired Gemma build at its replacement.
    static func renameLegacyModels(in defaults: UserDefaults = .standard) {
        for key in modelDefaultsKeys {
            if let current = defaults.string(forKey: key), legacyLocalModelNames.contains(current) {
                defaults.set(currentLocalModelName, forKey: key)
            }
        }
    }

    /// Whether the one-time switch to Apple Intelligence applies: a fresh
    /// install that never chose a model, or someone on the local backend with
    /// nothing downloaded. Never someone who deliberately picked a backend or
    /// who has a local model on disk.
    static func shouldDefaultToAppleIntelligence(useSelectedModelIsSet: Bool, usingLocal: Bool, hasLocalModel: Bool) -> Bool {
        !useSelectedModelIsSet || (usingLocal && !hasLocalModel)
    }
}

@main
struct AriApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AriAppDelegate.self) var appDelegate
    #endif
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AriIOSAppDelegate.self) var iosAppDelegate
    #endif

    init() {
        // Teaches the Photo Studio how to repaint from a description. The
        // canvas leaves that as a hole so the Photos editing extension can host
        // it without dragging the cloud stack along; this is the app filling it.
        PhotoInfillInstaller.install()

        // On a Mac, moves model data an earlier version left in ~/Documents into Application Support.
        ModelStorage.prepare()

        #if DEBUG
        // Build marker: proves which binary is actually running on the device,
        // and arms the main-thread stall reporter so UI freezes name themselves.
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let bundleVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        // Executable mtime is the only reliable "which binary is this" signal —
        // version/build strings are identical across local rebuilds.
        let builtAt = (try? Bundle.main.executableURL
            .flatMap { try FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date })
            .flatMap { $0 }
        let stamp = builtAt.map { ISO8601DateFormatter().string(from: $0) } ?? "unknown"
        print("🏷️ [Build] \(shortVersion) (\(bundleVersion)) executable built \(stamp)")
        MainThreadStallDetector.shared.start()
        #endif

        // Resolve the speech voice off the main thread now, so the first spoken
        // reply doesn't pay for AVSpeechSynthesisVoice.speechVoices().
        SpeechManager.warmVoiceCache()

        // MLX crash sentinel — if the previous run trapped inside the MLX
        // C++ backend (uncatchable from Swift), this flips a sticky flag
        // that makes future inference calls return a Swift error instead
        // of re-trapping. User clears it in Settings → Local model.
        MLXCrashGuard.checkOnLaunch()

        // Migrate old model name references in UserDefaults
        AriLaunchMigrations.renameLegacyModels()

        // Build 732 could leave a PICTURE model in the text-model slot (picked
        // from Select Model, then loaded as an LLM: "Local Model is not
        // available"). Put the text model back; pictures are chosen per
        // conversation under Select Model › Picture Models.
        if LocalTextModelResolver.healStoredTextModel(
            fallback: MLXModelRegistry.recommendedLocalModelName,
            isPictureModel: { PictureModelGuard.isPictureModel($0) },
            directory: { MLXModelDownloader.resolveModelDirectory($0) }
        ) {
            print("🖼️ SelectedLocalModel named a picture model — reset to the recommended text model")
        }

        // Patch downloaded models that are missing chat templates
        MLXModelDownloader.patchExistingModels()

        // Default chat backend: prefer Apple's on-device foundation model when
        // it's available. The Gemma model is no longer bundled, so this applies
        // both to fresh installs AND to existing users who relied on the bundled
        // model and now have no local model downloaded — without it they'd open
        // to a local backend pointing at nothing. Runs once (guarded by the
        // applied flag) and never overrides a user who has a local model on disk.
        if !AriScreenshotMode.isActive,
           !UserDefaults.standard.bool(forKey: "AppleIntelligenceDefaultApplied"),
           let foundation = ChatBackendSelector.foundationModelsBackend(),
           foundation.availability.isAvailable {
            let useSelectedSet = UserDefaults.standard.object(forKey: "UseSelectedModel") != nil
            let usingLocal = !UserDefaults.standard.bool(forKey: "UseSelectedModel")
            let selectedLocal = UserDefaults.standard.string(forKey: "SelectedLocalModel")
                ?? MLXModelRegistry.recommendedLocalModelName
            let hasLocalModel = MLXModelDownloader.resolveModelDirectory(selectedLocal) != nil
            // Fresh install (never chose), or currently on local with nothing downloaded.
            if AriLaunchMigrations.shouldDefaultToAppleIntelligence(
                useSelectedModelIsSet: useSelectedSet, usingLocal: usingLocal, hasLocalModel: hasLocalModel) {
                UserDefaults.standard.set(true, forKey: "UseSelectedModel")
                UserDefaults.standard.set(ModelProvider.appleIntelligence.rawValue, forKey: "SelectedCloudProvider")
                UserDefaults.standard.set(true, forKey: "AppleIntelligenceDefaultApplied")
                print("✨ Defaulting chat backend to Apple Intelligence (no local model downloaded)")
            }
        }

        // Clean up old temp files from previous sessions
        TempFileManager.shared.cleanupOldTempFiles()

        // Loopback inference API — starts ONLY when the user has explicitly
        // enabled it in Settings → Local Inference API. No-op otherwise.
        Task { @MainActor in
            LocalInferenceServer.shared.startIfEnabled()
        }

        // Secrets stay untouched in screenshot mode: the demo UI needs no
        // Keychain item, and the Grok Build import below reads the REAL
        // ~/.grok/auth.json (homeDirectoryForCurrentUser ignores a HOME
        // override) and writes it with SecItemAdd — under the capture rig's
        // throwaway HOME there is no login keychain to write to, so that call
        // parked the main thread behind a SecurityAgent prompt before the
        // window ever existed (Mac screenshot rig, 2026-09-01).
        if !AriScreenshotMode.isActive {
            // Migrate secrets from legacy storage (UserDefaults/iCloud KVP) to iCloud Keychain
            // This only runs once - subsequent launches skip if migration already completed
            KeychainManager.shared.migrateFromLegacyStorage()

            // SuperGrok OAuth: reuse Grok Build session when present; refresh tokens in background
            Task { @MainActor in
                let auth = GrokAuthService.shared
                #if os(macOS)
                if !auth.isSignedInWithSuperGrok {
                    _ = auth.importFromGrokCLIAuthFile(quiet: true)
                }
                #endif
                if auth.isSignedInWithSuperGrok {
                    _ = await auth.refreshSessionIfNeeded(force: false)
                }
            }
        }

        // Configure MediaStream to encrypt cached thumbnails and metadata
        // Uses the private conversation passphrase for encryption
        AriEncryptionProvider.configureMediaStream()

        // Track app launch for rating prompt
        AppStoreRatingManager.shared.incrementLaunchCount()

        // Screenshot builds (and XCTest hosts) run with no iCloud/push entitlements
        // wired up. Skip every entitlement- or network-dependent service below —
        // CloudKit (CKContainer init traps without the iCloud container entitlement),
        // remote approval monitoring, and notification authorization (which pops a
        // permission alert over the UI). The demo UI / test host never needs any of
        // them, and on the simulator the CloudKit init otherwise SIGTRAPs the test
        // host during bootstrap before any test can run.
        if AriScreenshotMode.skipsLaunchServices { return }

        #if os(macOS)
        // Initialize notification manager (sets UNUserNotificationCenter delegate) and
        // request permission for code-session approval notifications
        _ = NotificationManager.shared
        NotificationManager.shared.requestAuthorization()
        #endif

        // Set up remote approval monitoring on iOS (polls for Mac approval requests)
        #if os(iOS)
        // Apple Watch remote: receive watch questions over WCSession and
        // answer them through the same router App Intents use.
        PhoneWatchSessionManager.shared.activate()
        RemoteApprovalManager.shared.registerNotificationCategories()
        RemoteApprovalManager.shared.setupNotificationDelegate()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        RemoteApprovalManager.shared.startMonitoring()
        #endif

        // CloudKit signal wiring deliberately does NOT happen here — see
        // `startRemoteSignalServices()`, which the root view kicks off after the
        // first frame. Touching `CloudKitSignalService.shared` from `init()` put
        // an uncatchable CloudKit trap directly on the launch path (build 602).
    }

    /// Near-instant cross-device sync: CloudKit push signals plus the LAN
    /// transport. Runs once, after the UI is on screen, off the launch path, so
    /// any CloudKit failure degrades the feature instead of killing the app.
    @MainActor
    private static var didStartRemoteSignalServices = false

    @MainActor
    static func startRemoteSignalServices() async {
        guard !didStartRemoteSignalServices else { return }
        didStartRemoteSignalServices = true
        if AriScreenshotMode.skipsLaunchServices { return }

        // Resolving the container can touch the file system and the CloudKit
        // daemon; keep it off the first-frame critical path.
        await Task.yield()

        let signalService = CloudKitSignalService.shared

        // Wire signal callbacks BEFORE setup so no signals are missed
        // Payloads are embedded directly in CloudKit records for instant delivery
        // (fast path — avoids waiting for iCloud Drive file sync)
        signalService.onQueueSignal = { payloadData in
            Task { @MainActor in
                await DispatchQueueProcessor.shared.handleSignalWithPayload(payloadData)
            }
        }
        signalService.onImageProgressSignal = { payloadData in
            Task { @MainActor in
                ImageProgressSync.shared.applyRemote(payloadData)
            }
        }
        signalService.onApprovalSignal = { payloadData in
            Task { @MainActor in
                await RemoteApprovalManager.shared.handleApprovalSignal(payloadData)
            }
        }
        signalService.onCodeSessionSignal = { contextID, payloadData in
            // Trigger immediate poll of code session sync file
            // (RemoteCodeSessionMonitor is not a singleton — it's owned by ChatView,
            // so we post a notification that ChatView can observe)
            var userInfo: [String: Any] = [:]
            if let data = payloadData { userInfo["payloadData"] = data }
            if let ctx = contextID { userInfo["contextID"] = ctx }
            NotificationCenter.default.post(name: .cloudKitCodeSessionSignal, object: nil, userInfo: userInfo.isEmpty ? nil : userInfo)
        }
        signalService.onHeartbeatSignal = { payloadData in
            Task { @MainActor in
                await AriHelpersRegistry.shared.handleHeartbeatSignal(payloadData)
            }
        }
        // Live assistant text from the executing device. Applied straight to
        // ChatModel rather than routed through ChatView, so a dispatch keeps
        // streaming into the conversation even when that view isn't on screen.
        signalService.onAssistantDeltaSignal = { payloadData in
            Task { @MainActor in
                AssistantStreamSync.shared.applyRemote(payloadData)
            }
        }
        signalService.onTerminalSnapshotSignal = { payloadData in
            Task { @MainActor in
                RemoteTerminalDirectory.shared.applyRemote(type: TerminalMirrorSettings.snapshotType, payload: payloadData)
            }
        }
        signalService.onConversationSyncSignal = { contextID in
            var userInfo: [String: Any] = [:]
            if let ctx = contextID { userInfo["contextID"] = ctx }
            NotificationCenter.default.post(
                name: .cloudKitConversationSyncSignal,
                object: nil,
                userInfo: userInfo.isEmpty ? nil : userInfo
            )
        }

        // Direct LAN transport — same payloads, no round trip through
        // Apple's servers when both devices are on the same network.
        // Fold the passphrase and its history onto the iCloud Keychain before
        // anything encrypts or decrypts. Idempotent; see
        // PassphraseManager.migrateToSyncedKeychain.
        PassphraseManager.shared.migrateToSyncedKeychain()

        LANPeerTransport.shared.start()

        #if os(macOS)
        // Terminal mirroring to other devices. Idle until the user turns it on.
        TerminalMirrorPublisher.shared.start()
        #endif

        // Setup after callbacks are wired so no signals are missed
        await signalService.setup()
    }

    /// The picture Luma handed over, observed so the sheet actually appears.
    ///
    /// Reading `PhotoStudioCoordinator.shared.pending` inside a Binding's
    /// getter looks equivalent and is not: nothing subscribes to the object,
    /// so when the coordinator publishes a picture the view never re-renders
    /// and the sheet never presents. Ari came to the front on the handoff
    /// and then sat there.
    @ObservedObject private var photoStudio = PhotoStudioCoordinator.shared

    /// Opens a picture Luma handed over.
    ///
    /// Saving goes back to the Photos library rather than into a
    /// conversation: the picture came from someone's library by way of an
    /// editor, and that is where they are expecting to find it again.
    private func openHandedOverPicture(_ url: URL) {
        guard let id = AriURLRoute.handoffID(in: url),
              let delivery = PhotoStudioHandoff.claim(id) else { return }

        PhotoStudioHandoff.openDelivery = delivery
        let destination = delivery.manifest.returnURL == nil
            ? nil
            : (delivery.manifest.sourceApp ?? "Luma Editor")
        PhotoStudioCoordinator.shared.open(delivery.image, returningTo: destination) { edited in
            // Home if there is a way home, the library otherwise. Ending in
            // the library when the picture came from the middle of an edit
            // leaves two pictures and no finished one.
            if let back = PhotoStudioHandoff.sendBack(edited, for: delivery) {
                PhotoStudioHandoff.openDelivery = nil
                // The studio's work is done once the picture is on its way.
                PhotoStudioCoordinator.shared.clear()
                #if os(macOS)
                NSWorkspace.shared.open(back)
                #else
                UIApplication.shared.open(back)
                #endif
            } else {
                PhotoStudioHandoff.saveToPhotos(edited)
            }
        }
    }

    @MainActor private static var lumaLookInFlight = false
    @MainActor private static var lastLumaLookAt = Date.distantPast

    /// `ari://luma-look`: the described look becomes Luma sliders, written
    /// by the current model, and Luma opens with them. Failures are logged
    /// and reported through Luma's own door — a refused recipe shows Luma's
    /// alert naming the field — so an automation gets a visible outcome.
    private func writeLookForLuma(_ url: URL) {
        guard let request = AriURLRoute.lumaLook(in: url) else { return }
        // One at a time, and not more than one every few seconds: each link costs a model call, and a page can fire many.
        Task { @MainActor in
            guard !Self.lumaLookInFlight, Date().timeIntervalSince(Self.lastLumaLookAt) > 5 else { return }
            Self.lumaLookInFlight = true
            Self.lastLumaLookAt = Date()
            defer { Self.lumaLookInFlight = false }
            do {
                let model = IntentModelRouter.resolve(nil)
                let recipe = try await LumaRecipeBridge.write(look: request.look, model: model)
                guard let lumaURL = LumaRecipeBridge.url(for: recipe, name: request.name, intensity: request.intensity,
                                                         keepAsPreset: request.keepAsPreset) else { return }
                LumaRecipeBridge.open(lumaURL)
            } catch {
                LumaRecipeBridge.report(error, for: request.look)
            }
        }
    }

    /// Opens a folder another app handed over as the workspace of a new Code
    /// Session. The manager reports an unreadable folder through its feedback
    /// banner; this only parses the URL and brings the app forward.
    private func openHandedOverFolder(_ url: URL) {
        guard let folder = AriURLRoute.folderURL(in: url) else {
            CodeSessionManager.shared.workspaceFeedback = CodeSessionManager.WorkspaceFeedback(
                message: "The link did not name a folder to open.", isError: true)
            return
        }
        _ = CodeSessionManager.shared.openFolder(folder, chatModel: ChatModel.shared)
        #if os(macOS)
        NSApp.activate(ignoringOtherApps: true)
        #endif
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                #if DIRECT_DISTRIBUTION
                .tesseraGateIfNeeded(AriLicense.shared)
                #endif
                // CloudKit + LAN signal wiring, deliberately after the first
                // frame rather than in `init()`: CKContainer creation traps
                // rather than throws when the container isn't provisioned for
                // the running build, and on the launch path that trap is a
                // crash-on-open with no UI ever shown (build 602).
                .task { await AriApp.startRemoteSignalServices() }
                // Miller Suite entitlement: first read, plus the StoreKit update listener.
                .task { AriSuite.shared.start() }
                // ari://look — the camera, from wherever a link can be put:
                // a Lock Screen control, the Action Button, Back Tap, a
                // shortcut. Deliberately a URL rather than another intent so
                // nothing outside the app needs to share code with it.
                .onOpenURL { url in
                    switch AriURLRoute(url) {
                    case .lookAtSomething:
                        LiveLookLaunch.request()
                    case .photoStudioHandoff:
                        // Handed over from Luma Editor. Luma does the work
                        // that adjusts a photograph; anything that invents
                        // content in one belongs here, and the split is what
                        // keeps the difference visible.
                        openHandedOverPicture(url)
                    case .lumaLook:
                        // The other direction: words in, Luma's sliders out.
                        // Ari writes the recipe, Luma renders it and keeps
                        // every slider live. See LumaRecipeBridge.
                        writeLookForLuma(url)
                    case .codeSessionFolder:
                        // Handed over from Enter Space's file browser (or any
                        // app that builds the URL): the folder becomes the
                        // workspace of a fresh Code Session.
                        openHandedOverFolder(url)
                    case nil:
                        break
                    }
                }
                #if !os(macOS)
                // macOS has a Photo Studio window that watches the
                // coordinator; iOS needs somewhere for a handed-over picture
                // to appear, and the root is the only view guaranteed to be
                // on screen when a URL arrives.
                .sheet(item: Binding(get: { photoStudio.pending },
                                     set: { if $0 == nil { photoStudio.clear() } })) { picture in
                    // In a navigation stack for its bar: the studio's Save and
                    // the way out are toolbar items, and a bare sheet has no
                    // toolbar to put them in — the studio opened from Luma had
                    // no Save at all, and no close button.
                    NavigationStack {
                        PhotoStudioView(image: picture.image,
                                        onSave: picture.onSave,
                                        returnsTo: picture.returnsTo)
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button {
                                        photoStudio.clear()
                                    } label: {
                                        Image(systemName: "xmark")
                                    }
                                    .accessibilityLabel(Text("Close"))
                                }
                            }
                    }
                }
                #endif
                // Spotlight result tapped → deep-link into that conversation.
                // Only regular conversations are ever indexed (see
                // ConversationSpotlightIndexer.shouldIndex), so this can never
                // bypass the private-conversation biometric gate.
                .onContinueUserActivity(CSSearchableItemActionType) { activity in
                    guard let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                          let conversationID = ConversationSpotlightIndexer.conversationID(fromUniqueIdentifier: identifier) else {
                        return
                    }
                    ChatModel.shared.openConversation(withID: conversationID)
                }
                // "Continue on iPhone" handoff from the Apple Watch remote.
                // The watch only ever hands off the dedicated regular
                // "Apple Watch" conversation; openConversation can't reach
                // private conversations (they live in a separate list).
                .onContinueUserActivity(WatchRelayActivity.continueOnPhone) { activity in
                    guard let idString = activity.userInfo?[WatchRelayActivity.conversationIDKey] as? String,
                          let conversationID = UUID(uuidString: idString) else {
                        return
                    }
                    ChatModel.shared.openConversation(withID: conversationID)
                }
        }

        #if os(macOS)
        // Two things that are not dialogs and should never have been sheets:
        // a viewfinder you want beside the conversation it is feeding, and an
        // editing room you want as big as the screen will allow.
        Window("Look at Something", id: LiveLookCoordinator.windowID) {
            PrivacyBlurWrapper {
                LiveCameraView(voice: VoiceManager.shared)
            }
        }
        .defaultSize(width: 760, height: 820)
        .windowResizability(.contentMinSize)

        Window("Film Studio", id: FilmStudioWindow.windowID) {
            PrivacyBlurWrapper {
                FilmStudioView()
                    .requiresAriPro(.filmStudio, fillsSpace: true)
            }
        }
        .defaultSize(width: 1180, height: 760)
        .windowResizability(.contentMinSize)

        Window("Photo Studio", id: PhotoStudioWindow.windowID) {
            PrivacyBlurWrapper {
                PhotoStudioHost()
            }
        }
        .defaultSize(width: 1100, height: 740)
        .windowResizability(.contentMinSize)

        Window("Soundboard", id: SoundboardWindow.windowID) {
            PrivacyBlurWrapper {
                SoundboardView()
                    .requiresAriPro(.soundboard, fillsSpace: true)
            }
        }
        .defaultSize(width: 620, height: 720)
        .windowResizability(.contentMinSize)
        #endif
    }
}
