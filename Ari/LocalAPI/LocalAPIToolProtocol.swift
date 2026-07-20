//
//  LocalAPIToolProtocol.swift
//  Ari
//
//  Tool-calling bridge for the local inference API.
//
//  WHY THIS EXISTS (and why it does NOT reuse ToolCallParser):
//
//  Ari has no native provider tool-calling. Nothing in ModelClients.swift ever
//  sends a `tools` array to OpenAI/Anthropic/Gemini/etc — tool descriptions go
//  into the system prompt as text and ToolCallParser scrapes markers back out
//  of the response. That text protocol is model-agnostic, which is exactly what
//  makes it useful here: it works on every backend Ari can reach, including
//  on-device MLX, which has no function-calling API at all.
//
//  But ToolCallParser is the WRONG parser for external callers. It resolves
//  tool names against a hardcoded `knownTools` whitelist (ToolCallParser.swift)
//  and, when a name misses, silently rewrites it via alias table, token-overlap
//  matching, and Levenshtein edit distance. An external caller asking for
//  `list_dir` would get its call silently rewritten to Ari's `list_files`;
//  `grep` and `done` would be fuzzy-corrected into unrelated tools or dropped.
//  For an in-app agent that fuzziness is a feature (it repairs model typos
//  against a fixed tool set). For a foreign tool schema it is silent data
//  corruption — the caller would receive plausible-looking results for tools it
//  never asked for.
//
//  So this file implements a STRICT parser: caller-declared tool names only,
//  exact match, no aliasing, no fuzzy correction. Anything unrecognized is
//  reported as unparsed rather than guessed at.
//

import Foundation

// MARK: - Wire types

/// An OpenAI-style tool ("function") definition supplied by the API caller.
struct LocalAPIToolDefinition: Equatable {
    var name: String
    var description: String
    /// Raw JSON-Schema object for the tool's parameters, as supplied.
    var parametersSchema: [String: Any]

    static func == (lhs: LocalAPIToolDefinition, rhs: LocalAPIToolDefinition) -> Bool {
        lhs.name == rhs.name && lhs.description == rhs.description
    }
}

/// A tool invocation recovered from model output.
struct LocalAPIToolCall: Equatable {
    var id: String
    var name: String
    /// Argument values, JSON-encoded as a string (OpenAI `arguments` shape).
    var argumentsJSON: String
}

// MARK: - Prompt rendering

enum LocalAPIToolProtocol {

    /// Render caller-supplied tool definitions into a system-prompt fragment
    /// instructing the model to emit Ari's bare-JSON tool markers.
    ///
    /// The format deliberately matches the one ToolCallParser already teaches
    /// models elsewhere in Ari (`{"tool": "...", ...params}`), because that is
    /// the shape Ari's system prompts have always used and the shape models
    /// have proven willing to emit — including small local ones.
    static func renderToolInstructions(_ tools: [LocalAPIToolDefinition]) -> String {
        guard !tools.isEmpty else { return "" }

        var out = """

        # Tool use

        You can call tools. To call a tool, emit a JSON object ON ITS OWN LINE, \
        wrapped in a fenced block tagged `tool`, like this:

        ```tool
        {"tool": "TOOL_NAME", "param": "value"}
        ```

        Rules:
        - Emit ONE tool call per fenced block. You may emit several blocks.
        - Use ONLY the exact tool names listed below. Do not invent or abbreviate names.
        - Parameter values must be JSON strings, numbers, or booleans.
        - After a tool call, STOP and wait. The results are returned to you in the next message.
        - Do not describe a tool call in prose instead of emitting it — an unemitted call does nothing.

        ## Available tools

        """

        for tool in tools {
            out += "\n### \(tool.name)\n\(tool.description)\n"
            let props = tool.parametersSchema["properties"] as? [String: Any] ?? [:]
            let required = Set((tool.parametersSchema["required"] as? [String]) ?? [])
            if props.isEmpty {
                out += "Parameters: none\n"
            } else {
                out += "Parameters:\n"
                for key in props.keys.sorted() {
                    let spec = props[key] as? [String: Any] ?? [:]
                    let type = spec["type"] as? String ?? "string"
                    let desc = spec["description"] as? String
                    let req = required.contains(key) ? "required" : "optional"
                    out += "- `\(key)` (\(type), \(req))"
                    if let desc, !desc.isEmpty { out += " — \(desc)" }
                    out += "\n"
                }
            }
            // Concrete example: models (especially small ones) copy examples far
            // more reliably than they follow prose schemas.
            var example: [String] = ["\"tool\": \"\(tool.name)\""]
            for key in required.sorted() {
                let spec = props[key] as? [String: Any] ?? [:]
                let type = spec["type"] as? String ?? "string"
                example.append("\"\(key)\": \(type == "integer" || type == "number" ? "1" : "\"...\"")")
            }
            out += "Example:\n```tool\n{\(example.joined(separator: ", "))}\n```\n"
        }

        return out
    }

    /// Format tool results for feeding back to the model as a user turn.
    static func renderToolResults(_ results: [(name: String, content: String)]) -> String {
        guard !results.isEmpty else { return "" }
        var out = "Tool results:\n"
        for r in results {
            out += "\n<result tool=\"\(r.name)\">\n\(r.content)\n</result>\n"
        }
        out += "\nContinue. Emit more tool calls if you need more information, "
        out += "or give your final answer.\n"
        return out
    }

    // MARK: - Strict parsing

    /// Extract tool calls from model output, accepting ONLY the exact names in
    /// `allowedNames`. No aliasing, no fuzzy matching, no edit-distance repair.
    ///
    /// Returns the recovered calls plus the response text with tool blocks
    /// stripped, so a caller can surface any prose the model wrote alongside.
    static func parseToolCalls(
        from text: String,
        allowedNames: Set<String>
    ) -> (calls: [LocalAPIToolCall], strippedText: String) {

        var calls: [LocalAPIToolCall] = []
        var consumedRanges: [Range<String.Index>] = []
        var seq = 0

        // Collect candidate JSON objects from three shapes, in priority order.
        // Each candidate carries the source range so we can strip it later.
        var candidates: [(json: String, range: Range<String.Index>)] = []
        candidates += fencedToolBlocks(in: text)
        candidates += xmlInvokeBlocks(in: text)
        candidates += bareToolObjects(in: text)

        for candidate in candidates {
            // Skip candidates that overlap something already consumed — a fenced
            // block also matches the bare-object scan.
            if consumedRanges.contains(where: { $0.overlaps(candidate.range) }) { continue }

            guard let obj = jsonObject(from: candidate.json) else { continue }

            // Accept both {"tool": "x", ...} and {"name": "x", "arguments": {...}}.
            var name: String?
            var args: [String: Any] = [:]

            if let t = obj["tool"] as? String {
                name = t
                args = obj.filter { $0.key != "tool" }
            } else if let n = obj["name"] as? String {
                name = n
                if let inner = obj["arguments"] as? [String: Any] {
                    args = inner
                } else if let innerStr = obj["arguments"] as? String,
                          let parsed = jsonObject(from: innerStr) {
                    args = parsed
                } else {
                    args = obj.filter { $0.key != "name" }
                }
            }

            // STRICT GATE: exact membership only. This is the whole point of
            // this parser — an unknown name is reported as unparsed, never
            // repaired into a different tool.
            guard let resolved = name, allowedNames.contains(resolved) else { continue }

            let argData = (try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys])) ?? Data("{}".utf8)
            seq += 1
            calls.append(LocalAPIToolCall(
                id: "call_\(seq)",
                name: resolved,
                argumentsJSON: String(data: argData, encoding: .utf8) ?? "{}"
            ))
            consumedRanges.append(candidate.range)
        }

        // Strip consumed spans back-to-front so earlier indices stay valid.
        var stripped = text
        for range in consumedRanges.sorted(by: { $0.lowerBound > $1.lowerBound }) {
            stripped.replaceSubrange(range, with: "")
        }
        stripped = stripped.trimmingCharacters(in: .whitespacesAndNewlines)

        return (calls, stripped)
    }

    // MARK: - Block extraction

    /// ```tool\n{...}\n``` — also accepts ```json and bare ``` fences whose
    /// body starts with a `{"tool"` / `{"name"` object.
    private static func fencedToolBlocks(in text: String) -> [(json: String, range: Range<String.Index>)] {
        var out: [(String, Range<String.Index>)] = []
        let ns = text as NSString
        let pattern = "```(?:tool|json|tool_call)?\\s*\\n?(\\{[\\s\\S]*?\\})\\s*\\n?```"
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard m.numberOfRanges > 1,
                  let full = Range(m.range, in: text) else { continue }
            let body = ns.substring(with: m.range(at: 1))
            out.append((body, full))
        }
        return out
    }

    /// <function_calls><invoke name="tool"><parameter name="p">v</parameter></invoke>
    /// Claude-family models reach for this shape even when not asked to.
    private static func xmlInvokeBlocks(in text: String) -> [(json: String, range: Range<String.Index>)] {
        var out: [(String, Range<String.Index>)] = []
        let ns = text as NSString
        let pattern = "<invoke\\s+name=\"([^\"]+)\"\\s*>([\\s\\S]*?)</invoke>"
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let paramPattern = "<parameter\\s+name=\"([^\"]+)\"\\s*>([\\s\\S]*?)</parameter>"
        guard let paramRe = try? NSRegularExpression(pattern: paramPattern) else { return [] }

        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard m.numberOfRanges > 2, let full = Range(m.range, in: text) else { continue }
            let name = ns.substring(with: m.range(at: 1))
            let body = ns.substring(with: m.range(at: 2))
            var obj: [String: Any] = ["tool": name]
            let bodyNS = body as NSString
            for pm in paramRe.matches(in: body, range: NSRange(location: 0, length: bodyNS.length)) {
                guard pm.numberOfRanges > 2 else { continue }
                let k = bodyNS.substring(with: pm.range(at: 1))
                let v = bodyNS.substring(with: pm.range(at: 2))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                obj[k] = v
            }
            if let data = try? JSONSerialization.data(withJSONObject: obj),
               let json = String(data: data, encoding: .utf8) {
                out.append((json, full))
            }
        }
        return out
    }

    /// Bare `{"tool": ...}` / `{"name": ..., "arguments": ...}` anywhere in the
    /// text. Brace-depth walk so nested objects survive.
    private static func bareToolObjects(in text: String) -> [(json: String, range: Range<String.Index>)] {
        var out: [(String, Range<String.Index>)] = []
        for marker in ["{\"tool\"", "{ \"tool\"", "{\"name\"", "{ \"name\""] {
            var searchStart = text.startIndex
            while let found = text.range(of: marker, range: searchStart..<text.endIndex) {
                if let end = matchingBrace(in: text, from: found.lowerBound) {
                    let range = found.lowerBound...end
                    out.append((String(text[range]), found.lowerBound..<text.index(after: end)))
                    searchStart = text.index(after: end)
                } else {
                    searchStart = found.upperBound
                }
                if searchStart >= text.endIndex { break }
            }
        }
        return out
    }

    /// Walk from an opening brace to its matching close, respecting strings and
    /// backslash escapes.
    private static func matchingBrace(in text: String, from start: String.Index) -> String.Index? {
        var depth = 0
        var inString = false
        var escaped = false
        var i = start
        while i < text.endIndex {
            let c = text[i]
            if escaped { escaped = false }
            else if c == "\\" && inString { escaped = true }
            else if c == "\"" { inString.toggle() }
            else if !inString {
                if c == "{" { depth += 1 }
                else if c == "}" {
                    depth -= 1
                    if depth == 0 { return i }
                }
            }
            i = text.index(after: i)
        }
        return nil
    }

    private static func jsonObject(from string: String) -> [String: Any]? {
        guard let data = string.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
