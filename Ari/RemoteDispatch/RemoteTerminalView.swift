//
//  RemoteTerminalView.swift
//  Ari
//
//  iOS UI for the Mac's mirrored terminals: a list of the executor's terminal
//  tabs with liveness, and a full-screen emulator bound to a
//  `RemoteTerminalSession` with a key bar (Esc, Tab, Ctrl, arrows, ⌃C) above
//  the keyboard. See TerminalMirrorSync.swift.
//

import SwiftUI

#if os(iOS)

/// List of terminals on one executor device.
struct RemoteTerminalsSheet: View {
    let executorDeviceID: String
    let deviceName: String
    @ObservedObject private var directory = RemoteTerminalDirectory.shared
    @State private var opened: RemoteTerminalSession?
    @Environment(\.dismiss) private var dismiss

    private var sessions: [RemoteTerminalSession] { directory.sessions(on: executorDeviceID) }

    var body: some View {
        NavigationStack {
            Group {
                if sessions.isEmpty {
                    ContentUnavailableView {
                        Label("No Terminals", systemImage: "terminal")
                    } description: {
                        Text("Open a terminal tab in the Code Session sidebar on \(deviceName), with “Mirror terminals to my other devices” turned on in its Code Session settings.")
                    } actions: {
                        Button("Refresh") { directory.requestAllSnapshots() }
                    }
                } else {
                    List(sessions) { session in
                        RemoteTerminalRow(session: session)
                            .contentShape(Rectangle())
                            .onTapGesture { opened = session }
                    }
                }
            }
            .navigationTitle("Terminals — \(deviceName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { directory.requestAllSnapshots() } label: { Image(systemName: "arrow.clockwise") }
                }
            }
            .onAppear {
                directory.startMonitoring(executorDeviceID: executorDeviceID)
            }
            .fullScreenCover(item: $opened) { session in
                RemoteTerminalScreen(session: session)
            }
        }
    }
}

private struct RemoteTerminalRow: View {
    @ObservedObject var session: RemoteTerminalSession

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "terminal")
                .foregroundColor(session.isAlive ? .cyan : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.displayTitle)
                    .font(.body)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Circle()
                        .fill(session.isAlive ? Color.green : Color.gray.opacity(0.5))
                        .frame(width: 6, height: 6)
                    Text(session.isAlive ? "Running" : "Ended")
                    Text("\(session.cols)×\(session.rows)")
                        .font(.caption2.monospaced())
                    if !session.cwd.isEmpty {
                        Text(session.cwd)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
    }
}

/// Full-screen emulator for one mirrored terminal.
struct RemoteTerminalScreen: View {
    @ObservedObject var session: RemoteTerminalSession
    @Environment(\.dismiss) private var dismiss
    @State private var ctrlArmed = false

    var body: some View {
        VStack(spacing: 0) {
            header
            TerminalEmulatorView(stream: session)
                .background(Color(white: 0.07))
                .ignoresSafeArea(.keyboard, edges: .bottom)
            keyBar
        }
        .background(Color(white: 0.07).ignoresSafeArea())
        .onAppear { session.requestResync(reason: "open") }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 36, height: 36)
            }
            Circle()
                .fill(session.isAlive ? Color.green : Color.gray.opacity(0.5))
                .frame(width: 7, height: 7)
            Text(session.displayTitle)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
            if session.isResyncing {
                ProgressView().controlSize(.mini)
            }
            Spacer()
            Text("\(session.cols)×\(session.rows)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(.secondary)
            Button { session.requestResync(reason: "manual") } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 36, height: 36)
            }
        }
        .foregroundColor(.white)
        .padding(.horizontal, 8)
        .padding(.top, 4)
        .background(Color.black.opacity(0.35))
    }

    private var keyBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                keyButton("esc") { send(key: "escape") }
                keyButton("tab") { send(key: "tab") }
                keyButton("ctrl", highlighted: ctrlArmed) { ctrlArmed.toggle() }
                keyButton("⌃C") { send(key: "ctrl-c") }
                keyButton("⌃D") { send(key: "ctrl-d") }
                keyButton("⌃Z") { send(key: "ctrl-z") }
                keyButton("←") { send(key: "left") }
                keyButton("↑") { send(key: "up") }
                keyButton("↓") { send(key: "down") }
                keyButton("→") { send(key: "right") }
                keyButton("home") { send(key: "home") }
                keyButton("end") { send(key: "end") }
                keyButton("pgup") { send(key: "pageup") }
                keyButton("pgdn") { send(key: "pagedown") }
                keyButton("|") { session.write(Data("|".utf8)) }
                keyButton("~") { session.write(Data("~".utf8)) }
                keyButton("-") { session.write(Data("-".utf8)) }
                keyButton("/") { session.write(Data("/".utf8)) }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .background(Color.black.opacity(0.5))
    }

    /// With Ctrl armed, the next letter key goes out as a control code.
    private func send(key: String) {
        session.sendKey(key)
        ctrlArmed = false
    }

    private func keyButton(_ label: String, highlighted: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundColor(highlighted ? .black : .white)
                .frame(minWidth: 40, minHeight: 34)
                .padding(.horizontal, 6)
                .background(RoundedRectangle(cornerRadius: 7).fill(highlighted ? Color.cyan : Color.white.opacity(0.14)))
        }
        .buttonStyle(.plain)
    }
}

#endif
