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
import os

/// Saved-tracks and playback-repeat calls against the Spotify Web API.
///
/// Library calls use the /me/library endpoints introduced February 2026; the
/// legacy /me/tracks save/contains endpoints silently return 403 for new apps.
/// Playback repeat calls use GET /me/player and PUT /me/player/repeat.
/// Snapshot decoded from `GET /me/player`, carrying the exact repeat mode plus
/// session identity fields used to verify the Web API player matches desktop
/// Spotify and to target `PUT /me/player/repeat` with `device_id`.
struct SpotifyPlaybackSnapshot: Equatable, Sendable {
    let repeatMode: RepeatMode
    let trackURI: String?
    let linkedTrackURI: String?
    let trackName: String?
    let deviceID: String?
    let deviceName: String?
    let deviceType: String?
    let isDeviceRestricted: Bool

    init(
        repeatMode: RepeatMode,
        trackURI: String? = nil,
        linkedTrackURI: String? = nil,
        trackName: String? = nil,
        deviceID: String? = nil,
        deviceName: String? = nil,
        deviceType: String? = nil,
        isDeviceRestricted: Bool = false
    ) {
        self.repeatMode = repeatMode
        self.trackURI = trackURI
        self.linkedTrackURI = linkedTrackURI
        self.trackName = trackName
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.deviceType = deviceType
        self.isDeviceRestricted = isDeviceRestricted
    }
}

struct SpotifyPlaybackDevice: Equatable, Sendable {
    let id: String?
    let name: String?
    let type: String?
    let isActive: Bool
    let isRestricted: Bool

    init(
        id: String? = nil,
        name: String? = nil,
        type: String? = nil,
        isActive: Bool = false,
        isRestricted: Bool = false
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.isActive = isActive
        self.isRestricted = isRestricted
    }
}

enum SpotifyPlaybackDevicesResult: Equatable, Sendable {
    case devices([SpotifyPlaybackDevice])
    /// Spotify explicitly rejected the call for missing `user-read-playback-state`.
    case insufficientScope
    /// Spotify returned 403 for a reason other than missing scope.
    case forbidden
    case unavailable
}

enum SpotifyPlaybackReadResult: Equatable, Sendable {
    case snapshot(SpotifyPlaybackSnapshot)
    /// Spotify returned 204 No Content (no active Connect playback session).
    case noActiveDevice
    /// Spotify explicitly rejected the call for missing playback scope.
    case insufficientScope
    /// Spotify returned 403 for a reason other than missing scope.
    case forbidden
    case unavailable
}

enum SpotifyPlaybackWriteResult: Equatable, Sendable {
    case succeeded
    /// Spotify explicitly rejected the call for missing `user-modify-playback-state`.
    case insufficientScope
    /// Spotify explicitly returned `PREMIUM_REQUIRED`.
    case premiumRequired
    /// Spotify returned 403 for a non-scope, non-Premium reason (e.g. restricted device).
    case forbidden
    /// Spotify returned 404 (`NO_ACTIVE_DEVICE`).
    case noActiveDevice
    case unavailable
}

extension RepeatMode {
    /// Spotify Web API `repeat_state` / `state` query value.
    var spotifyRepeatState: String {
        switch self {
        case .off: return "off"
        case .all: return "context"
        case .one: return "track"
        }
    }

    init?(spotifyRepeatState: String) {
        switch spotifyRepeatState.lowercased() {
        case "off": self = .off
        case "context": self = .all
        case "track": self = .one
        default: return nil
        }
    }
}

@MainActor
final class SpotifyLibraryAPI {
    private static let baseURL = "https://api.spotify.com/v1"
    private static let logger = os.Logger(subsystem: "com.Ebullioscopic.Atoll", category: "SpotifyRepeat")

    /// Spotify's Retry-After is usually a few seconds but can be minutes during
    /// a hard rate limit. A like button must never hang that long: past this
    /// ceiling the request fails and the next user action retries.
    private static let maxRetryAfter: TimeInterval = 5
    private static let defaultRetryAfter: TimeInterval = 1

    private let tokenProvider: SpotifyTokenProviding
    private let httpClient: SpotifyHTTPClient
    private let nowProvider: () -> Date

    /// Shared server-requested backoff deadline after a `429 Retry-After`
    /// exceeds the inline retry ceiling (or repeats), so subsequent requests do
    /// not hammer Spotify while still in the backoff window.
    private var rateLimitBackoffUntil: Date = .distantPast

    init(
        tokenProvider: SpotifyTokenProviding,
        httpClient: SpotifyHTTPClient,
        nowProvider: @escaping () -> Date = Date.init
    ) {
        self.tokenProvider = tokenProvider
        self.httpClient = httpClient
        self.nowProvider = nowProvider
    }

    func resetRateLimitBackoff() {
        rateLimitBackoffUntil = .distantPast
    }

    /// nil = unknown (not connected / request failed)
    func isTrackSaved(trackID: String) async -> Bool? {
        guard let data = await request(
            method: "GET",
            path: "/me/library/contains?uris=spotify%3Atrack%3A\(trackID)"
        ) else { return nil }
        return (try? JSONDecoder().decode([Bool].self, from: data))?.first
    }

    func setTrackSaved(_ saved: Bool, trackID: String) async -> Bool {
        await request(
            method: saved ? "PUT" : "DELETE",
            path: "/me/library?uris=spotify%3Atrack%3A\(trackID)"
        ) != nil
    }

    // MARK: - Playback Repeat

    func playbackState(expectedSessionGeneration: UInt64? = nil) async -> SpotifyPlaybackReadResult {
        guard let result = await requestResponse(
            method: "GET",
            path: "/me/player?additional_types=track,episode",
            expectedSessionGeneration: expectedSessionGeneration
        ) else {
            Self.logger.warning("GET /me/player returned unavailable (no HTTP response)")
            return .unavailable
        }

        switch result.response.statusCode {
        case 204:
            Self.logger.info("GET /me/player -> 204 noActiveDevice")
            return .noActiveDevice
        case 403:
            let classified = Self.classifyForbiddenReadError(from: result.data)
            let summary = Self.errorSummary(from: result.data)
            Self.logger.warning("GET /me/player -> 403 (\(String(describing: classified), privacy: .public)) \(summary, privacy: .public)")
            return classified
        case 200..<300:
            guard let player = try? JSONDecoder().decode(PlayerStateResponse.self, from: result.data),
                  let mode = RepeatMode(spotifyRepeatState: player.repeatState)
            else {
                Self.logger.warning("GET /me/player -> \(result.response.statusCode) failed to decode PlayerStateResponse")
                return .unavailable
            }
            let itemURI = Self.normalizedItemURI(uri: player.item?.uri, id: player.item?.id)
            let linkedURI = Self.normalizedItemURI(uri: player.item?.linkedFrom?.uri, id: player.item?.linkedFrom?.id)
            let itemName = Self.trimmedNonEmpty(player.item?.name)
            let deviceID = Self.trimmedNonEmpty(player.device?.id)
            let deviceName = Self.trimmedNonEmpty(player.device?.name)
            let deviceType = Self.trimmedNonEmpty(player.device?.type)
            let isRestricted = player.device?.isRestricted ?? false
            Self.logger.debug(
                "GET /me/player -> 200 repeat=\(player.repeatState, privacy: .public) hasDeviceID=\(deviceID != nil) deviceType=\(deviceType ?? "nil", privacy: .public) restricted=\(isRestricted) hasItemURI=\(itemURI != nil)"
            )
            let snapshot = SpotifyPlaybackSnapshot(
                repeatMode: mode,
                trackURI: itemURI,
                linkedTrackURI: linkedURI,
                trackName: itemName,
                deviceID: deviceID,
                deviceName: deviceName,
                deviceType: deviceType,
                isDeviceRestricted: isRestricted
            )
            return .snapshot(snapshot)
        default:
            let summary = Self.errorSummary(from: result.data)
            Self.logger.warning("GET /me/player -> HTTP \(result.response.statusCode) \(summary, privacy: .public)")
            return .unavailable
        }
    }

    func availableDevices(expectedSessionGeneration: UInt64? = nil) async -> SpotifyPlaybackDevicesResult {
        guard let result = await requestResponse(
            method: "GET",
            path: "/me/player/devices",
            expectedSessionGeneration: expectedSessionGeneration
        ) else {
            Self.logger.warning("GET /me/player/devices returned unavailable (no HTTP response)")
            return .unavailable
        }

        switch result.response.statusCode {
        case 403:
            let summary = Self.errorSummary(from: result.data)
            let readClass = Self.classifyForbiddenReadError(from: result.data)
            Self.logger.warning("GET /me/player/devices -> 403 (\(String(describing: readClass), privacy: .public)) \(summary, privacy: .public)")
            return readClass == .insufficientScope ? .insufficientScope : .forbidden
        case 200..<300:
            guard let decoded = try? JSONDecoder().decode(DevicesResponse.self, from: result.data) else {
                Self.logger.warning("GET /me/player/devices -> \(result.response.statusCode) failed to decode DevicesResponse")
                return .unavailable
            }
            let devices = decoded.devices.map { device in
                SpotifyPlaybackDevice(
                    id: Self.trimmedNonEmpty(device.id),
                    name: Self.trimmedNonEmpty(device.name),
                    type: Self.trimmedNonEmpty(device.type),
                    isActive: device.isActive ?? false,
                    isRestricted: device.isRestricted ?? false
                )
            }
            Self.logger.info("GET /me/player/devices -> 200 count=\(devices.count)")
            return .devices(devices)
        default:
            let summary = Self.errorSummary(from: result.data)
            Self.logger.warning("GET /me/player/devices -> HTTP \(result.response.statusCode) \(summary, privacy: .public)")
            return .unavailable
        }
    }

    func transferPlayback(
        to deviceID: String,
        play: Bool = false,
        expectedSessionGeneration: UInt64? = nil
    ) async -> SpotifyPlaybackWriteResult {
        guard let trimmedID = Self.trimmedNonEmpty(deviceID),
              let body = try? JSONEncoder().encode(TransferPlaybackBody(deviceIDs: [trimmedID], play: play))
        else {
            return .unavailable
        }

        guard let result = await requestResponse(
            method: "PUT",
            path: "/me/player",
            body: body,
            contentType: "application/json",
            expectedSessionGeneration: expectedSessionGeneration
        ) else {
            Self.logger.warning("PUT /me/player (transfer) returned unavailable (no HTTP response)")
            return .unavailable
        }

        switch result.response.statusCode {
        case 200..<300:
            Self.logger.info("PUT /me/player (transfer, play=\(play)) -> \(result.response.statusCode) succeeded")
            return .succeeded
        case 404:
            let summary = Self.errorSummary(from: result.data)
            Self.logger.warning("PUT /me/player (transfer) -> 404 \(summary, privacy: .public)")
            return .noActiveDevice
        case 403:
            let classified = Self.classifyForbiddenWriteError(from: result.data)
            let summary = Self.errorSummary(from: result.data)
            Self.logger.warning("PUT /me/player (transfer) -> 403 (\(String(describing: classified), privacy: .public)) \(summary, privacy: .public)")
            return classified
        default:
            let summary = Self.errorSummary(from: result.data)
            Self.logger.warning("PUT /me/player (transfer) -> HTTP \(result.response.statusCode) \(summary, privacy: .public)")
            return .unavailable
        }
    }

    func setRepeatMode(
        _ mode: RepeatMode,
        deviceID: String? = nil,
        expectedSessionGeneration: UInt64? = nil
    ) async -> SpotifyPlaybackWriteResult {
        var path = "/me/player/repeat?state=\(mode.spotifyRepeatState)"
        let trimmedDeviceID = Self.trimmedNonEmpty(deviceID)
        if let trimmedDeviceID,
           let encodedDeviceID = trimmedDeviceID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "&device_id=\(encodedDeviceID)"
        }

        guard let result = await requestResponse(
            method: "PUT",
            path: path,
            expectedSessionGeneration: expectedSessionGeneration
        ) else {
            Self.logger.warning("PUT /me/player/repeat state=\(mode.spotifyRepeatState, privacy: .public) returned unavailable (no HTTP response)")
            return .unavailable
        }

        switch result.response.statusCode {
        case 200..<300:
            Self.logger.info("PUT /me/player/repeat state=\(mode.spotifyRepeatState, privacy: .public) hasDeviceID=\(trimmedDeviceID != nil) -> \(result.response.statusCode) succeeded")
            return .succeeded
        case 404:
            let summary = Self.errorSummary(from: result.data)
            Self.logger.warning("PUT /me/player/repeat state=\(mode.spotifyRepeatState, privacy: .public) hasDeviceID=\(trimmedDeviceID != nil) -> 404 \(summary, privacy: .public)")
            return .noActiveDevice
        case 403:
            let classified = Self.classifyForbiddenWriteError(from: result.data)
            let summary = Self.errorSummary(from: result.data)
            Self.logger.warning("PUT /me/player/repeat state=\(mode.spotifyRepeatState, privacy: .public) hasDeviceID=\(trimmedDeviceID != nil) -> 403 (\(String(describing: classified), privacy: .public)) \(summary, privacy: .public)")
            return classified
        default:
            let summary = Self.errorSummary(from: result.data)
            Self.logger.warning("PUT /me/player/repeat state=\(mode.spotifyRepeatState, privacy: .public) hasDeviceID=\(trimmedDeviceID != nil) -> HTTP \(result.response.statusCode) \(summary, privacy: .public)")
            return .unavailable
        }
    }

    private struct TransferPlaybackBody: Encodable {
        let deviceIDs: [String]
        let play: Bool

        enum CodingKeys: String, CodingKey {
            case deviceIDs = "device_ids"
            case play
        }
    }

    private struct DevicesResponse: Decodable {
        let devices: [PlayerStateResponse.Device]
    }

    private struct PlayerStateResponse: Decodable {
        struct Device: Decodable {
            let id: String?
            let name: String?
            let type: String?
            let isActive: Bool?
            let isRestricted: Bool?

            enum CodingKeys: String, CodingKey {
                case id
                case name
                case type
                case isActive = "is_active"
                case isRestricted = "is_restricted"
            }
        }

        struct LinkedFrom: Decodable {
            let uri: String?
            let id: String?
        }

        struct Item: Decodable {
            let uri: String?
            let id: String?
            let name: String?
            let linkedFrom: LinkedFrom?

            enum CodingKeys: String, CodingKey {
                case uri
                case id
                case name
                case linkedFrom = "linked_from"
            }
        }

        let repeatState: String
        let device: Device?
        let item: Item?

        enum CodingKeys: String, CodingKey {
            case repeatState = "repeat_state"
            case device
            case item
        }
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        return trimmed
    }

    private static func normalizedItemURI(uri: String?, id: String?) -> String? {
        if let uri = trimmedNonEmpty(uri) {
            return uri
        }
        if let id = trimmedNonEmpty(id) {
            return "spotify:track:\(id)"
        }
        return nil
    }

    private static func errorSummary(from data: Data) -> String {
        if let envelope = try? JSONDecoder().decode(APIErrorEnvelope.self, from: data) {
            let reason = envelope.error.reason ?? "none"
            let message = envelope.error.message ?? "none"
            return "reason=\(reason) message=\(message)"
        }
        return "bodyBytes=\(data.count)"
    }

    private struct APIErrorEnvelope: Decodable {
        struct Payload: Decodable {
            let message: String?
            let reason: String?
        }
        let error: Payload
    }

    private static func isInsufficientScopeError(from data: Data, envelope: APIErrorEnvelope?) -> Bool {
        if let message = envelope?.error.message,
           message.localizedCaseInsensitiveContains("insufficient client scope")
            || message.localizedCaseInsensitiveContains("missing required scope") {
            return true
        }
        if let body = String(data: data, encoding: .utf8),
           body.localizedCaseInsensitiveContains("insufficient client scope") {
            return true
        }
        return false
    }

    private static func classifyForbiddenReadError(from data: Data) -> SpotifyPlaybackReadResult {
        let envelope = try? JSONDecoder().decode(APIErrorEnvelope.self, from: data)
        if isInsufficientScopeError(from: data, envelope: envelope) {
            return .insufficientScope
        }
        return .forbidden
    }

    private static func classifyForbiddenWriteError(from data: Data) -> SpotifyPlaybackWriteResult {
        let envelope = try? JSONDecoder().decode(APIErrorEnvelope.self, from: data)
        if envelope?.error.reason?.uppercased() == "PREMIUM_REQUIRED"
            || envelope?.error.message?.localizedCaseInsensitiveContains("premium required") == true {
            return .premiumRequired
        }
        if isInsufficientScopeError(from: data, envelope: envelope) {
            return .insufficientScope
        }
        return .forbidden
    }

    private func request(
        method: String,
        path: String
    ) async -> Data? {
        guard let result = await requestResponse(method: method, path: path),
              (200..<300).contains(result.response.statusCode)
        else { return nil }
        return result.data
    }

    private func canDispatchNow(scheduledRetryDeadline: Date?) -> Bool {
        if let scheduledRetryDeadline {
            // A retry that just finished sleeping its own Retry-After window
            // may proceed unless a later 429 pushed the shared backoff further.
            return rateLimitBackoffUntil <= scheduledRetryDeadline
        }
        return nowProvider() >= rateLimitBackoffUntil
    }

    /// 401 and 429 carry separate retry budgets so a 401 -> 429 -> 401 sequence
    /// cannot loop. Every request and its retries are bound to the originating
    /// session generation so a 401/429 from a disconnected account can never be
    /// retried under a replacement account.
    private func requestResponse(
        method: String,
        path: String,
        body: Data? = nil,
        contentType: String? = nil,
        allowUnauthorizedRetry: Bool = true,
        allowRateLimitRetry: Bool = true,
        expectedSessionGeneration: UInt64? = nil,
        scheduledRetryDeadline: Date? = nil
    ) async -> (data: Data, response: HTTPURLResponse)? {
        guard canDispatchNow(scheduledRetryDeadline: scheduledRetryDeadline) else {
            Self.logger.warning("\(method, privacy: .public) \(path, privacy: .public) blocked by shared 429 rate-limit backoff")
            return nil
        }

        let sessionGeneration = expectedSessionGeneration ?? tokenProvider.currentSessionGeneration
        guard tokenProvider.currentSessionGeneration == sessionGeneration else { return nil }

        guard let accessToken = await tokenProvider.validAccessToken(forceRefresh: false) else {
            Self.logger.warning("\(method, privacy: .public) \(path, privacy: .public) aborted: validAccessToken returned nil")
            return nil
        }
        guard tokenProvider.currentSessionGeneration == sessionGeneration,
              canDispatchNow(scheduledRetryDeadline: scheduledRetryDeadline),
              let url = URL(string: "\(Self.baseURL)\(path)")
        else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = body
            if let contentType {
                request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            }
        }

        do {
            let (data, httpResponse) = try await httpClient.data(for: request)
            guard tokenProvider.currentSessionGeneration == sessionGeneration else { return nil }

            if httpResponse.statusCode == 401, allowUnauthorizedRetry {
                _ = await tokenProvider.validAccessToken(forceRefresh: true)
                guard tokenProvider.currentSessionGeneration == sessionGeneration else { return nil }
                return await self.requestResponse(
                    method: method,
                    path: path,
                    body: body,
                    contentType: contentType,
                    allowUnauthorizedRetry: false,
                    allowRateLimitRetry: allowRateLimitRetry,
                    expectedSessionGeneration: sessionGeneration
                )
            }

            if httpResponse.statusCode == 429 {
                let rawDelay = Self.rawRetryDelay(from: httpResponse)
                let deadline = nowProvider().addingTimeInterval(rawDelay)
                if deadline > rateLimitBackoffUntil {
                    rateLimitBackoffUntil = deadline
                }

                if allowRateLimitRetry, rawDelay <= Self.maxRetryAfter {
                    do {
                        try await Task.sleep(nanoseconds: UInt64(rawDelay * 1_000_000_000))
                    } catch {
                        // Cancelled: the user already skipped past this track.
                        return nil
                    }
                    guard tokenProvider.currentSessionGeneration == sessionGeneration else { return nil }
                    return await self.requestResponse(
                        method: method,
                        path: path,
                        body: body,
                        contentType: contentType,
                        allowUnauthorizedRetry: allowUnauthorizedRetry,
                        allowRateLimitRetry: false,
                        expectedSessionGeneration: sessionGeneration,
                        scheduledRetryDeadline: deadline
                    )
                }

                return nil
            }

            return (data, httpResponse)
        } catch {
            Self.logger.warning("\(method, privacy: .public) \(path, privacy: .public) transport error: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Spotify sends Retry-After as integer seconds; the RFC 9110 HTTP-date
    /// form falls back to the default rather than failing.
    private static func rawRetryDelay(from response: HTTPURLResponse) -> TimeInterval {
        let header = response.value(forHTTPHeaderField: "Retry-After")
        let delay = header.flatMap(Int.init).map(TimeInterval.init) ?? defaultRetryAfter
        return max(0, delay)
    }
}
