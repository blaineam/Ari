//
//  CodeSessionSidebarModel.swift
//  Ari
//
//  Tabbed Code Session sidebar: one main section at a time (Browser / Terminal /
//  Activity), with multi-tab browsers and multi-session terminals.
//

import Foundation
import SwiftUI
import Combine
#if os(macOS)
import AppKit
#endif

// MARK: - Main section

enum CodeSessionSidebarSection: String, CaseIterable, Identifiable {
    case browser
    case terminal
    case activity

    var id: String { rawValue }

    var title: String {
        switch self {
        case .browser: return "Browser"
        case .terminal: return "Terminal"
        case .activity: return "Activity"
        }
    }

    var icon: String {
        switch self {
        case .browser: return "safari"
        case .terminal: return "terminal"
        case .activity: return "list.bullet.rectangle"
        }
    }

    var accent: Color {
        switch self {
        case .browser: return .accentColor
        case .terminal: return .green
        case .activity: return .purple
        }
    }
}

// MARK: - Browser multi-tab

@MainActor
final class BrowserTabItem: ObservableObject, Identifiable {
    let id: UUID
    let manager: SandboxedBrowserManager
    @Published var title: String
    /// Address bar draft for this tab.
    @Published var addressDraft: String = ""

    private var cancellables = Set<AnyCancellable>()

    /// Primary tab wraps agent-facing shared manager.
    init(primary: Bool) {
        self.id = primary ? UUID(uuidString: "00000000-0000-0000-0000-00000000B001")! : UUID()
        self.manager = primary ? .shared : SandboxedBrowserManager(secondaryTab: true)
        self.title = primary ? "Browser" : "New Tab"
        self.addressDraft = manager.currentURL
        manager.objectWillChange.sink { [weak self] _ in
            guard let self else { return }
            self.syncTitle()
            self.objectWillChange.send()
            // Bubble so tab strip titles refresh in the parent store
            BrowserTabStore.shared.objectWillChange.send()
        }.store(in: &cancellables)
    }

    private func syncTitle() {
        let t = manager.pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty {
            title = String(t.prefix(28))
        } else if let host = URL(string: manager.currentURL)?.host, !host.isEmpty {
            title = host
        }
        // Keep address bar in sync when the page navigates (unless user is mid-edit)
        let cur = manager.currentURL
        if !cur.isEmpty, addressDraft.isEmpty || addressDraft == cur || addressDraft == title {
            addressDraft = cur
        }
    }
}

@MainActor
final class BrowserTabStore: ObservableObject {
    static let shared = BrowserTabStore()

    @Published private(set) var tabs: [BrowserTabItem] = []
    @Published var selectedID: UUID?

    var selected: BrowserTabItem? {
        tabs.first { $0.id == selectedID } ?? tabs.first
    }

    private init() {
        let primary = BrowserTabItem(primary: true)
        tabs = [primary]
        selectedID = primary.id
    }

    @discardableResult
    func addTab() -> BrowserTabItem {
        let tab = BrowserTabItem(primary: false)
        tabs.append(tab)
        selectedID = tab.id
        objectWillChange.send()
        return tab
    }

    func closeTab(_ id: UUID) {
        guard tabs.count > 1 else { return }
        // Never remove the primary agent tab's manager — if it's selected, switch away first
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let wasPrimary = tabs[idx].manager.isPrimary
        if wasPrimary {
            // Keep primary; just switch selection if needed
            if selectedID == id, let other = tabs.first(where: { $0.id != id }) {
                selectedID = other.id
            }
            return
        }
        let closingManager = tabs[idx].manager
        tabs.remove(at: idx)
        if selectedID == id {
            selectedID = tabs[min(idx, tabs.count - 1)].id
        }
        // The agent's browser_* tools must never point at a torn-down tab.
        if SandboxedBrowserManager.agentTarget === closingManager {
            SandboxedBrowserManager.agentTarget = selected?.manager ?? .shared
        }
        objectWillChange.send()
    }

    func select(_ id: UUID) {
        selectedID = id
    }

    /// Short stable id shown to the agent (`tab_` + first 8 hex chars of the UUID).
    func shortID(_ tab: BrowserTabItem) -> String {
        "tab_" + String(tab.id.uuidString.prefix(8)).lowercased()
    }

    /// Resolve a 1-based index, a `tab_xxxxxxxx` short id, or a UUID prefix.
    func tab(matching key: String?) -> BrowserTabItem? {
        guard let k = key?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !k.isEmpty else { return nil }
        if let n = Int(k), n >= 1, n <= tabs.count { return tabs[n - 1] }
        let bare = k.hasPrefix("tab_") ? String(k.dropFirst(4)) : k
        return tabs.first { $0.id.uuidString.lowercased().hasPrefix(bare) }
    }
}

// MARK: - Terminal multi-session

@MainActor
final class TerminalSessionItem: ObservableObject, Identifiable {
    let id: UUID
    let console: TerminalConsole
    let shell: InteractiveShellSession
    /// Real PTY terminal (user's login shell in a pseudo-terminal). Non-primary tabs only.
    let pty: PTYShellSession
    @Published var title: String
    /// True for the "Agent" tab — the log console where `run_command` streams.
    let isPrimary: Bool

    /// Agent/default session uses shared console.
    init(primary: Bool, title: String? = nil) {
        // Must be hex-only (UUID format); "T" is invalid and crashes at launch.
        self.id = primary ? UUID(uuidString: "00000000-0000-0000-0000-00000000A001")! : UUID()
        self.isPrimary = primary
        if primary {
            self.console = .shared
            self.shell = .shared
            self.shell.boundConsole = .shared
        } else {
            let c = TerminalConsole()
            let s = InteractiveShellSession()
            s.boundConsole = c
            self.console = c
            self.shell = s
        }
        self.pty = PTYShellSession(id: id)
        self.title = title ?? (primary ? "Agent" : "Terminal \(String(id.uuidString.prefix(4)))")
    }

    /// Title for the tab strip: the shell-reported title when it has one.
    var displayTitle: String {
        if !isPrimary, !pty.title.isEmpty { return String(pty.title.prefix(24)) }
        return title
    }
}

@MainActor
final class TerminalSessionStore: ObservableObject {
    static let shared = TerminalSessionStore()

    @Published private(set) var sessions: [TerminalSessionItem] = []
    @Published var selectedID: UUID?

    var selected: TerminalSessionItem? {
        sessions.first { $0.id == selectedID } ?? sessions.first
    }

    private init() {
        let primary = TerminalSessionItem(primary: true)
        sessions = [primary]
        selectedID = primary.id
    }

    @discardableResult
    func addSession() -> TerminalSessionItem {
        let s = TerminalSessionItem(primary: false)
        sessions.append(s)
        selectedID = s.id
        objectWillChange.send()
        return s
    }

    func closeSession(_ id: UUID) {
        guard sessions.count > 1 else { return }
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        if sessions[idx].console === TerminalConsole.shared {
            // Keep primary agent session
            if selectedID == id, let other = sessions.first(where: { $0.id != id }) {
                selectedID = other.id
            }
            return
        }
        sessions[idx].shell.stop()
        sessions[idx].pty.stop()
        sessions.remove(at: idx)
        if selectedID == id {
            selectedID = sessions[min(idx, sessions.count - 1)].id
        }
        objectWillChange.send()
    }

    func select(_ id: UUID) {
        selectedID = id
    }
}

// MARK: - Sidebar coordinator

@MainActor
final class CodeSessionSidebarModel: ObservableObject {
    static let shared = CodeSessionSidebarModel()

    /// Which main section is visible (only one at a time by default).
    @Published var section: CodeSessionSidebarSection = .activity
    /// Optional second section for split view (nil = single section).
    @Published var splitSection: CodeSessionSidebarSection? = nil

    let browsers = BrowserTabStore.shared
    let terminals = TerminalSessionStore.shared

    private init() {}

    func show(_ section: CodeSessionSidebarSection) {
        self.section = section
        // Clear split when picking the same as primary
        if splitSection == section { splitSection = nil }
    }

    /// Pin a second section below the first (user wants side-by-side sections).
    func toggleSplit(_ section: CodeSessionSidebarSection) {
        if splitSection == section {
            splitSection = nil
        } else if section != self.section {
            splitSection = section
        }
    }

    var isSidebarVisible: Bool { true } // visibility controlled by parent having session

    func focusTerminal() { section = .terminal }
    func focusBrowser() { section = .browser }
    func focusActivity() { section = .activity }
}
