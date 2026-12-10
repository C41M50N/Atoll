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
import Defaults
import Security
import XCTest
@testable import Atoll

/// Exercises the seams the Spotify refactor introduced: the token store,
/// the HTTP client, and the auth session are all injectable, so the OAuth
/// service and the library API can be driven with no network.
@MainActor
final class SpotifyLibraryTests: XCTestCase {

    private var savedClientID: String = ""
    private var savedTokenExpiration: Double = 0
    private var savedGrantedScopes: String = ""
    private var savedLegacyAccessToken: String = ""
    private var savedLegacyRefreshToken: String = ""

    override func setUp() {
        super.setUp()
        savedClientID = Defaults[.spotifyLibraryClientID]
        savedTokenExpiration = Defaults[.spotifyLibraryTokenExpiration]
        savedGrantedScopes = Defaults[.spotifyLibraryGrantedScopes]
        savedLegacyAccessToken = Defaults[.spotifyLibraryAccessToken]
        savedLegacyRefreshToken = Defaults[.spotifyLibraryRefreshToken]
        Defaults[.spotifyLibraryGrantedScopes] = ""
    }

    override func tearDown() {
        Defaults[.spotifyLibraryClientID] = savedClientID
        Defaults[.spotifyLibraryTokenExpiration] = savedTokenExpiration
        Defaults[.spotifyLibraryGrantedScopes] = savedGrantedScopes
        Defaults[.spotifyLibraryAccessToken] = savedLegacyAccessToken
        Defaults[.spotifyLibraryRefreshToken] = savedLegacyRefreshToken
        super.tearDown()
    }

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
        Defaults[.spotifyLibraryClientID] = "test-client-id"
        Defaults[.spotifyLibraryTokenExpiration] = 0  // force a refresh

        let http = FakeHTTPClient()
        http.responses = [
            (Data(#"{"error":"invalid_grant","error_description":"revoked"}"#.utf8), response(400))
        ]
        let service = SpotifyOAuthService(
            tokenStore: store,
            httpClient: http,
            authSession: NoopAuthSession()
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
        Defaults[.spotifyLibraryClientID] = "test-client-id"
        Defaults[.spotifyLibraryTokenExpiration] = Date().timeIntervalSince1970 + 3600

        let http = FakeHTTPClient()
        let service = SpotifyOAuthService(
            tokenStore: store,
            httpClient: http,
            authSession: NoopAuthSession()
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
        Defaults[.spotifyLibraryAccessToken] = "legacy-access"
        Defaults[.spotifyLibraryRefreshToken] = "legacy-refresh"
        let store = FakeTokenStore()
        store.writeFailure = errSecIO  // simulate the Keychain rejecting the write

        _ = SpotifyLibraryManager(
            tokenStore: store,
            httpClient: FakeHTTPClient(),
            authSession: NoopAuthSession()
        )

        XCTAssertEqual(Defaults[.spotifyLibraryAccessToken], "legacy-access",
                       "A failed Keychain write must not drop the only copy of the token")
        XCTAssertEqual(Defaults[.spotifyLibraryRefreshToken], "legacy-refresh")
    }

    func testMigrationClearsDefaultsOnSuccessfulWrite() {
        Defaults[.spotifyLibraryAccessToken] = "legacy-access"
        Defaults[.spotifyLibraryRefreshToken] = "legacy-refresh"
        let store = FakeTokenStore()

        _ = SpotifyLibraryManager(
            tokenStore: store,
            httpClient: FakeHTTPClient(),
            authSession: NoopAuthSession()
        )

        XCTAssertEqual(store.storage[.accessToken], "legacy-access")
        XCTAssertEqual(store.storage[.refreshToken], "legacy-refresh")
        XCTAssertEqual(Defaults[.spotifyLibraryAccessToken], "",
                       "A confirmed write should clear the legacy Defaults copy")
        XCTAssertEqual(Defaults[.spotifyLibraryRefreshToken], "")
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
            authSession: authSession
        )

        try await service.authorize(clientID: "client-123")

        let queryItems = URLComponents(url: try XCTUnwrap(authSession.capturedURL), resolvingAgainstBaseURL: false)?.queryItems
        let scopeValue = queryItems?.first(where: { $0.name == "scope" })?.value ?? ""
        let scopes = Set(scopeValue.split(whereSeparator: \.isWhitespace).map(String.init))
        XCTAssertTrue(scopes.contains("user-library-read"))
        XCTAssertTrue(scopes.contains("user-library-modify"))
        XCTAssertTrue(scopes.contains("user-read-playback-state"))
        XCTAssertTrue(scopes.contains("user-modify-playback-state"))
        XCTAssertTrue(SpotifyOAuthService.hasPlaybackScopes(in: Defaults[.spotifyLibraryGrantedScopes]))
    }

    func testManagerFlagsMissingPlaybackScopesFromStoredScopeString() {
        Defaults[.spotifyLibraryClientID] = "test-client-id"
        Defaults[.spotifyLibraryGrantedScopes] = "user-library-read user-library-modify"
        let store = FakeTokenStore()
        store.storage[.refreshToken] = "refresh-token"

        let manager = SpotifyLibraryManager(
            tokenStore: store,
            httpClient: FakeHTTPClient(),
            authSession: NoopAuthSession()
        )

        XCTAssertTrue(manager.isAuthenticated)
        XCTAssertTrue(manager.needsReconnectForPlaybackScopes)
        XCTAssertFalse(manager.canUsePlaybackAPI)
    }

    func testManagerFlagsMissingPlaybackScopesAfter403AndStopsCallingAPI() async {
        Defaults[.spotifyLibraryClientID] = "test-client-id"
        Defaults[.spotifyLibraryTokenExpiration] = Date().timeIntervalSince1970 + 3600
        Defaults[.spotifyLibraryGrantedScopes] = ""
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
            authSession: NoopAuthSession()
        )

        XCTAssertTrue(manager.canUsePlaybackAPI)

        let first = await manager.playbackRepeatMode()
        XCTAssertEqual(first, .insufficientScope)
        XCTAssertTrue(manager.needsReconnectForPlaybackScopes)
        XCTAssertFalse(manager.canUsePlaybackAPI)
        XCTAssertEqual(http.requests.count, 1)

        let second = await manager.playbackRepeatMode()
        XCTAssertEqual(second, .insufficientScope)
        XCTAssertEqual(http.requests.count, 1, "Should not keep calling /me/player once insufficient scope is known")

        manager.disconnect()
        XCTAssertFalse(manager.isAuthenticated)
        XCTAssertFalse(manager.needsReconnectForPlaybackScopes)
        XCTAssertEqual(Defaults[.spotifyLibraryGrantedScopes], "")
    }

    // MARK: - Playback repeat API endpoints

    func testPlaybackRepeatModeDecodesOffContextAndTrack() async {
        let provider = StubTokenProvider()
        let http = FakeHTTPClient()
        http.responses = [
            (Data(#"{"repeat_state":"off"}"#.utf8), response(200)),
            (Data(#"{"repeat_state":"context"}"#.utf8), response(200)),
            (Data(#"{"repeat_state":"track"}"#.utf8), response(200))
        ]
        let api = SpotifyLibraryAPI(tokenProvider: provider, httpClient: http)

        let offResult = await api.playbackRepeatMode()
        let allResult = await api.playbackRepeatMode()
        let oneResult = await api.playbackRepeatMode()

        XCTAssertEqual(offResult, .repeatMode(.off))
        XCTAssertEqual(allResult, .repeatMode(.all))
        XCTAssertEqual(oneResult, .repeatMode(.one))
        XCTAssertEqual(http.requests.map(\.httpMethod), ["GET", "GET", "GET"])
        XCTAssertEqual(http.requests.first?.url?.absoluteString, "https://api.spotify.com/v1/me/player")
    }

    func testPlaybackRepeatModeHandles204And403() async {
        let provider = StubTokenProvider()
        let http = FakeHTTPClient()
        http.responses = [
            (Data(), response(204)),
            (Data(#"{"error":{"status":403,"message":"Insufficient client scope"}}"#.utf8), response(403))
        ]
        let api = SpotifyLibraryAPI(tokenProvider: provider, httpClient: http)

        let noDevice = await api.playbackRepeatMode()
        let forbidden = await api.playbackRepeatMode()

        XCTAssertEqual(noDevice, .noActiveDevice)
        XCTAssertEqual(forbidden, .insufficientScope)
    }

    func testSetRepeatModeSendsExactStateQueryAndClassifiesErrors() async {
        let provider = StubTokenProvider()
        let http = FakeHTTPClient()
        http.responses = [
            (Data(), response(204)),
            (Data(), response(204)),
            (Data(), response(204)),
            (Data(#"{"error":{"status":403,"message":"Player command failed: Premium required","reason":"PREMIUM_REQUIRED"}}"#.utf8), response(403)),
            (Data(#"{"error":{"status":403,"message":"Insufficient client scope"}}"#.utf8), response(403)),
            (Data(#"{"error":{"status":404,"message":"No active device"}}"#.utf8), response(404))
        ]
        let api = SpotifyLibraryAPI(tokenProvider: provider, httpClient: http)

        let setAll = await api.setRepeatMode(.all)
        let setOne = await api.setRepeatMode(.one)
        let setOff = await api.setRepeatMode(.off)
        let premium = await api.setRepeatMode(.one)
        let scope = await api.setRepeatMode(.one)
        let noDevice = await api.setRepeatMode(.all)

        XCTAssertEqual(setAll, .succeeded)
        XCTAssertEqual(setOne, .succeeded)
        XCTAssertEqual(setOff, .succeeded)
        XCTAssertEqual(premium, .premiumRequired)
        XCTAssertEqual(scope, .insufficientScope)
        XCTAssertEqual(noDevice, .noActiveDevice)

        XCTAssertEqual(http.requests[0].httpMethod, "PUT")
        XCTAssertEqual(http.requests[0].url?.absoluteString, "https://api.spotify.com/v1/me/player/repeat?state=context")
        XCTAssertEqual(http.requests[1].url?.absoluteString, "https://api.spotify.com/v1/me/player/repeat?state=track")
        XCTAssertEqual(http.requests[2].url?.absoluteString, "https://api.spotify.com/v1/me/player/repeat?state=off")
    }

    func testSetRepeatModeRetriesOn401And429() async {
        let provider = StubTokenProvider()
        let http = FakeHTTPClient()
        http.responses = [
            (Data(), response(401)),
            (Data(), response(429, headers: ["Retry-After": "0"])),
            (Data(), response(204))
        ]
        let api = SpotifyLibraryAPI(tokenProvider: provider, httpClient: http)

        let result = await api.setRepeatMode(.one)

        XCTAssertEqual(result, .succeeded)
        XCTAssertEqual(provider.forceRefreshCount, 1)
        XCTAssertEqual(http.requests.count, 3)
    }

    // MARK: - SpotifyController repeat transitions & fallback

    @MainActor
    private final class FakeSpotifyRepeatController: SpotifyRepeatControlling {
        var canUsePlaybackAPI: Bool
        var readResult: SpotifyPlaybackReadResult = .repeatMode(.off)
        var writeResults: [SpotifyPlaybackWriteResult] = []
        var defaultWriteResult: SpotifyPlaybackWriteResult = .succeeded
        var readCount = 0
        var writtenModes: [RepeatMode] = []

        init(canUsePlaybackAPI: Bool = true) {
            self.canUsePlaybackAPI = canUsePlaybackAPI
        }

        func playbackRepeatMode() async -> SpotifyPlaybackReadResult {
            readCount += 1
            return readResult
        }

        func setRepeatMode(_ mode: RepeatMode) async -> SpotifyPlaybackWriteResult {
            writtenModes.append(mode)
            if !writeResults.isEmpty {
                return writeResults.removeFirst()
            }
            return defaultWriteResult
        }
    }

    private func makeAppleScriptDescriptor(isRepeating: Bool) -> NSAppleEventDescriptor {
        let list = NSAppleEventDescriptor.list()
        list.insert(NSAppleEventDescriptor(boolean: true), at: 1)
        list.insert(NSAppleEventDescriptor(string: "Track Name"), at: 2)
        list.insert(NSAppleEventDescriptor(string: "Artist Name"), at: 3)
        list.insert(NSAppleEventDescriptor(string: "Album Name"), at: 4)
        list.insert(NSAppleEventDescriptor(double: 12.0), at: 5)
        list.insert(NSAppleEventDescriptor(double: 180_000.0), at: 6)
        list.insert(NSAppleEventDescriptor(boolean: false), at: 7)
        list.insert(NSAppleEventDescriptor(boolean: isRepeating), at: 8)
        list.insert(NSAppleEventDescriptor(string: ""), at: 9)
        list.insert(NSAppleEventDescriptor(string: "spotify:track:1111111111111111111111"), at: 10)
        list.insert(NSAppleEventDescriptor(string: "https://open.spotify.com/track/1111111111111111111111"), at: 11)
        return list
    }

    func testToggleRepeatCyclesOffAllOneOffViaWebAPI() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        let recorder = SpotifyPlaybackRecorder()
        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            repeatStateSyncInterval: 0,
            startsObservers: false,
            commandExecutor: { await recorder.record($0) },
            playbackInfoFetcher: { nil },
            repeatController: repeatController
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
        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .milliseconds(80),
            repeatStateSyncInterval: 0,
            startsObservers: false,
            commandExecutor: { _ in },
            playbackInfoFetcher: { nil },
            repeatController: repeatController
        )

        var observedModes: [RepeatMode] = []
        let cancellable = controller.playbackStatePublisher
            .map(\.repeatMode)
            .removeDuplicates()
            .sink { observedModes.append($0) }
        defer { cancellable.cancel() }

        let firstClick = Task { await controller.toggleRepeat() }
        try? await Task.sleep(for: .milliseconds(15))
        let secondClick = Task { await controller.toggleRepeat() }
        await firstClick.value
        await secondClick.value

        XCTAssertEqual(observedModes, [.off, .all, .one], "UI should transition smoothly through both states immediately")
        XCTAssertEqual(repeatController.writtenModes, [.one], "Rapid clicks should coalesce into one PUT for the final mode")
    }

    func testUpdatePlaybackInfoSyncsRepeatOneAndDoesNotDowngradeToAll() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        repeatController.readResult = .repeatMode(.one)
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
        repeatController.readResult = .repeatMode(.one)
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

    func testToggleRepeatRevertsOptimisticStateWhenAPIIsUnavailable() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        repeatController.writeResults = [.unavailable]

        let controller = SpotifyController(
            commandUpdateDelay: .zero,
            repeatCommandDebounceDelay: .zero,
            startsObservers: false,
            commandExecutor: { _ in },
            playbackInfoFetcher: { nil },
            repeatController: repeatController
        )

        var observedModes: [RepeatMode] = []
        let cancellable = controller.playbackStatePublisher
            .map(\.repeatMode)
            .sink { mode in
                if observedModes.last != mode {
                    observedModes.append(mode)
                }
            }
        defer { cancellable.cancel() }

        await controller.toggleRepeat()

        XCTAssertEqual(observedModes, [.off, .all, .off], "Failed network write should revert optimistic state cleanly")
    }

    func testStaleCloudOffDoesNotOverwriteLocalAppleScriptRepeating() async {
        let repeatController = FakeSpotifyRepeatController(canUsePlaybackAPI: true)
        repeatController.readResult = .repeatMode(.off)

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
}
