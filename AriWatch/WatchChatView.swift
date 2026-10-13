//
//  WatchChatView.swift
//  AriWatch
//
//  Thin chat remote: transcript of streamed assistant bubbles, a text
//  field (system dictation/scribble come free on watchOS), a speak-replies
//  toggle, and a "Continue on iPhone" handoff for long answers.
//

import SwiftUI
#if ARI_UNIT_TESTS
// Only true when this file is compiled into the unit-test bundle (the watch
// target has no Ari module); there the shared relay types come from the app.
@preconcurrency @testable import Ari
#endif

struct WatchChatView: View {
    @EnvironmentObject private var client: WatchSessionClient
    @State private var draft = ""
    @State private var showModelPicker = false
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
            // Per-request model picker: lists the chat models enabled on
            // the phone; "Automatic" = the phone's current selection.
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    client.refreshAvailableModels()
                    showModelPicker = true
                } label: {
                    Image(systemName: "brain")
                }
                .accessibilityLabel("Choose model")
            }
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
        .sheet(isPresented: $showModelPicker) {
            modelPickerSheet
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

    /// Tiny-screen model list: Automatic (the phone's current model) plus
    /// every chat model enabled on the phone. Selection is sticky for the
    /// session and rides each request to the relay.
    private var modelPickerSheet: some View {
        List {
            Button {
                client.selectedModelID = nil
                showModelPicker = false
            } label: {
                modelRow(
                    title: "Automatic",
                    subtitle: defaultModelName,
                    selected: client.selectedModelID == nil
                )
            }
            ForEach(client.availableModels) { model in
                Button {
                    client.selectedModelID = model.id
                    showModelPicker = false
                } label: {
                    modelRow(title: model.displayName, subtitle: nil,
                             selected: client.selectedModelID == model.id)
                }
            }
            if client.availableModels.isEmpty {
                Text(client.isPhoneReachable
                     ? "Loading models from iPhone…"
                     : "iPhone unreachable — Ari answers with its current model.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Model")
    }

    private var defaultModelName: String? {
        client.defaultModelID.flatMap { id in
            client.availableModels.first(where: { $0.id == id })?.displayName
        }
    }

    private func modelRow(title: String, subtitle: String?, selected: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.footnote)
                    .lineLimit(2)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if selected {
                Image(systemName: "checkmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.blue)
            }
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

    /// Composer (USER QA build 558): completing text entry STAGES the text
    /// in the field — it is sent ONLY by the explicit send button, so the
    /// model picker is usable before sending. (Pre-558 the text field's
    /// onSubmit sent immediately, making the picker unreachable fluff.)
    /// Image generation from the watch was removed in build 562.
    private var inputRow: some View {
        HStack(spacing: 4) {
            TextField("Ask Ari…", text: $draft)
                .focused($inputFocused)
                // Deliberately no send here: dismissing text entry stages
                // the draft; the user reviews/edits and taps send.
                .onSubmit {}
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
