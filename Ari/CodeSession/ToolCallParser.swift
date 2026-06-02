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
            return "Browser click: \(parameters["selector"] ?? "?")"
        case "browser_type":
            let sel = parameters["selector"] ?? "?"
            let txt = parameters["text"].map { String($0.prefix(20)) } ?? ""
            return "Browser type into \(sel)\(txt.isEmpty ? "" : " — \"\(txt)\"")"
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
        ["read_file", "list_files", "web_search", "web_fetch", "search_files", "diff_files",
         "git_diff", "git_status", "git_log", "git_show",
         "browser_screenshot", "browser_get_page_text", "browser_console_logs",
         "browser_resize", "browser_zoom",
         "glob", "todoread"].contains(tool)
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

// MARK: - Known tool names

private let knownTools: Set<String> = ["read_file", "write_file", "edit_file", "list_files", "run_command", "web_search", "web_fetch", "search_files", "diff_files", "git_diff", "git_status", "git_log", "git_show", "git_add", "git_commit", "git_checkout", "git_stash", "git_push", "git_pull", "browser_open", "browser_screenshot", "browser_get_page_text", "browser_eval", "browser_console_logs", "browser_resize", "browser_zoom", "browser_click", "browser_type", "undo_edit", "patch", "multiedit", "glob", "todoread", "todowrite", "question", "batch", "plan_submit", "skill", "task", "lsp"]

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
    /// Tries multiple extraction strategies to handle different LLM output formats:
    ///   0a. <function_calls><invoke name="tool">  (Anthropic/Sonnet XML)
    ///   0b. <tool_call>{"name":"tool","arguments":{...}}</tool_call>  (Hermes/Functionary JSON-in-XML)
    ///   0c. <tool_name><param>value</param></tool_name>  (simple element XML)
    ///   1.  ```tool\n{json}\n```  (fenced code blocks — preferred)
    ///   2.  `tool {json}`         (inline backtick blocks — some LLMs do this)
    ///   3.  Bare {"tool": "..."}  (no markers at all — catch-all)
    static func parse(from text: String) -> [ToolCall] {
        var calls: [ToolCall] = []

        // Strategy 0: XML <function_calls><invoke> blocks (Sonnet/Claude format)
        let xmlCalls = extractXMLToolCalls(from: text)
        if !xmlCalls.isEmpty {
            print("🛠️ [Parser] XML tool calls: \(xmlCalls.count)")
            return xmlCalls
        }

        // Strategy 1: Fenced ```tool...``` blocks
        var blocks = extractFencedToolBlocks(from: text)
        print("🛠️ [Parser] Fenced blocks: \(blocks.count)")

        // Strategy 2: Inline `tool {...}` blocks
        if blocks.isEmpty {
            blocks = extractInlineToolBlocks(from: text)
            print("🛠️ [Parser] Inline blocks: \(blocks.count)")
        }

        // Strategy 3: Bare {"tool": "..."} JSON anywhere in the text
        if blocks.isEmpty {
            blocks = extractBareToolJSON(from: text)
            print("🛠️ [Parser] Bare JSON blocks: \(blocks.count)")
        }

        print("🛠️ [Parser] Total blocks to parse: \(blocks.count)")

        for (index, block) in blocks.enumerated() {
            print("🛠️ [Parser] Block \(index): \(block.prefix(120))...")
            if let call = parseToolBlock(block) {
                print("🛠️ [Parser]   ✅ Parsed: \(call.tool) → \(call.description)")
                calls.append(call)
            } else {
                print("🛠️ [Parser]   ❌ Failed to parse block")
            }
        }

        return calls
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
            if let invokeRegex = try? NSRegularExpression(pattern: invokePattern) {
                let matches = invokeRegex.matches(in: text, range: NSRange(text.startIndex..., in: text))
                for match in matches {
                    guard match.numberOfRanges >= 3,
                          let nameRange = Range(match.range(at: 1), in: text),
                          let bodyRange = Range(match.range(at: 2), in: text) else { continue }

                    let rawToolName = String(text[nameRange])
                    let body = String(text[bodyRange])
                    guard let toolName = resolveToolName(rawToolName) else { continue }

                    var params: [String: String] = [:]
                    let paramPattern = #"<parameter\s+name="([^"]+)">([\s\S]*?)</parameter>"#
                    if let paramRegex = try? NSRegularExpression(pattern: paramPattern) {
                        let paramMatches = paramRegex.matches(in: body, range: NSRange(body.startIndex..., in: body))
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
            if let tcRegex = try? NSRegularExpression(pattern: toolCallPattern) {
                let matches = tcRegex.matches(in: text, range: NSRange(text.startIndex..., in: text))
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

    /// Extract tool calls where the outer XML tag name IS the tool name and child tags are parameters.
    /// Example: <read_file><path>foo.swift</path><start_line>10</start_line></read_file>
    private static func extractSimpleElementXMLCalls(from text: String) -> [ToolCall] {
        var calls: [ToolCall] = []

        // Build a pattern that matches known tool names AND their aliases as XML elements
        // (so <str_replace>...</str_replace>, <bash>...</bash>, etc. are all handled)
        let allNames = Set(knownTools).union(Set(toolNameAliases.keys))
        let toolPattern = allNames.sorted().joined(separator: "|")
        guard !toolPattern.isEmpty else { return [] }

        let pattern = "<(\(toolPattern))>([\\s\\S]*?)</\\1>"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }

        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in matches {
            guard match.numberOfRanges >= 3,
                  let nameRange = Range(match.range(at: 1), in: text),
                  let bodyRange = Range(match.range(at: 2), in: text) else { continue }

            let toolName = String(text[nameRange])
            let body = String(text[bodyRange])

            // Extract child element tags as parameters: <param_name>value</param_name>
            var params: [String: String] = [:]
            let childPattern = #"<([a-zA-Z_][a-zA-Z0-9_]*)>([\s\S]*?)</\1>"#
            if let childRegex = try? NSRegularExpression(pattern: childPattern) {
                let childMatches = childRegex.matches(in: body, range: NSRange(body.startIndex..., in: body))
                for cm in childMatches {
                    if cm.numberOfRanges >= 3,
                       let keyRange = Range(cm.range(at: 1), in: body),
                       let valRange = Range(cm.range(at: 2), in: body) {
                        let key = String(body[keyRange])
                        let val = String(body[valRange])
                        params[key] = val
                    }
                }
            }

            // Require at least one parameter; naked <tool_name></tool_name> is suspicious
            guard !params.isEmpty else { continue }

            // Resolve alias (e.g. "str_replace" → "edit_file") and normalize param names
            let resolvedName = resolveToolName(toolName) ?? toolName
            let normalizedParams = normalizeParameters(params, forTool: resolvedName)
            var call = ToolCall(tool: resolvedName, parameters: normalizedParams)
            if let fullRange = Range(match.range, in: text) {
                call.rawJSON = String(text[fullRange])
            }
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
    private static func extractBareToolJSON(from text: String) -> [String] {
        var blocks: [String] = []

        // Find all occurrences of {"tool" pattern
        let pattern = #"\{\s*"tool"\s*:\s*""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }

        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))

        for match in matches {
            guard let range = Range(match.range, in: text) else { continue }
            let jsonStart = range.lowerBound

            // Use brace counting to find the matching closing brace
            var braceDepth = 0
            var endIndex: String.Index? = nil

            for i in text[jsonStart...].indices {
                let char = text[i]
                if char == "{" { braceDepth += 1 }
                else if char == "}" {
                    braceDepth -= 1
                    if braceDepth == 0 {
                        endIndex = text.index(after: i)
                        break
                    }
                }
            }

            // If brace counting didn't balance (unescaped content), take to end of text
            let end = endIndex ?? text.endIndex
            let content = String(text[jsonStart..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !content.isEmpty && content.contains("\"tool\"") {
                blocks.append(content)
            }
        }

        return blocks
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

    /// Strategy 1: Standard JSONSerialization
    private static func tryStandardJSON(_ block: String) -> ToolCall? {
        guard let data = block.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        // Support two formats:
        //   A. {"tool": "name", ...params...}            (Ari native / str_replace-style)
        //   B. {"name": "name", "arguments": {...}}      (OpenAI function-calling style)
        let rawTool: String
        var params: [String: String] = [:]

        if let t = json["tool"] as? String {
            rawTool = t
            for (key, value) in json where key != "tool" {
                if let s = value as? String { params[key] = s }
                else if let b = value as? Bool { params[key] = b ? "true" : "false" }
                else if let i = value as? Int { params[key] = String(i) }
                else if let d = value as? Double { params[key] = String(d) }
                else if let arr = value as? [[String: Any]], ["changes", "edits", "todos"].contains(key) {
                    if let d2 = try? JSONSerialization.data(withJSONObject: arr),
                       let str = String(data: d2, encoding: .utf8) { params[key] = str }
                } else if let arr = value as? [Any], key == "todos" {
                    if let d2 = try? JSONSerialization.data(withJSONObject: arr),
                       let str = String(data: d2, encoding: .utf8) { params[key] = str }
                }
            }
        } else if let n = json["name"] as? String, let args = json["arguments"] as? [String: Any] {
            rawTool = n
            for (k, v) in args {
                if let s = v as? String { params[k] = s }
                else if let b = v as? Bool { params[k] = b ? "true" : "false" }
                else if let i = v as? Int { params[k] = String(i) }
                else if let d = v as? Double { params[k] = String(d) }
                else if let arr = v as? [Any],
                        let d2 = try? JSONSerialization.data(withJSONObject: arr),
                        let str = String(data: d2, encoding: .utf8) { params[k] = str }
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
        // Extract "tool" field
        guard let rawTool = extractStringField(named: "tool", from: block),
              let tool = resolveToolName(rawTool) else {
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
            if let regex = try? NSRegularExpression(pattern: fieldPattern) {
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
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .dotMatchesLineSeparators),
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
        if let regex = try? NSRegularExpression(pattern: unquotedPattern),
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

        guard let startRegex = try? NSRegularExpression(pattern: startPattern),
              let endRegex = try? NSRegularExpression(pattern: endPattern),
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
        guard let regex = try? NSRegularExpression(pattern: pattern),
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
    /// Strips all supported XML and non-XML tool call formats.
    static func stripToolCalls(from text: String) -> String {
        var result = text

        let strip: (String) -> Void = { pattern in
            if let regex = try? NSRegularExpression(pattern: pattern) {
                result = regex.stringByReplacingMatches(
                    in: result,
                    range: NSRange(result.startIndex..., in: result),
                    withTemplate: ""
                )
            }
        }

        // 0a: <function_calls>...</function_calls> (Anthropic/Claude)
        strip("<function_calls>[\\s\\S]*?</function_calls>")

        // 0a: Standalone <invoke>...</invoke> blocks (without wrapping function_calls)
        strip("<invoke\\s+name=\"[^\"]+\">[\\s\\S]*?</invoke>")

        // 0b: <tool_call>...</tool_call> (Hermes/Functionary JSON-in-XML)
        strip("<tool_call>[\\s\\S]*?</tool_call>")

        // 0c: Simple element XML where the outer tag is a known tool name or alias
        let allToolNames = Set(knownTools).union(Set(toolNameAliases.keys))
        let toolNames = allToolNames.sorted().joined(separator: "|")
        if !toolNames.isEmpty {
            strip("<(\(toolNames))>[\\s\\S]*?</\\1>")
        }

        // 1: ```tool...``` fenced blocks
        strip("```tool[\\s\\S]*?```")

        // 2: `tool {...}` inline blocks
        strip("`tool\\s*\\{[^`]*\\}`")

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
        guard let regex = try? NSRegularExpression(pattern: resultPattern) else {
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
