//
//  TerminalEmulatorView.swift
//  Ari
//
//  SwiftUI wrapper around SwiftTerm's `TerminalView` — a full xterm-256color
//  VT emulator (colors, cursor keys, mouse reporting, alternate screen,
//  scrollback, selection, bracketed paste). It attaches to any
//  `TerminalByteStream`: the local PTY shell on macOS today, a remote mirror
//  on iOS tomorrow.
//

import SwiftUI
import SwiftTerm

#if os(macOS)
import AppKit

struct TerminalEmulatorView: NSViewRepresentable {
    let stream: TerminalByteStream
    var fontSize: CGFloat = 12
    /// Called the first time the view is sized (cols/rows known) — used to launch the shell.
    var onReady: ((_ cols: Int, _ rows: Int) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(stream: stream, onReady: onReady) }

    func makeNSView(context: Context) -> TerminalView {
        let view = TerminalView(frame: .zero)
        view.font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        view.nativeBackgroundColor = NSColor(calibratedWhite: 0.07, alpha: 1)
        view.nativeForegroundColor = NSColor(calibratedWhite: 0.92, alpha: 1)
        view.caretColor = NSColor(calibratedRed: 0.55, green: 0.95, blue: 0.6, alpha: 1)
        view.optionAsMetaKey = true
        view.allowMouseReporting = true
        view.terminalDelegate = context.coordinator
        context.coordinator.attach(view)
        return view
    }

    func updateNSView(_ nsView: TerminalView, context: Context) {
        context.coordinator.onReady = onReady
        if context.coordinator.stream !== stream {
            context.coordinator.rebind(stream, view: nsView)
        }
    }

    static func dismantleNSView(_ nsView: TerminalView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject, TerminalViewDelegate {
        private(set) var stream: TerminalByteStream
        var onReady: ((Int, Int) -> Void)?
        private var reportedSize = false
        private weak var view: TerminalView?

        init(stream: TerminalByteStream, onReady: ((Int, Int) -> Void)?) {
            self.stream = stream
            self.onReady = onReady
        }

        func attach(_ view: TerminalView) {
            self.view = view
            let replay = stream.replayBuffer
            if !replay.isEmpty {
                view.feed(byteArray: [UInt8](replay)[...])
            }
            stream.onOutput = { [weak view] data in
                view?.feed(byteArray: [UInt8](data)[...])
            }
        }

        func rebind(_ newStream: TerminalByteStream, view: TerminalView) {
            stream.onOutput = nil
            stream = newStream
            reportedSize = false
            attach(view)
        }

        func detach() {
            stream.onOutput = nil
        }

        // MARK: TerminalViewDelegate

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            guard newCols > 1, newRows > 1 else { return }
            if !reportedSize {
                reportedSize = true
                onReady?(newCols, newRows)
            }
            stream.resize(cols: newCols, rows: newRows)
        }

        func setTerminalTitle(source: TerminalView, title: String) {}

        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            stream.write(Data(data))
        }

        func scrolled(source: TerminalView, position: Double) {}

        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            if let url = URL(string: link), TerminalLinkPolicy.allows(url) { NSWorkspace.shared.open(url) }
        }

        func bell(source: TerminalView) { NSSound.beep() }

        // OSC 52: whatever prints to the terminal (a file cat'ed, a build script,
        // a command the model ran) could overwrite the clipboard with a command to
        // be pasted later, or read back what is on it (a password just copied).
        // Neither is wanted from terminal output.
        func clipboardCopy(source: TerminalView, content: Data) {}

        func clipboardRead(source: TerminalView) -> Data? { nil }

        func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities { [] }

        func kittyClipboardAvailableMimeTypes(source: TerminalView, location: KittyClipboardLocation) -> [String]? { nil }

        func kittyClipboardRead(source: TerminalView, location: KittyClipboardLocation, mimeType: String) -> KittyClipboardReadResult? { .unavailable }

        func kittyClipboardWrite(source: TerminalView, location: KittyClipboardLocation, content: KittyClipboardWriteContent) -> KittyClipboardWriteResult { .unsupported }

        func kittyClipboardRequestPermission(source: TerminalView, request: KittyClipboardPermissionRequest) -> KittyClipboardPermissionResult { .deny }

        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}

        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

#elseif os(iOS)
import UIKit

struct TerminalEmulatorView: UIViewRepresentable {
    let stream: TerminalByteStream
    var fontSize: CGFloat = 12
    var onReady: ((_ cols: Int, _ rows: Int) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(stream: stream, onReady: onReady) }

    func makeUIView(context: Context) -> TerminalView {
        let view = TerminalView(frame: .zero)
        view.font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        view.nativeBackgroundColor = UIColor(white: 0.07, alpha: 1)
        view.nativeForegroundColor = UIColor(white: 0.92, alpha: 1)
        view.caretColor = UIColor(red: 0.55, green: 0.95, blue: 0.6, alpha: 1)
        view.terminalDelegate = context.coordinator
        context.coordinator.attach(view)
        return view
    }

    func updateUIView(_ uiView: TerminalView, context: Context) {
        context.coordinator.onReady = onReady
        if context.coordinator.stream !== stream {
            context.coordinator.rebind(stream, view: uiView)
        }
    }

    static func dismantleUIView(_ uiView: TerminalView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject, TerminalViewDelegate {
        private(set) var stream: TerminalByteStream
        var onReady: ((Int, Int) -> Void)?
        private var reportedSize = false

        init(stream: TerminalByteStream, onReady: ((Int, Int) -> Void)?) {
            self.stream = stream
            self.onReady = onReady
        }

        func attach(_ view: TerminalView) {
            let replay = stream.replayBuffer
            if !replay.isEmpty {
                view.feed(byteArray: [UInt8](replay)[...])
            }
            stream.onOutput = { [weak view] data in
                view?.feed(byteArray: [UInt8](data)[...])
            }
        }

        func rebind(_ newStream: TerminalByteStream, view: TerminalView) {
            stream.onOutput = nil
            stream = newStream
            reportedSize = false
            attach(view)
        }

        func detach() { stream.onOutput = nil }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            guard newCols > 1, newRows > 1 else { return }
            if !reportedSize {
                reportedSize = true
                onReady?(newCols, newRows)
            }
            stream.resize(cols: newCols, rows: newRows)
        }
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func send(source: TerminalView, data: ArraySlice<UInt8>) { stream.write(Data(data)) }
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            if let url = URL(string: link), TerminalLinkPolicy.allows(url) { UIApplication.shared.open(url) }
        }
        func bell(source: TerminalView) {}
        // OSC 52 from terminal output is refused both ways (see the macOS delegate).
        func clipboardCopy(source: TerminalView, content: Data) {}
        func clipboardRead(source: TerminalView) -> Data? { nil }
        func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities { [] }
        func kittyClipboardAvailableMimeTypes(source: TerminalView, location: KittyClipboardLocation) -> [String]? { nil }
        func kittyClipboardRead(source: TerminalView, location: KittyClipboardLocation, mimeType: String) -> KittyClipboardReadResult? { .unavailable }
        func kittyClipboardWrite(source: TerminalView, location: KittyClipboardLocation, content: KittyClipboardWriteContent) -> KittyClipboardWriteResult { .unsupported }
        func kittyClipboardRequestPermission(source: TerminalView, request: KittyClipboardPermissionRequest) -> KittyClipboardPermissionResult { .deny }
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}
#endif


/// Which links a terminal's output may open. A hyperlink (OSC 8) is written by
/// whatever printed it, so only web and mail targets are followed.
enum TerminalLinkPolicy {
    static func allows(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "https", "http", "mailto": return true
        default: return false
        }
    }
}
