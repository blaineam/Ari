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

Download on-device models with a tap. First launch can install Google's Gemma 4 vision model sized to your device. Or paste a model URL. Self-host with Ollama, or generate images with DrawThings over gRPC.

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
Now fully localized in 8 languages: Simplified Chinese, Japanese, German, French, Spanish, Korean, Brazilian Portuguese, and Italian. The entire app, from settings to system prompts, now reads naturally in your language.

New Feedback & Support:
- Contact the developer directly from the app to ask a question or report an issue.
- Spotted an awkward translation? Send translation feedback in one tap and help make Ari better in your language.

Rating improvements:
- The rate-Ari prompt now appears at a sensible moment and no longer disables itself forever after one dismissal.

Chat on your Claude subscription (Mac):
- The new Claude Agent provider sends messages through Claude Code, so an existing Claude subscription pays for replies instead of a metered API key. Ari never sees your Claude credentials, and the provider stays hidden until you set it up yourself.

Remote dispatch, live:
- Dispatch a prompt to another device and watch the answer arrive as it is written, end-to-end encrypted. A locked device simply waits rather than showing a fragment.

Local models, shared fairly:
- Run several conversations against the same local model at once. Ollama, Draw Things, and on-device models take turns fairly, and the queue shows your place in line.

Draw Things, upgraded:
- Live previews and per-step progress, image-to-image and inpainting from an attached photo, video generation, LoRA and ControlNet support, and cancellation.

Apple Intelligence:
- Keeps its tools across conversation turns, and can use Ari's own tools: reading and writing files, searching, running commands, and inspecting git, on device or through Private Cloud Compute.

Also fixed:
- Text-to-speech no longer repeats itself, and the audio meter no longer competes with speech recognition.
- Tailscale connections are supported, and long runs can be cancelled cleanly.
- iCloud and XPC work moved off the main thread, so the app stays responsive during heavy syncs.

## marketing_url
https://wemiller.com/apps/ari-helper/

## support_url
https://wemiller.com

## privacy_policy_url
https://wemiller.com/privacy/
