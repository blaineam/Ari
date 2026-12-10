import Foundation
import Security

/// Round 20: the production master-key store (iCloud Keychain through `KeychainManager`). Creating the master is the only write; reading never creates.
final class KeychainMasterKeyStore: DeviceSigning.MasterKeyStore, @unchecked Sendable {
    static let key = "AriDeviceSigningMaster.v1"
    func existingMaster() -> Data? {
        guard case .found(let d) = KeychainManager.shared.readData(forKey: Self.key), d.count == 32 else { return nil }
        return d
    }
    func createMasterIfNeeded() -> Data? {
        if let m = existingMaster() { return m }
        // A read that FAILED (locked keychain, interaction not allowed) is not "no key": creating a second master then would fork the devices.
        if case .failed = KeychainManager.shared.readData(forKey: Self.key) { return nil }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &bytes) == errSecSuccess else { return nil }
        let d = Data(bytes)
        guard KeychainManager.shared.setData(d, forKey: Self.key) else { return nil }
        return existingMaster() ?? d
    }
}
