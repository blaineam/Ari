//
//  AWSSigV4SignerTests.swift
//  AriTests
//
//  Bedrock IAM auth. The signer is checked against an independent SigV4
//  implementation written here with CryptoKit, and that reference is itself
//  anchored to AWS's published signing-key derivation example — so a wrong
//  canonical request, scope, header set or HMAC chain in the app fails.
//

import XCTest
import CryptoKit
@testable import Ari

final class AWSSigV4SignerTests: XCTestCase {

    private let secret = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
    private let accessKey = "AKIDEXAMPLE"
    /// 2015-08-30T12:36:00Z, the AWS SigV4 test-suite timestamp.
    private let date = Date(timeIntervalSince1970: 1_440_938_160)

    // MARK: Reference implementation

    private func hmac(_ key: Data, _ msg: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(msg.utf8), using: SymmetricKey(data: key)))
    }
    private func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
    private func sha256Hex(_ d: Data) -> String { hex(Data(SHA256.hash(data: d))) }

    private func signingKey(secret: String, date: String, region: String, service: String) -> Data {
        let kDate = hmac(Data("AWS4\(secret)".utf8), date)
        let kRegion = hmac(kDate, region)
        let kService = hmac(kRegion, service)
        return hmac(kService, "aws4_request")
    }

    /// AWS documentation: "Examples of how to derive a signing key for Signature Version 4".
    func testReferenceSigningKeyMatchesAWSPublishedExample() {
        let key = signingKey(secret: secret, date: "20120215", region: "us-east-1", service: "iam")
        XCTAssertEqual(hex(key), "f4780e2d9f65fa895f9c67b32ce1baf0b0d8a43505a000a1a9e090d414db404d")
    }

    private func expectedAuthorization(method: String, url: URL, contentType: String, body: Data,
                                       region: String, sessionToken: String?) -> String {
        let amzDate = "20150830T123600Z"
        let payloadHash = sha256Hex(body)
        var headers: [(String, String)] = [("content-type", contentType), ("host", url.host!),
                                           ("x-amz-content-sha256", payloadHash), ("x-amz-date", amzDate)]
        if let sessionToken { headers.append(("x-amz-security-token", sessionToken)) }
        headers.sort { $0.0 < $1.0 }
        let signed = headers.map(\.0).joined(separator: ";")
        let canonical = [method, url.path, url.query ?? "",
                         headers.map { "\($0.0):\($0.1)\n" }.joined(), signed, payloadHash].joined(separator: "\n")
        let scope = "20150830/\(region)/bedrock/aws4_request"
        let sts = ["AWS4-HMAC-SHA256", amzDate, scope, sha256Hex(Data(canonical.utf8))].joined(separator: "\n")
        let sig = hex(hmac(signingKey(secret: secret, date: "20150830", region: region, service: "bedrock"), sts))
        return "AWS4-HMAC-SHA256 Credential=\(accessKey)/\(scope), SignedHeaders=\(signed), Signature=\(sig)"
    }

    // MARK: Signer

    func testSignsBedrockInvokeRequest() throws {
        let url = try XCTUnwrap(URL(string: "https://bedrock-runtime.us-east-1.amazonaws.com/model/anthropic.claude-3-haiku/invoke"))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body = Data(#"{"messages":[{"role":"user","content":"hi"}]}"#.utf8)

        let signer = AWSSigV4Signer(credentials: AWSCredentials(accessKeyID: accessKey, secretAccessKey: secret, sessionToken: nil),
                                    region: .usEast1)
        signer.sign(request: &request, body: body, date: date)

        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Amz-Date"), "20150830T123600Z")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Amz-Content-Sha256"), sha256Hex(body))
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Amz-Security-Token"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"),
                       expectedAuthorization(method: "POST", url: url, contentType: "application/json",
                                             body: body, region: "us-east-1", sessionToken: nil))
    }

    func testTemporaryCredentialsSignTheSessionToken() throws {
        let url = try XCTUnwrap(URL(string: "https://bedrock-runtime.us-gov-west-1.amazonaws.com/model/x/converse"))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        let body = Data("{}".utf8)
        let signer = AWSSigV4Signer(credentials: AWSCredentials(accessKeyID: accessKey, secretAccessKey: secret,
                                                                sessionToken: "FQoGZXIvYXdzEXAMPLETOKEN"),
                                    region: .usGovWest1)
        signer.sign(request: &request, body: body, date: date)

        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Amz-Security-Token"), "FQoGZXIvYXdzEXAMPLETOKEN")
        let auth = try XCTUnwrap(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertTrue(auth.contains("SignedHeaders=content-type;host;x-amz-content-sha256;x-amz-date;x-amz-security-token"))
        XCTAssertTrue(auth.contains("/us-gov-west-1/bedrock/aws4_request"), "GovCloud scope uses the GovCloud region")
        // No explicit Content-Type: the signer signs application/json, which is what Bedrock receives.
        XCTAssertEqual(auth, expectedAuthorization(method: "POST", url: url, contentType: "application/json",
                                                   body: body, region: "us-gov-west-1",
                                                   sessionToken: "FQoGZXIvYXdzEXAMPLETOKEN"))
    }

    func testSignatureChangesWithBodyAndQuery() throws {
        let creds = AWSCredentials(accessKeyID: accessKey, secretAccessKey: secret, sessionToken: nil)
        func sig(_ urlString: String, _ body: String) throws -> String {
            var r = URLRequest(url: try XCTUnwrap(URL(string: urlString)))
            r.httpMethod = "GET"
            AWSSigV4Signer(credentials: creds, region: .usWest2).sign(request: &r, body: Data(body.utf8), date: date)
            return try XCTUnwrap(r.value(forHTTPHeaderField: "Authorization"))
        }
        let base = try sig("https://bedrock.us-west-2.amazonaws.com/foundation-models?byProvider=anthropic", "")
        XCTAssertNotEqual(base, try sig("https://bedrock.us-west-2.amazonaws.com/foundation-models?byProvider=meta", ""))
        XCTAssertNotEqual(base, try sig("https://bedrock.us-west-2.amazonaws.com/foundation-models?byProvider=anthropic", "x"))
        let url = try XCTUnwrap(URL(string: "https://bedrock.us-west-2.amazonaws.com/foundation-models?byProvider=anthropic"))
        XCTAssertEqual(base, expectedAuthorization(method: "GET", url: url, contentType: "application/json",
                                                   body: Data(), region: "us-west-2", sessionToken: nil))
    }

    // MARK: Regions

    func testRegionEndpointsAndGovCloudFlags() {
        XCTAssertEqual(AWSBedrockRegion.usEast1.bedrockHost, "bedrock-runtime.us-east-1.amazonaws.com")
        XCTAssertEqual(AWSBedrockRegion.usGovEast1.bedrockFIPSEndpoint, "https://bedrock-runtime-fips.us-gov-east-1.amazonaws.com")
        XCTAssertEqual(AWSBedrockRegion.euCentral1.bedrockControlEndpoint, "https://bedrock.eu-central-1.amazonaws.com")
        XCTAssertEqual(Set(AWSBedrockRegion.allCases.filter(\.isGovCloud)), [.usGovWest1, .usGovEast1])
        XCTAssertEqual(AWSBedrockRegion.apNortheast1.inferenceProfilePrefix, "apac", "AWS's prefix is apac, never ap")
        XCTAssertEqual(AWSBedrockRegion.usGovWest1.inferenceProfilePrefix, "us-gov", "GovCloud profiles are us-gov.")
        XCTAssertEqual(AWSBedrockRegion.euWest2.inferenceProfilePrefix, "eu")
        XCTAssertEqual(AWSBedrockRegion.usEast1.bedrockMessagesEndpoint, "https://bedrock-mantle.us-east-1.api.aws")
    }

    func testCredentialsComeFromTheKeychainAndRequireBothHalves() {
        let keys = [KeychainManager.bedrockAccessKeyID, KeychainManager.bedrockSecretAccessKey, KeychainManager.bedrockSessionToken]
        let saved = keys.map { KeychainManager.shared.getData(forKey: $0) }
        defer {
            for (k, v) in zip(keys, saved) {
                if let v { KeychainManager.shared.setData(v, forKey: k) } else { KeychainManager.shared.delete(forKey: k) }
            }
        }
        keys.forEach { KeychainManager.shared.delete(forKey: $0) }
        XCTAssertNil(AWSCredentials.fromKeychain())
        KeychainManager.shared.setString("AKIDEXAMPLE", forKey: KeychainManager.bedrockAccessKeyID)
        XCTAssertNil(AWSCredentials.fromKeychain(), "an access key without a secret is not a credential")
        KeychainManager.shared.setString(secret, forKey: KeychainManager.bedrockSecretAccessKey)
        KeychainManager.shared.setString("", forKey: KeychainManager.bedrockSessionToken)
        let creds = AWSCredentials.fromKeychain()
        XCTAssertEqual(creds?.accessKeyID, "AKIDEXAMPLE")
        XCTAssertNil(creds?.sessionToken, "an empty session token is treated as none (unsigned)")
    }
}
