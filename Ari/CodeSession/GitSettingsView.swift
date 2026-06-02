//
//  GitSettingsView.swift
//  Ari
//
//  Settings sheet for the in-app git tooling:
//    - identity (name + email) used for `git_commit` author/committer
//    - per-host Personal Access Tokens for HTTPS push/pull/fetch
//    - hostname for adding new tokens
//
//  The list of stored hosts is bumped via `GitCredentialStore.changeToken`
//  since the Keychain has no change notification.
//

import SwiftUI

struct GitSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var identity = GitIdentityStore.shared
    @ObservedObject private var creds = GitCredentialStore.shared

    @State private var newTokenHost: String = ""
    @State private var newTokenValue: String = ""
    @State private var addError: String?
    @State private var hostToDelete: String?
    @State private var showingDeleteConfirm = false

    var body: some View {
        #if os(macOS)
        macOSBody
        #else
        iOSBody
        #endif
    }

    // MARK: - macOS

    #if os(macOS)
    private var macOSBody: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "gearshape.fill")
                Text("Git Settings")
                    .font(.title2)
                    .fontWeight(.semibold)
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
            .background(Color(NSColor.windowBackgroundColor))

            Divider()

            ScrollView {
                VStack(spacing: 16) {
                    identitySection
                    tokensSection
                }
                .padding()
            }
        }
        .frame(minWidth: 540, idealWidth: 620, minHeight: 480, idealHeight: 600)
        .confirmationDialog(
            "Remove token for \(hostToDelete ?? "")?",
            isPresented: $showingDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                if let host = hostToDelete { deleteToken(host: host) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
    #endif

    // MARK: - iOS

    #if os(iOS)
    private var iOSBody: some View {
        NavigationStack {
            Form {
                identitySectionForm
                tokensSectionForm
            }
            .navigationTitle("Git Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog(
                "Remove token for \(hostToDelete ?? "")?",
                isPresented: $showingDeleteConfirm,
                titleVisibility: .visible
            ) {
                Button("Remove", role: .destructive) {
                    if let host = hostToDelete { deleteToken(host: host) }
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }
    #endif

    // MARK: - Shared sections (used inside macOS GroupBoxes + iOS Form sections)

    #if os(macOS)
    private var identitySection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label("Identity", systemImage: "person.crop.circle")
                    .font(.headline)
                Text("Used as the author + committer on every `git_commit` Ari makes.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                identityFields
                identityStatus
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var tokensSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label("Personal Access Tokens", systemImage: "key.fill")
                    .font(.headline)
                Text("Stored per host in the device-local Keychain. Used to authenticate HTTPS push / pull / fetch. SSH key support comes from libgit2's default credential discovery — the ssh-agent or `~/.ssh/id_*` keys on macOS.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                addTokenFields
                if let err = addError {
                    Text(err).font(.caption2).foregroundColor(.red)
                }

                if creds.storedHosts().isEmpty {
                    Text("No tokens stored yet.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.top, 4)
                } else {
                    ForEach(creds.storedHosts(), id: \.self) { host in
                        HStack(spacing: 8) {
                            Image(systemName: hostIcon(host))
                                .foregroundColor(.accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(host).font(.system(.body, design: .monospaced))
                                Text(GitHostKind.detect(host: host).displayName)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                hostToDelete = host
                                showingDeleteConfirm = true
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Remove token")
                        }
                        .padding(.vertical, 4)
                    }
                    .id(creds.changeToken)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    #endif

    #if os(iOS)
    private var identitySectionForm: some View {
        Section {
            identityFields
            identityStatus
        } header: {
            Text("Identity")
        } footer: {
            Text("Used as the author + committer on every `git_commit` Ari makes.")
        }
    }

    private var tokensSectionForm: some View {
        Section {
            addTokenFields
            if let err = addError {
                Text(err).font(.caption).foregroundColor(.red)
            }
            if creds.storedHosts().isEmpty {
                Text("No tokens stored yet.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                ForEach(creds.storedHosts(), id: \.self) { host in
                    HStack(spacing: 8) {
                        Image(systemName: hostIcon(host))
                            .foregroundColor(.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(host)
                            Text(GitHostKind.detect(host: host).displayName)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            hostToDelete = host
                            showingDeleteConfirm = true
                        } label: {
                            Label("Remove", systemImage: "trash")
                        }
                    }
                }
                .id(creds.changeToken)
            }
        } header: {
            Text("Personal Access Tokens")
        } footer: {
            Text("Stored per host in the device-local Keychain. Used for HTTPS push / pull / fetch. SSH keys on iOS need an HTTPS alternative — no agent.")
        }
    }
    #endif

    // MARK: - Field building blocks (platform-agnostic)

    @ViewBuilder
    private var identityFields: some View {
        TextField("Your Name", text: $identity.name)
            #if os(iOS)
            .textInputAutocapitalization(.words)
            .autocorrectionDisabled(true)
            #endif
        TextField("you@example.com", text: $identity.email)
            #if os(iOS)
            .keyboardType(.emailAddress)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled(true)
            #endif
            .disableAutocorrection(true)
    }

    @ViewBuilder
    private var identityStatus: some View {
        if identity.isComplete {
            Label("Identity ready", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundColor(.green)
        } else {
            Label("Set name + email to enable `git_commit`", systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundColor(.orange)
        }
    }

    @ViewBuilder
    private var addTokenFields: some View {
        VStack(spacing: 6) {
            TextField("Host (e.g. github.com)", text: $newTokenHost)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .keyboardType(.URL)
                #endif
                .disableAutocorrection(true)
            SecureField("Personal access token", text: $newTokenValue)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                #endif
                .disableAutocorrection(true)
            HStack {
                Spacer()
                Button("Save Token", action: addToken)
                    .disabled(newTokenHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              newTokenValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    // MARK: - Helpers

    private func addToken() {
        let host = newTokenHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let token = newTokenValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, !token.isEmpty else { return }
        do {
            try creds.setToken(token, host: host)
            newTokenHost = ""
            newTokenValue = ""
            addError = nil
        } catch {
            addError = error.localizedDescription
        }
    }

    private func deleteToken(host: String) {
        do { try creds.deleteToken(host: host) } catch { addError = error.localizedDescription }
        hostToDelete = nil
    }

    private func hostIcon(_ host: String) -> String {
        switch GitHostKind.detect(host: host) {
        case .github: return "logo.github"  // SF Symbols falls back gracefully if not available
        case .gitlab, .bitbucket, .gitea: return "globe"
        case .other: return "server.rack"
        }
    }
}
