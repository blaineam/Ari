# Tessera

**Cryptographic App Licensing for macOS**

Zero infrastructure. Zero tracking. Unforgeable licenses.

---

Tessera is a Swift package that adds a complete licensing system to your macOS app for distribution outside the Mac App Store. It uses Ed25519 cryptographic signatures to create unforgeable license keys, with a hardware-anchored trial system that resists bypass, and a remote revocation mechanism that runs on a static JSON file — no servers required.

## Quick Start

### 1. Add Tessera to your Xcode project

Add the `Tessera` directory as a local Swift package in Xcode:

**File → Add Package Dependencies → Add Local → select the `Tessera/` directory**

Or reference it in your `Package.swift`:

```swift
.package(path: "../Tessera")
```

### 2. Generate your keypair

```bash
pip install cryptography
python3 TesseraTools/tessera_cli.py generate-keypair --output-dir ./keys
```

This creates:
- `keys/private.pem` — Keep this secret! Used to sign licenses.
- Prints the base64 public key to embed in your app.

### 3. Configure Tessera in your app

```swift
import Tessera

@MainActor
let tessera = Tessera(configuration: .init(
    publicKeyBase64: "YOUR_BASE64_PUBLIC_KEY_HERE",
    revocationURL: URL(string: "https://yourdomain.com/revoked.json")!,
    trialDurationDays: 14,
    appIdentifier: "com.yourcompany.yourapp",
    appDisplayName: "Your App"
))
```

### 4. Gate your UI

```swift
@main
struct MyApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .tesseraGate(tessera)
        }
    }
}
```

That's it. Your app is now gated behind a valid license or active trial.

### 5. Generate licenses

```bash
# Generate a 1-year pro license
python3 TesseraTools/tessera_cli.py generate \
    --private-key ./keys/private.pem \
    --tier pro \
    --duration 365

# Output: TESS-eyJsa...Qw==-a8Hk...9g==
```

Or use the GitHub Action to generate licenses from anywhere (see below).

---

## How It Works

### License Keys

A Tessera license key looks like:
```
TESS-eyJsaWQiOiJhYm...base64payload...-c2lnbmF0dXJl...base64sig...
```

It contains a JSON payload signed with Ed25519:

```json
{
    "lid": "550e8400-e29b-41d4-a716-446655440000",
    "iat": 1712300000,
    "exp": 1743836000,
    "tier": "pro",
    "feat": 0,
    "v": 1
}
```

- **lid**: License ID (UUID) — used for revocation lookup
- **iat**: Issued-at timestamp
- **exp**: Expiry timestamp (0 = perpetual)
- **tier**: License tier name
- **feat**: Feature flags bitmask
- **v**: Schema version

The signature is verified against the embedded public key. Without the private key, creating a valid license is computationally impossible.

### Trial System

The trial is hardware-anchored and stored in three independent locations:

| Location | Survives App Delete? |
|----------|---------------------|
| macOS Keychain | Yes |
| Hidden file (`~/Library/.tessera_*`) | Yes |
| UserDefaults | No |

Anti-bypass measures:
- If **any** anchor has a valid token → trial was already started
- Anchors disagreeing on start date → earliest date wins (prevents backdating)
- Hardware fingerprint (IOPlatformUUID hash) → prevents copying between Macs
- Monotonic date tracking → detects clock manipulation

### Revocation

Host a static JSON file anywhere (GitHub Pages, your domain, S3, etc.):

```json
{
    "revoked": ["license-uuid-1", "license-uuid-2"],
    "messages": {
        "license-uuid-1": "Transferred to new key."
    },
    "updated": "2026-04-05T00:00:00Z"
}
```

The app fetches this periodically and caches it locally. If the network is unavailable, the cached list is used within a configurable grace period (default: 30 days).

To revoke a license, just add its UUID to the list.

### Binary Integrity

On macOS, Tessera verifies the app's code signature at runtime using `SecCodeCheckValidity`. This detects binary patching (e.g., hex-editing the embedded public key). Combined with Apple's notarization requirement, this makes tampering extremely difficult.

---

## Dual Distribution (MAS + Direct)

Tessera supports a single codebase for both Mac App Store and direct distribution using a compiler flag:

**Xcode → Build Settings → Swift Compiler - Custom Flags:**
- MAS target: add `-DAPPSTORE`
- Direct target: leave it out

In your code:

```swift
ContentView()
    .tesseraGateIfNeeded(tessera)
```

On `APPSTORE` builds, the gate is a no-op. On direct builds, it enforces licensing.

---

## GitHub Action

Generate licenses from anywhere using the included GitHub Action:

1. Add secrets to your repo:
   - `TESSERA_PRIVATE_KEY` — Your Ed25519 private key PEM
   - `PAGES_REPO_TOKEN` — PAT with repo scope for your GitHub Pages repo

2. Trigger the action:
   - Go to Actions → "Tessera: Generate License"
   - Select tier, duration, and optional nickname
   - The action generates the key and updates your licenses.json

---

## Management Dashboard

The Tessera Dashboard (`dashboard.html`) is a zero-infrastructure management UI:

- View all issued licenses with status, expiry timeline, and nicknames
- Revoke/unrevoke licenses with custom messages
- Trigger license generation via GitHub Action
- Edit nicknames for personal reference
- Track subscription renewal dates

It runs entirely client-side using the GitHub API with a Personal Access Token.

---

## Configuration Reference

| Parameter | Type | Default | Description |
|-----------|------|---------|-------------|
| `publicKeyBase64` | String | (required) | Ed25519 public key, base64-encoded |
| `revocationURL` | URL | (required) | URL to the revocation JSON file |
| `trialDurationDays` | Int | 14 | Trial length in days (0 to disable) |
| `appIdentifier` | String | (required) | Bundle ID or unique app identifier |
| `offlineGracePeriodDays` | Int | 30 | Max days without revocation check |
| `revocationCheckIntervalHours` | Int | 24 | How often to re-fetch revocation list |
| `trialSalt` | String | "tessera-v1" | Salt for trial tokens (change to invalidate old trials) |
| `purchaseURL` | URL? | nil | Link to purchase page (shown in activation UI) |
| `appDisplayName` | String | "App" | App name shown in the activation UI |

---

## Security Model

| Attack | Defense |
|--------|---------|
| Forge a license | Ed25519 — computationally infeasible without private key |
| Patch binary | `SecCodeCheckValidity` runtime integrity check |
| Reset trial (delete app) | Keychain + hidden file persist through app deletion |
| Reset trial (delete Keychain) | Hidden file persists; any anchor = trial started |
| Clock manipulation | Monotonic date tracking detects backwards clock |
| Copy trial to another Mac | Hardware fingerprint (IOPlatformUUID) mismatch |
| Modify revocation cache | Cache stored in Keychain, integrity verified |
| MITM revocation check | HTTPS + expected JSON schema validation |

---

## API Reference

### Tessera (Main Class)

```swift
@MainActor
public final class Tessera: ObservableObject {
    @Published public private(set) var state: TesseraState
    @Published public private(set) var license: TesseraLicense?

    public init(configuration: TesseraConfiguration)

    public func evaluate() async              // Check current state
    public func activate(rawKey: String) async throws  // Activate a license
    public func deactivate()                  // Remove license from this machine
    public func recheckRevocation() async     // Force revocation check
    public var hasUsedTrial: Bool             // Whether trial was ever started
}
```

### TesseraState

```swift
public enum TesseraState {
    case licensed(TesseraLicense)           // Valid license active
    case trial(daysRemaining: Int)          // Within trial period
    case trialExpired                       // Trial finished
    case expired(TesseraLicense)            // License past expiry
    case revoked(TesseraLicense, message: String?)  // License revoked
    case unlicensed                         // No license or trial

    public var isUnlocked: Bool             // Whether app should be usable
    public var statusDescription: String    // Human-readable status
}
```

### SwiftUI Modifiers

```swift
// Gate with default activation UI
ContentView().tesseraGate(tessera)

// Gate with custom activation UI
ContentView().tesseraGate(tessera) {
    MyCustomActivationView()
}

// Conditional gate (no-op on APPSTORE builds)
ContentView().tesseraGateIfNeeded(tessera)
```

---

## License

MIT License — free for commercial and open-source use.

Copyright (c) 2026 Blaine Miller
