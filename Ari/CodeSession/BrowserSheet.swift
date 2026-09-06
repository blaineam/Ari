//
//  BrowserSheet.swift
//  Ari
//
//  The iOS browser, as a sheet.
//
//  It used to be a 320pt square buried in the code-session settings list with
//  a "loopback URL" field and a Go button — no history, no Open Web switch, no
//  zoom, and no way to look at a page while doing anything else. The Mac has a
//  real browser pane; this gives iOS the same controls in the shape iOS wants:
//  a sheet that sits at half height while you read the chat and pulls up to
//  full height when you want the page, via presentation detents.
//
//  ONE WEB VIEW. `SandboxedBrowserView` hands back `manager.webView`, a single
//  shared WKWebView, so it can only ever have one host in the hierarchy. That
//  is why the manager carries `isPresentedInSheet`: while this sheet is up it
//  owns the web view, and the embedded host in the code-session list steps
//  aside rather than fighting it for the same UIView. It matters beyond
//  tidiness — an unhosted WKWebView never fires `takeSnapshot`'s completion,
//  which is what the agentic `browser_screenshot` tool waits on.
//

#if os(iOS)
import SwiftUI

struct BrowserSheet: View {
    @ObservedObject private var manager = SandboxedBrowserManager.shared
    @ObservedObject private var localServer = LocalHTTPServer.shared
    @ObservedObject private var sessionManager = CodeSessionManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var address: String = ""
    @State private var showControls = false
    @FocusState private var addressFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                addressBar
                statusStrip
                Divider()
                SandboxedBrowserView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if showControls { controlsPanel }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        withAnimation { showControls.toggle() }
                    } label: {
                        Image(systemName: showControls
                              ? "slider.horizontal.3"
                              : "slider.horizontal.below.rectangle")
                    }
                    .accessibilityLabel("Browser controls")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        // Half height to glance, full height to work. The drag indicator is
        // what tells the user it moves.
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationContentInteraction(.scrolls)
        .onAppear {
            manager.isPresentedInSheet = true
            if address.isEmpty { address = Self.displayURL(manager.currentURL) }
        }
        .onDisappear {
            manager.isPresentedInSheet = false
            // Hand the web view back to the offscreen window so it keeps
            // rendering — browser_screenshot depends on it having a home.
            manager.ensureHosted()
        }
        .onChange(of: manager.currentURL) { _, now in
            // Follow the page unless the user is mid-edit in the field.
            if !addressFocused { address = Self.displayURL(now) }
        }
    }

    private var title: String {
        if !manager.pageTitle.isEmpty { return manager.pageTitle }
        let url = Self.displayURL(manager.currentURL)
        return url.isEmpty ? String(localized: "Browser") : url
    }

    /// The placeholder page is a `loadHTMLString`, which leaves `currentURL` at
    /// "about:blank". Showing that as the title and pre-filling the address bar
    /// with it is noise — and it hides the field's own hint about what may be
    /// typed. Treat it as "no page".
    private static func displayURL(_ raw: String) -> String {
        (raw == "about:blank" || raw == "about:blank#") ? "" : raw
    }

    // MARK: - Address bar

    private var addressBar: some View {
        HStack(spacing: 8) {
            Button { manager.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(!manager.webView.canGoBack)
                .accessibilityLabel("Back")
            Button { manager.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(!manager.webView.canGoForward)
                .accessibilityLabel("Forward")
            Button {
                if manager.isLoading { manager.stopLoading() } else { manager.reload() }
            } label: {
                Image(systemName: manager.isLoading ? "xmark" : "arrow.clockwise")
            }
            .accessibilityLabel(manager.isLoading ? "Stop" : "Reload")

            TextField(placeholder, text: $address)
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
                .keyboardType(.URL)
                .submitLabel(.go)
                .focused($addressFocused)
                .onSubmit(go)

            Button("Go", action: go)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var placeholder: String {
        manager.openWebBrowsingEnabled
            ? "https://example.com or http://127.0.0.1:…"
            : "http://127.0.0.1:…"
    }

    private func go() {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        addressFocused = false
        _ = manager.load(trimmed)
    }

    // MARK: - Status

    @ViewBuilder
    private var statusStrip: some View {
        if manager.isLoading {
            ProgressView().progressViewStyle(.linear).frame(height: 2)
        }
        if let blocked = manager.lastBlockedURL {
            Label("Blocked: \(blocked) — \(manager.rejectionReason(for: blocked))",
                  systemImage: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundColor(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
        } else if !manager.openWebBrowsingEnabled {
            Text("Open Web is off — loopback, workspace and trusted CDNs only.")
                .font(.caption2)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
        }
    }

    // MARK: - Controls panel

    private var controlsPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()

            Toggle(isOn: Binding(
                get: { manager.openWebBrowsingEnabled },
                set: { on in
                    manager.openWebBrowsingEnabled = on
                    // Turning it OFF clears the session inside the manager; the
                    // placeholder keeps a now-disallowed page off the screen.
                    if !on { manager.loadPlaceholder() }
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(manager.openWebBrowsingEnabled ? "Open Web ON" : "Open Web OFF")
                        .font(.subheadline)
                    Text("Public HTTPS when on. Private/LAN hosts stay blocked either way.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 8) {
                Text("Zoom \(String(format: "%.0f%%", manager.zoom * 100))")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .frame(width: 84, alignment: .leading)
                Slider(value: Binding(
                    get: { manager.zoom },
                    set: { z in Task { _ = await manager.setZoom(z) } }
                ), in: 0.25...3.0, step: 0.05)
            }

            HStack(spacing: 8) {
                if localServer.isRunning {
                    Label("Serving :\(localServer.boundPort)", systemImage: "circle.fill")
                        .font(.caption2)
                        .foregroundColor(.green)
                    Button("Open") {
                        address = "http://127.0.0.1:\(localServer.boundPort)"
                        go()
                    }
                    .font(.caption2)
                    Spacer()
                    Button("Stop") { localServer.stop() }
                        .font(.caption2)
                } else if let root = sessionManager.workspaceURLs.first {
                    Button("Serve workspace over loopback") {
                        try? localServer.start(port: 0, servingRoot: root)
                    }
                    .font(.caption2)
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.bar)
    }
}
#endif
