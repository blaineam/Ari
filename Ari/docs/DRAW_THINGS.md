# Draw Things integration

Ari talks to a [Draw Things](https://github.com/drawthingsai/draw-things-community)
`gRPCServerCLI` over plain HTTP/2 using URLSession — no NIO transport, no extra
dependency. The generated protobuf types live in `Ari/DrawThings/imageService.pb.swift`
and the FlatBuffers generation config in `configuration_generated.swift`.

Everything below was verified against `gRPCServerCLI-macOS` on macOS 27.

## Files

| File | Role |
| --- | --- |
| `DrawThingsGRPCClientV2.swift` | Transport, catalog, streaming generation, progress tracking |
| `ProperFlatBuffer.swift` | `DrawThingsGenerationRequest` → `GenerationConfiguration` FlatBuffer |
| `DrawThingsImageDecoder.swift` | Tensor encode/decode, latent previews, mp4 muxing |

## Wire format notes

**Framing.** Responses are standard gRPC length-prefixed frames, but URLSession
has no trailers API — the HTTP/2 trailers arrive **in the body** as a frame with
flag byte `0x80` whose payload is `grpc-status: 0\r\n`. Treating that frame as a
message makes every call look like an unreadable compressed response. `grpc-status`
from that frame is the only reliable error signal for a streaming call.

**Tensors.** Images are a 68-byte header of 17 little-endian `UInt32`s followed
by float16 samples in `[-1, 1]`:

```
[0] 0   [1] 1 (CPU)   [2] 2 (NHWC)   [3] 0x20000 (16F)   [4] reserved
[5] N   [6] H         [7] W          [8] C
```

Height precedes width. Reading them the other way round only looks correct for
square images; anything else comes back sheared. Video models set `N > 1`.

**Previews.** `previewImage` is the raw **latent** (4 channels at 1/8 scale), not
an RGB thumbnail, so it needs a per-family linear projection into RGB. Latents
mid-sampling contain `NaN` and `Inf` — clamping has to fall through to 0 for
those, or `UInt8(_: Float)` traps.

**Image input.** `ImageGenerationRequest.image` takes the same tensor format, and
`scaleFactor` **must be set to 1**. Leaving it at the proto default of 0 crashes
the server process outright (launchd restarts it, so it looks like a dropped
connection). `strength` only belongs in the config when an image is attached.

**Signposts.** `GenerateImage` is server-streaming. The order is
`textEncoded → imageEncoded → sampling(step: 0…N) → imageDecoded`, with a preview
attached to most sampling steps and a `downloadSize` message just before the
finished tensor. Draw Things shortens the sampling schedule for image-to-image
and rounds it its own way, so the progress tracker treats the configured step
count as an estimate and grows it when a later step arrives.

## Model discovery

`Echo` returns two things:

- `files`: every file in the models directory, including encoders and VAEs.
- `override`: JSON metadata (models / LoRAs / ControlNets / TIs / upscalers) with
  the real names, versions and `default_scale`. **Only populated when the server
  runs with `--model-browser`.**

The catalog prefers the metadata, then adds files that look like base models and
aren't referenced as an encoder or VAE — that's how built-in catalog models such
as `sd_xl_base_1.0_q6p_q8p.ckpt` appear at all.

The selected model is stored in `SelectedDrawThingsModel` as the **file name**.
`DrawThingsCatalog.resolve(_:)` also accepts a display name so selections saved
by older builds keep working.

### "Connected, but the server listed no models"

The server answered and `files` was empty. In order of likelihood:

1. `gRPCServerCLI` is running without `--model-browser`.
2. The server can't **enumerate** its models directory. If the models live in
   another app's container (`~/Library/Containers/com.liuliu.draw-things/Data/Documents/Models`),
   listing it needs Full Disk Access. That grant is bound to the binary's cdhash,
   so a Draw Things update silently invalidates it: remove and re-add
   `gRPCServerCLI-macOS` in System Settings → Privacy & Security → Full Disk
   Access, then restart the server.

Individual `FilesExist` checks keep working in that state, which is why
generation by explicit file name still succeeds while the model list is empty.

## Troubleshooting generations

- **Output is smooth, semantically empty texture** — the model's text encoder is
  missing. SDXL base needs an unprefixed `open_clip_vit_bigg14_f16.ckpt`
  alongside it; without it the server still runs the full pipeline and returns a
  finished image with no relationship to the prompt.
- **"finished without returning an image"** — check the server log for
  `nan nan nan` in the sampling tensors. The latents diverged; that's a model or
  precision problem (try the model's native resolution, a different sampler, or
  a model built with `upcast_attention`).
- **Anything at half the model's native resolution** — SDXL at 512×512 produces
  mush by design. The request defaults to the model's `default_scale` when no
  explicit size is set.
