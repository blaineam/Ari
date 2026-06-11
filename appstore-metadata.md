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

Ari can be initiated anywhere thanks to Siri and App Intents:
1. Simply activate Siri and say "Ask Ari" 
2. then Siri will ask you for your question. 
3. A few moments later Ari will relay its answer over Siri.

Power users get a full Shortcuts action catalog: Ask Ari with any available model (Apple Intelligence, downloaded local models, or your configured cloud providers), start conversations, generate and edit images, analyze PDFs and documents, speak responses aloud, read and change Ari's settings, queue code-session tasks on your Mac, and dispatch prompts to other devices — all chainable in the Shortcuts app.

Ari is on your wrist too: the included Apple Watch app remote-controls Ari on your iPhone. Dictate a question from the "Ask Ari" complication or Smart Stack widget, watch the answer stream in, have it spoken aloud, and hand long answers off to your iPhone. Questions queue automatically when your iPhone is out of reach, and private conversations are never accessible from the watch.

Enjoy the convenience of Ari's built-in Text-to-Speech feature, utilizing your device's default voice or the premium Ava Voice for an even better experience.

Copying responses is a breeze with Ari – simply long-press any message within the app.

You can Retry a prompt by long pressing any message you sent the AI even across models.

Ari also supports code syntax highlighting and copying of single code blocks in its AI responses.

Want to jump between conversations you've had with Ari, Now you can with the Previous Chats menu that syncs your conversation history with other apple devices connected to your iCloud Drive.

On devices with Apple Intelligence (iOS 26 / macOS 26), Ari can also chat using Apple's on-device foundation model — fully private, no API key, and no internet connection required. Just pick "Apple Intelligence" from the model menu.

You can now download and run additional .gguf models in addition to the already bundled local model. There are a few tested models with simple download buttons, or you can paste a url to a specific model you want to use.

Ari can even interact with self hosted models from Ollama running on your Mac or Generate Images with DrawThings over gRPC.

In addition to local and self hosted privacy focused models, Ari can also communicate with a handful of models in the cloud by making use of each clouds api with your own supplied api keys for the services you want to use.

The supported clouds are:

OpenAI:
GPT-5.5
GPT-5.4 Pro
GPT-5.4
GPT-5.2 Pro
GPT-5.2
GPT-5.1
GPT-5
GPT-5 Mini
GPT-5 Nano
GPT Image 1.5
GPT Image 1

Grok (xAI):
Grok Imagine Image
Grok Imagine Image (Quality)
Grok Imagine Video
Grok 4.3
Grok 4.20 (Reasoning)
Grok 4.20 (Non-Reasoning)
Grok 4.20 Multi-Agent

Anthropic Claude:
Claude Opus 4.7
Claude Opus 4.6
Claude Sonnet 4.6
Claude Sonnet 4.5
Claude Opus 4.5
Claude Opus 4.1
Claude Haiku 4.5

Google Gemini:
Gemini 3.1 Pro (Preview)
Gemini 3 Flash (Preview)
Gemini 3.1 Flash Lite
Gemini 3 Pro Image (Preview)
Imagen 4
Gemini 2.5 Pro
Gemini 2.5 Flash
Gemini 2.5 Flash Lite
Veo 3.1 (Video)

AWS Bedrock models.

For cloud models that support image input, those models can be fed images from the Choose Photo main menu option now for multimodal support.

You can also import text document like source code files into a prompt so the ai can analyze them. this works for any text input models.

Any time you start interacting with a cloud AI model a privacy prompt is shown to remind you sending data to a cloud provider is subject to that cloud providers privacy policy and terms of service.

Note: Because Ari now syncs via iCloud, to ensure your conversations remain privately yours and fully encrypted, Please ensure you enable Advanced Data Protection in your Device's iCloud settings. Failure to enable this feature simply means your conversations with Ari are not fully encrypted but still are only accessible to those who have access to your iCloud account.

Powered by Gemma 4 2B LLM, an open-source technology from HuggingFace(Google), ensuring top-notch performance and reliability.

Download Ari now and experience the simplicity and efficiency of having an AI assistant at your fingertips!

## keywords
GPT 5, Chat, AI, ML, Text Generation, Assistant, uncensored ai, local ai, llm, api, private llm

## promotional_text
One Place for all of your AI Conversations ran locally, self hosted or even leveraging the cloud

## whats_new
5.6.0 also puts Ari on your wrist. The new Apple Watch app is a remote control for Ari on your iPhone: dictate or scribble a question, and the answer streams back to the watch — generated by whatever model you have selected in the app, including fully-offline local models. Add the "Ask Ari" complication or Smart Stack widget to jump straight into a question, have replies spoken aloud from the watch, and use Handoff to continue long answers on your iPhone. If your iPhone is out of reach the question queues and the answer arrives when you reconnect. Watch chats land in a dedicated "Apple Watch" conversation; private conversations remain completely untouchable from the watch, and Fortress Mode applies there too.

5.6.0 turns Ari into a first-class Shortcuts citizen. Every Ari action now takes a dynamic AI Model parameter — Apple Intelligence, any downloaded local model, or any cloud provider you've configured — resolved live, defaulting to whatever the app has selected. Ask Ari can continue an existing conversation and returns clean text for chaining. New actions: Start Conversation, Generate Image, Edit Image, Analyze Documents (PDFs and text extracted on-device), Speak Response with a voice picker, Get/Set Ari Setting (validated, and secrets are never exposed), Run Code Session Task on macOS, and Dispatch Task to Mac from iOS over your existing device network. Private conversations stay private — Shortcuts can't see or touch them — and Fortress Mode applies everywhere.

5.5.0 brings Apple Intelligence chat and Spotlight search. Your regular conversations now show up in system Spotlight — search any phrase you remember and jump straight back into the chat, or use the new "Open Conversation" Siri shortcut. A new per-conversation Private toggle keeps anything sensitive completely out of the index (private chats, their titles, and media are never indexed, and Fortress Mode suspends indexing entirely).

On supported devices Ari can now talk to Apple's on-device foundation model directly in the app — streaming answers, full conversation history, and text-to-speech, with zero data leaving your device and no API key. If Apple Intelligence is off or still downloading, Ari explains why and falls back to its built-in local model automatically. The "Ask Ari" Siri shortcut uses it too when available.

5.4.0 is a major step up for agentic coding. The AI can now drive a sandboxed in-app browser, take screenshots of your local dev server, edit files between turns in a TreeSitter-powered editor, and run real git operations via libgit2 — including push and pull with your saved Personal Access Token, in-memory anonymous remotes so no token ever lands in your .git/config, plus stash, amend, and force push.

Local model downloads also got a polish pass. Multi-shard MLX repos finally show smooth byte-accurate progress instead of the old staircase. Add a Hugging Face token to unlock gated models like Gemma. Cancel + retry buttons on every in-flight download, with proper partial-file cleanup.

## marketing_url
https://wemiller.com/apps/ari-helper/

## support_url
https://wemiller.com

## privacy_policy_url
https://wemiller.com/privacy/
