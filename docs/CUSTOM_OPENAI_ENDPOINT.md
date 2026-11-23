# Custom OpenAI-Compatible Endpoint

Ari can talk to **any server that speaks the OpenAI HTTP dialect** at a base URL
you supply — LM Studio, vLLM, llama.cpp's `llama-server`, LiteLLM, LocalAI, Jan,
Ollama's own `/v1` shim, Ari's own [local inference API](LOCAL_INFERENCE_API.md),
or a private gateway you host.

It is a first-class provider (`ModelProvider.openAICompatible`, raw value
`"OpenAI-Compatible"`), available everywhere the other providers are: the chat
model picker, Shortcuts / App Intents, Siri, the Apple Watch model catalog, and
remote dispatch between your devices.

Implementation: [`Ari/Cloud/CustomOpenAIEndpoint.swift`](../Ari/Cloud/CustomOpenAIEndpoint.swift)

For LocalAI's and ComfyUI's picture and video generation, see
[SELF_HOSTED_MEDIA.md](SELF_HOSTED_MEDIA.md). The LocalAI settings card can add
a LocalAI server here for its chat and vision models.

## Setting it up

Settings → Self-Hosted & Network → **Custom Endpoints (OpenAI-Compatible)**.

| Field | Notes |
| --- | --- |
| Base URL | The API root. Required. |
| Name | Optional label shown in pickers ("Mac Studio"). Defaults to the host. |
| API key | Optional bearer token. LM Studio needs none; vLLM and LiteLLM usually do. Stored in the Keychain (`ari-openai-compatible-api-key`), never in `UserDefaults`. |
| Model | Picked from `/v1/models` after **Validate Connection**, or typed by hand if the server doesn't list models. |
| Native tool calling | On by default. See [Tool calling](#tool-calling). |

### LM Studio in three steps

1. LM Studio → **Developer** tab → load a model → turn the server on.
2. Copy the address it prints (`http://127.0.0.1:1234/v1`, or your LAN IP if
   Ari is on another device).
3. Paste it into Ari and tap **Validate Connection**.

## What counts as a valid URL

Whatever you paste is normalized, so all of these reach the same place:

```
http://192.168.1.42:1234/v1               ← LM Studio's server log
192.168.1.42:1234                         ← no scheme; http:// is assumed
http://localhost:1234                     ← /v1 appended
http://localhost:1234/v1/                  ← trailing slash trimmed
http://localhost:1234/v1/chat/completions ← endpoint trimmed back to the root
https://gw.example.com/openai/v1          ← a gateway prefix is preserved
```

**HTTP is only allowed to your own network.** Plaintext to a public host is
refused — that guard is what stops the base-URL field from becoming an SSRF
primitive. Anything off your network must be `https://`.

"Your own network" means:

- `localhost`, `127.0.0.0/8`, `::1`
- RFC1918 — `10/8`, `172.16/12`, `192.168/16` — and link-local `169.254/16`
- IPv6 link-local (`fe80::/10`) and unique-local (`fc00::/7`)
- A **single-label hostname** (`mac-studio`, `nas`) — only a local resolver can
  answer those
- `.local` (Bonjour), `.lan`, `.home`, `.home.arpa` (RFC 8375), `.internal`,
  `.intranet`, `.private`, `.localdomain` (UniFi / dnsmasq defaults)
- `.ts.net` and `100.64.0.0/10` — Tailscale MagicDNS and the CGNAT range it
  assigns. Deliberately a `/10`: `100.0.0.0–100.63.255.255` is ordinary public
  space and stays refused.

Case, a trailing dot (`nas.local.`), IPv6 brackets (`[::1]`) and an IPv6 zone id
(`fe80::1%en0`) are all normalized before the check.

### This Mac's own address (macOS)

A Mac can't connect to its own Tailscale Serve address (its MagicDNS name or
its 100.x / `fd7a:` IP). So before connecting to a Draw Things, Ollama or custom
endpoint, Ari on macOS checks whether the host is this Mac — one of its
interface addresses (getifaddrs), a name that resolves to one, its hostname /
`.local` name, or the MagicDNS name its tailnet address reverse-resolves to —
and if so connects to `127.0.0.1` on the same port. Only the connection target
changes; the saved URL (which syncs to the iPhone) stays as typed. HTTPS URLs
are never rewritten, since that would change SNI and certificate checks.
Verdicts are cached and dropped on every network path change. Code:
`Ari/Cloud/SelfHostLoopback.swift` (`EndpointValidator.connectionURL`).

## Fortress Mode

Fortress Mode blocks providers that send data to third parties. This provider is
**neither always-allowed nor always-blocked** — it is allowed exactly while its
URL is on your own network by the rules above.

- `http://192.168.1.42:1234/v1` → self-hosted, allowed, no cloud privacy prompt,
  no content filter.
- `https://api.some-vendor.com/v1` → a third party wearing the OpenAI API,
  blocked under Fortress Mode and treated as cloud everywhere else.

The settings pane states which side of that line the current URL falls on.

## Tool calling

Ari sends tool schemas in the request's `tools` field when **Native tool
calling** is on (the default). Servers vary, so there are two fallbacks:

1. A `400`, `422` or `501` — the shapes a server returns for a field it doesn't
   know — triggers **one automatic retry** with `tools` and `stream_options`
   removed, rather than failing your turn.
2. Turning the toggle off never sends `tools` at all. Ari still parses tool
   calls out of the model's plain text, the way it does for every other
   provider.

## Behavior worth knowing

**A stale model id may not be an error.** LM Studio (verified against 0.4.21)
answers a request for a model it doesn't have with *whatever is currently
loaded*, returning HTTP 200. vLLM and llama-server return 404 instead. Ari reads
the `model` field the server reports back and records that as the model which
answered, so the chat never labels a reply with a model that didn't produce it.

**Images** are sent as `image_url` content blocks (base64 data URIs) whenever you
attach them — there is no model-name allowlist to gate vision on when the server
is yours. A non-vision model will reject them; that error is surfaced as-is.

**One turn at a time.** The provider is queued like Ollama and on-device models:
a self-hosted endpoint is usually one machine with one model resident.

**Image generation** is not routed here. Asking for an image while this provider
is selected hands off to Draw Things, same as Ollama and local models.

## Across devices

- **Shortcuts / Siri** — every model the endpoint advertises appears in the
  `Model` parameter, plus a `Custom Endpoint Model` field on *Ask Ari* for typing
  an id directly. `OpenAICompatible_Base_URL` and
  `SelectedOpenAICompatibleModel` are exposed as Ari settings.
- **Apple Watch** — the watch model list is built from the same catalog, so the
  endpoint's models show up on the wrist with no extra wiring.
- **Remote dispatch** — a device advertises its endpoint's model list (and label)
  in its capabilities, so your iPhone can dispatch a prompt to the Mac's LM
  Studio without knowing the URL.

## Stored keys

| Key | Store |
| --- | --- |
| `OpenAICompatible_Base_URL` | UserDefaults |
| `SelectedOpenAICompatibleModel` | UserDefaults |
| `OpenAICompatible_Label` | UserDefaults |
| `OpenAICompatible_Native_Tools` | UserDefaults (default `true`) |
| `OpenAICompatible_Cached_Models` | UserDefaults |
| `ari-openai-compatible-api-key` | Keychain |

## Tests

- `AriTests/CustomOpenAIEndpointTests.swift` — URL normalization, local/private
  host classification, Fortress gating, `/v1/models` payload shapes, request
  building.
- `AriTests/CustomOpenAIEndpointLiveTests.swift` — drives the shipping client
  against a real server on `http://localhost:1234/v1`; skipped when nothing is
  listening. Point it elsewhere with `ARI_TEST_OPENAI_ENDPOINT`.
