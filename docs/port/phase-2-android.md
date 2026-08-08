# Phase 2 — Android

**Where:** the same Kotlin repo, `androidMain`.
**Size:** M — by far the cheapest phase, which is the whole argument for KMP.
**Depends on:** Phase 1 complete.

> Expand into numbered `P2-nn` tasks in `STATUS.md` at phase start.

---

## Goal

Ship the Phase 1 feature set on Android from the same `commonMain`, with Android-native
platform bindings and a UI that respects phone form factor.

## Definition of done

1. Installs and runs on a modern Android phone.
2. Same feature set as the Windows MVP: cloud chat, local chat, local storage, settings.
3. `commonMain` is genuinely shared — no forked copies of model, storage, crypto, or
   provider code. If you find yourself copying a `commonMain` file into `androidMain`,
   stop and fix the abstraction instead.
4. Passes the same Phase 0 golden fixtures on-device.

---

## Work areas

### A. `actual` implementations
| `expect` | Android `actual` |
| --- | --- |
| `SecretStore` | Android Keystore |
| `ContainerLocator` | app-private internal storage; media in app-private dirs |
| `LlamaBridge` | llama.cpp via JNI/NDK, Vulkan backend with CPU fallback |
| notifications | `NotificationManager` |

### B. llama.cpp for Android
The real work of this phase. NDK build, ABI selection (arm64-v8a only is defensible),
Vulkan backend, and — most importantly — **memory limits**. A phone will OOM on models
that are fine on a desktop.

Ari's Apple side already sizes the first-launch model to the device. Do the same here,
more conservatively. The Haven Android experience is directly relevant: seal/inference
buffers can run several times plaintext size, and the practical rule was to check
available heap and skip anything over a fraction of it rather than trying and dying.

### C. Compose UI for phone
Same Compose code where it can be, but navigation and layout diverge: the desktop
sidebar becomes a drawer, settings become a stack of screens rather than a wide pane.
Budget for this honestly — "Compose is shared" is true of components and false of
navigation.

### D. Android system model
Gemini Nano via AICore / ML Kit GenAI as the analog of the Apple Intelligence backend.
It slots in behind the same backend abstraction as everything else. Optional for the
phase — do it if it lands cleanly, defer to Phase 3 if it fights.

### E. Play Billing
If the app is paid. Confirm the model with the owner before building it.

---

## Watch for

- **Background execution.** Android will kill a long local inference in the background.
  Foreground service, or accept that inference pauses.
- **Storage permissions** for attachment import/export.
- **File paths.** Nothing outside `ContainerLocator` should ever construct a path.
  If Phase 1 leaked path construction into `commonMain`, this is where it hurts.
