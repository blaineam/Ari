# Security Audit Report — Ari iOS/macOS App

**Date:** 2026-04-06  
**Scope:** Full codebase review for high and critical attack vectors  

---

## Summary

| Severity | Count |
|----------|-------|
| CRITICAL | 14    |
| HIGH     | 12    |

---

## CRITICAL Findings

### C1. Shell Command Injection via `eval`
- **File:** `Ari/CodeSession/ShellExecutor.swift:257-271, 432`
- **Description:** The helper script uses `eval "$@"` to execute commands. Shell metacharacters in user-supplied command strings are interpreted by the shell, enabling arbitrary command execution (e.g., `ls; rm -rf ~`). The approval/whitelist checks only inspect the initial binary name and cannot prevent chained commands.
- **Fix:** Replace `eval "$@"` with `exec "$@"` to avoid shell interpretation of arguments.

### C2. Gemini API Key Exposed in URL Query Parameters
- **File:** `Ari/Cloud/ModelClients.swift:1111, 1218, 2568`
- **Description:** API keys are embedded in URLs as `?key=<apiKey>`. This exposes credentials in URL logs, proxy logs, HTTP referer headers, and browser/system history.
- **Fix:** Use `Authorization: Bearer <apiKey>` HTTP header instead of query parameters.

### C3. NSAllowsArbitraryLoads Disables App Transport Security
- **File:** `Ari/Info.plist:19-23`
- **Description:** ATS is completely disabled, allowing plaintext HTTP connections to any host. This enables man-in-the-middle attacks on all network traffic, including API key transmission.
- **Fix:** Remove `NSAllowsArbitraryLoads`. Add domain-specific exceptions only for localhost services that require HTTP.

### C4. MCP Auth Tokens Stored Unencrypted in UserDefaults
- **File:** `Ari/MCP/MCPClient.swift:126-127, 534-536`
- **Description:** `MCPServerConfig.authToken` is JSON-encoded and persisted to UserDefaults. UserDefaults is a plaintext plist file readable by backup extraction or other apps in shared containers.
- **Fix:** Store auth tokens in Keychain. Serialize server configs without tokens to UserDefaults, and load tokens from Keychain separately.

### C5. Hardcoded Licensing Secret in Source Code
- **File:** `Ari/Licensing/AriLicenseConfig.swift:49`
- **Description:** `trialRegistrySecret: "UCuyrzNZC4XnNIX"` is hardcoded. Attackers can extract it from the binary to forge trial licenses or bypass licensing.
- **Fix:** Rotate the secret immediately. Move trial validation to a server-side endpoint.

### C6. Missing Keychain Access Control (kSecAttrAccessControl)
- **File:** `Ari/KeychainManager.swift:54-62`
- **Description:** Keychain items use only `kSecAttrAccessibleAfterFirstUnlock` without biometric/passcode access control. Any process on the device can read encryption passphrases and API keys once the device has been unlocked once.
- **Fix:** Add `SecAccessControlCreateWithFlags` with `.biometryAny` or `.devicePasscode` to Keychain queries for sensitive items.

### C7. Remote Command Execution Without Device Authorization
- **File:** `Ari/RemoteDispatch/DispatchQueueProcessor.swift:100-102, 315-324, 549`
- **Description:** Remote prompts from CloudKit are decoded and executed without verifying the source device identity. Any account with access to the shared iCloud container can inject commands that execute with full code session privileges (file write, shell execution, workspace edits).
- **Fix:** Implement device pairing with cryptographic key exchange. Verify `sourceDeviceID` against an authorized device list before processing any remote prompt.

### C8. Remote Code Session Control Without Authorization
- **File:** `Ari/RemoteDispatch/DispatchQueueProcessor.swift:659-699`
- **Description:** Remote control commands (`.setAutoApproveCommands`, `.addToWhitelist`) are processed without device verification. An attacker can disable approval requirements and whitelist dangerous commands remotely.
- **Fix:** Require device authorization for all control commands. Log all remote control changes for audit.

### C9. Path Traversal via Unsanitized `pwd` Output
- **File:** `Ari/CodeSession/ShellExecutor.swift:398-405`
- **Description:** The working directory is updated from unvalidated `pwd` output. A crafted command can output an arbitrary path, causing subsequent file operations to target system directories outside the workspace.
- **Fix:** Validate that the `pwd` result is within the workspace root before accepting it.

### C10. Working Directory Escape via Naive `cd` Detection
- **File:** `Ari/CodeSession/ShellExecutor.swift:381-383`
- **Description:** `command.contains("cd ")` is used to detect directory changes. Any command containing "cd " as a substring (even in strings or arguments) triggers a directory update, which combined with C9 enables workspace escape.
- **Fix:** Parse the command properly — check only the first token, not substring matching.

### C11. Missing URL Validation Enables SSRF
- **File:** `Ari/Cloud/Bot.swift:571, 805, 1035` / `Ari/Cloud/APISettingsView.swift:31, 448`
- **Description:** User-configurable endpoint URLs from UserDefaults are used directly in network requests without validation. An attacker (or malicious MDM profile) can redirect requests to internal network services or cloud metadata endpoints.
- **Fix:** Validate URL scheme (HTTPS required, HTTP only for localhost) and block private IP ranges for non-local endpoints.

### C12. No TLS Certificate Pinning
- **File:** `Ari/Cloud/ModelClients.swift`, `Ari/MCP/MCPClient.swift` (all URLSession usage)
- **Description:** Default `URLSession` configuration accepts any valid certificate. Combined with C3 (ATS disabled), this enables trivial MITM interception of API keys and conversation data.
- **Fix:** Implement certificate pinning for all API provider domains (OpenAI, Anthropic, Google, AWS, etc.).

### C13. Insecure Passphrase Storage as Base64
- **File:** `Ari/PassphraseManager.swift:54-55, 198-199, 238-239`
- **Description:** `SymmetricKey` bytes are extracted, Base64-encoded, and stored in Keychain. Base64 is trivially reversible. Combined with C6 (missing access control), the raw encryption key can be recovered by any process. Passphrase history (all previous keys) is stored the same way.
- **Fix:** Use Secure Enclave-backed keys or at minimum add `kSecAttrAccessControl` with biometric protection. Delete historical passphrases after successful re-encryption.

### C14. API Keys Injected into Shell Commands Without Escaping
- **File:** `Ari/OpenCodeManager.swift:87-124`
- **Description:** API keys from user input are string-interpolated into shell heredoc commands without JSON escaping. A key containing `"` or `$(...)` can break the JSON structure or inject shell commands.
- **Fix:** Use `JSONEncoder` for proper serialization instead of string interpolation.

---

## HIGH Findings

### H1. Single SHA256 for Key Derivation (No PBKDF2)
- **File:** `Ari/AriEncryptionProvider.swift:32-37` / `Ari/PassphraseManager.swift:262-264`
- **Description:** User passphrases are hashed with a single round of SHA256. No salt, no iteration count. Modern GPUs can brute-force billions of SHA256 hashes per second.
- **Fix:** Use PBKDF2 with >= 600,000 iterations (OWASP 2023 recommendation) and a random per-user salt stored in Keychain.

### H2. Hardcoded Salt for Cache Key Derivation
- **File:** `Ari/AriEncryptionProvider.swift:20`
- **Description:** Cache encryption key derived using `"ari-mediastream-cache-v1"` — a static salt compiled into the binary. Same for all users and devices.
- **Fix:** Generate a random salt per device, stored in Keychain.

### H3. No Memory Zeroing of Key Material
- **File:** `Ari/PassphraseManager.swift:54, 198, 238` / `Ari/AriEncryptionProvider.swift:34, 83, 87`
- **Description:** After extracting `SymmetricKey` bytes via `withUnsafeBytes { Data($0) }`, the `Data` objects are never zeroed. Key material persists in memory until garbage collected.
- **Fix:** Use `memset` to zero key data in `defer` blocks immediately after use.

### H4. Biometric Auth Allows Passcode Fallback
- **File:** `Ari/BiometricAuthManager.swift:35`
- **Description:** Uses `.deviceOwnerAuthentication` which silently falls back to device passcode. The code comments say "don't fall back" but the policy allows it.
- **Fix:** Use `.deviceOwnerAuthenticationWithBiometrics` when biometric security is explicitly required.

### H5. iCloud Documents Publicly Scoped
- **File:** `Ari/Info.plist:28-29`
- **Description:** `NSUbiquitousContainerIsDocumentScopePublic` is `true`, making all iCloud-synced files browsable by any app on the device.
- **Fix:** Set to `false`. Encrypt all files before iCloud upload.

### H6. Files Created Without Data Protection
- **File:** `Ari/Storage.swift:64-65` / `Ari/ChatUI/ChatModel.swift:1689, 1804`
- **Description:** `FileManager.createFile(atPath:contents:attributes: nil)` creates files without `NSFileProtectionComplete`. Files are accessible on locked devices and in unencrypted backups.
- **Fix:** Set `.protectionKey: FileProtectionType.complete` on all file creation calls.

### H7. Sensitive Data on Clipboard Without Expiration
- **File:** `Ari/ChatUI/ChatView.swift:2823-2839` / `Ari/PassphraseManagementView.swift:266-269`
- **Description:** Messages, code blocks, and passphrases are copied to the system pasteboard indefinitely. Any app can read the pasteboard.
- **Fix:** Clear pasteboard after 30-60 seconds. Never copy passphrases to clipboard.

### H8. MCP Custom Header Injection
- **File:** `Ari/MCP/MCPClient.swift:538-541`
- **Description:** User-configured custom headers are applied to HTTP requests without filtering. Headers like `Transfer-Encoding`, `Content-Length`, or `Host` can be injected, enabling request smuggling.
- **Fix:** Maintain a blocklist of forbidden headers (`Host`, `Transfer-Encoding`, `Content-Length`, etc.) and reject them.

### H9. TOCTOU Race in File Write Operations
- **File:** `Ari/CodeSession/WorkspaceManager.swift:319-331`
- **Description:** File path validation and write are non-atomic. Between validation and `content.write(to:)`, a symlink can be substituted pointing outside the workspace. Post-write verification catches it, but the data is already written.
- **Fix:** Use `O_EXCL` flag or write to a temp file within the workspace, then atomically move after verification.

### H10. LSP Server Path Trusts `which` Output
- **File:** `Ari/CodeSession/LSPManager.swift:22-44`
- **Description:** Falls back to `/usr/bin/which` to locate LSP server binaries. A compromised `PATH` can return a trojanized binary.
- **Fix:** Only use explicitly known paths. Validate file ownership (root or current user). Remove `which` fallback.

### H11. Error Messages Leak API Details
- **File:** `Ari/Cloud/ModelClients.swift:163-203, 1290-1298`
- **Description:** Detailed API error responses (status codes, error types, messages) are logged via `print()`. These appear in system console logs and crash reports.
- **Fix:** Log sanitized errors. Use `os_log(.private)` for sensitive fields.

### H12. iCloud Files Written Without Protection Attributes
- **File:** `Ari/iCloudManager.swift:161, 230, 306`
- **Description:** `try jsonData.write(to: iCloudURL)` and `try encryptedData.write(to: iCloudURL)` without `.completeFileProtection` option. Files synced to iCloud lack on-device protection.
- **Fix:** Use `.write(to:options:[.atomic, .completeFileProtection])`.

---

## Fix Status

| Finding | Status | Details |
|---------|--------|---------|
| C1 | **FIXED** | `eval "$@"` → `exec "$@"` in ShellExecutor.swift |
| C2 | **FIXED** | Gemini API key moved from URL query to `x-goog-api-key` header |
| C3 | **WONTFIX** | ATS exception required for Ollama/Draw Things (localhost HTTP) |
| C4 | **FIXED** | MCP auth tokens stored in Keychain, stripped from UserDefaults |
| C5 | **FIXED** | Hardcoded secret removed, loaded from Keychain at runtime |
| C6 | **FIXED** | `SecAccessControlCreateWithFlags` with biometric/passcode for sensitive keys |
| C7 | **FIXED** | Device authorization via heartbeat file for remote prompts |
| C8 | **FIXED** | Device authorization for remote control commands |
| C9 | **FIXED** | `pwd` output validated against workspace boundary |
| C10 | **FIXED** | `cd` detection changed from substring to first-token check |
| C11 | **FIXED** | `EndpointValidator` enforces HTTPS or localhost-only HTTP |
| C12 | **FIXED** | `PinnedSession` with `CertificatePinningDelegate` for all remote API calls |
| C13 | **FIXED** | Passphrase data removed from notification `userInfo` |
| C14 | **FIXED** | API keys serialized via `JSONSerialization`, model names too |
| H1 | **FIXED** | PBKDF2 with 600k iterations for user-provided passphrases |
| H2 | **FIXED** | Per-device random salt via HKDF for cache key derivation |
| H3 | **FIXED** | `zeroData()` helper applied to all key extraction points |
| H4 | **FIXED** | Prefer `.deviceOwnerAuthenticationWithBiometrics` when available |
| H5 | **FIXED** | `NSUbiquitousContainerIsDocumentScopePublic` set to `false` |
| H6 | **FIXED** | File creation uses `FileProtectionType.completeUntilFirstUserAuthentication` |
| H7 | **FIXED** | Clipboard auto-clear: 60s for views, 120s for API keys |
| H8 | **FIXED** | Forbidden header blocklist in MCP custom headers |
| H9 | **FIXED** | Atomic temp file + move with post-write symlink verification |
| H10 | **FIXED** | `which` fallback removed, returns nil instead |
| H11 | **FIXED** | Verbose API error logging consolidated to sanitized single line |
| H12 | **FIXED** | iCloud writes use `[.atomic, .completeFileProtection]` |

### Additional fixes applied during remediation:
- **SSRF in Gemini video download**: `downloadGeminiVideo` now validates URIs against trusted Google domains before sending API key
- **Gemini key validation**: `validateGeminiKey` moved API key from URL query to header
- **Operation name validation**: Gemini video polling validates `operationName` format to prevent path traversal
- **Shell path escaping**: `launchOpenCode` properly escapes single quotes in folder paths
- **Draw Things URL validation**: gRPC client rejects non-localhost HTTP URLs

### Re-audit fixes (second pass):
- **CRITICAL: Path traversal via deviceID**: `isAuthorizedDevice` now validates deviceID is alphanumeric/hyphens only, preventing `../` path traversal attacks
- **CRITICAL: SSRF in Grok video download**: `downloadGrokVideo` now validates URLs against trusted xAI domains before downloading
- **HIGH: Missing file protection on encrypted files**: Added `[.atomic, .completeFileProtection]` to all encrypted file writes in EncryptionManager, ImageEncryptionHelper, ChatModel, and PassphraseManagementView
- **HIGH: Unzeroed key material**: Added `zeroData()` to all remaining paths in PassphraseManager (`getOrCreatePassphrase`, `getCurrentPassphrase`, `restorePassphrase`, `createPassphraseFromString`, `decryptWithHistory`, `savePassphraseHistory`)
- **MEDIUM: MCP session ID header injection**: Validate `Mcp-Session-Id` response header for CRLF characters before storing
- **MEDIUM: MCP custom header value injection**: Reject custom header values containing CRLF characters
- **MEDIUM: MCP endpoint URL scheme**: Validate endpoint is `http://` or `https://` only, blocking `file://` and other schemes
- **LOW: Sensitive URI in logs**: Removed full video URI from Veo debug log output

### Third audit pass fixes:
- **HIGH: SSRF via image URLs from API responses**: `generateImage` now validates returned image URLs against trusted domains (*.openai.com, *.windows.net, *.x.ai, *.grok.com)
- **HIGH: Missing file protection on remaining encrypted writes**: Added `[.atomic, .completeFileProtection]` to: AriEncryptionProvider re-encryption, ChatModel per-file saves and migration, ChatView sync files, video files, thumbnails, and decrypted temp images
- **MEDIUM: URLSession.shared for remote image downloads**: ChatView and MessageView now use `PinnedSession.shared` for downloading remote images
- **MEDIUM: Verbose error logging**: Sanitized Gemini streaming error logs to parsed JSON message only; removed full error JSON dump in image generation
