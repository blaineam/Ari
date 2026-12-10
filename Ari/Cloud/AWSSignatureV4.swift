//
//  AWSSignatureV4.swift
//  Ari
//
//  AWS Signature Version 4 request signing for Bedrock API access.
//  Supports both commercial and GovCloud regions.
//

import Foundation
import CommonCrypto

// MARK: - AWS Credentials

struct AWSCredentials {
    let accessKeyID: String
    let secretAccessKey: String
    let sessionToken: String?

    /// Load SigV4 credentials from Keychain
    static func fromKeychain() -> AWSCredentials? {
        guard let accessKey = KeychainManager.shared.getString(forKey: KeychainManager.bedrockAccessKeyID),
              !accessKey.isEmpty,
              let secretKey = KeychainManager.shared.getString(forKey: KeychainManager.bedrockSecretAccessKey),
              !secretKey.isEmpty else {
            return nil
        }

        let sessionToken = KeychainManager.shared.getString(forKey: KeychainManager.bedrockSessionToken)
        return AWSCredentials(
            accessKeyID: accessKey,
            secretAccessKey: secretKey,
            sessionToken: (sessionToken?.isEmpty == false) ? sessionToken : nil
        )
    }
}

// MARK: - Bedrock Auth Mode

/// Bedrock supports two authentication modes:
/// 1. AWS IAM credentials (SigV4 signing) - short or long-term access keys
/// 2. Bearer token (long-term API key) - simpler, no separate AWS credentials needed
enum BedrockAuthMode: String, Codable {
    case iamCredentials = "iam"
    case bearerToken = "bearer"
}

/// Resolves the current Bedrock auth configuration from Keychain/UserDefaults
struct BedrockAuth {
    /// Which auth mode is active
    static var mode: BedrockAuthMode {
        BedrockAuthMode(rawValue: UserDefaults.standard.string(forKey: "BedrockAuthMode") ?? "iam") ?? .iamCredentials
    }

    /// Load the bearer token API key from Keychain
    static var bearerToken: String? {
        let key = KeychainManager.shared.getString(forKey: KeychainManager.bedrockAPIKey)
        return (key?.isEmpty == false) ? key : nil
    }

    /// Whether valid credentials are available (either mode)
    static var hasCredentials: Bool {
        switch mode {
        case .bearerToken:
            return bearerToken != nil
        case .iamCredentials:
            return AWSCredentials.fromKeychain() != nil
        }
    }

    /// Apply auth to a URLRequest. For bearer token, sets Authorization header.
    /// For IAM, caller must use AWSSigV4Signer separately.
    static func applyBearerAuth(to request: inout URLRequest) {
        if mode == .bearerToken, let token = bearerToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
    }
}

// MARK: - AWS Region

enum AWSBedrockRegion: String, CaseIterable, Codable {
    // Commercial regions
    case usEast1 = "us-east-1"
    case usEast2 = "us-east-2"
    case usWest2 = "us-west-2"
    case euWest1 = "eu-west-1"
    case euWest2 = "eu-west-2"
    case euCentral1 = "eu-central-1"
    case apSoutheast1 = "ap-southeast-1"
    case apSoutheast2 = "ap-southeast-2"
    case apNortheast1 = "ap-northeast-1"

    // GovCloud regions
    case usGovWest1 = "us-gov-west-1"
    case usGovEast1 = "us-gov-east-1"

    var displayName: String {
        switch self {
        case .usEast1: return "US East (N. Virginia)"
        case .usEast2: return "US East (Ohio)"
        case .usWest2: return "US West (Oregon)"
        case .euWest1: return "EU (Ireland)"
        case .euWest2: return "EU (London)"
        case .euCentral1: return "EU (Frankfurt)"
        case .apSoutheast1: return "Asia Pacific (Singapore)"
        case .apSoutheast2: return "Asia Pacific (Sydney)"
        case .apNortheast1: return "Asia Pacific (Tokyo)"
        case .usGovWest1: return "GovCloud (US-West)"
        case .usGovEast1: return "GovCloud (US-East)"
        }
    }

    var isGovCloud: Bool {
        switch self {
        case .usGovWest1, .usGovEast1: return true
        default: return false
        }
    }

    /// The geographic inference-profile prefix ("us.anthropic.claude-…").
    /// AWS's prefixes are `us`, `eu`, `apac`, `jp`, `au`, `global` and
    /// `us-gov` — "ap" was never one, and GovCloud profiles are "us-gov.",
    /// not "us.", so those two regions used to produce ids Bedrock rejects.
    var inferenceProfilePrefix: String {
        switch self {
        case .usEast1, .usEast2, .usWest2: return "us"
        case .euWest1, .euWest2, .euCentral1: return "eu"
        case .apSoutheast1, .apSoutheast2, .apNortheast1: return "apac"
        case .usGovWest1, .usGovEast1: return "us-gov"
        }
    }

    /// The Bedrock runtime endpoint for this region
    var bedrockEndpoint: String {
        if isGovCloud {
            return "https://bedrock-runtime.\(rawValue).amazonaws.com"
        }
        return "https://bedrock-runtime.\(rawValue).amazonaws.com"
    }

    /// FIPS endpoint for GovCloud compliance
    var bedrockFIPSEndpoint: String {
        return "https://bedrock-runtime-fips.\(rawValue).amazonaws.com"
    }

    /// The host component for this region's endpoint
    var bedrockHost: String {
        return "bedrock-runtime.\(rawValue).amazonaws.com"
    }

    /// The Bedrock control-plane endpoint (for ListFoundationModels etc.)
    var bedrockControlEndpoint: String {
        return "https://bedrock.\(rawValue).amazonaws.com"
    }

    /// Bedrock's Messages-API endpoint ("Claude in Amazon Bedrock"): the same
    /// request shape as api.anthropic.com, SSE streaming, SigV4 service name
    /// "bedrock-mantle". Commercial regions only — AWS offers no GovCloud or
    /// FIPS host for it.
    var bedrockMessagesEndpoint: String {
        return "https://bedrock-mantle.\(rawValue).api.aws"
    }
}

// MARK: - Available Bedrock Models

struct BedrockModelInfo: Codable, Hashable {
    let modelID: String
    let displayName: String
    let provider: String

    /// What Bedrock last said this account can run in the selected region
    /// (`BedrockModelCatalog`), or — before the first successful fetch — the
    /// fallback below.
    static var availableModels: [BedrockModelInfo] { BedrockModelCatalog.current }

    /// Deliberately short: Bedrock's own answer (ListFoundationModels plus
    /// ListInferenceProfiles) replaces it on the first successful fetch, so
    /// this only has to be right enough to pick something before credentials
    /// are validated. Ids from platform.claude.com's two Bedrock pages,
    /// 2026-10-22: the bare ids are served by the Messages endpoint, the
    /// versioned ones by InvokeModel.
    static let fallbackModels: [BedrockModelInfo] = [
        BedrockModelInfo(modelID: "anthropic.claude-opus-5-5", displayName: "Claude Opus 5.5", provider: "Anthropic"),
        BedrockModelInfo(modelID: "anthropic.claude-sonnet-5-5", displayName: "Claude Sonnet 5.5", provider: "Anthropic"),
        BedrockModelInfo(modelID: "anthropic.claude-haiku-5-5", displayName: "Claude Haiku 5.5", provider: "Anthropic"),
        BedrockModelInfo(modelID: "anthropic.claude-opus-4-8", displayName: "Claude Opus 4.8", provider: "Anthropic"),
        BedrockModelInfo(modelID: "anthropic.claude-sonnet-5", displayName: "Claude Sonnet 5", provider: "Anthropic"),
        BedrockModelInfo(modelID: "anthropic.claude-haiku-4-5", displayName: "Claude Haiku 4.5", provider: "Anthropic"),
        BedrockModelInfo(modelID: "anthropic.claude-opus-4-6-v1", displayName: "Claude Opus 4.6", provider: "Anthropic"),
        BedrockModelInfo(modelID: "anthropic.claude-sonnet-4-6", displayName: "Claude Sonnet 4.6", provider: "Anthropic"),
    ]

    static func displayName(for modelID: String) -> String {
        let catalog = BedrockModelCatalog.current + fallbackModels
        if let hit = catalog.first(where: { $0.modelID == modelID }) { return hit.displayName }
        // A profile id ("us.anthropic.claude-…") names the same model as its bare id.
        let bare = CloudModelClient.bedrockVendorModelId(modelID)
        if let hit = catalog.first(where: { CloudModelClient.bedrockVendorModelId($0.modelID) == bare }) {
            return hit.displayName
        }
        return modelID
    }
}

/// The Bedrock model list as Bedrock last reported it, kept in UserDefaults
/// so the chat picker, Shortcuts, the watch catalog and remote dispatch all
/// read one list instead of each guessing. Keyed by region: an account's
/// models differ between regions, and the cross-region profile ids carry
/// the region's prefix.
enum BedrockModelCatalog {
    static let modelsKey = "BedrockModelCatalog"
    static let regionKey = "BedrockModelCatalogRegion"
    /// Tests point this at their own suite.
    nonisolated(unsafe) static var defaults: UserDefaults = .standard

    static var selectedRegion: AWSBedrockRegion {
        AWSBedrockRegion(rawValue: defaults.string(forKey: "SelectedBedrockRegion") ?? "") ?? .usEast1
    }

    /// The cached list for the selected region, or the fallback.
    static var current: [BedrockModelInfo] {
        cached(for: selectedRegion) ?? BedrockModelInfo.fallbackModels
    }

    static func cached(for region: AWSBedrockRegion) -> [BedrockModelInfo]? {
        guard defaults.string(forKey: regionKey) == region.rawValue,
              let data = defaults.data(forKey: modelsKey),
              let models = try? JSONDecoder().decode([BedrockModelInfo].self, from: data),
              !models.isEmpty else { return nil }
        return models
    }

    static func store(_ models: [BedrockModelInfo], region: AWSBedrockRegion) {
        guard !models.isEmpty, let data = try? JSONEncoder().encode(models) else { return }
        defaults.set(data, forKey: modelsKey)
        defaults.set(region.rawValue, forKey: regionKey)
    }

    static func clear() {
        defaults.removeObject(forKey: modelsKey)
        defaults.removeObject(forKey: regionKey)
    }

    /// Asks Bedrock again with whatever Settings holds. Safe to call often:
    /// nothing happens without credentials, and a failed call keeps the last
    /// good list rather than emptying the picker.
    @discardableResult
    static func refresh() async -> [BedrockModelInfo] {
        guard BedrockAuth.hasCredentials else { return [] }
        let region = selectedRegion
        let client = CloudModelClient()
        switch BedrockAuth.mode {
        case .iamCredentials:
            guard let credentials = AWSCredentials.fromKeychain() else { return [] }
            return await client.fetchBedrockModels(credentials: credentials, region: region)
        case .bearerToken:
            guard let token = BedrockAuth.bearerToken else { return [] }
            return await client.fetchBedrockModels(bearerToken: token, region: region)
        }
    }
}

// MARK: - AWS Signature V4 Signer

struct AWSSigV4Signer {
    let credentials: AWSCredentials
    let region: AWSBedrockRegion
    var service: String = "bedrock"

    /// Sign a URLRequest with AWS Signature V4
    func sign(request: inout URLRequest, body: Data, date: Date = Date()) {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        dateFormatter.timeZone = TimeZone(identifier: "UTC")
        let amzDate = dateFormatter.string(from: date)

        let shortDateFormatter = DateFormatter()
        shortDateFormatter.dateFormat = "yyyyMMdd"
        shortDateFormatter.timeZone = TimeZone(identifier: "UTC")
        let dateStamp = shortDateFormatter.string(from: date)

        let host = request.url?.host ?? region.bedrockHost

        // Set required headers
        request.setValue(amzDate, forHTTPHeaderField: "X-Amz-Date")
        request.setValue(host, forHTTPHeaderField: "Host")

        if let token = credentials.sessionToken {
            request.setValue(token, forHTTPHeaderField: "X-Amz-Security-Token")
        }

        // Content hash
        let payloadHash = sha256Hex(body)
        request.setValue(payloadHash, forHTTPHeaderField: "X-Amz-Content-Sha256")

        // Build canonical request
        let method = request.httpMethod ?? "POST"
        // Round 18: the canonical path and query follow the SigV4 rules (see `canonicalURI` / `canonicalQueryString`); the raw `url.query` was signed
        // unsorted, so a request with more than one parameter out of alphabetical order, and a model id containing ':' (an inference-profile ARN), failed
        // with SignatureDoesNotMatch.
        let components = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        let canonicalURI = Self.canonicalURI(percentEncodedPath: components?.percentEncodedPath ?? "/")
        let canonicalQueryString = Self.canonicalQueryString(percentEncodedQuery: components?.percentEncodedQuery)

        // Signed headers
        var signedHeaderNames = ["content-type", "host", "x-amz-content-sha256", "x-amz-date"]
        if credentials.sessionToken != nil {
            signedHeaderNames.append("x-amz-security-token")
        }
        signedHeaderNames.sort()
        let signedHeadersString = signedHeaderNames.joined(separator: ";")

        // Canonical headers
        var canonicalHeaders = ""
        for header in signedHeaderNames {
            let value: String
            switch header {
            case "host": value = host
            case "content-type": value = request.value(forHTTPHeaderField: "Content-Type") ?? "application/json"
            case "x-amz-date": value = amzDate
            case "x-amz-content-sha256": value = payloadHash
            case "x-amz-security-token": value = credentials.sessionToken ?? ""
            default: value = request.value(forHTTPHeaderField: header) ?? ""
            }
            canonicalHeaders += "\(header):\(value)\n"
        }

        let canonicalRequest = [
            method,
            canonicalURI,
            canonicalQueryString,
            canonicalHeaders,
            signedHeadersString,
            payloadHash
        ].joined(separator: "\n")

        // Build string to sign
        let credentialScope = "\(dateStamp)/\(region.rawValue)/\(service)/aws4_request"
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            credentialScope,
            sha256Hex(canonicalRequest.data(using: .utf8)!)
        ].joined(separator: "\n")

        // Calculate signature
        let signingKey = getSignatureKey(
            key: credentials.secretAccessKey,
            dateStamp: dateStamp,
            regionName: region.rawValue,
            serviceName: service
        )

        let signature = hmacSHA256Hex(key: signingKey, data: stringToSign.data(using: .utf8)!)

        // Build authorization header
        let authorization = "AWS4-HMAC-SHA256 Credential=\(credentials.accessKeyID)/\(credentialScope), SignedHeaders=\(signedHeadersString), Signature=\(signature)"
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
    }

    // MARK: - Canonical request pieces

    /// URI-encodes with SigV4's unreserved set (A-Z a-z 0-9 - _ . ~); everything else, including `/`, `:` and `%`, becomes `%XX`.
    static func sigV4Encode(_ text: String) -> String {
        var out = ""
        for byte in text.utf8 {
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x5F, 0x2E, 0x7E: out.append(Character(UnicodeScalar(byte)))
            default: out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    /// The canonical URI for a service other than S3: the path as sent (still percent-encoded), each segment URI-encoded once more, `/` kept.
    static func canonicalURI(percentEncodedPath: String) -> String {
        guard !percentEncodedPath.isEmpty else { return "/" }
        return percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false).map { sigV4Encode(String($0)) }.joined(separator: "/")
    }

    /// The canonical query string: every `name=value` pair decoded (a `+` is a space, as AWS reads it), URI-encoded, sorted by encoded name then value,
    /// joined with `&`. A name with no `=` has an empty value.
    static func canonicalQueryString(percentEncodedQuery: String?) -> String {
        guard let query = percentEncodedQuery, !query.isEmpty else { return "" }
        func decode(_ s: Substring) -> String {
            let spaced = s.replacingOccurrences(of: "+", with: " ")
            return spaced.removingPercentEncoding ?? spaced
        }
        var pairs: [(String, String)] = []
        for part in query.split(separator: "&", omittingEmptySubsequences: true) {
            let kv = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            pairs.append((sigV4Encode(decode(kv[0])), sigV4Encode(kv.count > 1 ? decode(kv[1]) : "")))
        }
        pairs.sort { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }
        return pairs.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
    }

    // MARK: - Crypto Helpers

    private func sha256Hex(_ data: Data) -> String {
        var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { buffer in
            _ = CC_SHA256(buffer.baseAddress, CC_LONG(data.count), &hash)
        }
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    private func hmacSHA256(key: Data, data: Data) -> Data {
        var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        key.withUnsafeBytes { keyBuffer in
            data.withUnsafeBytes { dataBuffer in
                CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA256),
                       keyBuffer.baseAddress, key.count,
                       dataBuffer.baseAddress, data.count,
                       &hash)
            }
        }
        return Data(hash)
    }

    private func hmacSHA256Hex(key: Data, data: Data) -> String {
        let hash = hmacSHA256(key: key, data: data)
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    private func getSignatureKey(key: String, dateStamp: String, regionName: String, serviceName: String) -> Data {
        let kDate = hmacSHA256(key: "AWS4\(key)".data(using: .utf8)!, data: dateStamp.data(using: .utf8)!)
        let kRegion = hmacSHA256(key: kDate, data: regionName.data(using: .utf8)!)
        let kService = hmacSHA256(key: kRegion, data: serviceName.data(using: .utf8)!)
        let kSigning = hmacSHA256(key: kService, data: "aws4_request".data(using: .utf8)!)
        return kSigning
    }
}
