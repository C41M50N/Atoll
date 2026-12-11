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

import Foundation
import Security

/// Narrow seam for Spotify repeat-mode control so `SpotifyController` can be
/// tested without a live OAuth session or network transport.
@MainActor
protocol SpotifyRepeatControlling: AnyObject {
    var currentSessionGeneration: UInt64 { get }
    var canUsePlaybackAPI: Bool { get }
    func playbackState(expectedSessionGeneration: UInt64?) async -> SpotifyPlaybackReadResult
    func availableDevices(expectedSessionGeneration: UInt64?) async -> SpotifyPlaybackDevicesResult
    func transferPlayback(to deviceID: String, play: Bool, expectedSessionGeneration: UInt64?) async -> SpotifyPlaybackWriteResult
    func setRepeatMode(_ mode: RepeatMode, deviceID: String?, expectedSessionGeneration: UInt64?) async -> SpotifyPlaybackWriteResult
}

extension SpotifyRepeatControlling {
    func availableDevices(expectedSessionGeneration: UInt64?) async -> SpotifyPlaybackDevicesResult {
        .unavailable
    }

    func transferPlayback(to deviceID: String, play: Bool, expectedSessionGeneration: UInt64?) async -> SpotifyPlaybackWriteResult {
        .unavailable
    }
}

/// Official Spotify Web API access via OAuth 2.0 PKCE, scoped to the user's
/// Liked Songs (`user-library-read` / `user-library-modify`) and playback
/// repeat state (`user-read-playback-state` / `user-modify-playback-state`).
/// Independent from SpotifyAuthManager's sp_dc cookie session: Spotify rejects
/// those web-player tokens on api.spotify.com, so Web API controls need a
/// registered app token.
///
/// Coordinates SpotifyOAuthService (auth) and SpotifyLibraryAPI (calls), and
/// publishes raw state; the settings view owns all user-facing wording.
@MainActor
final class SpotifyLibraryManager: ObservableObject, SpotifyRepeatControlling {
    static let shared: SpotifyLibraryManager = {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return SpotifyLibraryManager(
                tokenStore: EphemeralSpotifyTokenStore(),
                metadataStore: InMemorySpotifyAuthMetadataStore()
            )
        }
        return SpotifyLibraryManager()
    }()

    static let redirectURI = SpotifyOAuthService.redirectURI

    @Published private(set) var isAuthenticated = false
    @Published private(set) var isAuthorizing = false
    @Published private(set) var needsReconnectForPlaybackScopes = false
    @Published private(set) var error: SpotifyLibraryError?

    private let tokenStore: SpotifyTokenStoring
    private let metadataStore: SpotifyAuthMetadataStoring
    private let oauth: SpotifyOAuthService
    private let api: SpotifyLibraryAPI
    /// Session generation for which Spotify explicitly returned an
    /// insufficient-scope 403. Cleared only when the authorization is replaced
    /// or disconnected, so an ordinary token refresh cannot clear a confirmed
    /// scope rejection.
    private var insufficientScopeSessionGeneration: UInt64?

    /// Use `.shared`. The injectable initializer exists for tests: a second live
    /// instance would race the first over Spotify's rotating refresh token.
    /// `authSession` defaults to nil rather than a presenter instance because a
    /// default argument is evaluated in a nonisolated context, and the presenter
    /// is main-actor bound.
    init(
        tokenStore: SpotifyTokenStoring = KeychainSpotifyTokenStore(),
        httpClient: SpotifyHTTPClient = URLSessionSpotifyHTTPClient(),
        authSession: SpotifyAuthSessionPresenting? = nil,
        metadataStore: SpotifyAuthMetadataStoring? = nil
    ) {
        let resolvedMetadataStore = metadataStore ?? DefaultsSpotifyAuthMetadataStore()
        self.tokenStore = tokenStore
        self.metadataStore = resolvedMetadataStore
        self.oauth = SpotifyOAuthService(
            tokenStore: tokenStore,
            httpClient: httpClient,
            authSession: authSession ?? WebAuthenticationSessionPresenter(),
            metadataStore: resolvedMetadataStore
        )
        self.api = SpotifyLibraryAPI(tokenProvider: oauth, httpClient: httpClient)

        migrateLegacyTokensIfNeeded()
        oauth.onTokenStateChange = { [weak self] in self?.refreshAuthenticationState() }
        refreshAuthenticationState()
    }

    /// Tokens were briefly stored in Defaults; move them into the Keychain once.
    /// The Defaults copy is only cleared once the Keychain write is confirmed,
    /// so a failed write can never lose the token.
    private func migrateLegacyTokensIfNeeded() {
        let legacyAccessToken = metadataStore.legacyAccessToken
        if !legacyAccessToken.isEmpty,
           tokenStore.write(legacyAccessToken, account: .accessToken) == errSecSuccess {
            metadataStore.legacyAccessToken = ""
        }
        let legacyRefreshToken = metadataStore.legacyRefreshToken
        if !legacyRefreshToken.isEmpty,
           tokenStore.write(legacyRefreshToken, account: .refreshToken) == errSecSuccess {
            metadataStore.legacyRefreshToken = ""
        }
    }

    var configuredClientID: String {
        metadataStore.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Connect / Disconnect

    func connect() {
        error = nil
        let clientID = configuredClientID
        guard !clientID.isEmpty else {
            error = .missingClientID
            return
        }

        isAuthorizing = true
        Task {
            do {
                try await oauth.authorize(clientID: clientID)
                insufficientScopeSessionGeneration = nil
                api.resetRateLimitBackoff()
                error = nil
            } catch SpotifyLibraryError.canceled {
                // The user closed the login window; not an error.
            } catch let authError as SpotifyLibraryError {
                error = authError
            } catch {
                self.error = .authSessionFailed(error.localizedDescription)
            }
            isAuthorizing = false
            refreshAuthenticationState()
        }
    }

    /// Spotify exposes no token revocation endpoint for PKCE apps, so deleting
    /// the local pair is the whole of what disconnecting can do. Users revoke
    /// the app itself at spotify.com/account/apps.
    func disconnect() {
        oauth.clearTokens()
        api.resetRateLimitBackoff()
        metadataStore.legacyAccessToken = ""
        metadataStore.legacyRefreshToken = ""
        insufficientScopeSessionGeneration = nil
        error = nil
        refreshAuthenticationState()
    }

    // MARK: - Saved Tracks

    /// nil = unknown (not connected / request failed)
    func isTrackSaved(trackID: String) async -> Bool? {
        await api.isTrackSaved(trackID: trackID)
    }

    func setTrackSaved(_ saved: Bool, trackID: String) async -> Bool {
        await api.setTrackSaved(saved, trackID: trackID)
    }

    // MARK: - Playback Repeat

    var currentSessionGeneration: UInt64 {
        oauth.sessionGeneration
    }

    var canUsePlaybackAPI: Bool {
        isAuthenticated && !needsReconnectForPlaybackScopes
    }

    func playbackState(expectedSessionGeneration: UInt64? = nil) async -> SpotifyPlaybackReadResult {
        let generation = expectedSessionGeneration ?? oauth.sessionGeneration
        guard oauth.sessionGeneration == generation else {
            return .unavailable
        }
        guard canUsePlaybackAPI else {
            return isAuthenticated ? .insufficientScope : .unavailable
        }
        let result = await api.playbackState(expectedSessionGeneration: generation)
        guard oauth.sessionGeneration == generation else {
            return .unavailable
        }
        if result == .insufficientScope {
            markInsufficientPlaybackScope(for: generation)
        }
        return result
    }

    func availableDevices(expectedSessionGeneration: UInt64? = nil) async -> SpotifyPlaybackDevicesResult {
        let generation = expectedSessionGeneration ?? oauth.sessionGeneration
        guard oauth.sessionGeneration == generation else {
            return .unavailable
        }
        guard canUsePlaybackAPI else {
            return isAuthenticated ? .insufficientScope : .unavailable
        }
        let result = await api.availableDevices(expectedSessionGeneration: generation)
        guard oauth.sessionGeneration == generation else {
            return .unavailable
        }
        if result == .insufficientScope {
            markInsufficientPlaybackScope(for: generation)
        }
        return result
    }

    func transferPlayback(
        to deviceID: String,
        play: Bool = false,
        expectedSessionGeneration: UInt64? = nil
    ) async -> SpotifyPlaybackWriteResult {
        let generation = expectedSessionGeneration ?? oauth.sessionGeneration
        guard oauth.sessionGeneration == generation else {
            return .unavailable
        }
        guard canUsePlaybackAPI else {
            return isAuthenticated ? .insufficientScope : .unavailable
        }
        let result = await api.transferPlayback(
            to: deviceID,
            play: play,
            expectedSessionGeneration: generation
        )
        guard oauth.sessionGeneration == generation else {
            return .unavailable
        }
        if result == .insufficientScope {
            markInsufficientPlaybackScope(for: generation)
        }
        return result
    }

    func setRepeatMode(
        _ mode: RepeatMode,
        deviceID: String? = nil,
        expectedSessionGeneration: UInt64? = nil
    ) async -> SpotifyPlaybackWriteResult {
        let generation = expectedSessionGeneration ?? oauth.sessionGeneration
        guard oauth.sessionGeneration == generation else {
            return .unavailable
        }
        guard canUsePlaybackAPI else {
            return isAuthenticated ? .insufficientScope : .unavailable
        }
        let result = await api.setRepeatMode(
            mode,
            deviceID: deviceID,
            expectedSessionGeneration: generation
        )
        guard oauth.sessionGeneration == generation else {
            return .unavailable
        }
        if result == .insufficientScope {
            markInsufficientPlaybackScope(for: generation)
        }
        return result
    }

    private func markInsufficientPlaybackScope(for generation: UInt64) {
        guard oauth.sessionGeneration == generation, isAuthenticated else { return }
        insufficientScopeSessionGeneration = generation
        needsReconnectForPlaybackScopes = true
    }

    // MARK: - State

    private func refreshAuthenticationState() {
        let hasRefreshToken = !(tokenStore.read(.refreshToken) ?? "").isEmpty
        isAuthenticated = hasRefreshToken && !configuredClientID.isEmpty

        guard isAuthenticated else {
            insufficientScopeSessionGeneration = nil
            needsReconnectForPlaybackScopes = false
            return
        }

        if insufficientScopeSessionGeneration == oauth.sessionGeneration {
            needsReconnectForPlaybackScopes = true
            return
        }

        let grantedScopes = metadataStore.grantedScopes
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if grantedScopes.isEmpty {
            needsReconnectForPlaybackScopes = false
        } else {
            needsReconnectForPlaybackScopes = !SpotifyOAuthService.hasPlaybackScopes(in: grantedScopes)
        }
    }
}

/// Used for `SpotifyLibraryManager.shared` when launched as an XCTest host so
/// test runs never touch the developer's login Keychain or block on Keychain ACLs.
private struct EphemeralSpotifyTokenStore: SpotifyTokenStoring {
    func read(_ account: SpotifyTokenAccount) -> String? { nil }
    @discardableResult func write(_ value: String, account: SpotifyTokenAccount) -> OSStatus { errSecSuccess }
    @discardableResult func delete(_ account: SpotifyTokenAccount) -> OSStatus { errSecSuccess }
}
