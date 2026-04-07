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

    /// The inference profile prefix for cross-region inference (e.g. "us", "eu", "ap")
    var inferenceProfilePrefix: String {
        switch self {
        case .usEast1, .usEast2, .usWest2: return "us"
        case .euWest1, .euWest2, .euCentral1: return "eu"
        case .apSoutheast1, .apSoutheast2, .apNortheast1: return "ap"
        case .usGovWest1, .usGovEast1: return "us"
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
}

// MARK: - Available Bedrock Models

struct BedrockModelInfo {
    let modelID: String
    let displayName: String
    let provider: String

    static let availableModels: [BedrockModelInfo] = [
        // Anthropic Claude
        BedrockModelInfo(modelID: "anthropic.claude-opus-4-6-v1:0", displayName: "Claude Opus 4.6", provider: "Anthropic"),
        BedrockModelInfo(modelID: "anthropic.claude-sonnet-4-6-v1:0", displayName: "Claude Sonnet 4.6", provider: "Anthropic"),
        BedrockModelInfo(modelID: "anthropic.claude-sonnet-4-20250514-v1:0", displayName: "Claude Sonnet 4", provider: "Anthropic"),
        BedrockModelInfo(modelID: "anthropic.claude-3-5-sonnet-20241022-v2:0", displayName: "Claude 3.5 Sonnet v2", provider: "Anthropic"),
        BedrockModelInfo(modelID: "anthropic.claude-3-5-haiku-20241022-v1:0", displayName: "Claude 3.5 Haiku", provider: "Anthropic"),
        BedrockModelInfo(modelID: "anthropic.claude-3-opus-20240229-v1:0", displayName: "Claude 3 Opus", provider: "Anthropic"),
        BedrockModelInfo(modelID: "anthropic.claude-3-sonnet-20240229-v1:0", displayName: "Claude 3 Sonnet", provider: "Anthropic"),
        BedrockModelInfo(modelID: "anthropic.claude-3-haiku-20240307-v1:0", displayName: "Claude 3 Haiku", provider: "Anthropic"),

        // Meta Llama
        BedrockModelInfo(modelID: "meta.llama3-1-405b-instruct-v1:0", displayName: "Llama 3.1 405B", provider: "Meta"),
        BedrockModelInfo(modelID: "meta.llama3-1-70b-instruct-v1:0", displayName: "Llama 3.1 70B", provider: "Meta"),
        BedrockModelInfo(modelID: "meta.llama3-1-8b-instruct-v1:0", displayName: "Llama 3.1 8B", provider: "Meta"),

        // Amazon Titan
        BedrockModelInfo(modelID: "amazon.titan-text-premier-v1:0", displayName: "Titan Text Premier", provider: "Amazon"),
        BedrockModelInfo(modelID: "amazon.titan-text-express-v1", displayName: "Titan Text Express", provider: "Amazon"),

        // Mistral
        BedrockModelInfo(modelID: "mistral.mistral-large-2407-v1:0", displayName: "Mistral Large", provider: "Mistral"),
        BedrockModelInfo(modelID: "mistral.mixtral-8x7b-instruct-v0:1", displayName: "Mixtral 8x7B", provider: "Mistral"),
    ]

    static func displayName(for modelID: String) -> String {
        availableModels.first(where: { $0.modelID == modelID })?.displayName ?? modelID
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
        let canonicalURI = request.url?.path ?? "/"
        let canonicalQueryString = request.url?.query ?? ""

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
