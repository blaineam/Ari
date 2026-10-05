//
//  AriLicenseTests.swift
//  AriTests
//
//  Ari-Direct (Developer ID) licensing: the shipped Ed25519 public key must be
//  a usable key, and a license must verify only when signed by the matching
//  private key, untampered and unexpired. Licenses here are minted with a
//  throwaway test keypair — the real signing key never leaves the owner's
//  machine.
//

import XCTest
import CryptoKit
import Tessera
@testable import Ari

final class AriLicenseTests: XCTestCase {

    private let testKey = Curve25519.Signing.PrivateKey()

    private func b64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func mint(exp: TimeInterval = 0, lid: String = UUID().uuidString,
                      signer: Curve25519.Signing.PrivateKey? = nil) throws -> String {
        let payload = try JSONSerialization.data(withJSONObject: [
            "lid": lid, "iat": 1_760_000_000, "exp": exp, "tier": "personal", "feat": 1, "v": 1,
        ])
        let signature = try (signer ?? testKey).signature(for: payload)
        return "TESS-\(b64url(payload)).\(b64url(signature))"
    }

    private var validator: LicenseValidator {
        get throws { try LicenseValidator(publicKeyBase64: testKey.publicKey.rawRepresentation.base64EncodedString()) }
    }

    func testShippedPublicKeyIsAValidEd25519Key() throws {
        let raw = try XCTUnwrap(Data(base64Encoded: AriLicense.publicKey))
        XCTAssertEqual(raw.count, 32)
        XCTAssertNoThrow(try Curve25519.Signing.PublicKey(rawRepresentation: raw))
        XCTAssertNoThrow(try LicenseValidator(publicKeyBase64: AriLicense.publicKey))
    }

    func testConfigurationPointsAtHTTPSEndpoints() {
        for url in [AriLicense.revocationURL, AriLicense.purchaseURL] {
            XCTAssertEqual(url.scheme, "https", "\(url) must be HTTPS — the revocation list gates every license")
        }
        XCTAssertGreaterThanOrEqual(AriLicense.trialDays, 0)
    }

    func testValidPerpetualLicenseVerifies() throws {
        let license = try validator.verifyAndCheckExpiry(rawKey: try mint())
        XCTAssertTrue(license.isPerpetual)
        XCTAssertEqual(license.tier, "personal")
        XCTAssertTrue(license.hasFeature(1))
        XCTAssertFalse(license.hasFeature(2))
    }

    func testSurroundingWhitespaceIsTolerated() throws {
        XCTAssertNoThrow(try validator.verify(rawKey: "  \(try mint())\n"))
    }

    func testTamperedPayloadFailsSignature() throws {
        let good = try mint()
        let parts = good.dropFirst("TESS-".count).split(separator: ".")
        let forged = try JSONSerialization.data(withJSONObject: [
            "lid": "x", "iat": 1_760_000_000, "exp": 0, "tier": "team", "feat": 0xFFFF, "v": 1])
        let tampered = "TESS-\(b64url(forged)).\(parts[1])"
        XCTAssertThrowsError(try validator.verify(rawKey: tampered)) { error in
            guard case TesseraError.signatureVerificationFailed = error else { return XCTFail("\(error)") }
        }
    }

    func testLicenseSignedByAnotherKeyIsRejected() throws {
        let foreign = try mint(signer: Curve25519.Signing.PrivateKey())
        XCTAssertThrowsError(try validator.verify(rawKey: foreign))
        // And nothing minted with a test key is accepted by the shipped key.
        let shipped = try LicenseValidator(publicKeyBase64: AriLicense.publicKey)
        XCTAssertThrowsError(try shipped.verify(rawKey: try mint()))
    }

    func testExpiredLicenseIsRejectedButFutureExpiryIsAccepted() throws {
        let expired = try mint(exp: Date().addingTimeInterval(-60).timeIntervalSince1970)
        XCTAssertNoThrow(try validator.verify(rawKey: expired), "signature alone is still valid")
        XCTAssertThrowsError(try validator.verifyAndCheckExpiry(rawKey: expired)) { error in
            guard case TesseraError.licenseExpired = error else { return XCTFail("\(error)") }
        }
        let future = try mint(exp: Date().addingTimeInterval(86_400).timeIntervalSince1970)
        XCTAssertNoThrow(try validator.verifyAndCheckExpiry(rawKey: future))
    }

    func testMalformedKeysAreRejectedAsFormatErrors() throws {
        for bad in ["", "TESS-", "TESS-abc", "LICENSE-abc.def", "TESS-!!!.???", String(repeating: "A", count: 3000)] {
            XCTAssertThrowsError(try validator.verify(rawKey: bad), bad.prefix(20).description)
        }
    }
}
