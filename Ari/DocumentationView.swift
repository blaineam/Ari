//
//  DocumentationView.swift
//  Ari
//
//  Comprehensive in-app documentation
//

import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct DocumentationView: View {
    @Environment(\.dismiss) var dismiss
    @State private var selectedSection: DocSection = .overview

    enum DocSection: String, CaseIterable {
        case overview = "Overview"
        case conversationMode = "Conversation Mode"
        case appIntents = "Shortcuts & Siri"
        case templatePrompts = "Template Prompts"
        case parallelExecution = "Parallel Execution"
        case repeatPrompts = "Repeat Prompts"
        case imageGeneration = "Image Generation"
        case fileAttachments = "File & Image Attachments"
        case dragAndDrop = "Drag & Drop"
        case codeSession = "Code Session"
        case mcpServers = "MCP Servers"
        case shareConversation = "Share Conversation"
        case localModels = "Local Models"
        case privacy = "Privacy Features"
        case models = "AI Models"
        case unreadBadges = "Unread Badges"
        case fortressMode = "Fortress Mode & MDM"

        // Filter sections based on platform
        static var availableSections: [DocSection] {
            #if os(macOS)
            return allCases
            #else
            return allCases.filter { $0 != .codeSession && $0 != .dragAndDrop }
            #endif
        }
    }

    var body: some View {
        #if os(macOS)
        MacOSDocView(selectedSection: $selectedSection, dismiss: dismiss)
        #else
        iOSDocView(selectedSection: $selectedSection, dismiss: dismiss)
        #endif
    }
}

// MARK: - macOS Documentation View
#if os(macOS)
struct MacOSDocView: View {
    @Binding var selectedSection: DocumentationView.DocSection
    var dismiss: DismissAction

    var body: some View {
        NavigationView {
            // Sidebar with sections
            List(DocumentationView.DocSection.availableSections, id: \.self) { section in
                Button(action: {
                    selectedSection = section
                }) {
                    HStack {
                        Image(systemName: iconForSection(section))
                            .frame(width: 20)
                        Text(section.rawValue)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())
                .padding(.vertical, 4)
                .background(selectedSection == section ? Color.accentColor.opacity(0.2) : Color.clear)
                .cornerRadius(6)
            }
            .listStyle(SidebarListStyle())
            .frame(minWidth: 200)

            // Content area
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    contentForSection(selectedSection)
                }
                .padding(30)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minWidth: 500)
        }
        .navigationTitle("Ari Documentation")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") {
                    dismiss()
                }
            }
        }
        .frame(minWidth: 800, minHeight: 600)
    }

    private func iconForSection(_ section: DocumentationView.DocSection) -> String {
        switch section {
        case .overview: return "info.circle"
        case .conversationMode: return "waveform"
        case .appIntents: return "app.connected.to.app.below.fill"
        case .templatePrompts: return "text.badge.checkmark"
        case .parallelExecution: return "arrow.triangle.branch"
        case .repeatPrompts: return "repeat"
        case .imageGeneration: return "photo.on.rectangle"
        case .fileAttachments: return "paperclip"
        case .dragAndDrop: return "hand.draw"
        case .codeSession: return "chevron.left.forwardslash.chevron.right"
        case .mcpServers: return "puzzlepiece.extension"
        case .shareConversation: return "square.and.arrow.up"
        case .localModels: return "desktopcomputer"
        case .privacy: return "lock.shield"
        case .models: return "cpu"
        case .unreadBadges: return "bell.badge"
        case .fortressMode: return "shield.lefthalf.filled"
        }
    }

    @ViewBuilder
    private func contentForSection(_ section: DocumentationView.DocSection) -> some View {
        switch section {
        case .overview:
            OverviewContent()
        case .conversationMode:
            ConversationModeContent()
        case .appIntents:
            AppIntentsContent()
        case .templatePrompts:
            TemplatePromptsContent()
        case .parallelExecution:
            ParallelExecutionContent()
        case .repeatPrompts:
            RepeatPromptsContent()
        case .imageGeneration:
            ImageGenerationContent()
        case .fileAttachments:
            FileAttachmentsContent()
        case .dragAndDrop:
            DragAndDropContent()
        case .codeSession:
            CodeSessionContent()
        case .mcpServers:
            MCPServersContent()
        case .shareConversation:
            ShareConversationContent()
        case .localModels:
            LocalModelsContent()
        case .privacy:
            PrivacyContent()
        case .models:
            ModelsContent()
        case .unreadBadges:
            UnreadBadgesContent()
        case .fortressMode:
            FortressModeContent()
        }
    }
}
#endif

// MARK: - iOS Documentation View
#if os(iOS)
struct iOSDocView: View {
    @Binding var selectedSection: DocumentationView.DocSection
    var dismiss: DismissAction

    var body: some View {
        NavigationView {
            List {
                ForEach(DocumentationView.DocSection.availableSections, id: \.self) { section in
                    NavigationLink(destination: SectionDetailView(section: section)) {
                        HStack {
                            Image(systemName: iconForSection(section))
                                .frame(width: 30)
                            Text(section.rawValue)
                        }
                    }
                }
            }
            .navigationTitle("Documentation")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }

    private func iconForSection(_ section: DocumentationView.DocSection) -> String {
        switch section {
        case .overview: return "info.circle"
        case .conversationMode: return "waveform"
        case .appIntents: return "app.connected.to.app.below.fill"
        case .templatePrompts: return "text.badge.checkmark"
        case .parallelExecution: return "arrow.triangle.branch"
        case .repeatPrompts: return "repeat"
        case .imageGeneration: return "photo.on.rectangle"
        case .fileAttachments: return "paperclip"
        case .dragAndDrop: return "hand.draw"
        case .codeSession: return "chevron.left.forwardslash.chevron.right"
        case .mcpServers: return "puzzlepiece.extension"
        case .shareConversation: return "square.and.arrow.up"
        case .localModels: return "desktopcomputer"
        case .privacy: return "lock.shield"
        case .models: return "cpu"
        case .unreadBadges: return "bell.badge"
        case .fortressMode: return "shield.lefthalf.filled"
        }
    }
}

struct SectionDetailView: View {
    let section: DocumentationView.DocSection

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                contentForSection(section)
            }
            .padding()
        }
        .navigationTitle(section.rawValue)
    }

    @ViewBuilder
    private func contentForSection(_ section: DocumentationView.DocSection) -> some View {
        switch section {
        case .overview:
            OverviewContent()
        case .conversationMode:
            ConversationModeContent()
        case .appIntents:
            AppIntentsContent()
        case .templatePrompts:
            TemplatePromptsContent()
        case .parallelExecution:
            ParallelExecutionContent()
        case .repeatPrompts:
            RepeatPromptsContent()
        case .imageGeneration:
            ImageGenerationContent()
        case .fileAttachments:
            FileAttachmentsContent()
        case .dragAndDrop:
            DragAndDropContent()
        case .codeSession:
            CodeSessionContent()
        case .mcpServers:
            MCPServersContent()
        case .shareConversation:
            ShareConversationContent()
        case .localModels:
            LocalModelsContent()
        case .privacy:
            PrivacyContent()
        case .models:
            ModelsContent()
        case .unreadBadges:
            UnreadBadgesContent()
        case .fortressMode:
            FortressModeContent()
        }
    }
}
#endif

// MARK: - Content Sections

struct OverviewContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Welcome to Ari")
                .font(.largeTitle)
                .fontWeight(.bold)

            Text("Ari is a powerful AI chat application that supports multiple AI providers, on-device local models via llama.cpp, agentic code editing, MCP server integration, and privacy-focused conversation management across iOS, macOS, and visionOS.")
                .font(.body)

            Divider()

            Text("Key Features")
                .font(.title2)
                .fontWeight(.semibold)

            FeatureRow(icon: "cpu", title: "Multiple AI Providers", description: "OpenAI, Anthropic, Grok, Google Gemini, Ollama, and on-device local models")
            FeatureRow(icon: "desktopcomputer", title: "Local Models", description: "Run GGUF models on-device via llama.cpp with vision/multimodal support")
            #if os(macOS)
            FeatureRow(icon: "chevron.left.forwardslash.chevron.right", title: "Code Session", description: "Agentic code editing with file read/write, search, diff, and shell commands")
            FeatureRow(icon: "puzzlepiece.extension", title: "MCP Servers", description: "Connect to Model Context Protocol servers for extended AI tool capabilities")
            FeatureRow(icon: "hand.draw", title: "Drag & Drop", description: "Drop images, documents, or folders directly into the chat input")
            #endif
            FeatureRow(icon: "waveform", title: "Conversation Mode", description: "Hands-free voice conversations with automatic pause detection")
            FeatureRow(icon: "app.connected.to.app.below.fill", title: "Shortcuts & Siri", description: "Access AI models through Shortcuts app and Siri voice commands")
            FeatureRow(icon: "text.badge.checkmark", title: "Template Prompts", description: "Generate and run multiple prompt variations automatically")
            FeatureRow(icon: "arrow.triangle.branch", title: "Parallel Execution", description: "Run up to 8 conversations simultaneously")
            FeatureRow(icon: "repeat", title: "Repeat Prompts", description: "Execute the same prompt multiple times for varied responses")
            FeatureRow(icon: "photo.on.rectangle", title: "Image Generation", description: "Create images with GPT Image, Grok Image, Gemini, or Draw Things")
            FeatureRow(icon: "paperclip", title: "File Attachments", description: "Attach text files, code, and images to your prompts")
            FeatureRow(icon: "square.and.arrow.up", title: "Share Conversations", description: "Export conversations as HTML or images")
            FeatureRow(icon: "lock.shield", title: "Private Conversations", description: "Passphrase-protected conversations with encrypted iCloud sync")
            FeatureRow(icon: "icloud", title: "iCloud Sync", description: "Conversations sync automatically across all your Apple devices")
            FeatureRow(icon: "bell.badge", title: "Unread Badges", description: "Track which conversations have new AI responses")
        }
    }
}

struct ConversationModeContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Conversation Mode")
                .font(.largeTitle)
                .fontWeight(.bold)

            Text("Have natural, hands-free voice conversations with AI using on-device speech recognition and text-to-speech.")
                .font(.body)

            Divider()

            Text("How It Works")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Tap the microphone icon to start conversation mode")
                NumberedStep(number: 2, text: "Speak your question or prompt")
                NumberedStep(number: 3, text: "When you stop speaking, your message is automatically sent")
                NumberedStep(number: 4, text: "The AI responds and reads the answer aloud")
                NumberedStep(number: 5, text: "After the response, listening resumes for your next question")
            }

            InfoBox(text: "Conversation mode requires microphone permission. You'll be prompted to grant access when you first use the feature.")

            Divider()

            Text("Automatic Pause Detection")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Ari intelligently detects when you've finished speaking:")
                .font(.body)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Monitors audio levels in real-time")
                BulletPoint(text: "Detects 2-3 second pauses to trigger message send")
                BulletPoint(text: "No need to manually press send after speaking")
                BulletPoint(text: "Natural conversation flow without interruptions")
            }

            Divider()

            Text("Idle Timeout")
                .font(.title2)
                .fontWeight(.semibold)

            Text("To preserve battery and resources:")
                .font(.body)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Conversation mode auto-stops after 20-30 seconds of silence")
                BulletPoint(text: "Simply restart by tapping the microphone again")
                BulletPoint(text: "Timer resets each time you speak or AI responds")
            }

            Divider()

            Text("On-Device Processing")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Both speech recognition and text-to-speech happen entirely on your device:")
                .font(.body)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Complete privacy - no audio sent to external servers")
                BulletPoint(text: "Works offline for speech processing")
                BulletPoint(text: "Low latency for natural conversation")
                BulletPoint(text: "Only the transcribed text is sent to the AI model")
            }

            InfoBox(text: "Ari speaks on your device. It also listens on your device wherever Apple offers that for your language; where Apple doesn't, Apple's servers turn your speech into text. In Fortress Mode, Ari only ever listens on the device.")

            Divider()

            Text("Controls")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Microphone icon - Start/stop conversation mode")
                BulletPoint(text: "Visual feedback - Waveform shows when you're being heard")
                BulletPoint(text: "Real-time transcription - See your words appear as you speak")
                BulletPoint(text: "Manual stop - Tap microphone again to exit conversation mode")
            }

            Divider()

            Text("Best Practices")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                UseCaseExample(title: "Quiet Environment", description: "Works best in quiet spaces to reduce background noise")
                UseCaseExample(title: "Clear Speech", description: "Speak clearly at a normal pace for best recognition")
                UseCaseExample(title: "Natural Pauses", description: "Pause for 2-3 seconds when you finish speaking")
                UseCaseExample(title: "Listen Mode", description: "Let the AI finish speaking before asking your next question")
            }

            Divider()

            Text("Use Cases")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                UseCaseExample(title: "Hands-Free Help", description: "Get assistance while cooking, working, or multitasking")
                UseCaseExample(title: "Learning", description: "Ask follow-up questions naturally without typing")
                UseCaseExample(title: "Accessibility", description: "Interact with AI without keyboard or screen interaction")
                UseCaseExample(title: "Practice", description: "Practice speaking or interviewing with AI responses")
            }
        }
    }
}

struct AppIntentsContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Shortcuts & Siri Integration")
                .font(.largeTitle)
                .fontWeight(.bold)

            Text("Use Ari's AI models through the Shortcuts app and Siri voice commands, enabling powerful automation and hands-free access.")
                .font(.body)

            Divider()

            Text("What Are App Intents?")
                .font(.title2)
                .fontWeight(.semibold)

            Text("App Intents allow Ari to integrate with Apple's Shortcuts app and Siri, enabling you to:")
                .font(.body)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Ask Siri questions that are answered by Ari's AI models")
                BulletPoint(text: "Create custom automation workflows using Shortcuts")
                BulletPoint(text: "Chain Ari with other apps in complex shortcuts")
                BulletPoint(text: "Override model and provider settings per request")
                BulletPoint(text: "Run prompts in the background without opening the app")
            }

            Divider()

            Text("Using with Siri")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Create a shortcut in the Shortcuts app with the 'Ask Ari' action")
                NumberedStep(number: 2, text: "Configure your prompt and optionally specify a model/provider")
                NumberedStep(number: 3, text: "Add 'Run Shortcut' as a Siri phrase")
                NumberedStep(number: 4, text: "Say the phrase to Siri to run your custom AI query")
            }

            InfoBox(text: "Example: Create a shortcut that asks 'What's the weather analysis?' and trigger it by saying 'Hey Siri, ask my AI assistant'.")

            Divider()

            Text("Available Actions")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Ask Ari:")
                .font(.headline)
                .padding(.top, 8)

            Text("Send a prompt to any AI model Ari can access and receive the response.")
                .font(.body)

            VStack(alignment: .leading, spacing: 8) {
                BulletPoint(text: "Input: Your prompt/question")
                BulletPoint(text: "Optional: Specify provider (OpenAI, Anthropic, Grok, etc.)")
                BulletPoint(text: "Optional: Specify model (GPT-4o, Claude 3.5 Sonnet, etc.)")
                BulletPoint(text: "Output: AI's text response")
            }

            Divider()

            Text("Model & Provider Overrides")
                .font(.title2)
                .fontWeight(.semibold)

            Text("You can override the default model and provider for each shortcut:")
                .font(.body)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Provider: Choose between OpenAI, Anthropic, Grok, Ollama, or Local")
                BulletPoint(text: "Model: Select from all available models for that provider")
                BulletPoint(text: "Models are dynamically exposed - Shortcuts shows you all configured models")
                BulletPoint(text: "If not specified, uses the currently selected model in Ari at execution time")
                BulletPoint(text: "Perfect for different shortcuts using different models")
            }

            InfoBox(text: "The Shortcuts app automatically displays all available models based on your configured API keys and installed models. Simply tap the model field to see the full list of options. If you don't specify a model in the shortcut, it will use whichever model you currently have selected in Ari when the shortcut runs.")

            Divider()

            Text("Creating Your First Shortcut")
                .font(.title2)
                .fontWeight(.semibold)

            // Button to open Shortcuts app
            Button(action: {
                #if os(iOS)
                if let url = URL(string: "shortcuts://") {
                    UIApplication.shared.open(url)
                }
                #elseif os(macOS)
                if let url = URL(string: "shortcuts://") {
                    NSWorkspace.shared.open(url)
                }
                #endif
            }) {
                HStack {
                    Image(systemName: "plus.app.fill")
                    Text("Open Shortcuts App")
                        .fontWeight(.semibold)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
                .background(Color.accentColor)
                .foregroundColor(.white)
                .cornerRadius(10)
            }
            .buttonStyle(.plain)
            .padding(.vertical, 8)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Tap the button above or open the Shortcuts app manually")
                NumberedStep(number: 2, text: "Tap '+' to create a new shortcut")
                NumberedStep(number: 3, text: "Search for and add the 'Ask Ari' action")
                NumberedStep(number: 4, text: "Enter your prompt or use 'Ask Each Time' for dynamic input")
                NumberedStep(number: 5, text: "Optionally select a specific provider and model")
                NumberedStep(number: 6, text: "Add actions to handle the response (speak it, save it, etc.)")
                NumberedStep(number: 7, text: "Name your shortcut and optionally add to Siri")
            }

            Divider()

            Text("Example Shortcuts")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                UseCaseExample(title: "Daily Brief", description: "Ask Siri to generate a daily summary using Claude 3.5 Sonnet")
                UseCaseExample(title: "Quick Math", description: "Ask complex math questions to o1 or Grok 4.1 Reasoning via Siri")
                UseCaseExample(title: "Code Helper", description: "Voice-activated coding assistance using GPT-4o")
                UseCaseExample(title: "Translation", description: "Translate text to multiple languages in one shortcut")
                UseCaseExample(title: "Private Research", description: "Use local models for sensitive queries without cloud API calls")
            }

            Divider()

            Text("Advanced Use Cases")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Text Processing - Extract information from clipboard and analyze with AI")
                BulletPoint(text: "Multi-Model Comparison - Run same prompt on different models and compare")
                BulletPoint(text: "Smart Home Integration - Use AI responses to control HomeKit devices")
                BulletPoint(text: "Automated Email - Generate email drafts based on calendar events")
                BulletPoint(text: "Background Tasks - Run AI queries silently and save results to files")
            }

            Divider()

            Text("Privacy & Background Execution")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Shortcuts run in the background - no need to open Ari")
                BulletPoint(text: "Choose local models for complete privacy")
                BulletPoint(text: "Cloud models require internet and API keys")
                BulletPoint(text: "Responses are returned directly to Shortcuts")
                BulletPoint(text: "No conversation history is saved when using shortcuts")
            }

            InfoBox(text: "App Intents allow Ari to be a powerful automation tool, integrating AI capabilities into your daily workflows without manual app interaction.")
        }
    }
}

struct TemplatePromptsContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Template Prompts")
                .font(.largeTitle)
                .fontWeight(.bold)

            Text("Template prompts allow you to automatically generate and execute all permutations of a prompt with variable options.")
                .font(.body)

            Divider()

            Text("Syntax")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Start your prompt with the magic prefix:")
                .font(.body)

            CodeBlock(code: "templated:")

            Text("Use curly braces with comma-separated options to define variations:")
                .font(.body)

            CodeBlock(code: "{option1, option2, option3}")

            InfoBox(text: "Options can contain spaces! For example, {cyan blue, neon green} will create permutations with \"cyan blue\" and \"neon green\".")

            Divider()

            Text("Example 1: Single Words")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Input:")
                .font(.body)
                .fontWeight(.semibold)

            CodeBlock(code: "templated: a {brown, black, orange} cat and a {blue, red} dog went to the {forest, park}")

            Text("This will generate 12 permutations (3 × 2 × 2):")
                .font(.body)

            VStack(alignment: .leading, spacing: 4) {
                PermutationExample(text: "a brown cat and a blue dog went to the forest")
                PermutationExample(text: "a black cat and a blue dog went to the forest")
                PermutationExample(text: "a orange cat and a blue dog went to the forest")
                PermutationExample(text: "a brown cat and a red dog went to the forest")
                Text("... and 8 more")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.leading, 20)
            }

            Divider()

            Text("Example 2: Multi-Word Options")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Input:")
                .font(.body)
                .fontWeight(.semibold)

            CodeBlock(code: "templated: paint a {cyan blue, neon green, bright red} {sports car, luxury sedan}")

            Text("This will generate 6 permutations (3 × 2):")
                .font(.body)

            VStack(alignment: .leading, spacing: 4) {
                PermutationExample(text: "paint a cyan blue sports car")
                PermutationExample(text: "paint a neon green sports car")
                PermutationExample(text: "paint a bright red sports car")
                PermutationExample(text: "paint a cyan blue luxury sedan")
                PermutationExample(text: "paint a neon green luxury sedan")
                PermutationExample(text: "paint a bright red luxury sedan")
            }

            Divider()

            Text("Example 3: Nested Templates (Recursive)")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Templates support nesting for complex permutations:")
                .font(.body)

            CodeBlock(code: "templated: a {{fluffy, hairless} {cat, dog}, scaled fish}")

            Text("Generates 5 permutations:")
                .font(.caption)

            VStack(alignment: .leading, spacing: 4) {
                PermutationExample(text: "a fluffy cat")
                PermutationExample(text: "a fluffy dog")
                PermutationExample(text: "a hairless cat")
                PermutationExample(text: "a hairless dog")
                PermutationExample(text: "a scaled fish")
            }

            Text("The nested {fluffy, hairless} {cat, dog} creates all combinations (Cartesian product), which are then options alongside \"scaled fish\".")
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.leading, 20)

            Divider()

            Text("Example 4: Special Character Escaping")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Escape special characters using backslash (\\):")
                .font(.body)

            VStack(alignment: .leading, spacing: 8) {
                BulletPoint(text: "\\, becomes a literal comma (,)")
                BulletPoint(text: "\\{ becomes a literal open brace ({)")
                BulletPoint(text: "\\} becomes a literal close brace (})")
                BulletPoint(text: "\\\\ becomes a literal backslash (\\)")
            }

            Text("Example with comma escaping:")
                .font(.body)
                .fontWeight(.semibold)
                .padding(.top, 8)

            CodeBlock(code: "templated: a {blue\\, green, teal} fox")

            Text("Generates 2 permutations:")
                .font(.caption)

            VStack(alignment: .leading, spacing: 4) {
                PermutationExample(text: "a blue, green fox")
                PermutationExample(text: "a teal fox")
            }

            Text("Example with brace escaping:")
                .font(.body)
                .fontWeight(.semibold)
                .padding(.top, 8)

            CodeBlock(code: "templated: {\\{code, \\}potatoes}")

            Text("Generates 2 permutations:")
                .font(.caption)

            VStack(alignment: .leading, spacing: 4) {
                PermutationExample(text: "{code")
                PermutationExample(text: "}potatoes")
            }

            Text("This allows you to include literal braces, commas, and backslashes in your prompts when needed.")
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.leading, 20)

            Divider()

            Text("Automatic Escape Detection")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Ari automatically detects when you paste or type text containing unescaped template characters and offers to help:")
                .font(.body)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Detects unescaped {, }, or , characters in your input")
                BulletPoint(text: "Shows a dialog offering to auto-escape the text")
                BulletPoint(text: "Converts each line into a separate bracket block")
                BulletPoint(text: "Automatically escapes special characters in the content")
            }

            InfoBox(text: "If you paste CSV data or text with special characters, Ari will prompt you to automatically format it as a templated prompt with proper escaping.")

            Text("Example Auto-Escape:")
                .font(.body)
                .fontWeight(.semibold)
                .padding(.top, 8)

            Text("If you paste:")
                .font(.caption)

            CodeBlock(code: """
Product {A,B,C}
Color {red, blue, green}
Size small, medium, large
""")

            Text("Ari will offer to convert it to:")
                .font(.caption)

            CodeBlock(code: "templated: {Product \\{A\\,B\\,C\\}} {Color \\{red\\, blue\\, green\\}} {Size small\\, medium\\, large}")

            VStack(alignment: .leading, spacing: 8) {
                BulletPoint(text: "Each line becomes a separate {bracket block}")
                BulletPoint(text: "Special characters (commas, braces) are automatically escaped")
                BulletPoint(text: "Newlines are removed and replaced with spaces")
                BulletPoint(text: "The templated: prefix is added automatically")
            }

            Text("You can choose to:")
                .font(.body)
                .padding(.top, 8)

            VStack(alignment: .leading, spacing: 8) {
                BulletPoint(text: "Auto-Escape: Apply automatic formatting and escaping")
                BulletPoint(text: "Keep As-Is: Use the text exactly as pasted without modifications")
            }

            Divider()

            Text("How It Works")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Enter a templated prompt and send it")
                NumberedStep(number: 2, text: "A confirmation dialog shows the number of permutations")
                NumberedStep(number: 3, text: "Each permutation is executed in series, one after another")
                NumberedStep(number: 4, text: "All results appear in the same conversation")
                NumberedStep(number: 5, text: "You can stop execution at any time")
            }

            InfoBox(text: "Template prompts are executed serially in the same conversation, allowing you to compare AI responses to similar prompts.")
        }
    }
}

struct ParallelExecutionContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Parallel Execution")
                .font(.largeTitle)
                .fontWeight(.bold)

            Text("Ari supports running multiple AI conversations simultaneously, allowing you to work on different tasks in parallel.")
                .font(.body)

            Divider()

            Text("Capabilities")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Run up to 8 different conversations in parallel")
                BulletPoint(text: "Each conversation can have only 1 active request at a time")
                BulletPoint(text: "Switch between conversations while requests are running")
                BulletPoint(text: "Responses are correctly routed to their originating conversations")
            }

            Divider()

            Text("How It Works")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Start a prompt in one conversation")
                NumberedStep(number: 2, text: "Switch to another conversation and start a different prompt")
                NumberedStep(number: 3, text: "Continue switching and starting prompts (up to 8 total)")
                NumberedStep(number: 4, text: "Each response appears in its correct conversation")
                NumberedStep(number: 5, text: "Unread badges indicate which conversations have new responses")
            }

            InfoBox(text: "If you try to start another request in a conversation that's already processing, or if you reach the 8-conversation limit, you'll see a warning message.")

            Divider()

            Text("Use Cases")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                UseCaseExample(title: "Research", description: "Query different AI models about the same topic simultaneously")
                UseCaseExample(title: "Coding", description: "Ask for code reviews while generating new code in another conversation")
                UseCaseExample(title: "Writing", description: "Get multiple perspectives on different aspects of your writing")
                UseCaseExample(title: "Exploration", description: "Test different prompt variations across conversations")
            }
        }
    }
}

struct RepeatPromptsContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Repeat Prompts")
                .font(.largeTitle)
                .fontWeight(.bold)

            Text("The repeat feature allows you to run the same prompt multiple times in the same conversation, useful for exploring response variations.")
                .font(.body)

            Divider()

            Text("How to Use")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Enter your prompt in the input field")
                NumberedStep(number: 2, text: "Long-press or right-click the send button")
                NumberedStep(number: 3, text: "Select 'Repeat N Times' from the context menu")
                NumberedStep(number: 4, text: "Enter the number of repetitions")
                NumberedStep(number: 5, text: "The prompt will execute that many times sequentially")
            }

            Divider()

            Text("Behavior")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Each repetition uses the same prompt text")
                BulletPoint(text: "Requests are executed serially (one after another)")
                BulletPoint(text: "All responses appear in the same conversation")
                BulletPoint(text: "You can stop execution at any time")
                BulletPoint(text: "Respects the 1-request-per-conversation limit for parallel execution")
            }

            InfoBox(text: "Repeat prompts are great for exploring the variety in AI responses, especially for creative tasks like story generation or brainstorming.")

            Divider()

            Text("Example Use Cases")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                UseCaseExample(title: "Creative Writing", description: "Generate 5 different story openings from the same prompt")
                UseCaseExample(title: "Brainstorming", description: "Get 10 different ideas for the same problem")
                UseCaseExample(title: "Code Generation", description: "Compare 3 different implementations of the same function")
                UseCaseExample(title: "Testing Consistency", description: "Verify how consistent an AI model's responses are")
            }
        }
    }
}

struct ImageGenerationContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Image Generation")
                .font(.largeTitle)
                .fontWeight(.bold)

            Text("Ari supports multiple image generation models, allowing you to create images from text descriptions.")
                .font(.body)

            Divider()

            Text("Supported Image Models")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "GPT Image 1.5 (OpenAI) - High-quality, detailed images")
                BulletPoint(text: "Grok 2 Image (xAI) - Fast, creative image generation")
                BulletPoint(text: "On this device - Stable Diffusion converted for Core ML, nothing leaves the device")
                BulletPoint(text: "Draw Things (Local) - Privacy-focused local image generation with SDXL models")
            }

            Divider()

            Text("How to Generate Images")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Select an image generation model (GPT Image, Grok Imagine, Gemini Image, or Draw Things)")
                NumberedStep(number: 2, text: "Enter your image description prompt")
                NumberedStep(number: 3, text: "Send the prompt - the model will generate the image")
                NumberedStep(number: 4, text: "The generated image appears in the conversation")
            }

            InfoBox(text: "Ari can automatically detect image generation requests. If you're using a text model but ask for an image, you'll be prompted to switch to an image model.")

            Divider()

            Text("Automatic Image Detection")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Ari automatically detects when you're requesting an image and can suggest switching to an image model. Keywords that trigger detection:")
                .font(.body)

            VStack(alignment: .leading, spacing: 8) {
                BulletPoint(text: "\"paint\", \"draw\", \"sketch\", \"illustrate\"")
                BulletPoint(text: "\"image of\", \"picture of\", \"photo of\"")
                BulletPoint(text: "\"create an image\", \"generate a picture\"")
                BulletPoint(text: "\"visualize\", \"render\"")
            }

            Divider()

            Text("Example Prompts")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                UseCaseExample(title: "Photorealistic", description: "A photo of a sunset over mountains with dramatic clouds")
                UseCaseExample(title: "Artistic", description: "An oil painting of a bustling city street in the style of Van Gogh")
                UseCaseExample(title: "Technical", description: "A technical diagram showing how a combustion engine works")
                UseCaseExample(title: "Creative", description: "A fantasy scene with a dragon perched on a medieval castle tower")
            }

            Divider()

            Text("On-Device Pictures")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                BulletPoint(text: "Stable Diffusion 2.1 and XL, converted for Core ML, download in Settings › Voice & Media")
                BulletPoint(text: "Generated on this device: used when you ask for a picture while Apple Intelligence or a downloaded model is selected")
                BulletPoint(text: "Import Model… brings in your own Core ML conversion (.mlmodelc folders with vocab.json and merges.txt)")
                BulletPoint(text: ".safetensors and .ckpt checkpoints can't run in Ari — they must be converted to Core ML first")
            }

            Divider()

            Text("Draw Things (Local)")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Draw Things generates images locally on your device using SDXL models:")
                .font(.body)

            VStack(alignment: .leading, spacing: 8) {
                BulletPoint(text: "Complete privacy - images never leave your device")
                BulletPoint(text: "No API costs")
                BulletPoint(text: "Multiple SDXL model variants")
                BulletPoint(text: "Configurable generation settings")
            }

            InfoBox(text: "Draw Things requires the Draw Things app to be installed on your Mac. Models are downloaded and run locally.")

            Divider()

            Text("Video Generation")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Ari makes short videos from a text description with Gemini Omni Flash or Grok Imagine Video, using your own API key for that provider.")
                .font(.body)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Gemini Omni Flash (Google) - picks the clip length itself; image-to-video from an attached photo")
                BulletPoint(text: "Grok Imagine Video (xAI) - choose aspect ratio, resolution and length in Grok Video Settings")
            }

            Text("How to Generate Videos")
                .font(.headline)
                .padding(.top, 8)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Select Gemini Omni Flash from the Gemini models, or Grok Imagine Video from the Grok models, in the model selector")
                NumberedStep(number: 2, text: "Enter your video description prompt")
                NumberedStep(number: 3, text: "Send the prompt - video generation will begin")
                NumberedStep(number: 4, text: "Progress is shown as the video generates (may take several minutes)")
                NumberedStep(number: 5, text: "The completed video appears in the conversation and can be played or shared")
            }

            InfoBox(text: "Video generation needs a Gemini or xAI API key and only runs when you explicitly select a video model.")

            Text("Image-to-Video")
                .font(.headline)
                .padding(.top, 8)

            Text("You can attach an image to your prompt to use it as the starting frame for your video. The AI will animate from your image based on your text description.")
                .font(.body)

            Text("Video Pricing Note")
                .font(.headline)
                .padding(.top, 8)

            Text("Video generation uses far more API credit than text or images. Check Google's and xAI's pricing for current video rates.")
                .font(.body)
                .foregroundColor(.secondary)
        }
    }
}

struct FileAttachmentsContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("File & Image Attachments")
                .font(.largeTitle)
                .fontWeight(.bold)

            Text("Attach files and images to your prompts to provide additional context to the AI. Supports a wide range of code and text file formats.")
                .font(.body)

            Divider()

            Text("Supported File Types")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Code Files - .swift, .py, .js, .ts, .jsx, .tsx, .c, .cpp, .rs, .go, .rb, .java, .kt, .php, .lua, and more")
                BulletPoint(text: "Text & Markup - .txt, .md, .html, .css, .xml, .json, .yaml, .toml, .csv")
                BulletPoint(text: "Config Files - Makefile, Dockerfile, .gitignore, .env, .ini, .plist, .conf")
                BulletPoint(text: "Shell Scripts - .sh, .bash, .zsh, .fish, .ps1, .bat, .cmd")
                BulletPoint(text: "Images - .png, .jpg, .jpeg, .gif, .heic, .heif, .webp")
            }

            Divider()

            Text("How to Attach Files")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Tap the paperclip icon or long-press the send button")
                NumberedStep(number: 2, text: "Choose 'Attach Document' for text/code files")
                NumberedStep(number: 3, text: "Choose 'Attach Image' or 'Choose Photo' for images")
                NumberedStep(number: 4, text: "Select your file(s) from the picker")
                NumberedStep(number: 5, text: "Enter your prompt and send")
            }

            #if os(macOS)
            InfoBox(text: "On macOS, you can also drag and drop files directly onto the chat input field. See the Drag & Drop section for details.")
            #endif

            InfoBox(text: "Attached files are shown as chips above the input field. Tap the X to remove them before sending.")

            Divider()

            Text("How Attachments Work")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Text & Code Files:")
                .font(.headline)
                .padding(.top, 8)

            Text("File contents are automatically included in your prompt with clear markers:")
                .font(.body)

            CodeBlock(code: """
Your prompt text here

Attached documents:

--- File: example.swift ---
[File contents here]
--- End of example.swift ---
""")

            Text("Images:")
                .font(.headline)
                .padding(.top, 8)

            Text("Images are sent directly to vision-capable models for analysis. Supported vision models include GPT-6, Claude Opus 5.5, Grok 4.7, Gemini 4, and local models with multimodal support (e.g., Qwen 3.5 with mmproj).")
                .font(.body)

            Divider()

            Text("Use Cases")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                UseCaseExample(title: "Code Review", description: "Attach source code files and ask for review or improvements")
                UseCaseExample(title: "Document Analysis", description: "Attach meeting notes or reports and ask for summaries")
                UseCaseExample(title: "Image Description", description: "Attach photos and ask the AI to describe or analyze them")
                UseCaseExample(title: "Screenshot Help", description: "Attach error screenshots and ask for debugging assistance")
                UseCaseExample(title: "Multi-File Context", description: "Attach multiple related files to provide complete context")
            }
        }
    }
}

struct ShareConversationContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Share Conversation")
                .font(.largeTitle)
                .fontWeight(.bold)

            Text("Export your conversations as HTML files or images to share with others or save for reference.")
                .font(.body)

            Divider()

            Text("Export Formats")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "HTML - Fully formatted conversation with syntax highlighting for code")
                BulletPoint(text: "Image - Screenshot-style image of the conversation")
            }

            Divider()

            Text("How to Share a Conversation")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Long-press or right-click a conversation in the sidebar")
                NumberedStep(number: 2, text: "Select 'Share Conversation' from the context menu")
                NumberedStep(number: 3, text: "Choose your export format (HTML or Image)")
                NumberedStep(number: 4, text: "Select a save location")
                NumberedStep(number: 5, text: "The conversation is exported with all messages and formatting")
            }

            Divider()

            Text("HTML Export Features")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Preserves all message formatting and styling")
                BulletPoint(text: "Code blocks with syntax highlighting")
                BulletPoint(text: "Embedded images (if any)")
                BulletPoint(text: "Responsive design that works on any device")
                BulletPoint(text: "Self-contained HTML file - no external dependencies")
            }

            InfoBox(text: "HTML exports can be opened in any web browser and shared via email, messaging, or file sharing services.")

            Divider()

            Text("Image Export Features")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "High-quality screenshot of the conversation")
                BulletPoint(text: "Preserves visual formatting and layout")
                BulletPoint(text: "Easy to share on social media or messaging")
                BulletPoint(text: "Good for quick visual references")
            }

            Divider()

            Text("Use Cases")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                UseCaseExample(title: "Code Reviews", description: "Share AI-assisted code discussions with your team")
                UseCaseExample(title: "Learning", description: "Save helpful conversations for future reference")
                UseCaseExample(title: "Documentation", description: "Export technical discussions to include in project docs")
                UseCaseExample(title: "Collaboration", description: "Share AI-generated solutions with colleagues")
                UseCaseExample(title: "Troubleshooting", description: "Send debugging conversations to support teams")
            }

            InfoBox(text: "Exported conversations include timestamps and model information, making them useful for documentation and reference.")
        }
    }
}

struct DragAndDropContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Drag & Drop")
                .font(.largeTitle)
                .fontWeight(.bold)

            Text("On macOS, you can drag and drop files and folders directly onto the chat input field to attach them or start a code session.")
                .font(.body)

            Divider()

            Text("Supported Drop Types")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Images (PNG, JPG, GIF, HEIC, WebP) — added as image attachments for vision models")
                BulletPoint(text: "Code & text files (Swift, Python, JS, JSON, YAML, etc.) — added as document attachments")
                BulletPoint(text: "Folders/directories — added as a workspace and start a Code Session")
            }

            Divider()

            Text("Dropping Files")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Drag a file from Finder onto the chat input text field")
                NumberedStep(number: 2, text: "Images appear in the image attachment area")
                NumberedStep(number: 3, text: "Text/code files appear as document chips above the input")
                NumberedStep(number: 4, text: "Type your prompt and send — file contents are included automatically")
            }

            Divider()

            Text("Dropping Folders")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Dragging a folder onto the chat input creates a Code Session workspace:")
                .font(.body)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Drag a project folder from Finder onto the chat input")
                NumberedStep(number: 2, text: "The folder is added as a Code Session workspace")
                NumberedStep(number: 3, text: "Code mode activates automatically")
                NumberedStep(number: 4, text: "The AI can now read, write, search, and edit files in that folder")
            }

            InfoBox(text: "Dropping a folder is the fastest way to start a code session. You can also drop multiple folders to add multiple workspaces to the same conversation.")
        }
    }
}

struct CodeSessionContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Code Session")
                .font(.largeTitle)
                .fontWeight(.bold)

            Text("Code Sessions give the AI direct access to your project files, enabling agentic code editing with an approval-based workflow. The AI can read, write, search, and edit files within your selected workspace folder.")
                .font(.body)

            Divider()

            Text("Getting Started")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Click the gear icon and select 'Code Session'")
                NumberedStep(number: 2, text: "Select a project folder as your workspace (or drag a folder onto chat)")
                NumberedStep(number: 3, text: "Code mode activates and the AI gains access to file tools")
                NumberedStep(number: 4, text: "Ask the AI to make changes — it will use tool calls to modify files")
                NumberedStep(number: 5, text: "Review and approve tool calls before they execute")
            }

            Divider()

            Text("Available Tools")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "read_file / write_file / edit_file / multiedit / patch — File ops in the workspace")
                BulletPoint(text: "list_files / glob / search_files — Discover and search project files")
                BulletPoint(text: "git_* — Status, diff, log, commit, push/pull via in-process libgit2 (iOS + macOS)")
                BulletPoint(text: "run_command — Shell in the workspace (macOS; not available on iOS)")
                BulletPoint(text: "browser_* / web_search / web_fetch — In-app browser and web tools")
                BulletPoint(text: "view_image — Look at an image file on disk; it is attached so the model sees it next turn")
                BulletPoint(text: "task — Spawn a sub-agent (research or implement mode)")
                BulletPoint(text: "worktree_list / worktree_diff / worktree_merge / worktree_prune — Agent worktree lifecycle")
                BulletPoint(text: "clean_dependencies — Delete node_modules, .build, Pods and Carthage/Build after you approve a card listing exactly those folders")
            }

            Divider()

            Text("Subagents & Worktree Isolation")
                .font(.title2)
                .fontWeight(.semibold)

            Text("The parent agent can spawn focused sub-agents so large research or risky multi-file work stays isolated.")
                .font(.body)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "task mode=research — Read-only helper on the shared workspace (auto-approved under Smart Auto)")
                BulletPoint(text: "task mode=implement — Creates .ari/worktrees/<id> on branch ari/agent/<id>; edits never touch your main tree")
                BulletPoint(text: "worktree_diff — Tree-to-tree patch of the agent branch vs HEAD (or another base)")
                BulletPoint(text: "worktree_merge — Fast-forward or merge-commit the agent branch into main HEAD (always asks for approval)")
                BulletPoint(text: "worktree_prune — Remove the worktree and delete ari/agent/* branches when safe")
                BulletPoint(text: "Settings: prune worktrees on session deactivate; max concurrent implement agents (1–4)")
            }

            InfoBox(text: "Implement subagents never push or pull. Review with worktree_diff, merge with worktree_merge if you like the result, then prune.")

            Divider()

            Text("Approval Workflow")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Tool calls go through an approval system to keep you in control:")
                .font(.body)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Read operations and research subagents can be auto-approved (Smart Auto)")
                BulletPoint(text: "Writes, implement subagents, worktree_merge, and shell commands need approval")
                BulletPoint(text: "You can approve or reject each tool call individually or enable Smart Auto mid-session")
            }

            InfoBox(text: "Auto-approve settings are configurable in Code Session. Smart Auto mirrors Claude-style safe auto-approval with hard blocks for destructive patterns.")

            Divider()

            Text("Multiple Workspaces")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Each conversation can have multiple workspace folders")
                BulletPoint(text: "Add workspaces via the Code Session sheet or by dragging folders")
                BulletPoint(text: "File paths are resolved relative to the appropriate workspace")
                BulletPoint(text: "Workspaces persist with the conversation and restore on reopen")
                BulletPoint(text: "Git and implement worktrees use the first (primary) workspace")
            }

            Divider()

            Text("Security")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "All file access is sandboxed to the selected workspace folder(s)")
                BulletPoint(text: "Path traversal attacks (../) are blocked — files outside the workspace are inaccessible")
                BulletPoint(text: "Security-scoped bookmarks maintain folder access across app launches")
                BulletPoint(text: "Implement agents only write under .ari/worktrees/ on a private branch")
                BulletPoint(text: "Dangerous shell commands always require manual approval (macOS)")
                BulletPoint(text: "iOS Code Session is native-tools-only — no shell or LSP")
            }
        }
    }
}

struct MCPServersContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("MCP Servers")
                .font(.largeTitle)
                .fontWeight(.bold)

            Text("The Model Context Protocol (MCP) lets you connect Ari to external tool servers, extending the AI's capabilities beyond built-in tools. MCP servers provide specialized tools that the AI can call during code sessions.")
                .font(.body)

            Divider()

            Text("What is MCP?")
                .font(.title2)
                .fontWeight(.semibold)

            Text("MCP is an open protocol that standardizes how AI applications communicate with external tool providers. When you connect an MCP server, its tools become available to the AI alongside built-in code session tools.")
                .font(.body)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Servers expose tools with defined inputs and outputs")
                BulletPoint(text: "The AI discovers available tools automatically on connection")
                BulletPoint(text: "Tool calls use the same approval workflow as built-in tools")
                BulletPoint(text: "Multiple servers can be connected simultaneously")
            }

            Divider()

            Text("Adding a Server")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Open Settings and find the MCP Servers section")
                NumberedStep(number: 2, text: "Tap the + button to add a new server")
                NumberedStep(number: 3, text: "Enter a name and the server's HTTP endpoint URL")
                NumberedStep(number: 4, text: "Optionally add a Bearer token for authentication")
                NumberedStep(number: 5, text: "The server connects and discovers available tools")
            }

            Divider()

            Text("Connection Status")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Green dot — Connected and tools are available")
                BulletPoint(text: "Yellow dot — Currently connecting")
                BulletPoint(text: "Red dot — Connection error (check endpoint URL)")
                BulletPoint(text: "Gray dot — Disconnected")
            }

            InfoBox(text: "MCP tools appear in the AI's system prompt when a code session is active. The AI can call them using mcp:tool_name syntax, and they go through the same approval flow as other tool calls.")

            Divider()

            Text("Technical Details")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Uses JSON-RPC 2.0 over Streamable HTTP transport")
                BulletPoint(text: "Session management via Mcp-Session-Id headers")
                BulletPoint(text: "Server configurations persist across app launches")
                BulletPoint(text: "Fully App Store sandbox compliant (HTTP only, no subprocess spawning)")
            }
        }
    }
}

struct LocalModelsContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Local Models")
                .font(.largeTitle)
                .fontWeight(.bold)

            Text("Run AI models directly on your device with complete privacy. Ari uses llama.cpp for high-performance local inference, supporting GGUF model format with Metal GPU acceleration.")
                .font(.body)

            Divider()

            Text("Quick Start")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Open Settings and tap 'Model Management'")
                NumberedStep(number: 2, text: "Browse available models and tap Download")
                NumberedStep(number: 3, text: "Wait for the download to complete")
                NumberedStep(number: 4, text: "Select the local model from the model picker in chat")
                NumberedStep(number: 5, text: "Start chatting — all processing happens on-device")
            }

            Divider()

            Text("Available Models")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Qwen 3.5 9B — Latest multimodal model with vision support and thinking mode")
                BulletPoint(text: "Qwen 3 4B — Compact reasoning model with thinking capabilities")
                BulletPoint(text: "Phi-4 Mini — Microsoft's efficient reasoning model")
                BulletPoint(text: "DeepSeek R1 1.5B — Ultra-compact reasoning model")
                BulletPoint(text: "Rocket 3B — Fast general-purpose model")
            }

            InfoBox(text: "You can also manually import any GGUF model file. Place it in the app's Documents directory and it will appear in the model list.")

            Divider()

            Text("Vision / Multimodal")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Some local models support image understanding when paired with a vision projector (mmproj):")
                .font(.body)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Download a vision-capable model (e.g., Qwen 3.5 9B)")
                NumberedStep(number: 2, text: "Open Model Management and find the mmproj section")
                NumberedStep(number: 3, text: "Download the matching mmproj for your model")
                NumberedStep(number: 4, text: "Associate the mmproj with your model")
                NumberedStep(number: 5, text: "Attach images to your prompts — the model can now see them")
            }

            Divider()

            Text("Chat Templates")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Ari automatically detects the correct chat template for downloaded models. Templates define how messages are formatted for the model. Supported templates include:")
                .font(.body)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Qwen 3.5 / Qwen 3 — With optional thinking mode")
                BulletPoint(text: "Gemma 4 — Google's open model format")
                BulletPoint(text: "Phi — Microsoft's model format")
                BulletPoint(text: "Llama / Mistral / ChatML — And many more")
                BulletPoint(text: "Custom templates can be configured in the Template Customization view")
            }

            Divider()

            Text("Performance Tips")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Smaller models (1.5B-4B) run well on iPhones and iPads")
                BulletPoint(text: "Larger models (9B+) work best on Macs with Apple Silicon")
                BulletPoint(text: "Metal GPU acceleration is used automatically on all Apple devices")
                BulletPoint(text: "Q4_K_M quantization offers the best quality/performance balance")
                BulletPoint(text: "Close other memory-intensive apps for best local model performance")
            }

            InfoBox(text: "Local model inference happens entirely on your device. No data is sent to any server, making it ideal for sensitive or private conversations.")
        }
    }
}

struct PrivacyContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Privacy Features")
                .font(.largeTitle)
                .fontWeight(.bold)

            Text("Ari provides password-protected private conversations that sync securely via iCloud.")
                .font(.body)

            Divider()

            Text("Private Conversations")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Create conversations that require a passphrase to access")
                BulletPoint(text: "Private conversations are encrypted on device")
                BulletPoint(text: "Sync privately across your iCloud-connected devices")
                BulletPoint(text: "Separate from regular conversations in the sidebar")
            }

            Divider()

            Text("Setting Up Private Conversations")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Tap the gear icon and select 'Manage Passphrase'")
                NumberedStep(number: 2, text: "Set a strong passphrase (you'll need this to unlock)")
                NumberedStep(number: 3, text: "When creating a new conversation, toggle 'Private' on")
                NumberedStep(number: 4, text: "The conversation will be stored in the locked private section")
            }

            Divider()

            Text("Accessing Private Conversations")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Open the conversation drawer (sidebar)")
                NumberedStep(number: 2, text: "Tap the 'Private' section")
                NumberedStep(number: 3, text: "Enter your passphrase")
                NumberedStep(number: 4, text: "Private conversations will unlock and be accessible")
                NumberedStep(number: 5, text: "Tap 'Lock' to secure them again when done")
            }

            InfoBox(text: "Important: Your passphrase is not stored on any server and cannot be recovered. If you forget it, you'll need to reset and lose access to existing private conversations.")

            Divider()

            Text("Security Features")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Passphrase-based encryption")
                BulletPoint(text: "Auto-lock after switching away from private section")
                BulletPoint(text: "Separate storage from regular conversations")
                BulletPoint(text: "iCloud Keychain integration")
            }
        }
    }
}

struct ModelsContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("AI Models")
                .font(.largeTitle)
                .fontWeight(.bold)

            Text("Ari supports six AI providers plus on-device local models, giving you maximum flexibility to choose the right model for every task.")
                .font(.body)

            Divider()

            Text("Cloud Providers")
                .font(.title2)
                .fontWeight(.semibold)

            ProviderSection(
                name: "OpenAI",
                models: ["GPT-4o", "GPT-4o mini", "GPT-4.1", "o1", "o3-mini", "o4-mini"],
                description: "Industry-leading models with vision and reasoning"
            )

            ProviderSection(
                name: "Anthropic",
                models: ["Claude 4 Sonnet", "Claude 3.5 Sonnet", "Claude 3.5 Haiku"],
                description: "Advanced reasoning, coding, and creative capabilities"
            )

            ProviderSection(
                name: "Grok (xAI)",
                models: ["Grok 4.5", "Grok 4.3", "Grok 4", "Grok Code Fast", "Grok Imagine"],
                description: "SuperGrok sign-in or console API key"
            )

            ProviderSection(
                name: "Google Gemini",
                models: ["Gemini 2.5 Pro", "Gemini 2.5 Flash", "Gemini 2.0 Flash"],
                description: "Multimodal models with large context windows"
            )

            ProviderSection(
                name: "Ollama",
                models: ["Any locally hosted model"],
                description: "Connect to your local Ollama server for open-source models"
            )

            ProviderSection(
                name: "Local (On-Device)",
                models: ["Qwen 3.5 9B", "Qwen 3 4B", "Phi-4 Mini", "DeepSeek R1", "and more"],
                description: "Privacy-focused on-device inference via llama.cpp with Metal acceleration"
            )

            Divider()

            Text("Configuring API Keys & SuperGrok")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Open the menu and select 'Settings' → 'Cloud Providers'")
                NumberedStep(number: 2, text: "For Grok: Sign in with SuperGrok (device code) or Import Grok Build on Mac — or paste a console.x.ai API key")
                NumberedStep(number: 3, text: "Enter API keys for other cloud providers as needed")
                NumberedStep(number: 4, text: "Configure Ollama base URL if running a local Ollama server")
                NumberedStep(number: 5, text: "For local models, use 'Model Management' to download GGUF files")
            }

            InfoBox(text: "SuperGrok sign-in stores a session in iCloud Keychain and refreshes automatically. Console API keys remain as an optional fallback.")

            InfoBox(text: "Each conversation remembers its last used model. You can have different conversations using different models and providers simultaneously.")

            Divider()

            Text("Per-Conversation Model Selection")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Tap the model name at the top of any conversation to switch models")
                BulletPoint(text: "Each conversation independently tracks its selected model")
                BulletPoint(text: "Switching models mid-conversation preserves all previous messages")
                BulletPoint(text: "The model picker shows all configured providers and their available models")
            }
        }
    }
}

struct UnreadBadgesContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Unread Message Badges")
                .font(.largeTitle)
                .fontWeight(.bold)

            Text("When running multiple conversations in parallel, unread badges help you track which conversations have received new AI responses.")
                .font(.body)

            Divider()

            Text("How It Works")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Start a prompt in one conversation")
                NumberedStep(number: 2, text: "Switch to a different conversation")
                NumberedStep(number: 3, text: "When the AI responds in the background conversation, a blue badge appears")
                NumberedStep(number: 4, text: "The badge indicates that conversation has an unread response")
                NumberedStep(number: 5, text: "Opening the conversation clears the badge automatically")
            }

            Divider()

            Text("Visual Indicator")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Conversations with unread messages show a small blue dot next to their title in the conversation list.")
                .font(.body)

            HStack(spacing: 30) {
                VStack {
                    HStack {
                        Image(systemName: "message")
                            .foregroundColor(.secondary)
                        Text("Regular Conversation")
                        Spacer()
                    }
                    .padding()
                    .background(Color.secondary.opacity(0.1))
                    .cornerRadius(8)

                    Text("No unread messages")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                VStack {
                    HStack {
                        Image(systemName: "message")
                            .foregroundColor(.secondary)
                        Text("Active Conversation")
                        Spacer()
                        Circle()
                            .fill(Color.blue)
                            .frame(width: 8, height: 8)
                    }
                    .padding()
                    .background(Color.secondary.opacity(0.1))
                    .cornerRadius(8)

                    Text("Has unread messages")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.vertical)

            Divider()

            Text("Works With")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Parallel execution (up to 8 conversations)")
                BulletPoint(text: "Both regular and private conversations")
                BulletPoint(text: "Template prompts running in background")
                BulletPoint(text: "Repeat prompts executing while viewing another conversation")
            }

            InfoBox(text: "Unread badges only appear when you're viewing a different conversation. The currently active conversation never shows a badge.")
        }
    }
}

// MARK: - Helper Views

struct FeatureRow: View {
    let icon: String
    let title: String
    let description: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundColor(.accentColor)
                .frame(width: 30)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                Text(description)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

struct CodeBlock: View {
    let code: String

    var body: some View {
        Text(code)
            .font(.system(.body, design: .monospaced))
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.1))
            .cornerRadius(8)
    }
}

struct PermutationExample: View {
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.right")
                .font(.caption)
                .foregroundColor(.accentColor)
            Text(text)
                .font(.body)
                .foregroundColor(.secondary)
        }
        .padding(.leading, 20)
    }
}

struct NumberedStep: View {
    let number: Int
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 24, height: 24)
                Text("\(number)")
                    .font(.caption)
                    .fontWeight(.bold)
                    .foregroundColor(.white)
            }

            Text(text)
                .font(.body)
        }
    }
}

struct BulletPoint: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text("•")
                .font(.title3)
                .foregroundColor(.accentColor)
            Text(text)
                .font(.body)
        }
    }
}

struct InfoBox: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "info.circle.fill")
                .foregroundColor(.blue)
            Text(text)
                .font(.callout)
        }
        .padding(12)
        .background(Color.blue.opacity(0.1))
        .cornerRadius(8)
    }
}

struct UseCaseExample: View {
    let title: String
    let description: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.headline)
            Text(description)
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 4)
    }
}

struct ProviderSection: View {
    let name: String
    let models: [String]
    let description: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(name)
                .font(.headline)
            Text(description)
                .font(.subheadline)
                .foregroundColor(.secondary)
            Text("Models: \(models.joined(separator: ", "))")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Fortress Mode & MDM Content
struct FortressModeContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Fortress Mode")
                .font(.title2)
                .fontWeight(.bold)

            Text("Fortress Mode prevents data from being sent to third-party cloud AI providers. When enabled, only privacy-safe providers are allowed:")
                .font(.body)

            VStack(alignment: .leading, spacing: 4) {
                Label("Local on-device models", systemImage: "desktopcomputer")
                Label("Ollama (self-hosted)", systemImage: "server.rack")
                Label("Draw Things (local)", systemImage: "paintbrush")
                Label("AWS Bedrock (your own account)", systemImage: "cloud.fill")
            }
            .font(.body)
            .padding(.leading, 8)

            Text("Users can toggle Fortress Mode in Settings → Privacy & Security. When GovCloud-only is also enabled, Bedrock is restricted to GovCloud regions (us-gov-west-1, us-gov-east-1) with optional FIPS 140-3 endpoints.")
                .font(.body)

            Divider()

            Text("IT Admin: MDM Configuration")
                .font(.title3)
                .fontWeight(.semibold)

            Text("System administrators can force-enable Fortress Mode using a managed app configuration profile (MDM). When admin-locked, users cannot disable Fortress Mode.")
                .font(.body)

            let mdmPlistContent = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
              "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
              <key>FortressMode_Enabled</key>
              <true/>
              <key>FortressMode_AdminLocked</key>
              <true/>
              <key>FortressMode_GovCloudOnly</key>
              <false/>
            </dict>
            </plist>
            """

            Text(mdmPlistContent)
                .font(.system(.caption, design: .monospaced))
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.1))
                .cornerRadius(8)
                .textSelection(.enabled)

            Text("Configuration Keys")
                .font(.headline)

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top) {
                    Text("FortressMode_Enabled")
                        .font(.system(.body, design: .monospaced))
                        .fontWeight(.medium)
                    Text("(Bool)")
                        .foregroundColor(.secondary)
                }
                Text("Enables Fortress Mode, restricting to privacy-safe providers only.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                HStack(alignment: .top) {
                    Text("FortressMode_AdminLocked")
                        .font(.system(.body, design: .monospaced))
                        .fontWeight(.medium)
                    Text("(Bool)")
                        .foregroundColor(.secondary)
                }
                Text("Prevents users from disabling Fortress Mode. Set to true for enforced compliance.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                HStack(alignment: .top) {
                    Text("FortressMode_GovCloudOnly")
                        .font(.system(.body, design: .monospaced))
                        .fontWeight(.medium)
                    Text("(Bool)")
                        .foregroundColor(.secondary)
                }
                Text("Restricts AWS Bedrock to GovCloud regions only (us-gov-west-1, us-gov-east-1).")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.leading, 8)

            Text("Deploy this configuration via com.apple.configuration.managed in your MDM solution (Jamf, Intune, Mosyle, etc.).")
                .font(.body)

            HStack(spacing: 12) {
                Button(action: {
                    #if os(iOS)
                    UIPasteboard.general.string = mdmPlistContent
                    #else
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(mdmPlistContent, forType: .string)
                    #endif
                }) {
                    Label("Copy MDM Profile", systemImage: "doc.on.doc")
                }

                Button(action: {
                    let subject = "Ari App - Fortress Mode MDM Configuration"
                    let body = """
                    Hi IT Team,

                    Please deploy the following managed app configuration profile for the Ari app to enforce Fortress Mode. This prevents users from sending data to third-party AI providers.

                    Managed App Configuration (com.apple.configuration.managed):

                    \(mdmPlistContent)

                    Configuration Keys:
                    - FortressMode_Enabled (Bool): Enables Fortress Mode
                    - FortressMode_AdminLocked (Bool): Prevents users from disabling
                    - FortressMode_GovCloudOnly (Bool): Restricts Bedrock to GovCloud regions only

                    Allowed providers in Fortress Mode: Local models, Ollama, Draw Things, AWS Bedrock (user's own account).

                    Thank you.
                    """
                    let encodedSubject = subject.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
                    let encodedBody = body.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
                    if let url = URL(string: "mailto:?subject=\(encodedSubject)&body=\(encodedBody)") {
                        #if os(iOS)
                        UIApplication.shared.open(url)
                        #else
                        NSWorkspace.shared.open(url)
                        #endif
                    }
                }) {
                    Label("Email IT", systemImage: "envelope")
                }
            }
        }
    }
}
