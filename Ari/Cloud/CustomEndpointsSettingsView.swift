//
//  CustomEndpointsSettingsView.swift
//  Ari
//
//  Manages the list of OpenAI-compatible endpoints. Shared by the iOS and macOS
//  settings panes — the two panes had duplicated the single-endpoint form, and
//  duplicating a repeater with add/remove on top of that is how they drift.
//

import SwiftUI

struct CustomEndpointsSettingsView: View {
    @State private var endpoints: [CustomEndpoint] = []
    @State private var validating: Set<String> = []
    @State private var results: [String: String] = [:]
    @State private var failures: [String: String] = [:]
    @State private var revealedKeys: Set<String> = []
    @State private var keyDrafts: [String: String] = [:]

    @AppStorage(CustomEndpointSettings.selectedModelKey) private var selectedModel = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Point Ari at any server that speaks the OpenAI API — LM Studio, vLLM, llama.cpp, LiteLLM, LocalAI, Jan, or your own gateway. Add as many as you like; each appears as its own group in the model picker.")
                .font(.caption)
                .foregroundColor(.secondary)

            ForEach($endpoints) { $endpoint in
                endpointCard($endpoint)
            }

            Button(action: addEndpoint) {
                HStack {
                    Image(systemName: "plus.circle.fill")
                    Text(endpoints.isEmpty ? "Add an endpoint" : "Add another endpoint")
                    Spacer()
                }
                .foregroundColor(.accentColor)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .onAppear(perform: load)
    }

    @ViewBuilder
    private func endpointCard(_ endpoint: Binding<CustomEndpoint>) -> some View {
        let id = endpoint.wrappedValue.id
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "server.rack")
                    .foregroundColor(.purple)
                Text(endpoint.wrappedValue.displayName)
                    .font(.headline)
                Spacer()
                Button(role: .destructive) {
                    remove(id: id)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.plain)
                .foregroundColor(.red)
            }

            TextField("Name (optional, e.g. Mac Studio)", text: endpoint.label)
                .textFieldStyle(.roundedBorder)
                #if os(iOS)
                .autocapitalization(.none)
                #endif
                .disableAutocorrection(true)
                .onChange(of: endpoint.wrappedValue.label) { _, _ in persist(endpoint.wrappedValue) }

            TextField("http://192.168.1.42:1234/v1", text: endpoint.baseURL)
                .textFieldStyle(.roundedBorder)
                #if os(iOS)
                .autocapitalization(.none)
                .keyboardType(.URL)
                #endif
                .disableAutocorrection(true)
                .onChange(of: endpoint.wrappedValue.baseURL) { _, _ in persist(endpoint.wrappedValue) }

            HStack {
                Image(systemName: "key.fill")
                    .foregroundColor(.purple)
                if revealedKeys.contains(id) {
                    TextField("API key (optional)", text: keyBinding(for: id))
                        .textFieldStyle(.roundedBorder)
                        #if os(iOS)
                        .autocapitalization(.none)
                        #endif
                        .disableAutocorrection(true)
                } else {
                    SecureField("API key (optional)", text: keyBinding(for: id))
                        .textFieldStyle(.roundedBorder)
                }
                Button {
                    if revealedKeys.contains(id) { revealedKeys.remove(id) } else { revealedKeys.insert(id) }
                } label: {
                    Image(systemName: revealedKeys.contains(id) ? "eye.slash" : "eye")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }

            Toggle("Native tool calling", isOn: endpoint.nativeTools)
                .font(.subheadline)
                .onChange(of: endpoint.wrappedValue.nativeTools) { _, _ in persist(endpoint.wrappedValue) }

            if validating.contains(id) {
                HStack {
                    ProgressView().scaleEffect(0.8)
                    Text("Checking connection…").font(.caption).foregroundColor(.secondary)
                }
            } else if let ok = results[id] {
                Label(ok, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundColor(.green)
                if let root = OpenAICompatibleURL.apiRoot(from: endpoint.wrappedValue.baseURL) {
                    ThisMacLoopbackNote(urlString: root.absoluteString)
                }
            } else if let err = failures[id] {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundColor(.red)
            }

            Button {
                Task { await validate(id: id) }
            } label: {
                HStack {
                    Image(systemName: "arrow.clockwise")
                    Text("Validate Connection")
                    Spacer()
                }
                .foregroundColor(.accentColor)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !endpoint.wrappedValue.cachedModels.isEmpty {
                Picker("Model", selection: $selectedModel) {
                    ForEach(endpoint.wrappedValue.cachedModels, id: \.self) { model in
                        Text(model)
                            .tag(CustomEndpointRegistry.composedID(endpointID: id, model: model))
                    }
                }
                #if os(iOS)
                .pickerStyle(.menu)
                #endif
            }

            if !endpoint.wrappedValue.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let isPrivate = endpoint.wrappedValue.isPrivate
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
        .padding(10)
        #if os(macOS)
        .background(Color(NSColor.underPageBackgroundColor))
        #endif
        .cornerRadius(8)
    }

    // MARK: - Actions

    private func load() {
        CustomEndpointRegistry.migrateSingleEndpointIfNeeded()
        endpoints = CustomEndpointRegistry.endpoints
        for endpoint in endpoints {
            keyDrafts[endpoint.id] = CustomEndpointRegistry.apiKey(for: endpoint) ?? ""
        }
    }

    private func addEndpoint() {
        let created = CustomEndpoint(baseURL: "")
        CustomEndpointRegistry.upsert(created)
        endpoints = CustomEndpointRegistry.endpoints
        keyDrafts[created.id] = ""
    }

    private func remove(id: String) {
        CustomEndpointRegistry.remove(id: id)
        endpoints = CustomEndpointRegistry.endpoints
        keyDrafts[id] = nil
        results[id] = nil
        failures[id] = nil
    }

    private func persist(_ endpoint: CustomEndpoint) {
        // A server change drops the saved key (it belongs to the old server); clear the field too.
        if CustomEndpointRegistry.upsert(endpoint) { keyDrafts[endpoint.id] = "" }
    }

    private func keyBinding(for id: String) -> Binding<String> {
        Binding(
            get: { keyDrafts[id] ?? "" },
            set: { newValue in
                keyDrafts[id] = newValue
                if let endpoint = CustomEndpointRegistry.endpoint(withID: id) {
                    CustomEndpointRegistry.setAPIKey(newValue, for: endpoint)
                }
            }
        )
    }

    private func validate(id: String) async {
        guard let endpoint = CustomEndpointRegistry.endpoint(withID: id) else { return }
        validating.insert(id)
        results[id] = nil
        failures[id] = nil

        let outcome: Result<[String], Error>
        do {
            // Off the main actor — Keychain read plus network.
            let found = try await Task.detached(priority: .userInitiated) {
                try await CloudModelClient().fetchOpenAICompatibleModelsThrowing(
                    baseURL: endpoint.baseURL,
                    apiKey: CustomEndpointRegistry.apiKey(for: endpoint)
                )
            }.value
            outcome = .success(found)
        } catch {
            outcome = .failure(error)
        }

        validating.remove(id)
        switch outcome {
        case .success(let models):
            var updated = endpoint
            updated.cachedModels = models
            CustomEndpointRegistry.upsert(updated)
            endpoints = CustomEndpointRegistry.endpoints
            results[id] = models.isEmpty
                ? "Connected — no models loaded. Load one on the server, then validate again."
                : "Connected — \(models.count) models available"
            if let first = models.first,
               CustomEndpointRegistry.resolve(selectedModel) == nil {
                selectedModel = CustomEndpointRegistry.composedID(endpointID: id, model: first)
            }
        case .failure(let error):
            failures[id] = error.localizedDescription
        }
    }
}
