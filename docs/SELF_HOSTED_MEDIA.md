# ComfyUI and LocalAI (self-hosted pictures and video)

Ari can make pictures and video clips on a computer you own, through two
open-source servers:

| Provider | Raw value | What Ari uses it for | Code |
| --- | --- | --- | --- |
| `ModelProvider.comfyUI` | `"ComfyUI"` | Pictures from any checkpoint; pictures and clips from any workflow you export | [`ComfyUIClient.swift`](../Ari/Cloud/ComfyUIClient.swift) |
| `ModelProvider.localAI` | `"LocalAI"` | Pictures and clips from LocalAI's diffusers / stable-diffusion.cpp backends | [`LocalAIClient.swift`](../Ari/Cloud/LocalAIClient.swift) |

LocalAI's **chat and vision** models are not a new provider: they speak the
OpenAI dialect and go through the [OpenAI-compatible endpoint](CUSTOM_OPENAI_ENDPOINT.md).
The LocalAI settings card has a "Use LocalAI's chat models too" button that
registers the server there.

Both behave like Draw Things: they appear in the model menu as image
providers, take an attached picture as the image-to-image source (or a clip's
first frame), stream progress into the same live row, and come back as a temp
file. A `.mp4` result is stored as a video, anything else as a picture.

Settings UI: [`SelfHostedMediaSettingsView.swift`](../Ari/Cloud/SelfHostedMediaSettingsView.swift),
under Settings → Self-Hosted. A step-by-step guide to setting a spare GPU up as
a server is at <https://wemiller.com/apps/ari-helper/home-ai-server/>.

## Fortress Mode

Neither server has authentication of its own, and neither is private by
nature. Like the custom endpoint, each is private only while its URL is on the
user's own network: loopback, RFC 1918, CGNAT/Tailscale, `.local`, `.ts.net`
and the other names `EndpointValidator.isLocalOrPrivateHost` accepts. Plain
`http://` to a public host is refused when the URL is parsed.

## ComfyUI

### Selections

A ComfyUI selection is stored in `SelectedComfyUIModel` with a prefix:

- `ckpt:<file>` — a checkpoint listed by `GET /object_info/CheckpointLoaderSimple`
  (`input.required.ckpt_name[0]`). Ari builds the graph itself:
  `CheckpointLoaderSimple → CLIPTextEncode ×2 → EmptyLatentImage → KSampler → VAEDecode → SaveImage`.
  With an attached picture the latent comes from `LoadImage → VAEEncode` and
  the sampler's denoise is 0.7. Steps, guidance and the base size come from the
  checkpoint's name (`ComfyUIGraph.defaults(forCheckpoint:)`: FLUX guidance 1,
  schnell 4 steps, SD 1.5 at 512); `ComfyUI_Steps` / `ComfyUI_Guidance`
  override the first two. The size also follows the Shape setting (below).
- `wf:<id>` — a workflow the user imported (`ComfyUI_Workflows`, JSON in
  UserDefaults). It must be ComfyUI's **API format** (`Workflow › Export (API)`:
  a map of node id → `{class_type, inputs}`); the UI format (`nodes` + `links`)
  is refused with a message saying which export to use.

### Filling a workflow

`ComfyUIGraph.fill(workflowJSON:parameters:)`:

1. Placeholders are replaced in the JSON text, so they work in any node,
   custom ones included: `{{prompt}}`, `{{negative_prompt}}`, `{{image}}`
   (JSON-escaped strings) and `{{seed}}`, `{{width}}`, `{{height}}` (a quoted
   placeholder that is the whole value becomes a number).
   ComfyUI reads `{…}` in a text box with dynamic prompts as "pick one of
   these", so `{{prompt}}` typed there is exported as the bare word `prompt`.
   A text input holding exactly `prompt` or `negative_prompt` is treated as
   that placeholder.
2. Without `{{prompt}}`, Ari follows every sampler's `positive` (or a
   guider's `conditioning`) link upstream to its text-encode node, and on
   through any string nodes that feed it. A node that takes both conditionings
   is followed only along the side being looked for. Every stage gets the
   prompt; `negative` likewise for a non-empty negative prompt.
3. Without `{{seed}}`, every numeric `seed` / `noise_seed` input gets a fresh
   random seed. An exported workflow carries the seed it last ran with, and
   ComfyUI caches an identical graph, so re-asking would return the old result
   without running.
4. Without `{{image}}`, an attached picture goes into the first `LoadImage`.

Import checks the same thing up front (`validateImport`): API format, and
either `{{prompt}}` or a findable text node.

### Shape

`ComfyUIShape` (`ComfyUI_Shape`, set in the chat menu's ComfyUI Settings or on
the ComfyUI settings card) decides `{{width}}` and `{{height}}` and the built-in
graph's size: about base × base pixels (1024, or the checkpoint's native size)
rounded to multiples of 64. Automatic (the default) takes the attached
picture's displayed shape, limited to between 1:3 and 3:1, and is square
without one. A workflow with no `{{width}}` / `{{height}}` keeps its own size.
The setting belongs to the device that runs the request.

### Protocol

| Step | Call |
| --- | --- |
| Upload an attached picture | `POST /upload/image` (multipart `image`, `type=input`, `overwrite=true`) → `{name, subfolder}` |
| Queue | `POST /prompt` `{prompt: <graph>, client_id}` → `{prompt_id}`; a 400 carries `error` + `node_errors`, which Ari turns into "`<class_type>`: message — details" |
| Progress | WebSocket `/ws?clientId=` — `progress {value, max, prompt_id}`, `executing`. Only used for the progress row. |
| Completion | Polling `GET /history/<prompt_id>` (0.75 s, then 2 s after 20 s). `status.status_str == "error"` → the `execution_error` message. |
| Result | Every output key of every node is scanned (`images` + `animated`, `gifs`, `videos` — video nodes disagree). Saved (`type: output`) files win over previews; a video wins over a picture. `GET /view?filename=&subfolder=&type=` |
| Free memory | `POST /free {unload_models, free_memory}` after a run when `ComfyUI_Free_After_Run` is on |
| Cancel | `POST /interrupt` |

Polling decides completion, so a proxy that refuses the WebSocket upgrade
costs only the progress bar. MP4/M4V/MOV clips are saved as `.mp4`; WebM and
MKV are refused with a message to set the video node to MP4 (H.264), because
AVFoundation can't play them.

An optional access token (Keychain `ari-comfyui-token`) is sent as a bearer
token, for a ComfyUI behind an authenticating proxy.

## LocalAI

Settings: `LocalAI_Server_URL` (root; a pasted `/v1` is stripped),
`SelectedLocalAIModel`, `LocalAI_Cached_Models` (from `GET /v1/models`),
`LocalAI_Video_Models` and an optional API key (Keychain
`ari-localai-api-key`, sent as a bearer token — LocalAI's `LOCALAI_API_KEY`).

LocalAI's model list doesn't say which models make video, so the user marks
them ("This model makes video clips"); names containing wan, video, ltx,
hunyuan, cogvideo, longcat, mochi, svd, i2v or t2v are marked when first seen.

| Kind | Request | Response |
| --- | --- | --- |
| Picture | `POST /v1/images/generations` `{model, prompt, negative_prompt, size: "WxH", n: 1, step, file: <base64 input picture>}` | `data[0].b64_json` or `data[0].url` |
| Clip | `POST /video` `{model, prompt, negative_prompt, width, height, num_frames, fps, step, seed, start_image: <base64>, response_format: "b64_json"}` | same shape, `/generated-videos/…` |

A relative `url` is resolved against the server root, and Ari only follows a
URL on the same host, so the bearer token never leaves for another server.
LocalAI reports no progress; the row shows an indeterminate "Generating".

## Tests

`AriTests/SelfHostedMediaTests.swift` — graph building and filling
(placeholders, wiring, seeds, LoadImage, UI-format refusal), history and
rejection parsing, checkpoint listing, URL normalisation, the progress
tracker, LocalAI request bodies and response shapes, and image routing.

## Slow or unanswered servers

ComfyUI's web server can stop answering for a while during a job, mostly while
a large model loads. Status checks that time out, lose the connection or return
502, 503 or 504 are retried for up to 10 minutes of continuous silence. After
an outage Ari checks `/queue` so a job lost to a restart fails instead of
being polled forever. The result download is tried up to four times. Queuing
the job is never retried, so a job can't be queued twice.

## Waking a sleeping server (Mac only)

`ServerWake` runs before ComfyUI and LocalAI generation and before Ollama chat.
If a hardware address is set, the server is another machine on the local
network, and nothing answers at its address, Ari broadcasts a Wake-on-LAN magic
packet (255.255.255.255 and each interface's broadcast address, ports 9 and 7),
repeats it every 10 seconds and waits up to 90 seconds. A refused or dropped
connection counts as awake. Connection checks and model refreshes never wake
anything. During a ComfyUI job, an unanswered status check runs the same wake
step again, in case the computer went back to sleep. It is Mac only: a packet sent just to the sleeping computer's IP
address did not wake it over Wi-Fi, and iOS broadcast needs the multicast
entitlement, which Ari deliberately doesn't request.
