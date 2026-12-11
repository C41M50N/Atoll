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
struct KeychainSpotifyTokenStore: SpotifyTokenStoring {
    private static let service = "com.Ebullioscopic.Atoll.SpotifyLibrary"

    private func baseQuery(for account: SpotifyTokenAccount) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account.rawValue
        ]
    }

    func read(_ account: SpotifyTokenAccount) -> String? {
        var query = baseQuery(for: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    func write(_ value: String, account: SpotifyTokenAccount) -> OSStatus {
        let data = Data(value.utf8)
        let update = [kSecValueData as String: data]
        let status = SecItemUpdate(baseQuery(for: account) as CFDictionary, update as CFDictionary)
        guard status == errSecItemNotFound else {
            return status
        }
        var attributes = baseQuery(for: account)
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(attributes as CFDictionary, nil)
    }

    @discardableResult
    func delete(_ account: SpotifyTokenAccount) -> OSStatus {
        let status = SecItemDelete(baseQuery(for: account) as CFDictionary)
        // Nothing stored is a successful end state for a delete.
        return status == errSecItemNotFound ? errSecSuccess : status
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
