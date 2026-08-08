# Reference: model provider matrix

Providers as declared in `ModelProvider` (`Cloud/ModelClients.swift:7`).

The **Quirks** column is deliberately thin right now. P0-06 fills it in while splitting
`ModelClients.swift`, and that captured knowledge is the main input to Phase 1 area E.
If you are doing P0-06 and you learn something about a provider's streaming shape, it
belongs here, not in a commit message.

---

| Provider | Raw value | Private¹ | Serialized² | Port phase | Notes |
| --- | --- | --- | --- | --- | --- |
| `local` | `Local` | yes | **yes** | 1 | MLX on Apple, **llama.cpp/GGUF elsewhere**. Catalog diverges. |
| `appleIntelligence` | `Apple Intelligence` | yes | no³ | — | Apple-only. Substituted by Phi Silica (Win) / Gemini Nano (Android). |
| `openai` | `OpenAI` | no | no | 1 | Also carries the Sora video path (Phase 3). |
| `anthropic` | `Anthropic` | no | no | 1 | |
| `claudeAgent` | `Claude Agent` | **no**⁴ | yes | — | **Not ported.** Spawns the Claude Code CLI; macOS only. |
| `grok` | `Grok` | no | no | 1 | `GrokAuthService.swift` is 36 KB — auth is non-trivial. |
| `gemini` | `Gemini` | no | no | 1 | |
| `ollama` | `Ollama` | yes | **yes** | 1 | User-hosted. Best local-network test target. |
| `drawThings` | `Draw Things` | yes | **yes** | 3 | gRPC image generation. See `docs/DRAW_THINGS.md`. |
| `bedrock` | `AWS Bedrock` | yes | no | 1 (or 3) | Needs `AWSSignatureV4.swift`. Defer if it drags. |

¹ `isPrivateProvider` — data never leaves user-controlled infrastructure. Drives
**Fortress Mode**, which restricts the app to private providers only. This flag is pure
logic and ports as-is.

² Resource-limited providers that may only run one prompt at a time. Enforced today in
two overlapping places — `Bot.canUseProvider`/`busyProviders` and `LocalRunScheduler` —
which P0-08 consolidates. The scheduler is the better mechanism: it queues fairly per
prompt instead of refusing with "provider busy", which is what stops a 12-permutation
template from locking Ollama for twelve consecutive runs.

³ Apple Intelligence requests are queued by the system daemon, so the app does not
serialize them itself.

⁴ Deliberately **not** private despite running a local CLI: the turns still reach
Anthropic. Who pays for them doesn't change where they go. Preserve this classification
exactly if the provider is ever reconsidered.

---

## Streaming quirks

*(P0-06: fill this in, one subsection per provider — delta shape, SSE framing, how the
final message is terminated, tool-call representation, error payload shape, and any
retry/backoff behaviour. Include a pointer to the recorded fixture in
`docs/port/fixtures/streams/`.)*

### OpenAI
### Anthropic
### Grok
### Gemini
### Ollama
### AWS Bedrock

---

## Other supporting types in `ModelClients.swift`

| Type | Line (approx) | Disposition |
| --- | --- | --- |
| `ModelError` | 50 | Port. |
| `EndpointValidator` | 81 | Port. |
| `PinnedSession` | 230 | Investigate before porting — check what it actually pins. |
| `OllamaCheckError` | 2182 | Port. |
| `SoraModel`, `SoraVideoSize`, `SoraVideoResponse`, `SoraError` | 2619–2672 | Phase 3 (video). |
