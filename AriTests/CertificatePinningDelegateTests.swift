//
//  CertificatePinningDelegateTests.swift
//  AriTests
//
//  The TLS policy for the cloud providers' API hosts: which hosts are held to
//  strict chain validation, and what the delegate does with a challenge for one
//  (accept a validated chain of two or more certificates, refuse an untrusted or
//  bare one). Certificates are a throwaway CA and a leaf for api.openai.com,
//  generated for these tests; trust is built in-process, nothing touches the
//  network.
//

import XCTest
import Security
@testable import Ari

final class CertificatePinningDelegateTests: XCTestCase {

    private let caDER = Data(base64Encoded: "MIIBcjCCARigAwIBAgIUMVtPtyOaafrMN0CIhTdFLp8EwpYwCgYIKoZIzj0EAwIwFjEUMBIGA1UEAwwLQXJpIFRlc3QgQ0EwIBcNMjYxMDEyMDYwOTIyWhgPMjEyNjA5MTgwNjA5MjJaMBYxFDASBgNVBAMMC0FyaSBUZXN0IENBMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEfEY4Te9Qv7PRoQkiWIs3ZU7k5mCNIkEX6MJERz6MmewoG9ZkT/JJ6hfAK+XdJzf3MXzaHRyCEBQK/RejrlRQKKNCMEAwHQYDVR0OBBYEFOiPfNO06owDlraRPLZv4yIiT2FZMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgEGMAoGCCqGSM49BAMCA0gAMEUCIGtj85HBOzhgqqjJ1BcwWiY2LZJ2qPMKchtvuS/UW1nsAiEAvfIQDU+LseGx4tPmr5B6GWDMeVMSE22ReXW6USVfmhA=")!
    private let leafDER = Data(base64Encoded: "MIIBZzCCAQ6gAwIBAgIUQ0UFTTk4wcLhhGt2jrA8jKNDUeEwCgYIKoZIzj0EAwIwFjEUMBIGA1UEAwwLQXJpIFRlc3QgQ0EwIBcNMjYxMDEyMDYwOTIyWhgPMjEyNjA5MTgwNjA5MjJaMBkxFzAVBgNVBAMMDmFwaS5vcGVuYWkuY29tMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEOYDSsSHE7L9Lu+tmYN1Ng/s5vChgXAyfMO5gUDBQReOKRw8AOogURF6fiOv6mEnLtDriXXx2AbFYpAk0PTWjyaM1MDMwCQYDVR0TBAIwADALBgNVHQ8EBAMCB4AwGQYDVR0RBBIwEIIOYXBpLm9wZW5haS5jb20wCgYIKoZIzj0EAwIDRwAwRAIgWYSIL9U2IOg+MWJPxF4MhSlL0cQp72xqIBKrUUljD3YCIDFt6gpRFtuosx9vWez1LYGSCMn1KktLRByKs0E4T+ki")!

    // MARK: - Which hosts are pinned

    func testProviderHostsAndTheirSubdomainsArePinned() {
        for host in ["api.openai.com", "API.OpenAI.com", "api.anthropic.com", "generativelanguage.googleapis.com",
                     "storage.googleapis.com", "api.x.ai", "bedrock.amazonaws.com",
                     "bedrock-runtime.us-east-1.bedrock.amazonaws.com", "eu.api.openai.com"] {
            XCTAssertTrue(CertificatePinningDelegate.isPinnedHost(host), host)
        }
    }

    func testLookalikeAndUnrelatedHostsAreNotPinned() {
        for host in ["openai.com", "evilapi.openai.com.example.org", "notapi.openai.com", "example.com",
                     "localhost", "192.168.1.5", "apixai", "x.ai"] {
            XCTAssertFalse(CertificatePinningDelegate.isPinnedHost(host), host)
        }
    }

    // MARK: - Challenge handling

    /// A protection space that reports a trust we built, since the real property is read-only.
    private final class TrustSpace: URLProtectionSpace, @unchecked Sendable {
        let trust: SecTrust?
        init(host: String, method: String, trust: SecTrust?) {
            self.trust = trust
            super.init(host: host, port: 443, protocol: "https", realm: nil, authenticationMethod: method)
        }
        override var serverTrust: SecTrust? { trust }
        required init?(coder: NSCoder) { fatalError("not decoded in these tests") }
    }

    private final class Sender: NSObject, URLAuthenticationChallengeSender {
        func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
        func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
        func cancel(_ challenge: URLAuthenticationChallenge) {}
    }

    private func trust(chain: [Data], anchors: [Data]) throws -> SecTrust {
        let certs = try chain.map { try XCTUnwrap(SecCertificateCreateWithData(nil, $0 as CFData)) }
        var trust: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates(certs as CFArray, SecPolicyCreateBasicX509(), &trust), errSecSuccess)
        let secTrust = try XCTUnwrap(trust)
        let anchorCerts = try anchors.map { try XCTUnwrap(SecCertificateCreateWithData(nil, $0 as CFData)) }
        SecTrustSetAnchorCertificates(secTrust, anchorCerts as CFArray)
        SecTrustSetAnchorCertificatesOnly(secTrust, true)
        return secTrust
    }

    private func disposition(host: String, method: String = NSURLAuthenticationMethodServerTrust,
                             trust: SecTrust?) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = TrustSpace(host: host, method: method, trust: trust)
        let challenge = URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil, previousFailureCount: 0,
                                                   failureResponse: nil, error: nil, sender: Sender())
        var result: (URLSession.AuthChallengeDisposition, URLCredential?)?
        CertificatePinningDelegate().urlSession(URLSession.shared, didReceive: challenge) { result = ($0, $1) }
        return result ?? (.cancelAuthenticationChallenge, nil)
    }

    func testAChallengeThatIsNotAboutServerTrustGetsDefaultHandling() throws {
        let t = try trust(chain: [leafDER, caDER], anchors: [caDER])
        let result = disposition(host: "api.openai.com", method: NSURLAuthenticationMethodHTTPBasic, trust: t)
        XCTAssertEqual(result.0, .performDefaultHandling)
    }

    func testAChallengeWithNoTrustObjectGetsDefaultHandling() {
        XCTAssertEqual(disposition(host: "api.openai.com", trust: nil).0, .performDefaultHandling)
    }

    func testANonPinnedHostGetsDefaultHandlingEvenWithAnUntrustedChain() throws {
        let untrusted = try trust(chain: [leafDER], anchors: [])
        XCTAssertEqual(disposition(host: "ollama.local", trust: untrusted).0, .performDefaultHandling)
    }

    func testAPinnedHostWithAValidatedChainIsAcceptedWithThatTrust() throws {
        let t = try trust(chain: [leafDER, caDER], anchors: [caDER])
        let result = disposition(host: "api.openai.com", trust: t)
        XCTAssertEqual(result.0, .useCredential)
        XCTAssertNotNil(result.1, "the validated trust is handed back as the credential")
    }

    func testAPinnedHostWhoseChainDoesNotValidateIsRefused() throws {
        let t = try trust(chain: [leafDER, caDER], anchors: [])   // no anchor: the CA is not trusted
        XCTAssertEqual(disposition(host: "api.openai.com", trust: t).0, .cancelAuthenticationChallenge)
    }

    func testAPinnedHostPresentingABareSelfTrustedCertificateIsRefused() throws {
        let t = try trust(chain: [caDER], anchors: [caDER])       // validates, but chain length is 1
        XCTAssertEqual(disposition(host: "api.openai.com", trust: t).0, .cancelAuthenticationChallenge)
    }
}
