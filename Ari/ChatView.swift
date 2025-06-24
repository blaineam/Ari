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
    convenience init(_ promptExpansion: String = "", _ isAppIntent: Bool = false,  _ model: String? = nil, history: [Chat] = []) {
#if os(macOS)
    let historyLimit: Int = 100
        // var targetModel = "DeepSeek-R1-Distill-Llama-8B-Q5_K_M"
        var targetModel = "mlabonne_Qwen3-8B-abliterated-Q6_K_L"
        let systemPrompt = "You are a helpful assistant named Ari.  " + promptExpansion
        let thinking = true;
    let maxTokens: Int32 = Int32(isAppIntent ? 500 : 20000)
#else
    let historyLimit: Int = 25
    //var targetModel =  "DeepSeek-R1-Distill-Qwen-1.5B-Q5_K_M"
    var targetModel = "mlabonne_Qwen3-4B-abliterated-Q5_K_S"
        let systemPrompt = "You are a helpful assistant named Ari.  " + promptExpansion
        let thinking = false;
        let maxTokens: Int32 = Int32(isAppIntent ? 500 : 5000)
#endif
        
        if model != nil {
            targetModel = model!
        }
        
        
        
        //"rocket-3b.Q5_K_S"  "Qwen2.5-Coder-3B-Instruct.Q5_K_M"
        let url = Bundle.main.url(forResource: targetModel, withExtension: "gguf")!
        self.init(from: url, template: .qwen3(systemPrompt, thinking), history: history, topK: 20, topP: 0.95, temp: 0.6, historyLimit: historyLimit, maxTokenCount: maxTokens)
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
    @ObservedObject var chatModel: ChatModel = ChatModel()
    @ObservedObject var bot: Bot
    init(_ bot: Bot) { self.bot = bot }
    @State private var inputText: String = ""
    @State private var spokenText: String = ""
    @AppStorage("TTS")  private var TTS: Bool = false
    @State private var currentResponse: Message?
    @State private var selectedConversation: Conversation?

    @State private var isDrawerOpen = false
    @State private var loading = false
    @State private var presentedPrompts: [SuggestedMessage] = []
    @State private var confirmDelete: Bool = false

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
            chatModel.current?.messages.append(userMessage)
            let temporaryInput = inputText
            inputText = ""
            self.spokenText = ""
            self.loading = true
            self.currentResponse = Message(content: "", isCurrentUser: false)
            chatModel.current?.messages.append(self.currentResponse!)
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
    
    var header: some View {
        GeometryReader { geometry in
            HStack {
                HStack {
                    Button {
                        chatModel.load()
                        isDrawerOpen.toggle()
                    } label: {
                        Image(systemName: isDrawerOpen ? "xmark": "list.bullet")
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 20, height: 20, alignment: .center)
                            .padding(10).contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer), options: .nonRepeating))
                    }.background(.secondary.opacity(0.2))
                        .cornerRadius(30).padding(.leading, 5).buttonStyle(PlainButtonStyle())
                    Button {
                        withAnimation {
                            self.TTS.toggle()
                        }
                    } label: {
                        Image(systemName: TTS ? "speaker.wave.3.fill": "speaker.slash.fill")
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 20, height: 20, alignment: .center)
                            .padding(10).contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer), options: .nonRepeating))
                    }.background(.secondary.opacity(0.2))
                        .cornerRadius(30).padding(.leading, 10).buttonStyle(PlainButtonStyle())
                    Spacer()
                }.padding(.horizontal, 10).frame(width:  geometry.size.width / 2 - 25 - 10, height: 60)
                Button {
                    withAnimation {
                        isDrawerOpen = false
                        chatModel.add(Conversation())
                        self.inputText = "Who are you?"
                        queryLLM()
                    }
                } label: {
                    Image("Ari-logo")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 40, height: 40, alignment: .center)
                        .cornerRadius(40)
                        .padding(10)
                }.buttonStyle(PlainButtonStyle())
                HStack {
                    Spacer()
                    Button {
                        withAnimation {
                            isDrawerOpen = false
                            stop()
                            chatModel.add(Conversation())
                            bot.history = chatModel.current?.history ?? []
                            self.presentedPrompts = self.pickedPrompts
                        }
                    } label: {
                        Image(systemName: "pencil")
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 20, height: 20, alignment: .center)
                            .padding(10)
                    }.background(.secondary.opacity(0.2))
                        .cornerRadius(30).padding(.trailing, 10).buttonStyle(PlainButtonStyle())
                }.padding(.horizontal, 10).padding(.trailing, 5).frame(width: geometry.size.width / 2 - 25 - 8, height: 50)
            }.frame(height: 60)
        }.padding(0).frame(height: 60)
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottomLeading) {
            VStack {
                header
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack {
                            ForEach(chatModel.current?.messages ?? [], id: \.self) { message in
                                MessageView(currentMessage: message)
                                    .id(message)
                            }
                        }
                        .onReceive(Just(chatModel.current?.messages)) { _ in
                            if !loading {
                                withAnimation {
                                    proxy.scrollTo(chatModel.current?.messages.last, anchor: .top)
                                }
                            }
                        }.onAppear {
                            withAnimation {
                                proxy.scrollTo(chatModel.current?.messages.last, anchor: .bottom)
                            }
                        }
                    }
                    if chatModel.current?.messages.count == 1 && inputText.isEmpty {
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
                                        .cornerRadius(15).buttonStyle(PlainButtonStyle())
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
                        Button {
                            withAnimation {
                                isDrawerOpen = false
                                if loading {
                                    stop()
                                } else {
                                    queryLLM()
                                }
                            }
                        } label: {
                            Image(systemName: loading ? "stop.fill" : "paperplane.fill")
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: 20, height: 20, alignment: .center)
                                .padding(10).contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer), options: .nonRepeating))
                       
                        }.disabled(inputText.isEmpty && !loading)
                            .foregroundColor(.white)
                            .background(.accent)
                            .cornerRadius(30).buttonStyle(PlainButtonStyle())
                    }
                    .padding()
                }
            }
                   VStack {
                       Text("Previous Chats").font(.headline).padding(10).padding(.top, 5)
                       List(chatModel.conversations, id: \.self, selection: $selectedConversation) { conversation in
                           Text(conversation.title)
                               .padding(.vertical, 10)
                               .padding(.trailing, 10)
                               .listRowBackground(Color.clear)
                               .alignmentGuide(.listRowSeparatorTrailing) { d in
                                   250 - 20
                                       }
                               .contextMenu {
                               Button {
                                   withAnimation {
                                       chatModel.remove(conversation)
                                   }
                               } label: {
                                   HStack {
                                       Image(systemName: "trash")
                                       Text("Delete")
                                   }
                               }
                           }
                       }
                       .scrollIndicators(.hidden).listStyle(PlainListStyle())
                           .background(.clear)
                        .scrollContentBackground(.hidden)
                       Button {
                           confirmDelete = true
                       } label: {
                           HStack {
                               Image(systemName: "trash")
                                   .resizable()
                                   .aspectRatio(contentMode: .fit)
                                   .frame(width: 20, height: 20, alignment: .center)
                                   
                               Text("Delete All")
                           }
                           .padding(10)
                       }
                       .foregroundColor(.white)
                       .background(.red)
                       .cornerRadius(30).buttonStyle(PlainButtonStyle())
                       .padding(.bottom, 10)
                       .padding(.top, 5)
                   }
                   .frame(width: 250, height: geometry.size.height - 68)
                   .background(Color.secondarySystemBackground)
                   .roundedCorners(30, corners: [.topRight, .bottomRight])
                   .edgesIgnoringSafeArea(.all)
                   .offset(x: isDrawerOpen ? 0 : -250)
                   .animation(.easeInOut(duration: 0.3), value: isDrawerOpen).transition(
                    .move(edge: .leading))
                   //
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear(perform: {
            self.presentedPrompts = self.pickedPrompts
        })
        .onChange(of: selectedConversation) { oldValue, newValue in
            guard let conversation = newValue else { return }
            withAnimation {
                stop()
                chatModel.select(conversation)
                bot.history = chatModel.current?.history ?? []
                isDrawerOpen = false
                selectedConversation = nil
            }
        }
        .onChange(of: bot.output) { oldValue, newValue in
            
            if bot.output.count > 200 && bot.output.prefix(bot.output.count - 200).contains(bot.output.suffix(200)) {
                stop()
            }
            
            if self.TTS && oldValue.count < newValue.count {
                self.spokenText += String(newValue[oldValue.endIndex...])
                if self.spokenText.count > 100 {
                    speak()
                }
            }
            if let row = chatModel.current?.messages.firstIndex(where: { $0.id == self.currentResponse!.id }) {
                chatModel.current?.messages[row].content = newValue
            }
        }
        .onChange(of: loading) { _, newValue in
            if newValue == false {
                chatModel.current?.history = bot.history
                chatModel.current?.title = (chatModel.current?.messages.count ?? 0) > 1 ? (chatModel.current?.messages[1].content ?? "New Chat") : "New Chat"
                chatModel.update(chatModel.current)
            }
            if self.TTS && newValue == false && self.synthesizer.isSpeaking {
                speak()
            }
        }
        .onChange(of: self.TTS) { _, newValue in
            if newValue == false {
                self.synthesizer.stopSpeaking(at: .immediate)
            }
        }.confirmationDialog("Delete All Conversations?", isPresented: $confirmDelete) {
            Button {
                chatModel.conversations.removeAll()
                chatModel.save()
                isDrawerOpen = false
            } label: {
                Text("Delete Everything").foregroundStyle(.red)
            }
        } message: {
            Text("Are you sure you want to delete all previous conversations? This action cannot be undone")
        }
            
        }
    }
}
