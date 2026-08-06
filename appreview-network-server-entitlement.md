# App Review reply — `com.apple.security.network.server`

Paste into Resolution Center. Facts verified against the 5.9.0 source, not boilerplate.

---

Ari includes `com.apple.security.network.server` because three features accept
inbound network connections. All three serve only the user's own machine or the
user's own other devices — none of them accept connections from third parties,
and none of them expose user content to the internet.

**1. Direct Device Link (the reason the entitlement is required)**

Ari lets a person send a prompt from one of their devices and have it run on
another — for example, starting a request on iPhone and having it execute on
their Mac, which holds the local models and API keys. This is the app's
"remote dispatch" feature.

When the user's devices are on the same local network, Ari connects them
directly instead of relaying every message through iCloud. The receiving device
publishes a Bonjour service (`NWListener` with a Bonjour service type) and
accepts an inbound connection from the sending device. Accepting that inbound
connection is what requires the server entitlement.

Security posture of that listener:
- Connections are TLS, authenticated with a pre-shared key stored in the user's
  iCloud Keychain. Only devices signed into the same Apple Account possess that
  key, so no other machine on the network can complete a handshake.
- The listener carries only the user's own dispatch traffic between their own
  devices. It is not a public service and advertises no third-party access.
- It is a pure latency optimization. Everything also works over iCloud, and the
  user can turn Direct Device Link off in Settings, in which case the listener
  is never started.

**2. Local Inference API (off by default)**

An optional loopback-only HTTP endpoint that lets developer tooling on the same
Mac run prompts through the models Ari already has configured. It is:
- bound with `requiredInterfaceType = .loopback` and with cellular, Wi-Fi,
  wired, and all other interfaces explicitly prohibited, so it is unreachable
  from any other machine;
- off by default, behind an explicit settings toggle;
- authenticated — every request must present a bearer token held in the
  keychain, and requests carrying an `Origin` header are rejected so a web page
  cannot reach it.

**3. Code Session local preview server**

Serves locally generated preview content to an in-app web view on the same
machine. Loopback only.

No inbound listener transmits user conversations off the device except to the
user's own paired devices as described in (1), and that traffic is
end-to-end encrypted with a key only the user's devices hold.
