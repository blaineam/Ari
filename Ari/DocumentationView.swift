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
        case shareConversation = "Share Conversation"
        case openCode = "OpenCode CLI"
        case privacy = "Privacy Features"
        case models = "AI Models"
        case unreadBadges = "Unread Badges"

        // Filter sections based on platform
        static var availableSections: [DocSection] {
            #if os(macOS)
            return allCases
            #else
            return allCases.filter { $0 != .openCode }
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
        case .shareConversation: return "square.and.arrow.up"
        case .openCode: return "terminal"
        case .privacy: return "lock.shield"
        case .models: return "cpu"
        case .unreadBadges: return "bell.badge"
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
        case .shareConversation:
            ShareConversationContent()
        case .openCode:
            OpenCodeContent()
        case .privacy:
            PrivacyContent()
        case .models:
            ModelsContent()
        case .unreadBadges:
            UnreadBadgesContent()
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
        case .shareConversation: return "square.and.arrow.up"
        case .openCode: return "terminal"
        case .privacy: return "lock.shield"
        case .models: return "cpu"
        case .unreadBadges: return "bell.badge"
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
        case .shareConversation:
            ShareConversationContent()
        case .openCode:
            OpenCodeContent()
        case .privacy:
            PrivacyContent()
        case .models:
            ModelsContent()
        case .unreadBadges:
            UnreadBadgesContent()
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

            Text("Ari is a powerful AI chat application that supports multiple AI providers, advanced prompt features, and privacy-focused conversation management.")
                .font(.body)

            Divider()

            Text("Key Features")
                .font(.title2)
                .fontWeight(.semibold)

            FeatureRow(icon: "waveform", title: "Conversation Mode", description: "Hands-free voice conversations with automatic pause detection")
            FeatureRow(icon: "app.connected.to.app.below.fill", title: "Shortcuts & Siri", description: "Access AI models through Shortcuts app and Siri voice commands")
            FeatureRow(icon: "text.badge.checkmark", title: "Template Prompts", description: "Generate and run multiple prompt variations automatically")
            FeatureRow(icon: "arrow.triangle.branch", title: "Parallel Execution", description: "Run up to 8 conversations simultaneously")
            FeatureRow(icon: "repeat", title: "Repeat Prompts", description: "Execute the same prompt multiple times for varied responses")
            FeatureRow(icon: "photo.on.rectangle", title: "Image Generation", description: "Create images with DALL-E, Grok Image, or Draw Things")
            FeatureRow(icon: "paperclip", title: "File Attachments", description: "Attach text files and images to your prompts")
            FeatureRow(icon: "square.and.arrow.up", title: "Share Conversations", description: "Export conversations as HTML or images")
            #if os(macOS)
            FeatureRow(icon: "terminal", title: "OpenCode CLI", description: "Set up OpenCode CLI with your Ari API keys for command-line coding")
            #endif
            FeatureRow(icon: "lock.shield", title: "Private Conversations", description: "Password-protected conversations with iCloud sync")
            FeatureRow(icon: "cpu", title: "Multiple AI Models", description: "Support for OpenAI, Anthropic, Grok, Ollama, and local models")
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

            InfoBox(text: "Speech recognition and TTS use Apple's on-device frameworks (Speech and AVSpeechSynthesizer), ensuring your voice never leaves your device.")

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
                BulletPoint(text: "DALL-E 3 (OpenAI) - High-quality, detailed images")
                BulletPoint(text: "Grok 2 Image (xAI) - Fast, creative image generation")
                BulletPoint(text: "Draw Things (Local) - Privacy-focused local image generation with SDXL models")
            }

            Divider()

            Text("How to Generate Images")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Select an image generation model (DALL-E 3, Grok 2 Image, or Draw Things)")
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

            Text("Video Generation with Sora 2")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Ari supports AI video generation using OpenAI's Sora 2 model, allowing you to create videos from text descriptions.")
                .font(.body)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Sora 2 (Fast) - Quick video generation, 720p")
                BulletPoint(text: "Sora 2 Pro (High Quality) - Higher quality, more detailed videos")
            }

            Text("How to Generate Videos")
                .font(.headline)
                .padding(.top, 8)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Select 'Sora 2' or 'Sora 2 Pro' from the OpenAI models in the model selector")
                NumberedStep(number: 2, text: "Enter your video description prompt")
                NumberedStep(number: 3, text: "Send the prompt - video generation will begin")
                NumberedStep(number: 4, text: "Progress is shown as the video generates (may take several minutes)")
                NumberedStep(number: 5, text: "The completed video appears in the conversation and can be played or shared")
            }

            InfoBox(text: "Video generation requires an OpenAI API key and is only triggered when you explicitly select a Sora model.")

            Text("Image-to-Video")
                .font(.headline)
                .padding(.top, 8)

            Text("You can attach an image to your prompt to use it as the starting frame for your video. The AI will animate from your image based on your text description.")
                .font(.body)

            Text("Video Pricing Note")
                .font(.headline)
                .padding(.top, 8)

            Text("Video generation uses significantly more API credits than text or image generation. Check OpenAI's pricing for current Sora 2 rates.")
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

            Text("Attach files and images to your prompts to provide additional context to the AI.")
                .font(.body)

            Divider()

            Text("Supported File Types")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Text Files - .txt, .md, .swift, .py, .js, .html, .css, and other code files")
                BulletPoint(text: "Images - .jpg, .png, .heic, and other common image formats")
                BulletPoint(text: "Documents - Content is extracted and included in the prompt")
            }

            Divider()

            Text("How to Attach Files")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Tap the paperclip icon above the input field")
                NumberedStep(number: 2, text: "Choose 'Attach Document' for text files or code")
                NumberedStep(number: 3, text: "Choose 'Attach Image' to select photos or screenshots")
                NumberedStep(number: 4, text: "Select your file(s) from the picker")
                NumberedStep(number: 5, text: "Enter your prompt and send")
            }

            InfoBox(text: "Attached files are shown as chips above the input field. Tap the X to remove them before sending.")

            Divider()

            Text("How Attachments Work")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Text Files:")
                .font(.headline)
                .padding(.top, 8)

            Text("The file contents are automatically included in your prompt with clear markers:")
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

            Text("Images are sent directly to vision-capable models (GPT-4o, Claude 3.5, Grok Vision) for analysis.")
                .font(.body)

            InfoBox(text: "Vision capabilities vary by model. GPT-4o, Claude 3.5 Sonnet, and Grok Vision models work best with images.")

            Divider()

            Text("Use Cases")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                UseCaseExample(title: "Code Review", description: "Attach your source code files and ask for a review or improvements")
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

struct OpenCodeContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("OpenCode CLI Integration")
                .font(.largeTitle)
                .fontWeight(.bold)

            Text("Ari makes it easy to set up and launch OpenCode (Claude Code) CLI with your configured API keys. Ari generates the commands for you, and you run them in Terminal.")
                .font(.body)

            Divider()

            Text("One-Time Setup")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Configure your API keys in Settings (OpenAI, Anthropic, or Grok)")
                NumberedStep(number: 2, text: "Click the gear icon and select 'Setup OpenCode'")
                NumberedStep(number: 3, text: "Ari will copy the installation commands to your clipboard")
                NumberedStep(number: 4, text: "Click 'Open Terminal' in the dialog")
                NumberedStep(number: 5, text: "In Terminal, paste the commands (⌘V) and press Enter")
                NumberedStep(number: 6, text: "Wait for installation to complete")
            }

            InfoBox(text: "The setup commands will install OpenCode CLI and automatically configure it with your API keys from Ari. You only need to do this once.")

            Divider()

            Text("Launching OpenCode")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Open Terminal")
                NumberedStep(number: 2, text: "Navigate to your project folder using: cd /path/to/your/project")
                NumberedStep(number: 3, text: "Run: opencode")
                NumberedStep(number: 4, text: "OpenCode will start with the same API access as Ari, plus direct code capabilities")
            }

            InfoBox(text: "OpenCode uses the same API keys you configured in Ari, giving you a powerful CLI coding assistant with direct access to your project files.")

            Divider()

            Text("Features")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 12) {
                BulletPoint(text: "Automatic installation command generation with your API keys")
                BulletPoint(text: "One-click Terminal opening")
                BulletPoint(text: "No manual API key entry needed")
                BulletPoint(text: "Works seamlessly with multiple API providers (OpenAI, Anthropic, Grok)")
                BulletPoint(text: "Same API access as Ari with direct code editing capabilities")
                BulletPoint(text: "Mac App Store compliant (no special permissions required)")
            }

            Divider()

            Text("What is OpenCode?")
                .font(.title2)
                .fontWeight(.semibold)

            Text("OpenCode (also known as Claude Code) is an open source command-line interface for AI-assisted coding that works with multiple AI providers. It provides:")
                .font(.body)

            VStack(alignment: .leading, spacing: 8) {
                BulletPoint(text: "Interactive coding assistance in your terminal")
                BulletPoint(text: "File editing and code generation")
                BulletPoint(text: "Project-aware context understanding")
                BulletPoint(text: "Multi-file refactoring capabilities")
            }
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

            Text("Ari supports multiple AI providers and models, giving you flexibility to choose the best model for each task.")
                .font(.body)

            Divider()

            Text("Supported Providers")
                .font(.title2)
                .fontWeight(.semibold)

            ProviderSection(
                name: "OpenAI",
                models: ["GPT-4o", "GPT-4o mini", "o1", "o1 mini"],
                description: "Industry-leading models from OpenAI"
            )

            ProviderSection(
                name: "Anthropic",
                models: ["Claude 3.5 Sonnet", "Claude 3.5 Haiku", "Claude 3 Opus"],
                description: "Advanced reasoning and creative capabilities"
            )

            ProviderSection(
                name: "Grok (xAI)",
                models: ["Grok 4.1 (Reasoning)", "Grok 4.1 (Fast)", "Grok 4", "Grok Code Fast", "Grok 3", "Grok 2 Image"],
                description: "Fast, capable models with optional web search"
            )

            ProviderSection(
                name: "Ollama",
                models: ["Any locally installed model"],
                description: "Run open-source models locally"
            )

            ProviderSection(
                name: "Local Models",
                models: ["MLX-optimized models"],
                description: "Privacy-focused on-device inference"
            )

            ProviderSection(
                name: "Draw Things",
                models: ["Various SDXL models"],
                description: "Local image generation"
            )

            Divider()

            Text("Automatic Model Selection")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Ari can automatically select the best model based on your prompt:")
                .font(.body)

            VStack(alignment: .leading, spacing: 8) {
                BulletPoint(text: "Image generation prompts → Draw Things or Grok 2 Image")
                BulletPoint(text: "Math and reasoning tasks → Reasoning models (o1, Grok 4.1 Reasoning)")
                BulletPoint(text: "Quick questions → Fast models (GPT-4o mini, Grok 4.1 Fast)")
                BulletPoint(text: "Coding tasks → Code-optimized models")
            }

            Divider()

            Text("Configuring Models")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 8) {
                NumberedStep(number: 1, text: "Tap the gear icon and select 'API Settings'")
                NumberedStep(number: 2, text: "Enter API keys for cloud providers (OpenAI, Anthropic, Grok)")
                NumberedStep(number: 3, text: "Configure Ollama base URL if using local Ollama")
                NumberedStep(number: 4, text: "Download local models via Model Management")
            }

            InfoBox(text: "Each conversation remembers its last used model, making it easy to have different conversations with different models.")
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
