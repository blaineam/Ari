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

More to love: Text-to-Speech (device voice, Ava, or ElevenLabs with your API key); long-press to copy or retry across models; syntax highlighting with one-tap code copy; Previous Chats synced via iCloud.

Soundboard makes music with your own Suno or ElevenLabs account.

On Apple Intelligence (iOS 26 / macOS 26 and later), Ari uses the on-device foundation model by default — private, no API key, no network. Attach images: on iOS 27 and macOS 27 the model sees them directly; on OS 26 Ari describes them on-device with the Vision framework (text, tables, barcodes, subjects). Prefer full vision models? Pick one from the menu.

Download on-device models with a tap — Google's Gemma 4 for chat, Stable Diffusion converted for Core ML for pictures — or import a model folder of your own. Self-host with Ollama or any OpenAI-compatible server (LM Studio, vLLM, llama.cpp, LiteLLM), or generate images with Draw Things over gRPC.

New in Ari 7: Ari makes pictures and films, and repairs the ones you already have. Films is a studio — write a film as a list of shots, render them one at a time, keep the ones that work, and watch the cut come together in a player above the timeline. Pictures get a canvas editor: brush over a crease and heal it, paint a leash or a stranger out of the frame, or treat the whole photograph — repair, denoise, sharpen camera shake, colorize, upscale four times. Every restoration model runs on your device and downloads on first use rather than shipping in the app.

Point the camera at something and ask about it. Look at Something sends the frame to whichever model you have selected — on-device, self-hosted or cloud — captions the answer under the picture and speaks it if you like. Talk to it and it listens, answers, then listens again. It sits beside the microphone, and goes on the Lock Screen, Control Center, the Action Button or Siri.

Cloud providers with your own keys: OpenAI (GPT-6 and GPT-5 families plus GPT Image), xAI Grok (4.7 plus Grok Imagine), Anthropic Claude, Google Gemini (plus Nano Banana and Omni video), and AWS Bedrock. Image-capable models accept photos; import text and source files. Cloud use reminds you each provider's privacy policy applies.

On Mac, open a Code Session on a project folder with Grok for agentic tools — read, edit, search, git, shell, browser, web, and MCP — so Ari's GUI agent matches a terminal coding agent.

Note: For strongest privacy with iCloud sync, enable Advanced Data Protection. Without it, conversations stay limited to your iCloud account but are not fully end-to-end encrypted.

Optionally powered by Gemma 4 (HuggingFace) for offline chat and image understanding.

## keywords
GPT 5, Chat, AI, ML, Text Generation, Assistant, on device ai, local ai, llm, api, private llm

## promotional_text
Chat, generate and restore — on your device, self-hosted or in the cloud. Now with a film studio, a photo editor and a camera that answers.

## whats_new
• New: hear chat replies in your own ElevenLabs voices, using your API key and credits. It stays off until you allow it. Private chats and Fortress Mode never use it. ElevenLabs limits its free plan to non-commercial use.
• New: Soundboard, beside Photo Studio and Film Studio. Connect your own Suno or ElevenLabs account, describe the music, and listen to and keep what they make. It uses your credits there (ElevenLabs music needs a paid ElevenLabs plan), and Ari asks before every request. Fortress Mode turns it off.
• New: Film Studio can render your shots with the ComfyUI video workflows you import, on your own server.
• Sensitive content you reveal is now blurred again after you leave Ari, including when an on-device model is selected. Before, it could stay visible when you came back.
• ComfyUI jobs no longer fail with “The request timed out” just because the server was briefly too busy to answer. Ari keeps waiting for your picture or video.
• Stopping a ComfyUI job now reliably stops it on the server too.
• New Shape setting for ComfyUI: Automatic follows an attached picture, or choose square, 16:9, 9:16, 4:3 or 3:4. Imported workflows follow it when they use Ari’s width and height placeholders.

## whats_new_macos
• New: hear chat replies in your own ElevenLabs voices, using your API key and credits. It stays off until you allow it. Private chats and Fortress Mode never use it. ElevenLabs limits its free plan to non-commercial use.
• New: Soundboard, beside Photo Studio and Film Studio. Connect your own Suno or ElevenLabs account, describe the music, and listen to and keep what they make. It uses your credits there (ElevenLabs music needs a paid ElevenLabs plan), and Ari asks before every request. Fortress Mode turns it off.
• New: Film Studio can render your shots with the ComfyUI video workflows you import, on your own server.
• Sensitive content you reveal is now blurred again after you leave Ari, including when an on-device model is selected. Before, it could stay visible when you came back.
• Ari for Mac can now wake a sleeping ComfyUI, LocalAI or Ollama computer on your network when you send it work. Add its hardware address in Settings under Self-Hosted, Wake a Sleeping Server. The computer must be set up to wake from the network.
• ComfyUI jobs no longer fail with “The request timed out” just because the server was briefly too busy to answer. Ari keeps waiting for your picture or video.
• Stopping a ComfyUI job now reliably stops it on the server too.
• New Shape setting for ComfyUI: Automatic follows an attached picture, or choose square, 16:9, 9:16, 4:3 or 3:4. Imported workflows follow it when they use Ari’s width and height placeholders.
• ComfyUI support. Make pictures and video clips with ComfyUI on a computer you own. Pick any of its models for quick pictures, or import a workflow exported from ComfyUI for video and more. Attach a photo to start from it.
• LocalAI support. Make pictures and clips with LocalAI's models, and add its chat and vision models to Ari in one tap.
• Both count as your own network under Fortress Mode while their address is on your network.
• More of Ari is translated, including Auto-Export, pinning and archiving, and Luma recipes.
• Fixed a freeze that could happen in a chat while a retry or repeat queue was running.
• Media gallery controls now stay out of the way while a slideshow plays.
• You can now delete a message with a generated video: touch and hold (or right-click) the video and choose Delete.
• Conversations with only generated videos now offer Export Generated Media and View Media Gallery. Export saves videos as well as pictures.
• Auto-export now saves generated videos too, plus pictures and videos your other devices make for you once they sync.
• Videos in a chat now get the same sensitive content cover as pictures.
• Previewing a video in a private chat no longer leaves a decrypted copy behind.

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

## review_notes_ios
7.4.0 adds three optional features. Each uses an account or server the person already has, stays off until they set it up, and does nothing in Fortress Mode. The rest of the app works without any of them, so there is no demo account.

1. ElevenLabs voices (Text to Speech settings). The person pastes their own ElevenLabs API key (kept in the Keychain) and chooses a voice. Ari first says what will be sent and asks permission. Only the text being read goes to ElevenLabs; private chats never use it.

2. Soundboard, beside Photo Studio and Film Studio. The person makes music with their own Suno or ElevenLabs account and credits. Suno: they sign in on Suno's own page (OAuth, so the app never sees their password) and Ari lists, plays and keeps their songs. Ari asks before every request that spends credits. Suno does not let other apps stream its songs, so a song plays in Suno's own embedded player inside Soundboard, as Suno requires. ElevenLabs music needs a paid ElevenLabs plan. Only what the person types into Soundboard is sent; never their conversations. With Suno connected, the assistant in a chat can propose a song as a card with a Make button, and nothing is made until the person taps it and agrees to the credits.

3. Film Studio can render shots with ComfyUI video workflows the person imports, on a ComfyUI server they run themselves.

Background audio: Soundboard music keeps playing with the screen locked or Ari in the background and shows in the lock screen and Control Center (play, pause, next, previous), as in any music app. That is the only use of the audio background mode; Ari does not play audio in the background for any other reason.

Privacy: the privacy policy describes what Soundboard and ElevenLabs voices send. This version also fixes a problem where a downloaded on-device model could be saved under the wrong file names and fail to load.

## review_notes_macos
7.4.0 replaces 7.3.4, which we withdrew from review, and includes everything in it. It adds three optional features. Each uses an account or server the person already has, stays off until they set it up, and does nothing in Fortress Mode. The rest of the app works without any of them, so there is no demo account.

1. ElevenLabs voices (Text to Speech settings). The person pastes their own ElevenLabs API key (kept in the Keychain) and chooses a voice. Ari first says what will be sent and asks permission. Only the text being read goes to ElevenLabs; private chats never use it.

2. Soundboard, beside Photo Studio and Film Studio. The person makes music with their own Suno or ElevenLabs account and credits. Suno: they sign in on Suno's own page (OAuth, so the app never sees their password). Ari asks before every request that spends credits. Suno does not let other apps stream its songs, so a song plays in Suno's own embedded player inside Soundboard, as Suno requires. ElevenLabs music needs a paid ElevenLabs plan. Only what the person types into Soundboard is sent; never their conversations. With Suno connected, the assistant in a chat can propose a song as a card with a Make button, and nothing is made until the person taps it and agrees to the credits.

Sign-in uses a temporary listener on 127.0.0.1 (a random local port) that receives Suno's redirect after the person signs in on Suno's page, then closes. It accepts nothing from the network and is covered by the com.apple.security.network.server entitlement explained in our earlier reply (appreview-network-server-entitlement).

3. Film Studio can render shots with ComfyUI video workflows the person imports, on a ComfyUI server they run themselves.

Soundboard music keeps playing when the window is in the background and responds to the Mac's media keys and Now Playing controls.

Privacy: the privacy policy describes what Soundboard and ElevenLabs voices send. This version also fixes a problem where a downloaded on-device model could be saved under the wrong file names and fail to load.
