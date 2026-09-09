# Ari — App Store metadata

<!-- Pulled from App Store Connect. Edit, then: rocket meta Ari -->

## name
Ari Helper

## subtitle
Private & Offline AI Assistant

## description
Introducing Ari - Your Easy-to-Use AI Assistant!

Meet Ari, your personal AI assistant, right on your device! Similar to ChatGPT-5 and other popular AI assistants, Ari operates entirely offline, meaning no need for an internet connection.

Your privacy is our priority – Ari doesn't collect any of your personal data.

Start Ari anywhere with Siri and App Intents — just say "Ask Ari," speak your question, and hear the answer back.

Power users get a full Shortcuts catalog: Ask Ari with any model (Apple Intelligence, local, or cloud), start chats, generate and edit images, analyze PDFs, speak replies, change settings, queue Code Session tasks on Mac, and dispatch prompts to other devices — all chainable in Shortcuts.

Ari is on your wrist too: the Apple Watch app remote-controls Ari on iPhone. Dictate from the "Ask Ari" complication or Smart Stack, watch answers stream in, hear them spoken, and hand long replies to iPhone. Questions queue when the phone is away; private chats stay off the watch.

Conversations show up in Spotlight — including by what's in their images. Ari reads text and objects in chat pictures on-device so you can search for "that screenshot with the receipt". Private media is never indexed. With Sensitive Content Warning on, flagged images blur behind "Show Anyway" (verified adults can opt out).

More to love: Text-to-Speech (device voice or Ava); long-press to copy or retry across models; syntax highlighting with one-tap code copy; Previous Chats synced via iCloud.

On Apple Intelligence (iOS 26 / macOS 26 and later), Ari uses the on-device foundation model by default — private, no API key, no network. Attach images: on iOS 27 and macOS 27 the model sees them directly; on OS 26 Ari describes them on-device with the Vision framework (text, tables, barcodes, subjects). Prefer full vision models? Pick one from the menu.

Download on-device models with a tap. First launch can install Google's Gemma 4 vision model sized to your device. Or paste a model URL. Self-host with Ollama or any OpenAI-compatible server — LM Studio, vLLM, llama.cpp, LiteLLM — by entering its address, or generate images with DrawThings over gRPC.

Cloud providers with your own keys: OpenAI (GPT-5 family and GPT Image), xAI Grok (4.5 plus Grok Imagine), Anthropic Claude, Google Gemini (plus Imagen and Veo), and AWS Bedrock. Image-capable models accept photos; import text and source files. Cloud use reminds you each provider's privacy policy applies.

On Mac, open a Code Session on a project folder with Grok for agentic tools — read, edit, search, git, shell, browser, web, and MCP — so Ari's GUI agent matches a terminal coding agent.

Note: For strongest privacy with iCloud sync, enable Advanced Data Protection. Without it, conversations stay limited to your iCloud account but are not fully end-to-end encrypted.

Optionally powered by Gemma 4 (HuggingFace) for offline chat and image understanding.

Download Ari and keep your AI assistant at your fingertips!

## keywords
GPT 5, Chat, AI, ML, Text Generation, Assistant, uncensored ai, local ai, llm, api, private llm

## promotional_text
One Place for all of your AI Conversations ran locally, self hosted or even leveraging the cloud

## whats_new
Ari 6: Apple Intelligence sees your images on OS 27, your devices talk over Wi-Fi, and remote dispatch waits its turn.

- The Mac app is now Apple silicon only. If you are on an Intel Mac, Ari stays at version 5.12 — it keeps working, but this and later updates need Apple silicon.
- On iOS 27 and macOS 27, the images you attach go straight to Apple's on-device foundation model, so it reasons over the picture itself rather than a description of it. Up to 8 per message, and nothing leaves the device.
- On iOS 26 and macOS 26 — or wherever the model can't take images — nothing changes: Ari still describes each image on-device with Vision, and the attachment strip and Settings say which path is in use.
- Your devices now talk to each other over your own Wi-Fi. When Ari is open on two of them, a conversation — and the pictures in it — arrive in about a second instead of waiting on iCloud. Private conversations stay encrypted the whole way, and iCloud still carries anything that misses the local link.
- Pausing a queue of dispatched prompts and pressing play now resumes it, and stays resumed.
- Dispatched queues keep running on a Mac with every window closed.
- Dispatch Priority, a new setting under Devices & Dispatch, decides when this device runs prompts sent from your other devices: Immediately, When I'm not prompting (the default — your own prompts go first, and a dispatched prompt already running steps aside and re-queues), or Only while this Mac is idle, which waits until the Mac has seen no input for three minutes.
- Conversations take turns again. A template or repeat batch running in one conversation no longer holds every other conversation's queue until it finishes — batches share the machine one prompt at a time, round-robin.
- A draft no longer sticks to a conversation after you send it, and clearing the box clears the saved draft too.
- API Settings is now Settings: a hub of pages — Cloud Providers, Self-Hosted & Network, Local Models, Privacy & Security, Devices & Dispatch — instead of one long scroll. Manage Local Models lives there as its own page.
- On iPhone and iPad the sandboxed browser is now a sheet you open from the menu while a code session is active, with an address bar, back and forward, the Open Web switch and zoom — drag it to half height or pull it up full screen.
- The tool-call log on iPhone and iPad is now a sheet you can search, with a page per call showing the parameters, output and any error.
- Queued prompts from different conversations now take turns properly. A long templated or repeat run no longer holds the device until it finishes while another conversation waits.
- Fixed a crash that could end the app while it was in the background waiting on iCloud, and stopped the background iCloud polling that caused it.
- The home screen is translated end to end: the suggested prompts, the greeting and the "New Chat" title now appear in your language.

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
14.99
