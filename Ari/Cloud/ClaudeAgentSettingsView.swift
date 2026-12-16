//
//  ClaudeAgentSettingsView.swift
//  Ari
//
//  Setup + status for the Claude Agent provider. macOS only — the provider
//  runs a local CLI, which iOS has no mechanism for.
//

import SwiftUI

#if os(macOS)

struct ClaudeAgentSettingsSection: View {
    @StateObject private var cli = ClaudeCodeCLI.shared
    @State private var isInstalling = false
    @State private var installError: String?
    @State private var helperInstalled = ClaudeCodeCLI.isHelperInstalled

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            statusRow

            if let probe = cli.probe {
                detailGrid(probe)
            }

            if let message = installError ?? cli.probeError {
                Text(message)
                    .font(.caption)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button(helperInstalled ? "Reinstall Helper" : "Set Up…") {
                    Task { await install() }
                }
                .disabled(isInstalling)

                Button("Check Again") {
                    Task { await cli.refreshProbe() }
                }
                .disabled(isInstalling || cli.isProbing || !helperInstalled)

                if cli.isProbing || isInstalling {
                    ProgressView().controlSize(.small)
                }

                Spacer()
            }

            if cli.probe?.loggedIn == false {
                signInHint
            }

            Text("Turns run in Claude Code's own session store on this Mac (~/.claude), and Ari never sees your Claude credentials. Nothing is installed for you — if Claude Code is missing, install it yourself and check again.")
                .font(.caption2)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task {
            helperInstalled = ClaudeCodeCLI.isHelperInstalled
            if helperInstalled && cli.probe == nil {
                await cli.refreshProbe()
            }
        }
    }

    private var statusRow: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(statusText)
                .font(.subheadline)
            Spacer()
        }
    }

    private var statusColor: Color {
        guard helperInstalled else { return .secondary }
        guard let probe = cli.probe else { return .orange }
        if !probe.loggedIn { return .orange }
        return probe.usesSubscription ? .green : .purple
    }

    private var statusText: String {
        guard helperInstalled else { return "Not set up" }
        guard let probe = cli.probe else {
            return cli.isProbing ? "Checking…" : "Claude Code not found"
        }
        if !probe.loggedIn { return "Claude Code found, but not signed in" }
        return probe.usesSubscription
            ? "Ready — running on your Claude subscription"
            : "Ready — but signed in with an API key, so turns are metered"
    }

    @ViewBuilder
    private func detailGrid(_ probe: ClaudeCLIProbe) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            detailRow("Version", probe.shortVersion.isEmpty ? "unknown" : probe.shortVersion)
            detailRow("Binary", probe.binaryPath)
            detailRow("Auth", probe.authMethod)
        }
        .font(.caption)
        .foregroundColor(.secondary)
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(label)
                .frame(width: 54, alignment: .leading)
            Text(value)
                .textSelection(.enabled)
                .lineLimit(2)
                .truncationMode(.middle)
        }
    }

    private var signInHint: some View {
        HStack(spacing: 8) {
            Text("Run `claude auth login` in Terminal to sign in.")
                .font(.caption)
                .foregroundColor(.secondary)
            Button("Copy Command") {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString("claude auth login", forType: .string)
            }
            .buttonStyle(.link)
            .font(.caption)
            Spacer()
        }
    }

    private func install() async {
        isInstalling = true
        installError = nil
        defer { isInstalling = false }
        do {
            try await ClaudeCodeCLI.installHelper()
            helperInstalled = ClaudeCodeCLI.isHelperInstalled
            await cli.refreshProbe()
        } catch is CancellationError {
            // User dismissed the panel — not an error worth shouting about.
        } catch {
            installError = error.localizedDescription
        }
    }
}

#endif
