//
//  ChatView.swift
//  Ari
//
//  Fixed version with restored UI and functionality
//

import AVKit
import Combine
import SwiftUI
import MarkdownUI
import WebKit
#if os(iOS)
import Speech
import AVFoundation
import UIKit
import QuickLook
#endif

struct ChatView: View {
    @ObservedObject var chatModel: ChatModel = ChatModel.shared
    @ObservedObject var bot: Bot
    @Environment(\.scenePhase) private var scenePhase

    init(_ bot: Bot) {
        self.bot = bot
    }

    @State private var inputText: String = ""
    @State private var spokenText: String = ""
    @State private var spokenWordCount: Int = 0  // Track how many words we've already spoken
    @State private var waitingForTTSToFinish: Bool = false
    @State private var isTTSSpeaking: Bool = false
    @AppStorage("TTS") private var TTS: Bool = false
    @AppStorage("UseSelectedModel") private var useSelectedModel: Bool = true
    @AppStorage("SelectedCloudProvider") private var selectedCloudProvider: ModelProvider = .openai
    @AppStorage("AutoScroll") private var autoScroll: Bool = true
    @AppStorage("StartInConversationMode") private var startInConversationMode: Bool = false
    
    // Removed currentResponse and currentResponseID - using simple array-based approach
    @State private var selectedConversation: Conversation?
    @State private var isDrawerOpen = false
    @State private var loading = false
    @State private var presentedPrompts: [SuggestedMessage] = []
    @State private var confirmDelete: Bool = false
    @State private var lastUserQuery: String = ""
    @State private var responseTargetConversationID: UUID? = nil  // Track which conversation the response belongs to
    @State private var showingModelDownload = false
    @State private var showingAPISettings = false
    @State private var showingPrivacyWarning = false
    @State private var pendingCloudProvider: ModelProvider = .openai
    @State private var pendingCloudModel = ""
    #if os(macOS)
    @State private var cameraWindowController: NSWindowController?
    @State private var cameraWindowDelegate: WindowDelegate?
    #endif
    @State private var showImageGenerationPrivacyWarning = false
    @State private var pendingImagePrompt = ""
    @State private var showCloudRequestPrivacyWarning = false
    @State private var pendingUserMessage = ""
    @State private var showRepeatPromptDialog = false
    @State private var repeatPromptMessage: Message? = nil
    @State private var repeatCount = 3
    @State private var isRepeating = false
    @State private var shouldStopRepeating = false
    @State private var pendingIsImageRequest = false
    @State private var hasShownPrivacyWarningThisSession = false
    @State private var hasUsedNonCloudModel = true  // Start as true to not show on first cloud use
    
    @StateObject private var voiceManager = VoiceManager()
    @StateObject private var speechManager = SpeechManager()
    #if os(iOS)
    @State private var selectedImages: [UIImage] = []
    @State private var imageSourceType: ImageSourceType?
    @State private var showingImagePicker = false
    #else
    @State private var selectedImages: [NSImage] = []
    #endif
    @State private var showingQuickLook = false
    @State private var quickLookURL: URL?
    @State private var showingDocumentPicker = false
    @State private var attachedDocumentURLs: [URL] = []
    @State private var attachedDocumentContents: [(name: String, content: String)] = []
    @State private var showingExportFolderPicker = false
    @State private var isExportingImages = false
    @State private var shareItemURL: URL?
    @State private var showingShareFormatDialog = false
    @State private var imageGenerationHelper: ImageGenerationHelper?

    @FocusState private var inputFocused: Bool
    @State private var scrollID = UUID()
    @State private var isProcessingTranscription = false
    private let synthesizer: AVSpeechSynthesizer = .init()
    
    @State private var availableOllamaModels: [String] = []
    @State private var availableDrawThingsModels: [String] = []
    @AppStorage("SelectedDrawThingsModel") private var selectedDrawThingsModel = ""
    @State private var downloadedModels: [String] = []
    @State private var isMainMenuOpen = false
    @State private var lastModelRefreshTime = Date()
    @State private var modelRefreshTimer: Timer?
    @State private var isRefreshingModels = false
    @State private var selectedConversationTab: ConversationTab = .regular

    enum ConversationTab {
        case regular
        case private_
    }
    
    // MARK: - AppStorage for Models
    @AppStorage("SelectedLocalModel") private var selectedLocalModel = "gemma-3-4b-it-Q4_K_M.gguf"
    @AppStorage("SelectedOpenAIModel") private var selectedOpenAIModel = "gpt-4o"
    @AppStorage("SelectedGrokModel") private var selectedGrokModel = "grok-4"
    @AppStorage("SelectedAnthropicModel") private var selectedAnthropicModel = "claude-sonnet-4-20250514"
    @AppStorage("SelectedOllamaModel") private var selectedOllamaModel = "llama3.2"
    @AppStorage("AutoSelectOpenAI") private var autoSelectOpenAI = false
    @AppStorage("AutoSelectGrok") private var autoSelectGrok = false
    @AppStorage("AutoSelectAnthropic") private var autoSelectAnthropic = false
    
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottomLeading) {
                VStack(spacing: 0) {
                    headerView.zIndex(2.0)
                    messagesScrollView.zIndex(1.0)
                    // Only show suggested prompts if:
                    // 1. Only default message exists (no user messages)
                    // 2. No text in input field
                    // 3. No image selected
                    let hasUserMessages = chatModel.current?.messages.contains { $0.isCurrentUser } ?? false
                    if chatModel.current?.messages.count == 1 && inputText.isEmpty && selectedImages.isEmpty && !hasUserMessages {
                        suggestedPromptsView.zIndex(1.0)
                    }
                    inputSection.zIndex(2.0)
                }
                
                // Status bar background fade for iOS only
                #if os(iOS)
                VStack {
                    LinearGradient(
                        gradient: Gradient(stops: [
                            .init(color: Color(.systemBackground), location: 0.0),
                            .init(color: Color(.systemBackground).opacity(0.8), location: 0.3),
                            .init(color: Color.clear, location: 1.0)
                        ]),
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: geometry.safeAreaInsets.top)
                    .ignoresSafeArea(.all, edges: .top)
                    
                    Spacer()
                }
                .zIndex(1.5)
                .allowsHitTesting(false)
                #endif
                
                if isDrawerOpen {
                    Color.black.opacity(0.3).zIndex(1.5)
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation {
                                isDrawerOpen = false
                            }
                        }
                    
                    drawerView(geometry: geometry).zIndex(3.0)
                }
            }
        }
        .onAppear {
            // ChatModel loads automatically in init, don't reload here
            setupInitialState()
            setupVoiceManager()
            if startInConversationMode && !voiceManager.conversationMode {
                voiceManager.startConversationMode()
            }
            
            // Initial model fetch
            Task {
                await refreshAllModels()
            }
            
            // Set up periodic refresh timer (every 60 seconds)
            modelRefreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
                Task {
                    await refreshAllModels()
                }
            }
        }
        .onDisappear {
            // Clean up timer
            modelRefreshTimer?.invalidate()
            modelRefreshTimer = nil
        }
        .onChange(of: useSelectedModel) { _, _ in
            // Update prompts when switching between local and cloud models
            updateSuggestedPrompts()
            // Update bot response to use correct model source
            bot.updateResponseFromCurrentModel()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                // Stop any ongoing repeat requests when app goes to background
                if isRepeating {
                    shouldStopRepeating = true
                    print("🛑 Stopping repeat requests due to app backgrounding")
                }
            }
        }
        .onChange(of: selectedCloudProvider) { _, _ in
            // Update prompts when switching cloud providers
            if useSelectedModel {
                updateSuggestedPrompts()
                // Update bot response to ensure it's using the correct provider
                bot.updateResponseFromCurrentModel()
            }
        }
        .onChange(of: chatModel.current) { _, newValue in
            if let current = newValue {
                selectedConversation = current
                scrollID = UUID()
                
                // Restore last used model for this conversation
                if let provider = current.lastUsedProvider {
                    selectedCloudProvider = provider
                    useSelectedModel = (provider != .local)
                    
                    if let model = current.lastUsedModel {
                        switch provider {
                        case .openai:
                            selectedOpenAIModel = model
                        case .grok:
                            selectedGrokModel = model
                        case .anthropic:
                            selectedAnthropicModel = model
                        case .ollama:
                            selectedOllamaModel = model
                        case .local:
                            selectedLocalModel = model
                        case .drawThings:
                            // Draw Things doesn't have model selection in the same way
                            break
                        }
                    }
                }
            }
        }
        .onChange(of: bot.response) { oldValue, newValue in
            // Only handle if the response actually changed
            if oldValue != newValue && !newValue.isEmpty {
                // Bot response changed
                handleBotResponse()
            } else if oldValue != newValue && newValue.isEmpty {
                print("🤖 Bot response cleared")
            }
        }
        .onChange(of: bot.working) { oldValue, newValue in
            print("🤖 Bot working state changed from \(oldValue) to \(newValue)")
            // Handle when bot starts or stops working
            if oldValue != newValue {
                if !newValue {
                    // Bot finished working - handle final response and reset state
                    print("🤖 Bot finished working, handling final response and resetting state")
                    handleBotResponse()
                    // Reset state when bot finishes - moved from handleBotResponse
                    resetStateAfterBotFinishes()
                } else {
                    // Bot started working
                    print("🤖 Bot started working")
                }
            }
        }
        .sheet(isPresented: $showingModelDownload) {
            ModelManagementView(selectedLocalModel: $selectedLocalModel)
                .onDisappear {
                    // Refresh downloaded models when sheet closes
                    downloadedModels = getDownloadedModels()
                }
        }
        .sheet(isPresented: $showingAPISettings) {
            APISettingsView()
        }
        .confirmationDialog("Repeat Prompt", isPresented: $showRepeatPromptDialog, titleVisibility: .visible) {
            Button("3 times") {
                repeatPrompt(count: 3)
            }
            Button("5 times") {
                repeatPrompt(count: 5)
            }
            Button("10 times") {
                repeatPrompt(count: 10)
            }
            Button("Cancel", role: .cancel) {
                repeatPromptMessage = nil
            }
        } message: {
            Text("How many times do you want to repeat this prompt?")
        }
        #if os(iOS)
        .sheet(isPresented: $showingImagePicker) {
            ImagePicker(selectedImages: $selectedImages, sourceType: $imageSourceType)
                .onDisappear {
                    imageSourceType = nil
                }
        }
        .sheet(isPresented: $showingQuickLook) {
            if let url = quickLookURL {
                QuickLookView(url: url, isPresented: $showingQuickLook)
            }
        }
        .sheet(isPresented: $showingDocumentPicker) {
            DocumentPicker(documentURLs: $attachedDocumentURLs, documentContents: $attachedDocumentContents)
        }
        .sheet(isPresented: $showingExportFolderPicker) {
            ExportFolderPicker(isPresented: $showingExportFolderPicker) { url in
                Task {
                    await exportGeneratedImages(to: url)
                }
            }
        }
        #endif
        #if os(macOS)
        .onChange(of: showingExportFolderPicker) { _, newValue in
            if newValue {
                selectExportFolderOnMacOS()
            }
        }
        .onChange(of: shareItemURL) { oldValue, newValue in
            if let url = newValue {
                // If switching between different files, clear helper
                if oldValue != nil {
                    imageGenerationHelper = nil
                }
                presentShareSheetMacOS(url: url)
            } else {
                // Share sheet dismissed, clear helper
                imageGenerationHelper = nil
            }
        }
        #else
        .sheet(item: $shareItemURL) { url in
            ShareSheet(activityItems: [url])
        }
        .onChange(of: shareItemURL) { _, newValue in
            if newValue == nil {
                // Share sheet dismissed, clear helper
                imageGenerationHelper = nil
            }
        }
        #endif
        .confirmationDialog("Choose Share Format", isPresented: $showingShareFormatDialog, titleVisibility: .visible) {
            Button("HTML File") {
                Task {
                    await shareConversation(asImage: false)
                }
            }
            Button("Image") {
                Task {
                    await shareConversation(asImage: true)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("HTML is better for copying text. Images are more compatible for sharing through various apps.")
        }
        .alert(selectedConversationTab == .regular ? "Delete All Conversations?" : "Delete All Private Conversations?", isPresented: $confirmDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Delete All", role: .destructive) {
                if selectedConversationTab == .regular {
                    for conversation in chatModel.conversations {
                        #if os(iOS)
                        cleanupConversationAttachments(conversation)
                        #endif
                        chatModel.remove(conversation)
                    }
                    chatModel.add(Conversation())
                } else {
                    for conversation in chatModel.privateConversations {
                        #if os(iOS)
                        cleanupConversationAttachments(conversation)
                        #endif
                        chatModel.remove(conversation)
                    }
                }
            }
        }
        .alert("Privacy Notice", isPresented: $showingPrivacyWarning) {
            Button("Cancel", role: .cancel) {}
            Button("I Understand", role: .destructive) {
                switch pendingCloudProvider {
                case .openai:
                    if pendingCloudModel == "auto" {
                        autoSelectOpenAI = true
                    } else {
                        autoSelectOpenAI = false
                        selectedOpenAIModel = pendingCloudModel
                    }
                case .grok:
                    if pendingCloudModel == "auto" {
                        autoSelectGrok = true
                    } else {
                        autoSelectGrok = false
                        selectedGrokModel = pendingCloudModel
                    }
                case .anthropic:
                    if pendingCloudModel == "auto" {
                        autoSelectAnthropic = true
                    } else {
                        autoSelectAnthropic = false
                        selectedAnthropicModel = pendingCloudModel
                    }
                case .ollama:
                    selectedOllamaModel = pendingCloudModel
                case .local:
                    break
                case .drawThings:
                    // Draw Things doesn't have model selection in the same way
                    break
                }
                selectedCloudProvider = pendingCloudProvider
                useSelectedModel = true
            }
        } message: {
            Text("By using cloud models, your messages will be sent to \(pendingCloudProvider.rawValue)'s servers and are subject to their Terms of Service and Privacy Policy. Your data may be used for model training unless you've opted out through the provider's settings.")
        }
        .alert("Privacy Notice", isPresented: $showCloudRequestPrivacyWarning) {
            Button("Cancel", role: .cancel) {
                pendingUserMessage = ""
                pendingIsImageRequest = false
            }
            Button("I Understand", role: .destructive) {
                // If switching from local model for image generation, update the selection
                if pendingIsImageRequest && !useSelectedModel {
                    useSelectedModel = true
                    selectedCloudProvider = .openai
                    // Keep the selected OpenAI model as is
                }
                executeQuery()
            }
        } message: {
            let providerToShow = !useSelectedModel && pendingIsImageRequest ? pendingCloudProvider : selectedCloudProvider
            return Text(pendingIsImageRequest ? 
                "Your image generation request will be sent to \(providerToShow.rawValue)'s servers and is subject to their Terms of Service and Privacy Policy. Generated images and prompts may be used for model training unless you've opted out through the provider's settings." :
                "Your request will be sent to \(providerToShow.rawValue)'s servers and is subject to their Terms of Service and Privacy Policy. Your data may be used for model training unless you've opted out through the provider's settings.")
        }
    }
    
    // MARK: - Header View
    private var headerView: some View {
        GeometryReader { geometry in
            HStack {
                // Left section with drawer button
                HStack {
                    Button(action: {
                        withAnimation {
                            isDrawerOpen.toggle()
                        }
                    }) {
                        Image(systemName: isDrawerOpen ? "xmark": "list.bullet")
                            .font(.system(size: 20))
                            .foregroundColor(.primary)
                            .frame(width: 40, height: 40)
                            .background(Color.secondary.opacity(0.2))
                            .clipShape(Circle())
                    }
                    .glassEffect(.regular, in: .circle)
                    .buttonStyle(PlainButtonStyle())
                    
                    Spacer()
                }
                .frame(width: geometry.size.width / 2 - 40)
                
                // Center section with logo and lock indicator
                HStack(spacing: 8) {
                    Button(action: {
                        withAnimation {
                            isDrawerOpen = false
                            chatModel.add(Conversation())
                            self.inputText = "Who are you?"
                            queryLLM()
                        }
                    }) {
                        Image("Ari-logo")
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 40, height: 40)
                            .cornerRadius(40)
                    }
                    .glassEffect(.regular, in: .circle)
                    .buttonStyle(PlainButtonStyle())
                }
                
                // Right section - new conversation and settings
                HStack {
                    Spacer()
                    
                    HStack(spacing: 10) {
                        Menu {
                            Button(action: {
                                withAnimation {
                                    isDrawerOpen = false
                                    stop()
                                    chatModel.add(Conversation())
                                    bot.history = chatModel.current?.history ?? []
                                    updateSuggestedPrompts()
                                }
                            }) {
                                Label("New Conversation", systemImage: "message")
                            }

                            Button(action: {
                                Task {
                                    // Request authentication before creating private conversation
                                    let authenticated = await BiometricAuthManager.shared.authenticate(
                                        reason: "Create a private conversation"
                                    )
                                    if authenticated {
                                        await MainActor.run {
                                            withAnimation {
                                                isDrawerOpen = false
                                                stop()
                                                chatModel.addPrivateConversation()
                                                bot.history = chatModel.current?.history ?? []
                                                updateSuggestedPrompts()
                                            }
                                        }
                                    }
                                }
                            }) {
                                Label("New Private Conversation", systemImage: "lock.fill")
                            }
                        } label: {
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 18))
                                .foregroundColor(.primary)
                                .frame(width: 36, height: 36)
                                .background(Color.secondary.opacity(0.2))
                                .clipShape(Circle())
                        }
                        .glassEffect(.regular, in: .circle)
                        .buttonStyle(PlainButtonStyle())

                        mainMenu
                    }
                }
                .frame(width: geometry.size.width / 2 - 40)
            }
            .padding(.horizontal, 10)
        }
        .frame(height: 60)
        .padding(.top, 8)
    }
    
    // Define the custom MenuStyle
    struct CustomMenuStyle: MenuStyle {
        func makeBody(configuration: Configuration) -> some View {
            Menu(configuration) // Wrap the default Menu configuration
                .labelStyle(CustomLabelStyle()) // Apply a custom LabelStyle
                //.frame(maxWidth: .infinity) // Ensure the Menu is centered in its parent
        }
    }

    // Define a custom LabelStyle for the Menu's label
    struct CustomLabelStyle: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.icon // Only use the icon (SF Symbol) from the label
                .font(.system(size: 18, weight: .bold)) // Set icon size and weight
                .frame(width: 36, height: 36, alignment: .center) // Ensure centering
                .foregroundColor(.primary) // Optional: Customize color
                //.padding(8) // Optional: Add padding for tap area
                .background(Color.secondary.opacity(0.2)) // Optional: Visualize bounds
                .clipShape(Circle())
        }
    }
    
    // MARK: - Main Menu
    private var mainMenu: some View {
        Menu {
            
            Button(action: {
                withAnimation {
                    self.TTS.toggle()
                }
            }) {
                Label(TTS ? "Disable Text-to-Speech" : "Enable Text-to-Speech",
                      systemImage: TTS ? "speaker.wave.3.fill" : "speaker.slash.fill")
            }
            
            
            Button(action: {
                withAnimation {
                    self.autoScroll.toggle()
                }
            }) {
                Label(autoScroll ? "Disable Auto-Scroll" : "Enable Auto-Scroll",
                      systemImage: autoScroll ? "arrow.down.circle.fill" : "arrow.down.circle")
            }
            
            Divider()
            
            modelSelectionMenu
            
            Divider()
            
            Button(action: { showingModelDownload = true }) {
                Label("Manage Local Models", systemImage: "arrow.down.circle")
            }
            
            Button(action: { showingAPISettings = true }) {
                Label("API Settings", systemImage: "key.fill")
            }
            
            // Show image generation for OpenAI and Grok
            if useSelectedModel && 
               ((selectedCloudProvider == .openai && !(UserDefaults.standard.string(forKey: "OpenAI_API_Key") ?? "").isEmpty) ||
                (selectedCloudProvider == .grok && !(UserDefaults.standard.string(forKey: "Grok_API_Key") ?? "").isEmpty)) {
                Button(action: {
                    // Pre-fill prompt field with image generation text
                    if !inputText.lowercased().contains("image") && !inputText.lowercased().contains("picture") {
                        inputText = "Generate an image of "
                    }
                    // Focus on the input field
                    inputFocused = true
                }) {
                    Label("Generate Image", systemImage: "photo.artframe")
                }
            }
            
            Divider()
            
            Toggle(isOn: $startInConversationMode) {
                Label("Start in Conversation Mode", systemImage: "mic.circle")
            }
            
            Divider()
            
            // Only show photo options for models that support vision
            if modelSupportsVision() {
                #if os(iOS)
                // Only show Take Photo if camera is available
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button(action: {
                        imageSourceType = .camera
                        showingImagePicker = true
                    }) {
                        Label("Take Photo", systemImage: "camera.fill")
                    }
                }
                #else
                // macOS camera capture
                Button(action: {
                    capturePhotoOnMacOS()
                }) {
                    Label("Take Photo", systemImage: "camera.fill")
                }
                #endif
                
                Button(action: {
                    #if os(iOS)
                    imageSourceType = .photoLibrary
                    showingImagePicker = true
                    #else
                    selectImageOnMacOS()
                    #endif
                }) {
                    Label("Choose Photo", systemImage: "photo.fill")
                }
                
                Divider()
            }
            
            Button(action: {
                #if os(iOS)
                showingDocumentPicker = true
                #else
                selectDocumentOnMacOS()
                #endif
            }) {
                Label("Attach Document", systemImage: "doc.text.fill")
            }

            // Check if conversation has messages to share
            if let messages = chatModel.current?.messages, messages.count > 1 {
                Divider()

                Button(action: {
                    showingShareFormatDialog = true
                }) {
                    Label("Share Conversation", systemImage: "square.and.arrow.up")
                }

                // Check if there are any generated images in the current conversation
                if messages.contains(where: { $0.imageFilename != nil }) {
                    Button(action: {
                        showingExportFolderPicker = true
                    }) {
                        Label("Export Generated Images", systemImage: "square.and.arrow.up.on.square")
                    }
                }
            }
        } label: {
            Image(systemName: "gearshape.fill")
                //.foregroundColor(.primary).imageScale(.large)
                //.frame(width: 36, height: 36, alignment: .center)
        }
        //.menuStyle(CustomMenuStyle())
        .buttonStyle(PlainButtonStyle())
       .font(.system(size: 18))
        .frame(width: 36, height: 36)
        .glassEffect(.regular, in: .circle)
        .background(Color.secondary.opacity(0.2))
        .clipShape(.circle)
        .menuIndicator(.hidden)
        .menuOrder(.fixed)
        .simultaneousGesture(
            TapGesture()
                .onEnded { _ in
                    // Refresh models when menu is about to open
                    // Check if it's been more than 30 seconds since last refresh and not already refreshing
                    let timeSinceLastRefresh = Date().timeIntervalSince(lastModelRefreshTime)
                    if timeSinceLastRefresh > 30 && !isRefreshingModels {
                        Task { @MainActor in
                            await refreshAllModels()
                        }
                        lastModelRefreshTime = Date()
                    }
                }
        )
    }
    
    // MARK: - Model Selection Menu
    private var modelSelectionMenu: some View {
        Menu("Select Model") {
            // Local Models
            Section("Local Models") {
                // Bundled model (always available, cannot be deleted)
                Button(action: {
                    selectedLocalModel = "gemma-3-4b-it-Q4_K_M.gguf"
                    UserDefaults.standard.set("gemma-3-4b-it-Q4_K_M.gguf", forKey: "SelectedLocalModel")
                    useSelectedModel = false
                    selectedCloudProvider = .local
                }) {
                    HStack {
                        Text("Gemma 3 4B (Bundled)")
                        if !useSelectedModel && selectedLocalModel == "gemma-3-4b-it-Q4_K_M.gguf" {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                
                // Downloaded models
                ForEach(downloadedModels, id: \.self) { model in
                    Button(action: {
                        selectedLocalModel = model
                        UserDefaults.standard.set(model, forKey: "SelectedLocalModel")
                        useSelectedModel = false
                        selectedCloudProvider = .local
                    }) {
                        HStack {
                            Text(model.replacingOccurrences(of: ".gguf", with: ""))
                            if !useSelectedModel && selectedLocalModel == model {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
            
            // OpenAI Models - only show if API key is configured
            if let apiKey = UserDefaults.standard.string(forKey: "OpenAI_API_Key"), !apiKey.isEmpty {
                Section("OpenAI Models") {
                    // Auto-select option
                    Button(action: {
                        if !useSelectedModel {
                            pendingCloudProvider = .openai
                            pendingCloudModel = "auto"
                            showingPrivacyWarning = true
                        } else {
                            autoSelectOpenAI = true
                            selectedCloudProvider = .openai
                            useSelectedModel = true
                        }
                    }) {
                        HStack {
                            Text("Auto-select (Optimal)")
                            if useSelectedModel && selectedCloudProvider == .openai && autoSelectOpenAI {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    
                    ForEach(ModelSelectionHelper.openAIModels, id: \.self) { model in
                        Button(action: {
                            if !useSelectedModel {
                                // Show privacy warning when switching from local to cloud
                                pendingCloudProvider = .openai
                                pendingCloudModel = model
                                showingPrivacyWarning = true
                            } else {
                                autoSelectOpenAI = false
                                selectedOpenAIModel = model
                                selectedCloudProvider = .openai
                                useSelectedModel = true
                            }
                        }) {
                            HStack {
                                Text(ModelSelectionHelper.getDisplayName(for: model, provider: .openai))
                                if useSelectedModel && selectedCloudProvider == .openai && !autoSelectOpenAI && selectedOpenAIModel == model {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }
            
            // Grok Models - only show if API key is configured
            if let apiKey = UserDefaults.standard.string(forKey: "Grok_API_Key"), !apiKey.isEmpty {
                Section("Grok Models") {
                    // Auto-select option
                    Button(action: {
                        autoSelectGrok = true
                        selectedCloudProvider = .grok
                        useSelectedModel = true
                    }) {
                        HStack {
                            Text("Auto-select (Optimal)")
                            if useSelectedModel && selectedCloudProvider == .grok && autoSelectGrok {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    
                    ForEach(ModelSelectionHelper.grokModels, id: \.self) { model in
                        Button(action: {
                            autoSelectGrok = false
                            selectedGrokModel = model
                            selectedCloudProvider = .grok
                            useSelectedModel = true
                        }) {
                            HStack {
                                Text(ModelSelectionHelper.getDisplayName(for: model, provider: .grok))
                                if useSelectedModel && selectedCloudProvider == .grok && !autoSelectGrok && selectedGrokModel == model {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }
            
            // Anthropic Models - only show if API key is configured
            if let apiKey = UserDefaults.standard.string(forKey: "Anthropic_API_Key"), !apiKey.isEmpty {
                Section("Anthropic Models") {
                    // Auto-select option
                    Button(action: {
                        autoSelectAnthropic = true
                        selectedCloudProvider = .anthropic
                        useSelectedModel = true
                    }) {
                        HStack {
                            Text("Auto-select (Optimal)")
                            if useSelectedModel && selectedCloudProvider == .anthropic && autoSelectAnthropic {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    
                    ForEach(ModelSelectionHelper.anthropicModels, id: \.self) { model in
                        Button(action: {
                            autoSelectAnthropic = false
                            selectedAnthropicModel = model
                            selectedCloudProvider = .anthropic
                            useSelectedModel = true
                        }) {
                            HStack {
                                Text(ModelSelectionHelper.getDisplayName(for: model, provider: .anthropic))
                                if useSelectedModel && selectedCloudProvider == .anthropic && !autoSelectAnthropic && selectedAnthropicModel == model {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }
            
            // Ollama Models
            let ollamaURL = UserDefaults.standard.string(forKey: "Ollama_Base_URL") ?? ""
            if !ollamaURL.isEmpty && !availableOllamaModels.isEmpty {
                Section("Ollama Models (Self-hosted)") {
                    ForEach(availableOllamaModels, id: \.self) { model in
                        Button(action: {
                            selectedOllamaModel = model
                            selectedCloudProvider = .ollama
                            useSelectedModel = true
                        }) {
                            HStack {
                                Text(model)
                                Spacer()
                                if useSelectedModel && selectedCloudProvider == .ollama && selectedOllamaModel == model {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }
            
            // Draw Things Models (Image Generation)
            let drawThingsURL = UserDefaults.standard.string(forKey: "DrawThings_Server_URL") ?? ""
            if !drawThingsURL.isEmpty && !availableDrawThingsModels.isEmpty {
                Section("Draw Things Models (Image Gen)") {
                    ForEach(availableDrawThingsModels, id: \.self) { model in
                        Button(action: {
                            selectedDrawThingsModel = model
                            UserDefaults.standard.set(model, forKey: "SelectedDrawThingsModel")
                            selectedCloudProvider = .drawThings
                            useSelectedModel = true
                        }) {
                            HStack {
                                Text(model)
                                Spacer()
                                if useSelectedModel && selectedCloudProvider == .drawThings && selectedDrawThingsModel == model {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }
        }
        .simultaneousGesture(
            TapGesture()
                .onEnded { _ in
                    // Refresh models when Select Model menu is about to open
                    let timeSinceLastRefresh = Date().timeIntervalSince(lastModelRefreshTime)
                    if timeSinceLastRefresh > 30 {
                        Task {
                            await refreshAllModels()
                        }
                        lastModelRefreshTime = Date()
                    }
                }
        )
    }
    
    // MARK: - Messages Scroll View
    private var messagesScrollView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack {
                    let messages = chatModel.current?.messages ?? []
                    
                    ForEach(messages) { message in
                        MessageView(
                            currentMessage: message,
                            isPrivate: chatModel.current?.isPrivate ?? false,
                            onRetry: message.isCurrentUser ? {
                                // Retry with attachments restored
                                retryMessage(message)
                            } : nil
                        )
                        .id(message)
                            .contextMenu {
                                if message.isCurrentUser {
                                    Button(action: {
                                        // Retry with attachments restored
                                        retryMessage(message)
                                    }) {
                                        Label("Retry This Query", systemImage: "arrow.clockwise")
                                    }

                                    Button(action: {
                                        // Show repeat prompt dialog
                                        repeatPromptMessage = message
                                        showRepeatPromptDialog = true
                                    }) {
                                        Label("Repeat Prompt...", systemImage: "repeat")
                                    }

                                    Button(action: {
                                        // Copy message content to clipboard
                                        #if os(iOS)
                                        UIPasteboard.general.string = message.content
                                        #else
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(message.content, forType: .string)
                                        #endif
                                    }) {
                                        Label("Copy Message", systemImage: "doc.on.doc")
                                    }
                                } else {
                                    // Bot message context menu
                                    Button(action: {
                                        // Copy message content to clipboard
                                        #if os(iOS)
                                        UIPasteboard.general.string = message.content
                                        #else
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(message.content, forType: .string)
                                        #endif
                                    }) {
                                        Label("Copy Message", systemImage: "doc.on.doc")
                                    }

                                    // Show model info and switch option if available
                                    if let provider = message.generatedByProvider, let model = message.generatedByModel {
                                        Divider()

                                        Button(action: {
                                            switchToModel(provider: provider, model: model)
                                        }) {
                                            Label("Switch to \(getModelDisplayName(provider: provider, model: model))", systemImage: "arrow.triangle.2.circlepath")
                                        }

                                        Text("Generated by: \(getModelDisplayName(provider: provider, model: model))")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                }

                                Divider()

                                Button(role: .destructive, action: {
                                    deleteMessage(message)
                                }) {
                                    Label("Delete Message", systemImage: "trash")
                                }
                            }
                    }
                    
                    Color.clear
                        .frame(height: 1)
                        .id("bottom")
                }
                .onAppear {
                    scrollToBottom(with: proxy)
                }
                .onChange(of: bot.response) { _, _ in
                    scrollToBottom(with: proxy)
                }
                .onChange(of: scrollID) { _, _ in
                    scrollToBottom(with: proxy)
                }
                .onChange(of: chatModel.current?.messages.count) { oldValue, newValue in
                    // Force scroll when message count changes
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        scrollToBottom(with: proxy)
                    }
                }
            }.scrollClipDisabled(true)
                .ignoresSafeArea(edges: [.top, .bottom])
        }
        .id(chatModel.current?.id) // Force recreation when conversation changes
    }
    
    // MARK: - Suggested Prompts View
    private var suggestedPromptsView: some View {
        GeometryReader { geometry in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(presentedPrompts, id: \.id) { prompt in
                        Button(action: {
                            inputText = "\(prompt.header) \(prompt.body)"
                            queryLLM()
                        }) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(prompt.header)
                                    .bold()
                                    .font(.headline)
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Text(prompt.body.count > 50 ? String(prompt.body.prefix(50)) + "..." : prompt.body)
                                    .font(.subheadline)
                                    .foregroundColor(.primary)
                                    .lineLimit(2)
                                    .truncationMode(.tail)
                            }
                            .padding(10)
                            .frame(width: min(geometry.size.width - 100, 280))
                        }
                        .background(Color.secondary.opacity(0.2))
                        .cornerRadius(15)
                        .buttonStyle(PlainButtonStyle())
                    }
                }
                .padding(.horizontal, 10)
            }
        }
        .frame(height: 80)
    }
    
    // MARK: - Input Section
    private var inputSection: some View {
        VStack(spacing: 0) {
            // Model indicator
            HStack {
                Image(systemName: getCurrentModelIcon())
                    .foregroundColor(getCurrentModelColor())
                    .font(.system(size: 12))
                    .padding(.vertical, 10)
                    .padding(.horizontal, 5)
                    .glassEffect(.regular, in: .circle)
                Text(getCurrentModelName())
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .padding(.vertical, 5)
                    .padding(.horizontal, 8)
                    .glassEffect(.regular, in: .rect(cornerRadius: 20))

                // Show lock icon for private conversations
                if chatModel.current?.isPrivate == true {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 12))
                        .foregroundColor(.blue)
                        .padding(.vertical, 10)
                        .padding(.horizontal, 5)
                        .glassEffect(.regular, in: .circle)
                        #if os(macOS)
                        .help("Private Conversation - End-to-end encrypted")
                        #endif
                }

                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 2)
            
            #if os(iOS)
            if !selectedImages.isEmpty {
                selectedImagesView(selectedImages)
                    .onAppear {
                        print("DEBUG: Displaying \(selectedImages.count) selected images in UI")
                    }
            }
            
            if !attachedDocumentContents.isEmpty {
                attachedDocumentsView
            }
            #elseif os(macOS)
            if !selectedImages.isEmpty {
                selectedImagesViewMacOS(selectedImages)
            }
            
            if !attachedDocumentContents.isEmpty {
                attachedDocumentsView
            }
            #endif
            
            HStack(spacing: 8) {
                TextField("Ask Ari anything...", text: $inputText, axis: .vertical)
                    .lineLimit(1...10)
                    .padding(10)
                    //.background(Color.secondary.opacity(0.2))
                    .glassEffect(.regular, in: .rect(cornerRadius: 20))
                    .cornerRadius(20)
                    .textFieldStyle(.plain)
                    .focused($inputFocused)
                    .onSubmit {
                        withAnimation {
                            isDrawerOpen = false
                            if loading {
                                stop()
                            } else {
                                queryLLM()
                            }
                        }
                    }
                
                // Microphone button
                #if os(iOS)
                Button(action: {
                    if voiceManager.conversationMode {
                        // Stop conversation mode
                        voiceManager.stopConversationMode()
                    } else {
                        // Start conversation mode
                        voiceManager.startConversationMode()
                    }
                }) {
                    Image(systemName: getMicrophoneIcon())
                        .font(.system(size: 24))
                        .foregroundColor(getMicrophoneColor())
                        .frame(width: 44, height: 44)
                        .background(getMicrophoneBackground())
                        .clipShape(Circle())
                        .animation(.easeInOut(duration: 0.2), value: voiceManager.isRecording)
                }
                .glassEffect(.regular, in: .circle)
                .buttonStyle(PlainButtonStyle())
                .animation(.easeInOut(duration: 0.2), value: voiceManager.isRecording)
                #else
                // macOS mic button - now supports conversation mode like iOS
                Button(action: {
                    if voiceManager.conversationMode {
                        // Stop conversation mode
                        voiceManager.stopConversationMode()
                    } else {
                        // Start conversation mode
                        voiceManager.startConversationMode()
                    }
                }) {
                    Image(systemName: getMicrophoneIcon())
                        .font(.system(size: 24))
                        .foregroundColor(getMicrophoneColor())
                        .frame(width: 44, height: 44)
                        .background(getMicrophoneBackground())
                        .clipShape(Circle())
                        .animation(.easeInOut(duration: 0.2), value: voiceManager.isRecording)
                }
                .glassEffect(.regular, in: .circle)
                .buttonStyle(PlainButtonStyle())
                .animation(.easeInOut(duration: 0.2), value: voiceManager.isRecording)
                #endif
                
                // Send/Stop button with paperplane icon
                Button(action: {
                    withAnimation {
                        isDrawerOpen = false
                        let isCurrentConversationProcessing = loading && responseTargetConversationID == chatModel.current?.id
                        if isCurrentConversationProcessing {
                            stop()
                        } else {
                            queryLLM()
                        }
                    }
                }) {
                    let isCurrentConversationProcessing = loading && responseTargetConversationID == chatModel.current?.id
                    Image(systemName: isCurrentConversationProcessing ? "stop.fill" : "paperplane.fill")
                        .font(.system(size: 20))
                        .foregroundColor(.white)
                        .padding(10)
                        .contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer), options: .nonRepeating))
                }
                .disabled(inputText.isEmpty && !(loading && responseTargetConversationID == chatModel.current?.id))
                .background(Color.accentColor)
                .cornerRadius(30)
                .glassEffect(.regular, in: .circle)
                .buttonStyle(PlainButtonStyle())
            }
            .padding(.horizontal, 15)
            .padding(.bottom, 15)
        }
    }
    
    #if os(iOS)
    private func selectedImageView(_ image: UIImage) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Warning if model doesn't support vision
            if useSelectedModel {
                let supportsVision = modelSupportsVision()
                if !supportsVision {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.yellow)
                        Text("Current model doesn't support images")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal)
                }
            } else {
                HStack {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(.blue)
                    Text("Gemma 3 vision models support 896x896 images")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal)
            }
            
            HStack {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 100)
                    .cornerRadius(10)
                
                Button(action: { selectedImages.removeAll() }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                
                Spacer()
            }
            .padding(.horizontal)
        }
        .padding(.bottom, 5)
    }

    private func selectedImagesView(_ images: [UIImage]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Warning if model doesn't support vision
            if useSelectedModel {
                let supportsVision = modelSupportsVision()
                if !supportsVision {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.yellow)
                        Text("Current model doesn't support images")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal)
                }
            } else {
                HStack {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(.blue)
                    Text("Gemma 3 vision models support 896x896 images")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal)
            }

            HStack {
                Text("\(images.count) image\(images.count == 1 ? "" : "s") selected")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Spacer()

                Button(action: { selectedImages.removeAll() }) {
                    Image(systemName: "trash")
                        .foregroundColor(.red)
                }
            }
            .padding(.horizontal)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(images.indices, id: \.self) { index in
                        ZStack(alignment: .topTrailing) {
                            Image(uiImage: images[index])
                                .resizable()
                                .scaledToFill()
                                .frame(width: 80, height: 80)
                                .cornerRadius(10)
                                .clipped()

                            Button(action: {
                                selectedImages.remove(at: index)
                            }) {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.white)
                                    .background(Color.black.opacity(0.6))
                                    .clipShape(Circle())
                            }
                            .padding(4)
                        }
                    }
                }
                .padding(.horizontal)
            }
        }
        .padding(.bottom, 5)
    }
    #endif

    #if os(macOS)
    private func selectedImageViewMacOS(_ image: NSImage) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Warning if model doesn't support vision
            if useSelectedModel {
                let supportsVision = modelSupportsVision()
                if !supportsVision {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.yellow)
                        Text("Current model doesn't support images")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal)
                }
            } else {
                HStack {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(.blue)
                    Text("Local vision models support images")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal)
            }
            
            HStack {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 100)
                    .cornerRadius(10)
                
                Button(action: { selectedImages.removeAll() }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                
                Spacer()
            }
            .padding(.horizontal)
        }
        .padding(.bottom, 5)
    }

    private func selectedImagesViewMacOS(_ images: [NSImage]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Warning if model doesn't support vision
            if useSelectedModel {
                let supportsVision = modelSupportsVision()
                if !supportsVision {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.yellow)
                        Text("Current model doesn't support images")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal)
                }
            } else {
                HStack {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(.blue)
                    Text("Local vision models support images")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal)
            }

            HStack {
                Text("\(images.count) image\(images.count == 1 ? "" : "s") selected")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Spacer()

                Button(action: { selectedImages.removeAll() }) {
                    Image(systemName: "trash")
                        .foregroundColor(.red)
                }
            }
            .padding(.horizontal)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(images.indices, id: \.self) { index in
                        ZStack(alignment: .topTrailing) {
                            Image(nsImage: images[index])
                                .resizable()
                                .scaledToFill()
                                .frame(width: 80, height: 80)
                                .cornerRadius(10)
                                .clipped()

                            Button(action: {
                                selectedImages.remove(at: index)
                            }) {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.white)
                                    .background(Color.black.opacity(0.6))
                                    .clipShape(Circle())
                            }
                            .padding(4)
                        }
                    }
                }
                .padding(.horizontal)
            }
        }
        .padding(.bottom, 5)
    }
    #endif

    private var attachedDocumentsView: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(attachedDocumentContents.enumerated()), id: \.offset) { index, document in
                        HStack(spacing: 6) {
                            Image(systemName: "doc.text.fill")
                                .foregroundColor(.blue)
                                .font(.system(size: 14))
                            
                            Text(document.name)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            
                            Button(action: {
                                attachedDocumentContents.remove(at: index)
                                if index < attachedDocumentURLs.count {
                                    attachedDocumentURLs.remove(at: index)
                                }
                            }) {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.secondary)
                                    .font(.system(size: 12))
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.secondary.opacity(0.1))
                        .cornerRadius(15)
                    }
                }
                .padding(.horizontal)
            }
            
            if attachedDocumentContents.count > 1 {
                Text("\(attachedDocumentContents.count) documents attached")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal)
            }
        }
        .padding(.bottom, 5)
    }
    
    // MARK: - Drawer View
    private func drawerView(geometry: GeometryProxy) -> some View {
        VStack(spacing: 0) {
            Text("Previous Chats")
                .font(.headline)
                .padding(10)
                .padding(.top, 5)

            // Tab Picker
            Picker("Conversation Type", selection: $selectedConversationTab) {
                Text("Conversations").tag(ConversationTab.regular)
                Text("Private").tag(ConversationTab.private_)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.bottom, 8)

            // Tab Content
            if selectedConversationTab == .regular {
                conversationListView(conversations: chatModel.conversations, isPrivate: false)
            } else {
                privateConversationListView()
            }

            // Delete All Button (tab-specific)
            Button(action: {
                confirmDelete = true
            }) {
                HStack {
                    Image(systemName: "trash")
                        .font(.system(size: 20))
                    Text(selectedConversationTab == .regular ? "Delete All Conversations" : "Delete All Private")
                }
                .padding(10)
                .foregroundColor(.white)
                .background(Color.red)
                .cornerRadius(30)
            }
            .glassEffect(.regular, in: .rect(cornerRadius: 30))
            .buttonStyle(PlainButtonStyle())
            .padding(.bottom, 10)
            .padding(.top, 5)
        }
        .frame(width: 250, height: geometry.size.height - 68)
        .glassEffect(in: UnevenRoundedRectangle(cornerRadii: .init(
            bottomTrailing: 30, topTrailing: 30
        )))
        .roundedCorners(30, corners: [.topRight, .bottomRight])
        .edgesIgnoringSafeArea(.all)
        .offset(x: isDrawerOpen ? 0 : -250)
        .animation(.easeInOut(duration: 0.3), value: isDrawerOpen)
        .transition(.move(edge: .leading))
    }

    // MARK: - Conversation List Views
    private func conversationListView(conversations: [Conversation], isPrivate: Bool) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                if conversations.isEmpty {
                    Text("No conversations yet")
                        .foregroundColor(.secondary)
                        .padding(.top, 20)
                } else {
                    ForEach(conversations, id: \.id) { conversation in
                        conversationRow(conversation: conversation)
                    }
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func privateConversationListView() -> some View {
        Group {
            if !chatModel.isPrivateSectionUnlocked {
                VStack {
                    Spacer()
                    Button(action: {
                        Task {
                            await unlockPrivateConversations()
                        }
                    }) {
                        HStack {
                            Image(systemName: BiometricAuthManager.shared.biometricType().iconName)
                                .font(.system(size: 16))
                            Text("Unlock with \(BiometricAuthManager.shared.biometricType().displayName)")
                                .font(.subheadline)
                        }
                        .padding(.vertical, 12)
                        .padding(.horizontal, 16)
                        .frame(maxWidth: .infinity)
                        .background(Color.accentColor.opacity(0.1))
                        .cornerRadius(8)
                        .padding(.horizontal, 12)
                    }
                    .buttonStyle(PlainButtonStyle())
                    Spacer()
                }
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        HStack {
                            Spacer()
                            Button(action: {
                                chatModel.lockPrivateSection()
                            }) {
                                HStack(spacing: 4) {
                                    Image(systemName: "lock.open.fill")
                                        .font(.caption)
                                    Text("Lock")
                                        .font(.caption)
                                }
                                .foregroundColor(.accentColor)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.accentColor.opacity(0.1))
                                .cornerRadius(8)
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                        .padding(.bottom, 4)

                        if chatModel.privateConversations.isEmpty {
                            Text("No private conversations yet")
                                .foregroundColor(.secondary)
                                .padding(.top, 20)
                        } else {
                            ForEach(chatModel.privateConversations, id: \.id) { conversation in
                                conversationRow(conversation: conversation)
                            }
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
    }

    private func conversationRow(conversation: Conversation) -> some View {
        Button(action: {
            withAnimation {
                chatModel.select(conversation)
                bot.history = chatModel.current?.history ?? []
                isDrawerOpen = false
            }
        }) {
            HStack {
                if chatModel.current?.id == conversation.id {
                    Image(systemName: "message.fill")
                        .foregroundColor(.accentColor)
                        .frame(width: 20)
                } else {
                    Color.clear.frame(width: 20)
                }
                if conversation.isPrivate {
                    Image(systemName: "lock.fill")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Text(getConversationTitle(conversation))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 10)
        }
        .buttonStyle(PlainButtonStyle())
        .background(Color.clear)
        .contextMenu {
            Button(action: {
                withAnimation {
                    #if os(iOS)
                    cleanupConversationAttachments(conversation)
                    #endif
                    chatModel.remove(conversation)
                }
            }) {
                HStack {
                    Image(systemName: "trash")
                    Text("Delete")
                }
            }
        }
    }

    private func unlockPrivateConversations() async {
        let success = await chatModel.unlockPrivateSection()
        if !success {
            print("Failed to authenticate for private conversations")
        }
    }

    // MARK: - Helper Methods
    private func getDownloadedModels() -> [String] {
        let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        do {
            let contents = try FileManager.default.contentsOfDirectory(at: documentsPath, includingPropertiesForKeys: nil)
            return contents
                .filter { $0.pathExtension == "gguf" }
                .map { $0.lastPathComponent }
                .filter { $0 != "gemma-3-4b-it-Q4_K_M.gguf" } // Exclude bundled model from downloaded list
        } catch {
            return []
        }
    }
    
    // Microphone button helper functions - shared by iOS and macOS
    private func getMicrophoneIcon() -> String {
        return "mic.fill"  // Always use same icon for consistent size
    }
    
    private func getMicrophoneColor() -> Color {
        if voiceManager.conversationMode {
            if voiceManager.isRecording {
                return .green  // Actively listening
            } else if loading || isTTSSpeaking {
                return .orange  // Paused for AI response or TTS
            } else {
                return .blue  // Ready in conversation mode
            }
        } else {
            return .primary  // Normal state
        }
    }
    
    private func getMicrophoneBackground() -> Color {
        if voiceManager.conversationMode {
            if voiceManager.isRecording {
                return Color.green.opacity(0.3)  // Green when actively listening
            } else if loading || isTTSSpeaking {
                return Color.orange.opacity(0.3)  // Orange when AI is responding or TTS is speaking
            } else {
                return Color.blue.opacity(0.3)  // Blue when ready in conversation mode
            }
        } else {
            return Color.gray.opacity(0.3)  // Gray when not in conversation mode
        }
    }
    
    private func scrollToBottom(with proxy: ScrollViewProxy) {
        guard autoScroll else { return }
        withAnimation {
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }
    
    private func setupInitialState() {
        selectedConversation = chatModel.current
        updateSuggestedPrompts()
    }
    
    private func updateSuggestedPrompts() {
        // Get prompts based on available APIs and model capabilities
        let hasVision = modelSupportsVision()
        // Check if conversation is new (only has default message or is empty)
        let isNewConversation = selectedConversation?.messages.isEmpty ?? true || 
                                (selectedConversation?.messages.count == 1 && 
                                 selectedConversation?.messages.first?.content == defaultMessage.content)
        
        let prompts = getAvailablePrompts(
            useCloudModel: useSelectedModel,
            cloudProvider: useSelectedModel ? selectedCloudProvider : nil,
            hasVisionSupport: hasVision,
            isNewConversation: isNewConversation
        )
        presentedPrompts = Array(prompts.prefix(4))
    }
    
    private func modelSupportsVision() -> Bool {
        switch selectedCloudProvider {
        case .openai:
            return ["gpt-5", "gpt-5-mini", "gpt-5-nano", "gpt-4.1", "gpt-image-1", "gpt-4o", "gpt-4o-mini", "gpt-4-turbo", "gpt-4-vision-preview"].contains(selectedOpenAIModel)
        case .grok:
            return ["grok-2-image", "grok-4", "grok-4-fast"].contains(selectedGrokModel)
        case .anthropic:
            return true // All Claude 3 and 4 models support vision
        case .ollama:
            return true // Ollama supports vision with multimodal models like llava, llava-phi3, bakllava, etc.
        case .local:
            return false // Vision support disabled for local models
        case .drawThings:
            return false // Draw Things is for image generation, not vision input
        }
    }
    
    private func setupVoiceManager() {
        speechManager.setVoiceManager(voiceManager)
        speechManager.onAllSpeechComplete = {
            self.isTTSSpeaking = false
        }
        
        voiceManager.onTranscriptionComplete = { transcribedText in
            guard !transcribedText.isEmpty else { return }

            // Store the transcribed text and process it immediately to avoid race conditions
            let finalText = transcribedText
            DispatchQueue.main.async {
                // Only process if we're not already loading a response
                guard !self.loading else {
                    return
                }

                // Set flag to prevent real-time transcription from overwriting
                self.isProcessingTranscription = true
                self.inputText = finalText


                // Immediately process to avoid being overwritten by real-time transcription
                self.queryLLM()

                // Reset flag after a brief delay to allow processing to begin
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.isProcessingTranscription = false
                }
            }
        }
        voiceManager.onConversationModeToggle = { isEnabled in
            DispatchQueue.main.async {
                if isEnabled {
                    // Conversation mode is now active
                } else {
                    // Conversation mode is now inactive
                    // Clear any pending transcription when exiting conversation mode
                    if !self.loading {
                        self.inputText = ""
                    }
                }
            }
        }
        voiceManager.onRealTimeTranscription = { transcribedText in
            DispatchQueue.main.async {
                // Only update during active listening, not when processing a completed transcription
                if !self.loading && self.voiceManager.isListening && self.voiceManager.conversationMode && !self.isProcessingTranscription {
                    self.inputText = transcribedText
                    // Real-time transcription updated
                }
            }
        }
    }
    
    private func getCurrentModelInfo() -> (provider: ModelProvider, model: String) {
        if useSelectedModel {
            switch selectedCloudProvider {
            case .openai:
                return (.openai, selectedOpenAIModel)
            case .grok:
                return (.grok, selectedGrokModel)
            case .anthropic:
                return (.anthropic, selectedAnthropicModel)
            case .ollama:
                return (.ollama, selectedOllamaModel)
            case .drawThings:
                return (.drawThings, selectedDrawThingsModel)
            case .local:
                return (.local, selectedLocalModel)
            }
        } else {
            return (.local, selectedLocalModel)
        }
    }

    private func handleBotResponse() {
        // SIMPLE RULE: Always find the last AI message and update it
        // If there's no AI message after the last user message, create one

        // Get current model info for tracking
        let (provider, model) = getCurrentModelInfo()

        // Check if we're still on the same conversation that the response was requested from
        var targetConversation: Conversation?
        let isCurrentConversation: Bool

        if let targetID = responseTargetConversationID {
            // Try to find the target conversation
            if let current = chatModel.current, current.id == targetID {
                // Still on the same conversation
                targetConversation = current
                isCurrentConversation = true
            } else {
                // User switched conversations - find the original conversation
                if let original = chatModel.conversations.first(where: { $0.id == targetID }) {
                    targetConversation = original
                    isCurrentConversation = false
                } else if let original = chatModel.privateConversations.first(where: { $0.id == targetID }) {
                    targetConversation = original
                    isCurrentConversation = false
                } else {
                    print("🤖 WARNING: Could not find target conversation, falling back to current")
                    targetConversation = chatModel.current
                    isCurrentConversation = true
                }
            }
        } else {
            // No target ID set, use current conversation
            targetConversation = chatModel.current
            isCurrentConversation = true
        }

        guard var conversation = targetConversation else {
            print("🤖 ERROR: No target conversation!")
            return
        }

        // Find the last AI message to update (for streaming responses)
        // Exclude the default "How can I help?" message
        // IMPORTANT: Only update if there are no user messages after the last AI message
        var lastAIMessageIndex: Int? = nil
        var hasUserMessageAfterLastAI = false

        for i in (0..<conversation.messages.count).reversed() {
            if !conversation.messages[i].isCurrentUser &&
               conversation.messages[i].content != defaultMessage.content {
                lastAIMessageIndex = i

                // Check if there are any user messages after this AI message
                for j in (i+1)..<conversation.messages.count {
                    if conversation.messages[j].isCurrentUser {
                        hasUserMessageAfterLastAI = true
                        break
                    }
                }
                break
            }
        }

        if let index = lastAIMessageIndex, !hasUserMessageAfterLastAI {
            // Update existing AI message (streaming) - only if no user messages came after it
            conversation.messages[index].content = bot.response
            conversation.messages[index].generatedByProvider = provider
            conversation.messages[index].generatedByModel = model

            // Force UI update for streaming message update
            DispatchQueue.main.async {
                // Save to the target conversation
                self.chatModel.update(conversation)

                // Only update current conversation UI if we're still viewing it
                if isCurrentConversation {
                    self.chatModel.current = conversation
                    self.chatModel.objectWillChange.send()
                }
            }
        } else {
            // No AI message found OR there are user messages after the last AI message, create a new one
            var newAIMessage = Message(content: bot.response, isCurrentUser: false)
            newAIMessage.generatedByProvider = provider
            newAIMessage.generatedByModel = model
            conversation.messages.append(newAIMessage)
        }

        // Force UI update for streaming
        DispatchQueue.main.async {
            // Save to the target conversation
            self.chatModel.update(conversation)

            // Only update current conversation UI if we're still viewing it
            if isCurrentConversation {
                self.chatModel.current = conversation
                self.chatModel.objectWillChange.send()
                self.scrollID = UUID()
            }
        }
    }

    private func resetStateAfterBotFinishes() {
        let responseContent = bot.response

        print("🤖 resetStateAfterBotFinishes called. Response length: \(responseContent.count)")

        // Ensure we have a complete response before finishing
        guard !responseContent.isEmpty else {
            print("🤖 Warning: Bot finished with empty response")
            loading = false
            return
        }

        // Handle final TTS or conversation mode resumption
        if TTS {
            let allWords = responseContent.split(separator: " ", omittingEmptySubsequences: true)
            let totalWords = allWords.count

            // Force speak any remaining words
            if spokenWordCount < totalWords {
                let remainingWords = allWords.dropFirst(spokenWordCount)
                let remainingText = remainingWords.joined(separator: " ")
                if !remainingText.isEmpty {
                    self.spokenText = remainingText
                    self.spokenWordCount += remainingWords.count
                    self.speak()
                }
            }

            // Set AI response complete AFTER queueing final TTS chunk
            speechManager.setAIResponseComplete(true)
        }

        // Store history (bot.history already updated for cloud models in Bot.swift)
        if !useSelectedModel {
            // Only update history for local models (cloud models update in Bot.swift)
            let userChat = Chat(role: .user, content: lastUserQuery)
            let assistantChat = Chat(role: .bot, content: responseContent)
            bot.history.append(userChat)
            bot.history.append(assistantChat)
        }
        // Always update conversation history
        chatModel.current?.history = bot.history

        // Final state reset on main thread
        DispatchQueue.main.async {
            // Update the conversation
            self.chatModel.update(self.chatModel.current)

            // Force UI refresh after AI response
            self.scrollID = UUID()

            // Reset loading state - this should be the ONLY place this happens when bot finishes
            self.loading = false

            // Clear response target conversation ID
            self.responseTargetConversationID = nil

            // Reset for next response
            self.spokenWordCount = 0

            // Reset TTS state
            self.isTTSSpeaking = false

            // Resume conversation mode if not using TTS
            if !self.TTS && self.voiceManager.conversationMode {
                self.voiceManager.resumeListeningInConversationMode()
            } else {
            }
        }
    }

    private func updateMessageAtIndex(_ row: Int) {
        guard let currentChat = self.chatModel.current,
              row < currentChat.messages.count else {
            print("🤖 Error: Invalid message index or no current chat")
            return
        }
        
        // Update the message content
        let responseContent = bot.response
        self.chatModel.current!.messages[row].content = responseContent

        
        // Force UI update for AI response - ensure it's on main thread
        DispatchQueue.main.async {
            self.chatModel.objectWillChange.send()
        }
        
        // Handle TTS in chunks for smoother experience
        if TTS && !responseContent.isEmpty {
            let allWords = responseContent.split(separator: " ", omittingEmptySubsequences: true)
            let totalWords = allWords.count
            
            if totalWords > spokenWordCount {
                let unspokenWords = allWords.dropFirst(spokenWordCount)
                let unspokenCount = unspokenWords.count
                
                // Speak if we have 15+ unspoken words OR if the response is complete with any remaining words
                if unspokenCount >= 15 || (!bot.working && unspokenCount > 0) {
                    var wordsToSpeakNow = min(unspokenCount, 20) // Default chunk size
                    
                    // If response is complete, speak everything remaining
                    if !bot.working {
                        wordsToSpeakNow = unspokenCount
                    }
                    
                    // Build the chunk to speak
                    let chunkWords = unspokenWords.prefix(wordsToSpeakNow)
                    let chunkToSpeak = chunkWords.joined(separator: " ")
                    
                    if !chunkToSpeak.isEmpty {
                        self.spokenText = chunkToSpeak
                        self.spokenWordCount += chunkWords.count
                        self.waitingForTTSToFinish = true
                        self.speak()
                    }
                }
            }
        }
        
        // Handle completion
        if !bot.working {
            print("🤖 Bot finished working. Final response length: \(responseContent.count)")
            
            // Ensure we have a complete response before finishing
            guard !responseContent.isEmpty else {
                print("🤖 Warning: Bot finished with empty response")
                loading = false
                return
            }
            
            // Handle final TTS or conversation mode resumption
            if TTS {
                let allWords = responseContent.split(separator: " ", omittingEmptySubsequences: true)
                let totalWords = allWords.count
                
                // Force speak any remaining words
                if spokenWordCount < totalWords {
                    let remainingWords = allWords.dropFirst(spokenWordCount)
                    let remainingText = remainingWords.joined(separator: " ")
                    if !remainingText.isEmpty {
                        self.spokenText = remainingText
                        self.spokenWordCount += remainingWords.count
                        self.speak()
                    }
                }
                
                // Set AI response complete AFTER queueing final TTS chunk
                speechManager.setAIResponseComplete(true)
            } else {
                // If not using TTS and in conversation mode, resume listening immediately
                if voiceManager.conversationMode {
                    voiceManager.resumeListeningInConversationMode()
                }
            }
            
            // Store history (bot.history already updated for cloud models in Bot.swift)
            if !useSelectedModel {
                // Only update history for local models (cloud models update in Bot.swift)
                let userChat = Chat(role: .user, content: lastUserQuery)
                let assistantChat = Chat(role: .bot, content: responseContent)
                bot.history.append(userChat)
                bot.history.append(assistantChat)
            }
            // Always update conversation history
            self.chatModel.current?.history = bot.history
            
            // Update conversation and UI on main thread
            DispatchQueue.main.async {
                // Update the conversation
                self.chatModel.update(self.chatModel.current)

                // Force UI refresh after AI response
                self.scrollID = UUID()

                // Reset loading state FIRST
                self.loading = false

                // Reset for next response
                self.spokenWordCount = 0

                // Ensure conversation mode resumes if not using TTS
                if !self.TTS && self.voiceManager.conversationMode {
                        self.voiceManager.resumeListeningInConversationMode()
                } else {
                    }
            }
        }
    }
    
    func stop() {
        print("🛑 Stop called - cleaning up state")
        bot.stop()
        loading = false
        speechManager.stopSpeaking()

        // Reset TTS state
        spokenWordCount = 0
        spokenText = ""
        isTTSSpeaking = false
        waitingForTTSToFinish = false

        // Resume conversation mode if needed
        if voiceManager.conversationMode && !bot.working {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.voiceManager.startListening()
            }
        }
    }
    
    func deleteMessage(_ message: Message) {
        guard var conversation = chatModel.current else { return }

        // Remove the message from the conversation
        conversation.messages.removeAll { $0.id == message.id }

        // Clean up any associated images or attachments
        #if os(iOS)
        cleanupMessageAttachments(message)
        #endif
        ImageEncryptionHelper.shared.cleanupMessageImages(message: message, isPrivate: conversation.isPrivate)

        // If this leaves the conversation empty, add the default message
        if conversation.messages.isEmpty {
            conversation.messages = [defaultMessage]
        }

        // Update the conversation
        chatModel.update(conversation)
    }

    private func cleanupMessageAttachments(_ message: Message) {
        // Clean up attached documents
        if let documentURLs = message.attachedDocumentURLs {
            for url in documentURLs {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private func getModelDisplayName(provider: ModelProvider, model: String) -> String {
        switch provider {
        case .openai:
            return "OpenAI \(model)"
        case .grok:
            return "Grok \(model)"
        case .anthropic:
            return "Claude \(model)"
        case .ollama:
            return "Ollama \(model)"
        case .drawThings:
            return "Draw Things \(model)"
        case .local:
            return "Local \(model)"
        }
    }

    private func switchToModel(provider: ModelProvider, model: String) {
        // First, enable cloud models if switching to a cloud provider
        if provider != .local {
            useSelectedModel = true
        } else {
            useSelectedModel = false
        }

        // Update the selected provider
        selectedCloudProvider = provider

        // Update the selected model for the provider
        switch provider {
        case .openai:
            selectedOpenAIModel = model
        case .grok:
            selectedGrokModel = model
        case .anthropic:
            selectedAnthropicModel = model
        case .ollama:
            selectedOllamaModel = model
        case .drawThings:
            selectedDrawThingsModel = model
        case .local:
            selectedLocalModel = model
        }

        // Show a brief notification that model was switched (optional)
        print("✅ Switched to \(getModelDisplayName(provider: provider, model: model))")
    }

    func retryMessage(_ message: Message) {
        // Set the prompt text
        inputText = message.content
        
        // Restore user images if present
        selectedImages.removeAll()
        #if os(iOS)
        if let userImageURLs = message.userImageURLs {
            for userImageURL in userImageURLs {
                if FileManager.default.fileExists(atPath: userImageURL.path),
                   let imageData = try? Data(contentsOf: userImageURL),
                   let image = UIImage(data: imageData) {
                    selectedImages.append(image)
                }
            }
        }
        #else
        if let userImageURLs = message.userImageURLs {
            for userImageURL in userImageURLs {
                if FileManager.default.fileExists(atPath: userImageURL.path),
                   let image = NSImage(contentsOf: userImageURL) {
                    selectedImages.append(image)
                }
            }
        }
        #endif
        
        // Restore attached documents if present
        if let documentURLs = message.attachedDocumentURLs {
            attachedDocumentURLs = []
            attachedDocumentContents = []
            
            for url in documentURLs {
                if FileManager.default.fileExists(atPath: url.path) {
                    attachedDocumentURLs.append(url)
                    if let content = try? String(contentsOf: url, encoding: .utf8) {
                        let name = url.lastPathComponent
                        attachedDocumentContents.append((name: name, content: content))
                    }
                }
            }
        }
        
        // Execute the query with restored attachments
        queryLLM()
    }

    func repeatPrompt(count: Int) {
        guard let message = repeatPromptMessage else { return }

        Task {
            isRepeating = true
            shouldStopRepeating = false

            for i in 1...count {
                // Check if we should stop (e.g., app went to background)
                if shouldStopRepeating {
                    print("🛑 Stopped repeating prompts at iteration \(i) of \(count)")
                    break
                }

                print("🔄 Repeating prompt \(i) of \(count)")

                // Retry the message
                await MainActor.run {
                    retryMessage(message)
                }

                // Wait for the response to complete
                while loading && !shouldStopRepeating {
                    try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 second
                }

                // Small delay between requests
                if i < count && !shouldStopRepeating {
                    try? await Task.sleep(nanoseconds: 500_000_000) // 0.5 second
                }
            }

            await MainActor.run {
                isRepeating = false
                repeatPromptMessage = nil
            }

            print("✅ Completed repeating prompt \(count) times")
        }
    }

    func queryLLM() {
        // Check if input is an image generation request
        let isImageRequest = isImageGenerationRequest(inputText)
        
        // If using local model but requesting image generation, warn about cloud API usage
        if !useSelectedModel && isImageRequest {
            // Image generation always requires cloud API
            pendingUserMessage = inputText
            pendingIsImageRequest = true
            
            // Choose provider based on available API keys (prefer Grok, then OpenAI)
            if let grokKey = UserDefaults.standard.string(forKey: "Grok_API_Key"), !grokKey.isEmpty {
                pendingCloudProvider = .grok
                pendingCloudModel = selectedGrokModel
            } else {
                pendingCloudProvider = .openai
                pendingCloudModel = selectedOpenAIModel
            }
            
            // Only show privacy warning if we haven't shown it since using a non-cloud model
            if hasUsedNonCloudModel && !hasShownPrivacyWarningThisSession {
                showCloudRequestPrivacyWarning = true
                hasShownPrivacyWarningThisSession = true
                return
            } else {
                // Switch to cloud model and execute directly
                useSelectedModel = true
                selectedCloudProvider = pendingCloudProvider
                executeQuery()
                return
            }
        }
        
        // Check if using cloud model and show privacy warning only on first use after local/self-hosted
        // Exclude Ollama and Draw Things as they are self-hosted like local models
        if useSelectedModel && selectedCloudProvider != .ollama && selectedCloudProvider != .drawThings {
            // Only show warning if we haven't shown it since using a non-cloud model
            if hasUsedNonCloudModel && !hasShownPrivacyWarningThisSession {
                pendingUserMessage = inputText
                pendingIsImageRequest = isImageRequest
                showCloudRequestPrivacyWarning = true
                hasShownPrivacyWarningThisSession = true
                return
            }
        } else {
            // User is using local, Ollama, or Draw Things model (all self-hosted), reset privacy warning flag
            hasUsedNonCloudModel = true
            hasShownPrivacyWarningThisSession = false
        }
        
        // Continue with execution
        executeQuery()
    }
    
    private func executeQuery() {
        Task {
            self.inputFocused = false
            
            let messageToProcess = pendingUserMessage.isEmpty ? inputText : pendingUserMessage
            
            
            // Guard against empty messages
            guard !messageToProcess.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                inputText = ""
                pendingUserMessage = ""
                return
            }
            
            // Only apply content filter for cloud APIs (not for local, Ollama, or Draw Things)
            if useSelectedModel && selectedCloudProvider != .ollama && selectedCloudProvider != .drawThings {
                if containsInappropriateContent(messageToProcess) {
                    let warningMessage = Message(content: "⚠️ Your request appears to contain content that may violate API terms of use.", isCurrentUser: false)
                    chatModel.current?.messages.append(warningMessage)
                    inputText = ""
                    pendingUserMessage = ""
                    return
                }
            }
            
            // Save user attachments to iCloud/Documents
            var _: String? = nil
            var documentSavedURLs: [URL]? = nil
            
            // Store images temporarily for bot.respond before clearing from UI
            #if os(iOS)
            let imagesToProcess: [UIImage] = selectedImages
            #else
            let imagesToProcess: [NSImage] = selectedImages
            #endif

            // Save selected images if present and clear them immediately from UI
            var userImageSavedURLs: [String] = []
            #if os(iOS)
            if !selectedImages.isEmpty {
                userImageSavedURLs = await saveUserImages(selectedImages)
                selectedImages.removeAll()  // Clear immediately after saving
            }
            #elseif os(macOS)
            if !selectedImages.isEmpty {
                userImageSavedURLs = await saveUserImagesMacOS(selectedImages)
                selectedImages.removeAll()  // Clear immediately after saving
            }
            #endif
            
            // Save attached documents if present
            if !attachedDocumentContents.isEmpty {
                documentSavedURLs = await saveAttachedDocuments(attachedDocumentContents)
            }
            
            var userMessage = Message(content: messageToProcess, isCurrentUser: true)
            if !userImageSavedURLs.isEmpty {
                userMessage.userImageFilenames = userImageSavedURLs  // Store multiple filenames
            }
            if let docURLs = documentSavedURLs {
                userMessage.attachedDocumentFilenames = docURLs.map { $0.lastPathComponent }
            }
            
            guard var currentConversation = chatModel.current else {
                print("💬 ERROR: No current conversation!")
                return
            }

            // Track which conversation this response belongs to
            responseTargetConversationID = currentConversation.id

            // Capture conversation reference to ensure consistency throughout operation

            currentConversation.messages.append(userMessage)

            // IMMEDIATELY save after adding user message using the same conversation reference
            chatModel.update(currentConversation)

            
            // Force UI update immediately
            await MainActor.run {
                // Force SwiftUI to detect the conversation change by reassigning current
                self.chatModel.current = currentConversation
                self.chatModel.objectWillChange.send()
                // Force scroll to show the user's message immediately
                self.scrollID = UUID()
            }
            let temporaryInput = messageToProcess
            lastUserQuery = temporaryInput
            inputText = ""
            pendingUserMessage = ""
            self.spokenText = ""
            self.spokenWordCount = 0
            self.loading = true
            
            // Save current model to conversation
            if useSelectedModel {
                currentConversation.lastUsedProvider = selectedCloudProvider
                switch selectedCloudProvider {
                case .openai:
                    currentConversation.lastUsedModel = selectedOpenAIModel
                case .grok:
                    currentConversation.lastUsedModel = selectedGrokModel
                case .anthropic:
                    currentConversation.lastUsedModel = selectedAnthropicModel
                case .ollama:
                    currentConversation.lastUsedModel = selectedOllamaModel
                case .local:
                    currentConversation.lastUsedModel = selectedLocalModel
                case .drawThings:
                    currentConversation.lastUsedModel = "draw-things"
                }
            } else {
                currentConversation.lastUsedProvider = .local
                currentConversation.lastUsedModel = selectedLocalModel
            }

            // Auto-generate title if it's still "New Chat" and this is the first real message
            if currentConversation.title == "New Chat" && currentConversation.messages.count == 2 {  // Default message + user message
                // Use first message as title (truncated to 50 chars)
                let firstMessage = temporaryInput
                let maxLength = 50
                if firstMessage.count > maxLength {
                    currentConversation.title = String(firstMessage.prefix(maxLength)) + "..."
                } else {
                    currentConversation.title = firstMessage
                }
            }

            // Update the conversation
            chatModel.update(currentConversation)

            speechManager.setAIResponseComplete(false)

            // Add AI response message when bot starts responding
            await MainActor.run {
                // Check if we need to add a new AI message
                // Only add if the last message is from the user (we don't want to create duplicate AI messages)
                if let lastMessage = currentConversation.messages.last, lastMessage.isCurrentUser {
                    let aiMessage = Message(content: "", isCurrentUser: false)
                    currentConversation.messages.append(aiMessage)
                    self.chatModel.objectWillChange.send()
                    self.scrollID = UUID()
                }
            }

            // IMPORTANT: Save the AI message to chatModel before proceeding
            // This ensures handleImageGeneration can find and update the AI message
            chatModel.update(currentConversation)

            // Check if this is an image request - preserve pendingIsImageRequest flag
            let isImageReq = pendingIsImageRequest || isImageGenerationRequest(temporaryInput)

            print("🤖 About to process query - useSelectedModel: \(useSelectedModel), provider: \(selectedCloudProvider.rawValue)")

            if isImageReq {
                await handleImageGeneration(temporaryInput)
            } else {
                await handleTextGeneration(temporaryInput, with: imagesToProcess)
            }
            
            pendingIsImageRequest = false
            
            // Note: loading = false is now handled in handleBotResponse when bot finishes
        }
    }
    
    func retryLastQuery() {
        guard !lastUserQuery.isEmpty else { return }
        inputText = lastUserQuery
        queryLLM()
    }
    
    private func handleImageGeneration(_ prompt: String) async {
        // Determine which provider to use for image generation
        var imageProvider: ModelProvider = .openai
        var apiKey: String? = nil
        
        // Check if current provider supports image generation
        if useSelectedModel {
            if selectedCloudProvider == .drawThings {
                // Use Draw Things if selected (no API key needed)
                imageProvider = .drawThings
                apiKey = "local" // Dummy key for Draw Things
            } else if selectedCloudProvider == .grok {
                // Use Grok if selected and API key exists
                if let grokKey = UserDefaults.standard.string(forKey: "Grok_API_Key"), !grokKey.isEmpty {
                    imageProvider = .grok
                    apiKey = grokKey
                }
            } else if selectedCloudProvider == .openai {
                // Use OpenAI if selected
                apiKey = UserDefaults.standard.string(forKey: "OpenAI_API_Key")
                imageProvider = .openai
            }
        }
        
        // If no suitable provider selected, try to find one with API key or local service
        if apiKey == nil || apiKey!.isEmpty {
            // Try Draw Things first (self-hosted, no API key needed)
            let drawThingsURL = UserDefaults.standard.string(forKey: "DrawThings_Server_URL") ?? ""
            if !drawThingsURL.isEmpty {
                imageProvider = .drawThings
                apiKey = "local" // Dummy key for Draw Things
                useSelectedModel = true
                selectedCloudProvider = .drawThings
            }
            // Try Grok next
            else if let grokKey = UserDefaults.standard.string(forKey: "Grok_API_Key"), !grokKey.isEmpty {
                imageProvider = .grok
                apiKey = grokKey
                useSelectedModel = true
                selectedCloudProvider = .grok
            }
            // Fall back to OpenAI
            else if let openAIKey = UserDefaults.standard.string(forKey: "OpenAI_API_Key"), !openAIKey.isEmpty {
                imageProvider = .openai
                apiKey = openAIKey
                useSelectedModel = true
                selectedCloudProvider = .openai
            }
        }
        
        // Check if we have a valid API key or local service
        guard let finalApiKey = apiKey, !finalApiKey.isEmpty else {
            await bot.selectedModelClient.setOutput(to: "Please configure Draw Things, OpenAI, or Grok for image generation")
            await MainActor.run {
                self.loading = false
            }
            return
        }
        
        // Update AI message with generation status
        if var currentConversation = chatModel.current,
           let lastMessage = currentConversation.messages.last,
           !lastMessage.isCurrentUser {
            let lastIndex = currentConversation.messages.count - 1
            currentConversation.messages[lastIndex].content = "Generating image with \(imageProvider.rawValue)..."

            await MainActor.run {
                chatModel.update(currentConversation)
                scrollID = UUID()
            }
        }

        await bot.selectedModelClient.setOutput(to: "Generating image with \(imageProvider.rawValue)...")
        if let imageURL = await bot.selectedModelClient.generateImage(
            from: prompt,
            apiKey: finalApiKey,
            provider: imageProvider
        ) {
            // Download and save image locally
            do {
                let (data, _) = try await URLSession.shared.data(from: imageURL)
                
                // Use iCloud documents if available, otherwise local documents
                if let iCloudURL = FileManager.default.url(forUbiquityContainerIdentifier: "iCloud.Ari")?.appendingPathComponent("Documents") {
                    // Ensure iCloud Documents directory exists
                    try FileManager.default.createDirectory(at: iCloudURL, withIntermediateDirectories: true)
                }
                
                // Save image with encryption if private conversation
                let isPrivate = chatModel.current?.isPrivate ?? false
                let filename = try ImageEncryptionHelper.shared.saveGeneratedImage(data: data, isPrivate: isPrivate)

                // Update the last AI message with the image
                // Capture conversation reference to ensure consistency
                if var currentConversation = chatModel.current,
                   let lastMessage = currentConversation.messages.last,
                   !lastMessage.isCurrentUser {

                    let lastIndex = currentConversation.messages.count - 1

                    // Update the message in the captured conversation
                    currentConversation.messages[lastIndex].imageFilename = filename
                    currentConversation.messages[lastIndex].remoteImageURL = imageURL
                    currentConversation.messages[lastIndex].content = "✨ Image generated and saved successfully!"

                    // Update on main thread to ensure UI updates and save
                    await MainActor.run {
                        // Update conversation in ChatModel using the captured reference
                        chatModel.update(currentConversation)

                        // Force UI refresh
                        scrollID = UUID()
                    }
                    await bot.selectedModelClient.setOutput(to: "✨ Image generated and saved successfully!")
                } else {
                    print("⚠️ Cannot update message: no current conversation or last message is user message")
                    print("⚠️ Image saved to: \(filename) but cannot be linked to conversation")
                    await bot.selectedModelClient.setOutput(to: "⚠️ Image generated but conversation state error")
                    // Note: Orphaned image file at: \(filename)
                    // Cleanup will happen when loading = false triggers at end of function
                }
            } catch {
                print("Failed to save image locally: \(error)")
                // Fall back to using remote URL
                // Capture conversation reference to ensure consistency
                if var currentConversation = chatModel.current,
                   let lastMessage = currentConversation.messages.last,
                   !lastMessage.isCurrentUser {

                    let lastIndex = currentConversation.messages.count - 1

                    // Update the message in the captured conversation with remote URL
                    currentConversation.messages[lastIndex].remoteImageURL = imageURL
                    currentConversation.messages[lastIndex].content = "✨ Image generated successfully!"

                    await MainActor.run {
                        chatModel.update(currentConversation)
                        scrollID = UUID()
                    }
                    await bot.selectedModelClient.setOutput(to: "✨ Image generated successfully!")
                } else {
                    print("⚠️ Cannot update message with remote URL: no current conversation or last message is user message")
                    await bot.selectedModelClient.setOutput(to: "⚠️ Image generated but conversation state error")
                    // Cleanup will happen when loading = false triggers at end of function
                }
            }
        }
        
        // Set loading to false and clean up
        await MainActor.run {
            self.loading = false
            
            // Resume conversation mode if needed
            if self.voiceManager.conversationMode {
                self.voiceManager.resumeListeningInConversationMode()
            }
        }
    }
    
    private func handleTextGeneration(_ prompt: String, with images: Any) async {
        var finalPrompt = prompt
        
        // Add document contents to the prompt if any are attached
        if !attachedDocumentContents.isEmpty {
            var documentContext = "\n\nAttached documents:\n"
            for document in attachedDocumentContents {
                documentContext += "\n--- File: \(document.name) ---\n"
                documentContext += document.content
                documentContext += "\n--- End of \(document.name) ---\n"
            }
            finalPrompt = prompt + documentContext
        }
        
        #if os(iOS)
        if let imageArray = images as? [UIImage] {
            await bot.respond(to: finalPrompt, with: imageArray, isUsingSpeech: voiceManager.conversationMode)
        } else {
            await bot.respond(to: finalPrompt, with: [], isUsingSpeech: voiceManager.conversationMode)
        }
        #else
        if let imageArray = images as? [NSImage] {
            await bot.respond(to: finalPrompt, with: imageArray)
        } else {
            await bot.respond(to: finalPrompt, with: [])
        }
        #endif
        
        // Clear attached documents after sending
        await MainActor.run {
            self.attachedDocumentContents = []
            self.attachedDocumentURLs = []
        }
        
        // Note: loading = false is handled in handleBotResponse when bot finishes
        // Don't set loading = false here as it might interfere with the response handling
    }
    
    func speak() {
        isTTSSpeaking = true
        speechManager.speak(spokenText)
        spokenText = ""
    }
    
    private func containsInappropriateContent(_ text: String) -> Bool {
        let lowercaseText = text.lowercased()
        let inappropriateKeywords = [
            "murder", "suicide", "terrorist",
            "cocaine", "heroin",
            "nsfw", "porn", "nude", "yiff"
        ]
        
        for keyword in inappropriateKeywords {
            if lowercaseText.contains(keyword) {
                let safeContexts = ["prevent", "avoid", "protect", "safety", "security", 
                                   "fiction", "story", "movie", "book", "game", "history"]
                let hasSafeContext = safeContexts.contains { lowercaseText.contains($0) }
                if !hasSafeContext {
                    return true
                }
            }
        }
        return false
    }
    
    private func isImageGenerationRequest(_ text: String) -> Bool {
        // Check if an image-only model is selected
        if useSelectedModel {
            switch selectedCloudProvider {
            case .drawThings:
                // Draw Things is always for image generation
                return true
            case .openai:
                // Check if dall-e-3 or gpt-image-1 is selected
                if ["dall-e-3", "gpt-image-1"].contains(selectedOpenAIModel) {
                    return true
                }
            case .grok:
                // Check if grok-2-image is selected
                if selectedGrokModel == "grok-2-image" {
                    return true
                }
            default:
                break
            }
        }
        
        // Otherwise, detect based on keywords
        let lowercaseText = text.lowercased()
        let imageKeywords = ["generate", "create", "draw", "make", "produce", "design"]
        let imageNouns = ["image", "picture", "photo", "artwork", "illustration", "drawing", "painting", "graphic"]
        
        let hasImageAction = imageKeywords.contains { lowercaseText.contains($0) }
        let hasImageNoun = imageNouns.contains { lowercaseText.contains($0) }
        
        return hasImageAction && hasImageNoun
    }
    
    private func fetchOllamaModels() async {
        let baseURL = UserDefaults.standard.string(forKey: "Ollama_Base_URL") ?? ""
        guard !baseURL.isEmpty else { return }
        
        let client = CloudModelClient()
        let models = await client.fetchOllamaModels(baseURL: baseURL)
        
        await MainActor.run {
            availableOllamaModels = models
            if !models.isEmpty && selectedOllamaModel.isEmpty {
                selectedOllamaModel = models[0]
            }
        }
    }
    
    private func fetchDrawThingsModels() async {
        let client = CloudModelClient()
        let models = await client.fetchDrawThingsModels()
        
        await MainActor.run {
            availableDrawThingsModels = models.values.sorted()
            if !models.isEmpty && selectedDrawThingsModel.isEmpty {
                selectedDrawThingsModel = models.values.sorted()[0]
                UserDefaults.standard.set(models.values.sorted()[0], forKey: "SelectedDrawThingsModel")
            }
        }
    }
    
    private func refreshAllModels() async {
        // Prevent concurrent refreshes
        guard !isRefreshingModels else { return }

        await MainActor.run {
            isRefreshingModels = true
        }

        defer {
            Task { @MainActor in
                isRefreshingModels = false
            }
        }

        // Refresh all model lists concurrently
        async let ollamaTask: () = fetchOllamaModels()
        async let drawThingsTask: () = fetchDrawThingsModels()

        // Also refresh downloaded models
        await MainActor.run {
            downloadedModels = getDownloadedModels()
        }

        // Wait for all tasks to complete
        await ollamaTask
        await drawThingsTask
    }
    
    private func getCurrentModelName() -> String {
        if useSelectedModel {
            switch selectedCloudProvider {
            case .openai:
                if autoSelectOpenAI {
                    let suggestedModel = ModelSelectionHelper.selectOptimalModel(for: inputText, provider: .openai)
                    return "OpenAI: Auto (\(ModelSelectionHelper.getDisplayName(for: suggestedModel, provider: .openai)))"
                }
                return "OpenAI: \(ModelSelectionHelper.getDisplayName(for: selectedOpenAIModel, provider: .openai))"
            case .grok:
                if autoSelectGrok {
                    let suggestedModel = ModelSelectionHelper.selectOptimalModel(for: inputText, provider: .grok)
                    return "Grok: Auto (\(ModelSelectionHelper.getDisplayName(for: suggestedModel, provider: .grok)))"
                }
                return "Grok: \(ModelSelectionHelper.getDisplayName(for: selectedGrokModel, provider: .grok))"
            case .anthropic:
                if autoSelectAnthropic {
                    let suggestedModel = ModelSelectionHelper.selectOptimalModel(for: inputText, provider: .anthropic)
                    return "Anthropic: Auto (\(ModelSelectionHelper.getDisplayName(for: suggestedModel, provider: .anthropic)))"
                }
                return "Anthropic: \(ModelSelectionHelper.getDisplayName(for: selectedAnthropicModel, provider: .anthropic))"
            case .ollama:
                return "Ollama: \(selectedOllamaModel)"
            case .local:
                return "Local: \(getLocalModelDisplayName(selectedLocalModel))"
            case .drawThings:
                return "Draw Things: \(selectedDrawThingsModel)"
            }
        } else {
            return "Local: \(getLocalModelDisplayName(selectedLocalModel))"
        }
    }
    
    private func getLocalModelDisplayName(_ modelFilename: String) -> String {
        // Special case for bundled model
        if modelFilename == "gemma-3-4b-it-Q4_K_M.gguf" {
            return "Gemma 3 4B (Bundled)"
        }
        // For other models, remove .gguf extension
        return modelFilename.replacingOccurrences(of: ".gguf", with: "")
    }
    
    private func getCurrentModelIcon() -> String {
        if useSelectedModel {
            switch selectedCloudProvider {
            case .openai:
                return "cloud"
            case .grok:
                return "bolt.fill"
            case .anthropic:
                return "brain.head.profile"
            case .ollama:
                return "server.rack"
            case .local:
                return "desktopcomputer"
            case .drawThings:
                return "paintbrush.fill"
            }
        } else {
            return "desktopcomputer"
        }
    }
    
    private func getCurrentModelColor() -> Color {
        if useSelectedModel {
            switch selectedCloudProvider {
            case .openai:
                return .green
            case .grok:
                return .purple
            case .anthropic:
                return .orange
            case .ollama:
                return .blue
            case .local:
                return .gray
            case .drawThings:
                return .pink
            }
        } else {
            return .gray
        }
    }
    
    private func getConversationTitle(_ conversation: Conversation) -> String {
        // If title is "New Chat", try to use first user message
        if conversation.title == "New Chat" {
            // Find first user message (skip default message at index 0)
            if let firstUserMessage = conversation.messages.first(where: { $0.isCurrentUser }) {
                let content = firstUserMessage.content
                let maxLength = 50
                if content.count > maxLength {
                    return String(content.prefix(maxLength)) + "..."
                } else {
                    return content
                }
            }
        }
        return conversation.title
    }
    
    #if os(iOS)
    // MARK: - Attachment Storage Functions
    
    private func saveUserImage(_ image: UIImage) async -> String? {
        let isPrivate = chatModel.current?.isPrivate ?? false
        do {
            return try await ImageEncryptionHelper.shared.saveUserImage(image, isPrivate: isPrivate)
        } catch {
            print("Failed to save user image: \(error)")
            return nil
        }
    }

    private func saveUserImages(_ images: [UIImage]) async -> [String] {
        let isPrivate = chatModel.current?.isPrivate ?? false
        do {
            return try await ImageEncryptionHelper.shared.saveUserImages(images, isPrivate: isPrivate)
        } catch {
            print("Failed to save user images: \(error)")
            return []
        }
    }


    private func cleanupConversationAttachments(_ conversation: Conversation) {
        // Clean up all attachments for a conversation
        for message in conversation.messages {
            // Clean up user images
            if let userImageURL = message.userImageURL {
                try? FileManager.default.removeItem(at: userImageURL)
            }
            
            // Clean up attached documents
            if let documentURLs = message.attachedDocumentURLs {
                for url in documentURLs {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            
            // Clean up AI-generated images
            if let imageURL = message.imageURL, !imageURL.absoluteString.contains("http") {
                try? FileManager.default.removeItem(at: imageURL)
            }
        }
    }
    #endif
    
    // MARK: - Cross-platform Helper Functions
    private func getDocumentsDirectory() -> URL {
        // Use iCloud Documents if available, otherwise local documents
        // Specify the correct container identifier
        if let iCloudURL = FileManager.default.url(forUbiquityContainerIdentifier: "iCloud.Ari")?.appendingPathComponent("Documents") {
            // Ensure iCloud Documents directory exists
            do {
                try FileManager.default.createDirectory(at: iCloudURL, withIntermediateDirectories: true, attributes: nil)
            } catch {
                print("Failed to create iCloud Documents directory: \(error)")
            }
            return iCloudURL
        } else {
            // Fall back to local documents
            print("iCloud container not available, using local documents")
            return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        }
    }
    
    private func saveAttachedDocuments(_ documents: [(name: String, content: String)]) async -> [URL]? {
        let isPrivate = chatModel.current?.isPrivate ?? false
        var savedFilenames: [String] = []
        let documentsURL = getDocumentsDirectory()

        do {
            for document in documents {
                // Use ImageEncryptionHelper for encryption support
                let filename = try ImageEncryptionHelper.shared.saveAttachedDocument(
                    name: document.name,
                    content: document.content,
                    isPrivate: isPrivate
                )
                savedFilenames.append(filename)
            }

            // Convert filenames to URLs for compatibility
            let subdirectory = isPrivate ? "PrivateAttachedDocuments" : "AttachedDocuments"
            let savedURLs = savedFilenames.map { filename in
                documentsURL.appendingPathComponent(subdirectory).appendingPathComponent(filename)
            }

            return savedURLs.isEmpty ? nil : savedURLs
        } catch {
            print("Failed to save attached documents: \(error)")
            return nil
        }
    }
    
    // MARK: - macOS File Selection
    #if os(macOS)
    private func saveUserImageMacOS(_ image: NSImage) async -> String? {
        let isPrivate = chatModel.current?.isPrivate ?? false
        do {
            return try await ImageEncryptionHelper.shared.saveUserImage(image, isPrivate: isPrivate)
        } catch {
            print("Failed to save user image: \(error)")
            return nil
        }
    }

    private func saveUserImagesMacOS(_ images: [NSImage]) async -> [String] {
        let isPrivate = chatModel.current?.isPrivate ?? false
        do {
            return try await ImageEncryptionHelper.shared.saveUserImages(images, isPrivate: isPrivate)
        } catch {
            print("Failed to save user images: \(error)")
            return []
        }
    }

    private func selectImageOnMacOS() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.title = "Choose Images (up to 30)"

        if panel.runModal() == .OK {
            var newImages: [NSImage] = []
            let urlsToProcess = Array(panel.urls.prefix(30)) // Limit to 30 images

            for url in urlsToProcess {
                if let image = NSImage(contentsOf: url) {
                    newImages.append(image)
                }
            }

            // Add to existing images, but keep total under 30
            let combinedImages = selectedImages + newImages
            selectedImages = Array(combinedImages.prefix(30))
        }
    }
    
    private func capturePhotoOnMacOS() {
        // Create camera capture window with proper lifecycle management
        let captureWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 580),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        captureWindow.title = "Take Photo"
        captureWindow.center()
        captureWindow.isReleasedWhenClosed = false // Prevent premature deallocation
        
        let captureView = CameraCaptureView { capturedImage in
            if self.selectedImages.count < 30 {
                self.selectedImages.append(capturedImage)
            }
            self.cameraWindowController?.close()
            self.cameraWindowController = nil
            self.cameraWindowDelegate = nil
        }
        
        captureWindow.contentView = NSHostingView(rootView: captureView)
        
        // Create window controller to properly manage window lifecycle
        let controller = NSWindowController(window: captureWindow)
        cameraWindowController = controller
        controller.showWindow(nil)
        
        // Add window delegate to handle close button
        let windowDelegate = WindowDelegate {
            self.cameraWindowController = nil
            self.cameraWindowDelegate = nil
        }
        cameraWindowDelegate = windowDelegate
        captureWindow.delegate = windowDelegate
    }
    
    private func selectDocumentOnMacOS() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.text, .plainText, .pdf, .data]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.title = "Choose Documents"

        if panel.runModal() == .OK {
            attachedDocumentURLs = panel.urls

            // Read document contents
            attachedDocumentContents = []
            for url in panel.urls {
                if let content = try? String(contentsOf: url, encoding: .utf8) {
                    let name = url.lastPathComponent
                    attachedDocumentContents.append((name: name, content: content))
                }
            }
        }
    }

    private func selectExportFolderOnMacOS() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.title = "Choose Export Folder"
        panel.prompt = "Export"

        if panel.runModal() == .OK, let url = panel.url {
            Task {
                await exportGeneratedImages(to: url)
            }
        }
        showingExportFolderPicker = false
    }
    #endif

    // MARK: - Export Functions

    private func exportGeneratedImages(to folderURL: URL) async {
        guard let currentConversation = chatModel.current else { return }
        let isPrivate = currentConversation.isPrivate

        // Get all messages with generated images
        let messagesWithImages = currentConversation.messages.filter { $0.imageFilename != nil }

        guard !messagesWithImages.isEmpty else { return }

        isExportingImages = true
        var exportedCount = 0
        var errors: [String] = []

        // Start accessing security-scoped resource
        let didStartAccessing = folderURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                folderURL.stopAccessingSecurityScopedResource()
            }
        }

        // Perform all file operations within the security scope
        for (index, message) in messagesWithImages.enumerated() {
            guard let imageURL = message.getImageURL(isPrivate: isPrivate) else {
                errors.append("Failed to get URL for image \(index + 1)")
                continue
            }

            do {
                var imageData: Data

                // Load and decrypt if private
                if isPrivate {
                    // Read encrypted file
                    let encryptedData = try Data(contentsOf: imageURL)
                    // Decrypt
                    imageData = try EncryptionManager.shared.decrypt(encryptedData)
                } else {
                    // Read directly for non-private conversations
                    imageData = try Data(contentsOf: imageURL)
                }

                // Generate unique filename
                let originalFilename = message.imageFilename ?? "image_\(index + 1).png"
                let exportURL = folderURL.appendingPathComponent("exported_\(exportedCount + 1)_\(originalFilename)")

                // Write data directly to URL (respects security-scoped access)
                try imageData.write(to: exportURL, options: [.atomic])
                exportedCount += 1
                print("Exported image \(exportedCount) to: \(exportURL.path)")

            } catch {
                errors.append("Failed to export image \(index + 1): \(error.localizedDescription)")
                print("Error exporting image: \(error)")
            }
        }

        isExportingImages = false

        // Show result alert
        await MainActor.run {
            let message: String
            if errors.isEmpty {
                message = "Successfully exported \(exportedCount) image(s)"
            } else {
                message = "Exported \(exportedCount) of \(messagesWithImages.count) images\n\nErrors:\n" + errors.joined(separator: "\n")
            }

            #if os(iOS)
            // Show alert for iOS
            let alert = UIAlertController(title: "Export Complete", message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
               let rootViewController = windowScene.windows.first?.rootViewController {
                rootViewController.present(alert, animated: true)
            }
            #else
            // Show alert for macOS
            let alert = NSAlert()
            alert.messageText = "Export Complete"
            alert.informativeText = message
            alert.alertStyle = .informational
            alert.addButton(withTitle: "OK")
            alert.runModal()
            #endif
        }
    }

    // MARK: - Share Conversation Functions

    private func shareConversation(asImage: Bool) async {
        guard let currentConversation = chatModel.current else { return }
        let isPrivate = currentConversation.isPrivate

        // Generate filename from first user message
        var fileName = "conversation"
        if let firstUserMessage = currentConversation.messages.first(where: { $0.isCurrentUser }) {
            // Truncate and sanitize the message content for filename
            let sanitized = firstUserMessage.content
                .prefix(50)
                .replacingOccurrences(of: "[^a-zA-Z0-9 ]", with: "", options: .regularExpression)
                .replacingOccurrences(of: " ", with: "_")
                .lowercased()
            if !sanitized.isEmpty {
                fileName = sanitized
            }
        }

        let tempDir = FileManager.default.temporaryDirectory

        if asImage {
            // Generate and share image
            fileName += ".png"
            let fileURL = tempDir.appendingPathComponent(fileName)

            if let image = await generateConversationImage(conversation: currentConversation, isPrivate: isPrivate) {
                do {
                    #if os(iOS)
                    if let pngData = image.pngData() {
                        try pngData.write(to: fileURL)
                        print("📷 Saved conversation image to: \(fileURL.path)")
                        await MainActor.run {
                            self.shareItemURL = fileURL
                        }
                    }
                    #else
                    if let tiffData = image.tiffRepresentation,
                       let bitmap = NSBitmapImageRep(data: tiffData),
                       let pngData = bitmap.representation(using: .png, properties: [:]) {
                        try pngData.write(to: fileURL)
                        print("📷 Saved conversation image to: \(fileURL.path)")
                        await MainActor.run {
                            self.shareItemURL = fileURL
                        }
                    }
                    #endif
                } catch {
                    print("Failed to save image file: \(error)")
                }
            }
        } else {
            // Generate and share HTML
            fileName += ".html"
            let fileURL = tempDir.appendingPathComponent(fileName)

            let html = await generateConversationHTML(conversation: currentConversation, isPrivate: isPrivate)

            do {
                try html.write(to: fileURL, atomically: true, encoding: .utf8)
                print("📄 Saved conversation HTML to: \(fileURL.path)")

                // Present share sheet by setting shareItemURL
                await MainActor.run {
                    self.shareItemURL = fileURL
                }
            } catch {
                print("Failed to save HTML file: \(error)")
            }
        }
    }

    private func generateConversationHTML(conversation: Conversation, isPrivate: Bool) async -> String {
        // Load template from bundle
        guard let templatePath = Bundle.main.path(forResource: "template", ofType: "html"),
              let template = try? String(contentsOfFile: templatePath, encoding: .utf8) else {
            print("ERROR: Could not load template.html from Resources folder")
            return "<html><body><h1>Error: Template not found</h1></body></html>"
        }
        
        // Generate conversation title
        let conversationTitle = conversation.title
        
        // Load Ari logo as data URI
        var ariLogoDataURI = ""
        #if os(iOS)
        if let logoImage = UIImage(named: "Ari-logo"),
           let pngData = logoImage.pngData() {
            ariLogoDataURI = "data:image/png;base64,\(pngData.base64EncodedString())"
        }
        #else
        if let logoImage = NSImage(named: "Ari-logo"),
           let tiffData = logoImage.tiffRepresentation,
           let bitmap = NSBitmapImageRep(data: tiffData),
           let pngData = bitmap.representation(using: .png, properties: [:]) {
            ariLogoDataURI = "data:image/png;base64,\(pngData.base64EncodedString())"
        }
        #endif
        
        // Generate messages HTML
        var messagesHTML = ""
        for message in conversation.messages {
            let isUser = message.isCurrentUser
            let bubbleClass = isUser ? "user-bubble" : "assistant-bubble"
            let messageAlignment = isUser ? "end": "start";

            // For user messages, escape HTML and convert newlines
            // For assistant messages, keep raw content for markdown processing
            let messageContent: String
            if isUser {
                messageContent = message.content
                    .replacingOccurrences(of: "&", with: "&amp;")
                    .replacingOccurrences(of: "<", with: "&lt;")
                    .replacingOccurrences(of: ">", with: "&gt;")
                    .replacingOccurrences(of: "\"", with: "&quot;")
                    .replacingOccurrences(of: "\n", with: "<br>")
            } else {
                // For assistant messages, escape only the bare minimum to prevent XSS
                // Markdown rendering will handle the rest
                messageContent = message.content
                    .replacingOccurrences(of: "&", with: "&amp;")
                    .replacingOccurrences(of: "<script", with: "&lt;script", options: .caseInsensitive)
            }

            messagesHTML += """
                <div class="message" style="justify-content: flex-\(messageAlignment);">
                    <div class="\(bubbleClass)">
                        <div class="message-content">\(messageContent)</div>
            """

            // Add model info badge for AI messages
            if !isUser, let provider = message.generatedByProvider, let model = message.generatedByModel {
                let modelDisplayName = getModelDisplayName(provider: provider, model: model)
                messagesHTML += """
                        <div style="font-size: 0.75em; color: #666; margin-top: 8px; padding-top: 8px; border-top: 1px solid #eee;">
                            Generated by: <strong>\(modelDisplayName)</strong>
                        </div>
                """
            }

            messagesHTML += """
            """
            
            // Add user images if present
            if isUser, let userImageURLs = message.getUserImageURLs(isPrivate: isPrivate), !userImageURLs.isEmpty {
                for imageURL in userImageURLs {
                    if let imageDataURI = await loadImageAsDataURI(url: imageURL, isPrivate: isPrivate) {
                        messagesHTML += "<img src=\"\(imageDataURI)\" class=\"message-image\">"
                    }
                }
            }
            
            // Add AI-generated image if present
            if let imageURL = message.getImageURL(isPrivate: isPrivate) {
                if let imageDataURI = await loadImageAsDataURI(url: imageURL, isPrivate: isPrivate) {
                    messagesHTML += "<img src=\"\(imageDataURI)\" class=\"message-image\">"
                }
            }
            
            messagesHTML += """
                    </div>
                </div>
            """
        }
        
        // Add custom CSS for responsive width and table scrolling
        let customCSS = """
        <style>
        /* Make conversation width fully responsive to window size */
        .container {
            width: 90vw !important;
        }

        /* Add horizontal scrolling for tables that overflow */
        table {
            display: block;
            overflow-x: auto;
            white-space: nowrap;
            max-width: 100%;
        }

        /* Ensure table cells don't break the layout */
        table td, table th {
            max-width: 300px;
            overflow: hidden;
            text-overflow: ellipsis;
        }

        /* Make message bubbles responsive */
        .user-bubble, .assistant-bubble {
            max-width: 75% !important;
        }

        /* On smaller screens, allow tables to scroll */
        @media (max-width: 768px) {
            .container {
                width: 95vw !important;
            }

            .user-bubble, .assistant-bubble {
                max-width: 85% !important;
            }

            table {
                font-size: 0.9em;
            }
        }
        </style>
        """

        // Replace placeholders in template and inject custom CSS before </head>
        let initialHTML = template
            .replacingOccurrences(of: "{{CONVERSATION_TITLE}}", with: conversationTitle)
            .replacingOccurrences(of: "{{LOGO_DATA_URI}}", with: ariLogoDataURI)
            .replacingOccurrences(of: "{{MESSAGES}}", with: messagesHTML)
            .replacingOccurrences(of: "</head>", with: "\(customCSS)\n</head>")

        // Pre-render HTML in WKWebView so JavaScript executes
        // This allows QuickLook previews to show rendered markdown and syntax highlighting
        let renderedHTML = await renderHTMLInWebView(initialHTML)
        return renderedHTML
    }

    @MainActor
    private func renderHTMLInWebView(_ html: String) async -> String {
        // Use a helper class to maintain strong references to webview and delegate
        let renderer = HTMLRenderer()
        return await renderer.render(html: html)
    }

    // Helper class to manage WKWebView lifecycle and rendering
    @MainActor
    private class HTMLRenderer: NSObject, WKNavigationDelegate {
        private var webView: WKWebView?
        private var continuation: CheckedContinuation<String, Never>?
        private var htmlToReturn: String = ""

        func render(html: String) async -> String {
            return await withCheckedContinuation { continuation in
                self.continuation = continuation
                self.htmlToReturn = html

                // Create WKWebView with configuration
                let configuration = WKWebViewConfiguration()
                let preferences = WKWebpagePreferences()
                preferences.allowsContentJavaScript = true
                configuration.defaultWebpagePreferences = preferences

                let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
                webView.navigationDelegate = self
                self.webView = webView

                // Load HTML
                webView.loadHTMLString(html, baseURL: nil)
            }
        }

        nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in
                // Wait for JavaScript to execute
                try? await Task.sleep(nanoseconds: 2_000_000_000) // 2 seconds

                // Extract rendered HTML
                do {
                    if let renderedHTML = try await webView.evaluateJavaScript("document.documentElement.outerHTML") as? String {
                        self.continuation?.resume(returning: renderedHTML)
                    } else {
                        print("WARNING: Could not extract HTML, returning original")
                        self.continuation?.resume(returning: self.htmlToReturn)
                    }
                } catch {
                    print("ERROR: Failed to evaluate JavaScript: \(error)")
                    self.continuation?.resume(returning: self.htmlToReturn)
                }

                // Cleanup
                self.continuation = nil
                self.webView = nil
            }
        }

        nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            Task { @MainActor in
                print("ERROR: WKWebView navigation failed: \(error)")
                self.continuation?.resume(returning: self.htmlToReturn)
                self.continuation = nil
                self.webView = nil
            }
        }
    }

    // MARK: - Image Generation

    #if os(iOS)
    @MainActor
    private func generateConversationImage(conversation: Conversation, isPrivate: Bool) async -> UIImage? {
        // Clear any existing helper first - let it deallocate naturally
        imageGenerationHelper = nil

        // Brief wait to allow previous helper to deallocate
        try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 seconds

        // Use the existing HTML generation that already works perfectly
        let html = await generateConversationHTML(conversation: conversation, isPrivate: isPrivate)

        // Create a helper and store it to keep it alive during share operation
        // It will be cleared when shareItemURL is set to nil (share sheet dismisses)
        let helper = ImageGenerationHelper()
        self.imageGenerationHelper = helper

        return await helper.generateImage(from: html)
    }
    #else
    @MainActor
    private func generateConversationImage(conversation: Conversation, isPrivate: Bool) async -> NSImage? {
        // Clear any existing helper first - let it deallocate naturally
        imageGenerationHelper = nil

        // Brief wait to allow previous helper to deallocate
        try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 seconds

        // Use the existing HTML generation that already works perfectly
        let html = await generateConversationHTML(conversation: conversation, isPrivate: isPrivate)

        // Create a helper and store it to keep it alive during share operation
        // It will be cleared when shareItemURL is set to nil (share sheet dismisses)
        let helper = ImageGenerationHelper()
        self.imageGenerationHelper = helper

        return await helper.generateImage(from: html)
    }
    #endif

    // Helper class to properly wait for WKWebView to finish loading before capturing
    @MainActor
    private class ImageGenerationHelper: NSObject, WKNavigationDelegate {
        private var webView: WKWebView?
        private var continuation: CheckedContinuation<PlatformImage?, Never>?
        #if os(macOS)
        private var offscreenWindow: NSWindow?
        #endif

        #if os(iOS)
        typealias PlatformImage = UIImage
        #else
        typealias PlatformImage = NSImage
        #endif

        func generateImage(from html: String) async -> PlatformImage? {
            return await withCheckedContinuation { continuation in
                self.continuation = continuation

                // Create and configure web view
                let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 1))
                webView.navigationDelegate = self

                #if os(iOS)
                webView.isOpaque = true
                webView.backgroundColor = .white
                #else
                // On macOS, we need to add the webView to an off-screen window for proper rendering
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 800, height: 1),
                    styleMask: [.borderless],
                    backing: .buffered,
                    defer: false
                )
                window.contentView = webView
                window.setIsVisible(false)
                self.offscreenWindow = window

                webView.setValue(true, forKey: "drawsBackground")
                #endif

                self.webView = webView

                // Load the HTML
                webView.loadHTMLString(html, baseURL: nil)
            }
        }

        nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in
                // Wait a bit for JavaScript to execute
                try? await Task.sleep(nanoseconds: 1_000_000_000) // 1 second

                // Get the content height
                let contentHeight = try? await webView.evaluateJavaScript("document.documentElement.scrollHeight") as? CGFloat ?? 2000

                // Resize to fit content
                webView.frame = CGRect(x: 0, y: 0, width: 800, height: contentHeight ?? 2000)

                // Wait a bit more for layout
                try? await Task.sleep(nanoseconds: 500_000_000) // 0.5 seconds

                // Capture the image - use takeSnapshot on both platforms
                webView.takeSnapshot(with: nil) { [weak self] image, error in
                    guard let self = self else { return }

                    self.continuation?.resume(returning: image)
                    self.continuation = nil

                    // Don't explicitly close/nil resources - let them deinit naturally
                    // This prevents EXC_BAD_ACCESS when share sheet is still using them
                }
            }
        }

        nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            Task { @MainActor in
                continuation?.resume(returning: nil)
                continuation = nil

                // Don't explicitly close/nil resources - let them deinit naturally
            }
        }

        deinit {
            // Don't do any cleanup in deinit - it causes crashes
            // Cleanup must be done explicitly before setting helper to nil
        }
    }

    private func loadImageAsDataURI(url: URL, isPrivate: Bool) async -> String? {
        do {
            var imageData: Data

            // Load and decrypt if private
            if isPrivate {
                let encryptedData = try Data(contentsOf: url)
                imageData = try EncryptionManager.shared.decrypt(encryptedData)
            } else {
                imageData = try Data(contentsOf: url)
            }

            // Determine MIME type from image data
            let mimeType: String
            if imageData.count >= 8 {
                let bytes = [UInt8](imageData.prefix(8))
                if bytes[0] == 0xFF && bytes[1] == 0xD8 {
                    mimeType = "image/jpeg"
                } else if bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47 {
                    mimeType = "image/png"
                } else if bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 {
                    mimeType = "image/gif"
                } else if bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46 {
                    mimeType = "image/webp"
                } else {
                    mimeType = "image/png" // Default
                }
            } else {
                mimeType = "image/png"
            }

            let base64String = imageData.base64EncodedString()
            return "data:\(mimeType);base64,\(base64String)"

        } catch {
            print("Failed to load image as data URI: \(error)")
            return nil
        }
    }

    #if os(macOS)
    private func presentShareSheetMacOS(url: URL) {
        let picker = NSSharingServicePicker(items: [url])

        // Find the main window
        if let window = NSApplication.shared.windows.first(where: { $0.isKeyWindow }) {
            // Get the view's bounds for positioning
            if let contentView = window.contentView {
                let rect = NSRect(x: contentView.bounds.midX, y: contentView.bounds.maxY - 50, width: 1, height: 1)
                picker.show(relativeTo: rect, of: contentView, preferredEdge: .minY)
            }
        }

        // Clear the URL to allow sharing again
        shareItemURL = nil
    }
    #endif
}

#if os(iOS)
// MARK: - iOS Share Sheet
struct ShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif

#if os(macOS)
// MARK: - Camera Capture View for macOS

class CameraManager: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate {
    @Published var devices: [AVCaptureDevice] = []
    @Published var selectedDeviceID: String?
    @Published var previewLayer: AVCaptureVideoPreviewLayer?
    @Published var isSessionRunning = false
    
    private var captureSession: AVCaptureSession?
    private var photoOutput: AVCapturePhotoOutput?
    private var captureCompletion: ((NSImage?) -> Void)?
    private let sessionQueue = DispatchQueue(label: "camera.session.queue")
    
    override init() {
        super.init()
        loadDevices()
    }
    
    deinit {
        // Stop the session asynchronously to avoid deadlock
        if let session = captureSession {
            sessionQueue.async {
                session.stopRunning()
            }
        }
    }
    
    func loadDevices() {
        devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external],
            mediaType: .video,
            position: .unspecified
        ).devices
        
        if !devices.isEmpty {
            selectedDeviceID = devices.first?.uniqueID
            setupSession()
        }
    }
    
    func stopSession() {
        sessionQueue.async { [weak self] in
            self?.captureSession?.stopRunning()
            DispatchQueue.main.async {
                self?.isSessionRunning = false
                self?.previewLayer = nil
            }
        }
    }
    
    func setupSession() {
        sessionQueue.async { [weak self] in
            guard let self = self,
                  let deviceID = self.selectedDeviceID,
                  let device = self.devices.first(where: { $0.uniqueID == deviceID }) else { return }
            
            // Stop and clean up existing session
            if let session = self.captureSession {
                session.stopRunning()
                session.inputs.forEach { session.removeInput($0) }
                session.outputs.forEach { session.removeOutput($0) }
            }
            
            let session = AVCaptureSession()
            session.beginConfiguration()
            
            do {
                let input = try AVCaptureDeviceInput(device: device)
                if session.canAddInput(input) {
                    session.addInput(input)
                }
            } catch {
                print("Error setting up input: \(error)")
                session.commitConfiguration()
                return
            }
            
            let output = AVCapturePhotoOutput()
            if session.canAddOutput(output) {
                session.addOutput(output)
                self.photoOutput = output
            }
            
            session.commitConfiguration()
            self.captureSession = session
            
            // Create and publish preview layer on main thread
            DispatchQueue.main.async {
                let layer = AVCaptureVideoPreviewLayer(session: session)
                layer.videoGravity = .resizeAspect
                self.previewLayer = layer
                self.isSessionRunning = true
            }
            
            session.startRunning()
        }
    }
    
    func switchCamera(to deviceID: String) {
        selectedDeviceID = deviceID
        setupSession()
    }
    
    func capturePhoto(completion: @escaping (NSImage?) -> Void) {
        sessionQueue.async { [weak self] in
            guard let self = self,
                  let photoOutput = self.photoOutput else {
                DispatchQueue.main.async {
                    completion(nil)
                }
                return
            }
            
            self.captureCompletion = completion
            let settings = AVCapturePhotoSettings()
            photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }
    
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error = error {
            print("Capture error: \(error)")
            DispatchQueue.main.async { [weak self] in
                self?.captureCompletion?(nil)
                self?.captureCompletion = nil
            }
            return
        }
        
        guard let data = photo.fileDataRepresentation(),
              let image = NSImage(data: data) else {
            DispatchQueue.main.async { [weak self] in
                self?.captureCompletion?(nil)
                self?.captureCompletion = nil
            }
            return
        }
        
        DispatchQueue.main.async { [weak self] in
            self?.captureCompletion?(image)
            self?.captureCompletion = nil
        }
    }
}

struct PreviewView: NSViewRepresentable {
    var previewLayer: AVCaptureVideoPreviewLayer
    
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer = CALayer()
        previewLayer.frame = view.bounds
        previewLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer?.addSublayer(previewLayer)
        return view
    }
    
    func updateNSView(_ nsView: NSView, context: Context) {
        // Remove old layers and add new one when preview layer changes
        nsView.layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
        previewLayer.frame = nsView.bounds
        nsView.layer?.addSublayer(previewLayer)
    }
}

struct CameraCaptureView: View {
    @StateObject private var manager = CameraManager()
    let onCapture: (NSImage) -> Void
    @Environment(\.dismiss) var dismiss
    
    var body: some View {
        VStack(spacing: 0) {
            // Top controls bar
            HStack {
                // Camera selector
                if manager.devices.count > 1 {
                    Picker("", selection: Binding(
                        get: { manager.selectedDeviceID ?? "" },
                        set: { manager.switchCamera(to: $0) }
                    )) {
                        ForEach(manager.devices, id: \.uniqueID) { device in
                            Text(device.localizedName).tag(device.uniqueID)
                        }
                    }
                    .pickerStyle(MenuPickerStyle())
                    .frame(width: 200)
                }
                
                Spacer()
                
                // Close button
                Button(action: { 
                    manager.stopSession()
                    dismiss() 
                }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundColor(.secondary)
                }
                .glassEffect(.regular, in: .circle)
                .buttonStyle(PlainButtonStyle())
            }
            .padding()
            .background(Color(NSColor.controlBackgroundColor))
            
            // Camera preview
            ZStack {
                if manager.isSessionRunning, let layer = manager.previewLayer {
                    PreviewView(previewLayer: layer)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Color.black
                        .overlay(
                            Text("No camera available")
                                .foregroundColor(.white)
                        )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            
            // Bottom capture button bar
            HStack {
                Spacer()
                
                Button(action: {
                    manager.capturePhoto { image in
                        if let image = image {
                            onCapture(image)
                            manager.stopSession()
                            dismiss()
                        }
                    }
                }) {
                    ZStack {
                        Circle()
                            .fill(Color.white)
                            .frame(width: 60, height: 60)
                        Circle()
                            .stroke(Color.gray, lineWidth: 3)
                            .frame(width: 66, height: 66)
                    }
                }
                .buttonStyle(PlainButtonStyle())
                
                Spacer()
            }
            .padding()
            .frame(height: 100)
            .background(Color(NSColor.controlBackgroundColor))
        }
        .frame(minWidth: 640, minHeight: 580)
        .onDisappear {
            manager.stopSession()
        }
        .onAppear {
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                break // Already loaded in init
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .video) { granted in
                    if granted {
                        DispatchQueue.main.async {
                            manager.loadDevices()
                        }
                    }
                }
            default:
                print("Camera access denied")
            }
        }
    }
}

// Window delegate to handle proper cleanup
class WindowDelegate: NSObject, NSWindowDelegate {
    private let onClose: () -> Void
    
    init(onClose: @escaping () -> Void) {
        self.onClose = onClose
        super.init()
    }
    
    func windowWillClose(_ notification: Notification) {
        onClose()
    }
}
#endif

// MARK: - Extensions
