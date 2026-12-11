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

import Combine
import Security
import XCTest
@testable import Atoll

/// Exercises the seams the Spotify refactor introduced: the token store,
/// metadata store, HTTP client, and auth session are all injectable, so the
/// OAuth service and the library API can be driven with no network and without
/// mutating live UserDefaults.
@MainActor
final class SpotifyLibraryTests: XCTestCase {

    // MARK: - Fakes

    private final class FakeTokenStore: SpotifyTokenStoring, @unchecked Sendable {
        var storage: [SpotifyTokenAccount: String] = [:]
        /// When non-nil, write() reports this status and stores nothing, so tests
        /// can exercise the failed-Keychain-write path.
        var writeFailure: OSStatus?
        func read(_ account: SpotifyTokenAccount) -> String? { storage[account] }
        @discardableResult
        func write(_ value: String, account: SpotifyTokenAccount) -> OSStatus {
            if let writeFailure { return writeFailure }
            storage[account] = value
            return errSecSuccess
        }
        @discardableResult
        func delete(_ account: SpotifyTokenAccount) -> OSStatus {
            storage[account] = nil
            return errSecSuccess
        }
    }

    private final class FakeHTTPClient: SpotifyHTTPClient, @unchecked Sendable {
        /// Each queued response is consumed in order; the recorder captures the
        /// requests so tests can assert on method and URL.
        var responses: [(Data, HTTPURLResponse)] = []
        var requests: [URLRequest] = []
        private var index = 0

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            requests.append(request)
            guard index < responses.count else {
                throw URLError(.badServerResponse)
            }
            defer { index += 1 }
            return responses[index]
        }
    }

    private func response(_ status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(
            url: URL(string: "https://api.spotify.com/v1/me/library")!,
            statusCode: status,
            httpVersion: nil,
            headerFields: headers
        )!
    }

    /// A token provider that always hands back the same bearer, so the API tests
    /// don't have to stand up a full OAuth service.
    private final class StubTokenProvider: SpotifyTokenProviding {
        var currentSessionGeneration: UInt64 = 0
        var token: String? = "stub-access-token"
        var forceRefreshCount = 0
        func validAccessToken(forceRefresh: Bool) async -> String? {
            if forceRefresh { forceRefreshCount += 1 }
            return token
        }
    }

    private actor SpotifyPlaybackRecorder {
        private var events: [String] = []

        func record(_ event: String) {
            events.append(event)
        }

        func snapshot() -> [String] {
            events
        }
    }

    // MARK: - Playback commands

    func testNextTrackRefreshesPlaybackInfoWithoutWaitingForNotification() async {
        let recorder = SpotifyPlaybackRecorder()
        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            startsObservers: false,
            commandExecutor: { command in
                await recorder.record("command:\(command)")
            },
            playbackInfoFetcher: {
                await recorder.record("refresh")
                return nil
            }
        )

        await controller.nextTrack()

        let events = await recorder.snapshot()
        XCTAssertEqual(events, ["command:next track", "refresh"])
    }

    // MARK: - Rate limiting (item 6)

    func testRequestRetriesAfter429WithinCeiling() async {
        let provider = StubTokenProvider()
        let http = FakeHTTPClient()
        http.responses = [
            (Data("[true]".utf8), response(429, headers: ["Retry-After": "0"])),
            (Data("[true]".utf8), response(200))
        ]
        let api = SpotifyLibraryAPI(tokenProvider: provider, httpClient: http)

        let saved = await api.isTrackSaved(trackID: "abc")

        XCTAssertEqual(saved, true)
        XCTAssertEqual(http.requests.count, 2, "429 should trigger exactly one retry")
    }

    func testRequestGivesUpWhenRetryAfterExceedsCeiling() async {
        let provider = StubTokenProvider()
        let http = FakeHTTPClient()
        http.responses = [
            (Data(), response(429, headers: ["Retry-After": "600"]))
        ]
        let api = SpotifyLibraryAPI(tokenProvider: provider, httpClient: http)

        let saved = await api.isTrackSaved(trackID: "abc")

        XCTAssertNil(saved, "A multi-minute Retry-After must not block the like button")
        XCTAssertEqual(http.requests.count, 1, "No retry should be attempted past the ceiling")
    }

    // MARK: - 401 refresh (unchanged behaviour, now under test)

    func testRequestRefreshesTokenOnce401() async {
        let provider = StubTokenProvider()
        let http = FakeHTTPClient()
        http.responses = [
            (Data(), response(401)),
            (Data("[false]".utf8), response(200))
        ]
        let api = SpotifyLibraryAPI(tokenProvider: provider, httpClient: http)

        let saved = await api.isTrackSaved(trackID: "abc")

        XCTAssertEqual(saved, false)
        XCTAssertEqual(provider.forceRefreshCount, 1, "A 401 should force exactly one refresh")
        XCTAssertEqual(http.requests.count, 2)
    }

    func testSetTrackSavedSendsPutAndDelete() async {
        let provider = StubTokenProvider()
        let http = FakeHTTPClient()
        http.responses = [
            (Data(), response(200)),
            (Data(), response(200))
        ]
        let api = SpotifyLibraryAPI(tokenProvider: provider, httpClient: http)

        _ = await api.setTrackSaved(true, trackID: "abc")
        _ = await api.setTrackSaved(false, trackID: "abc")

        XCTAssertEqual(http.requests[0].httpMethod, "PUT")
        XCTAssertEqual(http.requests[1].httpMethod, "DELETE")
    }

    // MARK: - Token exchange & revocation detection (item 5's real bug)

    func testInvalidGrantOnRefreshClearsTokens() async {
        let store = FakeTokenStore()
        store.storage[.accessToken] = "old-access"
        store.storage[.refreshToken] = "revoked-refresh"
        let metadata = InMemorySpotifyAuthMetadataStore(
            clientID: "test-client-id",
            tokenExpiration: 0 // force a refresh
        )

        let http = FakeHTTPClient()
        http.responses = [
            (Data(#"{"error":"invalid_grant","error_description":"revoked"}"#.utf8), response(400))
        ]
        let service = SpotifyOAuthService(
            tokenStore: store,
            httpClient: http,
            authSession: NoopAuthSession(),
            metadataStore: metadata
        )

        let token = await service.validAccessToken(forceRefresh: false)

        XCTAssertNil(token)
        XCTAssertNil(store.storage[.refreshToken], "A revoked refresh token must be cleared")
        XCTAssertNil(store.storage[.accessToken])
    }

    func testValidCachedTokenSkipsNetwork() async {
        let store = FakeTokenStore()
        store.storage[.accessToken] = "cached-access"
        store.storage[.refreshToken] = "refresh"
        let metadata = InMemorySpotifyAuthMetadataStore(
            clientID: "test-client-id",
            tokenExpiration: Date().timeIntervalSince1970 + 3600
        )

        let http = FakeHTTPClient()
        let service = SpotifyOAuthService(
            tokenStore: store,
            httpClient: http,
            authSession: NoopAuthSession(),
            metadataStore: metadata
        )

        let token = await service.validAccessToken(forceRefresh: false)

        XCTAssertEqual(token, "cached-access")
        XCTAssertTrue(http.requests.isEmpty, "A token valid past the leeway must not hit the network")
    }

    private final class NoopAuthSession: SpotifyAuthSessionPresenting {
        func authenticate(url: URL, callbackURLScheme: String) async throws -> URL {
            throw SpotifyLibraryError.canceled
        }
    }

    // MARK: - Legacy migration (item 2: no data loss on a failed Keychain write)

    func testMigrationKeepsDefaultsWhenKeychainWriteFails() {
        let metadata = InMemorySpotifyAuthMetadataStore(
            legacyAccessToken: "legacy-access",
            legacyRefreshToken: "legacy-refresh"
        )
        let store = FakeTokenStore()
        store.writeFailure = errSecIO  // simulate the Keychain rejecting the write

        _ = SpotifyLibraryManager(
            tokenStore: store,
            httpClient: FakeHTTPClient(),
            authSession: NoopAuthSession(),
            metadataStore: metadata
        )

        XCTAssertEqual(metadata.legacyAccessToken, "legacy-access",
                       "A failed Keychain write must not drop the only copy of the token")
        XCTAssertEqual(metadata.legacyRefreshToken, "legacy-refresh")
    }

    func testMigrationClearsDefaultsOnSuccessfulWrite() {
        let metadata = InMemorySpotifyAuthMetadataStore(
            legacyAccessToken: "legacy-access",
            legacyRefreshToken: "legacy-refresh"
        )
        let store = FakeTokenStore()

        _ = SpotifyLibraryManager(
            tokenStore: store,
            httpClient: FakeHTTPClient(),
            authSession: NoopAuthSession(),
            metadataStore: metadata
        )

        XCTAssertEqual(store.storage[.accessToken], "legacy-access")
        XCTAssertEqual(store.storage[.refreshToken], "legacy-refresh")
        XCTAssertEqual(metadata.legacyAccessToken, "",
                       "A confirmed write should clear the legacy Defaults copy")
        XCTAssertEqual(metadata.legacyRefreshToken, "")
    }

    // MARK: - Playback repeat OAuth scopes

    private final class CapturingAuthSession: SpotifyAuthSessionPresenting {
        var capturedURL: URL?
        var callbackURL: URL

        init(callbackURL: URL = URL(string: "atoll-spotify://oauth-callback?code=auth-code-123")!) {
            self.callbackURL = callbackURL
        }

        func authenticate(url: URL, callbackURLScheme: String) async throws -> URL {
            capturedURL = url
            return callbackURL
        }
    }

    func testAuthorizeRequestsLibraryAndPlaybackScopesAndStoresGrantedScopes() async throws {
        let store = FakeTokenStore()
        let metadata = InMemorySpotifyAuthMetadataStore()
        let http = FakeHTTPClient()
        let tokenJSON = """
        {
          "access_token": "new-access",
          "refresh_token": "new-refresh",
          "expires_in": 3600,
          "scope": "user-library-read user-library-modify user-read-playback-state user-modify-playback-state"
        }
        """
        http.responses = [(Data(tokenJSON.utf8), response(200))]
        let authSession = CapturingAuthSession()
        let service = SpotifyOAuthService(
            tokenStore: store,
            httpClient: http,
            authSession: authSession,
            metadataStore: metadata
        )

        try await service.authorize(clientID: "client-123")

        let queryItems = URLComponents(url: try XCTUnwrap(authSession.capturedURL), resolvingAgainstBaseURL: false)?.queryItems
        let scopeValue = queryItems?.first(where: { $0.name == "scope" })?.value ?? ""
        let scopes = Set(scopeValue.split(whereSeparator: \.isWhitespace).map(String.init))
        XCTAssertTrue(scopes.contains("user-library-read"))
        XCTAssertTrue(scopes.contains("user-library-modify"))
        XCTAssertTrue(scopes.contains("user-read-playback-state"))
        XCTAssertTrue(scopes.contains("user-modify-playback-state"))
        XCTAssertTrue(SpotifyOAuthService.hasPlaybackScopes(in: metadata.grantedScopes))
    }

    func testManagerFlagsMissingPlaybackScopesFromStoredScopeString() {
        let metadata = InMemorySpotifyAuthMetadataStore(
            clientID: "test-client-id",
            grantedScopes: "user-library-read user-library-modify"
        )
        let store = FakeTokenStore()
        store.storage[.refreshToken] = "refresh-token"

        let manager = SpotifyLibraryManager(
            tokenStore: store,
            httpClient: FakeHTTPClient(),
            authSession: NoopAuthSession(),
            metadataStore: metadata
        )

        XCTAssertTrue(manager.isAuthenticated)
        XCTAssertTrue(manager.needsReconnectForPlaybackScopes)
        XCTAssertFalse(manager.canUsePlaybackAPI)
    }

    func testManagerFlagsMissingPlaybackScopesAfter403AndStopsCallingAPI() async {
        let metadata = InMemorySpotifyAuthMetadataStore(
            clientID: "test-client-id",
            tokenExpiration: Date().timeIntervalSince1970 + 3600,
            grantedScopes: ""
        )
        let store = FakeTokenStore()
        store.storage[.accessToken] = "legacy-access"
        store.storage[.refreshToken] = "legacy-refresh"

        let http = FakeHTTPClient()
        http.responses = [
            (Data(#"{"error":{"status":403,"message":"Insufficient client scope"}}"#.utf8), response(403))
        ]
        let manager = SpotifyLibraryManager(
            tokenStore: store,
            httpClient: http,
            authSession: NoopAuthSession(),
            metadataStore: metadata
        )

        XCTAssertTrue(manager.canUsePlaybackAPI)

        let first = await manager.playbackState()
        XCTAssertEqual(first, .insufficientScope)
        XCTAssertTrue(manager.needsReconnectForPlaybackScopes)
        XCTAssertFalse(manager.canUsePlaybackAPI)
        XCTAssertEqual(http.requests.count, 1)

        let second = await manager.playbackState()
        XCTAssertEqual(second, .insufficientScope)
        XCTAssertEqual(http.requests.count, 1, "Should not keep calling /me/player once insufficient scope is known")

        manager.disconnect()
        XCTAssertFalse(manager.isAuthenticated)
        XCTAssertFalse(manager.needsReconnectForPlaybackScopes)
        XCTAssertEqual(metadata.grantedScopes, "")
    }

    // MARK: - Finding 1: Disconnect during in-flight refresh

    private final class GatedHTTPClient: SpotifyHTTPClient, @unchecked Sendable {
        private var pendingContinuations: [CheckedContinuation<(Data, HTTPURLResponse), Error>] = []
        private var requestWaiters: [CheckedContinuation<URLRequest, Never>] = []
        private var recordedRequests: [URLRequest] = []

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            recordedRequests.append(request)
            if !requestWaiters.isEmpty {
                let waiter = requestWaiters.removeFirst()
                waiter.resume(returning: request)
            }
            return try await withCheckedThrowingContinuation { continuation in
                pendingContinuations.append(continuation)
            }
        }

        func waitForNextRequest() async -> URLRequest {
            if !recordedRequests.isEmpty {
                return recordedRequests.removeFirst()
            }
            return await withCheckedContinuation { continuation in
                requestWaiters.append(continuation)
            }
        }

        func resolveNext(data: Data, response: HTTPURLResponse) {
            guard !pendingContinuations.isEmpty else { return }
            let continuation = pendingContinuations.removeFirst()
            continuation.resume(returning: (data, response))
        }
    }

    func testDisconnectDuringInFlightRefreshDoesNotResurrectSession() async {
        let metadata = InMemorySpotifyAuthMetadataStore(
            clientID: "test-client-id",
            tokenExpiration: 0, // force a refresh
            grantedScopes: SpotifyOAuthService.scopes
        )
        let store = FakeTokenStore()
        store.storage[.accessToken] = "expired-access"
        store.storage[.refreshToken] = "old-refresh"

        let http = GatedHTTPClient()
        let manager = SpotifyLibraryManager(
            tokenStore: store,
            httpClient: http,
            authSession: NoopAuthSession(),
            metadataStore: metadata
        )
        XCTAssertTrue(manager.isAuthenticated)

        let readTask = Task { await manager.playbackState() }
        let tokenRequest = await http.waitForNextRequest()
        XCTAssertEqual(tokenRequest.url?.absoluteString, "https://accounts.spotify.com/api/token")

        // User disconnects while refresh is in flight.
        manager.disconnect()
        XCTAssertFalse(manager.isAuthenticated)
        XCTAssertNil(store.storage[.accessToken])
        XCTAssertNil(store.storage[.refreshToken])

        // Late refresh response arrives from Spotify.
        let refreshedJSON = """
        {
          "access_token": "stale-refreshed-access",
          "refresh_token": "stale-refreshed-refresh",
          "expires_in": 3600,
          "scope": "user-library-read user-library-modify user-read-playback-state user-modify-playback-state"
        }
        """
        http.resolveNext(data: Data(refreshedJSON.utf8), response: response(200))

        let result = await readTask.value
        XCTAssertEqual(result, .unavailable)
        XCTAssertFalse(manager.isAuthenticated, "Late refresh must not resurrect a disconnected session")
        XCTAssertNil(store.storage[.accessToken])
        XCTAssertNil(store.storage[.refreshToken])
    }

    // MARK: - Playback repeat API endpoints

    func testPlaybackStateDecodesRepeatModesAndClassifiesErrors() async {
        let provider = StubTokenProvider()
        let http = FakeHTTPClient()
        http.responses = [
            (Data(#"{"repeat_state":"off","device":{"id":"mac-1","is_restricted":false},"item":{"uri":"spotify:track:1111111111111111111111"}}"#.utf8), response(200)),
            (Data(#"{"repeat_state":"context","device":{"id":"mac-1","is_restricted":false},"item":{"uri":"spotify:track:1111111111111111111111"}}"#.utf8), response(200)),
            (Data(#"{"repeat_state":"track","device":{"id":"mac-1","is_restricted":false},"item":{"uri":"spotify:track:1111111111111111111111"}}"#.utf8), response(200)),
            (Data(), response(204)),
            (Data(#"{"error":{"status":403,"message":"Insufficient client scope"}}"#.utf8), response(403)),
            (Data(#"{"error":{"status":403,"message":"Restriction violated"}}"#.utf8), response(403))
        ]
        let api = SpotifyLibraryAPI(tokenProvider: provider, httpClient: http)

        let offResult = await api.playbackState()
        let allResult = await api.playbackState()
        let oneResult = await api.playbackState()
        let noDevice = await api.playbackState()
        let insufficientScope = await api.playbackState()
        let genericForbidden = await api.playbackState()

        XCTAssertEqual(offResult, .snapshot(SpotifyPlaybackSnapshot(repeatMode: .off, trackURI: "spotify:track:1111111111111111111111", deviceID: "mac-1")))
        XCTAssertEqual(allResult, .snapshot(SpotifyPlaybackSnapshot(repeatMode: .all, trackURI: "spotify:track:1111111111111111111111", deviceID: "mac-1")))
        XCTAssertEqual(oneResult, .snapshot(SpotifyPlaybackSnapshot(repeatMode: .one, trackURI: "spotify:track:1111111111111111111111", deviceID: "mac-1")))
        XCTAssertEqual(noDevice, .noActiveDevice)
        XCTAssertEqual(insufficientScope, .insufficientScope)
        XCTAssertEqual(genericForbidden, .forbidden)
        XCTAssertEqual(http.requests.first?.httpMethod, "GET")
        XCTAssertEqual(
            http.requests.first?.url?.absoluteString,
            "https://api.spotify.com/v1/me/player?additional_types=track,episode"
        )
    }

    func testAvailableDevicesTransferPlaybackAndRelinkedSnapshotDecodeCorrectly() async {
        let provider = StubTokenProvider()
        let http = FakeHTTPClient()
        let relinkedPlayerJSON = """
        {
          "repeat_state": "track",
          "device": {
            "id": null,
            "name": "Charles’s MacBook Pro",
            "type": "Computer",
            "is_active": true,
            "is_restricted": false
          },
          "item": {
            "uri": "spotify:track:relinked99999999999999",
            "name": "Battery Death / Took It Too Far",
            "linked_from": {
              "uri": "spotify:track:5v36DvNLSChRSpnGGUbg8l"
            }
          }
        }
        """
        let devicesJSON = """
        {
          "devices": [
            {
              "id": "mac-desktop-42",
              "name": "Charles’s MacBook Pro",
              "type": "Computer",
              "is_active": false,
              "is_restricted": false
            }
          ]
        }
        """
        http.responses = [
            (Data(relinkedPlayerJSON.utf8), response(200)),
            (Data(devicesJSON.utf8), response(200)),
            (Data(), response(204))
        ]
        let api = SpotifyLibraryAPI(tokenProvider: provider, httpClient: http)

        let snapshotResult = await api.playbackState()
        let devicesResult = await api.availableDevices()
        let transferResult = await api.transferPlayback(to: "mac-desktop-42", play: false)

        XCTAssertEqual(
            snapshotResult,
            .snapshot(SpotifyPlaybackSnapshot(
                repeatMode: .one,
                trackURI: "spotify:track:relinked99999999999999",
                linkedTrackURI: "spotify:track:5v36DvNLSChRSpnGGUbg8l",
                trackName: "Battery Death / Took It Too Far",
                deviceID: nil,
                deviceName: "Charles’s MacBook Pro",
                deviceType: "Computer",
                isDeviceRestricted: false
            ))
        )
        XCTAssertEqual(
            devicesResult,
            .devices([
                SpotifyPlaybackDevice(
                    id: "mac-desktop-42",
                    name: "Charles’s MacBook Pro",
                    type: "Computer",
                    isActive: false,
                    isRestricted: false
                )
            ])
        )
        XCTAssertEqual(transferResult, .succeeded)
        XCTAssertEqual(http.requests[1].httpMethod, "GET")
        XCTAssertEqual(http.requests[1].url?.absoluteString, "https://api.spotify.com/v1/me/player/devices")
        XCTAssertEqual(http.requests[2].httpMethod, "PUT")
        XCTAssertEqual(http.requests[2].url?.absoluteString, "https://api.spotify.com/v1/me/player")
        let transferPayload = try? JSONSerialization.jsonObject(with: http.requests[2].httpBody ?? Data()) as? [String: Any]
        XCTAssertEqual(transferPayload?["device_ids"] as? [String], ["mac-desktop-42"])
        XCTAssertEqual(transferPayload?["play"] as? Bool, false)
    }

    func testSetRepeatModeSendsExactStateAndDeviceIDAndClassifiesErrors() async {
        let provider = StubTokenProvider()
        let http = FakeHTTPClient()
        http.responses = [
            (Data(), response(204)),
            (Data(), response(204)),
            (Data(), response(204)),
            (Data(#"{"error":{"status":403,"message":"Player command failed: Premium required","reason":"PREMIUM_REQUIRED"}}"#.utf8), response(403)),
            (Data(#"{"error":{"status":403,"message":"Insufficient client scope"}}"#.utf8), response(403)),
            (Data(#"{"error":{"status":403,"message":"Player command failed: Restriction violated","reason":"RESTRICTED_DEVICE"}}"#.utf8), response(403)),
            (Data(#"{"error":{"status":404,"message":"No active device"}}"#.utf8), response(404))
        ]
        let api = SpotifyLibraryAPI(tokenProvider: provider, httpClient: http)

        let setAll = await api.setRepeatMode(.all, deviceID: "mac-1")
        let setOne = await api.setRepeatMode(.one)
        let setOff = await api.setRepeatMode(.off, deviceID: "mac-1")
        let premium = await api.setRepeatMode(.one)
        let scope = await api.setRepeatMode(.one)
        let restricted = await api.setRepeatMode(.one)
        let noDevice = await api.setRepeatMode(.all)

        XCTAssertEqual(setAll, .succeeded)
        XCTAssertEqual(setOne, .succeeded)
        XCTAssertEqual(setOff, .succeeded)
        XCTAssertEqual(premium, .premiumRequired)
        XCTAssertEqual(scope, .insufficientScope)
        XCTAssertEqual(restricted, .forbidden)
        XCTAssertEqual(noDevice, .noActiveDevice)

        XCTAssertEqual(http.requests[0].httpMethod, "PUT")
        XCTAssertEqual(http.requests[0].url?.absoluteString, "https://api.spotify.com/v1/me/player/repeat?state=context&device_id=mac-1")
        XCTAssertEqual(http.requests[1].url?.absoluteString, "https://api.spotify.com/v1/me/player/repeat?state=track")
        XCTAssertEqual(http.requests[2].url?.absoluteString, "https://api.spotify.com/v1/me/player/repeat?state=off&device_id=mac-1")
    }

    func testShared429BackoffBlocksSubsequentPlaybackWriteUntilDeadline() async {
        let provider = StubTokenProvider()
        let http = FakeHTTPClient()
        http.responses = [
            (Data(), response(429, headers: ["Retry-After": "600"])),
            (Data(), response(204))
        ]
        var now = Date(timeIntervalSince1970: 1_000)
        let api = SpotifyLibraryAPI(tokenProvider: provider, httpClient: http, nowProvider: { now })

        let readResult = await api.playbackState()
        XCTAssertEqual(readResult, .unavailable)
        XCTAssertEqual(http.requests.count, 1)

        // Immediately attempting a PUT during the 600s backoff must not hit the network.
        let blockedWrite = await api.setRepeatMode(.one)
        XCTAssertEqual(blockedWrite, .unavailable)
        XCTAssertEqual(http.requests.count, 1, "Backoff window must suppress subsequent playback calls")

        // Once the backoff window elapses, requests proceed again.
        now = now.addingTimeInterval(601)
        let allowedWrite = await api.setRepeatMode(.one)
        XCTAssertEqual(allowedWrite, .succeeded)
        XCTAssertEqual(http.requests.count, 2)
    }

    func testUnrelated403DoesNotSetReconnectAndRefreshPreservesConfirmedScopeRejection() async {
        let metadata = InMemorySpotifyAuthMetadataStore(
            clientID: "test-client-id",
            tokenExpiration: Date().timeIntervalSince1970 + 3600,
            grantedScopes: SpotifyOAuthService.scopes
        )
        let store = FakeTokenStore()
        store.storage[.accessToken] = "valid-access"
        store.storage[.refreshToken] = "valid-refresh"

        let http = FakeHTTPClient()
        http.responses = [
            // Generic 403 on read -> .forbidden, must NOT flag reconnect.
            (Data(#"{"error":{"status":403,"message":"Restriction violated"}}"#.utf8), response(403)),
            // Genuine insufficient-scope 403 -> flags reconnect.
            (Data(#"{"error":{"status":403,"message":"Insufficient client scope"}}"#.utf8), response(403)),
            // Unrelated token refresh returning scope string still must NOT clear the flag.
            (Data(#"{"access_token":"refreshed","refresh_token":"refreshed-r","expires_in":3600,"scope":"user-library-read user-library-modify user-read-playback-state user-modify-playback-state"}"#.utf8), response(200)),
            (Data("[true]".utf8), response(200))
        ]
        let manager = SpotifyLibraryManager(
            tokenStore: store,
            httpClient: http,
            authSession: NoopAuthSession(),
            metadataStore: metadata
        )

        let generic = await manager.playbackState()
        XCTAssertEqual(generic, .forbidden)
        XCTAssertFalse(manager.needsReconnectForPlaybackScopes)
        XCTAssertTrue(manager.canUsePlaybackAPI)

        let scopeRejected = await manager.playbackState()
        XCTAssertEqual(scopeRejected, .insufficientScope)
        XCTAssertTrue(manager.needsReconnectForPlaybackScopes)

        // Force a background token refresh via a library call.
        metadata.tokenExpiration = 0
        let saved = await manager.isTrackSaved(trackID: "abc")
        XCTAssertEqual(saved, true)
        XCTAssertTrue(
            manager.needsReconnectForPlaybackScopes,
            "An ordinary token refresh must not clear a confirmed scope rejection"
        )
    }

    // MARK: - SpotifyController repeat transitions & fallback

    @MainActor
    private final class FakeSpotifyRepeatController: SpotifyRepeatControlling {
        static let defaultTrackURI = "spotify:track:1111111111111111111111"
        static let defaultDeviceID = "mac-device-1"

        var currentSessionGeneration: UInt64 = 0
        var canUsePlaybackAPI: Bool
        var readResult: SpotifyPlaybackReadResult = .snapshot(
            SpotifyPlaybackSnapshot(
                repeatMode: .off,
                trackURI: FakeSpotifyRepeatController.defaultTrackURI,
                deviceID: FakeSpotifyRepeatController.defaultDeviceID
            )
        )
        var devicesResult: SpotifyPlaybackDevicesResult = .unavailable
        var transferResult: SpotifyPlaybackWriteResult = .unavailable
        var writeResults: [SpotifyPlaybackWriteResult] = []
        var defaultWriteResult: SpotifyPlaybackWriteResult = .succeeded
        var readCount = 0
        var devicesCount = 0
        var transferCalls: [(deviceID: String, play: Bool)] = []
        var writtenCalls: [(mode: RepeatMode, deviceID: String?)] = []
        var writtenSessionGenerations: [UInt64?] = []
        var writtenModes: [RepeatMode] { writtenCalls.map(\.mode) }
        var readHandler: (() async -> SpotifyPlaybackReadResult)?
        var writeHandler: ((RepeatMode, String?) async -> SpotifyPlaybackWriteResult)?

        init(canUsePlaybackAPI: Bool = true) {
            self.canUsePlaybackAPI = canUsePlaybackAPI
        }

        func playbackState(expectedSessionGeneration: UInt64?) async -> SpotifyPlaybackReadResult {
            if let expectedSessionGeneration, expectedSessionGeneration != currentSessionGeneration {
                return .unavailable
            }
            readCount += 1
            if let readHandler {
                return await readHandler()
            }
            return readResult
        }

        func availableDevices(expectedSessionGeneration: UInt64?) async -> SpotifyPlaybackDevicesResult {
            if let expectedSessionGeneration, expectedSessionGeneration != currentSessionGeneration {
                return .unavailable
            }
            devicesCount += 1
            return devicesResult
        }

        func transferPlayback(
            to deviceID: String,
            play: Bool,
            expectedSessionGeneration: UInt64?
        ) async -> SpotifyPlaybackWriteResult {
            if let expectedSessionGeneration, expectedSessionGeneration != currentSessionGeneration {
                return .unavailable
            }
            transferCalls.append((deviceID, play))
            return transferResult
        }

        func setRepeatMode(
            _ mode: RepeatMode,
            deviceID: String?,
            expectedSessionGeneration: UInt64?
        ) async -> SpotifyPlaybackWriteResult {
            if let expectedSessionGeneration, expectedSessionGeneration != currentSessionGeneration {
                return .unavailable
            }
            writtenCalls.append((mode, deviceID))
            writtenSessionGenerations.append(expectedSessionGeneration)
            if let writeHandler {
                return await writeHandler(mode, deviceID)
            }
            if !writeResults.isEmpty {
                return writeResults.removeFirst()
            }
            return defaultWriteResult
        }
    }

    private func makeAppleScriptDescriptor(
        isRepeating: Bool,
        isShuffled: Bool = false,
        trackURI: String = "spotify:track:1111111111111111111111"
    ) -> NSAppleEventDescriptor {
        let trackID = trackURI.replacingOccurrences(of: "spotify:track:", with: "")
        let list = NSAppleEventDescriptor.list()
        list.insert(NSAppleEventDescriptor(boolean: true), at: 1)
        list.insert(NSAppleEventDescriptor(string: "Track Name"), at: 2)
        list.insert(NSAppleEventDescriptor(string: "Artist Name"), at: 3)
        list.insert(NSAppleEventDescriptor(string: "Album Name"), at: 4)
        list.insert(NSAppleEventDescriptor(double: 12.0), at: 5)
        list.insert(NSAppleEventDescriptor(double: 180_000.0), at: 6)
        list.insert(NSAppleEventDescriptor(boolean: isShuffled), at: 7)
        list.insert(NSAppleEventDescriptor(boolean: isRepeating), at: 8)
        list.insert(NSAppleEventDescriptor(string: ""), at: 9)
        list.insert(NSAppleEventDescriptor(string: trackURI), at: 10)
        list.insert(NSAppleEventDescriptor(string: "https://open.spotify.com/track/\(trackID)"), at: 11)
        return list
    }

    private func makeSpotifyController(
        repeatController: FakeSpotifyRepeatController,
        debounce: Duration = .zero,
        syncInterval: TimeInterval = 0,
        holdDuration: TimeInterval = 3.0,
        commandExecutor: @escaping (String) async -> Void = { _ in },
        playbackInfoFetcher: @escaping () async throws -> NSAppleEventDescriptor? = { nil }
    ) -> SpotifyController {
        SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: debounce,
            repeatStateSyncInterval: syncInterval,
            optimisticRepeatHoldDuration: holdDuration,
            startsObservers: false,
            commandExecutor: commandExecutor,
            playbackInfoFetcher: playbackInfoFetcher,
            repeatController: repeatController
        )
    }

    func testToggleRepeatCyclesOffAllOneOffViaWebAPI() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        let recorder = SpotifyPlaybackRecorder()
        let controller = makeSpotifyController(
            repeatController: repeatController,
            commandExecutor: { await recorder.record($0) }
        )

        var observedModes: [RepeatMode] = []
        let cancellable = controller.playbackStatePublisher
            .map(\.repeatMode)
            .removeDuplicates()
            .sink { observedModes.append($0) }
        defer { cancellable.cancel() }

        await controller.toggleRepeat()
        await controller.toggleRepeat()
        await controller.toggleRepeat()

        XCTAssertEqual(observedModes, [.off, .all, .one, .off])
        XCTAssertEqual(repeatController.writtenModes, [.all, .one, .off])
        let commands = await recorder.snapshot()
        XCTAssertTrue(commands.isEmpty, "Signed-in Web API repeat must not invoke AppleScript fallback")
    }

    func testRapidRepeatClicksCoalesceIntoSingleWebAPIWrite() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        let controller = makeSpotifyController(
            repeatController: repeatController,
            debounce: .milliseconds(25)
        )

        var observedModes: [RepeatMode] = []
        let cancellable = controller.playbackStatePublisher
            .map(\.repeatMode)
            .removeDuplicates()
            .sink { observedModes.append($0) }
        defer { cancellable.cancel() }

        let firstClick = Task { await controller.toggleRepeat() }
        try? await Task.sleep(for: .milliseconds(5))
        let secondClick = Task { await controller.toggleRepeat() }
        await firstClick.value
        await secondClick.value

        XCTAssertEqual(observedModes, [.off, .all, .one], "UI should transition smoothly through both states immediately")
        XCTAssertEqual(repeatController.writtenModes, [.one], "Rapid clicks should coalesce into one PUT for the final mode")
    }

    func testSecondClickWhileFirstWriteIsInFlightSerializesWritesAndEndsOnFinalMode() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        var inFlightWrites = 0
        var maxConcurrentWrites = 0
        var firstWriteStarted: CheckedContinuation<Void, Never>?
        var releaseFirstWrite: CheckedContinuation<SpotifyPlaybackWriteResult, Never>?

        repeatController.writeHandler = { mode, _ in
            inFlightWrites += 1
            maxConcurrentWrites = max(maxConcurrentWrites, inFlightWrites)
            defer { inFlightWrites -= 1 }

            if mode == .all {
                firstWriteStarted?.resume()
                firstWriteStarted = nil
                return await withCheckedContinuation { continuation in
                    releaseFirstWrite = continuation
                }
            }
            return .succeeded
        }

        let controller = makeSpotifyController(repeatController: repeatController)

        var latestMode: RepeatMode = .off
        let cancellable = controller.playbackStatePublisher
            .map(\.repeatMode)
            .sink { latestMode = $0 }
        defer { cancellable.cancel() }

        let firstStarted = Task {
            await withCheckedContinuation { continuation in
                firstWriteStarted = continuation
            }
        }
        let click1 = Task { await controller.toggleRepeat() }
        await firstStarted.value

        // Click 2 arrives AFTER PUT .all is already in flight.
        let click2 = Task { await controller.toggleRepeat() }
        try? await Task.sleep(for: .milliseconds(10))
        XCTAssertEqual(latestMode, .one, "UI must advance optimistically while first PUT is still in flight")
        XCTAssertEqual(repeatController.writtenModes, [.all], "Second PUT must wait for the first PUT to finish")

        // Finish first PUT; worker should immediately send .one next.
        releaseFirstWrite?.resume(returning: .succeeded)
        await click1.value
        await click2.value

        XCTAssertEqual(maxConcurrentWrites, 1, "PUT writes must be strictly serialized")
        XCTAssertEqual(repeatController.writtenModes, [.all, .one])
        XCTAssertEqual(latestMode, .one)
    }

    func testSlowWriteSucceedingAfterHoldWindowStillConfirmsTargetMode() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        var writeStarted: CheckedContinuation<Void, Never>?
        var releaseWrite: CheckedContinuation<SpotifyPlaybackWriteResult, Never>?

        repeatController.writeHandler = { _, _ in
            writeStarted?.resume()
            writeStarted = nil
            return await withCheckedContinuation { continuation in
                releaseWrite = continuation
            }
        }

        let controller = makeSpotifyController(
            repeatController: repeatController,
            syncInterval: 60,
            holdDuration: 0.02, // tiny hold window to verify in-flight writes never expire early
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: false)
            }
        )

        var latestMode: RepeatMode = .off
        let cancellable = controller.playbackStatePublisher
            .map(\.repeatMode)
            .sink { latestMode = $0 }
        defer { cancellable.cancel() }

        let started = Task {
            await withCheckedContinuation { continuation in
                writeStarted = continuation
            }
        }
        let clickTask = Task { await controller.toggleRepeat() }
        await started.value

        // Wait longer than optimisticRepeatHoldDuration and process a stale AppleScript refresh.
        try? await Task.sleep(for: .milliseconds(35))
        await controller.updatePlaybackInfo()
        XCTAssertEqual(latestMode, .all, "An in-flight write must not lose its optimistic UI state before completing")

        releaseWrite?.resume(returning: .succeeded)
        await clickTask.value
        XCTAssertEqual(latestMode, .all)
    }

    func testUnmatchedOrDeviceLessPlaybackSessionFallsBackToAppleScript() async {
        let cases: [(label: String, snapshot: SpotifyPlaybackSnapshot)] = [
            (
                "mismatched track URI",
                SpotifyPlaybackSnapshot(
                    repeatMode: .one,
                    trackURI: "spotify:track:2222222222222222222222",
                    deviceID: "other-account-device"
                )
            ),
            (
                "matching track with nil device_id",
                SpotifyPlaybackSnapshot(
                    repeatMode: .off,
                    trackURI: FakeSpotifyRepeatController.defaultTrackURI,
                    deviceID: nil,
                    isDeviceRestricted: false
                )
            )
        ]

        for testCase in cases {
            let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
            repeatController.readResult = .snapshot(testCase.snapshot)
            var appleScriptRepeating = false
            let recorder = SpotifyPlaybackRecorder()

            let controller = makeSpotifyController(
                repeatController: repeatController,
                commandExecutor: { command in
                    await recorder.record(command)
                    if command == "set repeating to true" { appleScriptRepeating = true }
                    if command == "set repeating to false" { appleScriptRepeating = false }
                },
                playbackInfoFetcher: { [self] in
                    self.makeAppleScriptDescriptor(
                        isRepeating: appleScriptRepeating,
                        trackURI: FakeSpotifyRepeatController.defaultTrackURI
                    )
                }
            )

            var latestMode: RepeatMode = .off
            let cancellable = controller.playbackStatePublisher
                .map(\.repeatMode)
                .sink { latestMode = $0 }

            await controller.updatePlaybackInfo()
            await controller.toggleRepeat()
            cancellable.cancel()

            XCTAssertTrue(
                repeatController.writtenCalls.isEmpty,
                "Must never send PUT for \(testCase.label)"
            )
            XCTAssertEqual(latestMode, .all, "Fallback should update repeat state for \(testCase.label)")
            let commands = await recorder.snapshot()
            XCTAssertEqual(commands, ["set repeating to true"], "Unexpected AppleScript fallback for \(testCase.label)")
        }
    }

    func testOlderAppleScriptSnapshotFinishingLastCannotUndoConfirmedOff() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        repeatController.readResult = .snapshot(
            SpotifyPlaybackSnapshot(
                repeatMode: .one,
                trackURI: FakeSpotifyRepeatController.defaultTrackURI,
                deviceID: FakeSpotifyRepeatController.defaultDeviceID
            )
        )

        var fetchCallNumber = 0
        var olderFetchStarted: CheckedContinuation<Void, Never>?
        var releaseOlderFetch: CheckedContinuation<NSAppleEventDescriptor?, Never>?

        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            repeatStateSyncInterval: 0,
            optimisticRepeatHoldDuration: 5.0,
            startsObservers: false,
            commandExecutor: { _ in },
            playbackInfoFetcher: { [self] in
                fetchCallNumber += 1
                switch fetchCallNumber {
                case 1:
                    return self.makeAppleScriptDescriptor(isRepeating: true)
                case 2:
                    olderFetchStarted?.resume()
                    olderFetchStarted = nil
                    return await withCheckedContinuation { continuation in
                        releaseOlderFetch = continuation
                    }
                default:
                    return self.makeAppleScriptDescriptor(isRepeating: false)
                }
            },
            repeatController: repeatController
        )

        var latestMode: RepeatMode = .off
        let cancellable = controller.playbackStatePublisher
            .map(\.repeatMode)
            .sink { latestMode = $0 }
        defer { cancellable.cancel() }

        // Initial state: Repeat One.
        await controller.updatePlaybackInfo()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(latestMode, .one)

        // Toggle .one -> .off (confirmed by Web API).
        await controller.toggleRepeat()
        XCTAssertEqual(latestMode, .off)

        // Fetch #2 starts (will slowly return stale repeating=true).
        let started = Task {
            await withCheckedContinuation { continuation in
                olderFetchStarted = continuation
            }
        }
        let olderRefresh = Task { await controller.updatePlaybackInfo() }
        await started.value

        // Fetch #3 starts AFTER fetch #2 and finishes FIRST with repeating=false, clearing the hold.
        await controller.updatePlaybackInfo()
        XCTAssertEqual(latestMode, .off)

        // Now older fetch #2 finally resolves with repeating=true; it must be discarded.
        releaseOlderFetch?.resume(returning: makeAppleScriptDescriptor(isRepeating: true))
        await olderRefresh.value

        XCTAssertEqual(latestMode, .off, "Older AppleScript snapshot finishing last must not undo confirmed Off")
    }

    func testInFlightReadIsReusedAndProvisionalStartupClickResolvesRepeatOneToOff() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        var readStarted: CheckedContinuation<Void, Never>?
        var releaseRead: CheckedContinuation<SpotifyPlaybackReadResult, Never>?

        repeatController.readHandler = {
            readStarted?.resume()
            readStarted = nil
            return await withCheckedContinuation { continuation in
                releaseRead = continuation
            }
        }

        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            repeatStateSyncInterval: 0,
            startsObservers: false,
            commandExecutor: { _ in },
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: true)
            },
            repeatController: repeatController
        )

        var latestMode: RepeatMode = .off
        let cancellable = controller.playbackStatePublisher
            .map(\.repeatMode)
            .sink { latestMode = $0 }
        defer { cancellable.cancel() }

        let started = Task {
            await withCheckedContinuation { continuation in
                readStarted = continuation
            }
        }

        // Startup AppleScript reports repeating=true (provisional .all) and launches GET /me/player.
        await controller.updatePlaybackInfo()
        await started.value
        XCTAssertEqual(latestMode, .all)
        XCTAssertEqual(repeatController.readCount, 1)

        // A second playback update arrives while GET is in flight — must reuse it, not restart.
        await controller.updatePlaybackInfo()
        XCTAssertEqual(repeatController.readCount, 1, "Must not cancel and restart an already in-flight GET")

        // User clicks Repeat BEFORE startup GET resolves!
        let clickTask = Task { await controller.toggleRepeat() }
        try? await Task.sleep(for: .milliseconds(15))

        // Startup GET resolves: Spotify was ALREADY in Repeat 1 (.one).
        // Therefore the user's single click should transition to .off, NOT resend .one!
        releaseRead?.resume(returning: .snapshot(
            SpotifyPlaybackSnapshot(
                repeatMode: .one,
                trackURI: FakeSpotifyRepeatController.defaultTrackURI,
                deviceID: FakeSpotifyRepeatController.defaultDeviceID
            )
        ))
        await clickTask.value

        XCTAssertEqual(repeatController.readCount, 1, "Write preflight should reuse the in-flight startup GET")
        XCTAssertEqual(repeatController.writtenModes, [.off])
        XCTAssertEqual(latestMode, .off)
    }

    func test404FallbackWithFailingAppleScriptRefreshDoesNotStayStuckOnRepeatOne() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        repeatController.writeResults = [.succeeded, .noActiveDevice]
        let recorder = SpotifyPlaybackRecorder()

        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            repeatStateSyncInterval: 60,
            startsObservers: false,
            commandExecutor: { await recorder.record($0) },
            playbackInfoFetcher: { nil }, // simulate failing local AppleScript refresh
            repeatController: repeatController
        )

        var latestMode: RepeatMode = .off
        let cancellable = controller.playbackStatePublisher
            .map(\.repeatMode)
            .sink { latestMode = $0 }
        defer { cancellable.cancel() }

        // Click 1: .off -> .all succeeds via Web API.
        await controller.toggleRepeat()
        XCTAssertEqual(latestMode, .all)

        // Click 2: .all -> .one gets 404 NO_ACTIVE_DEVICE; fallback runs AppleScript
        // "set repeating to false", and even though playbackInfoFetcher returns nil,
        // UI must settle to .off rather than staying stuck on .one.
        await controller.toggleRepeat()
        XCTAssertEqual(latestMode, .off)
        let commands = await recorder.snapshot()
        XCTAssertEqual(commands, ["set repeating to false"])
    }

    func testUpdatePlaybackInfoSyncsRepeatOneAndDoesNotDowngradeToAll() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        repeatController.readResult = .snapshot(
            SpotifyPlaybackSnapshot(
                repeatMode: .one,
                trackURI: FakeSpotifyRepeatController.defaultTrackURI,
                deviceID: FakeSpotifyRepeatController.defaultDeviceID
            )
        )
        var appleScriptRepeating = true

        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            repeatStateSyncInterval: 0,
            startsObservers: false,
            commandExecutor: { _ in },
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: appleScriptRepeating)
            },
            repeatController: repeatController
        )

        var latestMode: RepeatMode = .off
        var modeHistory: [RepeatMode] = []
        let cancellable = controller.playbackStatePublisher
            .map(\.repeatMode)
            .sink { mode in
                latestMode = mode
                if modeHistory.last != mode {
                    modeHistory.append(mode)
                }
            }
        defer { cancellable.cancel() }

        await controller.updatePlaybackInfo()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(latestMode, .one)
        XCTAssertEqual(repeatController.readCount, 1)

        // A subsequent AppleScript notification still reports repeating = true;
        // it must not flash back to .all.
        modeHistory.removeAll()
        await controller.updatePlaybackInfo()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(latestMode, .one)
        XCTAssertFalse(modeHistory.contains(.all), "AppleScript repeating=true must not downgrade .one to .all")

        // Turning repeat off in Spotify reports repeating = false; UI should
        // flip to .off immediately without spending another GET /me/player call.
        let readsBeforeOff = repeatController.readCount
        appleScriptRepeating = false
        await controller.updatePlaybackInfo()
        XCTAssertEqual(latestMode, .off)
        XCTAssertEqual(repeatController.readCount, readsBeforeOff)
    }

    func testOptimisticRepeatHoldIgnoresStaleAppleScriptWhileTurningOff() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        repeatController.readResult = .snapshot(
            SpotifyPlaybackSnapshot(
                repeatMode: .one,
                trackURI: FakeSpotifyRepeatController.defaultTrackURI,
                deviceID: FakeSpotifyRepeatController.defaultDeviceID
            )
        )
        var appleScriptRepeating = true

        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            repeatStateSyncInterval: 0,
            optimisticRepeatHoldDuration: 5.0,
            startsObservers: false,
            commandExecutor: { _ in },
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: appleScriptRepeating)
            },
            repeatController: repeatController
        )

        var latestMode: RepeatMode = .off
        let cancellable = controller.playbackStatePublisher
            .map(\.repeatMode)
            .sink { latestMode = $0 }
        defer { cancellable.cancel() }

        await controller.updatePlaybackInfo()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(latestMode, .one)

        // Click repeat to move .one -> .off via Web API.
        await controller.toggleRepeat()
        XCTAssertEqual(latestMode, .off)

        // Stale AppleScript event arrives before desktop Spotify applies the off state.
        await controller.updatePlaybackInfo()
        XCTAssertEqual(latestMode, .off, "Hold window must prevent stale AppleScript repeating=true from flickering back")

        // Once desktop catches up with repeating = false, state stays .off.
        appleScriptRepeating = false
        await controller.updatePlaybackInfo()
        XCTAssertEqual(latestMode, .off)
    }

    func testToggleRepeatFallsBackToAppleScriptWhenSignedOut() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: false)
        let recorder = SpotifyPlaybackRecorder()
        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            startsObservers: false,
            commandExecutor: { await recorder.record("command:\($0)") },
            playbackInfoFetcher: {
                await recorder.record("refresh")
                return nil
            },
            repeatController: repeatController
        )

        await controller.toggleRepeat()

        let events = await recorder.snapshot()
        XCTAssertEqual(events, ["command:set repeating to not repeating", "refresh"])
        XCTAssertTrue(repeatController.writtenModes.isEmpty)
    }

    func testToggleRepeatFallsBackToAppleScriptOnPremiumRequiredAndCachesFallback() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        repeatController.writeResults = [.premiumRequired]
        var appleScriptRepeating = false
        let recorder = SpotifyPlaybackRecorder()

        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            repeatStateSyncInterval: 60,
            startsObservers: false,
            commandExecutor: { command in
                await recorder.record(command)
                if command == "set repeating to true" {
                    appleScriptRepeating = true
                } else if command == "set repeating to false" {
                    appleScriptRepeating = false
                } else if command == "set repeating to not repeating" {
                    appleScriptRepeating.toggle()
                }
            },
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: appleScriptRepeating)
            },
            repeatController: repeatController
        )

        var latestMode: RepeatMode = .off
        let cancellable = controller.playbackStatePublisher
            .map(\.repeatMode)
            .sink { latestMode = $0 }
        defer { cancellable.cancel() }

        // First click tries Web API, gets .premiumRequired, falls back to AppleScript ON.
        await controller.toggleRepeat()
        XCTAssertEqual(latestMode, .all)
        XCTAssertEqual(repeatController.writtenModes, [.all])

        // Second click uses cached AppleScript fallback directly (no extra 403 write).
        await controller.toggleRepeat()
        XCTAssertEqual(latestMode, .off)
        XCTAssertEqual(repeatController.writtenModes, [.all])

        let commands = await recorder.snapshot()
        XCTAssertEqual(commands, ["set repeating to true", "set repeating to not repeating"])
    }

    func testStaleCloudOffDoesNotOverwriteLocalAppleScriptRepeating() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        repeatController.readResult = .snapshot(
            SpotifyPlaybackSnapshot(
                repeatMode: .off,
                trackURI: FakeSpotifyRepeatController.defaultTrackURI,
                deviceID: FakeSpotifyRepeatController.defaultDeviceID
            )
        )

        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            repeatStateSyncInterval: 0,
            startsObservers: false,
            commandExecutor: { _ in },
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: true)
            },
            repeatController: repeatController
        )

        var latestMode: RepeatMode = .off
        let cancellable = controller.playbackStatePublisher
            .map(\.repeatMode)
            .sink { latestMode = $0 }
        defer { cancellable.cancel() }

        await controller.updatePlaybackInfo()
        try? await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(repeatController.readCount, 1)
        XCTAssertEqual(latestMode, .all, "A lagging cloud 'off' must not override local AppleScript repeating = true")
    }

    // MARK: - Follow-up review regression tests

    func testRefreshDuringReplacementAuthorizeCannotOverwriteNewAccount() async throws {
        let metadata = InMemorySpotifyAuthMetadataStore(
            clientID: "test-client-id",
            tokenExpiration: 0
        )
        let store = FakeTokenStore()
        store.storage[.accessToken] = "account-a-access"
        store.storage[.refreshToken] = "account-a-refresh"

        let http = GatedHTTPClient()
        let service = SpotifyOAuthService(
            tokenStore: store,
            httpClient: http,
            authSession: CapturingAuthSession(),
            metadataStore: metadata
        )

        // Start connecting account B; pauses on B's authorization_code token exchange.
        let authBTask = Task { try await service.authorize(clientID: "test-client-id") }
        let exchangeRequest = await http.waitForNextRequest()
        XCTAssertEqual(exchangeRequest.url?.absoluteString, "https://accounts.spotify.com/api/token")

        // While B's exchange is suspended, attempt a token refresh of A's token.
        let refreshResult = await service.validAccessToken(forceRefresh: true)
        XCTAssertNil(refreshResult, "Old account A must not start a refresh under replacement account B's generation")

        // Resolve B's exchange.
        let bTokenJSON = """
        {
          "access_token": "account-b-access",
          "refresh_token": "account-b-refresh",
          "expires_in": 3600,
          "scope": "user-library-read user-library-modify user-read-playback-state user-modify-playback-state"
        }
        """
        http.resolveNext(data: Data(bTokenJSON.utf8), response: response(200))
        try await authBTask.value

        XCTAssertEqual(store.storage[.accessToken], "account-b-access")
        XCTAssertEqual(store.storage[.refreshToken], "account-b-refresh")
    }

    func testFailed401PutIsNotRetriedUnderReplacementAccount() async {
        let provider = StubTokenProvider()
        provider.currentSessionGeneration = 1
        provider.token = "account-a-token"

        let http = GatedHTTPClient()
        let api = SpotifyLibraryAPI(tokenProvider: provider, httpClient: http)

        let putTask = Task { await api.setRepeatMode(.one) }
        let firstRequest = await http.waitForNextRequest()
        XCTAssertEqual(firstRequest.value(forHTTPHeaderField: "Authorization"), "Bearer account-a-token")

        // Disconnect A and connect B while A's PUT is in flight.
        provider.currentSessionGeneration = 2
        provider.token = "account-b-token"

        // A's PUT returns 401; must NOT refresh B or retry under B!
        http.resolveNext(data: Data(), response: response(401))

        let result = await putTask.value
        XCTAssertEqual(result, .unavailable)
        XCTAssertEqual(provider.forceRefreshCount, 0, "401 from old session must not trigger refresh on replacement account")
    }

    func testFollowUpWriteReverifiesDeviceAfterTrackChange() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        var currentTrackURI = "spotify:track:1111111111111111111111"
        var firstWriteStarted: CheckedContinuation<Void, Never>?
        var releaseFirstWrite: CheckedContinuation<SpotifyPlaybackWriteResult, Never>?

        repeatController.readHandler = {
            if currentTrackURI == "spotify:track:1111111111111111111111" {
                return .snapshot(SpotifyPlaybackSnapshot(
                    repeatMode: .off,
                    trackURI: currentTrackURI,
                    deviceID: "device-A"
                ))
            }
            return .snapshot(SpotifyPlaybackSnapshot(
                repeatMode: .all,
                trackURI: currentTrackURI,
                deviceID: "device-B"
            ))
        }
        repeatController.writeHandler = { mode, _ in
            if mode == .all {
                firstWriteStarted?.resume()
                firstWriteStarted = nil
                return await withCheckedContinuation { continuation in
                    releaseFirstWrite = continuation
                }
            }
            return .succeeded
        }

        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            repeatStateSyncInterval: 0,
            startsObservers: false,
            commandExecutor: { _ in },
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: false, trackURI: currentTrackURI)
            },
            repeatController: repeatController
        )

        await controller.updatePlaybackInfo()

        let started = Task {
            await withCheckedContinuation { continuation in
                firstWriteStarted = continuation
            }
        }
        let click1 = Task { await controller.toggleRepeat() }
        await started.value

        // Track changes to track B while PUT #1 is in flight, then user clicks again.
        currentTrackURI = "spotify:track:2222222222222222222222"
        await controller.updatePlaybackInfo()
        let click2 = Task { await controller.toggleRepeat() }
        try? await Task.sleep(for: .milliseconds(15))

        releaseFirstWrite?.resume(returning: .succeeded)
        await click1.value
        await click2.value

        XCTAssertEqual(repeatController.writtenCalls.count, 2)
        XCTAssertEqual(repeatController.writtenCalls[0].deviceID, "device-A")
        XCTAssertEqual(repeatController.writtenCalls[1].deviceID, "device-B", "Follow-up write must re-verify device_id after track change")
    }

    func testBackgroundGetDoesNotMarkRestrictedDeviceVerifiedForWrites() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        repeatController.readResult = .snapshot(
            SpotifyPlaybackSnapshot(
                repeatMode: .one,
                trackURI: FakeSpotifyRepeatController.defaultTrackURI,
                deviceID: "restricted-speaker",
                isDeviceRestricted: true
            )
        )
        let recorder = SpotifyPlaybackRecorder()

        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            repeatStateSyncInterval: 0,
            startsObservers: false,
            commandExecutor: { await recorder.record($0) },
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: true)
            },
            repeatController: repeatController
        )

        await controller.updatePlaybackInfo()
        try? await Task.sleep(for: .milliseconds(30))

        // Background GET may display `.one`, but clicking Repeat must NOT send PUT
        // to the restricted device; it must fall back to local AppleScript.
        await controller.toggleRepeat()
        XCTAssertTrue(repeatController.writtenCalls.isEmpty, "Must never write to a restricted device")
        let commands = await recorder.snapshot()
        XCTAssertEqual(commands, ["set repeating to false"])
    }

    func testRollbackPreservesConfirmedModeAcrossStaleAppleScriptReconciliation() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        repeatController.writeResults = [.succeeded, .unavailable]
        // Simulate offline reconciliation read failing as well, while desktop AppleScript
        // still reports stale repeating=false.
        repeatController.readResult = .unavailable

        let controller = makeSpotifyController(
            repeatController: repeatController,
            syncInterval: 60,
            holdDuration: 5.0,
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: false)
            }
        )

        var observedModes: [RepeatMode] = []
        let cancellable = controller.playbackStatePublisher
            .map(\.repeatMode)
            .removeDuplicates()
            .sink { observedModes.append($0) }
        defer { cancellable.cancel() }

        // Click 1 (.off -> .all) succeeds.
        await controller.toggleRepeat()
        XCTAssertEqual(observedModes, [.off, .all])

        // Click 2 (.all -> .one) fails with .unavailable while AppleScript still reports false.
        // Must revert directly to confirmed .all without dipping to .off.
        await controller.toggleRepeat()
        XCTAssertEqual(
            observedModes,
            [.off, .all, .one, .all],
            "Rollback must restore confirmed .all and keep it across stale AppleScript repeating=false"
        )
    }

    func testInsufficientScopeObserverDoesNotSwallowPendingClick() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        let recorder = SpotifyPlaybackRecorder()
        var appleScriptRepeating = false
        weak var controllerRef: SpotifyController?

        repeatController.readHandler = {
            // Simulate SpotifyLibraryManager flipping needsReconnect and delivering
            // the observer callback BEFORE preflight handles `.insufficientScope`.
            repeatController.canUsePlaybackAPI = false
            controllerRef?.handleWebAPIAuthStateChange(isAuthenticated: true, needsReconnect: true)
            return .insufficientScope
        }

        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            repeatStateSyncInterval: 0,
            startsObservers: false,
            commandExecutor: { command in
                await recorder.record(command)
                if command == "set repeating to true" { appleScriptRepeating = true }
            },
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: appleScriptRepeating)
            },
            repeatController: repeatController
        )
        controllerRef = controller

        var latestMode: RepeatMode = .off
        let cancellable = controller.playbackStatePublisher
            .map(\.repeatMode)
            .sink { latestMode = $0 }
        defer { cancellable.cancel() }

        await controller.updatePlaybackInfo()
        await controller.toggleRepeat()

        let commands = await recorder.snapshot()
        XCTAssertEqual(commands, ["set repeating to true"], "Observer firing during preflight must not swallow the pending click")
        XCTAssertEqual(latestMode, .all)
    }

    func testStartupGetCompletingDuringDebounceIsReusedWithoutDuplicateGet() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        var readStarted: CheckedContinuation<Void, Never>?
        var releaseRead: CheckedContinuation<SpotifyPlaybackReadResult, Never>?

        repeatController.readHandler = {
            readStarted?.resume()
            readStarted = nil
            return await withCheckedContinuation { continuation in
                releaseRead = continuation
            }
        }

        let controller = makeSpotifyController(
            repeatController: repeatController,
            debounce: .milliseconds(25),
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: true)
            }
        )

        var latestMode: RepeatMode = .off
        let cancellable = controller.playbackStatePublisher
            .map(\.repeatMode)
            .sink { latestMode = $0 }
        defer { cancellable.cancel() }

        let started = Task {
            await withCheckedContinuation { continuation in
                readStarted = continuation
            }
        }
        await controller.updatePlaybackInfo()
        await started.value
        XCTAssertEqual(repeatController.readCount, 1)

        // Click Repeat while startup GET is in flight, then finish the GET DURING debounce.
        let clickTask = Task { await controller.toggleRepeat() }
        try? await Task.sleep(for: .milliseconds(5))
        releaseRead?.resume(returning: .snapshot(
            SpotifyPlaybackSnapshot(
                repeatMode: .one,
                trackURI: FakeSpotifyRepeatController.defaultTrackURI,
                deviceID: FakeSpotifyRepeatController.defaultDeviceID
            )
        ))
        await clickTask.value

        XCTAssertEqual(repeatController.readCount, 1, "GET finishing during write debounce must be reused without a duplicate GET")
        XCTAssertEqual(repeatController.writtenModes, [.off])
        XCTAssertEqual(latestMode, .off)
    }

    func testShortRetryAfterBlocksConcurrentLibraryRequestWhileSleeping() async {
        let provider = StubTokenProvider()
        let http = GatedHTTPClient()
        let now = Date(timeIntervalSince1970: 2_000)
        let api = SpotifyLibraryAPI(tokenProvider: provider, httpClient: http, nowProvider: { now })

        // Start a repeat PUT, return 429 Retry-After: 1 so it records the shared
        // backoff deadline and enters its sleep.
        let putTask = Task { await api.setRepeatMode(.one) }
        _ = await http.waitForNextRequest()
        http.resolveNext(data: Data(), response: response(429, headers: ["Retry-After": "1"]))
        await Task.yield()

        // While the PUT is sleeping its 1s backoff, a concurrent Liked Songs GET
        // must be blocked without hitting the network.
        let concurrentSaved = await api.isTrackSaved(trackID: "abc")
        XCTAssertNil(concurrentSaved, "Concurrent request must respect short Retry-After backoff while sleeping")

        // Cancel the sleeping retry so the test does not wait out a real 1s wall-clock sleep.
        putTask.cancel()
        let putResult = await putTask.value
        XCTAssertEqual(putResult, .unavailable)
    }

    // MARK: - Final re-check regression tests

    func testQueuedClickUnderAccountAIsNotDispatchedAfterAccountSwitchToB() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        repeatController.currentSessionGeneration = 1
        var firstWriteStarted: CheckedContinuation<Void, Never>?
        var releaseFirstWrite: CheckedContinuation<SpotifyPlaybackWriteResult, Never>?

        repeatController.writeHandler = { mode, _ in
            if mode == .all {
                firstWriteStarted?.resume()
                firstWriteStarted = nil
                return await withCheckedContinuation { continuation in
                    releaseFirstWrite = continuation
                }
            }
            return .succeeded
        }

        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            repeatStateSyncInterval: 0,
            startsObservers: false,
            commandExecutor: { _ in },
            playbackInfoFetcher: { nil },
            repeatController: repeatController
        )

        let started = Task {
            await withCheckedContinuation { continuation in
                firstWriteStarted = continuation
            }
        }
        let clickA1 = Task { await controller.toggleRepeat() }
        await started.value

        // Queue a second click under account A (sessionGeneration == 1).
        let clickA2 = Task { await controller.toggleRepeat() }
        try? await Task.sleep(for: .milliseconds(15))

        // Switch accounts to B (sessionGeneration == 2) before A's PUT resolves.
        repeatController.currentSessionGeneration = 2
        releaseFirstWrite?.resume(returning: .unavailable)
        await clickA1.value
        await clickA2.value

        XCTAssertEqual(
            repeatController.writtenModes,
            [.all],
            "Click queued under account A must not be dispatched under replacement account B"
        )
    }

    func testReconciliationConfirmingOneUpdatesHoldSoNextAppleScriptKeepsOne() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        repeatController.writeResults = [.succeeded, .unavailable]
        // Ambiguous transport drop on All -> One, but Spotify actually applied One.
        repeatController.readResult = .snapshot(
            SpotifyPlaybackSnapshot(
                repeatMode: .one,
                trackURI: FakeSpotifyRepeatController.defaultTrackURI,
                deviceID: FakeSpotifyRepeatController.defaultDeviceID
            )
        )

        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            repeatStateSyncInterval: 60,
            optimisticRepeatHoldDuration: 5.0,
            startsObservers: false,
            commandExecutor: { _ in },
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: true)
            },
            repeatController: repeatController
        )

        var latestMode: RepeatMode = .off
        let cancellable = controller.playbackStatePublisher
            .map(\.repeatMode)
            .sink { latestMode = $0 }
        defer { cancellable.cancel() }

        // Click 1: .off -> .all succeeds.
        await controller.toggleRepeat()
        XCTAssertEqual(latestMode, .all)

        // Click 2: .all -> .one returns .unavailable, reconciliation GET confirms .one.
        await controller.toggleRepeat()
        XCTAssertEqual(latestMode, .one)

        // Next AppleScript refresh arrives while hold is still active; must keep .one,
        // not restore the stale .all hold!
        await controller.updatePlaybackInfo()
        XCTAssertEqual(latestMode, .one, "Reconciliation confirming .one must update the hold target to .one")
    }

    func testScopeRejectionDuringDebounceWithoutTrackURIRoutesToAppleScriptFallback() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        let recorder = SpotifyPlaybackRecorder()

        let controller = makeSpotifyController(
            repeatController: repeatController,
            debounce: .milliseconds(25),
            commandExecutor: { await recorder.record($0) }
        )

        let clickTask = Task { await controller.toggleRepeat() }
        try? await Task.sleep(for: .milliseconds(5))
        // Simulate insufficient scope arriving during debounce (with no track URI displayed).
        repeatController.canUsePlaybackAPI = false
        await clickTask.value

        let commands = await recorder.snapshot()
        XCTAssertEqual(commands, ["set repeating to true"], "Dispatch-time scope loss must fall back to AppleScript instead of swallowing the click")
    }

    func testBufferedGetFromTrackAIsNotReusedAfterSwitchingToTrackB() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        var currentTrackURI = "spotify:track:1111111111111111111111"
        var readCallCount = 0
        var firstReadStarted: CheckedContinuation<Void, Never>?
        var releaseFirstRead: CheckedContinuation<SpotifyPlaybackReadResult, Never>?

        repeatController.readHandler = {
            readCallCount += 1
            if readCallCount == 1 {
                firstReadStarted?.resume()
                firstReadStarted = nil
                return await withCheckedContinuation { continuation in
                    releaseFirstRead = continuation
                }
            }
            return .snapshot(SpotifyPlaybackSnapshot(
                repeatMode: .all,
                trackURI: "spotify:track:2222222222222222222222",
                deviceID: "device-B"
            ))
        }

        let controller = makeSpotifyController(
            repeatController: repeatController,
            debounce: .milliseconds(25),
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: true, trackURI: currentTrackURI)
            }
        )

        let started = Task {
            await withCheckedContinuation { continuation in
                firstReadStarted = continuation
            }
        }
        // Start background GET for track A.
        await controller.updatePlaybackInfo()
        await started.value

        // Switch desktop to track B and click Repeat.
        currentTrackURI = "spotify:track:2222222222222222222222"
        await controller.updatePlaybackInfo()
        let clickTask = Task { await controller.toggleRepeat() }
        try? await Task.sleep(for: .milliseconds(5))

        // Track A's GET finishes during debounce; must NOT be labeled as track B.
        releaseFirstRead?.resume(returning: .snapshot(
            SpotifyPlaybackSnapshot(
                repeatMode: .all,
                trackURI: "spotify:track:1111111111111111111111",
                deviceID: "device-A"
            )
        ))
        await clickTask.value

        XCTAssertEqual(repeatController.readCount, 2, "Preflight must fetch track B instead of reusing track A's buffered GET")
        XCTAssertEqual(repeatController.writtenCalls.first?.deviceID, "device-B")
    }

    func testBackoffRecheckedAfterTokenLookupBeforeHttpDispatch() async {
        final class GatedTokenProvider: SpotifyTokenProviding {
            var currentSessionGeneration: UInt64 = 0
            var tokenLookupStarted: CheckedContinuation<Void, Never>?
            var releaseTokenLookup: CheckedContinuation<String?, Never>?
            var shouldGateNext = false

            func validAccessToken(forceRefresh: Bool) async -> String? {
                if shouldGateNext {
                    shouldGateNext = false
                    tokenLookupStarted?.resume()
                    tokenLookupStarted = nil
                    return await withCheckedContinuation { continuation in
                        releaseTokenLookup = continuation
                    }
                }
                return "valid-token"
            }
        }

        let provider = GatedTokenProvider()
        let http = FakeHTTPClient()
        http.responses = [
            (Data(), response(429, headers: ["Retry-After": "600"])),
            (Data("[true]".utf8), response(200))
        ]
        let now = Date(timeIntervalSince1970: 5_000)
        let api = SpotifyLibraryAPI(tokenProvider: provider, httpClient: http, nowProvider: { now })

        // Request 1 passes initial backoff check and suspends during token lookup.
        provider.shouldGateNext = true
        let started = Task {
            await withCheckedContinuation { continuation in
                provider.tokenLookupStarted = continuation
            }
        }
        let gatedRequest = Task { await api.isTrackSaved(trackID: "abc") }
        await started.value

        // Request 2 hits 429 Retry-After: 600 while Request 1 is awaiting its token.
        let readResult = await api.playbackState()
        XCTAssertEqual(readResult, .unavailable)
        XCTAssertEqual(http.requests.count, 1)

        // Release Request 1's token lookup; it must recheck backoff and NOT dispatch HTTP!
        provider.releaseTokenLookup?.resume(returning: "valid-token")
        let saved = await gatedRequest.value
        XCTAssertNil(saved)
        XCTAssertEqual(http.requests.count, 1, "Backoff set during token lookup must block HTTP dispatch")
    }

    func testManagerRejectsStaleExpectedSessionGenerationBeforeDispatch() async {
        let metadata = InMemorySpotifyAuthMetadataStore(
            clientID: "test-client-id",
            tokenExpiration: Date().timeIntervalSince1970 + 3600,
            grantedScopes: SpotifyOAuthService.scopes
        )
        let store = FakeTokenStore()
        store.storage[.accessToken] = "account-b-access"
        store.storage[.refreshToken] = "account-b-refresh"

        let http = FakeHTTPClient()
        http.responses = [(Data(), response(204))]
        let manager = SpotifyLibraryManager(
            tokenStore: store,
            httpClient: http,
            authSession: NoopAuthSession(),
            metadataStore: metadata
        )
        let staleGeneration = manager.currentSessionGeneration + 99

        let writeResult = await manager.setRepeatMode(
            .one,
            deviceID: "device-a",
            expectedSessionGeneration: staleGeneration
        )
        let readResult = await manager.playbackState(expectedSessionGeneration: staleGeneration)

        XCTAssertEqual(writeResult, .unavailable)
        XCTAssertEqual(readResult, .unavailable)
        XCTAssertTrue(http.requests.isEmpty, "Mismatched expectedSessionGeneration must be rejected before dispatch")
    }

    func testFreshClickUnderAccountBDuringAccountAPreflightRestartsPreflightForDeviceID() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        repeatController.currentSessionGeneration = 1
        var readCall = 0
        var firstReadStarted: CheckedContinuation<Void, Never>?
        var releaseFirstRead: CheckedContinuation<SpotifyPlaybackReadResult, Never>?

        repeatController.readHandler = {
            readCall += 1
            if readCall == 1 {
                firstReadStarted?.resume()
                firstReadStarted = nil
                return await withCheckedContinuation { continuation in
                    releaseFirstRead = continuation
                }
            }
            return .snapshot(SpotifyPlaybackSnapshot(
                repeatMode: .off,
                trackURI: FakeSpotifyRepeatController.defaultTrackURI,
                deviceID: "device-B"
            ))
        }

        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            repeatStateSyncInterval: 0,
            startsObservers: false,
            commandExecutor: { _ in },
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: false)
            },
            repeatController: repeatController
        )

        await controller.updatePlaybackInfo()

        let started = Task {
            await withCheckedContinuation { continuation in
                firstReadStarted = continuation
            }
        }
        // Account A starts preflight GET.
        let clickA = Task { await controller.toggleRepeat() }
        await started.value

        // Switch to account B and queue a fresh click under B while A's preflight GET is pending.
        repeatController.currentSessionGeneration = 2
        let clickB = Task { await controller.toggleRepeat() }
        try? await Task.sleep(for: .milliseconds(15))

        // Release A's preflight GET; worker must restart preflight for B and pass B's device_id!
        releaseFirstRead?.resume(returning: .unavailable)
        await clickA.value
        await clickB.value

        XCTAssertEqual(repeatController.readCount, 2, "Must restart preflight for account B")
        XCTAssertEqual(repeatController.writtenCalls.count, 1)
        XCTAssertEqual(repeatController.writtenCalls.first?.mode, .all, "B's first click from .off must send .all, not .one inherited from A")
        XCTAssertEqual(repeatController.writtenCalls.first?.deviceID, "device-B")
        XCTAssertEqual(repeatController.writtenSessionGenerations.first, 2)
    }

    func testStillRunningGetForTrackAIsNotReusedWhenTrackBClickOutlastsDebounce() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        var currentTrackURI = "spotify:track:1111111111111111111111"
        var readCall = 0
        var trackAReadStarted: CheckedContinuation<Void, Never>?
        var releaseTrackARead: CheckedContinuation<SpotifyPlaybackReadResult, Never>?

        repeatController.readHandler = {
            readCall += 1
            if readCall == 1 {
                trackAReadStarted?.resume()
                trackAReadStarted = nil
                return await withCheckedContinuation { continuation in
                    releaseTrackARead = continuation
                }
            }
            return .snapshot(SpotifyPlaybackSnapshot(
                repeatMode: .all,
                trackURI: "spotify:track:2222222222222222222222",
                deviceID: "device-B"
            ))
        }

        let controller = makeSpotifyController(
            repeatController: repeatController,
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: true, trackURI: currentTrackURI)
            }
        )

        let started = Task {
            await withCheckedContinuation { continuation in
                trackAReadStarted = continuation
            }
        }
        // Start GET for track A (stays running past B's debounce).
        await controller.updatePlaybackInfo()
        await started.value

        // Switch desktop to track B and click Repeat while track A's GET is STILL in flight.
        currentTrackURI = "spotify:track:2222222222222222222222"
        await controller.updatePlaybackInfo()
        await controller.toggleRepeat()

        // Track B's click must have issued its own GET for track B without waiting for/reusing A's GET!
        XCTAssertEqual(repeatController.readCount, 2)
        XCTAssertEqual(repeatController.writtenCalls.first?.deviceID, "device-B")

        // Cleanly release track A's lingering continuation.
        releaseTrackARead?.resume(returning: .unavailable)
    }

    func testTrackChangeWhilePreflightAwaitsSharedGetRetriesPreflightForNewTrack() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        var currentTrackURI = "spotify:track:1111111111111111111111"
        var readCall = 0
        var trackAReadStarted: CheckedContinuation<Void, Never>?
        var releaseTrackARead: CheckedContinuation<SpotifyPlaybackReadResult, Never>?

        repeatController.readHandler = {
            readCall += 1
            if readCall == 1 {
                trackAReadStarted?.resume()
                trackAReadStarted = nil
                return await withCheckedContinuation { continuation in
                    releaseTrackARead = continuation
                }
            }
            return .snapshot(SpotifyPlaybackSnapshot(
                repeatMode: .all,
                trackURI: "spotify:track:2222222222222222222222",
                deviceID: "device-B"
            ))
        }

        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            repeatStateSyncInterval: 0,
            startsObservers: false,
            commandExecutor: { _ in },
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: true, trackURI: currentTrackURI)
            },
            repeatController: repeatController
        )

        let started = Task {
            await withCheckedContinuation { continuation in
                trackAReadStarted = continuation
            }
        }
        // Start background GET for track A.
        await controller.updatePlaybackInfo()
        await started.value

        // Click Repeat while on track A (preflight joins track A's shared GET).
        let clickTask = Task { await controller.toggleRepeat() }
        try? await Task.sleep(for: .milliseconds(15))

        // Track switches to B while preflight is awaiting track A's GET.
        currentTrackURI = "spotify:track:2222222222222222222222"
        await controller.updatePlaybackInfo()

        // Track A's GET now finishes with track A's snapshot; preflight must retry for track B!
        releaseTrackARead?.resume(returning: .snapshot(SpotifyPlaybackSnapshot(
            repeatMode: .all,
            trackURI: "spotify:track:1111111111111111111111",
            deviceID: "device-A"
        )))
        await clickTask.value

        XCTAssertEqual(repeatController.readCount, 2, "Preflight must retry GET for track B when track changes during await")
        XCTAssertEqual(repeatController.writtenCalls.count, 1)
        XCTAssertEqual(repeatController.writtenCalls.first?.deviceID, "device-B")
    }

    func testReplacementSessionDoubleClickDuringOldPutResolvesBothClicksFromNewSnapshot() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        repeatController.currentSessionGeneration = 1
        var appleScriptRepeating = true
        var firstWriteStarted: CheckedContinuation<Void, Never>?
        var releaseFirstWrite: CheckedContinuation<SpotifyPlaybackWriteResult, Never>?

        repeatController.readHandler = {
            if repeatController.currentSessionGeneration == 1 {
                return .snapshot(SpotifyPlaybackSnapshot(
                    repeatMode: .all,
                    trackURI: FakeSpotifyRepeatController.defaultTrackURI,
                    deviceID: "device-A"
                ))
            }
            // Account B's Spotify player is currently `.off`, even if local AppleScript
            // still reported repeating = true during the switch.
            return .snapshot(SpotifyPlaybackSnapshot(
                repeatMode: .off,
                trackURI: FakeSpotifyRepeatController.defaultTrackURI,
                deviceID: "device-B"
            ))
        }
        repeatController.writeHandler = { mode, deviceID in
            if deviceID == "device-A" {
                firstWriteStarted?.resume()
                firstWriteStarted = nil
                return await withCheckedContinuation { continuation in
                    releaseFirstWrite = continuation
                }
            }
            return .succeeded
        }

        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            repeatStateSyncInterval: 0,
            startsObservers: false,
            commandExecutor: { _ in },
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: appleScriptRepeating)
            },
            repeatController: repeatController
        )

        await controller.updatePlaybackInfo()
        try? await Task.sleep(for: .milliseconds(25))

        let started = Task {
            await withCheckedContinuation { continuation in
                firstWriteStarted = continuation
            }
        }
        // Account A starts PUT .one and suspends.
        let clickA = Task { await controller.toggleRepeat() }
        await started.value

        // Switch to account B while A's PUT is still in flight.
        repeatController.currentSessionGeneration = 2

        // B clicks twice, with a repeating=false AppleScript refresh in between,
        // then AppleScript returns to repeating=true before preflight resolves so
        // the replacement-session snapshot override is genuinely exercised.
        let clickB1 = Task { await controller.toggleRepeat() }
        try? await Task.sleep(for: .milliseconds(10))
        appleScriptRepeating = false
        await controller.updatePlaybackInfo()
        let clickB2 = Task { await controller.toggleRepeat() }
        try? await Task.sleep(for: .milliseconds(10))
        appleScriptRepeating = true
        await controller.updatePlaybackInfo()

        // Release A's PUT; B's preflight resolves from B's `.off` snapshot + 2 clicks -> `.one`!
        releaseFirstWrite?.resume(returning: .unavailable)
        await clickA.value
        await clickB1.value
        await clickB2.value

        XCTAssertEqual(repeatController.writtenCalls.count, 2)
        XCTAssertEqual(repeatController.writtenCalls[1].deviceID, "device-B")
        XCTAssertEqual(repeatController.writtenCalls[1].mode, .one, "Two clicks for B from B's .off snapshot must write .one")
    }

    func testPausedDesktop204ResolvesLocalMacDeviceWakesSilentlyAndCyclesRepeatOne() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        repeatController.readResult = .noActiveDevice
        repeatController.devicesResult = .devices([
            SpotifyPlaybackDevice(
                id: "mac-local-id",
                name: "Charles's MacBook Pro",
                type: "Computer",
                isActive: false,
                isRestricted: false
            )
        ])
        // First PUT returns 404 on the dormant device; silent transfer wakes it,
        // retry succeeds, then .one and .off succeed directly on the verified device.
        repeatController.transferResult = .succeeded
        repeatController.writeResults = [.noActiveDevice, .succeeded, .succeeded, .succeeded]
        var appleScriptCommands: [String] = []

        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            startsObservers: false,
            commandExecutor: { appleScriptCommands.append($0) },
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: false)
            },
            repeatController: repeatController,
            localHostNamesProvider: { ["Charles’s MacBook Pro", "Charless-MacBook-Pro"] }
        )

        var observedModes: [RepeatMode] = []
        let cancellable = controller.playbackStatePublisher.sink { observedModes.append($0.repeatMode) }
        defer { cancellable.cancel() }

        await controller.updatePlaybackInfo()
        await controller.toggleRepeat() // .off -> .all
        XCTAssertEqual(observedModes.last, .all)

        await controller.toggleRepeat() // .all -> .one
        XCTAssertEqual(observedModes.last, .one)

        await controller.toggleRepeat() // .one -> .off
        XCTAssertEqual(observedModes.last, .off)

        XCTAssertEqual(repeatController.devicesCount, 1)
        XCTAssertEqual(repeatController.transferCalls.count, 1)
        XCTAssertEqual(repeatController.transferCalls.first?.deviceID, "mac-local-id")
        XCTAssertEqual(repeatController.transferCalls.first?.play, false)
        XCTAssertEqual(repeatController.writtenModes, [.all, .all, .one, .off])
        XCTAssertTrue(repeatController.writtenCalls.allSatisfy { $0.deviceID == "mac-local-id" })
        XCTAssertTrue(appleScriptCommands.isEmpty, "Paused local Mac device should not fall back to AppleScript")
    }

    func testDeviceLessSnapshotAndRelinkedTrackResolveViaWebAPI() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        repeatController.readResult = .snapshot(
            SpotifyPlaybackSnapshot(
                repeatMode: .off,
                trackURI: "spotify:track:relinked99999999999999",
                linkedTrackURI: FakeSpotifyRepeatController.defaultTrackURI,
                trackName: "Song",
                deviceID: nil,
                deviceName: "Charles’s MacBook Pro",
                deviceType: "Computer",
                isDeviceRestricted: false
            )
        )
        repeatController.devicesResult = .devices([
            SpotifyPlaybackDevice(
                id: "mac-resolved-9",
                name: "Charles's MacBook Pro",
                type: "Computer",
                isActive: true,
                isRestricted: false
            )
        ])
        var appleScriptCommands: [String] = []

        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            startsObservers: false,
            commandExecutor: { appleScriptCommands.append($0) },
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: false)
            },
            repeatController: repeatController,
            localHostNamesProvider: { ["Charles’s MacBook Pro"] }
        )

        await controller.updatePlaybackInfo()
        await controller.toggleRepeat()

        XCTAssertEqual(repeatController.devicesCount, 1)
        XCTAssertEqual(repeatController.writtenCalls.count, 1)
        XCTAssertEqual(repeatController.writtenCalls.first?.deviceID, "mac-resolved-9")
        XCTAssertEqual(repeatController.writtenCalls.first?.mode, .all)
        XCTAssertTrue(appleScriptCommands.isEmpty)
    }

    func testIdle204WithOtherActiveDeviceOrForeignComputerFallsBackWithoutTransfer() async {
        let cases: [(label: String, devices: [SpotifyPlaybackDevice])] = [
            (
                "other active phone",
                [
                    SpotifyPlaybackDevice(id: "phone-1", name: "iPhone", type: "Smartphone", isActive: true, isRestricted: false),
                    SpotifyPlaybackDevice(id: "mac-1", name: "Charles’s MacBook Pro", type: "Computer", isActive: false, isRestricted: false)
                ]
            ),
            (
                "foreign computer name",
                [
                    SpotifyPlaybackDevice(id: "other-mac", name: "Work MacBook", type: "Computer", isActive: false, isRestricted: false)
                ]
            )
        ]

        for testCase in cases {
            let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
            repeatController.readResult = .noActiveDevice
            repeatController.devicesResult = .devices(testCase.devices)
            repeatController.transferResult = .succeeded
            var appleScriptCommands: [String] = []

            let controller = SpotifyController(
                commandUpdateDelay: .zero,
                repeatCommandDebounceDelay: .zero,
                startsObservers: false,
                commandExecutor: { appleScriptCommands.append($0) },
                playbackInfoFetcher: { [self] in
                    self.makeAppleScriptDescriptor(isRepeating: false)
                },
                repeatController: repeatController,
                localHostNamesProvider: { ["Charles’s MacBook Pro"] }
            )

            await controller.updatePlaybackInfo()
            await controller.toggleRepeat()

            XCTAssertTrue(repeatController.transferCalls.isEmpty, "Must not transfer for \(testCase.label)")
            XCTAssertTrue(repeatController.writtenCalls.isEmpty, "Must not write Web API for \(testCase.label)")
            XCTAssertEqual(appleScriptCommands, ["set repeating to true"], "Should fall back cleanly for \(testCase.label)")
        }
    }

    func testToggleShuffleOptimisticallyCoalescesHoldsAndReconciles() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: false)
        var commands: [String] = []
        var spotifyShuffled = false
        var allowSpotifyShuffleChange = true

        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            shuffleCommandDebounceDelay: .milliseconds(30),
            optimisticShuffleHoldDuration: 0.08,
            startsObservers: false,
            commandExecutor: { command in
                commands.append(command)
                if allowSpotifyShuffleChange {
                    if command == "set shuffling to true" {
                        spotifyShuffled = true
                    } else if command == "set shuffling to false" {
                        spotifyShuffled = false
                    }
                }
            },
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: false, isShuffled: spotifyShuffled)
            },
            repeatController: repeatController
        )

        var observedShuffles: [Bool] = []
        let cancellable = controller.playbackStatePublisher.sink { observedShuffles.append($0.isShuffled) }
        defer { cancellable.cancel() }

        await controller.updatePlaybackInfo()
        XCTAssertEqual(observedShuffles.last, false)

        // Rapid triple click during debounce: off -> on -> off -> on coalesces to one exact write.
        let click1 = Task { await controller.toggleShuffle() }
        try? await Task.sleep(for: .milliseconds(5))
        XCTAssertEqual(observedShuffles.last, true, "First shuffle click must update optimistically")
        let click2 = Task { await controller.toggleShuffle() }
        try? await Task.sleep(for: .milliseconds(5))
        XCTAssertEqual(observedShuffles.last, false, "Second shuffle click must update optimistically")
        let click3 = Task { await controller.toggleShuffle() }
        await click1.value
        await click2.value
        await click3.value

        XCTAssertEqual(commands, ["set shuffling to true"])
        XCTAssertEqual(observedShuffles.last, true)

        // If Spotify refuses a shuffle change, the optimistic state holds briefly
        // and then smoothly reconciles back to Spotify's real state once the hold expires.
        allowSpotifyShuffleChange = false
        await controller.toggleShuffle()
        XCTAssertEqual(commands, ["set shuffling to true", "set shuffling to false"])
        XCTAssertEqual(observedShuffles.last, false, "Optimistic target should hold during settling window")

        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(observedShuffles.last, true, "Unconfirmed shuffle target should reconcile after hold expires")
    }

    func testUnavailablePreflightFallsBackToAppleScriptInsteadOfSwallowingClick() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        repeatController.readResult = .unavailable
        var commands: [String] = []
        var appleScriptRepeating = false

        let controller = makeSpotifyController(
            repeatController: repeatController,
            commandExecutor: { command in
                commands.append(command)
                if command == "set repeating to true" { appleScriptRepeating = true }
                if command == "set repeating to false" { appleScriptRepeating = false }
            },
            playbackInfoFetcher: { [self] in
                self.makeAppleScriptDescriptor(isRepeating: appleScriptRepeating)
            }
        )

        var observedModes: [RepeatMode] = []
        let cancellable = controller.playbackStatePublisher.sink { observedModes.append($0.repeatMode) }
        defer { cancellable.cancel() }

        await controller.updatePlaybackInfo()
        await controller.toggleRepeat()

        XCTAssertTrue(repeatController.writtenCalls.isEmpty)
        XCTAssertEqual(commands, ["set repeating to true"])
        XCTAssertEqual(observedModes.last, .all, "Offline/auth-failed preflight must fall back to AppleScript instead of reverting to off")
    }
}
