# Ari in the car (CarPlay voice conversations)

Status: **built and behind gates; not enabled in shipping builds.** It needs an
Apple entitlement (below) before it can be signed into a device or App Store
build. Until then the code is dead weight: the scene never connects.

Ari appears in CarPlay as a *voice-based conversational app* (the CarPlay
category Apple added in iOS 26.4). The only screen is the system **Voice
Control template** — a prompt, an animated status icon and at most two
buttons. There is nothing to read or tap beyond them.

## What the driver gets

Open Ari on the car display and it starts listening. Then, hands-free:

```
listening ──(1.3 s of quiet)──▶ thinking ──▶ speaking ──▶ listening …
```

| State | Icon | Buttons |
| --- | --- | --- |
| Ready (after Stop, or 2 silent listens) | mic | **Talk** |
| Listening | animated waveform + rising chime | **Cancel** |
| Thinking | animated ellipsis + soft tick every 1.5 s | **Cancel** |
| Speaking | animated speaker | **Skip** (cut the answer, listen now), **Stop** |
| Problem | warning (spoken aloud too) | **Talk** |

Replies are spoken in the voice chosen in Ari's settings. The exchange is saved
to a dedicated regular conversation titled **CarPlay** (synced like any chat);
it never reads or writes a private conversation.

## Safety defaults for driving

- **Words only.** No tool calls, no file or shell access, no Remote Dispatch,
  no image generation. `CarPlayLiveInference` calls `IntentModelRouter.respond`
  with no tool loop.
- **Short answers.** The question is suffixed with a brevity instruction (1–3
  spoken sentences, no lists/markdown/code/links, never "look at…") and output
  is capped at 300 tokens where the provider honors it.
- **Sanitized speech.** `CarPlayVoicePolicy.spokenText` removes markdown, links
  and code (code is replaced by "I left some code on your iPhone.") and trims
  to 600 characters at a sentence boundary. The full reply is still saved.
- **No retry loops.** An error is spoken once, then the session waits.
- **Idle stop.** Two silent listens in a row (≈16 s) end the session.
- **On-device recognition** is used whenever the recognizer supports it:
  lower latency, works in a tunnel, and speech stays on the phone.

## Which model answers

`CarPlayVoicePolicy.chooseModel`, over the live (Fortress-filtered) catalog,
excluding image models:

1. the CarPlay-specific choice, if set (`UserDefaults` key
   `CarPlayVoiceModelID`, an entity id like `Ollama::llama3.2` — no UI yet);
2. the app's current model;
3. otherwise by rank: custom OpenAI-compatible endpoint → Ollama (incl. over a
   tailnet) → Apple Intelligence → Anthropic → OpenAI → Gemini → Grok →
   Bedrock → on-device MLX.

Remote endpoints are preferred because they are the only path that is
dependable in a car (see next section). Hosted APIs need the phone's data link.

## On-device inference limits (read this)

- **MLX/Metal cannot run in the background on iPhone**, and a locked iPhone is
  the normal state when driving with CarPlay. iOS aborts GPU work from a
  non-foreground app (`kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted`);
  `UIBackgroundModes=audio` does not exempt it and the background-GPU
  entitlement is iPad-only. See `reference_ios_no_background_gpu`.
- Therefore a Metal-bound model (`.local`, or Apple Intelligence when it falls
  back to the local engine) is only allowed when
  `applicationState == .active && isProtectedDataAvailable` — Ari foreground on
  an **unlocked** phone. This is conservative: whether a CarPlay-only
  foreground on a locked phone counts as "active" for the GPU is **unverified
  on hardware**, so the code assumes it does not.
- With the phone locked and only an MLX model available, Ari says: *"Ari needs
  an online model to talk in the car while your iPhone is locked. Set up
  Ollama, an OpenAI-compatible server or a cloud model in Ari on your
  iPhone."* (`CarPlayVoicePolicy.noModelMessage`).
- Apple Intelligence (Foundation Models) runs in a system process and is not
  gated by this, subject to its own availability.
- MLX also aborts in the **iOS Simulator**; nothing in the CarPlay path touches
  MLX unless a `.local` model is selected, and the Simulator test setup uses an
  OpenAI-compatible endpoint.
- Possible future work: CPU/ANE-only (`.cpuAndNeuralEngine`) Core ML models,
  which are not GPU-bound — unverified in the background.

## Entitlement and App Store requirements

Key: `com.apple.developer.carplay-voice-based-conversation` (boolean, iOS
26.4+). Apple grants CarPlay entitlements per developer team after review;
request through the CarPlay entitlement form linked from Apple's *CarPlay
Developer Guide* (developer.apple.com/carplay). Provisioning profiles cannot
include it until granted, so it is **not** in `Ari.entitlements`:

- `Ari/Ari-CarPlay-Simulator.entitlements` = `Ari.entitlements` + the key, used
  only by the **Debug / iphonesimulator** configuration of the Ari target
  (`CODE_SIGN_ENTITLEMENTS[sdk=iphonesimulator*]`). Device builds, archives and
  ASC uploads are signed exactly as before.
- When Apple grants it: enable the capability on the App ID, regenerate
  profiles, add the key to `Ari/Ari.entitlements`, and delete the simulator
  file and build-setting override.
- `Info.plist` carries a `UIApplicationSceneManifest` declaring only the
  CarPlay scene role (delegate `AriCarPlaySceneDelegate`); the SwiftUI phone UI
  is unchanged. Without the entitlement no CarPlay scene is ever created.
- Everything is also behind `#available(iOS 26.4, *)` and `#if os(iOS)`.

### Request text (paste into the CarPlay entitlement form)

> **App:** Ari (com.blaineam.Ari) — **Category:** Voice-based conversational app
>
> Ari is an AI assistant for iPhone. In the car it provides a purely voice
> conversation: the driver opens Ari on the CarPlay display, speaks, and Ari
> answers aloud in one to three short sentences, then listens again. The app's
> entire CarPlay UI is the system Voice Control template (a prompt, an
> animated status icon and at most two buttons: Talk / Cancel, or Skip / Stop).
> It uses no list, grid, map, web or text-entry templates and shows no content
> that needs reading while driving.

### Privacy and safety rationale

> - **Distraction-free:** voice in, voice out; no screens beyond Voice Control;
>   answers are limited to a few spoken sentences with no lists, links or code.
> - **No actions:** the CarPlay assistant cannot run tools, edit files, execute
>   commands, send messages or control devices. It only answers questions.
> - **Privacy:** speech is recognized on-device whenever supported. Audio is
>   not recorded or stored. The transcript of each exchange is saved to the
>   user's own conversation list (encrypted at rest/iCloud as for all Ari chats);
>   private, biometric-locked conversations are never accessible from CarPlay.
>   Users choose which model answers, including self-hosted servers.
> - **Audio etiquette:** the audio session is held only while a conversation is
>   running and released, notifying other apps, when it ends.

## Testing in the CarPlay Simulator

1. Build Debug for a simulator (the simulator entitlements file is picked up
   automatically) and install on an iOS 26.4+ simulator.
2. In Ari on the phone, configure a remote model: Settings → Self-Hosted &
   Network → Custom Endpoints (see CUSTOM_OPENAI_ENDPOINT.md) or Ollama.
3. Simulator → **I/O → External Displays → CarPlay**. Open Ari on the CarPlay
   home screen.
4. Grant microphone/speech access on the phone when prompted. In the Simulator,
   speech comes from the Mac microphone (Simulator → I/O → Audio Input).

## Code map

| File | Role |
| --- | --- |
| `Ari/CarPlay/CarPlayVoiceSession.swift` | the listen→think→speak loop and its seams |
| `Ari/CarPlay/CarPlayVoicePolicy.swift` | model choice, prompt framing, speech sanitizing |
| `Ari/CarPlay/CarPlayInference.swift` | model access via `IntentModelRouter`; "CarPlay" conversation store |
| `Ari/CarPlay/CarPlayAudio.swift` | audio session, recognizer, synthesizer, cue tones |
| `Ari/CarPlay/CarPlaySceneDelegate.swift` | `CPTemplateApplicationSceneDelegate` and Voice Control template |
| `AriTests/CarPlayVoiceTests.swift` | hermetic tests (mock mic/voice/model) |
