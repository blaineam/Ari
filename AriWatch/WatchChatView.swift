//
//  WatchChatView.swift
//  AriWatch
//
//  Thin chat remote: transcript of streamed assistant bubbles, a text
//  field (system dictation/scribble come free on watchOS), a speak-replies
//  toggle, and a "Continue on iPhone" handoff for long answers.
//

import SwiftUI

struct WatchChatView: View {
    @EnvironmentObject private var client: WatchSessionClient
    @State private var draft = ""
    @FocusState private var inputFocused: Bool

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if client.messages.isEmpty {
                        emptyState
                    }
                    ForEach(client.messages) { message in
                        bubble(for: message)
                            .id(message.id)
                    }
                    inputRow
                        .id("input")
                }
            }
            .onChange(of: client.messages) { _, _ in
                if let last = client.messages.last {
                    withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
        .navigationTitle("Ari")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    if client.speakReplies { client.stopSpeaking() }
                    client.speakReplies.toggle()
                } label: {
                    Image(systemName: client.speakReplies ? "speaker.wave.2.fill" : "speaker.slash")
                }
                .accessibilityLabel(client.speakReplies ? "Disable spoken replies" : "Enable spoken replies")
            }
        }
        // "Ask Ari" complication tap → deep-launch straight into input.
        .onOpenURL { url in
            if url.absoluteString == "ari://ask" {
                inputFocused = true
            }
        }
        // Continue on iPhone: advertise the Watch conversation via Handoff
        // whenever an answer has landed in it.
        .userActivity(
            WatchRelayActivity.continueOnPhone,
            isActive: client.conversationID != nil
        ) { activity in
            activity.title = "Continue with Ari on iPhone"
            activity.userInfo = [
                WatchRelayActivity.conversationIDKey: client.conversationID?.uuidString ?? ""
            ]
            activity.isEligibleForHandoff = true
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Ask Ari")
                .font(.headline)
            Text(client.isPhoneReachable
                 ? "Your question runs on your iPhone with Ari's current model."
                 : "iPhone unreachable — questions will be queued.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.bottom, 4)
    }

    private var inputRow: some View {
        HStack(spacing: 4) {
            TextField("Ask Ari…", text: $draft)
                .focused($inputFocused)
                .onSubmit(sendDraft)
            Button(action: sendDraft) {
                Image(systemName: "arrow.up.circle.fill")
                    .foregroundStyle(.blue)
            }
            .buttonStyle(.plain)
            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityLabel("Send")
        }
        .padding(.top, 4)
    }

    private func sendDraft() {
        let prompt = draft
        draft = ""
        client.send(prompt: prompt)
    }

    @ViewBuilder
    private func bubble(for message: WatchChatMessage) -> some View {
        switch message.kind {
        case .user:
            HStack {
                Spacer(minLength: 12)
                Text(message.text)
                    .font(.footnote)
                    .padding(6)
                    .background(.blue.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            }
        case .assistant:
            VStack(alignment: .leading, spacing: 2) {
                Text(message.text.isEmpty && message.isPending ? "…" : message.text)
                    .font(.footnote)
                    .foregroundStyle(message.isError ? .red : .primary)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.gray.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
                if let model = message.modelName, !message.isError {
                    Text(model)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                // Timed-out question → clear retry state, never an
                // infinite spinner.
                if message.retryPrompt != nil {
                    Button {
                        client.retry(messageID: message.id)
                    } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                            .font(.footnote.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .tint(.blue)
                }
            }
        case .status:
            Text(message.text)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }
}
