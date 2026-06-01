//
//  ManualEditView.swift
//  Ari
//
//  Quick-edit sheet for adjusting a workspace file between AI turns. Uses
//  Keystone (TreeSitter-backed syntax highlighting, line numbers, find &
//  replace) for the editor surface.
//
//  Saves go through WorkspaceManager.writeFile so the existing file-modification
//  tracking sees the user edit — the AI's next read_file call will detect the
//  change and the must-read-before-edit guard fires correctly.
//

import SwiftUI
import Keystone

#if os(macOS)

struct ManualEditView: View {
    @Environment(\.dismiss) private var dismiss
    let workspaceManager: WorkspaceManager
    let relativePath: String

    @State private var content: String = ""
    @State private var originalContent: String = ""
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var isSaving: Bool = false
    @State private var showingDiscardConfirm: Bool = false

    // Keystone editor state — auto-detected language from the file extension,
    // sensible defaults for everything else.
    @StateObject private var keystoneConfig = KeystoneConfiguration()
    @StateObject private var findReplace = FindReplaceManager()
    @State private var keystoneLanguage: KeystoneLanguage = .plainText

    private var hasUnsavedChanges: Bool { content != originalContent }

    var body: some View {
        VStack(spacing: 0) {
            // Title bar
            HStack(spacing: 8) {
                Image(systemName: "pencil.line")
                    .foregroundColor(.accentColor)
                Text(relativePath)
                    .font(.system(.title3, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.head)

                if hasUnsavedChanges {
                    Text("• modified")
                        .font(.caption)
                        .foregroundColor(.orange)
                }

                Spacer()

                Button("Cancel") {
                    if hasUnsavedChanges {
                        showingDiscardConfirm = true
                    } else {
                        dismiss()
                    }
                }
                .keyboardShortcut(.cancelAction)

                Button(isSaving ? "Saving…" : "Save") {
                    save()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!hasUnsavedChanges || isSaving || loadError != nil)
            }
            .padding()
            .background(Color(NSColor.windowBackgroundColor))

            Divider()

            // Editor area
            if let err = loadError {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                        .font(.largeTitle)
                    Text("Could not open this file")
                        .font(.headline)
                    Text(err)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else {
                // Keystone editor: TreeSitter syntax highlighting + line numbers +
                // find/replace, all driven by KeystoneConfiguration.
                KeystoneEditor(
                    text: $content,
                    language: $keystoneLanguage,
                    configuration: keystoneConfig,
                    findReplaceManager: findReplace
                )
                .background(Color(NSColor.textBackgroundColor))
            }

            // Footer with status / errors
            if let err = saveError {
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .foregroundColor(.red)
                    Text(err)
                        .font(.caption)
                        .foregroundColor(.red)
                        .textSelection(.enabled)
                    Spacer()
                    Button("Dismiss") { saveError = nil }
                        .buttonStyle(.borderless)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.08))
            } else {
                Divider()
                HStack(spacing: 12) {
                    Text("\(content.count) chars")
                    Text("•")
                    Text("\(content.components(separatedBy: "\n").count) lines")
                    Spacer()
                    Text(hasUnsavedChanges ? "Unsaved changes" : "Saved")
                        .foregroundColor(hasUnsavedChanges ? .orange : .secondary)
                }
                .font(.caption2)
                .foregroundColor(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
        }
        .frame(minWidth: 700, idealWidth: 900, maxWidth: 1200,
               minHeight: 450, idealHeight: 650, maxHeight: 900)
        .onAppear(perform: load)
        .confirmationDialog(
            "Discard unsaved changes?",
            isPresented: $showingDiscardConfirm,
            titleVisibility: .visible
        ) {
            Button("Discard Changes", role: .destructive) { dismiss() }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("Your edits to \(relativePath) won't be saved.")
        }
    }

    private func load() {
        do {
            let text = try workspaceManager.readFile(relativePath: relativePath)
            originalContent = text
            content = text
            loadError = nil
            // Auto-detect language for syntax highlighting from the filename
            // extension; falls back to .plainText for unknown extensions.
            keystoneLanguage = KeystoneLanguage.detect(from: relativePath)
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func save() {
        guard hasUnsavedChanges else { return }
        isSaving = true
        saveError = nil
        let snapshot = content
        Task {
            do {
                try workspaceManager.writeFile(relativePath: relativePath, content: snapshot)
                await MainActor.run {
                    originalContent = snapshot
                    isSaving = false
                }
            } catch {
                await MainActor.run {
                    saveError = error.localizedDescription
                    isSaving = false
                }
            }
        }
    }
}

#endif
