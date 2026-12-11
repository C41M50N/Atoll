/*
 * Atoll (DynamicIsland)
 * Copyright (C) 2024-2026 Atoll Contributors
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program. If not, see <https://www.gnu.org/licenses/>.
 */

import CryptoKit
import Foundation
import os
import Security

/// Narrow view of the OAuth service for consumers that only need a bearer
/// token, so the API client stays unaware of PKCE.
@MainActor
protocol SpotifyTokenProviding: AnyObject {
    var currentSessionGeneration: UInt64 { get }
    func validAccessToken(forceRefresh: Bool) async -> String?
}

/// OAuth 2.0 PKCE against Spotify's accounts service: authorization, token
/// exchange and refresh. Owns nothing user-facing.
@MainActor
final class SpotifyOAuthService: SpotifyTokenProviding {
    static let redirectURI = "atoll-spotify://oauth-callback"
    static let scopes = "user-library-read user-library-modify user-read-playback-state user-modify-playback-state"
    static let requiredPlaybackScopes: Set<String> = [
        "user-read-playback-state",
        "user-modify-playback-state"
    ]

    private static let callbackScheme = "atoll-spotify"
    private static let authorizeURL = URL(string: "https://accounts.spotify.com/authorize")!
    private static let tokenURL = URL(string: "https://accounts.spotify.com/api/token")!
    private static let logger = os.Logger(subsystem: "com.Ebullioscopic.Atoll", category: "SpotifyRepeat")

    static func hasPlaybackScopes(in scopeString: String) -> Bool {
        let granted = Set(scopeString.split(whereSeparator: \.isWhitespace).map(String.init))
        return requiredPlaybackScopes.isSubset(of: granted)
    }

    /// Treat a token as expired this many seconds early, so a request sent just
    /// under the wire cannot arrive at Spotify after the real expiry.
    private static let expiryLeeway: TimeInterval = 60

    /// Fires whenever the stored token pair changes, including refreshes that
    /// originate from a background API call rather than from the manager.
    var onTokenStateChange: (() -> Void)?

    /// Incremented whenever the stored authorization is cleared or replaced so
    /// an in-flight token refresh or authorization cannot resurrect a
    /// disconnected session or overwrite a newer account's credentials.
    private(set) var sessionGeneration: UInt64 = 0
    /// Session generation that owns the currently stored Keychain token pair.
    /// While a replacement authorization-code exchange is in flight,
    /// `sessionGeneration` advances ahead of `activeTokenSessionGeneration`,
    /// preventing refreshes of the outgoing account's refresh token from
    /// joining the replacement generation.
    private var activeTokenSessionGeneration: UInt64 = 0

    var currentSessionGeneration: UInt64 { sessionGeneration }

    private let tokenStore: SpotifyTokenStoring
    private let httpClient: SpotifyHTTPClient
    private let authSession: SpotifyAuthSessionPresenting
    private let metadataStore: SpotifyAuthMetadataStoring

    /// Spotify rotates the refresh token on every exchange, so concurrent
    /// refreshes must share a single in-flight request.
    private var refreshTask: Task<String?, Never>?
    private var refreshTaskSessionGeneration: UInt64?

    init(
        tokenStore: SpotifyTokenStoring,
        httpClient: SpotifyHTTPClient,
        authSession: SpotifyAuthSessionPresenting,
        metadataStore: SpotifyAuthMetadataStoring? = nil
    ) {
        self.tokenStore = tokenStore
        self.httpClient = httpClient
        self.authSession = authSession
        self.metadataStore = metadataStore ?? DefaultsSpotifyAuthMetadataStore()
    }

    // MARK: - Authorization

    func authorize(clientID: String) async throws {
        guard let verifier = Self.randomURLSafeString(length: 64) else {
            throw SpotifyLibraryError.secureRandomUnavailable
        }
        let challenge = Self.codeChallenge(for: verifier)

        var components = URLComponents(url: Self.authorizeURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "scope", value: Self.scopes),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: challenge)
        ]

        guard let url = components.url else {
            throw SpotifyLibraryError.authSessionFailed("Could not build the Spotify authorization URL.")
        }

        let authGeneration = sessionGeneration
        let callbackURL = try await authSession.authenticate(
            url: url,
            callbackURLScheme: Self.callbackScheme
        )

        guard sessionGeneration == authGeneration else {
            throw SpotifyLibraryError.canceled
        }

        guard let code = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "code" })?.value
        else {
            throw SpotifyLibraryError.missingAuthorizationCode
        }

        // Advance the generation before exchanging the new authorization code
        // while keeping `activeTokenSessionGeneration` at the outgoing session
        // until the new credentials are written. This prevents any refresh of
        // the previous account's token from starting under the replacement
        // generation while this exchange is in flight.
        sessionGeneration &+= 1
        refreshTask?.cancel()
        refreshTask = nil
        refreshTaskSessionGeneration = nil
        let exchangeGeneration = sessionGeneration

        do {
            try await exchangeToken(
                body: [
                    "grant_type": "authorization_code",
                    "code": code,
                    "redirect_uri": Self.redirectURI,
                    "client_id": clientID,
                    "code_verifier": verifier
                ],
                grant: .authorizationCode,
                expectedSessionGeneration: exchangeGeneration
            )
        } catch {
            // If the replacement code exchange failed without replacing the
            // stored tokens and no newer session transition occurred, restore
            // the previous token pair's eligibility to refresh.
            if sessionGeneration == exchangeGeneration,
               !(tokenStore.read(.refreshToken) ?? "").isEmpty {
                activeTokenSessionGeneration = exchangeGeneration
            }
            throw error
        }
    }

    func clearTokens() {
        sessionGeneration &+= 1
        activeTokenSessionGeneration = sessionGeneration
        refreshTask?.cancel()
        refreshTask = nil
        refreshTaskSessionGeneration = nil
        tokenStore.delete(.accessToken)
        tokenStore.delete(.refreshToken)
        metadataStore.tokenExpiration = 0
        metadataStore.grantedScopes = ""
    }

    // MARK: - Tokens

    func validAccessToken(forceRefresh: Bool = false) async -> String? {
        let generation = sessionGeneration
        guard generation == activeTokenSessionGeneration else { return nil }

        if !forceRefresh,
           let cachedToken = tokenStore.read(.accessToken),
           !cachedToken.isEmpty,
           metadataStore.tokenExpiration > Date().timeIntervalSince1970 + Self.expiryLeeway {
            return cachedToken
        }

        if let refreshTask, refreshTaskSessionGeneration == generation {
            let token = await refreshTask.value
            return (sessionGeneration == generation && activeTokenSessionGeneration == generation) ? token : nil
        }

        guard let refreshToken = tokenStore.read(.refreshToken),
              !refreshToken.isEmpty
        else {
            Self.logger.warning("validAccessToken: missing refresh token in store")
            return nil
        }
        let clientID = configuredClientID
        guard !clientID.isEmpty else {
            Self.logger.warning("validAccessToken: missing configured client ID")
            return nil
        }

        let task = Task<String?, Never> { [weak self] in
            guard let self else { return nil }
            do {
                try await self.exchangeToken(
                    body: [
                        "grant_type": "refresh_token",
                        "refresh_token": refreshToken,
                        "client_id": clientID
                    ],
                    grant: .refresh,
                    expectedSessionGeneration: generation
                )
                guard self.sessionGeneration == generation,
                      self.activeTokenSessionGeneration == generation
                else { return nil }
                return self.tokenStore.read(.accessToken)
            } catch {
                Self.logger.warning("Token refresh failed: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        refreshTask = task
        refreshTaskSessionGeneration = generation
        let token = await task.value
        if refreshTaskSessionGeneration == generation {
            refreshTask = nil
            refreshTaskSessionGeneration = nil
        }
        return (sessionGeneration == generation && activeTokenSessionGeneration == generation) ? token : nil
    }

    private var configuredClientID: String {
        metadataStore.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private enum Grant {
        case authorizationCode
        case refresh
    }

    private struct TokenResponse: Decodable {
        let accessToken: String
        let refreshToken: String?
        let expiresIn: Double
        let scope: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case expiresIn = "expires_in"
            case scope
        }
    }

    private struct TokenErrorResponse: Decodable {
        let error: String
        let errorDescription: String?

        enum CodingKeys: String, CodingKey {
            case error
            case errorDescription = "error_description"
        }
    }

    private func exchangeToken(
        body: [String: String],
        grant: Grant,
        expectedSessionGeneration: UInt64
    ) async throws {
        var request = URLRequest(url: Self.tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? $0.value)" }
            .joined(separator: "&")
            .data(using: .utf8)

        let (data, httpResponse) = try await httpClient.data(for: request)

        // If the user disconnected or replaced the account while the token
        // exchange was in flight, discard both success and invalid_grant
        // responses so we never restore stale credentials or wipe a new login.
        guard sessionGeneration == expectedSessionGeneration else {
            throw SpotifyLibraryError.canceled
        }

        guard (200..<300).contains(httpResponse.statusCode) else {
            let err = tokenError(from: data, grant: grant, expectedSessionGeneration: expectedSessionGeneration)
            Self.logger.warning("POST /api/token (\(String(describing: grant), privacy: .public)) -> HTTP \(httpResponse.statusCode): \(err.localizedDescription, privacy: .public)")
            throw err
        }

        let token = try JSONDecoder().decode(TokenResponse.self, from: data)
        guard sessionGeneration == expectedSessionGeneration else {
            throw SpotifyLibraryError.canceled
        }

        tokenStore.write(token.accessToken, account: .accessToken)
        if let refreshToken = token.refreshToken, !refreshToken.isEmpty {
            tokenStore.write(refreshToken, account: .refreshToken)
        }
        if grant == .authorizationCode {
            activeTokenSessionGeneration = expectedSessionGeneration
        }
        if let grantedScope = token.scope?.trimmingCharacters(in: .whitespacesAndNewlines),
           !grantedScope.isEmpty {
            metadataStore.grantedScopes = grantedScope
        } else if grant == .authorizationCode {
            metadataStore.grantedScopes = Self.scopes
        }
        metadataStore.tokenExpiration = Date().timeIntervalSince1970 + token.expiresIn
        onTokenStateChange?()
    }

    /// Spotify has no token revocation endpoint (see disconnect() in
    /// SpotifyLibraryManager); a refresh token dying server-side surfaces here as
    /// `invalid_grant`. Without clearing the pair the app would keep reporting
    /// itself connected while every like silently no-ops.
    private func tokenError(
        from data: Data,
        grant: Grant,
        expectedSessionGeneration: UInt64
    ) -> SpotifyLibraryError {
        guard let decoded = try? JSONDecoder().decode(TokenErrorResponse.self, from: data) else {
            return .tokenExchangeFailed(URLError(.userAuthenticationRequired).localizedDescription)
        }
        if grant == .refresh,
           decoded.error == "invalid_grant",
           sessionGeneration == expectedSessionGeneration {
            clearTokens()
            onTokenStateChange?()
            return .refreshTokenRevoked
        }
        return .tokenExchangeFailed(decoded.errorDescription ?? decoded.error)
    }

    // MARK: - PKCE helpers

    private static func randomURLSafeString(length: Int) -> String? {
        let charset = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        var bytes = [UInt8](repeating: 0, count: length)
        guard SecRandomCopyBytes(kSecRandomDefault, length, &bytes) == errSecSuccess else {
            return nil
        }
        return String(bytes.map { charset[Int($0) % charset.count] })
    }

    private static func codeChallenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return Data(digest)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
