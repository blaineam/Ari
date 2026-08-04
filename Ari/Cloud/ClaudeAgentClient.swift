//
//  ClaudeAgentClient.swift
//  Ari
//
//  The Claude Agent provider: a chat turn executed by the user's own Claude
//  Code CLI, billed to their Claude subscription rather than to API credits.
//
//  Shape notes, since this provider is unlike every other one in ModelClients:
//
//  • There is no HTTP request and no API key. Auth lives in the CLI's own
//    keychain entry; Ari never sees, stores or proxies those credentials.
//  • History is NOT re-sent each turn. The CLI keeps the conversation
//    server-side and we reconnect to it with --resume, so only the new user
//    message goes over stdin. A fresh session gets a compact transcript
//    preamble so switching providers mid-conversation doesn't lose the thread.
//  • Cost is zero by construction on a subscription, so `total_cost_usd` is
//    deliberately not surfaced as a price — token counts still are.
//

import Foundation

extension CloudModelClient {

    /// Models offered by this provider. These are CLI aliases rather than API
    /// ids: the CLI resolves an alias to whatever the subscription currently
    /// entitles, which is what keeps this list from going stale every release.
    static let claudeAgentModels = [
        "opus",
        "sonnet",
        "haiku",
        "fable"
    ]

    static let claudeAgentDefaultModel = "sonnet"

    /// Run one chat turn through the Claude Code CLI, streaming as it goes.
    ///
    /// - Parameter conversationID: used to resume the matching CLI session.
    ///   Pass nil for one-off turns (title generation, App Intents) — they get
    ///   a throwaway session and full context in the prompt.
    func makeClaudeAgentRequestStreaming(
        prompt: String,
        model: String,
        history: [Chat] = [],
        imageData: Data? = nil,
        imageDataArray: [Data] = [],
        systemPrompt: String = "",
        conversationID: UUID? = nil
    ) async throws -> String {
        #if os(macOS)
        await setOutput(to: "")

        let resolvedModel = model.isEmpty ? Self.claudeAgentDefaultModel : model

        // Resume when we already own a session for this conversation. A brand
        // new session needs the backstory, since the CLI has never seen it.
        let existingSession = conversationID.flatMap { ClaudeAgentSessionStore.sessionID(for: $0) }
        let freshSessionID = UUID().uuidString
        let needsPreamble = existingSession == nil && !history.isEmpty

        do {
            let outcome = try await runTurn(
                prompt: prompt,
                model: resolvedModel,
                systemPrompt: systemPrompt,
                history: history,
                images: imageDataArray.isEmpty ? (imageData.map { [$0] } ?? []) : imageDataArray,
                resumeSessionID: existingSession,
                newSessionID: freshSessionID,
                includePreamble: needsPreamble
            )
            if let conversationID, let sessionID = outcome.sessionID {
                ClaudeAgentSessionStore.setSessionID(sessionID, for: conversationID)
            }
            return outcome.text
        } catch ClaudeAgentError.agentError(let detail) where existingSession != nil && Self.looksLikeDeadSession(detail) {
            // The stored session was pruned from ~/.claude (or belongs to a Mac
            // this conversation synced in from). Start over with the transcript
            // rather than dead-ending a chat the user can see on screen.
            print("⚠️ [ClaudeAgent] Session \(existingSession!) unusable, starting a new one")
            conversationID.map { ClaudeAgentSessionStore.clear(for: $0) }
            let retryID = UUID().uuidString
            let outcome = try await runTurn(
                prompt: prompt,
                model: resolvedModel,
                systemPrompt: systemPrompt,
                history: history,
                images: imageDataArray.isEmpty ? (imageData.map { [$0] } ?? []) : imageDataArray,
                resumeSessionID: nil,
                newSessionID: retryID,
                includePreamble: !history.isEmpty
            )
            if let conversationID, let sessionID = outcome.sessionID {
                ClaudeAgentSessionStore.setSessionID(sessionID, for: conversationID)
            }
            return outcome.text
        }
        #else
        throw ClaudeAgentError.unsupportedPlatform
        #endif
    }

    #if os(macOS)

    private struct TurnOutcome {
        var text: String
        var sessionID: String?
    }

    private static func looksLikeDeadSession(_ detail: String) -> Bool {
        let lower = detail.lowercased()
        return lower.contains("no conversation found")
            || lower.contains("session not found")
            || lower.contains("could not find session")
    }

    private func runTurn(
        prompt: String,
        model: String,
        systemPrompt: String,
        history: [Chat],
        images: [Data],
        resumeSessionID: String?,
        newSessionID: String,
        includePreamble: Bool
    ) async throws -> TurnOutcome {

        var arguments = [
            "run",
            "--print",
            "--output-format", "stream-json",
            "--input-format", "stream-json",
            "--verbose",
            "--include-partial-messages",
            "--model", model,
            // Pure chat: no file access, no shell, no web. The user picked a
            // chat provider, not an agent with a foothold in their filesystem.
            "--tools", "",
            // Ignore the user's own CLAUDE.md, hooks and settings — their coding
            // setup has no business steering an Ari chat.
            "--setting-sources", "",
            "--mcp-config", "{\"mcpServers\":{}}",
            "--strict-mcp-config",
            "--system-prompt", Self.claudeAgentSystemPrompt(systemPrompt)
        ]

        if let resumeSessionID {
            arguments += ["--resume", resumeSessionID]
        } else {
            arguments += ["--session-id", newSessionID]
        }

        let collector = TurnCollector()
        let process = ClaudeAgentProcess()

        let userMessage = Self.buildUserMessage(
            prompt: prompt,
            images: images,
            preamble: includePreamble ? Self.transcriptPreamble(history, systemPrompt: systemPrompt) : nil
        )

        // Deltas arrive on a reader thread and are handed to the main actor as
        // separate tasks, which are not guaranteed to run in the order they
        // were created. Each update carries the whole message so far, so a task
        // that lands late would rewind the visible text. Only ever move forward.
        let gate = MonotonicTextGate()

        let exitCode: Int32 = try await withTaskCancellationHandler {
            try await process.execute(
                arguments: arguments,
                onLine: { [weak self] line in
                    guard let event = TurnCollector.parse(line) else { return }
                    let update = collector.ingest(event)
                    if let text = update.streamedText {
                        Task { @MainActor in
                            guard gate.allow(text.count) else { return }
                            await self?.setOutput(to: text)
                        }
                    }
                    if update.turnFinished {
                        process.closeInput()
                    }
                },
                onStart: { proc in
                    proc.send(userMessage)
                }
            )
        } onCancel: {
            // NSUserUnixTask children can't be signalled — asking the session
            // to interrupt over stdin is the only stop available.
            process.interrupt()
            process.closeInput()
        }

        if Task.isCancelled {
            let partial = collector.finalText
            await setOutput(to: partial.isEmpty ? "…" : partial)
            throw CancellationError()
        }

        if let failure = collector.failure {
            throw failure
        }

        guard exitCode == 0 else {
            throw ClaudeAgentError.launchFailed("Claude Code exited with status \(exitCode)")
        }

        lastInputTokens = collector.inputTokens
        lastOutputTokens = collector.outputTokens

        let text = collector.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = text.isEmpty ? "..." : text
        await setOutput(to: resolved)
        return TurnOutcome(text: resolved, sessionID: collector.sessionID)
    }

    /// Ari's persona replaces Claude Code's coding-agent prompt outright —
    /// otherwise the model introduces itself as a CLI tool in a chat app.
    private static func claudeAgentSystemPrompt(_ systemPrompt: String) -> String {
        let base = "You are a helpful assistant named Ari. You are answering in a chat app, not a terminal. Respond conversationally in Markdown."
        return systemPrompt.isEmpty ? base : "\(base)\n\n\(systemPrompt)"
    }

    private static func buildUserMessage(prompt: String, images: [Data], preamble: String?) -> [String: Any] {
        var blocks: [[String: Any]] = []

        if let preamble, !preamble.isEmpty {
            blocks.append(["type": "text", "text": preamble])
        }
        blocks.append(["type": "text", "text": prompt])

        for image in images {
            blocks.append([
                "type": "image",
                "source": [
                    "type": "base64",
                    "media_type": "image/jpeg",
                    "data": image.base64EncodedString()
                ]
            ])
        }

        return [
            "type": "user",
            "message": ["role": "user", "content": blocks],
            "parent_tool_use_id": NSNull()
        ]
    }

    /// Compact transcript for a session that has no server-side history yet.
    private static func transcriptPreamble(_ history: [Chat], systemPrompt: String) -> String {
        let trimmed = ToolCallParser.pruneToolOutputs(from: history)
            .suffix(CodeSessionNativeTools.historyTurnLimit(systemPrompt: systemPrompt))
        guard !trimmed.isEmpty else { return "" }

        let lines = trimmed.map { chat -> String in
            let speaker = chat.role == .user ? "User" : "Assistant"
            return "\(speaker): \(chat.content)"
        }
        return """
        Here is the conversation so far, for context. Continue it naturally; do not summarize it back.

        \(lines.joined(separator: "\n\n"))

        ---
        """
    }

    #endif
}

#if os(macOS)

/// Drops streamed updates that would move the visible text backwards.
/// Evaluated on the main actor at delivery time, not at parse time — the
/// reordering it guards against happens in between.
@MainActor
final class MonotonicTextGate {
    private var longestSeen = 0

    nonisolated init() {}

    func allow(_ length: Int) -> Bool {
        guard length > longestSeen else { return false }
        longestSeen = length
        return true
    }
}

/// Accumulates one turn's worth of stream-json events.
///
/// Text is taken from partial deltas when they arrive and from whole assistant
/// messages when they don't, never both — the two carry the same content, and
/// which one shows up depends on CLI version and on whether partial streaming
/// was honoured for that request.
final class TurnCollector: @unchecked Sendable {

    struct Update {
        var streamedText: String?
        var turnFinished: Bool
    }

    private let lock = NSLock()
    private var deltaText = ""
    private var messageText = ""
    private var sawDeltas = false
    private var resultText: String?

    private(set) var sessionID: String?
    private(set) var inputTokens: Int = 0
    private(set) var outputTokens: Int = 0
    private(set) var failure: ClaudeAgentError?

    var finalText: String {
        lock.lock()
        defer { lock.unlock() }
        if sawDeltas, !deltaText.isEmpty { return deltaText }
        if !messageText.isEmpty { return messageText }
        return resultText ?? ""
    }

    static func parse(_ line: String) -> [String: Any]? {
        guard let data = line.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    func ingest(_ event: [String: Any]) -> Update {
        lock.lock()
        defer { lock.unlock() }

        if let sid = event["session_id"] as? String, !sid.isEmpty {
            sessionID = sid
        }

        switch event["type"] as? String {
        case "system":
            return Update(streamedText: nil, turnFinished: false)

        case "stream_event":
            // Token-level deltas, wrapping the raw Anthropic SSE event.
            guard let inner = event["event"] as? [String: Any],
                  inner["type"] as? String == "content_block_delta",
                  let delta = inner["delta"] as? [String: Any],
                  delta["type"] as? String == "text_delta",
                  let text = delta["text"] as? String else {
                return Update(streamedText: nil, turnFinished: false)
            }
            sawDeltas = true
            deltaText += text
            return Update(streamedText: deltaText, turnFinished: false)

        case "assistant":
            guard let message = event["message"] as? [String: Any] else {
                return Update(streamedText: nil, turnFinished: false)
            }
            // An auth failure is delivered as an ordinary assistant message
            // with an error marker — and exit status 0 — so this is the only
            // place it can be caught.
            if let errorKind = event["error"] as? String {
                failure = errorKind == "authentication_failed"
                    ? .notSignedIn
                    : .agentError(Self.textBlocks(message).joined(separator: "\n"))
                return Update(streamedText: nil, turnFinished: true)
            }
            if let usage = message["usage"] as? [String: Any] {
                inputTokens = (usage["input_tokens"] as? Int) ?? inputTokens
                outputTokens = (usage["output_tokens"] as? Int) ?? outputTokens
            }
            let blocks = Self.textBlocks(message).joined()
            guard !blocks.isEmpty else { return Update(streamedText: nil, turnFinished: false) }
            messageText += blocks
            // Only drive the UI from whole messages when deltas never came;
            // otherwise the text would be appended twice.
            return Update(streamedText: sawDeltas ? nil : messageText, turnFinished: false)

        case "result":
            if let usage = event["usage"] as? [String: Any] {
                inputTokens = (usage["input_tokens"] as? Int) ?? inputTokens
                outputTokens = (usage["output_tokens"] as? Int) ?? outputTokens
            }
            let text = event["result"] as? String
            resultText = text
            if (event["is_error"] as? Bool) == true, failure == nil {
                let detail = text ?? "Claude Code reported an error."
                failure = detail.lowercased().contains("not logged in")
                    ? .notSignedIn
                    : .agentError(detail)
            }
            return Update(streamedText: nil, turnFinished: true)

        default:
            return Update(streamedText: nil, turnFinished: false)
        }
    }

    private static func textBlocks(_ message: [String: Any]) -> [String] {
        guard let content = message["content"] as? [[String: Any]] else { return [] }
        return content.compactMap { block in
            guard block["type"] as? String == "text" else { return nil }
            return block["text"] as? String
        }
    }
}

#endif
