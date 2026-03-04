//
//  ContentView.swift
//  Ari
//
//  Created by Blaine Miller on 3/25/24.
//

import SwiftUI

struct ContentView: View {
    @AppStorage("UseSelectedModel") private var useSelectedModel: Bool = false
    @AppStorage("SelectedLocalModel") private var selectedLocalModel: String = "gemma-3-4b-it-Q4_K_M.gguf"
    @State private var bot: Bot? = nil
    @State private var previousLocalModel: String = ""
    @State private var isReloadingModel: Bool = false
    @State private var showPrivacyBlur: Bool = false
    @Environment(\.scenePhase) private var scenePhase
    
    private func getModelPath(for modelName: String) -> String {
        let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!

        // First check if it's the bundled default model
        if modelName == "gemma-3-4b-it-Q4_K_M.gguf" {
            let documentsModelPath = documentsPath.appendingPathComponent(modelName).path

            #if os(iOS)
            // On iOS, mmap from app bundle fails for large files
            // Copy bundled model to Documents on first launch
            if FileManager.default.fileExists(atPath: documentsModelPath) {
                return documentsModelPath
            }

            if let bundlePath = Bundle.main.path(forResource: "gemma-3-4b-it-Q4_K_M", ofType: "gguf") {
                do {
                    try FileManager.default.copyItem(atPath: bundlePath, toPath: documentsModelPath)
                    return documentsModelPath
                } catch {
                    print("❌ iOS: Failed to copy model: \(error)")
                }
            }
            #endif

            return Bundle.main.path(forResource: "gemma-3-4b-it-Q4_K_M", ofType: "gguf") ?? ""
        }

        // Otherwise check in documents directory
        let modelPath = documentsPath.appendingPathComponent(modelName).path

        // Verify the file exists
        if FileManager.default.fileExists(atPath: modelPath) {
            return modelPath
        }

        // If model not found, fallback to bundled model (with iOS handling)
        return getModelPath(for: "gemma-3-4b-it-Q4_K_M.gguf")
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
            // Privacy blur overlay for app switcher/multitasking view
            if showPrivacyBlur {
                Rectangle()
                    .fill(.black.opacity(0.5))
                    .ignoresSafeArea()
                    .blur(radius: 30)
                    .transition(.opacity)
            }
        }
        .onAppear {
            if bot == nil {
                if useSelectedModel {
                    // Cloud model - create bot without local model
                    bot = Bot(nil, false, nil, false, forceCloudModel: true)
                } else {
                    // Local model - load the selected model
                    let modelPath = getModelPath(for: selectedLocalModel)
                    bot = Bot(modelPath, false, nil, false, forceCloudModel: false)
                    previousLocalModel = selectedLocalModel
                }
            }

            // On cold launch, start with a fresh conversation if the current one has messages
            let wasPrivate = UserDefaults.standard.bool(forKey: "lastActiveConversationWasPrivate")
            if !wasPrivate {
                let chatModel = ChatModel.shared
                if let current = chatModel.current {
                    let hasUserMessages = current.messages.contains(where: { $0.isCurrentUser })
                    if hasUserMessages {
                        // Current conversation has been used - create a fresh one
                        chatModel.add(Conversation())
                        bot?.history = []
                    }
                    // If current conversation is empty, just reuse it
                }
            }

            // Check if last active conversation was private and attempt to restore it
            Task {
                // Debug logging
                let lastConvoIDString = UserDefaults.standard.string(forKey: "lastActiveConversationID")
                let wasPrivate = UserDefaults.standard.bool(forKey: "lastActiveConversationWasPrivate")
                print("🔐 DEBUG - App startup:")
                print("  - lastActiveConversationID: \(lastConvoIDString ?? "nil")")
                print("  - lastActiveConversationWasPrivate: \(wasPrivate)")

                if let lastConvoIDString = lastConvoIDString,
                   let lastConvoID = UUID(uuidString: lastConvoIDString),
                   wasPrivate {
                    print("🔐 App startup: Last conversation was private (\(lastConvoID)), attempting to authenticate")

                    // Try to unlock private section
                    let authenticated = await ChatModel.shared.unlockPrivateSection()

                    await MainActor.run {
                        if authenticated {
                            print("✅ Authentication successful, restoring private conversation")
                            // Try to find and select the private conversation
                            if let privateConvo = ChatModel.shared.privateConversations.first(where: { $0.id == lastConvoID }) {
                                ChatModel.shared.select(privateConvo)
                                // Update bot history
                                bot?.history = privateConvo.history
                            } else {
                                print("⚠️ Private conversation not found, falling back to most recent non-private")
                                if let mostRecent = ChatModel.shared.conversations.first {
                                    ChatModel.shared.select(mostRecent)
                                    bot?.history = mostRecent.history
                                }
                            }
                        } else {
                            print("❌ Authentication failed, switching to most recent non-private conversation")

                            // CRITICAL: Clear UserDefaults so we don't keep retrying
                            UserDefaults.standard.removeObject(forKey: "lastActiveConversationWasPrivate")
                            print("🗑️ Cleared lastActiveConversationWasPrivate from UserDefaults to prevent retry loop")

                            // Switch to non-private conversation
                            if let mostRecent = ChatModel.shared.conversations.first {
                                ChatModel.shared.select(mostRecent)
                                bot?.history = mostRecent.history
                                print("✅ Switched to non-private conversation: \(mostRecent.id)")
                            }
                        }
                    }
                }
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
            let normalizedOld = oldValue.replacingOccurrences(of: ".gguf", with: "")
            let normalizedNew = newValue.replacingOccurrences(of: ".gguf", with: "")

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
                // Show privacy blur for app switcher
                withAnimation(.easeInOut(duration: 0.2)) {
                    showPrivacyBlur = true
                }

                // Save conversations before going to background
                ChatModel.shared.save()

                // Lock private section if currently viewing a private conversation
                if let current = ChatModel.shared.current, current.isPrivate {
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
                // Hide privacy blur
                withAnimation(.easeInOut(duration: 0.2)) {
                    showPrivacyBlur = false
                }

                // Check if we need to re-authenticate for a private conversation
                Task {
                    // Debug logging
                    let lastConvoIDString = UserDefaults.standard.string(forKey: "lastActiveConversationID")
                    let wasPrivate = UserDefaults.standard.bool(forKey: "lastActiveConversationWasPrivate")
                    let isUnlocked = ChatModel.shared.isPrivateSectionUnlocked
                    print("🔐 ========================================")
                    print("🔐 [ACTIVE] Returning from background")
                    print("🔐 ========================================")
                    print("🔐 lastActiveConversationID: \(lastConvoIDString ?? "nil")")
                    print("🔐 lastActiveConversationWasPrivate: \(wasPrivate)")
                    print("🔐 isPrivateSectionUnlocked: \(isUnlocked)")
                    print("🔐 ========================================")

                    // Check if last active conversation was private (stored when going to background)
                    if let lastConvoIDString = lastConvoIDString,
                       let lastConvoID = UUID(uuidString: lastConvoIDString),
                       wasPrivate,
                       !isUnlocked {

                        print("🔐 ✅ ALL CONDITIONS MET - Attempting biometric authentication for private conversation: \(lastConvoID)")

                        // Try to unlock with biometrics
                        let success = await ChatModel.shared.unlockPrivateSection()

                        await MainActor.run {
                            if success {
                                print("✅ Re-authentication successful, restoring private conversation")
                                // Try to find and select the private conversation
                                if let privateConvo = ChatModel.shared.privateConversations.first(where: { $0.id == lastConvoID }) {
                                    ChatModel.shared.select(privateConvo)
                                    bot?.history = privateConvo.history
                                } else {
                                    print("⚠️ Private conversation not found, falling back to most recent non-private")
                                    if let mostRecentRegular = ChatModel.shared.conversations.first {
                                        ChatModel.shared.select(mostRecentRegular)
                                        bot?.history = mostRecentRegular.history
                                    }
                                }
                            } else {
                                print("❌ Re-authentication failed, switching to most recent non-private conversation")

                                // CRITICAL: Clear UserDefaults so we don't keep retrying
                                UserDefaults.standard.removeObject(forKey: "lastActiveConversationWasPrivate")
                                print("🗑️ Cleared lastActiveConversationWasPrivate from UserDefaults to prevent retry loop")

                                // Switch to non-private conversation
                                if let mostRecentRegular = ChatModel.shared.conversations.first {
                                    ChatModel.shared.select(mostRecentRegular)
                                    bot?.history = mostRecentRegular.history
                                    print("✅ Switched to non-private conversation: \(mostRecentRegular.id)")
                                }

                                // Ensure blur is removed after fallback
                                showPrivacyBlur = false
                                print("✅ Cleared privacy blur after authentication failure")
                            }
                        }
                    } else {
                        print("🔐 Conditions NOT met for biometric auth - no action taken")
                    }
                }

                // Reload model if it was unloaded and we're using local models
                if !useSelectedModel && bot == nil {
                    let modelPath = getModelPath(for: selectedLocalModel)
                    bot = Bot(modelPath, false, nil, false, forceCloudModel: false)
                }
            case .inactive:
                // Show privacy blur immediately when becoming inactive
                withAnimation(.easeInOut(duration: 0.1)) {
                    showPrivacyBlur = true
                }

                // CRITICAL: Save private conversation state BEFORE any locking happens
                // .inactive often happens before .background when user switches apps
                if let current = ChatModel.shared.current, current.isPrivate {
                    UserDefaults.standard.set(current.id.uuidString, forKey: "lastActiveConversationID")
                    UserDefaults.standard.set(true, forKey: "lastActiveConversationWasPrivate")
                    print("🔒 [INACTIVE] Saved private conversation \(current.id) to UserDefaults")
                }

                // Save conversations when app is about to terminate
                // This is critical for preserving the most recent messages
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
