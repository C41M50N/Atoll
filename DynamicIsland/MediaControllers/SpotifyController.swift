/*
 * Atoll (DynamicIsland)
 * Copyright (C) 2024-2026 Atoll Contributors
 *
 * Originally from boring.notch project
 * Modified and adapted for Atoll (DynamicIsland)
 * See NOTICE for details.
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
import Foundation
import os
import SwiftUI
import SystemConfiguration

class SpotifyController: MediaControllerProtocol {
    static let bundleIdentifier = "com.spotify.client"
    private static let repeatLogger = os.Logger(subsystem: "com.Ebullioscopic.Atoll", category: "SpotifyRepeat")

    // MARK: - Properties
    @Published private var playbackState: PlaybackState = PlaybackState(
        bundleIdentifier: SpotifyController.bundleIdentifier
    )

    var playbackStatePublisher: AnyPublisher<PlaybackState, Never> {
        $playbackState.eraseToAnyPublisher()
    }

    var isWorking: Bool {
        true
    }

    private var notificationTask: Task<Void, Never>?
    private var sessionChangeCancellable: AnyCancellable?
    private var webAPIAuthCancellable: AnyCancellable?

    // Constant for time between command and update
    private let commandUpdateDelay: Duration
    private let repeatCommandDebounceDelay: Duration
    private let shuffleCommandDebounceDelay: Duration
    private let repeatStateSyncInterval: TimeInterval
    private let optimisticRepeatHoldDuration: TimeInterval
    private let optimisticShuffleHoldDuration: TimeInterval
    private let commandExecutor: (String) async -> Void
    private let playbackInfoFetcher: () async throws -> NSAppleEventDescriptor?
    private let repeatControllerProvider: @MainActor () -> any SpotifyRepeatControlling
    private let localHostNamesProvider: () -> [String]

    private struct ConfirmedRepeatHold {
        let target: RepeatMode
        var holdUntil: Date
    }

    private struct ConfirmedShuffleHold {
        let target: Bool
        var holdUntil: Date
    }

    private var playbackInfoFetchGeneration: UInt64 = 0
    private var lastAppliedPlaybackInfoGeneration: UInt64 = 0
    private var shuffleRequestGeneration: UInt64 = 0
    private var desiredShuffleTarget: Bool?
    private var inFlightShuffleTarget: Bool?
    private var confirmedShuffleHold: ConfirmedShuffleHold?
    private var shuffleWriteWorkerTask: Task<Void, Never>?
    private var shuffleHoldReconcileTask: Task<Void, Never>?
    private var repeatRequestGeneration: UInt64 = 0
    private var lastConfirmedRepeatMode: RepeatMode = .off
    private var lastConfirmedRepeatHoldUntil: Date = .distantPast
    private var desiredRepeatTarget: RepeatMode?
    private var desiredRepeatSessionGeneration: UInt64?
    private var inFlightRepeatTarget: RepeatMode?
    private var inFlightRepeatSessionGeneration: UInt64?
    private var pendingProvisionalClickCount: Int = 0
    private var pendingProvisionalClickSessionGeneration: UInt64?
    private var repeatWriteWorkerTask: Task<Void, Never>?
    private var repeatSyncTask: Task<SpotifyPlaybackReadResult?, Never>?
    private var repeatSyncToken: UInt64 = 0
    private var isRepeatSyncInFlight: Bool = false
    /// Track URI and session generation captured when the currently in-flight
    /// `repeatSyncTask` started, so preflight only reuses it when both still match.
    private var inFlightSyncContext: (trackURI: String?, sessionGeneration: UInt64)?
    /// Retains a startup/background `GET /me/player` result that completed
    /// while a write was waiting in its debounce window, labeled with the track
    /// URI and session generation active when the GET started.
    private var bufferedSyncResultForWrite: (trackURI: String?, sessionGeneration: UInt64, result: SpotifyPlaybackReadResult)?
    private var lastRepeatSyncDate: Date = .distantPast
    private var lastObservedAppleScriptRepeating: Bool?
    private var currentDisplayedTrackURI: String?
    private var verifiedSessionTrackURI: String?
    private var verifiedDeviceID: String?
    private var verifiedSessionGeneration: UInt64?
    /// True when `verifiedDeviceID` was discovered as an inactive local Mac
    /// Connect device (e.g. while Spotify Desktop is paused and `GET /me/player`
    /// returned 204), allowing one silent `PUT /me/player` (`play: false`) wake
    /// attempt if `PUT /me/player/repeat` initially returns 404.
    private var verifiedDeviceNeedsActivation: Bool = false
    private var hasResolvedWebAPIRepeatForCurrentRun: Bool = true
    private var confirmedRepeatHold: ConfirmedRepeatHold?
    private var isWebAPIWriteFallbackActive: Bool = false

    private var lastArtworkURL: String?
    private var artworkFetchTask: Task<Void, Never>?
    private var lastPublishedTrackURI: String?
    private var artworkRecheckTask: Task<Void, Never>?
    private var canvasFetchTask: Task<Void, Never>?
    private var currentCanvasTrackURI: String?
    private var lastCanvasRequestTrackURI: String?
    private var lastCanvasRequestDate: Date = .distantPast
    private let canvasResolver = SpotifyCanvasResolver()
    private let trackMetadataResolver = SpotifyTrackMetadataResolver()
    private var artistMetadataFetchTask: Task<Void, Never>?
    private var currentArtistTrackURI: String?

    init(
        commandUpdateDelay: Duration = .milliseconds(25),
        repeatCommandDebounceDelay: Duration = .milliseconds(120),
        shuffleCommandDebounceDelay: Duration = .milliseconds(80),
        repeatStateSyncInterval: TimeInterval = 3.0,
        optimisticRepeatHoldDuration: TimeInterval = 3.0,
        optimisticShuffleHoldDuration: TimeInterval = 0.6,
        startsObservers: Bool = true,
        commandExecutor: ((String) async -> Void)? = nil,
        playbackInfoFetcher: (() async throws -> NSAppleEventDescriptor?)? = nil,
        repeatController: (any SpotifyRepeatControlling)? = nil,
        localHostNamesProvider: (() -> [String])? = nil
    ) {
        self.commandUpdateDelay = commandUpdateDelay
        self.repeatCommandDebounceDelay = repeatCommandDebounceDelay
        self.shuffleCommandDebounceDelay = shuffleCommandDebounceDelay
        self.repeatStateSyncInterval = repeatStateSyncInterval
        self.optimisticRepeatHoldDuration = optimisticRepeatHoldDuration
        self.optimisticShuffleHoldDuration = optimisticShuffleHoldDuration
        self.commandExecutor = commandExecutor ?? Self.executeSpotifyCommand
        self.playbackInfoFetcher = playbackInfoFetcher ?? Self.fetchSpotifyPlaybackInfo
        self.repeatControllerProvider = { repeatController ?? SpotifyLibraryManager.shared }
        self.localHostNamesProvider = localHostNamesProvider ?? Self.currentMacHostNames

        guard startsObservers else { return }

        setupPlaybackStateChangeObserver()
        setupSessionChangeObserver()
        setupWebAPIAuthObserver()
        Task {
            if isActive() {
                await updatePlaybackInfo()
            }
        }
    }

    private func setupPlaybackStateChangeObserver() {
        notificationTask = Task { @Sendable [weak self] in
            let notifications = DistributedNotificationCenter.default().notifications(
                named: NSNotification.Name("com.spotify.client.PlaybackStateChanged")
            )

            for await _ in notifications {
                await self?.updatePlaybackInfo()
            }
        }
    }

    private func setupSessionChangeObserver() {
        sessionChangeCancellable = NotificationCenter.default.publisher(for: .spotifyCanvasSessionDidChange)
            .sink { [weak self] _ in
                self?.lastCanvasRequestTrackURI = nil
                self?.lastCanvasRequestDate = .distantPast
                self?.artistMetadataFetchTask?.cancel()
                self?.artistMetadataFetchTask = nil
                self?.currentArtistTrackURI = nil
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    var updatedState = self.playbackState
                    updatedState.liveArtworkURL = nil
                    self.playbackState = updatedState
                }
                Task {
                    await self?.trackMetadataResolver.clearCache()
                    await self?.updatePlaybackInfo()
                }
            }
    }

    private func setupWebAPIAuthObserver() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.webAPIAuthCancellable = Publishers.CombineLatest(
                SpotifyLibraryManager.shared.$isAuthenticated,
                SpotifyLibraryManager.shared.$needsReconnectForPlaybackScopes
            )
            .dropFirst()
            .removeDuplicates { $0 == $1 }
            // `@Published` emits in `willSet`; hopping to the next main-queue
            // turn ensures `canUsePlaybackAPI` reflects the committed values
            // before scheduling the initial repeat sync.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isAuthenticated, needsReconnect in
                self?.handleWebAPIAuthStateChange(
                    isAuthenticated: isAuthenticated,
                    needsReconnect: needsReconnect
                )
            }
        }
    }

    @MainActor
    private func clearVerifiedSession() {
        verifiedSessionTrackURI = nil
        verifiedDeviceID = nil
        verifiedSessionGeneration = nil
        verifiedDeviceNeedsActivation = false
    }

    @MainActor
    func handleWebAPIAuthStateChange(isAuthenticated: Bool, needsReconnect: Bool) {
        isWebAPIWriteFallbackActive = false
        clearVerifiedSession()
        bufferedSyncResultForWrite = nil
        lastRepeatSyncDate = .distantPast

        if isAuthenticated && !needsReconnect {
            if lastObservedAppleScriptRepeating == true {
                hasResolvedWebAPIRepeatForCurrentRun = false
                scheduleRepeatModeSyncIfNeeded(force: true)
            }
        } else {
            repeatSyncToken &+= 1
            repeatSyncTask?.cancel()
            repeatSyncTask = nil
            isRepeatSyncInFlight = false
            inFlightSyncContext = nil
            confirmedRepeatHold = nil
            lastConfirmedRepeatHoldUntil = .distantPast
            hasResolvedWebAPIRepeatForCurrentRun = true

            // If a write worker is actively handling an insufficient-scope 403
            // while still authenticated, leave `desiredRepeatTarget` intact so
            // the worker consumes the click via AppleScript fallback instead of
            // dropping it. Only discard queued writes on full disconnect.
            if !isAuthenticated {
                desiredRepeatTarget = nil
                desiredRepeatSessionGeneration = nil
                pendingProvisionalClickCount = 0
                pendingProvisionalClickSessionGeneration = nil
                let fallbackMode: RepeatMode = (lastObservedAppleScriptRepeating ?? false) ? .all : .off
                lastConfirmedRepeatMode = fallbackMode
                if playbackState.repeatMode != fallbackMode {
                    var updated = playbackState
                    updated.repeatMode = fallbackMode
                    playbackState = updated
                }
            } else if repeatWriteWorkerTask == nil, playbackState.repeatMode == .one {
                let fallbackMode: RepeatMode = (lastObservedAppleScriptRepeating ?? false) ? .all : .off
                lastConfirmedRepeatMode = fallbackMode
                var updated = playbackState
                updated.repeatMode = fallbackMode
                playbackState = updated
            }
        }
    }

    deinit {
        notificationTask?.cancel()
        artworkFetchTask?.cancel()
        artworkRecheckTask?.cancel()
        canvasFetchTask?.cancel()
        artistMetadataFetchTask?.cancel()
        shuffleWriteWorkerTask?.cancel()
        shuffleHoldReconcileTask?.cancel()
        repeatWriteWorkerTask?.cancel()
        repeatSyncTask?.cancel()
        sessionChangeCancellable?.cancel()
        webAPIAuthCancellable?.cancel()
    }

    // MARK: - Protocol Implementation
    func play() async { await executeCommand("play") }
    func pause() async { await executeCommand("pause") }
    func togglePlay() async { await executeCommand("playpause") }
    func nextTrack() async { await executeAndRefresh("next track") }

    func previousTrack() async {
        await executeAndRefresh("previous track")
    }

    func seek(to time: Double) async {
        await executeAndRefresh("set player position to \(time)")
    }

    func toggleShuffle() async {
        let workerToAwait: Task<Void, Never>? = await MainActor.run {
            let target = !self.playbackState.isShuffled
            self.shuffleRequestGeneration &+= 1
            self.desiredShuffleTarget = target
            self.confirmedShuffleHold = nil
            self.shuffleHoldReconcileTask?.cancel()
            self.shuffleHoldReconcileTask = nil

            var updated = self.playbackState
            updated.isShuffled = target
            self.playbackState = updated

            if self.shuffleWriteWorkerTask == nil {
                self.shuffleWriteWorkerTask = Task { [weak self] in
                    await self?.drainShuffleWriteQueue()
                }
            }

            return self.shuffleWriteWorkerTask
        }

        await workerToAwait?.value
    }

    /// Serializes exact `set shuffling to true/false` AppleScript writes while
    /// coalescing rapid clicks and holding the optimistic state briefly so
    /// lagging Spotify notifications cannot flicker the shuffle button.
    private func drainShuffleWriteQueue() async {
        if shuffleCommandDebounceDelay > .zero {
            do {
                try await Task.sleep(for: shuffleCommandDebounceDelay)
            } catch {
                await MainActor.run {
                    self.desiredShuffleTarget = nil
                    self.inFlightShuffleTarget = nil
                    self.shuffleWriteWorkerTask = nil
                }
                return
            }
        }

        while true {
            let targetToDispatch: Bool? = await MainActor.run {
                guard let target = self.desiredShuffleTarget else {
                    self.inFlightShuffleTarget = nil
                    self.shuffleWriteWorkerTask = nil
                    return nil
                }
                self.desiredShuffleTarget = nil
                self.inFlightShuffleTarget = target
                return target
            }

            guard let target = targetToDispatch else { return }

            await executeCommand("set shuffling to \(target ? "true" : "false")")

            let postWrite: (continueLoop: Bool, generation: UInt64) = await MainActor.run {
                self.inFlightShuffleTarget = nil
                if self.desiredShuffleTarget != nil {
                    return (true, self.shuffleRequestGeneration)
                }
                let generation = self.shuffleRequestGeneration
                self.shuffleWriteWorkerTask = nil
                if self.optimisticShuffleHoldDuration > 0 {
                    self.confirmedShuffleHold = ConfirmedShuffleHold(
                        target: target,
                        holdUntil: Date().addingTimeInterval(self.optimisticShuffleHoldDuration)
                    )
                } else {
                    self.confirmedShuffleHold = nil
                }
                return (false, generation)
            }

            if postWrite.continueLoop {
                continue
            }

            if commandUpdateDelay > .zero {
                try? await Task.sleep(for: commandUpdateDelay)
            }
            await updatePlaybackInfo()

            await MainActor.run {
                guard self.shuffleRequestGeneration == postWrite.generation,
                      self.desiredShuffleTarget == nil,
                      self.inFlightShuffleTarget == nil,
                      let hold = self.confirmedShuffleHold
                else { return }

                let remaining = hold.holdUntil.timeIntervalSinceNow
                let generation = postWrite.generation
                self.shuffleHoldReconcileTask?.cancel()
                self.shuffleHoldReconcileTask = Task { [weak self] in
                    if remaining > 0 {
                        try? await Task.sleep(for: .seconds(remaining))
                    }
                    guard !Task.isCancelled, let self else { return }
                    let shouldReconcile = await MainActor.run {
                        self.shuffleRequestGeneration == generation
                            && self.desiredShuffleTarget == nil
                            && self.inFlightShuffleTarget == nil
                            && self.confirmedShuffleHold != nil
                    }
                    if shouldReconcile {
                        await self.updatePlaybackInfo()
                    }
                }
            }
            return
        }
    }

    func toggleRepeat() async {
        let dispatch: (workerToAwait: Task<Void, Never>?, fallbackAppleScript: Bool) = await MainActor.run {
            let controller = self.repeatControllerProvider()
            let shouldUseWebAPI = controller.canUsePlaybackAPI && !self.isWebAPIWriteFallbackActive
            self.repeatRequestGeneration &+= 1

            guard shouldUseWebAPI else {
                self.desiredRepeatTarget = nil
                self.desiredRepeatSessionGeneration = nil
                self.pendingProvisionalClickCount = 0
                self.pendingProvisionalClickSessionGeneration = nil
                self.confirmedRepeatHold = nil
                if !self.isRepeatSyncInFlight {
                    self.repeatSyncToken &+= 1
                    self.repeatSyncTask?.cancel()
                    self.repeatSyncTask = nil
                }
                return (nil, true)
            }

            let currentSession = controller.currentSessionGeneration
            let alreadyQueuedForCurrentSession =
                self.desiredRepeatSessionGeneration == currentSession && self.desiredRepeatTarget != nil
            let replacingEarlierSessionClick = !alreadyQueuedForCurrentSession && (
                (self.desiredRepeatSessionGeneration != nil && self.desiredRepeatSessionGeneration != currentSession)
                || (self.inFlightRepeatSessionGeneration != nil && self.inFlightRepeatSessionGeneration != currentSession)
            )

            let targetMode: RepeatMode
            if replacingEarlierSessionClick {
                // Only reset on the FIRST click for the replacement session;
                // subsequent clicks for the same session accumulate normally
                // and resolve from the replacement account's GET snapshot.
                let localBase: RepeatMode = (self.lastObservedAppleScriptRepeating ?? false) ? .all : .off
                targetMode = localBase.nextMode
                self.pendingProvisionalClickCount = 1
                self.pendingProvisionalClickSessionGeneration = currentSession
                self.hasResolvedWebAPIRepeatForCurrentRun = false
                self.clearVerifiedSession()
            } else {
                targetMode = self.playbackState.repeatMode.nextMode
                if self.pendingProvisionalClickCount > 0
                    || (!self.hasResolvedWebAPIRepeatForCurrentRun && self.lastObservedAppleScriptRepeating == true) {
                    self.pendingProvisionalClickCount += 1
                }
            }

            self.desiredRepeatTarget = targetMode
            self.desiredRepeatSessionGeneration = currentSession
            self.confirmedRepeatHold = nil

            // Cancel any sleeping trailing sync, but keep an already in-flight
            // read alive so the worker can reuse it for session/provisional
            // verification instead of firing a duplicate GET.
            if !self.isRepeatSyncInFlight {
                self.repeatSyncToken &+= 1
                self.repeatSyncTask?.cancel()
                self.repeatSyncTask = nil
            }

            var updated = self.playbackState
            updated.repeatMode = targetMode
            self.playbackState = updated

            if self.repeatWriteWorkerTask == nil {
                self.repeatWriteWorkerTask = Task { [weak self] in
                    await self?.drainRepeatWriteQueue()
                }
            }

            return (self.repeatWriteWorkerTask, false)
        }

        guard !dispatch.fallbackAppleScript else {
            await executeAndRefresh("set repeating to not repeating")
            return
        }

        await dispatch.workerToAwait?.value
    }

    /// Serializes `PUT /me/player/repeat` dispatches so an older in-flight
    /// request can never complete on Spotify after a newer click, while
    /// coalescing multiple rapid clicks into the latest queued target.
    private func drainRepeatWriteQueue() async {
        if repeatCommandDebounceDelay > .zero {
            do {
                try await Task.sleep(for: repeatCommandDebounceDelay)
            } catch {
                await MainActor.run {
                    self.desiredRepeatTarget = nil
                    self.desiredRepeatSessionGeneration = nil
                    self.inFlightRepeatTarget = nil
                    self.pendingProvisionalClickCount = 0
                    self.pendingProvisionalClickSessionGeneration = nil
                    self.repeatWriteWorkerTask = nil
                }
                return
            }
        }

        while true {
            // Re-verify session and unrestricted desktop device before EVERY
            // dispatch so track, device, or account changes while an earlier
            // PUT was in flight cannot send a follow-up PUT without a verified
            // target on the originating session.
            let preflight = await resolveSessionBeforeWriteIfNeeded()
            switch preflight {
            case .proceed:
                break
            case .retryPreflight:
                continue
            case .fallbackAppleScript(let command):
                await executeAndRefresh(command)
                return
            case .reconcileUnavailable(let repeatGeneration, let sessionGeneration):
                await reconcileAfterUnavailableWrite(
                    repeatGeneration: repeatGeneration,
                    sessionGeneration: sessionGeneration
                )
                return
            case .stop:
                return
            }

            enum ClaimResult {
                case dispatch(
                    controller: any SpotifyRepeatControlling,
                    target: RepeatMode,
                    deviceID: String?,
                    canActivateInactiveDevice: Bool,
                    sessionGeneration: UInt64
                )
                case retryPreflight
                case fallbackAppleScript(String)
                case stop
            }

            let claim: ClaimResult = await MainActor.run {
                guard let target = self.desiredRepeatTarget else {
                    self.inFlightRepeatTarget = nil
                    self.desiredRepeatSessionGeneration = nil
                    self.repeatWriteWorkerTask = nil
                    return .stop
                }
                let controller = self.repeatControllerProvider()
                let currentSession = controller.currentSessionGeneration

                // Never dispatch a click queued under a previous account after
                // disconnect or account replacement.
                if let queuedSession = self.desiredRepeatSessionGeneration,
                   queuedSession != currentSession {
                    self.desiredRepeatTarget = nil
                    self.desiredRepeatSessionGeneration = nil
                    self.inFlightRepeatTarget = nil
                    self.pendingProvisionalClickCount = 0
                    self.pendingProvisionalClickSessionGeneration = nil
                    self.clearVerifiedSession()
                    self.confirmedRepeatHold = nil
                    self.lastConfirmedRepeatHoldUntil = .distantPast
                    self.repeatWriteWorkerTask = nil
                    let fallbackMode: RepeatMode = (self.lastObservedAppleScriptRepeating ?? false) ? .all : .off
                    self.lastConfirmedRepeatMode = fallbackMode
                    if self.playbackState.repeatMode != fallbackMode {
                        var updated = self.playbackState
                        updated.repeatMode = fallbackMode
                        self.playbackState = updated
                    }
                    return .stop
                }

                // If Web API eligibility was lost during debounce (e.g. a
                // background GET received insufficient scope), route the click
                // through AppleScript fallback rather than swallowing it.
                guard controller.canUsePlaybackAPI && !self.isWebAPIWriteFallbackActive else {
                    Self.repeatLogger.info("Claim falling back to AppleScript: webAPIEligible=\(controller.canUsePlaybackAPI) fallbackCached=\(self.isWebAPIWriteFallbackActive)")
                    let command = self.prepareAppleScriptFallback(finalDesiredTarget: target)
                    return .fallbackAppleScript(command)
                }

                // Enforce concrete, same-session desktop verification right at
                // claim time as well, so a track/session change between
                // preflight and claim can never dispatch without a device_id.
                if let displayedTrack = self.currentDisplayedTrackURI,
                   (self.verifiedSessionTrackURI != displayedTrack
                    || self.verifiedDeviceID == nil
                    || self.verifiedSessionGeneration != currentSession) {
                    return .retryPreflight
                }

                let canActivateInactiveDevice = self.verifiedDeviceNeedsActivation
                self.verifiedDeviceNeedsActivation = false
                self.desiredRepeatTarget = nil
                self.desiredRepeatSessionGeneration = nil
                self.inFlightRepeatTarget = target
                self.inFlightRepeatSessionGeneration = currentSession
                return .dispatch(
                    controller: controller,
                    target: target,
                    deviceID: self.verifiedDeviceID,
                    canActivateInactiveDevice: canActivateInactiveDevice,
                    sessionGeneration: currentSession
                )
            }

            let step: (
                controller: any SpotifyRepeatControlling,
                target: RepeatMode,
                deviceID: String?,
                canActivateInactiveDevice: Bool,
                sessionGeneration: UInt64
            )
            switch claim {
            case .dispatch(let controller, let target, let deviceID, let canActivateInactiveDevice, let sessionGeneration):
                step = (controller, target, deviceID, canActivateInactiveDevice, sessionGeneration)
            case .retryPreflight:
                continue
            case .fallbackAppleScript(let command):
                await executeAndRefresh(command)
                return
            case .stop:
                return
            }

            var result = await step.controller.setRepeatMode(
                step.target,
                deviceID: step.deviceID,
                expectedSessionGeneration: step.sessionGeneration
            )

            // If this Mac's Spotify Desktop Connect device was idle/inactive
            // (no other device active) and Spotify returned 404 NO_ACTIVE_DEVICE,
            // wake the device silently (`play: false`) and retry the repeat write once.
            if result == .noActiveDevice,
               step.canActivateInactiveDevice,
               let deviceID = step.deviceID {
                let stillSameSession = await MainActor.run {
                    step.controller.currentSessionGeneration == step.sessionGeneration
                }
                if stillSameSession {
                    Self.repeatLogger.info("Inactive local Mac device returned 404 on repeat PUT; attempting silent transfer wake (play=false)")
                    let transferResult = await step.controller.transferPlayback(
                        to: deviceID,
                        play: false,
                        expectedSessionGeneration: step.sessionGeneration
                    )
                    if transferResult == .succeeded {
                        let sessionStillValid = await MainActor.run {
                            step.controller.currentSessionGeneration == step.sessionGeneration
                        }
                        if sessionStillValid {
                            result = await step.controller.setRepeatMode(
                                step.target,
                                deviceID: deviceID,
                                expectedSessionGeneration: step.sessionGeneration
                            )
                        }
                    } else if transferResult == .insufficientScope || transferResult == .premiumRequired {
                        result = transferResult
                    }
                }
            }

            enum PostWriteAction {
                case continueLoop
                case finish
                case fallbackAppleScript(String)
                case reconcileUnavailable(repeatGeneration: UInt64, sessionGeneration: UInt64)
            }

            let action: PostWriteAction = await MainActor.run {
                self.inFlightRepeatTarget = nil
                self.inFlightRepeatSessionGeneration = nil
                let sessionChanged = step.controller.currentSessionGeneration != step.sessionGeneration
                if sessionChanged {
                    // Drop any clicks queued under the superseded session, but
                    // continue if a fresh click was queued under the new one.
                    if let queuedSession = self.desiredRepeatSessionGeneration,
                       queuedSession == step.controller.currentSessionGeneration,
                       self.desiredRepeatTarget != nil {
                        return .continueLoop
                    }
                    self.desiredRepeatTarget = nil
                    self.desiredRepeatSessionGeneration = nil
                    self.pendingProvisionalClickCount = 0
                    self.pendingProvisionalClickSessionGeneration = nil
                    self.confirmedRepeatHold = nil
                    self.lastConfirmedRepeatHoldUntil = .distantPast
                    self.clearVerifiedSession()
                    self.repeatWriteWorkerTask = nil
                    let fallbackMode: RepeatMode = (self.lastObservedAppleScriptRepeating ?? false) ? .all : .off
                    self.lastConfirmedRepeatMode = fallbackMode
                    if self.playbackState.repeatMode != fallbackMode {
                        var updated = self.playbackState
                        updated.repeatMode = fallbackMode
                        self.playbackState = updated
                    }
                    return .finish
                }

                let hasQueuedFollowUp = self.desiredRepeatTarget != nil

                switch result {
                case .succeeded:
                    let now = Date()
                    let holdUntil = now.addingTimeInterval(self.optimisticRepeatHoldDuration)
                    self.lastConfirmedRepeatMode = step.target
                    self.lastConfirmedRepeatHoldUntil = holdUntil
                    self.hasResolvedWebAPIRepeatForCurrentRun = true
                    self.pendingProvisionalClickCount = 0
                    self.pendingProvisionalClickSessionGeneration = nil
                    self.lastRepeatSyncDate = now
                    if hasQueuedFollowUp {
                        return .continueLoop
                    }
                    self.confirmedRepeatHold = ConfirmedRepeatHold(
                        target: step.target,
                        holdUntil: holdUntil
                    )
                    if self.playbackState.repeatMode != step.target {
                        var updated = self.playbackState
                        updated.repeatMode = step.target
                        self.playbackState = updated
                    }
                    self.repeatWriteWorkerTask = nil
                    return .finish

                case .insufficientScope, .premiumRequired, .forbidden, .noActiveDevice:
                    Self.repeatLogger.warning("Repeat PUT falling back to AppleScript: result=\(String(describing: result), privacy: .public) target=\(step.target.spotifyRepeatState, privacy: .public)")
                    if result == .premiumRequired {
                        self.isWebAPIWriteFallbackActive = true
                    }
                    if result == .noActiveDevice {
                        self.clearVerifiedSession()
                    }
                    let finalDesired = self.desiredRepeatTarget ?? step.target
                    let command = self.prepareAppleScriptFallback(finalDesiredTarget: finalDesired)
                    return .fallbackAppleScript(command)

                case .unavailable:
                    if hasQueuedFollowUp {
                        return .continueLoop
                    }
                    // Capture request & session generations atomically BEFORE
                    // releasing `repeatWriteWorkerTask`, so any newer click
                    // arriving immediately afterward supersedes reconciliation.
                    let capturedRepeatGeneration = self.repeatRequestGeneration
                    let capturedSessionGeneration = step.sessionGeneration
                    self.pendingProvisionalClickCount = 0
                    self.pendingProvisionalClickSessionGeneration = nil
                    self.repeatWriteWorkerTask = nil
                    let now = Date()
                    if now < self.lastConfirmedRepeatHoldUntil {
                        self.confirmedRepeatHold = ConfirmedRepeatHold(
                            target: self.lastConfirmedRepeatMode,
                            holdUntil: self.lastConfirmedRepeatHoldUntil
                        )
                    } else {
                        self.confirmedRepeatHold = nil
                    }
                    var reverted = self.playbackState
                    reverted.repeatMode = self.lastConfirmedRepeatMode
                    self.playbackState = reverted
                    return .reconcileUnavailable(
                        repeatGeneration: capturedRepeatGeneration,
                        sessionGeneration: capturedSessionGeneration
                    )
                }
            }

            switch action {
            case .continueLoop:
                continue
            case .finish:
                return
            case .fallbackAppleScript(let command):
                await executeAndRefresh(command)
                return
            case .reconcileUnavailable(let repeatGeneration, let sessionGeneration):
                await reconcileAfterUnavailableWrite(
                    repeatGeneration: repeatGeneration,
                    sessionGeneration: sessionGeneration
                )
                return
            }
        }
    }

    /// Reconciles after an ambiguous transport failure without letting a stale
    /// AppleScript snapshot or a delayed reconciliation GET overwrite a newer
    /// confirmed repeat mode.
    private func reconcileAfterUnavailableWrite(
        repeatGeneration: UInt64,
        sessionGeneration: UInt64
    ) async {
        let controller: (any SpotifyRepeatControlling)? = await MainActor.run {
            guard self.repeatRequestGeneration == repeatGeneration,
                  self.desiredRepeatTarget == nil,
                  self.inFlightRepeatTarget == nil
            else { return nil }
            let candidate = self.repeatControllerProvider()
            guard candidate.canUsePlaybackAPI,
                  candidate.currentSessionGeneration == sessionGeneration
            else { return nil }
            return candidate
        }

        if let controller,
           case .snapshot(let snapshot) = await controller.playbackState(
               expectedSessionGeneration: sessionGeneration
           ) {
            await MainActor.run {
                guard self.repeatRequestGeneration == repeatGeneration,
                      controller.currentSessionGeneration == sessionGeneration,
                      self.desiredRepeatTarget == nil,
                      self.inFlightRepeatTarget == nil
                else { return }
                guard self.matchesDisplayedPlayback(snapshot) else { return }

                if !snapshot.isDeviceRestricted, let deviceID = snapshot.deviceID, !deviceID.isEmpty {
                    self.verifiedSessionTrackURI = self.currentDisplayedTrackURI
                    self.verifiedDeviceID = deviceID
                    self.verifiedSessionGeneration = sessionGeneration
                    self.verifiedDeviceNeedsActivation = false
                } else {
                    self.clearVerifiedSession()
                }
                self.hasResolvedWebAPIRepeatForCurrentRun = true
                self.lastRepeatSyncDate = Date()

                if !(snapshot.repeatMode == .off && self.lastObservedAppleScriptRepeating == true) {
                    self.lastConfirmedRepeatMode = snapshot.repeatMode
                    let now = Date()
                    if snapshot.repeatMode == .off && self.lastObservedAppleScriptRepeating == false {
                        self.confirmedRepeatHold = nil
                        self.lastConfirmedRepeatHoldUntil = .distantPast
                    } else {
                        let holdUntil = max(
                            self.lastConfirmedRepeatHoldUntil,
                            now.addingTimeInterval(self.optimisticRepeatHoldDuration)
                        )
                        self.lastConfirmedRepeatHoldUntil = holdUntil
                        self.confirmedRepeatHold = ConfirmedRepeatHold(
                            target: snapshot.repeatMode,
                            holdUntil: holdUntil
                        )
                    }
                    if self.playbackState.repeatMode != snapshot.repeatMode {
                        var updated = self.playbackState
                        updated.repeatMode = snapshot.repeatMode
                        self.playbackState = updated
                    }
                }
            }
            return
        }

        // If the Web API is still unreachable (offline / rate-limited), refresh
        // AppleScript only when no confirmed hold window is protecting the
        // reverted mode and no newer click arrived.
        let shouldRefreshAppleScript = await MainActor.run {
            guard self.repeatRequestGeneration == repeatGeneration,
                  self.desiredRepeatTarget == nil,
                  self.inFlightRepeatTarget == nil
            else { return false }
            if let hold = self.confirmedRepeatHold {
                return Date() >= hold.holdUntil
            }
            return true
        }
        if shouldRefreshAppleScript {
            await updatePlaybackInfo()
        }
    }

    private enum PreWriteResolution {
        case proceed
        case retryPreflight
        case fallbackAppleScript(String)
        case reconcileUnavailable(repeatGeneration: UInt64, sessionGeneration: UInt64)
        case stop
    }

    private func resolveSessionBeforeWriteIfNeeded() async -> PreWriteResolution {
        let check: (
            needsRead: Bool,
            desiredSnapshot: RepeatMode?,
            queuedSession: UInt64?,
            displayedTrackAtStart: String?,
            controller: any SpotifyRepeatControlling,
            bufferedResult: SpotifyPlaybackReadResult?,
            inFlightSync: Task<SpotifyPlaybackReadResult?, Never>?
        ) = await MainActor.run {
            let controller = self.repeatControllerProvider()
            guard let desired = self.desiredRepeatTarget else {
                self.repeatWriteWorkerTask = nil
                return (false, nil, nil, nil, controller, nil, nil)
            }
            let currentSession = controller.currentSessionGeneration
            if let queuedSession = self.desiredRepeatSessionGeneration,
               queuedSession != currentSession {
                self.desiredRepeatTarget = nil
                self.desiredRepeatSessionGeneration = nil
                self.pendingProvisionalClickCount = 0
                self.pendingProvisionalClickSessionGeneration = nil
                self.clearVerifiedSession()
                self.confirmedRepeatHold = nil
                self.lastConfirmedRepeatHoldUntil = .distantPast
                self.repeatWriteWorkerTask = nil
                let fallbackMode: RepeatMode = (self.lastObservedAppleScriptRepeating ?? false) ? .all : .off
                self.lastConfirmedRepeatMode = fallbackMode
                if self.playbackState.repeatMode != fallbackMode {
                    var updated = self.playbackState
                    updated.repeatMode = fallbackMode
                    self.playbackState = updated
                }
                return (false, nil, nil, nil, controller, nil, nil)
            }

            let needsSessionMatch = self.currentDisplayedTrackURI != nil
                && (self.verifiedSessionTrackURI != self.currentDisplayedTrackURI
                    || self.verifiedDeviceID == nil
                    || self.verifiedSessionGeneration != currentSession)
            let needsProvisionalResolve = self.pendingProvisionalClickCount > 0
                || (!self.hasResolvedWebAPIRepeatForCurrentRun && self.lastObservedAppleScriptRepeating == true)
            guard needsSessionMatch || needsProvisionalResolve else {
                self.bufferedSyncResultForWrite = nil
                return (false, desired, currentSession, self.currentDisplayedTrackURI, controller, nil, nil)
            }

            var buffered: SpotifyPlaybackReadResult?
            if let cached = self.bufferedSyncResultForWrite,
               cached.trackURI == self.currentDisplayedTrackURI,
               cached.sessionGeneration == currentSession {
                buffered = cached.result
            }
            self.bufferedSyncResultForWrite = nil

            let matchingInFlightSync: Task<SpotifyPlaybackReadResult?, Never>?
            if buffered == nil,
               self.isRepeatSyncInFlight,
               let ctx = self.inFlightSyncContext,
               ctx.trackURI == self.currentDisplayedTrackURI,
               ctx.sessionGeneration == currentSession {
                matchingInFlightSync = self.repeatSyncTask
            } else {
                matchingInFlightSync = nil
            }

            return (
                true,
                desired,
                currentSession,
                self.currentDisplayedTrackURI,
                controller,
                buffered,
                matchingInFlightSync
            )
        }

        guard let desiredSnapshot = check.desiredSnapshot,
              let expectedSession = check.queuedSession else { return .stop }
        guard check.needsRead else { return .proceed }

        let readResult: SpotifyPlaybackReadResult
        if let buffered = check.bufferedResult {
            readResult = buffered
        } else if let existingSync = check.inFlightSync, let existingResult = await existingSync.value {
            readResult = existingResult
        } else {
            readResult = await check.controller.playbackState(expectedSessionGeneration: expectedSession)
        }

        // When Spotify Desktop is paused/idle (`GET /me/player` returns 204) or
        // reports a matching track with `device.id == nil`, query
        // `GET /me/player/devices` to resolve this Mac's concrete Connect device ID
        // before giving up to AppleScript fallback.
        let shouldQueryDevices: Bool = await MainActor.run {
            guard check.controller.currentSessionGeneration == expectedSession,
                  self.currentDisplayedTrackURI == check.displayedTrackAtStart,
                  self.desiredRepeatTarget != nil
            else { return false }

            switch readResult {
            case .noActiveDevice:
                return true
            case .snapshot(let snapshot):
                let hasConcreteDeviceID = !(snapshot.deviceID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                return self.currentDisplayedTrackURI != nil
                    && !hasConcreteDeviceID
                    && !snapshot.isDeviceRestricted
                    && self.matchesDisplayedPlayback(snapshot)
            case .insufficientScope, .forbidden, .unavailable:
                return false
            }
        }

        let devicesResult: SpotifyPlaybackDevicesResult?
        if shouldQueryDevices {
            devicesResult = await check.controller.availableDevices(expectedSessionGeneration: expectedSession)
        } else {
            devicesResult = nil
        }

        return await MainActor.run {
            guard check.controller.currentSessionGeneration == expectedSession else {
                // If a fresh click was queued under the replacement session,
                // clear any stale verification and restart preflight for the
                // new session rather than proceeding unverified.
                self.clearVerifiedSession()
                if let queuedSession = self.desiredRepeatSessionGeneration,
                   queuedSession == check.controller.currentSessionGeneration,
                   self.desiredRepeatTarget != nil {
                    return .retryPreflight
                }
                self.desiredRepeatTarget = nil
                self.desiredRepeatSessionGeneration = nil
                self.pendingProvisionalClickCount = 0
                self.pendingProvisionalClickSessionGeneration = nil
                self.repeatWriteWorkerTask = nil
                let fallbackMode: RepeatMode = (self.lastObservedAppleScriptRepeating ?? false) ? .all : .off
                self.lastConfirmedRepeatMode = fallbackMode
                if self.playbackState.repeatMode != fallbackMode {
                    var updated = self.playbackState
                    updated.repeatMode = fallbackMode
                    self.playbackState = updated
                }
                return .stop
            }

            // If the displayed desktop track changed while awaiting the GET,
            // discard this stale snapshot and re-run preflight for the new track.
            if self.currentDisplayedTrackURI != check.displayedTrackAtStart {
                self.clearVerifiedSession()
                if self.desiredRepeatTarget != nil {
                    return .retryPreflight
                }
                self.repeatWriteWorkerTask = nil
                return .stop
            }

            let effectiveDesired = self.desiredRepeatTarget ?? desiredSnapshot
            let hasInsufficientScope = readResult == .insufficientScope || devicesResult == .insufficientScope
            let stillHasPendingClick = self.desiredRepeatTarget != nil || hasInsufficientScope

            guard stillHasPendingClick else {
                self.repeatWriteWorkerTask = nil
                return .stop
            }

            switch readResult {
            case .snapshot(let snapshot):
                if devicesResult == .insufficientScope {
                    self.clearVerifiedSession()
                    Self.repeatLogger.warning("Preflight falling back to AppleScript: devices lookup returned insufficientScope")
                    let command = self.prepareAppleScriptFallback(finalDesiredTarget: effectiveDesired)
                    return .fallbackAppleScript(command)
                }

                // When a desktop track is displayed, require a concrete,
                // unrestricted device_id matching that playback session so
                // PUT /me/player/repeat cannot target an unrelated player.
                let snapshotDeviceID = snapshot.deviceID?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedDevice: (id: String, needsActivation: Bool)?
                if let snapshotDeviceID, !snapshotDeviceID.isEmpty {
                    resolvedDevice = (snapshotDeviceID, false)
                } else if case .devices(let devices) = devicesResult,
                          let matched = self.resolveLocalDesktopDevice(
                              from: devices,
                              expectedDeviceName: snapshot.deviceName,
                              allowSoleComputerFallback: true
                          ) {
                    resolvedDevice = (matched.id, !matched.isActive)
                } else {
                    resolvedDevice = nil
                }

                let trackMatched = self.matchesDisplayedPlayback(snapshot)
                let requiresConcreteDevice = self.currentDisplayedTrackURI != nil
                guard trackMatched,
                      !snapshot.isDeviceRestricted,
                      (!requiresConcreteDevice || resolvedDevice != nil) else {
                    self.clearVerifiedSession()
                    Self.repeatLogger.warning(
                        "Preflight snapshot falling back to AppleScript: trackMatched=\(trackMatched) restricted=\(snapshot.isDeviceRestricted) hasConcreteDeviceID=\(resolvedDevice != nil)"
                    )
                    let command = self.prepareAppleScriptFallback(finalDesiredTarget: effectiveDesired)
                    return .fallbackAppleScript(command)
                }

                self.verifiedSessionTrackURI = self.currentDisplayedTrackURI
                self.verifiedDeviceID = resolvedDevice?.id
                self.verifiedSessionGeneration = expectedSession
                self.verifiedDeviceNeedsActivation = resolvedDevice?.needsActivation ?? false
                self.hasResolvedWebAPIRepeatForCurrentRun = true
                self.lastRepeatSyncDate = Date()

                let isReplacementSessionClick = self.pendingProvisionalClickCount > 0
                    && self.pendingProvisionalClickSessionGeneration == expectedSession
                if isReplacementSessionClick || !(snapshot.repeatMode == .off && self.lastObservedAppleScriptRepeating == true) {
                    self.lastConfirmedRepeatMode = snapshot.repeatMode
                }

                if self.pendingProvisionalClickCount > 0 {
                    var resolvedTarget = isReplacementSessionClick ? snapshot.repeatMode : self.lastConfirmedRepeatMode
                    for _ in 0..<self.pendingProvisionalClickCount {
                        resolvedTarget = resolvedTarget.nextMode
                    }
                    self.pendingProvisionalClickCount = 0
                    self.pendingProvisionalClickSessionGeneration = nil
                    self.desiredRepeatTarget = resolvedTarget
                    if self.playbackState.repeatMode != resolvedTarget {
                        var updated = self.playbackState
                        updated.repeatMode = resolvedTarget
                        self.playbackState = updated
                    }
                }
                return .proceed

            case .noActiveDevice:
                if case .devices(let devices) = devicesResult,
                   let matched = self.resolveLocalDesktopDevice(
                       from: devices,
                       expectedDeviceName: nil,
                       allowSoleComputerFallback: false
                   ) {
                    Self.repeatLogger.info("GET /me/player returned 204; resolved local Mac device via /me/player/devices (isActive=\(matched.isActive))")
                    self.verifiedSessionTrackURI = self.currentDisplayedTrackURI
                    self.verifiedDeviceID = matched.id
                    self.verifiedSessionGeneration = expectedSession
                    self.verifiedDeviceNeedsActivation = !matched.isActive
                    self.hasResolvedWebAPIRepeatForCurrentRun = true
                    self.lastRepeatSyncDate = Date()

                    if self.pendingProvisionalClickCount > 0 {
                        let isReplacementSessionClick = self.pendingProvisionalClickSessionGeneration == expectedSession
                        let localBase: RepeatMode = (self.lastObservedAppleScriptRepeating ?? false) ? .all : .off
                        var resolvedTarget = isReplacementSessionClick ? localBase : self.lastConfirmedRepeatMode
                        for _ in 0..<self.pendingProvisionalClickCount {
                            resolvedTarget = resolvedTarget.nextMode
                        }
                        self.pendingProvisionalClickCount = 0
                        self.pendingProvisionalClickSessionGeneration = nil
                        self.desiredRepeatTarget = resolvedTarget
                        if self.playbackState.repeatMode != resolvedTarget {
                            var updated = self.playbackState
                            updated.repeatMode = resolvedTarget
                            self.playbackState = updated
                        }
                    }
                    return .proceed
                }

                self.clearVerifiedSession()
                Self.repeatLogger.warning("Preflight falling back to AppleScript: GET /me/player returned 204 and no matching local Mac device was found (devicesResult=\(String(describing: devicesResult), privacy: .public))")
                let command = self.prepareAppleScriptFallback(finalDesiredTarget: effectiveDesired)
                return .fallbackAppleScript(command)

            case .insufficientScope, .forbidden:
                self.clearVerifiedSession()
                Self.repeatLogger.warning("Preflight falling back to AppleScript: readResult=\(String(describing: readResult), privacy: .public)")
                let command = self.prepareAppleScriptFallback(finalDesiredTarget: effectiveDesired)
                return .fallbackAppleScript(command)

            case .unavailable:
                let capturedRepeatGeneration = self.repeatRequestGeneration
                self.desiredRepeatTarget = nil
                self.desiredRepeatSessionGeneration = nil
                self.pendingProvisionalClickCount = 0
                self.pendingProvisionalClickSessionGeneration = nil
                self.repeatWriteWorkerTask = nil
                let now = Date()
                if now < self.lastConfirmedRepeatHoldUntil {
                    self.confirmedRepeatHold = ConfirmedRepeatHold(
                        target: self.lastConfirmedRepeatMode,
                        holdUntil: self.lastConfirmedRepeatHoldUntil
                    )
                } else {
                    self.confirmedRepeatHold = nil
                }
                var reverted = self.playbackState
                reverted.repeatMode = self.lastConfirmedRepeatMode
                self.playbackState = reverted
                return .reconcileUnavailable(
                    repeatGeneration: capturedRepeatGeneration,
                    sessionGeneration: expectedSession
                )
            }
        }
    }

    @MainActor
    private func prepareAppleScriptFallback(finalDesiredTarget: RepeatMode) -> String {
        desiredRepeatTarget = nil
        desiredRepeatSessionGeneration = nil
        inFlightRepeatTarget = nil
        inFlightRepeatSessionGeneration = nil
        pendingProvisionalClickCount = 0
        pendingProvisionalClickSessionGeneration = nil
        confirmedRepeatHold = nil
        lastConfirmedRepeatHoldUntil = .distantPast
        lastRepeatSyncDate = Date()
        repeatWriteWorkerTask = nil

        let fallbackMode: RepeatMode
        let fallbackCommand: String
        if finalDesiredTarget == .off {
            fallbackMode = .off
            fallbackCommand = "set repeating to false"
        } else if lastConfirmedRepeatMode == .off {
            fallbackMode = .all
            fallbackCommand = "set repeating to true"
        } else {
            fallbackMode = .off
            fallbackCommand = "set repeating to false"
        }

        // Apply the fallback target immediately so even if the subsequent
        // AppleScript refresh fails, the UI never remains stuck on `.one`.
        lastConfirmedRepeatMode = fallbackMode
        var updated = playbackState
        updated.repeatMode = fallbackMode
        playbackState = updated
        return fallbackCommand
    }

    @MainActor
    private func matchesDisplayedPlayback(_ snapshot: SpotifyPlaybackSnapshot) -> Bool {
        guard let displayedURI = currentDisplayedTrackURI, !displayedURI.isEmpty else {
            return true
        }
        if let apiURI = snapshot.trackURI, !apiURI.isEmpty,
           apiURI.caseInsensitiveCompare(displayedURI) == .orderedSame {
            return true
        }
        if let linkedURI = snapshot.linkedTrackURI, !linkedURI.isEmpty,
           linkedURI.caseInsensitiveCompare(displayedURI) == .orderedSame {
            return true
        }
        // Handle Spotify Track Relinking (where AppleScript reports the album or
        // market-specific track URI while `GET /me/player` returns a different
        // catalog URI) when the active Web API device is confirmed to be this
        // Mac's Computer client playing the exact same track title.
        let displayedTitle = playbackState.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !displayedTitle.isEmpty,
           displayedTitle != "Unknown",
           let snapshotTitle = snapshot.trackName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !snapshotTitle.isEmpty,
           snapshotTitle.caseInsensitiveCompare(displayedTitle) == .orderedSame,
           isLocalComputerDevice(type: snapshot.deviceType, name: snapshot.deviceName) {
            return true
        }
        return false
    }

    private static func currentMacHostNames() -> [String] {
        var names: [String] = []
        if let computerName = SCDynamicStoreCopyComputerName(nil, nil) as String?,
           !computerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            names.append(computerName)
        }
        if let localHostName = SCDynamicStoreCopyLocalHostName(nil) as String?,
           !localHostName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            names.append(localHostName)
        }
        let processHost = ProcessInfo.processInfo.hostName
        if !processHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            names.append(processHost)
            if processHost.lowercased().hasSuffix(".local") {
                names.append(String(processHost.dropLast(".local".count)))
            }
        }
        return names
    }

    private static func normalizedDeviceName(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private func isLocalComputerDevice(type: String?, name: String?) -> Bool {
        guard type?.caseInsensitiveCompare("Computer") == .orderedSame,
              let name,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return false
        }
        let normalizedCandidate = Self.normalizedDeviceName(name)
        let localNames = Set(localHostNamesProvider().map(Self.normalizedDeviceName).filter { !$0.isEmpty })
        return localNames.contains(normalizedCandidate)
    }

    private func resolveLocalDesktopDevice(
        from devices: [SpotifyPlaybackDevice],
        expectedDeviceName: String?,
        allowSoleComputerFallback: Bool
    ) -> (id: String, isActive: Bool)? {
        let candidates = devices.compactMap { device -> (device: SpotifyPlaybackDevice, id: String)? in
            guard !device.isRestricted,
                  let rawID = device.id?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawID.isEmpty
            else { return nil }
            return (device, rawID)
        }

        // When GET /me/player did not match the displayed track (e.g. 204 idle),
        // never target an inactive computer if another device is actively playing.
        if !allowSoleComputerFallback {
            let anotherDeviceIsActive = devices.contains { device in
                device.isActive && !isLocalComputerDevice(type: device.type, name: device.name)
            }
            guard !anotherDeviceIsActive else { return nil }
        }

        // 1. Prefer an unrestricted Computer device matching this Mac's host name.
        let localHostMatches = candidates.filter {
            isLocalComputerDevice(type: $0.device.type, name: $0.device.name)
        }
        if let activeMatch = localHostMatches.first(where: { $0.device.isActive }) {
            return (activeMatch.id, true)
        }
        if let firstMatch = localHostMatches.first {
            return (firstMatch.id, firstMatch.device.isActive)
        }

        // 2. If GET /me/player already matched the displayed track and reported
        // a device name (with nil id), match by that device name.
        if let expectedDeviceName,
           !expectedDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let normalizedExpected = Self.normalizedDeviceName(expectedDeviceName)
            let nameMatches = candidates.filter { candidate in
                guard let name = candidate.device.name else { return false }
                return Self.normalizedDeviceName(name) == normalizedExpected
            }
            if let activeMatch = nameMatches.first(where: { $0.device.isActive }) {
                return (activeMatch.id, true)
            }
            if let firstMatch = nameMatches.first {
                return (firstMatch.id, firstMatch.device.isActive)
            }
        }

        // 3. When the displayed track already matched the Web API snapshot, fall
        // back to an unambiguous Computer device.
        guard allowSoleComputerFallback else { return nil }
        let computers = candidates.filter {
            $0.device.type?.caseInsensitiveCompare("Computer") == .orderedSame
        }
        let activeComputers = computers.filter { $0.device.isActive }
        if activeComputers.count == 1 {
            return (activeComputers[0].id, true)
        }
        if computers.count == 1 {
            return (computers[0].id, computers[0].device.isActive)
        }
        return nil
    }

    func isActive() -> Bool {
        RunningApplicationsCache.shared.isRunning(playbackState.bundleIdentifier)
    }

    // MARK: - Favouriting

    @MainActor
    var canEverFavorite: Bool { true }

    @MainActor
    var supportsFavoriting: Bool { SpotifyFavoriting.isAvailable }

    func isCurrentTrackFavorited() async -> Bool? {
        await SpotifyFavoriting.isFavorited(
            contentIdentifier: playbackState.contentIdentifier,
            contentURL: playbackState.contentURL
        )
    }

    @discardableResult
    func setCurrentTrackFavorited(_ favorited: Bool) async -> Bool {
        await SpotifyFavoriting.setFavorited(
            favorited,
            contentIdentifier: playbackState.contentIdentifier,
            contentURL: playbackState.contentURL
        )
    }

    func updatePlaybackInfo() async {
        let fetchContext: (snapshotGeneration: UInt64, repeatGeneration: UInt64, shuffleGeneration: UInt64) = await MainActor.run {
            self.playbackInfoFetchGeneration &+= 1
            return (self.playbackInfoFetchGeneration, self.repeatRequestGeneration, self.shuffleRequestGeneration)
        }

        guard let descriptor = try? await fetchPlaybackInfoAsync() else { return }
        guard descriptor.numberOfItems >= 11 else { return }

        let isPlaying = descriptor.atIndex(1)?.booleanValue ?? false
        let currentTrack = descriptor.atIndex(2)?.stringValue ?? "Unknown"
        let currentTrackArtist = descriptor.atIndex(3)?.stringValue ?? "Unknown"
        let currentTrackAlbum = descriptor.atIndex(4)?.stringValue ?? "Unknown"
        let currentTime = descriptor.atIndex(5)?.doubleValue ?? 0
        let duration = (descriptor.atIndex(6)?.doubleValue ?? 0) / 1000
        let isShuffled = descriptor.atIndex(7)?.booleanValue ?? false
        let isRepeating = descriptor.atIndex(8)?.booleanValue ?? false
        let artworkURL = descriptor.atIndex(9)?.stringValue ?? ""
        let trackIdentifier = descriptor.atIndex(10)?.stringValue ?? ""
        let spotifyURLString = descriptor.atIndex(11)?.stringValue ?? ""
        let trackURI = Self.canonicalTrackURI(from: trackIdentifier, spotifyURLString: spotifyURLString)
        let displayedItemURI: String? = {
            if !trackURI.isEmpty { return trackURI }
            let trimmed = trackIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.hasPrefix("spotify:") ? trimmed : nil
        }()
        let cachedArtistResult = await trackMetadataResolver.cachedArtistResult(for: trackURI)
        let displayArtist = cachedArtistResult?.displayName ?? currentTrackArtist

        var state = PlaybackState(
            bundleIdentifier: Self.bundleIdentifier,
            isPlaying: isPlaying,
            title: currentTrack,
            artist: displayArtist,
            album: currentTrackAlbum,
            currentTime: currentTime,
            duration: duration,
            playbackRate: 1,
            isShuffled: isShuffled,
            repeatMode: isRepeating ? .all : .off,
            lastUpdated: Date()
        )
        state.contentIdentifier = trackIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil
            : trackIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        state.contentURL = spotifyURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil
            : spotifyURLString.trimmingCharacters(in: .whitespacesAndNewlines)

        // Merge the artwork, live-artwork-URL, and repeat-mode carryover against
        // the freshest baseline on the main actor, immediately before publishing —
        // reading self.playbackState earlier and publishing later left a window
        // where a concurrent update (e.g. the artwork fetch task below, an
        // optimistic repeat toggle, or a newer AppleScript snapshot) could be
        // overwritten by this older snapshot.
        let baseState = state
        let mergeResult: (state: PlaybackState?, shouldSyncRepeat: Bool, forceSync: Bool) = await MainActor.run { [weak self, baseState] in
            guard let self else { return (nil, false, false) }
            // Discard superseded AppleScript snapshots that started before a
            // newer sample already landed, so an older `repeating = true`
            // cannot undo a fresher `repeating = false`.
            guard fetchContext.snapshotGeneration >= self.lastAppliedPlaybackInfoGeneration else {
                return (nil, false, false)
            }
            self.lastAppliedPlaybackInfoGeneration = fetchContext.snapshotGeneration

            let isSameCanvasTrack = trackURI == self.currentCanvasTrackURI
            if !isSameCanvasTrack {
                self.currentCanvasTrackURI = trackURI.isEmpty ? nil : trackURI
                self.canvasFetchTask?.cancel()
                self.canvasFetchTask = nil
            }

            let isSameArtistTrack = trackURI == self.currentArtistTrackURI
            if !isSameArtistTrack {
                self.currentArtistTrackURI = trackURI.isEmpty ? nil : trackURI
                self.artistMetadataFetchTask?.cancel()
                self.artistMetadataFetchTask = nil
            }

            if self.currentDisplayedTrackURI != displayedItemURI {
                self.currentDisplayedTrackURI = displayedItemURI
                if self.verifiedSessionTrackURI != displayedItemURI {
                    self.clearVerifiedSession()
                    self.bufferedSyncResultForWrite = nil
                }
            }

            var merged = baseState
            if artworkURL == self.lastArtworkURL, let existingArtwork = self.playbackState.artwork {
                merged.artwork = existingArtwork
            }
            merged.liveArtworkURL = isSameCanvasTrack ? self.playbackState.liveArtworkURL : nil

            let now = Date()
            if fetchContext.shuffleGeneration != self.shuffleRequestGeneration {
                merged.isShuffled = self.playbackState.isShuffled
            } else if let activeShuffleTarget = self.desiredShuffleTarget ?? self.inFlightShuffleTarget {
                merged.isShuffled = activeShuffleTarget
            } else if let shuffleHold = self.confirmedShuffleHold {
                if now < shuffleHold.holdUntil {
                    if isShuffled == shuffleHold.target {
                        self.confirmedShuffleHold = nil
                        self.shuffleHoldReconcileTask?.cancel()
                        self.shuffleHoldReconcileTask = nil
                        merged.isShuffled = isShuffled
                    } else {
                        merged.isShuffled = shuffleHold.target
                    }
                } else {
                    self.confirmedShuffleHold = nil
                    self.shuffleHoldReconcileTask?.cancel()
                    self.shuffleHoldReconcileTask = nil
                    merged.isShuffled = isShuffled
                }
            }

            let repeatSamplePredatesToggle = fetchContext.repeatGeneration != self.repeatRequestGeneration
            if repeatSamplePredatesToggle {
                merged.repeatMode = self.playbackState.repeatMode
                self.playbackState = merged
                return (merged, false, false)
            }

            let canUsePlaybackAPI = self.repeatControllerProvider().canUsePlaybackAPI
            let previousAppleScriptRepeating = self.lastObservedAppleScriptRepeating
            self.lastObservedAppleScriptRepeating = isRepeating
            let flippedOn = isRepeating && previousAppleScriptRepeating != true

            let hasActiveWrite = self.desiredRepeatTarget != nil || self.inFlightRepeatTarget != nil
            if !isRepeating {
                if !hasActiveWrite {
                    self.hasResolvedWebAPIRepeatForCurrentRun = true
                    self.repeatSyncToken &+= 1
                    self.repeatSyncTask?.cancel()
                    self.repeatSyncTask = nil
                    self.isRepeatSyncInFlight = false
                    self.inFlightSyncContext = nil
                }
            } else if flippedOn && !hasActiveWrite && self.confirmedRepeatHold == nil {
                self.hasResolvedWebAPIRepeatForCurrentRun = false
            }

            if let activeWriteTarget = self.desiredRepeatTarget ?? self.inFlightRepeatTarget {
                // Keep the optimistic target for the entire lifetime of a
                // queued or in-flight write; never let a timeout drop it early.
                merged.repeatMode = activeWriteTarget
            } else if let hold = self.confirmedRepeatHold {
                if now < hold.holdUntil {
                    if hold.target == .off && !isRepeating {
                        self.confirmedRepeatHold = nil
                        self.lastConfirmedRepeatHoldUntil = .distantPast
                        self.lastConfirmedRepeatMode = .off
                        merged.repeatMode = .off
                    } else {
                        merged.repeatMode = hold.target
                    }
                } else {
                    self.confirmedRepeatHold = nil
                    self.lastConfirmedRepeatHoldUntil = .distantPast
                    let resolved = Self.resolvedRepeatMode(
                        appleScriptRepeating: isRepeating,
                        currentMode: self.playbackState.repeatMode,
                        canDistinguishRepeatOne: canUsePlaybackAPI
                    )
                    self.lastConfirmedRepeatMode = resolved
                    merged.repeatMode = resolved
                }
            } else {
                let resolved = Self.resolvedRepeatMode(
                    appleScriptRepeating: isRepeating,
                    currentMode: self.playbackState.repeatMode,
                    canDistinguishRepeatOne: canUsePlaybackAPI
                )
                self.lastConfirmedRepeatMode = resolved
                merged.repeatMode = resolved
            }

            self.playbackState = merged
            let shouldSyncRepeat = canUsePlaybackAPI
                && isRepeating
                && !hasActiveWrite
                && self.confirmedRepeatHold == nil
            return (merged, shouldSyncRepeat, flippedOn)
        }
        guard let resolvedState = mergeResult.state else { return }

        if mergeResult.shouldSyncRepeat {
            await MainActor.run {
                self.scheduleRepeatModeSyncIfNeeded(force: mergeResult.forceSync)
            }
        }

        // Spotify posts its change notification as soon as the item changes, but the
        // artwork URL it reports can still be the previous item's (seen when an ad starts),
        // and no further notification follows. Read once more shortly after a track change
        // that kept the old artwork URL, so the poster catches up without a hover.
        let trackChanged = trackURI != lastPublishedTrackURI
        lastPublishedTrackURI = trackURI
        artworkRecheckTask?.cancel()
        artworkRecheckTask = nil
        if trackChanged, !artworkURL.isEmpty, artworkURL == lastArtworkURL {
            artworkRecheckTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                await self?.updatePlaybackInfo()
            }
        }

        if !trackURI.isEmpty {
            if cachedArtistResult == nil {
                scheduleArtistMetadataFetchIfNeeded(for: trackURI)
            }
            scheduleCanvasFetchIfNeeded(for: trackURI)
        }

        if !artworkURL.isEmpty, let url = URL(string: artworkURL) {
            guard artworkURL != lastArtworkURL || resolvedState.artwork == nil else { return }
            artworkFetchTask?.cancel()

            let currentState = resolvedState
            let expectedTrackURI = trackURI

            artworkFetchTask = Task {
                do {
                    let data = try await ImageService.shared.fetchImageData(from: url)

                    await MainActor.run { [weak self] in
                        guard let self = self else { return }
                        guard expectedTrackURI.isEmpty || self.currentCanvasTrackURI == expectedTrackURI else {
                            self.artworkFetchTask = nil
                            return
                        }
                        var updatedState = currentState
                        updatedState.artwork = data
                        updatedState.artist = self.playbackState.artist
                        updatedState.liveArtworkURL = self.playbackState.liveArtworkURL
                        updatedState.isShuffled = self.playbackState.isShuffled
                        updatedState.repeatMode = self.playbackState.repeatMode
                        self.playbackState = updatedState
                        self.lastArtworkURL = artworkURL
                        self.artworkFetchTask = nil
                    }
                } catch {
                    await MainActor.run { [weak self] in
                        self?.artworkFetchTask = nil
                    }
                }
            }
        }
    }

    private func scheduleArtistMetadataFetchIfNeeded(for trackURI: String) {
        guard !trackURI.isEmpty else { return }
        guard artistMetadataFetchTask == nil else { return }

        artistMetadataFetchTask = Task { [weak self] in
            guard let self else { return }

            let displayName = await self.trackMetadataResolver.artistDisplayName(for: trackURI)
            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard self.currentArtistTrackURI == trackURI else {
                    self.artistMetadataFetchTask = nil
                    return
                }

                if let displayName, self.playbackState.artist != displayName {
                    var updatedState = self.playbackState
                    updatedState.artist = displayName
                    self.playbackState = updatedState
                }

                self.artistMetadataFetchTask = nil
            }
        }
    }

    private func scheduleCanvasFetchIfNeeded(for trackURI: String) {
        guard !trackURI.isEmpty else { return }
        guard playbackState.liveArtworkURL == nil else { return }
        guard canvasFetchTask == nil else { return }

        if lastCanvasRequestTrackURI == trackURI,
           Date().timeIntervalSince(lastCanvasRequestDate) < 5
        {
            return
        }

        lastCanvasRequestTrackURI = trackURI
        lastCanvasRequestDate = Date()

        canvasFetchTask = Task { [weak self] in
            guard let self else { return }

            let canvasURL = await self.canvasResolver.canvasURL(for: trackURI)
            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard self.currentCanvasTrackURI == trackURI else {
                    self.canvasFetchTask = nil
                    return
                }

                var updatedState = self.playbackState
                updatedState.liveArtworkURL = canvasURL
                self.playbackState = updatedState
                self.canvasFetchTask = nil
            }
        }
    }

    /// AppleScript only reports a boolean `repeating`; when it is `true` and
    /// the Web API is available, preserve an already-resolved `.one` instead of
    /// briefly downgrading it to `.all` while `GET /me/player` refreshes.
    private static func resolvedRepeatMode(
        appleScriptRepeating: Bool,
        currentMode: RepeatMode,
        canDistinguishRepeatOne: Bool
    ) -> RepeatMode {
        guard appleScriptRepeating else { return .off }
        if canDistinguishRepeatOne && currentMode == .one {
            return .one
        }
        return .all
    }

    @MainActor
    private func scheduleRepeatModeSyncIfNeeded(force: Bool) {
        let controller = repeatControllerProvider()
        guard controller.canUsePlaybackAPI else { return }
        guard desiredRepeatTarget == nil, inFlightRepeatTarget == nil, confirmedRepeatHold == nil else { return }

        // Reuse an already in-flight GET instead of cancelling and restarting it.
        guard !isRepeatSyncInFlight else { return }

        let now = Date()
        let elapsed = now.timeIntervalSince(lastRepeatSyncDate)
        let delay: TimeInterval
        if force || elapsed >= repeatStateSyncInterval {
            delay = 0
            repeatSyncToken &+= 1
            repeatSyncTask?.cancel()
            repeatSyncTask = nil
        } else {
            // A trailing sync is already scheduled for the end of the pacing window.
            guard repeatSyncTask == nil else { return }
            delay = repeatStateSyncInterval - elapsed
        }

        let generationAtStart = repeatRequestGeneration
        repeatSyncToken &+= 1
        let syncToken = repeatSyncToken
        repeatSyncTask = Task<SpotifyPlaybackReadResult?, Never> { [weak self] in
            guard let self else { return nil }
            if delay > 0 {
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    await MainActor.run {
                        if self.repeatSyncToken == syncToken {
                            self.repeatSyncTask = nil
                            self.isRepeatSyncInFlight = false
                            self.inFlightSyncContext = nil
                        }
                    }
                    return nil
                }
            }
            guard !Task.isCancelled else {
                await MainActor.run {
                    if self.repeatSyncToken == syncToken {
                        self.repeatSyncTask = nil
                        self.isRepeatSyncInFlight = false
                        self.inFlightSyncContext = nil
                    }
                }
                return nil
            }

            let startContext: (proceed: Bool, trackURIAtStart: String?, sessionGenerationAtStart: UInt64) = await MainActor.run {
                guard self.repeatSyncToken == syncToken,
                      self.repeatRequestGeneration == generationAtStart,
                      self.desiredRepeatTarget == nil,
                      self.inFlightRepeatTarget == nil,
                      self.confirmedRepeatHold == nil,
                      self.lastObservedAppleScriptRepeating != false
                else {
                    if self.repeatSyncToken == syncToken {
                        self.repeatSyncTask = nil
                        self.isRepeatSyncInFlight = false
                        self.inFlightSyncContext = nil
                    }
                    return (false, nil, 0)
                }
                let sessionAtStart = controller.currentSessionGeneration
                self.isRepeatSyncInFlight = true
                self.inFlightSyncContext = (self.currentDisplayedTrackURI, sessionAtStart)
                self.lastRepeatSyncDate = Date()
                return (true, self.currentDisplayedTrackURI, sessionAtStart)
            }
            guard startContext.proceed else { return nil }

            let result = await controller.playbackState(
                expectedSessionGeneration: startContext.sessionGenerationAtStart
            )

            await MainActor.run {
                if self.repeatSyncToken == syncToken {
                    self.isRepeatSyncInFlight = false
                    self.inFlightSyncContext = nil
                    self.repeatSyncTask = nil
                }
                self.lastRepeatSyncDate = Date()

                guard !Task.isCancelled,
                      self.repeatSyncToken == syncToken,
                      controller.currentSessionGeneration == startContext.sessionGenerationAtStart
                else { return }

                // If a repeat click arrived while this GET was in flight (e.g.
                // during the write debounce), retain the result labeled with the
                // track URI and session generation captured when the GET started.
                if self.desiredRepeatTarget != nil || self.inFlightRepeatTarget != nil {
                    self.bufferedSyncResultForWrite = (
                        trackURI: startContext.trackURIAtStart,
                        sessionGeneration: startContext.sessionGenerationAtStart,
                        result: result
                    )
                    return
                }

                guard self.repeatRequestGeneration == generationAtStart,
                      self.confirmedRepeatHold == nil
                else { return }

                if case .snapshot(let snapshot) = result {
                    guard self.matchesDisplayedPlayback(snapshot) else {
                        self.clearVerifiedSession()
                        return
                    }
                    if snapshot.isDeviceRestricted || (snapshot.deviceID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                        self.clearVerifiedSession()
                    } else {
                        self.verifiedSessionTrackURI = self.currentDisplayedTrackURI
                        self.verifiedDeviceID = snapshot.deviceID
                        self.verifiedSessionGeneration = startContext.sessionGenerationAtStart
                        self.verifiedDeviceNeedsActivation = false
                    }
                    self.hasResolvedWebAPIRepeatForCurrentRun = true

                    // Local AppleScript is already authoritative for on vs. off;
                    // `GET /me/player` only disambiguates `.all` vs. `.one` when
                    // desktop reports repeating = true, so ignore a lagging cloud
                    // `.off` while local AppleScript says repeating is active.
                    if !(snapshot.repeatMode == .off && self.lastObservedAppleScriptRepeating == true) {
                        self.lastConfirmedRepeatMode = snapshot.repeatMode
                        if self.playbackState.repeatMode != snapshot.repeatMode {
                            var updated = self.playbackState
                            updated.repeatMode = snapshot.repeatMode
                            self.playbackState = updated
                        }
                    }
                }
            }
            return result
        }
    }
    private func executeCommand(_ command: String) async {
        await commandExecutor(command)
    }

    private static func executeSpotifyCommand(_ command: String) async {
        let script = "tell application \"Spotify\" to \(command)"
        try? await AppleScriptHelper.executeVoid(script)
    }

    private func executeAndRefresh(_ command: String) async {
        await executeCommand(command)
        try? await Task.sleep(for: commandUpdateDelay)
        await updatePlaybackInfo()
    }

    private func fetchPlaybackInfoAsync() async throws -> NSAppleEventDescriptor? {
        try await playbackInfoFetcher()
    }

    private static func fetchSpotifyPlaybackInfo() async throws -> NSAppleEventDescriptor? {
        let script = """
        tell application "Spotify"
            set isRunning to true
            try
                set playerState to player state is playing
                set currentTrackName to name of current track
                set currentTrackArtist to artist of current track
                set currentTrackAlbum to album of current track
                set trackPosition to player position
                set trackDuration to duration of current track
                set shuffleState to shuffling
                set repeatState to repeating
                set artworkURL to artwork url of current track
                set trackID to id of current track
                set spotifyURL to spotify url of current track
                return {playerState, currentTrackName, currentTrackArtist, currentTrackAlbum, trackPosition, trackDuration, shuffleState, repeatState, artworkURL, trackID, spotifyURL}
            on error
                return {false, "Unknown", "Unknown", "Unknown", 0, 0, false, false, "", "", ""}
            end try
        end tell
        """

        return try await AppleScriptHelper.execute(script)
    }

    private static func canonicalTrackURI(from trackIdentifier: String, spotifyURLString: String) -> String {
        let trimmedIdentifier = trackIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedIdentifier.hasPrefix("spotify:track:") {
            return trimmedIdentifier
        }

        if isLikelySpotifyTrackID(trimmedIdentifier) {
            return "spotify:track:\(trimmedIdentifier)"
        }

        if let trackID = extractTrackID(from: spotifyURLString) {
            return "spotify:track:\(trackID)"
        }

        return ""
    }

    private static func extractTrackID(from spotifyURLString: String) -> String? {
        guard let url = URL(string: spotifyURLString),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }

        let pathComponents = components.path.split(separator: "/")
        guard let trackIndex = pathComponents.firstIndex(of: "track"),
              trackIndex + 1 < pathComponents.count
        else { return nil }

        let identifier = String(pathComponents[trackIndex + 1])
        return isLikelySpotifyTrackID(identifier) ? identifier : nil
    }

    private static func isLikelySpotifyTrackID(_ value: String) -> Bool {
        value.count == 22 && value.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar)
        }
    }
}

private actor SpotifyTrackMetadataResolver {
    private struct CacheEntry {
        let displayName: String?
        let expiresAt: Date
    }

    private struct TrackResponse: Decodable {
        let artists: [Artist]
    }

    private struct Artist: Decodable {
        let name: String
    }

    private var cache: [String: CacheEntry] = [:]

    func clearCache() {
        cache.removeAll()
    }

    func cachedArtistResult(for trackURI: String) -> SpotifyArtistCacheResult? {
        guard !trackURI.isEmpty,
              let entry = cache[trackURI],
              entry.expiresAt > Date()
        else {
            return nil
        }

        return SpotifyArtistCacheResult(displayName: entry.displayName)
    }

    func artistDisplayName(for trackURI: String) async -> String? {
        if let cached = cachedArtistResult(for: trackURI) {
            return cached.displayName
        }

        let displayName = await fetchArtistDisplayName(for: trackURI, retryOnUnauthorized: true)
        let cacheLifetime: TimeInterval = displayName == nil ? 300 : 3600
        cache[trackURI] = CacheEntry(displayName: displayName, expiresAt: Date().addingTimeInterval(cacheLifetime))
        return displayName
    }

    private func fetchArtistDisplayName(for trackURI: String, retryOnUnauthorized: Bool) async -> String? {
        guard let trackID = Self.trackID(from: trackURI) else {
            return nil
        }

        if let displayName = await fetchPublicEmbedArtistDisplayName(for: trackID) {
            return displayName
        }

        guard let accessToken = await SpotifyAuthManager.shared.validAccessToken() else {
            return nil
        }

        var components = URLComponents(string: "https://api.spotify.com/v1/tracks/\(trackID)")
        components?.queryItems = [
            URLQueryItem(name: "market", value: "from_token")
        ]

        guard let url = components?.url else {
            return nil
        }

        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                return nil
            }

            if httpResponse.statusCode == 401, retryOnUnauthorized {
                await SpotifyAuthManager.shared.invalidateAccessToken()
                return await fetchArtistDisplayName(for: trackURI, retryOnUnauthorized: false)
            }

            guard (200..<300).contains(httpResponse.statusCode) else {
                return nil
            }

            let track = try JSONDecoder().decode(TrackResponse.self, from: data)
            let artistNames = track.artists
                .map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            guard !artistNames.isEmpty else {
                return nil
            }

            return artistNames.joined(separator: ", ")
        } catch {
            return nil
        }
    }

    private func fetchPublicEmbedArtistDisplayName(for trackID: String) async -> String? {
        guard let url = URL(string: "https://open.spotify.com/embed/track/\(trackID)") else {
            return nil
        }

        var request = URLRequest(url: url)
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  (200..<300).contains(httpResponse.statusCode),
                  let html = String(data: data, encoding: .utf8)
            else {
                return nil
            }

            return Self.artistDisplayNameFromEmbedHTML(html)
        } catch {
            return nil
        }
    }

    static func artistDisplayNameFromEmbedHTML(_ html: String) -> String? {
        guard let scriptStart = html.range(of: #"<script id="__NEXT_DATA__""#),
              let openingTagEnd = html[scriptStart.upperBound...].range(of: ">"),
              let scriptEnd = html[openingTagEnd.upperBound...].range(of: "</script>")
        else {
            return nil
        }

        let jsonString = String(html[openingTagEnd.upperBound..<scriptEnd.lowerBound])
        guard let data = jsonString.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let props = root["props"] as? [String: Any],
              let pageProps = props["pageProps"] as? [String: Any],
              let state = pageProps["state"] as? [String: Any],
              let stateData = state["data"] as? [String: Any],
              let entity = stateData["entity"] as? [String: Any],
              let artists = entity["artists"] as? [[String: Any]]
        else {
            return nil
        }

        let artistNames = artists
            .compactMap { $0["name"] as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !artistNames.isEmpty else {
            return nil
        }

        return artistNames.joined(separator: ", ")
    }

    private static func trackID(from trackURI: String) -> String? {
        let components = trackURI.split(separator: ":")
        guard components.count == 3,
              components[0] == "spotify",
              components[1] == "track"
        else {
            return nil
        }

        let identifier = String(components[2])
        return identifier.isEmpty ? nil : identifier
    }
}

private struct SpotifyArtistCacheResult: Sendable {
    let displayName: String?
}

private actor SpotifyCanvasResolver {
    private struct CacheEntry {
        let url: URL?
        let expiresAt: Date
    }

    private var cache: [String: CacheEntry] = [:]

    func canvasURL(for trackURI: String) async -> URL? {
        let now = Date()
        if let entry = cache[trackURI], entry.expiresAt > now {
            return entry.url
        }

        let resolvedURL = await fetchCanvasURL(for: trackURI, retryOnUnauthorized: true)
        let cacheLifetime: TimeInterval = resolvedURL == nil ? 300 : 3600
        cache[trackURI] = CacheEntry(url: resolvedURL, expiresAt: now.addingTimeInterval(cacheLifetime))
        return resolvedURL
    }

    private func fetchCanvasURL(for trackURI: String, retryOnUnauthorized: Bool) async -> URL? {
        guard let accessToken = await SpotifyAuthManager.shared.validAccessToken() else {
            return nil
        }

        var request = URLRequest(url: URL(string: "https://spclient.wg.spotify.com/canvaz-cache/v0/canvases")!)
        request.httpMethod = "POST"
        request.httpBody = SpotifyCanvasProtobuf.makeCanvasRequest(trackURI: trackURI)
        request.setValue("application/protobuf", forHTTPHeaderField: "Accept")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        request.setValue("Spotify/9.0.34.593 iOS/18.4 (iPhone15,3)", forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                return nil
            }

            if httpResponse.statusCode == 401, retryOnUnauthorized {
                await SpotifyAuthManager.shared.invalidateAccessToken()
                return await fetchCanvasURL(for: trackURI, retryOnUnauthorized: false)
            }

            guard (200..<300).contains(httpResponse.statusCode) else {
                return nil
            }

            return SpotifyCanvasProtobuf.parseCanvasURL(from: data, matching: trackURI)
        } catch {
            return nil
        }
    }
}

private enum SpotifyCanvasProtobuf {
    static func makeCanvasRequest(trackURI: String) -> Data {
        let uriData = Data(trackURI.utf8)

        var trackMessage = Data()
        trackMessage.append(protobufKey(fieldNumber: 1, wireType: 2))
        trackMessage.append(varint(for: uriData.count))
        trackMessage.append(uriData)

        var request = Data()
        request.append(protobufKey(fieldNumber: 1, wireType: 2))
        request.append(varint(for: trackMessage.count))
        request.append(trackMessage)
        return request
    }

    static func parseCanvasURL(from data: Data, matching trackURI: String) -> URL? {
        do {
            var reader = ProtobufReader(data: data)
            var matchingURLs: [URL] = []

            while !reader.isAtEnd {
                let key = try reader.readVarint()
                let fieldNumber = Int(key >> 3)
                let wireType = Int(key & 0x7)

                switch (fieldNumber, wireType) {
                case (1, 2):
                    let canvasData = try reader.readLengthDelimited()
                    if let record = try parseCanvasRecord(from: canvasData),
                       record.trackURI == trackURI,
                       let canvasURL = record.canvasURL
                    {
                        matchingURLs.append(canvasURL)
                    }
                default:
                    try reader.skipField(wireType: wireType)
                }
            }

            return matchingURLs.first { $0.absoluteString.lowercased().hasSuffix(".mp4") } ?? matchingURLs.first
        } catch {
            return nil
        }
    }

    private static func parseCanvasRecord(from data: Data) throws -> SpotifyCanvasRecord? {
        var reader = ProtobufReader(data: data)
        var trackURI = ""
        var canvasURL: URL?

        while !reader.isAtEnd {
            let key = try reader.readVarint()
            let fieldNumber = Int(key >> 3)
            let wireType = Int(key & 0x7)

            switch (fieldNumber, wireType) {
            case (2, 2):
                let urlString = try reader.readString()
                canvasURL = URL(string: urlString)
            case (5, 2):
                trackURI = try reader.readString()
            default:
                try reader.skipField(wireType: wireType)
            }
        }

        guard !trackURI.isEmpty else { return nil }
        return SpotifyCanvasRecord(trackURI: trackURI, canvasURL: canvasURL)
    }

    private static func protobufKey(fieldNumber: Int, wireType: Int) -> Data {
        var key = Data()
        key.append(varint(for: (fieldNumber << 3) | wireType))
        return key
    }

    private static func varint(for value: Int) -> Data {
        var remaining = UInt64(value)
        var buffer = Data()

        repeat {
            var nextByte = UInt8(remaining & 0x7F)
            remaining >>= 7
            if remaining != 0 {
                nextByte |= 0x80
            }
            buffer.append(nextByte)
        } while remaining != 0

        return buffer
    }
}

private struct SpotifyCanvasRecord {
    let trackURI: String
    let canvasURL: URL?
}

private struct ProtobufReader {
    enum ReaderError: Error {
        case malformedVarint
        case unexpectedEnd
        case unsupportedWireType
    }

    private let data: Data
    private var index: Data.Index

    init(data: Data) {
        self.data = data
        self.index = data.startIndex
    }

    var isAtEnd: Bool {
        index >= data.endIndex
    }

    mutating func readVarint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0

        while shift < 64 {
            guard index < data.endIndex else {
                throw ReaderError.unexpectedEnd
            }

            let byte = data[index]
            index = data.index(after: index)

            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 {
                return result
            }

            shift += 7
        }

        throw ReaderError.malformedVarint
    }

    mutating func readLengthDelimited() throws -> Data {
        let length = Int(try readVarint())
        guard length >= 0 else {
            throw ReaderError.unexpectedEnd
        }

        let endIndex = data.index(index, offsetBy: length, limitedBy: data.endIndex)
        guard let endIndex else {
            throw ReaderError.unexpectedEnd
        }

        let slice = data[index..<endIndex]
        index = endIndex
        return Data(slice)
    }

    mutating func readString() throws -> String {
        let bytes = try readLengthDelimited()
        return String(decoding: bytes, as: UTF8.self)
    }

    mutating func skipField(wireType: Int) throws {
        switch wireType {
        case 0:
            _ = try readVarint()
        case 1:
            try advance(by: 8)
        case 2:
            _ = try readLengthDelimited()
        case 5:
            try advance(by: 4)
        default:
            throw ReaderError.unsupportedWireType
        }
    }

    private mutating func advance(by count: Int) throws {
        let endIndex = data.index(index, offsetBy: count, limitedBy: data.endIndex)
        guard let endIndex else {
            throw ReaderError.unexpectedEnd
        }
        index = endIndex
    }
}


/// Saving the playing track to Spotify's Liked Songs.
///
/// Lives apart from ``SpotifyController`` because the Now Playing source needs
/// it too: that controller fronts whatever app is playing, and when that app is
/// Spotify this is the answer. Keeping it here rather than in `MusicManager` --
/// where it used to live, spelled out inline -- is what lets both reach it.
enum SpotifyFavoriting {
    /// This goes through the Web API, so it needs the account the user has
    /// already connected in settings. Without that there is nothing to
    /// favourite into, and the control stays hidden.
    @MainActor
    static var isAvailable: Bool { SpotifyLibraryManager.shared.isAuthenticated }

    static func isFavorited(contentIdentifier: String?, contentURL: String?) async -> Bool? {
        guard await isAvailable,
              let trackID = trackID(contentIdentifier: contentIdentifier, contentURL: contentURL)
        else { return nil }
        return await SpotifyLibraryManager.shared.isTrackSaved(trackID: trackID)
    }

    @discardableResult
    static func setFavorited(
        _ favorited: Bool,
        contentIdentifier: String?,
        contentURL: String?
    ) async -> Bool {
        guard await isAvailable,
              let trackID = trackID(contentIdentifier: contentIdentifier, contentURL: contentURL)
        else { return false }
        return await SpotifyLibraryManager.shared.setTrackSaved(favorited, trackID: trackID)
    }

    static func trackID(contentIdentifier: String?, contentURL: String?) -> String? {
        trackID(from: contentIdentifier) ?? trackID(from: contentURL)
    }

    /// Spotify hands out ids as `spotify:track:<id>` or as a share URL with
    /// `/track/<id>` in its path.
    private static func trackID(from rawValue: String?) -> String? {
        guard let trimmed = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("spotify:track:") {
            return validTrackID(String(trimmed.dropFirst("spotify:track:".count)))
        }

        if let url = URL(string: trimmed) {
            let components = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
            if let index = components.firstIndex(of: "track"), index + 1 < components.count {
                return validTrackID(components[index + 1])
            }
        }

        return nil
    }

    /// Spotify ids are 22 base62 characters. Anything else is a local file or a
    /// podcast episode, neither of which can be saved to Liked Songs.
    private static func validTrackID(_ candidate: String) -> String? {
        guard candidate.count == 22,
              candidate.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) })
        else { return nil }
        return candidate
    }
}
