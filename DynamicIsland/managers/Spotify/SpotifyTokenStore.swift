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

import Defaults
import Foundation
import os
import Security

enum SpotifyTokenAccount: String {
    case accessToken = "spotify-library-access-token"
    case refreshToken = "spotify-library-refresh-token"
}

protocol SpotifyTokenStoring: Sendable {
    func read(_ account: SpotifyTokenAccount) -> String?
    /// Returns the Keychain status; `errSecSuccess` means the value is stored.
    /// Callers that then discard the source (e.g. the Defaults migration) must
    /// check this before dropping the only remaining copy of the token.
    @discardableResult func write(_ value: String, account: SpotifyTokenAccount) -> OSStatus
    @discardableResult func delete(_ account: SpotifyTokenAccount) -> OSStatus
}

/// Keychain-backed storage for the OAuth token pair. The client ID and token
/// expiration are not secrets and stay in Defaults.
///
/// Stores both tokens in a single Keychain item and caches them in memory after
/// the first read so routine Spotify API calls do not hit `SecItemCopyMatching`
/// repeatedly or trigger multiple ACL prompts.
final class KeychainSpotifyTokenStore: SpotifyTokenStoring, @unchecked Sendable {
    private static let combinedAccount = "spotify-library-tokens"

    private struct TokenPair: Codable {
        var accessToken: String?
        var refreshToken: String?

        var isEmpty: Bool {
            (accessToken ?? "").isEmpty && (refreshToken ?? "").isEmpty
        }

        subscript(account: SpotifyTokenAccount) -> String? {
            get {
                switch account {
                case .accessToken: return accessToken
                case .refreshToken: return refreshToken
                }
            }
            set {
                switch account {
                case .accessToken: accessToken = newValue
                case .refreshToken: refreshToken = newValue
                }
            }
        }
    }

    private struct CacheState {
        var hasLoaded = false
        var pair = TokenPair()
    }

    private let service: String
    private let cache = OSAllocatedUnfairLock(initialState: CacheState())

    init(service: String? = nil) {
        if let service, !service.isEmpty {
            self.service = service
        } else {
            let bundleID = Bundle.main.bundleIdentifier ?? "com.Ebullioscopic.Atoll"
            self.service = "\(bundleID).SpotifyLibrary"
        }
    }

    private func baseQuery(accountName: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountName
        ]
    }

    private func readRawData(accountName: String) -> Data? {
        var query = baseQuery(accountName: accountName)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data
        else { return nil }
        return data
    }

    @discardableResult
    private func writeRawData(_ data: Data, accountName: String) -> OSStatus {
        let update = [kSecValueData as String: data]
        let status = SecItemUpdate(baseQuery(accountName: accountName) as CFDictionary, update as CFDictionary)
        guard status == errSecItemNotFound else {
            return status
        }
        var attributes = baseQuery(accountName: accountName)
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(attributes as CFDictionary, nil)
    }

    @discardableResult
    private func deleteRawItem(accountName: String) -> OSStatus {
        let status = SecItemDelete(baseQuery(accountName: accountName) as CFDictionary)
        return status == errSecItemNotFound ? errSecSuccess : status
    }

    private func loadPairIfNeeded() -> TokenPair {
        let cached: TokenPair? = cache.withLock { state in
            state.hasLoaded ? state.pair : nil
        }
        if let cached {
            return cached
        }

        let loaded: TokenPair
        if let data = readRawData(accountName: Self.combinedAccount),
           let decoded = try? JSONDecoder().decode(TokenPair.self, from: data) {
            loaded = decoded
        } else {
            // Migrate seamlessly from the earlier two-item Keychain layout.
            let legacyAccess = readRawData(accountName: SpotifyTokenAccount.accessToken.rawValue)
                .flatMap { String(data: $0, encoding: .utf8) }
            let legacyRefresh = readRawData(accountName: SpotifyTokenAccount.refreshToken.rawValue)
                .flatMap { String(data: $0, encoding: .utf8) }
            let migrated = TokenPair(accessToken: legacyAccess, refreshToken: legacyRefresh)
            if !migrated.isEmpty,
               let encoded = try? JSONEncoder().encode(migrated),
               writeRawData(encoded, accountName: Self.combinedAccount) == errSecSuccess {
                deleteRawItem(accountName: SpotifyTokenAccount.accessToken.rawValue)
                deleteRawItem(accountName: SpotifyTokenAccount.refreshToken.rawValue)
            }
            loaded = migrated
        }

        cache.withLock { state in
            if !state.hasLoaded {
                state.pair = loaded
                state.hasLoaded = true
            }
        }
        return cache.withLock { $0.pair }
    }

    func read(_ account: SpotifyTokenAccount) -> String? {
        loadPairIfNeeded()[account]
    }

    @discardableResult
    func write(_ value: String, account: SpotifyTokenAccount) -> OSStatus {
        var nextPair = loadPairIfNeeded()
        nextPair[account] = value
        guard let encoded = try? JSONEncoder().encode(nextPair) else {
            return errSecParam
        }
        let status = writeRawData(encoded, accountName: Self.combinedAccount)
        if status == errSecSuccess {
            cache.withLock { state in
                state.pair = nextPair
                state.hasLoaded = true
            }
        }
        return status
    }

    @discardableResult
    func delete(_ account: SpotifyTokenAccount) -> OSStatus {
        var nextPair = loadPairIfNeeded()
        nextPair[account] = nil

        let status: OSStatus
        if nextPair.isEmpty {
            status = deleteRawItem(accountName: Self.combinedAccount)
            deleteRawItem(accountName: SpotifyTokenAccount.accessToken.rawValue)
            deleteRawItem(accountName: SpotifyTokenAccount.refreshToken.rawValue)
        } else if let encoded = try? JSONEncoder().encode(nextPair) {
            status = writeRawData(encoded, accountName: Self.combinedAccount)
            deleteRawItem(accountName: account.rawValue)
        } else {
            status = errSecParam
        }

        if status == errSecSuccess {
            cache.withLock { state in
                state.pair = nextPair
                state.hasLoaded = true
            }
        }
        return status
    }
}

/// Non-secret OAuth metadata (client ID, token expiration, granted scopes, and
/// legacy migration slots). Production code backs this with `Defaults`; tests
/// inject `InMemorySpotifyAuthMetadataStore` so test runs never mutate live
/// app preferences even if interrupted mid-test.
@MainActor
protocol SpotifyAuthMetadataStoring: AnyObject {
    var clientID: String { get set }
    var tokenExpiration: Double { get set }
    var grantedScopes: String { get set }
    var legacyAccessToken: String { get set }
    var legacyRefreshToken: String { get set }
}

@MainActor
final class DefaultsSpotifyAuthMetadataStore: SpotifyAuthMetadataStoring {
    var clientID: String {
        get { Defaults[.spotifyLibraryClientID] }
        set { Defaults[.spotifyLibraryClientID] = newValue }
    }

    var tokenExpiration: Double {
        get { Defaults[.spotifyLibraryTokenExpiration] }
        set { Defaults[.spotifyLibraryTokenExpiration] = newValue }
    }

    var grantedScopes: String {
        get { Defaults[.spotifyLibraryGrantedScopes] }
        set { Defaults[.spotifyLibraryGrantedScopes] = newValue }
    }

    var legacyAccessToken: String {
        get { Defaults[.spotifyLibraryAccessToken] }
        set { Defaults[.spotifyLibraryAccessToken] = newValue }
    }

    var legacyRefreshToken: String {
        get { Defaults[.spotifyLibraryRefreshToken] }
        set { Defaults[.spotifyLibraryRefreshToken] = newValue }
    }
}

@MainActor
final class InMemorySpotifyAuthMetadataStore: SpotifyAuthMetadataStoring {
    var clientID: String
    var tokenExpiration: Double
    var grantedScopes: String
    var legacyAccessToken: String
    var legacyRefreshToken: String

    init(
        clientID: String = "",
        tokenExpiration: Double = 0,
        grantedScopes: String = "",
        legacyAccessToken: String = "",
        legacyRefreshToken: String = ""
    ) {
        self.clientID = clientID
        self.tokenExpiration = tokenExpiration
        self.grantedScopes = grantedScopes
        self.legacyAccessToken = legacyAccessToken
        self.legacyRefreshToken = legacyRefreshToken
    }
}
