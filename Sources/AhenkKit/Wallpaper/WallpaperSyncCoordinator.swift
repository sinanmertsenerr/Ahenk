import Foundation

/// Pure Swift 6 state and policy coordinator for `WallpaperController`:
/// generation/track-identity sync guards, `YouTubeMusicMatcher.Outcome` lookup
/// resolution with ranked OMV alternates, per-generation embed validation,
/// delayed reveal behind artwork for `.pending` large-offset clips, and bounded
/// pairing/hearing retry lifecycles.
public struct WallpaperSyncCoordinator: Sendable {
    /// Captures the exact playing track, source, player instance, and lookup
    /// generation so stale async callbacks can never seek an outgoing video
    /// against a newer song's clock.
    public struct TrackSession: Equatable, Sendable {
        public var generation: UInt64
        public var source: MusicSource
        public var playerID: PlayerID
        /// Empty when the track ID was synthesized (`meta:`).
        public var stableTrackID: String
        public var recordingID: String?
        public var songKey: String
        public var duration: TimeInterval

        public init(
            generation: UInt64,
            source: MusicSource,
            playerID: PlayerID,
            stableTrackID: String,
            recordingID: String?,
            songKey: String, duration: TimeInterval = 0
        ) {
            self.generation = generation
            self.source = source
            self.playerID = playerID
            self.stableTrackID = stableTrackID
            self.recordingID = recordingID
            self.songKey = songKey
            self.duration = duration
        }

        public static func from(snapshot: NowPlayingSnapshot, generation: UInt64) -> TrackSession {
            let track = snapshot.track
            return TrackSession(
                generation: generation,
                source: track.source,
                playerID: PlayerID(snapshot: snapshot),
                stableTrackID: track.id.hasPrefix("meta:") ? "" : track.id,
                recordingID: SongClip.recordingID(track),
                songKey: WallpaperSongStore.songKey(title: track.title, artist: track.artist), duration: track.duration
            )
        }

        /// True when `snapshot` still belongs to the same source, player
        /// instance, recording, and song as this session.
        public func matches(_ snapshot: NowPlayingSnapshot) -> Bool {
            let track = snapshot.track
            guard track.source == source,
                  PlayerID(snapshot: snapshot) == playerID,
                  duration <= 0 || track.duration <= 0 || abs(duration - track.duration) <= 3,
                  WallpaperSongStore.songKey(title: track.title, artist: track.artist) == songKey
            else { return false }
            if !stableTrackID.isEmpty, !track.id.hasPrefix("meta:"), track.id != stableTrackID,
               recordingID == nil || recordingID != SongClip.recordingID(track) {
                return false
            }
            if let recordingID, let liveRecording = SongClip.recordingID(track), liveRecording != recordingID {
                return false
            }
            return true
        }
    }

    /// Snapshot of everything needed to verify that an async player/position
    /// callback still applies to the live track and media view.
    public struct SyncGuard: Equatable, Sendable {
        public var session: TrackSession
        public var candidateID: String
        public var viewOwnerGeneration: UInt64
        public var syncGeneration: Int

        public init(session: TrackSession, candidateID: String, viewOwnerGeneration: UInt64, syncGeneration: Int) {
            self.session = session
            self.candidateID = candidateID
            self.viewOwnerGeneration = viewOwnerGeneration
            self.syncGeneration = syncGeneration
        }

        public func isValid(
            liveGeneration: UInt64,
            liveSession: TrackSession?,
            liveSnapshot: NowPlayingSnapshot?,
            liveWantedID: String?,
            liveFrontID: String?,
            liveViewOwnerGeneration: UInt64,
            liveSyncGeneration: Int,
            isPlaying: Bool
        ) -> Bool {
            guard isPlaying,
                  liveGeneration == session.generation,
                  viewOwnerGeneration == session.generation,
                  liveViewOwnerGeneration == session.generation,
                  liveSyncGeneration == syncGeneration,
                  liveSession == session,
                  liveFrontID == candidateID,
                  liveWantedID == candidateID,
                  let liveSnapshot,
                  session.matches(liveSnapshot)
            else { return false }
            return true
        }
    }

    /// Resolution of `YouTubeMusicMatcher.rankedMatch(...)` into candidates to
    /// add immediately, ranked alternates to promote on embed/playback failure,
    /// and exclusion sets that never self-suppress unknown tab IDs.
    public struct VideoLookupResolution: Equatable, Sendable {
        /// Stop lookup immediately without running fallback search (e.g. `.cancelled`).
        public var shouldStop: Bool
        /// Whether fallback YouTube web search should run for the song.
        public var shouldRunFallbackSearch: Bool
        /// Immediate song video candidate(s) to add to `found`.
        public var primaryCandidates: [WallpaperCandidate]
        /// Ranked alternate verified OMVs kept for automatic fallback if primary fails.
        public var alternateCandidates: [WallpaperCandidate]
        /// Confirmed non-video art track IDs to exclude from fallback song search.
        public var excludedArtTrackIDs: Set<String>
        /// Video IDs to exclude from `artistVideo` suggestions.
        public var artistExcludedIDs: Set<String>
        /// True for `.transportFailure` or `.unrecognizedPayload` (retryable, not absent).
        public var wasTransientFailure: Bool
        /// Co-artists learned from a `.recording` result, when helpful for fallback search.
        public var recordingArtists: [String]?

        public init(
            shouldStop: Bool = false,
            shouldRunFallbackSearch: Bool = true,
            primaryCandidates: [WallpaperCandidate] = [],
            alternateCandidates: [WallpaperCandidate] = [],
            excludedArtTrackIDs: Set<String> = [],
            artistExcludedIDs: Set<String> = [],
            wasTransientFailure: Bool = false,
            recordingArtists: [String]? = nil
        ) {
            self.shouldStop = shouldStop
            self.shouldRunFallbackSearch = shouldRunFallbackSearch
            self.primaryCandidates = primaryCandidates
            self.alternateCandidates = alternateCandidates
            self.excludedArtTrackIDs = excludedArtTrackIDs
            self.artistExcludedIDs = artistExcludedIDs
            self.wasTransientFailure = wasTransientFailure
            self.recordingArtists = recordingArtists
        }
    }

    /// Outcome of validating a YouTube candidate via oEmbed.
    public enum EmbedDecision: Equatable, Sendable {
        /// Stale generation: ignored without touching live state.
        case ignored
        /// Candidate passed embed and title validation.
        case allowed
        /// Candidate was rejected; includes the promoted ranked alternate if one is available.
        case rejected(promotedAlternate: WallpaperCandidate?)
    }

    /// Per-candidate bridge pairing lifecycle state.
    public enum PairingState: Equatable, Sendable {
        case idle
        case inFlight(retryQueued: Bool)
        case verified
        case noPairing
        case transientFailure(BridgeFailure)
    }

    /// Bounded presentation deadline for hiding `.pending` unverified clips behind artwork.
    public static let provisionalGrace: TimeInterval = 2.5
    public static let defaultDelayedRevealDeadline: TimeInterval = 12
    public static let maxPairingRetries = 3
    public static let maxHearingRetries = 3

    public private(set) var generation: UInt64 = 0
    public private(set) var session: TrackSession?
    public private(set) var rankedAlternates: [WallpaperCandidate] = []
    public private(set) var embedChecked: Set<String> = []
    public private(set) var embedChecking: Set<String> = []
    /// Persists across songs/replays: confirmed oEmbed `.disabled` / `.missing` IDs
    /// never bypass validation on replay.
    public private(set) var unembeddableIDs: Set<String> = []
    public private(set) var failed: Set<String> = []
    public private(set) var delayedRevealStarted: [String: Date] = [:]
    public private(set) var pairingState: [String: PairingState] = [:]
    public private(set) var pairingRetries: [String: Int] = [:]
    public private(set) var hearingRetries: [String: Int] = [:]

    public init() {}

    // MARK: Session lifecycle

    /// Starts a new lookup/playback session, bumping generation and clearing
    /// all per-song validation, retry, and reveal state.
    @discardableResult
    public mutating func beginSession(snapshot: NowPlayingSnapshot?) -> UInt64 {
        generation &+= 1
        session = snapshot.map { TrackSession.from(snapshot: $0, generation: generation) }
        resetPerSessionState()
        return generation
    }

    /// Ends the active session when playback disappears or switches to
    /// non-followed media, invalidating every in-flight callback immediately.
    @discardableResult
    public mutating func endSession() -> UInt64 {
        generation &+= 1
        session = nil
        resetPerSessionState()
        return generation
    }

    /// A bridge may identify a tab only after MediaRemote announces the
    /// song. Never merge two known tabs, distinct recordings or editions.
    private func enrichedSession(_ snapshot: NowPlayingSnapshot) -> TrackSession? {
        guard let active = session else { return nil }
        var next = TrackSession.from(snapshot: snapshot, generation: generation)
        let youtube: Set<MusicSource> = [.youtube, .youtubeMusic]
        let handoff = (active.playerID.instance == nil) != (next.playerID.instance == nil)
        guard active.source == next.source || (handoff && youtube.contains(active.source) && youtube.contains(next.source)),
              active.playerID == next.playerID || (handoff && next.source.isBrowserBased),
              active.duration <= 0 || next.duration <= 0 || abs(active.duration - next.duration) <= 3 else { return nil }
        if let old = active.recordingID, let new = next.recordingID {
            guard old == new else { return nil }
        } else if !active.stableTrackID.isEmpty, !next.stableTrackID.isEmpty,
                  active.stableTrackID != next.stableTrackID {
            return nil
        }
        if active.songKey != next.songKey {
            let old = active.songKey.components(separatedBy: "|")
            let new = next.songKey.components(separatedBy: "|")
            guard old.count == 2, new.count == 2, !old[1].isEmpty, old[1] == new[1],
                  old[0].isEmpty || new[0].isEmpty || new[0].hasPrefix(old[0] + " ")
                    || old[0].hasPrefix(new[0] + " ")
                    || (active.recordingID != nil && active.recordingID == next.recordingID) else { return nil }
        }
        if next.stableTrackID.isEmpty { next.stableTrackID = active.stableTrackID }
        if next.recordingID == nil { next.recordingID = active.recordingID }
        if next.duration <= 0 { next.duration = active.duration }
        return next
    }

    public func trackChanged(comparedTo snapshot: NowPlayingSnapshot?) -> Bool {
        guard let snapshot else { return session != nil }
        return enrichedSession(snapshot) == nil
    }

    /// Preserve in-flight lookups, player ownership, retries and reveal deadlines.
    public mutating func updateSession(snapshot: NowPlayingSnapshot) -> Bool {
        guard let next = enrichedSession(snapshot) else { return false }
        session = next
        return true
    }

    private mutating func resetPerSessionState() {
        rankedAlternates = []
        embedChecked = []
        embedChecking = []
        failed = []
        delayedRevealStarted = [:]
        pairingState = [:]
        pairingRetries = [:]
        hearingRetries = [:]
    }

    // MARK: Video lookup resolution

    /// Resolves `YouTubeMusicMatcher.Outcome` without self-suppressing an
    /// unknown-video-type tab ID, retaining ranked alternates, and stopping
    /// cleanly on `.cancelled`.
    public static func resolveMusicMatch(
        outcome: YouTubeMusicMatcher.Outcome?,
        request: WallpaperRequest
    ) -> VideoLookupResolution {
        // Only a confirmed `.artTrack` tab ID is a song-only excluded ID.
        // When `songVideoKind == nil`, the tab ID's type is unknown and MUST
        // NOT be excluded so a subsequent YTM OMV identification is accepted.
        var excludedArtTrackIDs: Set<String> = []
        if request.songVideoKind == .artTrack, let tabID = request.tabVideoID {
            excludedArtTrackIDs.insert(tabID)
        }
        // Only IDs already inserted into `found` via `request.tabVideo` count as already added.
        var alreadyAddedIDs: Set<String> = []
        if request.tabVideo != nil, let tabID = request.tabVideoID {
            alreadyAddedIDs.insert(tabID)
        }
        var artistExcludedIDs: Set<String> = []
        if let tabID = request.tabVideoID {
            artistExcludedIDs.insert(tabID)
        }

        guard let outcome else {
            return VideoLookupResolution(
                shouldStop: false,
                shouldRunFallbackSearch: true,
                excludedArtTrackIDs: excludedArtTrackIDs,
                artistExcludedIDs: artistExcludedIDs
            )
        }

        switch outcome {
        case .cancelled:
            return VideoLookupResolution(
                shouldStop: true,
                shouldRunFallbackSearch: false,
                excludedArtTrackIDs: excludedArtTrackIDs,
                artistExcludedIDs: artistExcludedIDs
            )

        case .videos(let entries):
            let usable = entries.filter { $0.kind != .artTrack && !excludedArtTrackIDs.contains($0.id) }
            artistExcludedIDs.formUnion(usable.map(\.id))

            var seen = alreadyAddedIDs
            var newCandidates: [WallpaperCandidate] = []
            for entry in usable {
                guard seen.insert(entry.id).inserted else { continue }
                newCandidates.append(.youtube(entry.video, kind: .songVideo))
            }

            let hasTabAlready = request.tabVideo != nil
            let hasUsableMatch = !newCandidates.isEmpty || (hasTabAlready && usable.contains { $0.id == request.tabVideoID })

            if hasTabAlready {
                // `tabVideo` is already in `found`; keep all newly matched OMVs as ranked alternates.
                return VideoLookupResolution(
                    shouldStop: false,
                    shouldRunFallbackSearch: !hasUsableMatch,
                    primaryCandidates: [],
                    alternateCandidates: newCandidates,
                    excludedArtTrackIDs: excludedArtTrackIDs,
                    artistExcludedIDs: artistExcludedIDs
                )
            } else if let first = newCandidates.first {
                return VideoLookupResolution(
                    shouldStop: false,
                    shouldRunFallbackSearch: false,
                    primaryCandidates: [first],
                    alternateCandidates: Array(newCandidates.dropFirst()),
                    excludedArtTrackIDs: excludedArtTrackIDs,
                    artistExcludedIDs: artistExcludedIDs
                )
            } else {
                // Never suppress fallback search if no usable candidate was added or already present.
                return VideoLookupResolution(
                    shouldStop: false,
                    shouldRunFallbackSearch: true,
                    excludedArtTrackIDs: excludedArtTrackIDs,
                    artistExcludedIDs: artistExcludedIDs
                )
            }

        case .recording(let entry):
            excludedArtTrackIDs.insert(entry.id)
            artistExcludedIDs.insert(entry.id)
            return VideoLookupResolution(
                shouldStop: false,
                shouldRunFallbackSearch: true,
                excludedArtTrackIDs: excludedArtTrackIDs,
                artistExcludedIDs: artistExcludedIDs,
                recordingArtists: entry.artists.count > 1 ? entry.artists : nil
            )

        case .notFound:
            return VideoLookupResolution(
                shouldStop: false,
                shouldRunFallbackSearch: true,
                excludedArtTrackIDs: excludedArtTrackIDs,
                artistExcludedIDs: artistExcludedIDs
            )

        case .transportFailure, .unrecognizedPayload:
            return VideoLookupResolution(
                shouldStop: false,
                shouldRunFallbackSearch: true,
                excludedArtTrackIDs: excludedArtTrackIDs,
                artistExcludedIDs: artistExcludedIDs,
                wasTransientFailure: true
            )
        }
    }

    public mutating func storeRankedAlternates(_ alternates: [WallpaperCandidate], forGeneration gen: UInt64) {
        guard gen == generation else { return }
        for candidate in alternates where !rankedAlternates.contains(where: { $0.id == candidate.id }) {
            rankedAlternates.append(candidate)
        }
    }

    // MARK: Embed validation & alternate promotion

    /// True only when the candidate passed validation in the current session
    /// and is not known unembeddable or failed.
    public func canSkipEmbedCheck(candidateID: String) -> Bool {
        embedChecked.contains(candidateID)
            && !unembeddableIDs.contains(candidateID)
            && !failed.contains(candidateID)
    }

    /// Marks an embed check as in-flight; returns `false` if already checking
    /// or already known unembeddable (in which case it fails immediately).
    public mutating func beginEmbedCheck(candidateID: String) -> Bool {
        if unembeddableIDs.contains(candidateID) {
            failed.insert(candidateID)
            return false
        }
        guard !embedChecking.contains(candidateID) else { return false }
        embedChecking.insert(candidateID)
        return true
    }

    /// Completes an async embed check strictly bound to its originating generation.
    public mutating func finishEmbedCheck(
        candidateID: String,
        generation gen: UInt64,
        status: YouTubeEmbedInfo.Status?,
        titleMismatch: Bool
    ) -> EmbedDecision {
        guard gen == generation else { return .ignored }
        embedChecking.remove(candidateID)
        if let status, status != .embeddable {
            unembeddableIDs.insert(candidateID)
            failed.insert(candidateID)
            return .rejected(promotedAlternate: popNextAlternate())
        }
        if titleMismatch {
            failed.insert(candidateID)
            return .rejected(promotedAlternate: popNextAlternate())
        }
        embedChecked.insert(candidateID)
        return .allowed
    }

    /// Marks a candidate failed (e.g. from player error) and promotes the next
    /// ranked alternate OMV when failure is video-specific.
    public mutating func markFailed(
        candidateID: String,
        isSongVideo: Bool,
        everyEmbedded: Bool,
        offer: [WallpaperCandidate]
    ) -> WallpaperCandidate? {
        failed.insert(candidateID)
        if everyEmbedded {
            for other in offer where other.isEmbedded { failed.insert(other.id) }
            for alt in rankedAlternates where alt.isEmbedded { failed.insert(alt.id) }
            rankedAlternates = []
            return nil
        }
        guard isSongVideo else { return nil }
        return popNextAlternate()
    }

    /// Clears a user-clicked candidate from `failed` unless YouTube confirmed
    /// it cannot be embedded at all.
    public mutating func allowManualChoice(_ candidateID: String) {
        if !unembeddableIDs.contains(candidateID) {
            failed.remove(candidateID)
        }
    }

    public mutating func popNextAlternate() -> WallpaperCandidate? {
        while !rankedAlternates.isEmpty {
            let next = rankedAlternates.removeFirst()
            if failed.contains(next.id) || unembeddableIDs.contains(next.id) { continue }
            return next
        }
        return nil
    }

    // MARK: Delayed reveal behind artwork

    /// Evaluates whether a candidate should remain hidden behind artwork while
    /// pairing or audio alignment runs, respecting `SongClipMap.needsDelayedReveal`
    /// up to a bounded deadline.
    public mutating func needsDelayedReveal(
        candidateID: String,
        map: SongClipMap?,
        guess: SongClipMap?,
        isManualPick: Bool,
        now: Date,
        deadline: TimeInterval = defaultDelayedRevealDeadline,
        provisionalDeadline: TimeInterval = provisionalGrace
    ) -> (delayed: Bool, wakeAt: Date?) {
        guard !isManualPick else {
            delayedRevealStarted.removeValue(forKey: candidateID)
            return (false, nil)
        }
        if let map, map.isVerified {
            delayedRevealStarted.removeValue(forKey: candidateID)
            return (false, nil)
        }
        let active = map ?? guess
        guard active?.needsDelayedReveal == true else {
            delayedRevealStarted.removeValue(forKey: candidateID)
            return (false, nil)
        }
        let started = delayedRevealStarted[candidateID] ?? {
            delayedRevealStarted[candidateID] = now
            return now
        }()
        // Keep the original duration-based budget even if a provisional
        // caption estimate replaces a large-gap guess (or vice versa).
        let confidence = guess?.confidence ?? active?.confidence
        let grace = confidence == .provisional ? min(deadline, provisionalDeadline) : deadline
        let expireAt = started.addingTimeInterval(max(0, grace))
        if now >= expireAt {
            return (false, nil)
        }
        return (true, expireAt)
    }

    /// Splits the chosen candidate into what should be visible on stage now
    /// (artwork/motion fallback while delayed) and what should preload silently
    /// behind it so alignment can run without flashing unverified footage.
    public mutating func presentationTarget(
        choice: WallpaperCandidate?,
        ordered: [WallpaperCandidate],
        allowsVideo: Bool,
        map: SongClipMap?,
        guess: SongClipMap?,
        isManualPick: Bool,
        now: Date,
        deadline: TimeInterval = defaultDelayedRevealDeadline,
        provisionalDeadline: TimeInterval = provisionalGrace
    ) -> (visible: WallpaperCandidate?, preload: WallpaperCandidate?, wakeAt: Date?) {
        guard let choice else { return (nil, nil, nil) }
        let reveal = needsDelayedReveal(
            candidateID: choice.id, map: map, guess: guess,
            isManualPick: isManualPick, now: now, deadline: deadline, provisionalDeadline: provisionalDeadline
        )
        guard reveal.delayed else {
            return (choice, nil, nil)
        }
        let fallback = ordered.first { candidate in
            candidate.id != choice.id
                && !failed.contains(candidate.id)
                && candidate.kind != .artistVideo
                && candidate.kind != .songVideo
                && (allowsVideo || !candidate.kind.isVideo)
        }
        return (fallback, choice, reveal.wakeAt)
    }

    // MARK: Pairing & hearing retry lifecycles

    /// Marks pairing started for `candidateID` if allowed.
    public mutating func beginPairing(candidateID: String, isRetry: Bool) -> Bool {
        switch pairingState[candidateID] ?? .idle {
        case .verified, .noPairing, .inFlight:
            return false
        case .idle, .transientFailure:
            if isRetry {
                let used = pairingRetries[candidateID, default: 0]
                guard used < Self.maxPairingRetries else { return false }
                pairingRetries[candidateID] = used + 1
            }
            pairingState[candidateID] = .inFlight(retryQueued: false)
            return true
        }
    }

    /// Records the result of a pairing request bound to `gen`.
    /// Returns whether the result belonged to the live session and whether an
    /// immediate bounded retry was queued by `onClipBridgeAvailable` while in flight.
    public mutating func finishPairing(
        candidateID: String,
        generation gen: UInt64,
        outcome: ClipPairingOutcome
    ) -> (accepted: Bool, shouldRetryImmediately: Bool) {
        guard gen == generation else { return (false, false) }
        let wasRetryQueued: Bool
        if case .inFlight(let queued) = pairingState[candidateID] {
            wasRetryQueued = queued
        } else {
            wasRetryQueued = false
        }
        switch outcome {
        case .mapped:
            pairingState[candidateID] = .verified
            return (true, false)
        case .noPairing:
            pairingState[candidateID] = .noPairing
            return (true, false)
        case .transient(let failure):
            pairingState[candidateID] = .transientFailure(failure)
            let canRetry = wasRetryQueued && pairingRetries[candidateID, default: 0] < Self.maxPairingRetries
            return (true, canRetry)
        }
    }

    /// Called when `NowPlayingServices.onClipBridgeAvailable` fires (late `.clip`
    /// capability or verified Search Web App reconnect). Returns candidate IDs
    /// eligible for immediate bounded pairing retry.
    public mutating func clipBridgeBecameAvailable(
        candidateIDs: [String],
        verifiedIDs: Set<String>
    ) -> [String] {
        var toRetry: [String] = []
        for id in candidateIDs where !verifiedIDs.contains(id) {
            switch pairingState[id] ?? .idle {
            case .verified, .noPairing:
                continue
            case .inFlight:
                pairingState[id] = .inFlight(retryQueued: true)
            case .idle, .transientFailure:
                if pairingRetries[id, default: 0] < Self.maxPairingRetries {
                    toRetry.append(id)
                }
            }
        }
        return toRetry
    }

    /// Returns the bounded backoff delay before retrying transient audio hearing
    /// on the existing player, or `nil` once retry budget is exhausted.
    public mutating func nextHearingRetryDelay(candidateID: String) -> TimeInterval? {
        let used = hearingRetries[candidateID, default: 0]
        guard used < Self.maxHearingRetries else { return nil }
        let attempt = used + 1
        hearingRetries[candidateID] = attempt
        return 1.5 * Double(attempt)
    }
}
