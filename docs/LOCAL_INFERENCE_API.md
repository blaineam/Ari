# Ari Local Inference API

A loopback-only HTTP API that lets developer tooling on this device run prompts
through **any model Ari can reach** — OpenAI, Anthropic, Grok, Gemini, Ollama,
AWS Bedrock, Apple Intelligence, and on-device MLX models — without each tool
reimplementing Ari's provider catalog and key handling.

Implementation: [`Ari/LocalAPI/LocalInferenceServer.swift`](../Ari/LocalAPI/LocalInferenceServer.swift)
and [`Ari/LocalAPI/LocalAPIToolProtocol.swift`](../Ari/LocalAPI/LocalAPIToolProtocol.swift).

## Ari makes the calls — clients never receive provider credentials

This is the central point of the design, so it is worth stating precisely.

A client sends a **prompt**. Ari resolves the model, pulls the matching provider
credential from **its own keychain**, calls the provider, and returns the
**text**. The provider key never crosses the socket.

Concretely:

- Nothing in `Ari/LocalAPI/` reads, stores, or references a provider API key.
  Credentials are fetched inside `IntentModelRouter.respond` and handed straight
  to the provider client.
- Provider keys are only ever written into an **outbound `Authorization` header**
  on Ari's own HTTPS request. They are never placed in a response body, an error
  message, or a log line.
- `/v1/models` returns catalog metadata (id, provider, display name) — no secrets.
- As defence in depth, upstream error text is passed through
  `redactSecrets(_:)`, which strips anything shaped like a credential
  (`sk-…`, `xai-…`, `AKIA…`, `AIza…`, bearer tokens) before it reaches a client.
  No provider is known to echo keys; this guards the one channel where upstream
  bytes reach the caller at all.

So a compromised client can **spend** your credits while the API is enabled. It
cannot **steal your keys** or use them anywhere else. Revoking access is turning
the toggle off or regenerating the token — not rotating every provider key.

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

### Token handoff — keychain, no file on disk

On macOS the token is stored as a generic password in the **login keychain**:

| | |
|---|---|
| Service | `ari-local-api` |
| Account | your macOS short username |
| Read it | `security find-generic-password -s ari-local-api -w` |

This is deliberately a *different* keychain from the one holding provider API
keys. Provider keys live in the data-protection keychain (`keychain-access-groups`
+ synchronizable), locked to Ari and unreadable by any command-line tool — which
is exactly right, because nothing outside Ari ever needs them. This token has the
opposite job: it exists to be handed to another local process, so it lives where
a client can read it. Knox already reads its own key the same way
(`knox-anthropic-api`), so no new mechanism was needed.

Nothing is written to the filesystem.

**Expect a keychain prompt the first time a client reads it.** The item is created
with the default ACL, so only Ari is pre-trusted; macOS asks the user to approve
any other program. That prompt is a feature — an explicit, per-client consent
gate that a plaintext file could never provide. "Always Allow" persists it.

**Regenerate token** in Settings invalidates the old token immediately.

### `ARI_LOCAL_API_TOKEN` (automation / CI)

Setting `ARI_LOCAL_API_TOKEN` in Ari's launch environment pins the token and
skips the keychain entirely (nothing is persisted):

```sh
ARI_LOCAL_API_TOKEN="ari-$(openssl rand -hex 32)" open -a Ari
```

This exists because the keychain handoff is deliberately one-directional. Ari can
write its own item, but a **sandboxed** app cannot silently adopt an item created
by another program — the sandbox keychain check denies it even with an allow-all
ACL — and an external reader needs interactive approval. Neither works unattended.

It is not a weakening of the model: setting it requires control of Ari's launch
environment, which is strictly more access than reading the token would grant.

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

OpenAI chat-completions shape. Accepts `model`, `messages`, `tools`, `stream`,
and `max_tokens` (default 16384); unknown fields are ignored. Returns a
`chat.completion` with `usage`, `logprobs: null`, and `tool_calls` +
`finish_reason: "tool_calls"` when the model invokes a tool.

`stream: true` returns **Server-Sent Events** in the `chat.completion.chunk`
shape, terminated by `data: [DONE]`. Because `IntentModelRouter.respond` produces
final text only, the answer is emitted as one content delta rather than token by
token — a valid SSE stream that stock clients consume correctly, just not
incremental.

Errors use OpenAI's envelope, so SDKs map them to their own typed errors:

```json
{ "error": { "message": "…", "type": "invalid_request_error",
             "param": null, "code": "model_not_found" } }
```

**`usage` is estimated.** Ari's provider clients don't surface upstream token
counts, so counts are derived from character length (~4 chars/token) and marked
`"ari_estimated": true`. Don't bill against them.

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

## Ollama-compatible endpoints

For tools that speak Ollama rather than OpenAI:

- `GET /api/tags` — model list in Ollama's shape. `size`/`digest` are `0`/`""`
  because Ari does not expose weights; inventing values would be worse than
  reporting none.
- `POST /api/chat` — NDJSON when `stream` is true (the Ollama default), a single
  JSON object when false.

**The stock `ollama` CLI cannot talk to this endpoint.** Ollama has no notion of
authentication, so `OLLAMA_HOST=127.0.0.1:8765 ollama list` gets a 401. Dropping
auth to accommodate it would let any local process spend the user's credits, so
auth stays. Any Ollama *client library* that can set an `Authorization` header
works fine.

## Verified interoperability

Checked against the unmodified official **`openai` Python SDK 2.46.0** pointed at
`base_url="http://127.0.0.1:8765/v1"`, with no Ari-specific code:

| Call | Result |
|---|---|
| `client.models.list()` | 59 models |
| `client.chat.completions.create(...)` | text + `usage` |
| `stream=True` | deltas assembled correctly |
| `tools=[...]` | `finish_reason="tool_calls"`, parsed `tool_calls` |
| tool round-trip (`role: "tool"` back in) | final answer incorporating the result |
| unknown model | raises `NotFoundError` (typed from the error envelope) |

## Known limitations

- **Streaming is not incremental.** SSE is emitted as a single content delta once
  the full answer is ready (see above).
- **No image input** through the endpoint yet, though the underlying router
  supports `imageDataArray`.
- **`usage` counts are estimates**, not metered values.
- Connections are closed after each response (no keep-alive), matching
  `LocalHTTPServer`. Clients doing slow, long runs should not pool sockets.
