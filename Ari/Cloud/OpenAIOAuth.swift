//
//  OpenAIOAuth.swift
//  Ari
//
//  OpenAI OAuth 2.0 subscription-based authentication.
//  Allows users to sign in with their OpenAI account and use their
//  existing ChatGPT Plus/Pro subscription for API access.
//
//  OAuth flow uses PKCE (Proof Key for Code Exchange) for security.
//

import Foundation
import AuthenticationServices
import CommonCrypto
import SwiftUI

// MARK: - OpenAI OAuth Configuration

struct OpenAIOAuthConfig {
    /// OpenAI OAuth authorization endpoint
    static let authorizationURL = "https://auth.openai.com/authorize"

    /// OpenAI token exchange endpoint
    static let tokenURL = "https://auth.openai.com/oauth/token"

    /// Callback scheme registered for the app
    static let callbackScheme = "ari-app"

    /// Callback URL
    static let redirectURI = "ari-app://oauth/callback"

    /// OpenAI scopes needed for chat completions
    static let scopes = "openai.chat.completions openai.models.read"

    /// Client ID for Ari (registered with OpenAI developer platform)
    /// Users need to register their own app at https://platform.openai.com/settings/apps
    static var clientID: String {
        UserDefaults.standard.string(forKey: "OpenAI_OAuth_ClientID") ?? ""
    }
}

// MARK: - OAuth Token Response

struct OAuthTokenResponse: Codable {
    let accessToken: String
    let tokenType: String
    let expiresIn: Int?
    let refreshToken: String?
    let scope: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
        case refreshToken = "refresh_token"
        case scope
    }
}

// MARK: - OpenAI OAuth Manager

@MainActor
class OpenAIOAuthManager: NSObject, ObservableObject {
    static let shared = OpenAIOAuthManager()

    @Published var isAuthenticated = false
    @Published var isAuthenticating = false
    @Published var error: String?
    @Published var userName: String?

    private var codeVerifier: String = ""
    private var authSession: ASWebAuthenticationSession?

    private override init() {
        super.init()
        // Check if we have a stored token
        isAuthenticated = KeychainManager.shared.getString(forKey: KeychainManager.openAIOAuthToken) != nil
    }

    /// Start the OAuth login flow
    func startOAuthFlow(presentationAnchor: ASPresentationAnchor? = nil) {
        guard !OpenAIOAuthConfig.clientID.isEmpty else {
            error = "OpenAI OAuth Client ID not configured. Set it in API Settings."
            return
        }

        isAuthenticating = true
        error = nil

        // Generate PKCE code verifier and challenge
        codeVerifier = generateCodeVerifier()
        guard let codeChallenge = generateCodeChallenge(from: codeVerifier) else {
            error = "Failed to generate PKCE challenge"
            isAuthenticating = false
            return
        }

        // Build authorization URL
        var components = URLComponents(string: OpenAIOAuthConfig.authorizationURL)!
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: OpenAIOAuthConfig.clientID),
            URLQueryItem(name: "redirect_uri", value: OpenAIOAuthConfig.redirectURI),
            URLQueryItem(name: "scope", value: OpenAIOAuthConfig.scopes),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: UUID().uuidString)
        ]

        guard let authURL = components.url else {
            error = "Failed to build authorization URL"
            isAuthenticating = false
            return
        }

        // Start ASWebAuthenticationSession
        let session = ASWebAuthenticationSession(
            url: authURL,
            callbackURLScheme: OpenAIOAuthConfig.callbackScheme
        ) { [weak self] callbackURL, authError in
            Task { @MainActor in
                guard let self = self else { return }

                if let authError = authError {
                    if (authError as NSError).code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                        self.error = nil // User cancelled
                    } else {
                        self.error = authError.localizedDescription
                    }
                    self.isAuthenticating = false
                    return
                }

                guard let callbackURL = callbackURL,
                      let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false),
                      let code = components.queryItems?.first(where: { $0.name == "code" })?.value else {
                    self.error = "Invalid callback URL"
                    self.isAuthenticating = false
                    return
                }

                await self.exchangeCodeForToken(code: code)
            }
        }

        #if os(macOS)
        session.presentationContextProvider = self
        #endif

        session.prefersEphemeralWebBrowserSession = false
        session.start()
        authSession = session
    }

    /// Exchange authorization code for access token
    private func exchangeCodeForToken(code: String) async {
        guard let url = URL(string: OpenAIOAuthConfig.tokenURL) else {
            error = "Invalid token URL"
            isAuthenticating = false
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        let bodyParams = [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": OpenAIOAuthConfig.redirectURI,
            "client_id": OpenAIOAuthConfig.clientID,
            "code_verifier": codeVerifier
        ]
        request.httpBody = bodyParams
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? $0.value)" }
            .joined(separator: "&")
            .data(using: .utf8)

        do {
            let (data, response) = try await URLSession.shared.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
                if let errorJSON = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let errorDesc = errorJSON["error_description"] as? String {
                    error = "OAuth error: \(errorDesc)"
                } else {
                    error = "Token exchange failed (HTTP \(statusCode))"
                }
                isAuthenticating = false
                return
            }

            let tokenResponse = try JSONDecoder().decode(OAuthTokenResponse.self, from: data)

            // Store tokens in Keychain
            KeychainManager.shared.setString(tokenResponse.accessToken, forKey: KeychainManager.openAIOAuthToken)
            if let refreshToken = tokenResponse.refreshToken {
                KeychainManager.shared.setString(refreshToken, forKey: KeychainManager.openAIOAuthRefreshToken)
            }

            // Store expiry
            if let expiresIn = tokenResponse.expiresIn {
                let expiryDate = Date().addingTimeInterval(TimeInterval(expiresIn))
                UserDefaults.standard.set(expiryDate.timeIntervalSince1970, forKey: "OpenAI_OAuth_Expiry")
            }

            isAuthenticated = true
            isAuthenticating = false
            error = nil

            print("[OpenAIOAuth] Successfully authenticated via OAuth")

        } catch {
            self.error = "Token exchange failed: \(error.localizedDescription)"
            isAuthenticating = false
        }
    }

    /// Refresh the access token using the refresh token
    func refreshAccessToken() async -> Bool {
        guard let refreshToken = KeychainManager.shared.getString(forKey: KeychainManager.openAIOAuthRefreshToken),
              !refreshToken.isEmpty else {
            return false
        }

        guard let url = URL(string: OpenAIOAuthConfig.tokenURL) else { return false }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        let bodyParams = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": OpenAIOAuthConfig.clientID
        ]
        request.httpBody = bodyParams
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? $0.value)" }
            .joined(separator: "&")
            .data(using: .utf8)

        do {
            let (data, response) = try await URLSession.shared.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                return false
            }

            let tokenResponse = try JSONDecoder().decode(OAuthTokenResponse.self, from: data)

            KeychainManager.shared.setString(tokenResponse.accessToken, forKey: KeychainManager.openAIOAuthToken)
            if let newRefreshToken = tokenResponse.refreshToken {
                KeychainManager.shared.setString(newRefreshToken, forKey: KeychainManager.openAIOAuthRefreshToken)
            }

            if let expiresIn = tokenResponse.expiresIn {
                let expiryDate = Date().addingTimeInterval(TimeInterval(expiresIn))
                UserDefaults.standard.set(expiryDate.timeIntervalSince1970, forKey: "OpenAI_OAuth_Expiry")
            }

            await MainActor.run { isAuthenticated = true }
            return true
        } catch {
            return false
        }
    }

    /// Get a valid access token (refreshing if needed)
    func getValidToken() async -> String? {
        guard let token = KeychainManager.shared.getString(forKey: KeychainManager.openAIOAuthToken) else {
            return nil
        }

        // Check if token is expired
        let expiry = UserDefaults.standard.double(forKey: "OpenAI_OAuth_Expiry")
        if expiry > 0 && Date().timeIntervalSince1970 > expiry - 300 { // 5 min buffer
            let refreshed = await refreshAccessToken()
            if refreshed {
                return KeychainManager.shared.getString(forKey: KeychainManager.openAIOAuthToken)
            }
            return nil
        }

        return token
    }

    /// Sign out and clear stored tokens
    func signOut() {
        KeychainManager.shared.delete(forKey: KeychainManager.openAIOAuthToken)
        KeychainManager.shared.delete(forKey: KeychainManager.openAIOAuthRefreshToken)
        UserDefaults.standard.removeObject(forKey: "OpenAI_OAuth_Expiry")
        isAuthenticated = false
        userName = nil
    }

    /// Whether the user is using OAuth (vs API key) for OpenAI
    var isUsingOAuth: Bool {
        return UserDefaults.standard.bool(forKey: "OpenAI_UseOAuth")
    }

    // MARK: - PKCE Helpers

    private func generateCodeVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func generateCodeChallenge(from verifier: String) -> String? {
        guard let data = verifier.data(using: .utf8) else { return nil }
        var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { buffer in
            _ = CC_SHA256(buffer.baseAddress, CC_LONG(data.count), &hash)
        }
        return Data(hash).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - macOS Presentation Context

#if os(macOS)
extension OpenAIOAuthManager: ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        return NSApplication.shared.keyWindow ?? ASPresentationAnchor()
    }
}
#endif
