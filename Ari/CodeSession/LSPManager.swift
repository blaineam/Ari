// LSPManager.swift
// Ari
//
// Real LSP integration via ChimeHQ's LanguageClient package.
// Manages one LSP server per language per workspace, exposing
// diagnostics, hover, definition, references, symbols, and
// implementations to the code session tool system.

#if os(macOS)
import Foundation
import JSONRPC
import LanguageClient
import LanguageServerProtocol

// MARK: - LSP Server Configuration

struct LSPServerConfig {
    let command: String          // Executable name or full path
    let args: [String]           // Command-line arguments

    /// Resolve the executable to a full path by checking common locations
    func resolvedPath() -> String? {
        // If already an absolute path, check directly
        if command.hasPrefix("/") {
            return FileManager.default.fileExists(atPath: command) ? command : nil
        }
        // Try common install locations
        let candidates = [
            "/usr/bin/\(command)",
            "/usr/local/bin/\(command)",
            "/opt/homebrew/bin/\(command)",
            "/opt/local/bin/\(command)",
            "/usr/local/share/dotnet/\(command)",
        ]
        if let found = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) {
            return found
        }
        // Do not fall back to `which` — it trusts PATH which may be compromised
        return nil
    }

    /// Detect the LSP server for a given file extension
    static func forExtension(_ ext: String) -> LSPServerConfig? {
        switch ext.lowercased() {
        case "swift":
            let xcodePath = "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/sourcekit-lsp"
            return LSPServerConfig(command: xcodePath, args: [])
        case "go":
            return LSPServerConfig(command: "gopls", args: [])
        case "py", "pyi":
            return LSPServerConfig(command: "pyright-langserver", args: ["--stdio"])
        case "ts", "tsx", "js", "jsx", "mjs", "cjs":
            return LSPServerConfig(command: "typescript-language-server", args: ["--stdio"])
        case "rs":
            return LSPServerConfig(command: "rust-analyzer", args: [])
        case "rb":
            return LSPServerConfig(command: "ruby-lsp", args: [])
        case "c", "cpp", "cc", "cxx", "h", "hpp":
            return LSPServerConfig(command: "clangd", args: [])
        case "lua":
            return LSPServerConfig(command: "lua-language-server", args: [])
        case "json":
            return LSPServerConfig(command: "vscode-json-languageserver", args: ["--stdio"])
        case "yaml", "yml":
            return LSPServerConfig(command: "yaml-language-server", args: ["--stdio"])
        // Java
        case "java":
            return LSPServerConfig(command: "jdtls", args: [])
        // Kotlin
        case "kt", "kts":
            return LSPServerConfig(command: "kotlin-language-server", args: [])
        // PHP
        case "php":
            return LSPServerConfig(command: "intelephense", args: ["--stdio"])
        // C#
        case "cs":
            return LSPServerConfig(command: "OmniSharp", args: ["-lsp"])
        // Dart / Flutter
        case "dart":
            return LSPServerConfig(command: "dart", args: ["language-server", "--protocol=lsp"])
        // Elixir
        case "ex", "exs":
            return LSPServerConfig(command: "elixir-ls", args: [])
        // Zig
        case "zig":
            return LSPServerConfig(command: "zls", args: [])
        // Bash / Shell
        case "sh", "bash", "zsh":
            return LSPServerConfig(command: "bash-language-server", args: ["start"])
        // TOML
        case "toml":
            return LSPServerConfig(command: "taplo", args: ["lsp", "stdio"])
        // Terraform
        case "tf", "tfvars":
            return LSPServerConfig(command: "terraform-ls", args: ["serve"])
        // Dockerfile
        case "dockerfile":
            return LSPServerConfig(command: "docker-langserver", args: ["--stdio"])
        // CSS / SCSS / Less
        case "css", "scss", "less":
            return LSPServerConfig(command: "vscode-css-languageserver-bin", args: ["--stdio"])
        // HTML
        case "html", "htm":
            return LSPServerConfig(command: "vscode-html-languageserver-bin", args: ["--stdio"])
        // GraphQL
        case "graphql", "gql":
            return LSPServerConfig(command: "graphql-lsp", args: ["server", "-m", "stream"])
        // Vue
        case "vue":
            return LSPServerConfig(command: "vue-language-server", args: ["--stdio"])
        // Svelte
        case "svelte":
            return LSPServerConfig(command: "svelteserver", args: ["--stdio"])
        // Haskell
        case "hs", "lhs":
            return LSPServerConfig(command: "haskell-language-server-wrapper", args: ["--lsp"])
        // OCaml
        case "ml", "mli":
            return LSPServerConfig(command: "ocamllsp", args: [])
        // Clojure
        case "clj", "cljs", "cljc", "edn":
            return LSPServerConfig(command: "clojure-lsp", args: [])
        // Gleam
        case "gleam":
            return LSPServerConfig(command: "gleam", args: ["lsp"])
        // Nix
        case "nix":
            return LSPServerConfig(command: "nixd", args: [])
        // Markdown
        case "md", "markdown":
            return LSPServerConfig(command: "marksman", args: [])
        // LaTeX
        case "tex", "latex":
            return LSPServerConfig(command: "texlab", args: [])
        // Prisma
        case "prisma":
            return LSPServerConfig(command: "prisma-language-server", args: ["--stdio"])
        // R language
        case "r":
            return LSPServerConfig(command: "R", args: ["--slave", "-e", "languageserver::run()"])
        // Julia
        case "jl":
            return LSPServerConfig(command: "julia", args: ["--startup-file=no", "--history-file=no", "-e", "using LanguageServer; runserver()"])
        // Perl
        case "pl", "pm":
            return LSPServerConfig(command: "perl-language-server", args: ["--port", "9000"])
        // XML
        case "xml", "xsd", "xsl":
            return LSPServerConfig(command: "lemminx", args: [])
        // Astro
        case "astro":
            return LSPServerConfig(command: "astro-ls", args: ["--stdio"])
        // Typst
        case "typ":
            return LSPServerConfig(command: "tinymist", args: [])
        // F#
        case "fs", "fsx", "fsi":
            return LSPServerConfig(command: "fsautocomplete", args: ["--adaptive-lsp-server-enabled"])
        // Scala
        case "scala", "sc":
            return LSPServerConfig(command: "metals", args: [])
        // Deno (TypeScript alternative)
        case "deno":
            return LSPServerConfig(command: "deno", args: ["lsp"])
        default:
            return nil
        }
    }
}

// MARK: - Private: Process.execute helper

private extension Process {
    static func execute(_ command: String, arguments: [String]) throws -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        return pipe.fileHandleForReading.readDataToEndOfFile()
    }
}

// MARK: - LSP Error

enum LSPError: LocalizedError {
    case serverNotFound(String)
    case fileNotReadable(String)
    case operationFailed(String)

    var errorDescription: String? {
        switch self {
        case .serverNotFound(let cmd):
            return "LSP server '\(cmd)' not found. Install it and ensure it is in your PATH."
        case .fileNotReadable(let path):
            return "Cannot read file for LSP: \(path)"
        case .operationFailed(let msg):
            return "LSP operation failed: \(msg)"
        }
    }
}

// MARK: - LSP Instance (one per language per workspace)

/// Manages a single LSP server process for one language/workspace combination.
/// Must be used from the MainActor.
@MainActor
final class LSPInstance {
    let language: String
    let workspaceURL: URL

    private var server: InitializingServer?
    /// True once the server process has exited (round 17): the manager drops such an instance and starts a fresh one on the next call.
    private(set) var hasExited = false

    /// Push-diagnostics cache: uri → diagnostics
    private var diagnosticsCache: [String: [Diagnostic]] = [:]

    /// Set of file URIs that have been opened via textDocumentDidOpen
    private var openedFiles: Set<String> = []

    /// Consumes the server event stream (diagnostics notifications etc.)
    private var eventStreamTask: Task<Void, Never>?

    init(language: String, workspaceURL: URL) {
        self.language = language
        self.workspaceURL = workspaceURL
    }

    // MARK: - Lifecycle

    func start(config: LSPServerConfig) async throws {
        guard server == nil else { return }

        guard let resolvedPath = config.resolvedPath() else {
            throw LSPError.serverNotFound(config.command)
        }

        let params = Process.ExecutionParameters(
            path: resolvedPath,
            arguments: config.args,
            environment: WorkspaceSeatbelt.scrubbedChildEnvironment(ProcessInfo.processInfo.environment),
            currentDirectoryURL: workspaceURL
        )

        let lang = language
        let dataChannel: DataChannel = try DataChannel.localProcessChannel(parameters: params) { [weak self] in
            let captured = self
            _Concurrency.Task { @MainActor in
                guard let captured else { return }
                print("LSP[\(lang)] server terminated")
                captured.hasExited = true
                captured.server = nil
                captured.eventStreamTask?.cancel()
                captured.eventStreamTask = nil
                captured.openedFiles = []
            }
        }

        // Wrap DataChannel → JSONRPCServerConnection → InitializingServer
        let connection = JSONRPCServerConnection(dataChannel: dataChannel)

        let workspaceUri = workspaceURL.absoluteString
        let workspacePath = workspaceURL.path

        let srv = InitializingServer(server: connection) {
            InitializeParams(
                processId: Int(ProcessInfo.processInfo.processIdentifier),
                clientInfo: .init(name: "Ari", version: "1.0"),
                locale: nil,
                rootPath: workspacePath,
                rootUri: workspaceUri,
                initializationOptions: nil,
                capabilities: ClientCapabilities(
                    workspace: nil,
                    textDocument: TextDocumentClientCapabilities(
                        hover: HoverClientCapabilities(
                            dynamicRegistration: false,
                            contentFormat: [.markdown, .plaintext]
                        )
                    ),
                    window: nil,
                    general: nil,
                    experimental: nil
                ),
                trace: .off,
                workspaceFolders: [WorkspaceFolder(uri: workspaceUri, name: (URL(fileURLWithPath: workspacePath).lastPathComponent))]
            )
        }

        self.server = srv

        // Consume diagnostics notifications in the background
        let eventSeq = srv.eventSequence
        eventStreamTask = Task { [weak self] in
            for await event in eventSeq {
                guard !Task.isCancelled else { break }
                if case .notification(let notif) = event,
                   case .textDocumentPublishDiagnostics(let dp) = notif {
                    await MainActor.run { [weak self] in
                        self?.diagnosticsCache[dp.uri] = dp.diagnostics
                    }
                }
            }
        }

        print("LSP[\(lang)] started at \(resolvedPath)")
    }

    func shutdown() async {
        guard let srv = server else { return }
        try? await srv.shutdown()
        try? await srv.exit()
        eventStreamTask?.cancel()
        eventStreamTask = nil
        server = nil
        openedFiles = []
        diagnosticsCache = [:]
    }

    // MARK: - File Management

    private func openFileIfNeeded(path: String) async throws {
        guard let srv = server else { throw LSPError.serverNotFound(language) }
        let fileURL = URL(fileURLWithPath: path)
        let uri = fileURL.absoluteString
        guard !openedFiles.contains(uri) else { return }

        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else {
            throw LSPError.fileNotReadable(path)
        }

        let langId = languageIdentifier(for: fileURL.pathExtension.lowercased())
        let openParams = DidOpenTextDocumentParams(
            textDocument: TextDocumentItem(
                uri: uri,
                languageId: langId,
                version: 1,
                text: content
            )
        )
        try await srv.textDocumentDidOpen(openParams)
        openedFiles.insert(uri)

        // Brief pause to let the server index
        try await Task.sleep(nanoseconds: 250_000_000) // 250ms
    }

    func notifyFileSaved(path: String) {
        let uri = URL(fileURLWithPath: path).absoluteString
        openedFiles.remove(uri)
        diagnosticsCache.removeValue(forKey: uri)
    }

    // MARK: - LSP Operations

    func hover(path: String, line: Int, character: Int) async throws -> String {
        guard let srv = server else { throw LSPError.serverNotFound(language) }
        try await openFileIfNeeded(path: path)
        let uri = URL(fileURLWithPath: path).absoluteString
        let params = TextDocumentPositionParams(uri: uri, position: Position(line: line, character: character))
        guard let hover = try await srv.hover(params) else {
            return "(No hover information at \(URL(fileURLWithPath: path).lastPathComponent):\(line + 1):\(character + 1))"
        }
        return formatHover(hover, path: path, line: line, character: character)
    }

    func definition(path: String, line: Int, character: Int) async throws -> String {
        guard let srv = server else { throw LSPError.serverNotFound(language) }
        try await openFileIfNeeded(path: path)
        let uri = URL(fileURLWithPath: path).absoluteString
        let params = TextDocumentPositionParams(uri: uri, position: Position(line: line, character: character))
        guard let response = try await srv.definition(params) else {
            return "(No definition found at \(URL(fileURLWithPath: path).lastPathComponent):\(line + 1):\(character + 1))"
        }
        let locations = extractLocationsFromDefinition(response)
        guard !locations.isEmpty else { return "(No definition found)" }
        return "**Definition:**\n" + locations.map { formatLocation($0) }.joined(separator: "\n")
    }

    func references(path: String, line: Int, character: Int) async throws -> String {
        guard let srv = server else { throw LSPError.serverNotFound(language) }
        try await openFileIfNeeded(path: path)
        let uri = URL(fileURLWithPath: path).absoluteString
        let refParams = ReferenceParams(
            textDocument: TextDocumentIdentifier(uri: uri),
            position: Position(line: line, character: character),
            includeDeclaration: true
        )
        guard let locs = try await srv.references(refParams), !locs.isEmpty else {
            return "(No references found at \(URL(fileURLWithPath: path).lastPathComponent):\(line + 1):\(character + 1))"
        }
        return "**References (\(locs.count)):**\n" + locs.map { formatLocation($0) }.joined(separator: "\n")
    }

    func implementations(path: String, line: Int, character: Int) async throws -> String {
        guard let srv = server else { throw LSPError.serverNotFound(language) }
        try await openFileIfNeeded(path: path)
        let uri = URL(fileURLWithPath: path).absoluteString
        let params = TextDocumentPositionParams(uri: uri, position: Position(line: line, character: character))
        guard let response = try await srv.implementation(params) else {
            return "(No implementations found at \(URL(fileURLWithPath: path).lastPathComponent):\(line + 1):\(character + 1))"
        }
        let locations = extractLocationsFromImplementation(response)
        guard !locations.isEmpty else { return "(No implementations found)" }
        return "**Implementations (\(locations.count)):**\n" + locations.map { formatLocation($0) }.joined(separator: "\n")
    }

    func documentSymbols(path: String) async throws -> String {
        guard let srv = server else { throw LSPError.serverNotFound(language) }
        try await openFileIfNeeded(path: path)
        let uri = URL(fileURLWithPath: path).absoluteString
        let params = DocumentSymbolParams(textDocument: TextDocumentIdentifier(uri: uri))
        guard let response = try await srv.documentSymbol(params) else {
            return "(No symbols found in \(URL(fileURLWithPath: path).lastPathComponent))"
        }
        return formatDocumentSymbols(response, path: path)
    }

    func workspaceSymbols(query: String) async throws -> String {
        guard let srv = server else { throw LSPError.serverNotFound(language) }
        let params = WorkspaceSymbolParams(query: query)
        guard let response = try await srv.workspaceSymbol(params) else {
            return "(No workspace symbols found for '\(query)')"
        }
        return formatWorkspaceSymbols(response, query: query)
    }

    func diagnostics(path: String) async throws -> String {
        guard let srv = server else { throw LSPError.serverNotFound(language) }
        try await openFileIfNeeded(path: path)
        let uri = URL(fileURLWithPath: path).absoluteString
        let fileName = URL(fileURLWithPath: path).lastPathComponent

        // Try pull diagnostics (LSP 3.17+) first
        let pullParams = DocumentDiagnosticParams(textDocument: TextDocumentIdentifier(uri: uri))
        if let report = try? await srv.diagnostics(pullParams), let items = report.items, !items.isEmpty {
            return formatDiagnostics(items, path: path)
        }

        // Fall back to push diagnostics cache
        var cached = diagnosticsCache[uri] ?? []
        if cached.isEmpty {
            // Wait up to 2 seconds for server to push diagnostics
            for _ in 0..<4 {
                try await Task.sleep(nanoseconds: 500_000_000) // 500ms
                cached = diagnosticsCache[uri] ?? []
                if !cached.isEmpty { break }
            }
        }
        if cached.isEmpty {
            return "✅ No diagnostics for \(fileName)"
        }
        return formatDiagnostics(cached, path: path)
    }

    // MARK: - Response Extraction Helpers

    private func extractLocationsFromDefinition(_ response: DefinitionResponse) -> [Location] {
        guard let r = response else { return [] }
        switch r {
        case .optionA(let loc): return [loc]
        case .optionB(let locs): return locs
        case .optionC(let links): return links.map { Location(uri: $0.targetUri, range: $0.targetRange) }
        }
    }

    private func extractLocationsFromImplementation(_ response: ImplementationResponse) -> [Location] {
        guard let r = response else { return [] }
        switch r {
        case .optionA(let loc): return [loc]
        case .optionB(let locs): return locs
        case .optionC(let links): return links.map { Location(uri: $0.targetUri, range: $0.targetRange) }
        }
    }

    // MARK: - Formatting

    private func formatHover(_ hover: Hover, path: String, line: Int, character: Int) -> String {
        let name = URL(fileURLWithPath: path).lastPathComponent
        var result = "**Hover** \(name):\(line + 1):\(character + 1)\n"
        switch hover.contents {
        case .optionA(let ms):
            result += markedStringText(ms)
        case .optionB(let mss):
            result += mss.map { markedStringText($0) }.joined(separator: "\n")
        case .optionC(let mc):
            result += mc.value
        }
        return result
    }

    private func markedStringText(_ ms: MarkedString) -> String {
        switch ms {
        case .optionA(let str): return str
        case .optionB(let pair): return "```\(pair.language)\n\(pair.value)\n```"
        }
    }

    private func formatLocation(_ loc: Location) -> String {
        let path: String
        if let url = URL(string: loc.uri), url.isFileURL {
            path = url.path
        } else {
            path = loc.uri
        }
        let line = loc.range.start.line + 1
        let col = loc.range.start.character + 1
        return "\(path):\(line):\(col)"
    }

    private func formatDiagnostics(_ diags: [Diagnostic], path: String) -> String {
        let name = URL(fileURLWithPath: path).lastPathComponent
        let sorted = diags.sorted { $0.range.start.line < $1.range.start.line }
        var lines = ["**Diagnostics** \(name) (\(diags.count) issue\(diags.count == 1 ? "" : "s"))"]
        for d in sorted {
            let severity = severityIcon(d.severity)
            let line = d.range.start.line + 1
            let col = d.range.start.character + 1
            lines.append("\(severity) \(line):\(col) — \(d.message)")
        }
        return lines.joined(separator: "\n")
    }

    private func severityIcon(_ s: DiagnosticSeverity?) -> String {
        switch s {
        case .error: return "❌"
        case .warning: return "⚠️"
        case .information: return "ℹ️"
        case .hint: return "💡"
        case nil: return "ℹ️"
        }
    }

    private func formatDocumentSymbols(_ response: TwoTypeOption<[DocumentSymbol], [SymbolInformation]>, path: String) -> String {
        let name = URL(fileURLWithPath: path).lastPathComponent
        var lines = ["**Symbols** in \(name)"]
        switch response {
        case .optionA(let symbols):
            appendDocSymbols(symbols, into: &lines, indent: "")
        case .optionB(let infos):
            for info in infos {
                let line = info.location.range.start.line + 1
                lines.append("\(symbolIcon(info.kind)) \(info.name) — line \(line)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private func appendDocSymbols(_ symbols: [DocumentSymbol], into lines: inout [String], indent: String) {
        for sym in symbols {
            let line = sym.range.start.line + 1
            let detail = sym.detail.map { " — \($0)" } ?? ""
            lines.append("\(indent)\(symbolIcon(sym.kind)) \(sym.name)\(detail) (line \(line))")
            if let children = sym.children {
                appendDocSymbols(children, into: &lines, indent: indent + "  ")
            }
        }
    }

    private func formatWorkspaceSymbols(_ response: WorkspaceSymbolResponse, query: String) -> String {
        guard let r = response else { return "(No workspace symbols for '\(query)')" }
        var lines = ["**Workspace symbols** matching '\(query)'"]
        switch r {
        case .optionA(let infos):
            for info in infos {
                lines.append("\(symbolIcon(info.kind)) \(info.name) — \(formatLocation(info.location))")
            }
        case .optionB(let syms):
            for sym in syms {
                var locStr = ""
                if let loc = sym.location, case .optionA(let l) = loc {
                    locStr = " — \(formatLocation(l))"
                }
                lines.append("\(symbolIcon(sym.kind)) \(sym.name)\(locStr)")
            }
        }
        if lines.count == 1 { lines.append("(none found)") }
        return lines.joined(separator: "\n")
    }

    private func symbolIcon(_ kind: SymbolKind) -> String {
        switch kind {
        case .file:          return "📄"
        case .module:        return "📦"
        case .namespace:     return "🗂️"
        case .package:       return "📦"
        case .`class`:       return "🟦"
        case .method:        return "🔹"
        case .property:      return "🔸"
        case .field:         return "▪️"
        case .constructor:   return "🔨"
        case .`enum`:        return "🔢"
        case .interface:     return "📐"
        case .function:      return "⚡"
        case .variable:      return "📌"
        case .constant:      return "🔒"
        case .string:        return "📝"
        case .number:        return "#️⃣"
        case .boolean:       return "✅"
        case .array:         return "📋"
        case .object:        return "🔵"
        case .key:           return "🔑"
        case .null:          return "∅"
        case .enumMember:    return "▸"
        case .`struct`:      return "🟧"
        case .event:         return "📡"
        case .`operator`:    return "➕"
        case .typeParameter: return "〈〉"
        }
    }

    private func languageIdentifier(for ext: String) -> LanguageIdentifier {
        switch ext {
        case "swift":              return .swift
        case "go":                 return .go
        case "py", "pyi":          return .python
        case "ts":                 return .typescript
        case "tsx":                return .typescriptreact
        case "js", "mjs", "cjs":  return .javascript
        case "jsx":                return .javascriptreact
        case "rs":                 return .rust
        case "rb":                 return .ruby
        case "c":                  return .c
        case "cpp", "cc", "cxx":  return .cpp
        case "cs":                 return .csharp
        case "lua":                return .lua
        case "json":               return .json
        case "yaml", "yml":        return .yaml
        default:
            return LanguageIdentifier(rawValue: ext) ?? .abap
        }
    }
}

// MARK: - LSP Manager (one per workspace, holds multiple LSPInstances)

/// Manages all LSP server instances. One instance per workspace session.
@MainActor
final class LSPManager {

    /// Active instances keyed by file extension (language)
    private var instances: [String: LSPInstance] = [:]
    private let workspaceURL: URL

    init(workspaceURL: URL) {
        self.workspaceURL = workspaceURL
    }

    // MARK: - Instance Access

    private func instance(for path: String) async throws -> LSPInstance {
        let ext = URL(fileURLWithPath: path).pathExtension
        guard !ext.isEmpty else { throw LSPError.operationFailed("Cannot determine language for file: \(path)") }
        guard let config = LSPServerConfig.forExtension(ext) else {
            throw LSPError.serverNotFound("No LSP server configured for '.\(ext)' files")
        }
        let lang = ext.lowercased()
        if let existing = instances[lang], !existing.hasExited { return existing }
        // Round 18: the dead server (if any) is replaced in the table BEFORE anything is awaited. It used to be cleared, then shut down with an await, so a
        // second concurrent call entered the gap, started its own server, and the first call's replacement overwrote it (a leaked server process).
        let dead = instances[lang]
        let inst = LSPInstance(language: lang, workspaceURL: workspaceURL)
        instances[lang] = inst
        await dead?.shutdown()
        do {
            try await inst.start(config: config)
        } catch {
            // Round 17: a failed start (server not installed) used to stay cached, so the same "not found" came back for every later call even after
            // the person installed the server.
            if instances[lang] === inst { instances[lang] = nil }
            throw error
        }
        return inst
    }

    // MARK: - Session Lifecycle

    func shutdownAll() async {
        // Round 18: snapshot and clear first, so an instance added while a shutdown is awaited is kept (and shut down by the next call), not dropped unstopped.
        let all = Array(instances.values)
        instances = [:]
        for inst in all {
            await inst.shutdown()
        }
    }

    func notifyFileSaved(path: String) {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        instances[ext]?.notifyFileSaved(path: path)
    }

    // MARK: - Public Operations

    func hover(path: String, line: Int, character: Int) async throws -> String {
        try await instance(for: path).hover(path: path, line: line, character: character)
    }

    func definition(path: String, line: Int, character: Int) async throws -> String {
        try await instance(for: path).definition(path: path, line: line, character: character)
    }

    func references(path: String, line: Int, character: Int) async throws -> String {
        try await instance(for: path).references(path: path, line: line, character: character)
    }

    func implementations(path: String, line: Int, character: Int) async throws -> String {
        try await instance(for: path).implementations(path: path, line: line, character: character)
    }

    func documentSymbols(path: String) async throws -> String {
        try await instance(for: path).documentSymbols(path: path)
    }

    func workspaceSymbols(query: String) async throws -> String {
        // Use any running server, or start one based on most common file type
        if let first = instances.values.first {
            return try await first.workspaceSymbols(query: query)
        }
        // Find the most common language in the workspace and start its server
        let ext = mostCommonExtension()
        guard let ext else {
            throw LSPError.operationFailed("No files found in workspace to determine language server")
        }
        let synthPath = workspaceURL.appendingPathComponent("placeholder.\(ext)").path
        return try await instance(for: synthPath).workspaceSymbols(query: query)
    }

    func diagnostics(path: String) async throws -> String {
        try await instance(for: path).diagnostics(path: path)
    }

    /// True if an LSP server is already running for this file extension (don't auto-start)
    func hasRunningServer(for path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return instances[ext].map { !$0.hasExited } ?? false
    }

    // MARK: - Helper

    private func mostCommonExtension() -> String? {
        var counts: [String: Int] = [:]
        guard let enumerator = FileManager.default.enumerator(
            at: workspaceURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return nil }

        var scanned = 0
        while let url = enumerator.nextObject() as? URL {
            let ext = url.pathExtension.lowercased()
            guard !ext.isEmpty, LSPServerConfig.forExtension(ext) != nil else { continue }
            counts[ext, default: 0] += 1
            scanned += 1
            if scanned >= 300 { break }
        }
        return counts.max(by: { $0.value < $1.value })?.key
    }
}

#endif
