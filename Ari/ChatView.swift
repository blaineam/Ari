//
//  ChatView.swift
//  Ari
//
//  Created by Blaine Miller on 3/25/24.
//
import AVKit
import Combine
import SwiftUI
import AppIntents
import MarkdownUI

class Bot: LLM {
    convenience init(_ promptExpansion: String = "", _ isAppIntent: Bool = false,  _ model: String? = nil) {
#if os(iOS) || os(watchOS) || os(tvOS)
    var targetModel =  "DeepSeek-R1-Distill-Qwen-1.5B-Q6_K"
#elseif os(macOS)
    var targetModel = "DeepSeek-R1-Distill-Llama-8B-Q5_K_M"
#else
    var targetModel =  "DeepSeek-R1-Distill-Qwen-1.5B-Q6_K"
#endif
        
        if model != nil {
            targetModel = model!
        }
        
        //"rocket-3b.Q5_K_S"  "Qwen2.5-Coder-3B-Instruct.Q5_K_M"
        let url = Bundle.main.url(forResource: targetModel, withExtension: "gguf")!
        let systemPrompt = "You are a helpful assistant named Ari.  " + promptExpansion
        self.init(from: url, template: .deepseek(systemPrompt), topK: isAppIntent ? 32 : 64, maxTokenCount: Int32(isAppIntent ? 500 : 20000))
    }
}

struct AskAri: AppIntent {
    static var openAppWhenRun: Bool = false
    static var title: LocalizedStringResource = "Ask Ari"
    static var description = "Gets an answer from Ari for your question."
    
    @Parameter(title: "Question")
    var question: String
    
    static var parameterSummary: some ParameterSummary {
        Summary("Ask Ari \(\.$question)")
    }
    
    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let bot: Bot = Bot("Use only plain text and Keep responses no longer than 4 sentences.", true)
        await bot.respond(to: self.question)
        
        return .result(
            value: bot.output,
            dialog: "\(bot.output)"
        )
    }
}

class AppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: AskAri(),
            phrases: [
                "Ask \(.applicationName)",
            ],
            shortTitle: "Ask Ari",
            systemImageName: "sparkles"
        )
    }
}

struct ChatView: View {
    @ObservedObject var bot: Bot
    @State var messages = DataSource.messages
    init(_ bot: Bot) { self.bot = bot }
    @State private var inputText: String = ""
    @State private var spokenText: String = ""
    @AppStorage("TTS")  private var TTS: Bool = false
    @State private var currentResponse: Message?

    @State private var loading = false
    @State private var presentedPrompts: [SuggestedMessage] = []

    @FocusState private var inputFocused: Bool

    private let synthesizer: AVSpeechSynthesizer = .init()

    func stop() {
        bot.stop()
        loading = false
        synthesizer.stopSpeaking(at: .immediate)
    }

    func queryLLM() {
        Task {
            self.inputFocused = false
            let userMessage = Message(content: inputText, isCurrentUser: true)
            messages.append(userMessage)
            let temporaryInput = inputText
            inputText = ""
            self.spokenText = ""
            self.loading = true
            self.currentResponse = Message(content: "", isCurrentUser: false)
            messages.append(self.currentResponse!)
            Task {
                await bot.respond(to: temporaryInput)
                loading = false
            }
        }
    }

    func speak() {
        let utterance = AVSpeechUtterance(string: spokenText)
        utterance.voice = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.contains(UserDefaults.standard.stringArray(forKey: "AppleLanguages")?.first ?? "en")
        }.filter { voice in
            voice.name == "Ava" || voice.name == "Evan"
        }.sorted(by: { a, b in
            a.name < b.name
        }).first ?? AVSpeechSynthesisVoice(language: UserDefaults.standard.stringArray(forKey: "AppleLanguages")?.first)
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * 1.25)
        synthesizer.speak(utterance)
        spokenText = ""
    }

    private var pickedPrompts: [SuggestedMessage] {
        guard randomPrompts.count >= 4 else {
            return []
        }
        var picks = [randomPrompts.randomElement()!]
        for _ in 1 ... 3 {
            var newPick = randomPrompts.randomElement()!
            while newPick == picks.last {
                newPick = randomPrompts.randomElement()!
            }
            picks.append(newPick)
        }
        return picks
    }

    var body: some View {
        VStack {
            HStack {
                Button {
                    self.TTS.toggle()
                } label: {
                    Image(systemName: TTS ? "speaker.wave.3.fill": "speaker.slash.fill")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 20, height: 20, alignment: .center)
                        .padding(10)
                }.background(.secondary.opacity(0.2))
                    .cornerRadius(30).padding(10).buttonStyle(PlainButtonStyle())
                Spacer()
                Button {
                    self.inputText = "Who are you?"
                    queryLLM()
                } label: {
                    Image("Ari-logo")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 40, height: 40, alignment: .center)
                        .cornerRadius(40)
                        .padding(10)
                }.buttonStyle(PlainButtonStyle())
                Spacer()
                Button {
                    stop()
                    messages = [defaultMessage]
                    bot.history = []
                    self.presentedPrompts = self.pickedPrompts
                } label: {
                    Image(systemName: "pencil")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 20, height: 20, alignment: .center)
                        .padding(10)
                }.background(.secondary.opacity(0.2))
                    .cornerRadius(30).padding(10).buttonStyle(PlainButtonStyle())
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack {
                        ForEach(messages, id: \.self) { message in
                            MessageView(currentMessage: message)
                                .id(message)
                        }
                    }
                    .onReceive(Just(messages)) { _ in
                        withAnimation {
                            proxy.scrollTo(messages.last, anchor: .bottom)
                        }
                    }.onAppear {
                        withAnimation {
                            proxy.scrollTo(messages.last, anchor: .bottom)
                        }
                    }
                }
                if messages.count == 1 && inputText.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 20) {
                            ForEach(self.presentedPrompts, id: \.self) { prompt in
                                Button {
                                    self.inputText = prompt.header + " " + prompt.body
                                    queryLLM()
                                } label: {
                                    VStack(alignment: .leading) {
                                        Text(prompt.header)
                                            .bold()
                                            .dynamicTypeSize(.xxLarge)
                                            .foregroundColor(.primary)
                                            .padding(.top, 10)
                                            .padding(.leading, 10)
                                            .padding(.trailing, 10)
                                            .padding(.bottom, 5)
                                        Text(prompt.body)
                                            .dynamicTypeSize(.medium)
                                            .foregroundColor(.primary)
                                            .padding(.leading, 10)
                                            .padding(.trailing, 10)
                                            .padding(.bottom, 10)
                                    }
                                }.background(.secondary.opacity(0.2))
                                    .cornerRadius(20).buttonStyle(PlainButtonStyle())
                                    .id(prompt)
                            }
                        }.padding(.leading, 10)
                    }
                }
                HStack {
                    TextField("Ask Ari anything...", text: $inputText, axis: .vertical)
                        .lineLimit(1 ... 10)
                        .padding(10)
                        .background(.secondary.opacity(0.2))
                        .cornerRadius(20).focusEffectDisabled()
                        .border(.clear)
                        .textFieldStyle(.plain)
                        .focused($inputFocused)
                    Button {
                        if loading {
                            stop()
                        } else {
                            queryLLM()
                        }
                    } label: {
                        if loading {
                            Image(systemName: "stop.fill")
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: 20, height: 20, alignment: .center)
                                .padding(10)
                        } else {
                            Image(systemName: "paperplane.fill")
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: 20, height: 20, alignment: .center)
                                .padding(10)
                        }
                    }.disabled(inputText.isEmpty && !loading)
                        .foregroundColor(.white)
                        .background(.accent)
                        .cornerRadius(20).buttonStyle(PlainButtonStyle())
                }
                .padding()
            }
        }.onAppear(perform: {
            self.presentedPrompts = self.pickedPrompts
        }).onChange(of: bot.output) { oldValue, newValue in
            
            if bot.output.count > 200 && bot.output.prefix(bot.output.count - 200).contains(bot.output.suffix(200)) {
                stop()
            }
            
            if self.TTS && oldValue.count < newValue.count {
                self.spokenText += String(newValue[oldValue.endIndex...])
                if self.spokenText.count > 100 {
                    speak()
                }
            }
            if let row = self.messages.firstIndex(where: { $0.id == self.currentResponse!.id }) {
                self.messages[row].content = newValue
            }
        }.onChange(of: loading) { _, newValue in
            if self.TTS && newValue == false && self.synthesizer.isSpeaking {
                speak()
            }
        }.onChange(of: self.TTS) { _, newValue in
            if newValue == false {
                self.synthesizer.stopSpeaking(at: .immediate)
            }
        }
    }
}


#Preview {
    ChatView(Bot())
}
