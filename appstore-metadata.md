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
• Pin and archive conversations. Pin a chat and it sits right below the one you have open; archive one and it moves into a collapsed Archived section at the bottom of the list. Press and hold a conversation to pin, unpin, archive or restore it. Regular and private conversations are organized separately, and your pins sync between your devices.
• Batches pick up where they left off. If Ari closes in the middle of a templated or repeated prompt, the conversation now offers to resume from the first prompt that had not finished, instead of the run vanishing. Prompts you had stacked while the model was answering come back too.
• Long prompts are read in full. The on-device Stable Diffusion models used to stop listening after about 75 tokens (roughly 55 words), so the second half of a paragraph was silently ignored. Ari now reads the whole prompt and the whole negative prompt. The downloaded Core ML models read long prompts too, a little slower per step.
• A Negative tab beside Prompt in the composer, for the models that use one. It is remembered for each conversation, shown under every message that used it (tap to expand), and restored when you retry.
• Auto-export pictures. Choose a folder for a conversation and every picture is also saved there as it is made, optionally into a subfolder. Folders that are missing, even ones you delete later, are created again. Private conversations export as ordinary files, and the screen says so.
• The model can look at an image file on your device with a new view_image tool, instead of having to open it in the browser first.
• Templated prompts confirm as an interactive tree: switch any option off and the permutation count updates live, and only what is left runs.
• The slideshow keeps your place when new pictures arrive while it is open. Its controls no longer pop back on the next slide, show only when you tap the middle of the picture, and hide after 10 seconds.

## whats_new_macos
• Pin and archive conversations. Pin a chat and it sits right below the one you have open; archive one and it moves into a collapsed Archived section at the bottom of the list. Press and hold a conversation to pin, unpin, archive or restore it. Regular and private conversations are organized separately, and your pins sync between your devices.
• Batches pick up where they left off. If Ari closes in the middle of a templated or repeated prompt, the conversation now offers to resume from the first prompt that had not finished, instead of the run vanishing. Prompts you had stacked while the model was answering come back too.
• A real terminal. Code Session terminal tabs now open your actual login shell inside a pseudo-terminal, rendered by a full xterm-256color emulator: prompt, colors, job control, vim, htop, REPLs and other full-screen programs all work.
• Homebrew and other host tools are found on every Mac. Shell Helper v3 resolves PATH from your real login shell (zsh, bash or fish, .zshrc included), so brew, nvm, cargo and friends work for run_command and the Agent console. Existing helper installs upgrade in place.
• The model can drive the terminal with terminal_open, terminal_send, terminal_key, terminal_read and terminal_list, for dev servers, REPLs, watchers and anything interactive.
• Remote terminals. With "Mirror terminals to my other devices" on (off by default), your Mac's terminals appear on your iPhone or iPad over Remote Dispatch, and you can type into them from there.
• Browser tools grew up: the model can read a page as an accessibility tree with reference ids, find elements, fill forms, hover, press keys, inspect network requests and responses, manage tabs, batch actions and zoom into a region.
• Every private conversation is listed again. Private conversations are the last thing Ari asks iCloud for, and it used to stop waiting while they were still on their way — so a device that had only just synced showed one of them, or none, instead of all. Ari now waits for the whole set at once, the way iCloud actually delivers it.
• Long prompts are read in full. The on-device Stable Diffusion models used to stop listening after about 75 tokens (roughly 55 words), so the second half of a paragraph was silently ignored. Ari now reads the whole prompt and the whole negative prompt. The downloaded Core ML models read long prompts too, a little slower per step.
• A Negative tab beside Prompt in the composer, for the models that use one. It is remembered for each conversation, shown under every message that used it (tap to expand), and restored when you retry.
• Auto-export pictures. Choose a folder for a conversation and every picture is also saved there as it is made, optionally into a subfolder. Folders that are missing, even ones you delete later, are created again. Private conversations export as ordinary files, and the screen says so.
• The model can look at an image file on your device with a new view_image tool, instead of having to open it in the browser first.
• Templated prompts confirm as an interactive tree: switch any option off and the permutation count updates live, and only what is left runs.
• The slideshow keeps your place when new pictures arrive while it is open. Its controls no longer pop back on the next slide, show only when you tap the middle of the picture, and hide after 10 seconds.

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
