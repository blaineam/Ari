//
//  AriFoundationModelTools.swift
//  Ari
//
//  Exposes Ari's native tools to Apple's FoundationModels models — the
//  on-device model and, where the account has it, Private Cloud Compute.
//
//  Every tool here is a thin adapter: it builds the same `ToolCall` the JSON
//  parser would have produced and hands it to `CodeSessionManager`, so there is
//  exactly one implementation of each tool and one set of safety checks. The
//  only thing that differs is how the model asked for it — natively through the
//  framework's tool-calling instead of JSON embedded in text.
//
//  `@Generable` is a macro over concrete types, so these can't be generated from
//  the runtime registry; each tool is spelled out. Read and write tools are both
//  exposed — which model is allowed to drive them is the risk control, not the
//  shape of this list.
//

import Foundation

#if canImport(FoundationModels)
import FoundationModels

@available(iOS 26.0, macOS 26.0, *)
private func runAriTool(_ name: String, _ parameters: [String: String]) async throws -> String {
    let call = ToolCall(tool: name, parameters: parameters)
    return try await CodeSessionManager.shared.executeToolForAgent(call)
}

// MARK: - Reading

@available(iOS 26.0, macOS 26.0, *)
struct AriReadFileTool: Tool {
    let name = "read_file"
    let description = "Read the contents of a file in the active workspace."

    @Generable
    struct Arguments {
        @Guide(description: "Path to the file, relative to the workspace root or absolute.")
        var path: String
    }

    func call(arguments: Arguments) async throws -> String {
        try await runAriTool("read_file", ["path": arguments.path])
    }
}

@available(iOS 26.0, macOS 26.0, *)
struct AriListFilesTool: Tool {
    let name = "list_files"
    let description = "List files and directories at a path in the active workspace."

    @Generable
    struct Arguments {
        @Guide(description: "Directory to list. Use \".\" for the workspace root.")
        var path: String
    }

    func call(arguments: Arguments) async throws -> String {
        try await runAriTool("list_files", ["path": arguments.path])
    }
}

@available(iOS 26.0, macOS 26.0, *)
struct AriSearchFilesTool: Tool {
    let name = "search_files"
    let description = "Search file contents for a regular expression across the workspace."

    @Generable
    struct Arguments {
        @Guide(description: "Regular expression to search for.")
        var pattern: String
        @Guide(description: "Optional glob limiting which files are searched, e.g. \"*.swift\".")
        var filePattern: String?
    }

    func call(arguments: Arguments) async throws -> String {
        var parameters = ["pattern": arguments.pattern]
        if let filePattern = arguments.filePattern { parameters["file_pattern"] = filePattern }
        return try await runAriTool("search_files", parameters)
    }
}

@available(iOS 26.0, macOS 26.0, *)
struct AriGlobTool: Tool {
    let name = "glob"
    let description = "Find files whose paths match a glob pattern."

    @Generable
    struct Arguments {
        @Guide(description: "Glob pattern, e.g. \"**/*.swift\".")
        var pattern: String
    }

    func call(arguments: Arguments) async throws -> String {
        try await runAriTool("glob", ["pattern": arguments.pattern])
    }
}

// MARK: - Writing

@available(iOS 26.0, macOS 26.0, *)
struct AriWriteFileTool: Tool {
    let name = "write_file"
    let description = "Create a file, or replace an existing file's entire contents."

    @Generable
    struct Arguments {
        @Guide(description: "Path to the file to write.")
        var path: String
        @Guide(description: "The complete new contents of the file.")
        var content: String
    }

    func call(arguments: Arguments) async throws -> String {
        try await runAriTool("write_file", ["path": arguments.path, "content": arguments.content])
    }
}

@available(iOS 26.0, macOS 26.0, *)
struct AriEditFileTool: Tool {
    let name = "edit_file"
    let description = "Replace an exact string in a file. Prefer this over rewriting a whole file."

    @Generable
    struct Arguments {
        @Guide(description: "Path to the file to edit.")
        var path: String
        @Guide(description: "Exact text to find, including indentation. Must match once.")
        var oldString: String
        @Guide(description: "Text to replace it with.")
        var newString: String
    }

    func call(arguments: Arguments) async throws -> String {
        try await runAriTool("edit_file", [
            "path": arguments.path,
            "old_string": arguments.oldString,
            "new_string": arguments.newString
        ])
    }
}

@available(iOS 26.0, macOS 26.0, *)
struct AriRunCommandTool: Tool {
    let name = "run_command"
    let description = "Run a shell command in the active workspace and return its output."

    @Generable
    struct Arguments {
        @Guide(description: "The command line to run.")
        var command: String
    }

    func call(arguments: Arguments) async throws -> String {
        try await runAriTool("run_command", ["command": arguments.command])
    }
}

// MARK: - Workspace state

@available(iOS 26.0, macOS 26.0, *)
struct AriGitStatusTool: Tool {
    let name = "git_status"
    let description = "Show the git working tree status for the active workspace."

    @Generable
    struct Arguments {}

    func call(arguments: Arguments) async throws -> String {
        try await runAriTool("git_status", [:])
    }
}

@available(iOS 26.0, macOS 26.0, *)
struct AriGitDiffTool: Tool {
    let name = "git_diff"
    let description = "Show the current git diff for the active workspace."

    @Generable
    struct Arguments {
        @Guide(description: "Optional path to limit the diff to.")
        var path: String?
    }

    func call(arguments: Arguments) async throws -> String {
        var parameters: [String: String] = [:]
        if let path = arguments.path { parameters["path"] = path }
        return try await runAriTool("git_diff", parameters)
    }
}

@available(iOS 26.0, macOS 26.0, *)
struct AriTodoWriteTool: Tool {
    let name = "todowrite"
    let description = "Record or update the task list for the current piece of work."

    @Generable
    struct Arguments {
        @Guide(description: "The task list as JSON: [{\"text\": \"...\", \"done\": false}].")
        var todos: String
    }

    func call(arguments: Arguments) async throws -> String {
        try await runAriTool("todowrite", ["todos": arguments.todos])
    }
}

// MARK: - Registry

@available(iOS 26.0, macOS 26.0, *)
enum AriFoundationModelTools {

    /// Tools handed to a `LanguageModelSession`.
    ///
    /// Only meaningful when a workspace is open — without one the file tools
    /// have nothing to act on, and offering them just invites the model to
    /// invent paths.
    static func all() -> [any Tool] {
        [
            AriReadFileTool(),
            AriListFilesTool(),
            AriSearchFilesTool(),
            AriGlobTool(),
            AriWriteFileTool(),
            AriEditFileTool(),
            AriRunCommandTool(),
            AriGitStatusTool(),
            AriGitDiffTool(),
            AriTodoWriteTool()
        ]
    }

    /// True when there's a workspace for the tools to operate on.
    @MainActor
    static var isAvailable: Bool {
        CodeSessionManager.shared.isActive && !CodeSessionManager.shared.workspaceURLs.isEmpty
    }

    /// Tools for a session, resolved safely from any isolation.
    ///
    /// This used to be a synchronous `MainActor.assumeIsolated` accessor, which
    /// **traps** when the caller isn't actually on the main actor — and
    /// `makeSession` runs on a background cooperative queue, so it crashed the
    /// app with EXC_BREAKPOINT the first time an Apple Intelligence turn ran.
    /// `assumeIsolated` is an assertion, not a hop.
    static func sessionTools() async -> [any Tool] {
        let available = await MainActor.run { isAvailable }
        return available ? all() : []
    }
}
#endif
