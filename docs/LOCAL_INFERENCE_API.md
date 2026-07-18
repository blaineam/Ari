# Ari Local Inference API

A loopback-only HTTP API that lets developer tooling on this device run prompts
through **any model Ari can reach** — OpenAI, Anthropic, Grok, Gemini, Ollama,
AWS Bedrock, Apple Intelligence, and on-device MLX models — without each tool
reimplementing Ari's provider catalog and key handling.

Implementation: [`Ari/LocalAPI/LocalInferenceServer.swift`](../Ari/LocalAPI/LocalInferenceServer.swift)
and [`Ari/LocalAPI/LocalAPIToolProtocol.swift`](../Ari/LocalAPI/LocalAPIToolProtocol.swift).

## Enabling it

**Settings → Local Inference API → Enable.** It is **off by default** — turning a
chat app into a local API server should never happen silently.

Default endpoint: `http://127.0.0.1:8765`.

## Security model

| Control | Behavior |
|---|---|
| **Binding** | Loopback only. `NWParameters.requiredInterfaceType = .loopback` plus every off-device interface in `prohibitedInterfaceTypes`. Verified: connecting via the machine's LAN IP gets no response while `127.0.0.1` works. |
| **Authentication** | **Required on every route, including `/v1/health`.** `Authorization: Bearer <token>`, compared in constant time. The token is 32 random bytes from `SecRandomCopyBytes`, stored in the keychain. |
| **Browser guard** | Any request carrying an `Origin` header is refused with 403, and no CORS headers are ever emitted. `POST` additionally requires `Content-Type: application/json`, which a simple cross-origin form POST cannot set. |
| **Default state** | Off. |
| **Body limit** | 8 MB. |

Loopback is deliberately **not** treated as a trust boundary: any local process —
including a web page issuing a cross-origin form POST — could otherwise drive the
user's paid API keys and, through a client like Knox, its filesystem tools.

### Token handoff

The token lives in the keychain, but that is the *data-protection* keychain
(`keychain-access-groups` + synchronizable), which command-line tools cannot
read. So while the API is **enabled**, Ari also publishes the token to a `0600`
file — the pattern Jupyter and Docker use — and **deletes it when the API is
disabled**:

- Unsandboxed: `~/.ari/local-api-token`
- Sandboxed (macOS): `~/Library/Containers/<bundle id>/Data/.ari/local-api-token`

**Trade-off, stated plainly:** a `0600` file is weaker at rest than the keychain —
readable by any process running as this user, whereas the keychain requires the
app's entitlement. That is the cost of letting local tools connect without manual
copy-paste. For the stronger posture, disable the API when not in use (which
deletes the file) and paste the token from Settings instead.

**Regenerate token** invalidates the old token immediately and republishes.

## Endpoints

### `GET /v1/health`

```json
{ "status": "ok", "app": "Ari", "api_version": 1, "tool_mode": "prompted",
  "tool_mode_detail": "…" }
```

### `GET /v1/models`

Enumerates the live, Fortress-Mode-filtered catalog. Model ids are
`<Provider>::<model id>`.

```json
{ "object": "list", "tool_mode": "prompted",
  "data": [ { "id": "Anthropic::claude-sonnet-4-6", "object": "model",
              "owned_by": "Anthropic", "display_name": "…",
              "ari_provider": "Anthropic", "ari_model_id": "claude-sonnet-4-6",
              "ari_private": false, "tool_mode": "prompted" } ] }
```

`ari_private` mirrors `ModelProvider.isPrivateProvider` — true for models where
data never leaves user-controlled infrastructure (local, Apple Intelligence,
Ollama, Draw Things, Bedrock).

### `POST /v1/chat/completions`

OpenAI-shaped. Accepts `model`, `messages`, optional `tools`, optional
`max_tokens` (default 16384). Returns an OpenAI `chat.completion`, with
`tool_calls` and `finish_reason: "tool_calls"` when the model invokes a tool.

```sh
curl -s http://127.0.0.1:8765/v1/chat/completions \
  -H "Authorization: Bearer $(cat ~/.ari/local-api-token)" \
  -H 'Content-Type: application/json' \
  -d '{"model":"Anthropic::claude-sonnet-4-6",
       "messages":[{"role":"user","content":"hello"}]}'
```

Message folding: `system`/`developer` turns and rendered tool instructions are
prepended to the first user turn; `tool` results become user turns; consecutive
same-role turns are merged (Anthropic rejects non-alternating transcripts). The
final user turn becomes the prompt and the rest becomes history, then dispatch
goes through `IntentModelRouter.respond` — the same path App Intents and the
Watch relay use, so Fortress Mode and keychain handling are enforced identically.

## Tool calling — `tool_mode: "prompted"`

**Ari has no native provider tool-calling anywhere.** Nothing in
`ModelClients.swift` ever sends a `tools` array upstream; the in-app agent
describes tools in the system prompt and scrapes calls out of the response
(`CodeSessionManager.swift` even instructs models *not* to use their native
function-calling). This endpoint follows the same design, which is what makes it
work on **every** backend — including on-device MLX, which has no
function-calling API at all.

Consequences callers must handle:

1. **Reliability varies by model.** `/v1/models` and `/v1/health` report
   `tool_mode: "prompted"` rather than implying native support. Clients that
   depend on tool use should probe a model before trusting it.
2. **External tool names are matched exactly.** The in-app `ToolCallParser`
   resolves names against a hardcoded `knownTools` allowlist and repairs misses
   via alias table, token overlap, and Levenshtein distance. That is right for a
   fixed in-app tool set but would be **silent corruption** for a caller's schema
   (`list_dir` would become Ari's `list_files`). `LocalAPIToolProtocol` therefore
   implements a **strict** parser: caller-declared names only, no aliasing, no
   fuzzy correction. Unrecognized output is reported as unparsed, never guessed.

### Observed model behavior (2026-07-18)

| Model | Emits tool calls | Sustains a multi-turn agentic loop |
|---|---|---|
| `Anthropic::claude-sonnet-4-6` | yes | yes — 104 calls in a real audit |
| `OpenAI::gpt-5.5` | yes | not measured |
| `Apple Intelligence::apple-intelligence` | yes | no — exhausts its context window |
| `Local::gemma-4-e4b-it-4bit` (MLX) | yes, on trivial prompts | no — narrates intent instead of calling |

On-device models are *reachable* through this API but, as of this writing, cannot
complete a long agentic task. The limits are context window and protocol
adherence, not the transport.

## Known limitations

- **No streaming.** `IntentModelRouter.respond` returns final text only, so
  responses are non-streamed. SSE would need a streaming variant of that path.
- **No image input** through the endpoint yet, though the underlying router
  supports `imageDataArray`.
- Connections are closed after each response (no keep-alive), matching
  `LocalHTTPServer`. Clients doing slow, long runs should not pool sockets.
