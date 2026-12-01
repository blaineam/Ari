# ElevenLabs voices

Spoken chat replies in the person's own ElevenLabs voices.

## Pieces

| Piece | Where |
|---|---|
| API client (voices, speech, word timings) | `ElevenLabsVoice` product in [MillerKit](https://github.com/blaineam/MillerKit) 1.4.0+ |
| Settings, key, permission, gating | `Ari/Audio/ElevenLabsVoiceStore.swift` |
| Voice chooser sections | `Ari/Audio/ElevenLabsVoiceSections.swift` |
| Sentence queue and playback | `Ari/Audio/SpeechManager.swift` |
| Tests | `AriTests/ElevenLabsVoiceTests.swift` |

## Rules

Reply text is sent only when all of these hold, checked for every sentence:

- the person turned it on, on this device, after the alert saying what is sent;
- a key is saved (Keychain, synced like Ari's other provider keys) and a voice
  is chosen;
- Fortress Mode is off;
- no part of the reply came from a private conversation.

Removing the key also turns the permission off. Redirects are refused, so the
key cannot be forwarded to another host. Voice previews send a fixed sample
sentence, not chat text.

## Not covered yet

Film narration, Watch spoken replies and Eleven Music still use what they used
before.

## Before release

- Store description, review notes and privacy policy need to name ElevenLabs.
- Check ElevenLabs' OEM and prohibited-use terms.
- Try it with a real account: tests run against a stubbed server only.
