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

Download on-device models with a tap — Google's Gemma 4 for chat, Stable Diffusion converted for Core ML for pictures — or import a model folder of your own. Self-host with Ollama or any OpenAI-compatible server (LM Studio, vLLM, llama.cpp, LiteLLM), or generate images with Draw Things over gRPC.

New in Ari 7: Ari makes pictures and films, and repairs the ones you already have. Films is a studio — write a film as a list of shots, render them one at a time, keep the ones that work, and watch the cut come together in a player above the timeline. Pictures get a canvas editor: brush over a crease and heal it, paint a leash or a stranger out of the frame, or treat the whole photograph — repair, denoise, sharpen camera shake, colorize, upscale four times. Every restoration model runs on your device and downloads on first use rather than shipping in the app.

Point the camera at something and ask about it. Look at Something sends the frame to whichever model you have selected — on-device, self-hosted or cloud — captions the answer under the picture and speaks it if you like. Talk to it and it listens, answers, then listens again. It sits beside the microphone, and goes on the Lock Screen, Control Center, the Action Button or Siri.

Cloud providers with your own keys: OpenAI (GPT-6 and GPT-5 families plus GPT Image), xAI Grok (4.7 plus Grok Imagine), Anthropic Claude, Google Gemini (plus Nano Banana and Omni video), and AWS Bedrock. Image-capable models accept photos; import text and source files. Cloud use reminds you each provider's privacy policy applies.

On Mac, open a Code Session on a project folder with Grok for agentic tools — read, edit, search, git, shell, browser, web, and MCP — so Ari's GUI agent matches a terminal coding agent.

Note: For strongest privacy with iCloud sync, enable Advanced Data Protection. Without it, conversations stay limited to your iCloud account but are not fully end-to-end encrypted.

Optionally powered by Gemma 4 (HuggingFace) for offline chat and image understanding.

Download Ari and keep your AI assistant at your fingertips!

## keywords
GPT 5, Chat, AI, ML, Text Generation, Assistant, on device ai, local ai, llm, api, private llm

## promotional_text
Chat, generate and restore — on your device, self-hosted or in the cloud. Now with a film studio, a photo editor and a camera that answers.

## whats_new
• Every picture Ari generates carries its invisible mark now, whatever made it. Only pictures from Draw Things were being marked — the on-device models, OpenAI, Gemini, Grok, Shortcuts and the agentic image tool all missed it. Every one of those marks now.
• Pictures you already have get the mark on their way out. Exporting, sharing or dragging a generated picture out of Ari marks that copy as it leaves. What is stored is never rewritten: the conversation's copy stays the record of what the model actually produced.
• The mark is invisible where it would otherwise show. Ari writes only into the parts of a picture that have enough detail to hide a mark, and leaves flat colour untouched, byte for byte. An earlier build spread it evenly and left visible blotching across areas of solid colour; that is gone.
• The mark survives cropping and re-compression, and now proves itself. It carries a checksum, so a reading either verifies or is discarded — it can no longer report a wrong identifier. Checking a picture tells you whether it has been cropped since it was made, and still recognises marks written by earlier versions of Ari. Resizing a picture removes it.
• The slideshow no longer strands you with no controls. Reading the sensitive-content warning for a while and then tapping Reveal All used to leave a slideshow with no Share and no Close, because the controls' idle countdown had been running behind the shield the whole time. Revealing now restarts it, the way every other slideshow control already did.

## whats_new_macos
• Every picture Ari generates carries its invisible mark now, whatever made it. Only pictures from Draw Things were being marked — the on-device models, OpenAI, Gemini, Grok, Shortcuts and the agentic image tool all missed it. Every one of those marks now.
• Pictures you already have get the mark on their way out. Exporting, sharing or dragging a generated picture out of Ari marks that copy as it leaves. What is stored is never rewritten: the conversation's copy stays the record of what the model actually produced.
• The mark is invisible where it would otherwise show. Ari writes only into the parts of a picture that have enough detail to hide a mark, and leaves flat colour untouched, byte for byte. An earlier build spread it evenly and left visible blotching across areas of solid colour; that is gone.
• The mark survives cropping and re-compression, and now proves itself. It carries a checksum, so a reading either verifies or is discarded — it can no longer report a wrong identifier. Checking a picture tells you whether it has been cropped since it was made, and still recognises marks written by earlier versions of Ari. Resizing a picture removes it.
• The slideshow no longer strands you with no controls. Reading the sensitive-content warning for a while and then tapping Reveal All used to leave a slideshow with no Share and no Close, because the controls' idle countdown had been running behind the shield the whole time. Revealing now restarts it, the way every other slideshow control already did.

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
