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

On Apple Intelligence (iOS 26 / macOS 26), Ari uses the on-device foundation model by default — private, no API key, no network. Attach images: the model can't see pixels directly, so Ari describes them on-device with the Vision framework (text, tables, barcodes, subjects). Prefer full vision models? Pick one from the menu.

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
Bring your own server — and remote dispatch that works.

Ari now talks to any local or self-hosted server that speaks the OpenAI API — LM Studio, vLLM, llama.cpp, LiteLLM, LocalAI, Jan, or your own gateway. Add as many as you like; each gets its own group in the model picker.

- Add the address, tap Validate Connection, and the models your server is serving fill the picker. An API key is optional and stays in the Keychain.
- Paste it however your server prints it. A LAN address, a bare hostname, a Bonjour ".local" name, a ".lan" or ".home.arpa" name from your router, or Tailscale all work over plain HTTP; anything off your own network needs HTTPS.
- Fortress Mode judges each endpoint by where you pointed it, so a server on your own network stays available while a public one beside it stays blocked.
- It shows up everywhere the other providers do — Shortcuts, Siri, the Apple Watch model list, and device-to-device dispatch.

Remote dispatch is fixed. It had stopped working entirely, and the cause left no error behind: each device was silently reading an empty queue. Along with it:

- Several dispatch queues aimed at the same image server now share one line, a prompt at a time, in the order the work arrived, instead of one conversation running several before another gets a turn.
- Stop actually stops, and cancelled work no longer reappears moments later.
- A prompt that fails now tells the device that sent it why, instead of going quiet.

Private conversations sync across your devices again. The encryption passphrase was being kept on each device rather than in your iCloud Keychain, so every device held a different key. Nothing already encrypted is lost — each device's key is merged in.

- Repeat runs produce every result. A repeat is the same prompt over and over by definition, and results were being matched to the conversation by comparing prompt text — so a repeat of twelve produced one answer. Results now carry the id of the prompt that made them.
- A queue that stalled now runs through to the end, and the progress count reads the truth on both devices instead of zero on one and nearly finished on the other.
- The generation preview travels over your local network alongside everything else, instead of taking a round trip through iCloud between two machines on the same Wi-Fi.

Also fixed: a crash, a new private conversation opening as a plain one, a private conversation that could not be deleted, duplicated replies, the live preview appearing on your side of the conversation, and a media gallery that reloaded and lost its zoom mid-reply.

## marketing_url
https://wemiller.com/apps/ari-helper/

## support_url
https://wemiller.com

## privacy_policy_url
https://wemiller.com/privacy/

## availability
<!-- Store policy — applied by: rocket territories "Ari" --apply   (_shared/rocket/docs/compliance.md)
     monetised app — out of the EU (DSA trader status not declared), France (ANSSI crypto filing) and China (ICP filing) -->
exclude: eu, france, china
new_territories: yes

## price
<!-- Base-territory (USA) customer price — applied by: rocket price "Ari" --apply -->
14.99
