# Ari — App Store metadata

<!-- Pulled from App Store Connect. Edit, then: rocket meta Ari -->

## name
Ari Helper

## subtitle
Private & Offline AI Assistant

## description
Introducing Ari - Your Easy-to-Use AI Assistant!

Meet Ari, your personal AI assistant, right on your device! Ari runs its models on the device itself, so it works entirely offline — no internet connection required.

Your privacy is our priority – Ari doesn't collect any of your personal data.

Start Ari anywhere with Siri and App Intents — just say "Ask Ari," speak your question, and hear the answer back.

Power users get a full Shortcuts catalog: Ask Ari with any model (Apple Intelligence, local, or cloud), start chats, generate and edit images, analyze PDFs, speak replies, change settings, queue Code Session tasks on Mac, and dispatch prompts to other devices — all chainable in Shortcuts.

Ari is on your wrist too: the Apple Watch app remote-controls Ari on iPhone. Dictate from the "Ask Ari" complication or Smart Stack, watch answers stream in, hear them spoken, and hand long replies to iPhone. Questions queue when the phone is away; private chats stay off the watch.

Conversations show up in Spotlight — including by what's in their images. Ari reads text and objects in chat pictures on-device so you can search for "that screenshot with the receipt". Private media is never indexed. With Sensitive Content Warning on, flagged images blur behind "Show Anyway" (verified adults can opt out).

More to love: Text-to-Speech (device voice or Ava); long-press to copy or retry across models; syntax highlighting with one-tap code copy; Previous Chats synced via iCloud.

On Apple Intelligence (iOS 26 / macOS 26 and later), Ari uses the on-device foundation model by default — private, no API key, no network. Attach images: on iOS 27 and macOS 27 the model sees them directly; on OS 26 Ari describes them on-device with the Vision framework (text, tables, barcodes, subjects). Prefer full vision models? Pick one from the menu.

Download on-device models with a tap. First launch can install Google's Gemma 4 vision model sized to your device. Or paste a model URL. Self-host with Ollama or any OpenAI-compatible server — LM Studio, vLLM, llama.cpp, LiteLLM — by entering its address, or generate images with DrawThings over gRPC.

New in Ari 7: Ari makes pictures and films, and repairs the ones you already have. Films is a studio — write a film as a list of shots, render them one at a time, keep the ones that work, and watch the cut come together in a player above the timeline. Pictures get a canvas editor: brush over a crease and heal it, paint a leash or a stranger out of the frame, or treat the whole photograph — repair, denoise, sharpen camera shake, colorize, upscale four times. Every restoration model runs on your device and downloads on first use rather than shipping in the app.

Point the camera at something and ask about it. Look at Something sends the frame to whichever model you have selected — on-device, self-hosted or cloud — captions the answer under the picture and speaks it if you like. Talk to it and it listens, answers, then listens again. It sits beside the microphone, and goes on the Lock Screen, Control Center, the Action Button or Siri.

Cloud providers with your own keys: OpenAI (GPT-5 family and GPT Image), xAI Grok (4.5 plus Grok Imagine), Anthropic Claude, Google Gemini (plus Imagen and Veo), and AWS Bedrock. Image-capable models accept photos; import text and source files. Cloud use reminds you each provider's privacy policy applies.

On Mac, open a Code Session on a project folder with Grok for agentic tools — read, edit, search, git, shell, browser, web, and MCP — so Ari's GUI agent matches a terminal coding agent.

Note: For strongest privacy with iCloud sync, enable Advanced Data Protection. Without it, conversations stay limited to your iCloud account but are not fully end-to-end encrypted.

Optionally powered by Gemma 4 (HuggingFace) for offline chat and image understanding.

Download Ari and keep your AI assistant at your fingertips!

## keywords
GPT 5, Chat, AI, ML, Text Generation, Assistant, on device ai, local ai, llm, api, private llm

## promotional_text
Chat, generate and restore — on your device, self-hosted or in the cloud. Now with a film studio, a photo editor and a camera that answers.

## whats_new
Ari 7: it makes pictures and films now, and repairs the ones you already have.

FILMS is a studio rather than a form. Write a film as a list of shots and render them one at a time, keeping the ones that work and redoing the rest. A player shows the cut as it currently stands, a timeline shows every shot with its own poster frame and real length, and a sidebar edits whichever shot you pick. Re-render shot four and the player updates without exporting anything first.

A rendering film says how much longer. Each shot draws its own progress and time remaining on its own card in the timeline, and a bar across the bottom does the same for the whole run — counted from how long the shots that already finished actually took, rather than from a guess that never improves.

PICTURES have an editor. Brush over a crease and heal it, paint a leash or a stranger out of the frame, or select nothing and treat the whole photograph: repair, denoise, sharpen camera shake, colorize, upscale four times, or describe what should be there and have it repainted. Every step is kept, so going back three edits is one click, and each one blends through the brush's own soft edge rather than landing as a pasted rectangle.

LOOK AT SOMETHING — point the camera at whatever you are wondering about and ask. It goes through whichever model you have selected, on-device, self-hosted or cloud, with the answer captioned under the frame and spoken if you want it. Talk to it and it listens, answers, then listens again — and waits for you to finish your sentence before it asks anything. There is now a camera button beside the microphone, and you can reach it from the Lock Screen, Control Center, the Action Button or Siri.

RESTORATION, all of it on the device, with models downloaded on first use rather than shipped in the app: four-times upscaling, damage repair for scratches, creases and spots, noise reduction, motion-blur sharpening, color for a black-and-white photograph, frame interpolation, and de-interlacing for footage that came off tape or a DVD. Stack them over a whole video in one pass with Process video.

GENERATING — Ari now makes still pictures on its own, on the device, with no Draw Things needed. And when you do use Draw Things, Ari knows what each video model wants: sampler, schedule, guidance, size, clip length and frame rate come from the model itself rather than from whatever was last set for an image, which is why Wan and Flux produce video now instead of noise. A video generation shows a live color preview and a step count while it runs, and a long one is no longer mistaken for a dead one.

MARKS — generated pictures can carry an invisible mark that lives in the image itself, not in metadata that any edit would strip. Check any picture from its menu, or at wemiller.com/apps/ari-helper/watermark/, which runs in your browser and uploads nothing. Both say plainly what a negative means: a mark that is found is reliable, a mark that is missing proves much less.

Also: choose the voice for spoken replies, under Settings then Local Models. An Enhancement models list shows what is downloaded, its size, source and license, and lets you remove it again.

## marketing_url
https://wemiller.com/apps/ari-helper/

## support_url
https://wemiller.com

## privacy_policy_url
https://wemiller.com/privacy/

## availability
<!-- Store policy — applied by: rocket territories "Ari" --apply
     (_shared/rocket/docs/compliance.md)
     Available in the EU as a non-trader (owner call 2026-09-09). Trader status stays
     undeclared because it would publish a home address; the owner accepts that Apple may
     remove the app from the EU rather than withdrawing it pre-emptively.
     Encryption is exempt (plist NO), so no ANSSI filing applies and France rides with the EU.
     China stays out (AI content laws). -->
exclude: china
new_territories: yes

## price
<!-- Base-territory (USA) customer price — applied by: rocket price "Ari" --apply -->
24.99
