//
//  ContentView.swift
//  Ari
//
//  Created by Blaine Miller on 3/25/24.
//

import SwiftUI
import Tessera

struct ContentView: View {
    @AppStorage("UseSelectedModel") private var useSelectedModel: Bool = false
    @AppStorage("SelectedLocalModel") private var selectedLocalModel: String = "gemma-4-e2b-it-4bit"
    /// Whether the first-launch "download the on-device Gemma vision model"
    /// sheet has been shown. Offered once to anyone without a local model.
    @AppStorage("HasOfferedGemmaDownload") private var hasOfferedGemmaDownload: Bool = false
    @State private var showGemmaOnboarding: Bool = false
    @State private var bot: Bot? = nil
    @State private var previousLocalModel: String = ""
    @State private var isReloadingModel: Bool = false
    /// Start blurred when the previous session was private so the very first
    /// frame never exposes content before authentication completes.
    @State private var showPrivacyBlur: Bool = UserDefaults.standard.bool(forKey: "lastActiveConversationWasPrivate")
    /// Prevents a second auth Task from spawning when macOS cycles .inactive→.active
    /// while a Touch ID / password dialog is already on screen.
    @State private var authInProgress: Bool = false
    @Environment(\.scenePhase) private var scenePhase
    
    /// Trigger biometric / password authentication for private conversations.
    /// Guards against re-entrant calls (e.g. macOS .inactive→.active cycles).
    /// On success: drops blur and restores the saved private conversation.
    /// On failure: blur stays, Unlock / Skip buttons remain visible.
    private func triggerPrivateAuth() {
        guard !authInProgress else { return }
        Task {
            await MainActor.run { authInProgress = true }
            let success = await ChatModel.shared.unlockPrivateSection()
            await MainActor.run {
                authInProgress = false
                if success {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showPrivacyBlur = false
                    }
                    if let idStr = UserDefaults.standard.string(forKey: "lastActiveConversationID"),
                       let lastID = UUID(uuidString: idStr),
                       let convo = ChatModel.shared.privateConversations.first(where: { $0.id == lastID }) {
                        ChatModel.shared.select(convo)
                        bot?.history = convo.history
                    }
                }
                // Failure: blur stays, user sees Unlock / Skip buttons
            }
        }
    }

    private func getModelPath(for modelName: String) -> String {
        // No bundled model anymore — resolve from downloaded models only.
        // An empty path means "not downloaded"; LLM.init / Bot treat that as a
        // no-local-model state and fall back to the cloud / Apple Intelligence
        // backend, while the first-launch sheet offers the Gemma download.
        // A picture model never resolves (LocalTextModelResolver).
        if case .found(let resolved) = LocalTextModelResolver.resolve(modelName) {
            return resolved.path
        }
        return ""
    }

    /// Decide whether to present the first-launch Gemma download offer. Shown
    /// once to anyone who has no fully-downloaded local model — this covers
    /// fresh installs AND existing users who relied on the (now-removed)
    /// bundled model. If a local model is already present, mark it offered so
    /// the sheet never appears.
    private func maybePresentGemmaOnboarding() {
        guard !AriScreenshotMode.isActive, !hasOfferedGemmaDownload, !showPrivacyBlur else { return }
        let hasLocalModel = MLXModelDownloader.shared
            .listDownloadedModelsDetailed()
            .contains { !$0.isPartial }
        if hasLocalModel {
            hasOfferedGemmaDownload = true
        } else {
            showGemmaOnboarding = true
        }
    }

    /// Start downloading the best on-device Gemma vision model for this device
    /// and make it the selected local model. If Apple Intelligence is available
    /// it becomes the active chat backend while the (multi-GB) download runs, so
    /// the user has a working assistant immediately instead of a local model
    /// that errors until the files land. Without Apple Intelligence the local
    /// model becomes usable once the download finishes (chat shows a
    /// "downloading…" state in the meantime).
    private func startRecommendedGemmaDownload() {
        let rec = MLXModelRegistry.recommendedGemmaForThisDevice
        MLXModelDownloader.startDownload(repoID: rec.repoID, modelName: rec.name)
        selectedLocalModel = rec.name
        UserDefaults.standard.set(rec.name, forKey: "SelectedLocalModel")
        UserDefaults.standard.set(rec.name, forKey: "AppIntentsModel")
        if ChatBackendSelector.foundationModelsBackend()?.availability.isAvailable == true {
            UserDefaults.standard.set(ModelProvider.appleIntelligence.rawValue, forKey: "SelectedCloudProvider")
            useSelectedModel = true
        }
        hasOfferedGemmaDownload = true
        showGemmaOnboarding = false
    }

    /// User declined the on-device model. Keep Apple Intelligence as the chat
    /// backend when it's available so text chat still works out of the box.
    private func skipGemmaOnboarding() {
        if ChatBackendSelector.foundationModelsBackend()?.availability.isAvailable == true {
            UserDefaults.standard.set(ModelProvider.appleIntelligence.rawValue, forKey: "SelectedCloudProvider")
            useSelectedModel = true
        }
        hasOfferedGemmaDownload = true
        showGemmaOnboarding = false
    }

    var body: some View {
        Group {
            if AriScreenshotMode.isActive, AriScreenshotMode.scene == "paywall" {
                AriPaywallSheet()   // capture: the paywall on its own, like a full-screen sheet
            } else if let bot = bot {
                ChatView(bot)
            } else {
                VStack(spacing: 20) {
                    ProgressView()
                        .scaleEffect(1.5)
                    Text(isReloadingModel ? "Reloading model..." : "Loading...")
                        .font(.headline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.9))
            }
        }
        .blur(radius: showPrivacyBlur ? 50 : 0)
        .overlay {
            if showPrivacyBlur {
                ZStack {
                    Rectangle()
                        .fill(.ultraThinMaterial)
                        .ignoresSafeArea()

                    VStack(spacing: 16) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 40))
                            .foregroundStyle(.secondary)

                        Text("Private Conversations Locked")
                            .font(.title3.weight(.medium))
                            .foregroundStyle(.secondary)

                        if !authInProgress {
                            // Show Unlock + Cancel only when no auth prompt is active.
                            // Auth is auto-triggered on launch; these are fallbacks if
                            // the user cancels the system prompt and wants to retry or skip.
                            Button {
                                triggerPrivateAuth()
                            } label: {
                                Label("Unlock", systemImage: BiometricAuthManager.shared.biometricType().iconName)
                                    .font(.headline)
                                    .padding(.horizontal, 24)
                                    .padding(.vertical, 10)
                            }
                            .buttonStyle(.borderedProminent)

                            Button("Skip") {
                                UserDefaults.standard.removeObject(forKey: "lastActiveConversationWasPrivate")
                                if let regular = ChatModel.shared.conversations.first {
                                    ChatModel.shared.select(regular)
                                    bot?.history = regular.history
                                }
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showPrivacyBlur = false
                                }
                            }
                            .foregroundStyle(.secondary)
                        } else {
                            ProgressView()
                                .padding(.top, 8)
                        }
                    }
                }
                .transition(.opacity)
            }
        }
        .onAppear {
            // Screenshot automation: show the demo conversation immediately with
            // a no-model cloud Bot (skip the heavy MLX load) and no privacy blur.
            if AriScreenshotMode.isActive {
                if bot == nil { bot = Bot(nil, false, nil, false, forceCloudModel: true) }
                showPrivacyBlur = false
                return
            }
            if bot == nil {
                if useSelectedModel {
                    bot = Bot(nil, false, nil, false, forceCloudModel: true)
                } else {
                    let modelPath = getModelPath(for: selectedLocalModel)
                    bot = Bot(modelPath, false, nil, false, forceCloudModel: false)
                    previousLocalModel = selectedLocalModel
                }
            }

            let wasPrivate = UserDefaults.standard.bool(forKey: "lastActiveConversationWasPrivate")
            if !wasPrivate {
                let chatModel = ChatModel.shared
                if let current = chatModel.current {
                    let hasUserMessages = current.messages.contains(where: { $0.isCurrentUser })
                    if hasUserMessages {
                        chatModel.add(Conversation())
                        bot?.history = []
                    }
                }
            }

            // Ensure blur is active before auth starts
            if wasPrivate {
                showPrivacyBlur = true
            }

            // Auto-trigger authentication on cold launch
            if wasPrivate {
                triggerPrivateAuth()
            }

            // First-launch: offer the on-device Gemma vision download (skippable).
            // Deferred when the privacy lock is up so it never covers the unlock UI.
            if !wasPrivate {
                maybePresentGemmaOnboarding()
            }
        }
        .sheet(isPresented: $showGemmaOnboarding) {
            GemmaOnboardingView(
                recommended: MLXModelRegistry.recommendedGemmaForThisDevice,
                appleIntelligenceAvailable: ChatBackendSelector.foundationModelsBackend()?.availability.isAvailable == true,
                onDownload: startRecommendedGemmaDownload,
                onSkip: skipGemmaOnboarding
            )
            #if os(macOS)
            .frame(width: 460)
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: .showGemmaDownloadBanner)) { _ in
            showGemmaOnboarding = true
        }
        .onChange(of: useSelectedModel) { oldValue, newValue in
            // Preserve history
            let history = bot?.history ?? []

            if newValue {
                // CRITICAL: Check if any conversations are actively using the local model
                // Don't unload if background conversations are still running with local model
                if !ChatModel.shared.conversationsUsingLocalModel.isEmpty {
                    print("⚠️ Not unloading local model - \(ChatModel.shared.conversationsUsingLocalModel.count) conversation(s) still using it")
                    print("   Active conversations: \(ChatModel.shared.conversationsUsingLocalModel.map { $0.uuidString })")

                    // Create new cloud bot without stopping local model
                    // The local model will remain loaded for background conversations
                    isReloadingModel = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        bot = Bot(nil, false, nil, false, history: history, forceCloudModel: true)
                        isReloadingModel = false
                    }
                    return
                }

                // No conversations using local model - safe to cleanup
                print("✅ No conversations using local model - proceeding with cleanup")

                // Switching TO cloud model - cleanup local model
                bot?.stop()
                bot?.cleanup()  // Explicitly cleanup local model resources

                // Clear existing bot and force deallocation
                isReloadingModel = true

                // Force immediate cleanup of local model
                autoreleasepool {
                    bot = nil
                }

                // Create new bot without local model
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    bot = Bot(nil, false, nil, false, history: history, forceCloudModel: true)
                    isReloadingModel = false
                }
            } else {
                // Switching FROM cloud to local model
                // Stop any ongoing predictions
                bot?.stop()
                
                // Clear existing bot and force deallocation
                isReloadingModel = true
                bot = nil
                
                // Give more time for proper cleanup and memory deallocation
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    // Force a memory cleanup cycle
                    autoreleasepool {
                        let modelPath = getModelPath(for: selectedLocalModel)
                        bot = Bot(modelPath, false, nil, false, history: history, forceCloudModel: false)
                        isReloadingModel = false
                    }
                }
            }
        }
        .onChange(of: selectedLocalModel) { oldValue, newValue in
            // Normalize model names for comparison (handle with/without .gguf extension)
            let normalizedOld = oldValue.replacingOccurrences(of: ".gguf", with: "").replacingOccurrences(of: "-4bit", with: "")
            let normalizedNew = newValue.replacingOccurrences(of: ".gguf", with: "").replacingOccurrences(of: "-4bit", with: "")

            // Only recreate bot if we're using local models and the model actually changed
            if !useSelectedModel && normalizedNew != normalizedOld {
                // Preserve history
                let history = bot?.history ?? []
                
                // Stop any ongoing predictions and cleanup
                bot?.stop()
                bot?.cleanup()  // Explicitly cleanup resources
                
                // Clear existing bot and force deallocation
                isReloadingModel = true
                
                // Force immediate cleanup
                autoreleasepool {
                    bot = nil
                }
                
                // Update previousLocalModel immediately
                previousLocalModel = newValue
                
                // Force memory cleanup before loading new model
                #if os(iOS)
                // On iOS, be more aggressive with memory cleanup
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    autoreleasepool {
                        // Force memory warning to trigger cleanup
                        URLCache.shared.removeAllCachedResponses()
                        
                        // Load new model
                        let modelPath = getModelPath(for: newValue)
                        bot = Bot(modelPath, false, nil, false, history: history, forceCloudModel: false)
                        isReloadingModel = false
                    }
                }
                #else
                // On macOS, shorter delay
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    autoreleasepool {
                        let modelPath = getModelPath(for: newValue)
                        bot = Bot(modelPath, false, nil, false, history: history, forceCloudModel: false)
                        isReloadingModel = false
                    }
                }
                #endif
            }
        }
        // Miller Suite: re-read the entitlement whenever the app comes forward (a purchase or
        // subscription change made elsewhere shows up here).
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active { Task { await AriSuite.shared.refresh() } }
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .background:
                // sca.reveal-reguard-on-return: a reveal is EPHEMERAL, so forget
                // it on a real background (not the transient .inactive of Control
                // Center or the app switcher peek). Done here, in the root view:
                // unloading the local model below destroys ChatView, and anything
                // it remembered to do on the way back goes with it.
                SensitiveMediaGuard.shared.reguardRevealedContent()

                // Save conversations before going to background
                ChatModel.shared.save()

                // Lock private section if currently viewing a private conversation
                if let current = ChatModel.shared.current, current.isPrivate {
                    // Show privacy blur for app switcher ONLY for private conversations
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showPrivacyBlur = true
                    }
                    // CRITICAL: Save to UserDefaults BEFORE locking
                    // lockPrivateSection() will change current, which would overwrite UserDefaults
                    UserDefaults.standard.set(current.id.uuidString, forKey: "lastActiveConversationID")
                    UserDefaults.standard.set(true, forKey: "lastActiveConversationWasPrivate")
                    print("🔒 [BACKGROUND] Saved private conversation \(current.id) to UserDefaults before locking")

                    // Force UserDefaults to save immediately
                    UserDefaults.standard.synchronize()

                    ChatModel.shared.lockPrivateSection()
                } else {
                    print("🔒 [BACKGROUND] Current conversation is NOT private, not saving")
                }

                // Unload local model when entering background to free memory. Not while
                // Soundboard music is playing: unloading rebuilds this screen, which
                // closes Soundboard and stops the music the person just backgrounded
                // the app to keep listening to.
                if !useSelectedModel && bot != nil && !SoundboardModel.shared.isMusicActive {
                    // Preserve history before cleanup
                    let history = bot?.history ?? []

                    // Stop and cleanup
                    bot?.stop()
                    bot?.cleanup()

                    // Force deallocation
                    autoreleasepool {
                        bot = nil
                    }

                    // We'll recreate it when app becomes active again
                }
            case .active:
                // Re-check the LAN transport's shared key and (re)start it.
                //
                // Two devices launching for the first time can both mint a key
                // before iCloud Keychain converges; the loser adopts the winner's
                // on the next foreground rather than staying mutually unreachable.
                // Also covers the case where the keychain was locked at launch.
                LANPeerTransport.shared.refreshKey()

                // Skip everything while a biometric/password dialog is on screen.
                // macOS cycles .inactive → .active when system dialogs appear;
                // acting on that cycle would clear the blur or start duplicate auth.
                guard !authInProgress else { break }

                let wasPrivate = UserDefaults.standard.bool(forKey: "lastActiveConversationWasPrivate")
                let isUnlocked = ChatModel.shared.isPrivateSectionUnlocked
                let needsAuth = wasPrivate && !isUnlocked

                if needsAuth {
                    // Returning from background with a locked private session.
                    // Show blur and auto-trigger auth (same as cold launch).
                    showPrivacyBlur = true
                    triggerPrivateAuth()
                } else if showPrivacyBlur && !needsAuth {
                    // Was blurred for app-switcher but no private gate needed — clear
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showPrivacyBlur = false
                    }
                }

                // Reload model if it was unloaded and we're using local models
                if !useSelectedModel && bot == nil {
                    let modelPath = getModelPath(for: selectedLocalModel)
                    bot = Bot(modelPath, false, nil, false, forceCloudModel: false)
                }
            case .inactive:
                // Don't re-blur while we are mid-auth — the system auth dialog
                // itself causes .inactive and we need the overlay to stay as-is.
                guard !authInProgress else { break }

                // Save private conversation state BEFORE locking
                if let current = ChatModel.shared.current, current.isPrivate {
                    UserDefaults.standard.set(current.id.uuidString, forKey: "lastActiveConversationID")
                    UserDefaults.standard.set(true, forKey: "lastActiveConversationWasPrivate")
                    UserDefaults.standard.synchronize()
                    print("🔒 [INACTIVE] Saved private conversation \(current.id) to UserDefaults")

                    // ari.guards.convo-force-close: on iOS, .inactive fires for
                    // TRANSIENT events — the system Sensitive-Content / Declared
                    // Age Range sheet, Control Center, the app-switcher peek —
                    // NOT just real backgrounding. Calling lockPrivateSection()
                    // here POPS `current` to a non-private conversation, which is
                    // exactly the reported "opening a private SENSITIVE
                    // conversation force-closes it" bug (the SCA/age sheet trips
                    // .inactive the moment the blur cover analyzes). On iOS the
                    // real lock happens on .background (fires reliably), so here
                    // we ONLY blur for the app-switcher snapshot and KEEP the
                    // user on the conversation. macOS still locks on .inactive
                    // because .background is unreliable there.
                    #if os(macOS)
                    ChatModel.shared.lockPrivateSection()
                    #endif

                    // Now blur the UI (app-switcher privacy snapshot).
                    withAnimation(.easeInOut(duration: 0.1)) {
                        showPrivacyBlur = true
                    }
                }

                ChatModel.shared.save()
            @unknown default:
                break
            }
        }
    }
}

#Preview {
    ContentView()
}

// MARK: - First-launch on-device model offer

/// Simple, skippable sheet shown on first launch explaining why the user might
/// want the on-device Gemma 4 vision model. Ari now defaults to Apple
/// Intelligence (text) and downloads the right-sized Gemma model per device
/// instead of bundling a one-size-fits-all copy — keeping installs lightweight.
struct GemmaOnboardingView: View {
    /// The best-fitting Gemma vision model for this device (name/repo/size).
    let recommended: (name: String, repoID: String, estimatedMB: Int)
    let appleIntelligenceAvailable: Bool
    let onDownload: () -> Void
    let onSkip: () -> Void

    private var sizeText: String {
        String(format: "%.1f GB", Double(recommended.estimatedMB) / 1024.0)
    }

    private var displayName: String {
        recommended.name
            .replacingOccurrences(of: "-4bit", with: "")
            .replacingOccurrences(of: "-it", with: "")
            .replacingOccurrences(of: "-", with: " ")
    }

    var body: some View {
        // Content scrolls and text is fixed-size so nothing truncates on small
        // detents; the action buttons stay pinned to the bottom.
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 20) {
                    Image(systemName: "eye.circle.fill")
                        .font(.system(size: 56))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.tint)

                    Text("Add On-Device Vision")
                        .font(.title2.weight(.bold))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(spacing: 12) {
                        if appleIntelligenceAvailable {
                            Text("Ari uses Apple Intelligence for private, on-device text. To also send **photos and images** to a fully on-device model, download Gemma 4.")
                        } else {
                            Text("Download Gemma 4 to chat with a fully on-device model that understands **photos and images** — private and working offline, no account or API key needed.")
                        }
                        Text("We download the version that best fits this device, so it runs well without bloating your install.")
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 24)

                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle")
                        VStack(alignment: .leading, spacing: 2) {
                            Text(displayName)
                                .font(.subheadline.weight(.semibold))
                            Text("About \(sizeText) • one-time download")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 24)
                }
                .padding(.top, 28)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity)
            }

            VStack(spacing: 10) {
                Button(action: onDownload) {
                    Text("Download Gemma 4 (\(sizeText))")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)

                Button("Skip for Now", action: onSkip)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(iOS)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
        .interactiveDismissDisabled(true)
    }
}

extension Notification.Name {
    /// Posted by the local-models menu (or anywhere) to re-present the
    /// first-launch "Add On-Device Vision" download banner on demand.
    static let showGemmaDownloadBanner = Notification.Name("ari.showGemmaDownloadBanner")
}
