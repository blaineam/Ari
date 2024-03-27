//
//  ChatView.swift
//  Ari
//
//  Created by Blaine Miller on 3/25/24.
//
import AVKit
import Combine
import LLM
import SwiftUI

class Bot: LLM {
    convenience init() {
        let url = Bundle.main.url(forResource: "rocket-3b.Q5_K_S", withExtension: "gguf")!
        let systemPrompt = "You are a helpful assistant named Ari."
        self.init(from: url, template: .chatML(systemPrompt), maxTokenCount: 10000)
    }
}

struct ChatView: View {
    @ObservedObject var bot: Bot
    @State var messages = DataSource.messages
    init(_ bot: Bot) { self.bot = bot }
    @State private var inputText: String = ""
    @State private var spokenText: String = ""
    @State private var TTS: Bool = false
    @State private var currentResponse: Message?

    @State private var loading = false
    @State private var stopping = false
    @State private var presentedPrompts: [SuggestedMessage] = []

    @FocusState private var inputFocused: Bool

    private let synthesizer: AVSpeechSynthesizer = .init()

    func stop() {
        bot.stop()
        stopping = true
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
            self.stopping = false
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
                    Image(systemName: TTS ? "speaker.slash.fill" : "speaker.wave.3.fill")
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
            if self.TTS && self.stopping == false && newValue == false && self.synthesizer.isSpeaking {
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
