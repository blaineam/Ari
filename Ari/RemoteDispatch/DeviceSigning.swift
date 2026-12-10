import Foundation
import CryptoKit

/// Round 20: per-device HMAC signing of the iCloud dispatch queue files and of remote approvals.
///
/// Threat: the iCloud container is writable by anything that can write the account's iCloud Drive files, and the sender identity in a queue file
/// (`sourceDeviceID`) is a string anyone can copy (this Mac's id is public: Bonjour name, heartbeat file name). Every file the executor acts on is
/// therefore signed, and the signature is checked BEFORE acting.
///
/// Keys: one random 32-byte master secret lives in the Keychain (synchronised through iCloud Keychain, which is a different trust domain from iCloud
/// Drive; an attacker who can only write Drive files cannot read it). Each device's signing key is derived from the master and ITS OWN device id with
/// HKDF-SHA256, so a signature made as device A does not verify as device B. A device without the master (not yet synced, locked, removed) signs and
/// verifies nothing: everything fails closed, the sender is told to wait for iCloud Keychain.
///
/// Format: `v1.<hex HMAC-SHA256 over "ari.sig.v1" 0x1F <purpose> 0x1F <device id> 0x1F <canonical payload>>`. The purpose separates a queue file from an
/// approval request or response, so a signature cannot be replayed as another kind of message.
enum DeviceSigning {
    enum Purpose: String { case queuePrompt = "queue-prompt", approvalRequest = "approval-request", approvalResponse = "approval-response" }

    /// Where the master secret comes from. Production: the Keychain. Tests and the harness: memory.
    protocol MasterKeyStore: AnyObject {
        /// The existing master, or nil. Never creates one.
        func existingMaster() -> Data?
        /// Create (and store) a master if none exists; returns the master now in effect, nil if it could not be stored.
        func createMasterIfNeeded() -> Data?
    }

    /// The app uses the Keychain store; the harness (compiled with -DARI_SIGNING_STANDALONE, without the Keychain file) and tests install their own.
    nonisolated(unsafe) static var store: MasterKeyStore? = {
        #if ARI_SIGNING_STANDALONE
        return nil
        #else
        return KeychainMasterKeyStore()
        #endif
    }()

    static let separator = "\u{1F}"

    static func deviceKey(master: Data, deviceID: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: master), salt: Data("ari.device-signing.v1".utf8),
                               info: Data(deviceID.utf8), outputByteCount: 32)
    }

    private static func message(purpose: Purpose, deviceID: String, payload: Data) -> Data {
        var m = Data(("ari.sig.v1" + separator + purpose.rawValue + separator + deviceID + separator).utf8)
        m.append(payload)
        return m
    }

    static func hex(_ d: some Sequence<UInt8>) -> String { d.map { String(format: "%02x", $0) }.joined() }
    static func unhex(_ s: String) -> Data? {
        guard s.count % 2 == 0 else { return nil }
        var out = Data(); var i = s.startIndex
        while i < s.endIndex { let j = s.index(i, offsetBy: 2); guard let b = UInt8(s[i..<j], radix: 16) else { return nil }; out.append(b); i = j }
        return out
    }

    /// Sign `payload` as `deviceID`. Creates the master secret on first use (only here, never when verifying). Nil when no key can be had.
    static func sign(_ payload: Data, purpose: Purpose, as deviceID: String, master: Data? = nil) -> String? {
        guard !deviceID.isEmpty, let master = master ?? store?.existingMaster() ?? store?.createMasterIfNeeded() else { return nil }
        let mac = HMAC<SHA256>.authenticationCode(for: message(purpose: purpose, deviceID: deviceID, payload: payload), using: deviceKey(master: master, deviceID: deviceID))
        return "v1." + hex(mac)
    }

    /// Whether `signature` is a valid signature by `deviceID` over `payload`. False for a missing signature, an unknown format, a missing master key,
    /// or any mismatch. Constant-time comparison.
    static func verify(_ signature: String?, payload: Data, purpose: Purpose, from deviceID: String?, master: Data? = nil) -> Bool {
        guard let signature, signature.hasPrefix("v1."), let deviceID, !deviceID.isEmpty,
              let master = master ?? store?.existingMaster(),
              let mac = unhex(String(signature.dropFirst(3))), mac.count == 32 else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: message(purpose: purpose, deviceID: deviceID, payload: payload),
                                                       using: deviceKey(master: master, deviceID: deviceID))
    }

    /// Canonical bytes of an ordered list of fields (length-prefixed, so no field can bleed into the next).
    static func canonical(_ fields: [String]) -> Data {
        var d = Data()
        for f in fields { let b = Data(f.utf8); d.append(Data("\(b.count):".utf8)); d.append(b); d.append(0x1E) }
        return d
    }
    static func sha256Hex(_ d: Data) -> String { hex(SHA256.hash(data: d)) }
}

/// In-memory master (tests, harness).
final class MemoryMasterKeyStore: DeviceSigning.MasterKeyStore {
    var master: Data?
    init(master: Data? = nil) { self.master = master }
    func existingMaster() -> Data? { master }
    func createMasterIfNeeded() -> Data? {
        if master == nil { master = Data((0..<32).map { _ in UInt8.random(in: 0...255) }) }
        return master
    }
}
