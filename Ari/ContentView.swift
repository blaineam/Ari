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
        // First check if it's the bundled default model
        if modelName == "gemma-4-e2b-it-4bit" {
            if let bundlePath = Bundle.main.path(forResource: "gemma-4-e2b-it-4bit", ofType: nil) {
                return bundlePath
            }
        }

        // Check mlx-models/ and Hub cache via centralized resolver
        if let resolved = MLXModelDownloader.resolveModelDirectory(modelName) {
            return resolved.path
        }

        // If model not found, fallback to bundled model (but avoid infinite recursion)
        if modelName != "gemma-4-e2b-it-4bit" {
            return getModelPath(for: "gemma-4-e2b-it-4bit")
        }

        // No model available at all — return empty string so LLM.init handles gracefully
        return ""
    }
    
    var body: some View {
        Group {
            if let bot = bot {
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
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .background:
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

                // Unload local model when entering background to free memory
                if !useSelectedModel && bot != nil {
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
