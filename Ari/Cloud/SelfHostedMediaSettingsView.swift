//
//  SelfHostedMediaSettingsView.swift
//  Ari
//
//  Settings cards for the two self-hosted media servers, ComfyUI and LocalAI.
//  Shared by the iOS and macOS settings panes.
//

import SwiftUI
import UniformTypeIdentifiers

/// Where the step-by-step guide for turning a spare GPU into an AI server lives.
enum SelfHostedGuide {
    static let url = URL(string: "https://wemiller.com/apps/ari-helper/home-ai-server/")!
}

struct SelfHostedGuideLink: View {
    var body: some View {
        Link(destination: SelfHostedGuide.url) {
            HStack {
                Image(systemName: "book.fill")
                Text("Set up a spare GPU as your own AI server")
                Spacer()
                Image(systemName: "arrow.up.right.square")
            }
            .font(.caption)
            .contentShape(Rectangle())
        }
    }
}

private struct ServerCheckStatus: View {
    let checking: Bool
    let success: String?
    let failure: String?

    var body: some View {
        if checking {
            HStack {
                ProgressView().scaleEffect(0.8)
                Text("Checking connection…").font(.caption).foregroundColor(.secondary)
            }
        } else if let success {
            Label(success, systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundColor(.green)
        } else if let failure {
            Label(failure, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundColor(.red)
        }
    }
}

private struct FortressNote: View {
    let isPrivate: Bool
    var body: some View {
        Label(
            isPrivate
                ? "On your own network — allowed under Fortress Mode."
                : "Off your own network — treated as a third party and blocked under Fortress Mode.",
            systemImage: isPrivate ? "lock.shield.fill" : "exclamationmark.shield.fill"
        )
        .font(.caption)
        .foregroundColor(isPrivate ? .green : .orange)
    }
}

private struct ServerTokenField: View {
    let placeholder: LocalizedStringKey
    @Binding var text: String
    @State private var revealed = false

    var body: some View {
        HStack {
            Image(systemName: "key.fill").foregroundColor(.secondary).frame(width: 20)
            if revealed {
                TextField(placeholder, text: $text)
                    .textFieldStyle(.roundedBorder)
                    #if os(iOS)
                    .autocapitalization(.none)
                    #endif
                    .disableAutocorrection(true)
            } else {
                SecureField(placeholder, text: $text)
                    .textFieldStyle(.roundedBorder)
            }
            Button { revealed.toggle() } label: {
                Image(systemName: revealed ? "eye.slash" : "eye").foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
        }
    }
}

// MARK: - ComfyUI

struct ComfyUISettingsView: View {
    @AppStorage(ComfyUISettings.serverURLKey) private var serverURL = ""
    @AppStorage(ComfyUISettings.selectedModelKey) private var selectedModel = ""
    @AppStorage(ComfyUISettings.freeAfterRunKey) private var freeAfterRun = false
    @AppStorage(ComfyUISettings.shapeKey) private var shape = ""
    @State private var token = ""
    @State private var checkpoints: [String] = []
    @State private var workflows: [ComfyUIWorkflow] = []
    @State private var checking = false
    @State private var success: String?
    @State private var failure: String?

    @State private var importing = false
    @State private var pasting = false
    @State private var draftName = ""
    @State private var draftJSON = ""
    @State private var importError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Make pictures and clips with ComfyUI on a computer you own. Pick a checkpoint for quick pictures, or import a workflow exported with Workflow › Export (API) for video and anything else.")
                .font(.caption)
                .foregroundColor(.secondary)

            HStack {
                Image(systemName: "server.rack").foregroundColor(.orange).frame(width: 20)
                TextField(ComfyUISettings.defaultServerURL, text: $serverURL)
                    .textFieldStyle(.roundedBorder)
                    #if os(iOS)
                    .autocapitalization(.none)
                    .keyboardType(.URL)
                    #endif
                    .disableAutocorrection(true)
            }

            ServerTokenField(placeholder: "Access token (only behind a proxy)", text: $token)
                .onChange(of: token) { _, newValue in
                    let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty {
                        KeychainManager.shared.delete(forKey: ComfyUISettings.tokenKeychainKey)
                    } else {
                        KeychainManager.shared.setString(trimmed, forKey: ComfyUISettings.tokenKeychainKey)
                    }
                }

            ServerCheckStatus(checking: checking, success: success, failure: failure)

            Button { Task { await validate() } } label: {
                HStack {
                    Image(systemName: "arrow.clockwise")
                    Text("Validate Connection")
                    Spacer()
                }
                .foregroundColor(.accentColor)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(checking || serverURL.trimmingCharacters(in: .whitespaces).isEmpty)

            if !checkpoints.isEmpty || !workflows.isEmpty {
                Picker("Model", selection: $selectedModel) {
                    ForEach(workflows) { workflow in
                        Text(workflow.name).tag(ComfyUISettings.workflowPrefix + workflow.id)
                    }
                    ForEach(checkpoints, id: \.self) { checkpoint in
                        Text(ComfyUIURL.prettyFileName(checkpoint)).tag(ComfyUISettings.checkpointPrefix + checkpoint)
                    }
                }
                #if os(iOS)
                .pickerStyle(.menu)
                #endif
            }

            workflowList

            Picker("Shape", selection: $shape) {
                ForEach(ComfyUIShape.allCases) { option in
                    Text(option.label).tag(option.rawValue)
                }
            }
            #if os(iOS)
            .pickerStyle(.menu)
            #endif
            Text("Automatic matches an attached picture and is otherwise square. An imported workflow follows this setting only if it has {{width}} and {{height}}.")
                .font(.caption2)
                .foregroundColor(.secondary)

            Toggle("Free GPU memory after each run", isOn: $freeAfterRun)
                .font(.subheadline)
            Text("Unloads ComfyUI's models when a picture or clip is done, so the graphics card is free for other work. The next run loads them again.")
                .font(.caption2)
                .foregroundColor(.secondary)

            if !serverURL.trimmingCharacters(in: .whitespaces).isEmpty {
                FortressNote(isPrivate: ComfyUISettings.isPrivateEndpoint)
            }

            SelfHostedGuideLink()
        }
        .onAppear(perform: load)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            importFile(result)
        }
        .sheet(isPresented: $pasting) { pasteSheet }
    }

    @ViewBuilder
    private var workflowList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Workflows").font(.subheadline.weight(.semibold))
            if workflows.isEmpty {
                Text("None yet. Put {{prompt}} where the prompt should go — or leave it and Ari will find the sampler's text box. {{negative_prompt}}, {{seed}}, {{width}}, {{height}} and {{image}} work too.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            ForEach(workflows) { workflow in
                HStack {
                    Image(systemName: workflow.producesVideo ? "film" : "photo")
                        .foregroundColor(.secondary)
                    Text(workflow.name).font(.caption)
                    Spacer()
                    Button(role: .destructive) { removeWorkflow(workflow) } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.red)
                }
            }
            HStack(spacing: 16) {
                Button { importing = true } label: {
                    Label("Import workflow file", systemImage: "square.and.arrow.down")
                }
                Button {
                    draftName = ""
                    draftJSON = ""
                    importError = nil
                    pasting = true
                } label: {
                    Label("Paste workflow", systemImage: "doc.on.clipboard")
                }
            }
            .font(.caption)
            .buttonStyle(.plain)
            .foregroundColor(.accentColor)
            if let importError {
                Text(importError).font(.caption).foregroundColor(.red)
            }
        }
    }

    private var pasteSheet: some View {
        NavigationStack {
            Form {
                TextField("Name (e.g. Wan 2.2 clip)", text: $draftName)
                TextEditor(text: $draftJSON)
                    .font(.system(.caption, design: .monospaced))
                    .frame(minHeight: 240)
                if let importError {
                    Text(importError).font(.caption).foregroundColor(.red)
                }
            }
            .navigationTitle("Paste Workflow")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { pasting = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        if addWorkflow(name: draftName, json: draftJSON) { pasting = false }
                    }
                    .disabled(draftJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 420)
        #endif
    }

    // MARK: Actions

    private func load() {
        checkpoints = ComfyUISettings.checkpoints
        workflows = ComfyUISettings.workflows
        token = ComfyUISettings.token ?? ""
    }

    private func validate() async {
        checking = true
        success = nil
        failure = nil
        let url = serverURL
        let tokenValue = token.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            guard let client = ComfyUIClient(serverURL: url, token: tokenValue.isEmpty ? nil : tokenValue) else {
                throw ComfyUIError.invalidURL
            }
            let summary = try await client.fetchSystemSummary()
            let found = try await client.fetchCheckpoints()
            ComfyUISettings.checkpoints = found
            checkpoints = found
            if !ComfyUISettings.allSelections.contains(selectedModel) {
                selectedModel = ComfyUISettings.allSelections.first ?? ""
            }
            success = found.isEmpty
                ? String(localized: "Connected (\(summary)) — no checkpoints yet. Imported workflows still work.")
                : String(localized: "Connected (\(summary)) — \(found.count) checkpoints")
        } catch {
            failure = error.localizedDescription
        }
        checking = false
    }

    private func importFile(_ result: Result<URL, Error>) {
        importError = nil
        switch result {
        case .success(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url), let json = String(data: data, encoding: .utf8) else {
                importError = String(localized: "Couldn't read that file.")
                return
            }
            _ = addWorkflow(name: url.deletingPathExtension().lastPathComponent, json: json)
        case .failure(let error):
            importError = error.localizedDescription
        }
    }

    @discardableResult
    private func addWorkflow(name: String, json: String) -> Bool {
        do {
            try ComfyUIGraph.validateImport(json)
        } catch {
            importError = error.localizedDescription
            return false
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let workflow = ComfyUIWorkflow(
            name: trimmedName.isEmpty ? String(localized: "Workflow \(workflows.count + 1)") : trimmedName,
            json: json)
        var all = ComfyUISettings.workflows
        all.append(workflow)
        ComfyUISettings.workflows = all
        workflows = all
        selectedModel = ComfyUISettings.workflowPrefix + workflow.id
        importError = nil
        return true
    }

    private func removeWorkflow(_ workflow: ComfyUIWorkflow) {
        let all = ComfyUISettings.workflows.filter { $0.id != workflow.id }
        ComfyUISettings.workflows = all
        workflows = all
        if selectedModel == ComfyUISettings.workflowPrefix + workflow.id {
            selectedModel = ComfyUISettings.allSelections.first ?? ""
        }
    }
}

// MARK: - LocalAI

struct LocalAISettingsView: View {
    @AppStorage(LocalAISettings.serverURLKey) private var serverURL = ""
    @AppStorage(LocalAISettings.selectedModelKey) private var selectedModel = ""
    @State private var apiKey = ""
    @State private var models: [String] = []
    @State private var videoModels: Set<String> = []
    @State private var checking = false
    @State private var success: String?
    @State private var failure: String?
    @State private var chatEndpointNote: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Make pictures and clips with LocalAI on a computer you own. Its chat and vision models can join your custom endpoints too.")
                .font(.caption)
                .foregroundColor(.secondary)

            HStack {
                Image(systemName: "server.rack").foregroundColor(.teal).frame(width: 20)
                TextField(LocalAISettings.defaultServerURL, text: $serverURL)
                    .textFieldStyle(.roundedBorder)
                    #if os(iOS)
                    .autocapitalization(.none)
                    .keyboardType(.URL)
                    #endif
                    .disableAutocorrection(true)
            }

            ServerTokenField(placeholder: "API key (optional)", text: $apiKey)
                .onChange(of: apiKey) { _, newValue in
                    let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty {
                        KeychainManager.shared.delete(forKey: LocalAISettings.apiKeyKeychainKey)
                    } else {
                        KeychainManager.shared.setString(trimmed, forKey: LocalAISettings.apiKeyKeychainKey)
                    }
                }

            ServerCheckStatus(checking: checking, success: success, failure: failure)

            Button { Task { await validate() } } label: {
                HStack {
                    Image(systemName: "arrow.clockwise")
                    Text("Validate Connection")
                    Spacer()
                }
                .foregroundColor(.accentColor)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(checking || serverURL.trimmingCharacters(in: .whitespaces).isEmpty)

            if !models.isEmpty {
                Picker("Picture or video model", selection: $selectedModel) {
                    ForEach(models, id: \.self) { model in
                        Text(model).tag(model)
                    }
                }
                #if os(iOS)
                .pickerStyle(.menu)
                #endif

                if !selectedModel.isEmpty {
                    Toggle("This model makes video clips", isOn: Binding(
                        get: { videoModels.contains(selectedModel) },
                        set: { isVideo in
                            if isVideo { videoModels.insert(selectedModel) } else { videoModels.remove(selectedModel) }
                            LocalAISettings.videoModels = videoModels
                        }
                    ))
                    .font(.subheadline)
                }

                Button(action: addChatEndpoint) {
                    HStack {
                        Image(systemName: "bubble.left.and.bubble.right")
                        Text("Use LocalAI's chat models too")
                        Spacer()
                    }
                    .foregroundColor(.accentColor)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if let chatEndpointNote {
                    Text(chatEndpointNote).font(.caption).foregroundColor(.secondary)
                }
            }

            if !serverURL.trimmingCharacters(in: .whitespaces).isEmpty {
                FortressNote(isPrivate: LocalAISettings.isPrivateEndpoint)
            }

            SelfHostedGuideLink()
        }
        .onAppear(perform: load)
    }

    private func load() {
        models = LocalAISettings.cachedModels
        videoModels = LocalAISettings.videoModels
        apiKey = LocalAISettings.apiKey ?? ""
    }

    private func validate() async {
        checking = true
        success = nil
        failure = nil
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            guard let client = LocalAIClient(serverURL: serverURL, apiKey: key.isEmpty ? nil : key) else {
                throw LocalAIError.invalidURL
            }
            let found = try await client.fetchModels()
            // Seed the video flag for models seen for the first time.
            let previouslySeen = Set(LocalAISettings.cachedModels)
            for model in found where !previouslySeen.contains(model) && LocalAISettings.nameSuggestsVideo(model) {
                videoModels.insert(model)
            }
            LocalAISettings.videoModels = videoModels
            LocalAISettings.cachedModels = found
            models = found
            if !found.contains(selectedModel) { selectedModel = found.first ?? "" }
            success = found.isEmpty
                ? String(localized: "Connected — no models installed yet. Install one from LocalAI's gallery, then validate again.")
                : String(localized: "Connected — \(found.count) models available")
        } catch {
            failure = error.localizedDescription
        }
        checking = false
    }

    /// Registers this server as an OpenAI-Compatible endpoint so its chat and
    /// vision models show up in the picker, carrying the same API key.
    private func addChatEndpoint() {
        guard let base = LocalAISettings.chatBaseURL else { return }
        CustomEndpointRegistry.migrateSingleEndpointIfNeeded()
        if let existing = CustomEndpointRegistry.endpoints.first(where: {
            OpenAICompatibleURL.apiRoot(from: $0.baseURL)?.absoluteString == OpenAICompatibleURL.apiRoot(from: base)?.absoluteString
        }) {
            chatEndpointNote = String(localized: "Already in your custom endpoints as \(existing.displayName).")
            return
        }
        let endpoint = CustomEndpoint(label: "LocalAI", baseURL: base, nativeTools: true, cachedModels: models)
        CustomEndpointRegistry.upsert(endpoint)
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty { CustomEndpointRegistry.setAPIKey(key, for: endpoint) }
        chatEndpointNote = String(localized: "Added to Custom Endpoints. Its chat models are in the model picker now.")
    }
}

// MARK: - Wake-on-LAN

#if os(macOS)
struct ServerWakeSettingsView: View {
    @AppStorage(ServerWakeSettings.macAddressKey) private var macAddress = ""
    @State private var sent = false

    private var entry: String { macAddress.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var address: [UInt8]? { MagicPacket.hardwareAddress(entry) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("If your ComfyUI, LocalAI or Ollama server doesn't answer when you send it work, Ari can wake the computer it runs on and wait up to 90 seconds. Enter the hardware (MAC) address of that computer's network adapter. The computer must be set up to wake from the network, and this Mac must be on the same one.")
                .font(.caption)
                .foregroundColor(.secondary)

            HStack {
                Image(systemName: "powersleep").foregroundColor(.indigo).frame(width: 20)
                TextField("AA:BB:CC:DD:EE:FF", text: $macAddress)
                    .textFieldStyle(.roundedBorder)
                    .disableAutocorrection(true)
                    .onChange(of: macAddress) { _, _ in sent = false }
            }

            if !entry.isEmpty && address == nil {
                Label("That isn't a hardware address. It has twelve digits and letters A to F.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundColor(.red)
            } else if sent {
                Label("Wake signal sent.", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundColor(.green)
            }

            Button {
                guard let address else { return }
                sent = MagicPacket.broadcast(MagicPacket.packet(for: address))
            } label: {
                HStack {
                    Image(systemName: "power")
                    Text("Send Wake Signal")
                    Spacer()
                }
                .foregroundColor(.accentColor)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(address == nil)

            SelfHostedGuideLink()
        }
    }
}
#endif
