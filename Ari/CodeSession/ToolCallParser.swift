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
            let path = parameters["path"] ?? "file"
            let contentLen = parameters["content"]?.count ?? 0
            return "Write to \(path) (\(contentLen) chars)"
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
        ["read_file", "list_files", "web_search", "web_fetch", "search_files", "diff_files"].contains(tool)
    }

    /// Whether this tool call is an MCP tool
    var isMCPTool: Bool {
        tool.hasPrefix("mcp:")
    }

    /// Whether this tool call is a file operation (read, write, or edit)
    /// that can potentially be auto-approved if the path is confined to the workspace.
    var isFileOperation: Bool {
        ["read_file", "write_file", "edit_file", "list_files"].contains(tool)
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
}

// MARK: - Known tool names

private let knownTools: Set<String> = ["read_file", "write_file", "edit_file", "list_files", "run_command", "web_search", "web_fetch", "search_files", "diff_files"]

/// Check if a tool name is valid (known built-in or MCP-prefixed)
private func isValidToolName(_ name: String) -> Bool {
    knownTools.contains(name) || name.hasPrefix("mcp:")
}

// MARK: - Parser

class ToolCallParser {
    /// Parse tool calls from LLM output text.
    /// Tries multiple extraction strategies to handle different LLM output formats:
    ///   1. ```tool\n{json}\n```  (fenced code blocks — preferred)
    ///   2. `tool {json}`         (inline backtick blocks — some LLMs do this)
    ///   3. Bare {"tool": "..."}  (no markers at all — catch-all)
    static func parse(from text: String) -> [ToolCall] {
        var calls: [ToolCall] = []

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
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tool = json["tool"] as? String,
              isValidToolName(tool) else {
            return nil
        }

        var params: [String: String] = [:]
        for (key, value) in json where key != "tool" {
            if let s = value as? String { params[key] = s }
            else if let b = value as? Bool { params[key] = b ? "true" : "false" }
            else if let i = value as? Int { params[key] = String(i) }
            else if let d = value as? Double { params[key] = String(d) }
        }

        var call = ToolCall(tool: tool, parameters: params)
        call.rawJSON = block
        return call
    }

    /// Strategy 2: Regex-based extraction for malformed JSON
    /// LLMs frequently emit unescaped quotes, triple-quotes, newlines etc. inside JSON string values.
    /// This extracts fields by pattern matching rather than JSON parsing.
    private static func tryRegexExtraction(_ block: String) -> ToolCall? {
        // Extract "tool" field
        guard let tool = extractStringField(named: "tool", from: block),
              isValidToolName(tool) else {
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
            // For edit_file, search and replace can also contain code with quotes
            if let search = extractFieldBetween(named: "search", andNext: "replace", from: block) {
                params["search"] = search
            }
            if let replace = extractLastStringField(named: "replace", from: block) {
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

        guard !params.isEmpty || ["list_files"].contains(tool) else { return nil }

        var call = ToolCall(tool: tool, parameters: params)
        call.rawJSON = block
        return call
    }

    // MARK: - Field Extraction Helpers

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

    /// Remove tool call blocks from text (for display purposes)
    static func stripToolCalls(from text: String) -> String {
        var result = text

        // Remove ```tool...``` blocks
        if let regex = try? NSRegularExpression(pattern: "```tool[\\s\\S]*?```") {
            result = regex.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: ""
            )
        }

        // Remove `tool {...}` inline blocks
        if let regex = try? NSRegularExpression(pattern: "`tool\\s*\\{[^`]*\\}`") {
            result = regex.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: ""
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
            default: icon = "🔧"
            }

            let status = isError ? "failed" : "success"
            let truncated = truncateOutput(body, maxLines: 6, maxChars: 400)
            parts.append("\(icon) **\(toolName)** — \(status)\n\(truncated)")
        }

        return parts.isEmpty ? content : parts.joined(separator: "\n\n---\n\n")
    }
}
