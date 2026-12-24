import Foundation
import os
import Testing
@testable import AhenkKit

@Suite("Stage 2 controller, alignment, and sync integration")
struct ControllerIntegrationTests {
    private static let sampleRate = 16_000.0
    private let t0 = Date(timeIntervalSinceReferenceDate: 950_000_000)

    // MARK: - Helpers

    private struct DeterministicRNG {
        var state: UInt64

        mutating func nextUnit() -> Double {
            state ^= state >> 12
            state ^= state << 25
            state ^= state >> 27
            let value = state &* 2_685_821_657_736_338_717
            return Double(value >> 11) * (1.0 / Double(1 << 53))
        }

        mutating func nextSigned() -> Float {
            Float(nextUnit() * 2 - 1)
        }
    }

    private func makeMusic(seconds: Double, seed: UInt64, rate: Double = sampleRate) -> [Float] {
        let count = Int((seconds * rate).rounded())
        var out = [Float](repeating: 0, count: count)
        var rng = DeterministicRNG(state: seed == 0 ? 1 : seed)
        let scale = [110.0, 123.47, 130.81, 146.83, 164.81, 174.61, 196.0, 220.0, 261.63, 293.66, 329.63, 392.0, 440.0, 523.25, 659.25]
        var cursor = 0.08
        while cursor < seconds - 0.15 {
            let step = 0.14 + rng.nextUnit() * 0.42
            let baseFreq = scale[Int(rng.nextUnit() * Double(scale.count)) % scale.count]
            let lengthSec = 0.12 + rng.nextUnit() * 0.45
            let startIdx = Int(cursor * rate)
            let length = min(count - startIdx, Int(lengthSec * rate))
            let amp = 0.12 + rng.nextUnit() * 0.18
            let decay = 4.0 + rng.nextUnit() * 14.0
            let noise = rng.nextUnit() < 0.45 ? (0.08 + rng.nextUnit() * 0.14) : 0
            let twoPi = 2.0 * Double.pi
            let f2 = min(rate * 0.45, baseFreq * 2.0)
            let f3 = min(rate * 0.45, baseFreq * 3.01)
            let f4 = min(rate * 0.45, baseFreq * 5.02)
            for idx in 0..<max(0, length) {
                let pos = startIdx + idx
                if pos >= count { break }
                let t = Double(idx) / rate
                let env = min(1.0, t / 0.008) * exp(-t * decay)
                let tonal = sin(twoPi * baseFreq * t)
                    + 0.65 * sin(twoPi * f2 * t)
                    + 0.40 * sin(twoPi * f3 * t)
                    + 0.25 * sin(twoPi * f4 * t)
                let transient = noise * exp(-t * 45.0) * Double(rng.nextSigned())
                out[pos] += Float(amp * env * tonal + transient)
            }
            cursor += step
        }
        return out
    }

    private func makeClip(from song: [Float], offset: Double, clipDuration: Double, introSeed: UInt64 = 777) -> [Float] {
        let rate = Self.sampleRate
        let count = Int((clipDuration * rate).rounded())
        var clip = makeMusic(seconds: clipDuration, seed: introSeed)
        let shiftSamples = Int((offset * rate).rounded())
        for i in 0..<count {
            let songIdx = i - shiftSamples
            if songIdx >= 0, songIdx < song.count {
                clip[i] = song[songIdx] * 0.8
            } else {
                clip[i] *= 0.35
            }
        }
        return clip
    }

    private func snapshot(
        id: String,
        source: MusicSource = .youtubeMusic,
        bundle: String? = "com.officecommun.search.webapp.TEST",
        instance: String? = "webapp/42",
        title: String,
        artist: String = "Nova Atlas",
        duration: TimeInterval = 200,
        elapsed: TimeInterval = 10,
        rate: Double = 1.0,
        at: Date? = nil,
        isPositionKnown: Bool = true,
        videoKind: SongVideoKind? = nil
    ) -> NowPlayingSnapshot {
        NowPlayingSnapshot(
            track: Track(id: id, source: source, title: title, artist: artist, duration: duration),
            bundleIdentifier: bundle,
            instanceIdentifier: instance,
            elapsedTime: elapsed,
            playbackRate: rate,
            timestamp: at ?? t0,
            isPositionKnown: isPositionKnown,
            contentKind: .music,
            songVideoKind: videoKind
        )
    }

    // MARK: - 1. Outgoing-video race

    @Test("Delayed position replies arriving 8-11 ms after 4 consecutive track transitions issue zero outgoing seeks")
    func outgoingVideoRaceFourTransitions() {
        var coordinator = WallpaperSyncCoordinator()

        struct TransitionCase {
            let outgoingVideo: String
            let from: NowPlayingSnapshot
            let to: NowPlayingSnapshot
            let jumpSeconds: Double
        }

        let cases: [TransitionCase] = [
            // +206 s jump across songs on same player
            TransitionCase(
                outgoingVideo: "youtube:outVid00001",
                from: snapshot(id: "https://music.youtube.com/watch?v=songAAA0001", title: "Harbor Drift", elapsed: 2),
                to: snapshot(id: "https://music.youtube.com/watch?v=songBBB0002", title: "Copper Skies", elapsed: 208),
                jumpSeconds: 206
            ),
            // +118 s jump when switching browser instance / player
            TransitionCase(
                outgoingVideo: "youtube:outVid00002",
                from: snapshot(id: "https://music.youtube.com/watch?v=songBBB0002", instance: "webapp/42", title: "Copper Skies", elapsed: 12),
                to: snapshot(id: "https://music.youtube.com/watch?v=songCCC0003", instance: "search/99", title: "Glass Morning", elapsed: 130),
                jumpSeconds: 118
            ),
            // +162 s jump when switching recordings of the same title
            TransitionCase(
                outgoingVideo: "youtube:outVid00003",
                from: snapshot(id: "https://music.youtube.com/watch?v=recOrig0001", title: "Midnight Signal", elapsed: 5),
                to: snapshot(id: "https://music.youtube.com/watch?v=recAlt00002", title: "Midnight Signal", elapsed: 167),
                jumpSeconds: 162
            ),
            // +169 s jump when switching sources (YTM -> Spotify)
            TransitionCase(
                outgoingVideo: "youtube:outVid00004",
                from: snapshot(id: "https://music.youtube.com/watch?v=recAlt00002", source: .youtubeMusic, title: "Midnight Signal", elapsed: 4),
                to: snapshot(id: "spotify:track:sp999", source: .spotify, bundle: "com.spotify.client", instance: nil, title: "Velvet Orbit", elapsed: 173),
                jumpSeconds: 169
            ),
        ]

        var outgoingSeeks = 0
        for item in cases {
            let gen = coordinator.beginSession(snapshot: item.from)
            let session = coordinator.session!
            let syncGuard = WallpaperSyncCoordinator.SyncGuard(
                session: session,
                candidateID: item.outgoingVideo,
                viewOwnerGeneration: gen,
                syncGeneration: 1
            )

            // Same-track callback BEFORE transition is valid.
            #expect(syncGuard.isValid(
                liveGeneration: coordinator.generation,
                liveSession: coordinator.session,
                liveSnapshot: item.from,
                liveWantedID: item.outgoingVideo,
                liveFrontID: item.outgoingVideo,
                liveViewOwnerGeneration: gen,
                liveSyncGeneration: 1,
                isPlaying: true
            ))

            // Track transitions; even while outgoing video stays in `front` during lookup
            // and even if `syncGeneration` wasn't bumped yet, delayed reply must be rejected!
            #expect(coordinator.trackChanged(comparedTo: item.to))
            _ = coordinator.beginSession(snapshot: item.to)

            let acceptedAfterTransition = syncGuard.isValid(
                liveGeneration: coordinator.generation,
                liveSession: coordinator.session,
                liveSnapshot: item.to,
                liveWantedID: item.outgoingVideo, // worst-case stale wanted
                liveFrontID: item.outgoingVideo,  // outgoing video still visible during crossfade
                liveViewOwnerGeneration: gen,
                liveSyncGeneration: 1,
                isPlaying: true
            )
            if acceptedAfterTransition { outgoingSeeks += 1 }

            // Even if `beginSession` had NOT run yet (snapshot updated 8 ms before lookup reset):
            let staleBeforeReset = syncGuard.isValid(
                liveGeneration: gen,
                liveSession: session,
                liveSnapshot: item.to,
                liveWantedID: item.outgoingVideo,
                liveFrontID: item.outgoingVideo,
                liveViewOwnerGeneration: gen,
                liveSyncGeneration: 1,
                isPlaying: true
            )
            if staleBeforeReset { outgoingSeeks += 1 }
        }

        // Ending playback also invalidates any in-flight callback immediately.
        let activeGen = coordinator.beginSession(snapshot: cases[0].from)
        let stopGuard = WallpaperSyncCoordinator.SyncGuard(
            session: coordinator.session!,
            candidateID: "youtube:outVid00001",
            viewOwnerGeneration: activeGen,
            syncGeneration: 2
        )
        _ = coordinator.endSession()
        if stopGuard.isValid(
            liveGeneration: coordinator.generation,
            liveSession: coordinator.session,
            liveSnapshot: nil,
            liveWantedID: "youtube:outVid00001",
            liveFrontID: "youtube:outVid00001",
            liveViewOwnerGeneration: activeGen,
            liveSyncGeneration: 2,
            isPlaying: false
        ) {
            outgoingSeeks += 1
        }

        #expect(outgoingSeeks == 0, "zero seeks may ever be issued to an outgoing video across track transitions")
    }

    // MARK: - 2. songIDs self-suppression fix

    @Test("Unknown videoType tab ID is never self-suppressed when YTM resolves it as an official video")
    func unknownTabVideoTypeNotSelfSuppressed() {
        let watchURL = "https://music.youtube.com/watch?v=ahenkOmv001"
        // Unknown videoType (`songVideoKind == nil`) on YouTube Music: `tabVideo` is nil.
        let unknownSnap = snapshot(id: watchURL, source: .youtubeMusic, title: "Glass Harbor", videoKind: nil)
        let unknownReq = WallpaperRequest(snapshot: unknownSnap)
        #expect(unknownReq.tabVideo == nil)
        #expect(unknownReq.tabVideoID == "ahenkOmv001")

        let matchedOMV = YouTubeMusicEntry(
            id: "ahenkOmv001", title: "Nova Atlas - Glass Harbor (Official Video)",
            artists: ["Nova Atlas"], duration: 204, kind: .officialVideo
        )
        let altOMV = YouTubeMusicEntry(
            id: "ahenkOmv002", title: "Nova Atlas - Glass Harbor (Director's Cut)",
            artists: ["Nova Atlas"], duration: 215, kind: .officialVideo
        )

        let res = WallpaperSyncCoordinator.resolveMusicMatch(outcome: .videos([matchedOMV, altOMV]), request: unknownReq)
        #expect(!res.shouldStop)
        #expect(!res.shouldRunFallbackSearch)
        #expect(res.primaryCandidates.map(\.id) == ["youtube:ahenkOmv001"], "tab ID resolved as OMV must be inserted, not self-suppressed")
        #expect(res.alternateCandidates.map(\.id) == ["youtube:ahenkOmv002"])
        #expect(!res.excludedArtTrackIDs.contains("ahenkOmv001"))

        // Confirmed artTrack tab ID IS excluded, and if YTM only returns that art track, fallback search is NOT killed!
        let artSnap = snapshot(id: "https://music.youtube.com/watch?v=ahenkAtv001", source: .youtubeMusic, title: "Glass Harbor", videoKind: .artTrack)
        let artReq = WallpaperRequest(snapshot: artSnap)
        let artOnlyRes = WallpaperSyncCoordinator.resolveMusicMatch(
            outcome: .videos([YouTubeMusicEntry(id: "ahenkAtv001", title: "Glass Harbor", artists: ["Nova Atlas"], duration: 200, kind: .artTrack)]),
            request: artReq
        )
        #expect(artOnlyRes.excludedArtTrackIDs.contains("ahenkAtv001"))
        #expect(artOnlyRes.primaryCandidates.isEmpty)
        #expect(artOnlyRes.shouldRunFallbackSearch, "never suppress fallback search when no usable video was inserted")
    }

    // MARK: - 3. Ranked alternate OMV fallback, cancellation, and embedChecked replay persistence

    @Test("Ranked alternate OMVs promote on embed/playback failure, cancelled lookups skip fallback, and rejected IDs stay gated on replay")
    func rankedAlternatesCancellationAndReplayGuard() {
        let req = WallpaperRequest(snapshot: snapshot(id: "spotify:track:1", source: .spotify, title: "Glass Harbor"))
        let omv1 = YouTubeMusicEntry(id: "ahenkOmv101", title: "Glass Harbor (Official Video)", artists: ["Nova Atlas"], duration: 204, kind: .officialVideo)
        let omv2 = YouTubeMusicEntry(id: "ahenkOmv102", title: "Glass Harbor (Official Video 2)", artists: ["Nova Atlas"], duration: 206, kind: .officialVideo)
        let omv3 = YouTubeMusicEntry(id: "ahenkOmv103", title: "Glass Harbor (Official Video 3)", artists: ["Nova Atlas"], duration: 208, kind: .officialVideo)

        // Cancelled outcome stops immediately and NEVER runs fallback search.
        let cancelled = WallpaperSyncCoordinator.resolveMusicMatch(outcome: .cancelled, request: req)
        #expect(cancelled.shouldStop && !cancelled.shouldRunFallbackSearch && cancelled.primaryCandidates.isEmpty)

        // Transport failure and unrecognized payload stay distinct from .notFound and allow fallback search.
        let transport = WallpaperSyncCoordinator.resolveMusicMatch(outcome: .transportFailure, request: req)
        #expect(!transport.shouldStop && transport.shouldRunFallbackSearch && transport.wasTransientFailure)
        let payload = WallpaperSyncCoordinator.resolveMusicMatch(outcome: .unrecognizedPayload, request: req)
        #expect(!payload.shouldStop && payload.shouldRunFallbackSearch && payload.wasTransientFailure)
        let absent = WallpaperSyncCoordinator.resolveMusicMatch(outcome: .notFound, request: req)
        #expect(!absent.shouldStop && absent.shouldRunFallbackSearch && !absent.wasTransientFailure)

        // Ranked OMV promotion through embed rejection and playback failure.
        let res = WallpaperSyncCoordinator.resolveMusicMatch(outcome: .videos([omv1, omv2, omv3]), request: req)
        #expect(res.primaryCandidates.map(\.id) == ["youtube:ahenkOmv101"])
        #expect(res.alternateCandidates.map(\.id) == ["youtube:ahenkOmv102", "youtube:ahenkOmv103"])

        var coord = WallpaperSyncCoordinator()
        let gen1 = coord.beginSession(snapshot: snapshot(id: "spotify:track:1", source: .spotify, title: "Glass Harbor"))
        coord.storeRankedAlternates(res.alternateCandidates, forGeneration: gen1)

        // 1st OMV fails oEmbed (disabled) -> 2nd ranked OMV promoted automatically!
        let began1 = coord.beginEmbedCheck(candidateID: "youtube:ahenkOmv101")
        #expect(began1)
        let embed1 = coord.finishEmbedCheck(candidateID: "youtube:ahenkOmv101", generation: gen1, status: .disabled, titleMismatch: false)
        #expect(embed1 == .rejected(promotedAlternate: res.alternateCandidates[0]))
        #expect(coord.unembeddableIDs.contains("youtube:ahenkOmv101"))

        // 2nd OMV passes oEmbed, then fails at runtime playback -> 3rd ranked OMV promoted!
        let began2 = coord.beginEmbedCheck(candidateID: "youtube:ahenkOmv102")
        #expect(began2)
        let embed2 = coord.finishEmbedCheck(candidateID: "youtube:ahenkOmv102", generation: gen1, status: .embeddable, titleMismatch: false)
        #expect(embed2 == .allowed)
        let promoted3 = coord.markFailed(
            candidateID: "youtube:ahenkOmv102", isSongVideo: true, everyEmbedded: false,
            offer: [res.primaryCandidates[0], res.alternateCandidates[0], .artwork]
        )
        #expect(promoted3?.id == "youtube:ahenkOmv103")

        // Stale generation embed completion is ignored after switching tracks.
        let gen2 = coord.beginSession(snapshot: snapshot(id: "spotify:track:2", source: .spotify, title: "Other Song"))
        let staleEmbed = coord.finishEmbedCheck(candidateID: "youtube:ahenkOmv103", generation: gen1, status: .disabled, titleMismatch: false)
        #expect(staleEmbed == .ignored)
        #expect(!coord.failed.contains("youtube:ahenkOmv103"))

        // Replay of track 1: previously rejected `ahenkOmv101` MUST NOT bypass validation!
        _ = coord.beginSession(snapshot: snapshot(id: "spotify:track:1", source: .spotify, title: "Glass Harbor"))
        #expect(!coord.canSkipEmbedCheck(candidateID: "youtube:ahenkOmv101"))
        let replayBegan1 = coord.beginEmbedCheck(candidateID: "youtube:ahenkOmv101")
        #expect(!replayBegan1, "known unembeddable ID immediately rejected on replay")
        #expect(coord.failed.contains("youtube:ahenkOmv101"))
        // Previously allowed `ahenkOmv102` must also re-validate per session (no stale cross-song embedChecked bypass).
        #expect(!coord.canSkipEmbedCheck(candidateID: "youtube:ahenkOmv102"))
        _ = gen2
    }

    // MARK: - 4. Delayed reveal behind artwork

    @Test("Pending large-offset clips stay hidden behind artwork until a verified map arrives or deadline expires")
    func delayedRevealBehindArtwork() {
        let video = WallpaperCandidate.youtube(
            YouTubeVideo(id: "ahenkTex001", title: "TEXAS (Official Video)", channel: "Artist", duration: 202),
            kind: .songVideo
        )
        let ordered = [video, .artwork]
        let texasGuess = SongClip.guess(songDuration: 106, videoDuration: 202)
        #expect(texasGuess?.confidence == .pending && texasGuess?.needsDelayedReveal == true)

        var coord = WallpaperSyncCoordinator()
        _ = coord.beginSession(snapshot: snapshot(id: "sp:texas", source: .spotify, title: "TEXAS", duration: 106))

        // At t = 0 s and t = 5 s: hidden behind artwork while preloading.
        let early = coord.presentationTarget(
            choice: video, ordered: ordered, allowsVideo: true,
            map: nil, guess: texasGuess, isManualPick: false, now: t0, deadline: 12
        )
        #expect(early.visible?.id == WallpaperCandidate.artwork.id)
        #expect(early.preload?.id == video.id)
        #expect(early.wakeAt == t0.addingTimeInterval(12))

        // An unverified provisional/pending `onLikely` audio map still keeps video hidden behind artwork.
        let unverifiedLikely = SongClipMap(offset: 44.46, sharedSeconds: 106, confidence: .pending)
        let mid = coord.presentationTarget(
            choice: video, ordered: ordered, allowsVideo: true,
            map: nil, guess: unverifiedLikely, isManualPick: false, now: t0.addingTimeInterval(5), deadline: 12
        )
        #expect(mid.visible?.id == WallpaperCandidate.artwork.id)
        #expect(mid.preload?.id == video.id)

        // The moment a `.verified` map arrives (e.g. at t = 6 s), reveal IMMEDIATELY!
        let verified = SongClipMap(offset: 44.46, sharedSeconds: 106, confidence: .verified)
        let revealed = coord.presentationTarget(
            choice: video, ordered: ordered, allowsVideo: true,
            map: verified, guess: texasGuess, isManualPick: false, now: t0.addingTimeInterval(6), deadline: 12
        )
        #expect(revealed.visible?.id == video.id)
        #expect(revealed.preload == nil)
        #expect(revealed.wakeAt == nil)

        // If verification never arrives, bounded deadline expiration reveals the video.
        var deadlineCoord = WallpaperSyncCoordinator()
        _ = deadlineCoord.beginSession(snapshot: snapshot(id: "sp:texas", source: .spotify, title: "TEXAS", duration: 106))
        let beforeDeadline = deadlineCoord.presentationTarget(
            choice: video, ordered: ordered, allowsVideo: true,
            map: nil, guess: texasGuess, isManualPick: false, now: t0, deadline: 12
        )
        #expect(beforeDeadline.visible?.id == WallpaperCandidate.artwork.id)
        let atDeadline = deadlineCoord.presentationTarget(
            choice: video, ordered: ordered, allowsVideo: true,
            map: nil, guess: texasGuess, isManualPick: false, now: t0.addingTimeInterval(12), deadline: 12
        )
        #expect(atDeadline.visible?.id == video.id && atDeadline.preload == nil)

        // Close-length guesses get a shorter grace, explicitly configurable.
        let closeGuess = SongClip.guess(songDuration: 186, videoDuration: 188)
        #expect(closeGuess?.confidence == .provisional && closeGuess?.needsDelayedReveal == true)
        let waiting = deadlineCoord.presentationTarget(
            choice: video, ordered: ordered, allowsVideo: true,
            map: nil, guess: closeGuess, isManualPick: false, now: t0, provisionalDeadline: 2
        )
        #expect(waiting.visible == .artwork && waiting.preload == video && waiting.wakeAt == t0 + 2)
    }

    @Test("Low Life retains one lookup through metadata enrichment and cues the verified intro")
    func lowLife() throws {
        var coordinator = WallpaperSyncCoordinator()
        let video = WallpaperCandidate.youtube(
            YouTubeVideo(id: "ahenkVid001", title: "Low Life", channel: "Future", duration: 314), kind: .songVideo
        )
        let initial = snapshot(id: "meta:1", instance: nil, title: "Low Life", artist: "Future", duration: 0)
        let generation = coordinator.beginSession(snapshot: initial)
        #expect(coordinator.beginPairing(candidateID: video.id, isRetry: false) == true)
        #expect(coordinator.beginEmbedCheck(candidateID: video.id) == true)
        let url = "https://music.youtube.com/watch?v=ahenkSng001"
        let updates = [
            snapshot(id: "meta:2", instance: nil, title: "Low Life", artist: "Future", duration: 312),
            snapshot(id: url, instance: nil, title: "Low Life", artist: "Future", duration: 313),
            snapshot(id: url, title: "Low Life", artist: "Future", duration: 313),
            snapshot(id: url, title: "Low Life", artist: "Future & The Weeknd", duration: 314)
        ]
        let guess = SongClip.guess(songDuration: 313, videoDuration: 314)
        for (index, update) in updates.enumerated() {
            #expect(coordinator.updateSession(snapshot: update) == true)
            #expect(coordinator.session?.matches(update) == true && coordinator.generation == generation)
            let plan = coordinator.presentationTarget(
                choice: video, ordered: [video, .artwork], allowsVideo: true, map: nil, guess: guess,
                isManualPick: false, now: t0 + Double(index) * 0.25
            )
            #expect(plan.visible == .artwork && plan.preload == video && plan.wakeAt == t0 + 2.5)
        }
        #expect(coordinator.embedChecking.contains(video.id))
        #expect(coordinator.pairingState[video.id] == .inFlight(retryQueued: false))
        let map = SongClipMap(offset: 1.02)
        #expect(coordinator.finishPairing(candidateID: video.id, generation: generation, outcome: .mapped(map)).accepted)
        let plan = coordinator.presentationTarget(
            choice: video, ordered: [video, .artwork], allowsVideo: true, map: map, guess: guess,
            isManualPick: false, now: t0 + 1.3
        )
        #expect(plan.visible == video && plan.preload == nil)
        let target = map.videoPosition(song: 11.3)
        #expect(abs(target - 12.32) < 0.001)
        var prime = VideoSync.Priming()
        #expect(prime.step(at: 0, frame: frame(11.3), target: target, rate: 1, source: .bridge) == .cue(target + 1.5))
        #expect(prime.step(at: 0.25, frame: frame(target + 1), target: target + 0.25, rate: 1, source: .bridge) == .wait)
        #expect(prime.step(at: 0.9, frame: frame(target + 1, paused: true), target: target + 0.9, rate: 1, source: .bridge) == .play)
        #expect(prime.step(at: 0.96, frame: frame(target + 1, paused: true), target: target + 0.96, rate: 1, source: .bridge) == .play)
        for t in [1.01, 1.09, 1.15, 1.27] {
            let step = prime.step(at: t, frame: frame(target + t, count: Int(t * 100)), target: target + t, rate: 1, source: .bridge)
            #expect(step == (t < 1.27 ? .wait : .finish(.locked(errorMs: 0))))
        }
        #expect(prime.playStartLead == 0.05)
        #expect(coordinator.updateSession(snapshot: snapshot(id: url, instance: "other", title: "Low Life", artist: "Future", duration: 314)) == false)
        #expect(coordinator.updateSession(snapshot: snapshot(id: url, title: "Low Life", artist: "Future", duration: 330)) == false)
    }

    private func frame(_ time: Double, count: Int = 1, paused: Bool = false, seeking: Bool = false) -> YouTubeEmbed.Frame {
        YouTubeEmbed.Frame(status: [
            "time": time, "at": t0.timeIntervalSince1970 * 1000, "rate": 1.0, "readyState": 4,
            "paused": paused, "seeking": seeking, "serial": 1, "bufferedAhead": 2.0, "presented": count
        ], now: t0)!
    }

    @Test("Prime timeout requires fresh advancing frames and a small residual")
    func primeDeadline() {
        func result(_ error: Double, frozen: Bool = false, buffering: Bool = false, seeking: Bool = false) -> VideoSync.Priming.Step {
            var prime = VideoSync.Priming()
            var step = VideoSync.Priming.Step.wait
            for (i, t) in [0.0, 0.3, 3.7, 3.8, 3.9, 4].enumerated() {
                step = prime.step(at: t, frame: frame(20 + t + error, count: frozen ? 1 : i, seeking: seeking && t == 4),
                                  target: 20 + t, rate: 1, source: .bridge, buffering: buffering && t == 4, canSeek: false)
            }
            return step
        }
        #expect(result(-0.2) == .finish(.locked(errorMs: -200)))
        #expect(result(-0.251) == .finish(.retryable))
        #expect(result(-5.465) == .finish(.retryable))
        #expect(result(0, frozen: true) == .finish(.retryable))
        #expect(result(0, buffering: true) == .finish(.retryable))
        #expect(result(0, seeking: true) == .finish(.retryable))
        // A clock jump on a duplicate poll must not inherit near-lock
        // evidence accumulated before the seek.
        var shifted = VideoSync.Priming()
        for (i, t) in [0.0, 3.80, 3.90].enumerated() {
            _ = shifted.step(at: t, frame: frame(20 + t, count: i), target: 20 + t, rate: 1, source: .bridge)
        }
        #expect(shifted.step(at: 4, frame: frame(23.90, count: 2), target: 84, rate: 1, source: .bridge) == .finish(.retryable))
        // The same final poll is safe if the last distinct frames already
        // proved sustained progress and the target stayed in range.
        var near = VideoSync.Priming()
        for (i, t) in [0.0, 3.70, 3.80, 3.96].enumerated() {
            _ = near.step(at: t, frame: frame(20 + t - 0.16, count: i), target: 20 + t, rate: 1, source: .bridge, canSeek: false)
        }
        #expect(near.step(at: 4, frame: frame(23.80, count: 3), target: 24, rate: 1, source: .bridge) == .finish(.locked(errorMs: -200)))
        var late = VideoSync.Priming()
        #expect(late.step(at: 3.95, frame: frame(5), target: 25, rate: 1, source: .bridge) == .cue(26.5))
        #expect(late.step(at: 4.05, frame: frame(5, seeking: true), target: 25.1, rate: 1, source: .bridge) == .wait)
        #expect(late.step(at: 5.76, frame: frame(5, seeking: true), target: 26.81, rate: 1, source: .bridge) == .finish(.retryable))
        var prime = VideoSync.Priming()
        #expect(prime.step(at: 4, frame: nil, target: 2, rate: 1, source: .bridge) == .finish(.unavailable))
    }

    @Test("Frozen video mediaTime is never mistaken for advancing frames even when JS wall-clock and IPC age advance")
    func frozenVideoClockNeverLocks() throws {
        func frozenFrame(
            at elapsed: Double, mediaTime: Double = 20.0, ipcAge: Double,
            presented: Any = NSNull(), paused: Bool = false
        ) throws -> YouTubeEmbed.Frame {
            let now = t0.addingTimeInterval(elapsed)
            let stampMs = (now.timeIntervalSince1970 - ipcAge) * 1000
            return try #require(YouTubeEmbed.Frame(status: [
                "time": mediaTime, "at": stampMs, "rate": 1.0, "readyState": 4,
                "paused": paused, "seeking": false, "serial": 1, "bufferedAhead": 2.0,
                "presented": presented,
            ], now: now))
        }

        // Case 1: mediaTime stays frozen at 20.0 while JS Date.now() and IPC age grow so
        // extrapolated `frame.time` rises from 20.01 to 20.13 (no requestVideoFrameCallback).
        var noRVFC = VideoSync.Priming()
        var lastStep = VideoSync.Priming.Step.wait
        for step in 0...40 {
            let elapsed = Double(step) * 0.1
            let ipcAge = 0.01 + Double(step % 4) * 0.04 // extrapolated time: 20.01, 20.05, 20.09, 20.13
            let f = try frozenFrame(at: elapsed, mediaTime: 20.0, ipcAge: ipcAge, presented: NSNull())
            #expect(f.mediaTime == 20.0)
            #expect(f.time > 20.0)
            lastStep = noRVFC.step(at: elapsed, frame: f, target: f.time, rate: 1, source: .bridge, canSeek: false)
            if case .finish(.locked) = lastStep {
                Issue.record("frozen mediaTime must never lock (elapsed=\(elapsed), frame.time=\(f.time))")
                return
            }
        }
        #expect(lastStep == .finish(.retryable))

        // Case 2: Even if `presented` increments while `mediaTime` stays frozen after release from `.holding`,
        // `playStartLead` is not corrupted by IPC age and lock verification refuses to lock.
        var afterRelease = VideoSync.Priming(playStartLead: 0.05)
        let f0 = try frozenFrame(at: 0.0, mediaTime: 10.0, ipcAge: 0.0)
        #expect(afterRelease.step(at: 0.0, frame: f0, target: 20.0, rate: 1, source: .bridge) == .cue(21.5))
        let fCue = try frozenFrame(at: 0.55, mediaTime: 21.5, ipcAge: 0.0, presented: 1)
        #expect(afterRelease.step(at: 0.55, frame: fCue, target: 20.55, rate: 1, source: .bridge) == .pause)
        let fRelease = try frozenFrame(at: 1.46, mediaTime: 21.5, ipcAge: 0.0, presented: 1, paused: true)
        #expect(afterRelease.step(at: 1.46, frame: fRelease, target: 21.46, rate: 1, source: .bridge) == .play)

        var postReleaseStep = VideoSync.Priming.Step.wait
        for step in 1...31 {
            let elapsed = 1.46 + Double(step) * 0.1
            let ipcAge = 0.02 + Double(step % 3) * 0.04
            let f = try frozenFrame(at: elapsed, mediaTime: 21.0, ipcAge: ipcAge, presented: 1 + step, paused: false)
            postReleaseStep = afterRelease.step(at: elapsed, frame: f, target: f.time, rate: 1, source: .bridge, canSeek: false)
            if case .finish(.locked) = postReleaseStep {
                Issue.record("frozen mediaTime after release must never lock")
                return
            }
        }
        #expect(afterRelease.playStartLead == 0.05, "frozen mediaTime with IPC age must not alter playStartLead")
        #expect(postReleaseStep == .finish(.retryable))
    }

    @Test("SongClipMap arriving mid-cue updates target cleanly and never locks onto stale pre-map target")
    func songClipMapMidCueUpdatesTargetCleanly() throws {
        // 1. Map with +44.46 s intro arrives while `.holding` on the pre-map guess (offset 0):
        //    re-cues immediately to the new map target and locks accurately without releasing stale cue.
        var forwardPrime = VideoSync.Priming()
        let songStart = 10.0
        #expect(forwardPrime.step(at: 0.0, frame: frame(0.0, count: 1), target: songStart, rate: 1, source: .bridge) == .cue(11.5))
        #expect(forwardPrime.step(at: 0.25, frame: frame(11.0, count: 2), target: songStart + 0.25, rate: 1, source: .bridge) == .wait)
        #expect(forwardPrime.step(at: 0.50, frame: frame(11.0, count: 2, paused: true), target: songStart + 0.50, rate: 1, source: .bridge) == .pause)

        // Verified map arrives at t = 0.60 with +44.46 s intro offset!
        let introMap = SongClipMap(offset: 44.46, sharedSeconds: 106)
        let newTarget060 = introMap.videoPosition(song: songStart + 0.60)
        guard case .cue(let newCuePos) = forwardPrime.step(
            at: 0.60, frame: frame(11.0, count: 2, paused: true), target: newTarget060, rate: 1, source: .bridge
        ) else {
            Issue.record("expected immediate re-cue when +44.46 s map arrives during .holding")
            return
        }
        #expect(abs(newCuePos - (newTarget060 + 1.0)) < 0.001)
        #expect(forwardPrime.step(at: 0.85, frame: frame(newCuePos, count: 3), target: introMap.videoPosition(song: songStart + 0.85), rate: 1, source: .bridge) == .wait)
        #expect(forwardPrime.step(at: 1.56, frame: frame(newCuePos, count: 3, paused: true), target: introMap.videoPosition(song: songStart + 1.56), rate: 1, source: .bridge) == .play)
        for (idx, t) in [1.61, 1.69, 1.75, 1.87].enumerated() {
            let pos = introMap.videoPosition(song: songStart + t)
            let step = forwardPrime.step(at: t, frame: frame(pos, count: 4 + idx), target: pos, rate: 1, source: .bridge)
            #expect(step == (t < 1.87 ? .wait : .finish(.locked(errorMs: 0))))
        }

        // 2. Map shifting target BACKWARD by -6 s arrives during `.holding`:
        //    re-cues immediately instead of stalling paused until the 4 s deadline.
        var backwardPrime = VideoSync.Priming()
        #expect(backwardPrime.step(at: 0.0, frame: frame(0.0, count: 1), target: 30.0, rate: 1, source: .bridge) == .cue(31.5))
        #expect(backwardPrime.step(at: 0.25, frame: frame(31.0, count: 2), target: 30.25, rate: 1, source: .bridge) == .wait)
        let backwardMap = SongClipMap(offset: -6.0, sharedSeconds: 150)
        let backTarget = backwardMap.videoPosition(song: 30.50) // 24.50 (6.5 s behind held frame 31.0)
        guard case .cue(let backCue) = backwardPrime.step(
            at: 0.50, frame: frame(31.0, count: 2, paused: true), target: backTarget, rate: 1, source: .bridge
        ) else {
            Issue.record("expected immediate re-cue when negative-offset map arrives during .holding")
            return
        }
        #expect(abs(backCue - (backTarget + 1.0)) < 0.001)

        // 3. Map arriving during `.following` verification wipes tightSince and never locks onto stale pre-map target.
        var followingPrime = VideoSync.Priming()
        #expect(followingPrime.step(at: 0.0, frame: frame(20.0, count: 1), target: 20.0, rate: 1, source: .bridge, canSeek: false) == .wait)
        #expect(followingPrime.step(at: 0.08, frame: frame(20.08, count: 2), target: 20.08, rate: 1, source: .bridge, canSeek: false) == .wait)
        // At t = 0.14 (which WOULD have locked on the stale target 20.14!), +10 s map arrives -> must re-cue, never lock!
        let midFollowMap = SongClipMap(offset: 10.0, sharedSeconds: 180)
        let mapStep = followingPrime.step(
            at: 0.14, frame: frame(20.14, count: 3), target: midFollowMap.videoPosition(song: 20.14),
            rate: 1, source: .bridge, canSeek: true
        )
        #expect(mapStep == .cue(31.14))
    }

    @Test("Keyframe undershoots have bounded forward compensation then hidden slew")
    func compensatedCue() {
        var prime = VideoSync.Priming()
        for i in 0...3 {
            let t = Double(i) * 0.5
            let step = prime.step(at: t, frame: frame(19 + t), target: 20 + t, rate: 1, source: .bridge)
            if i == 3 { #expect(step == .rate(1.35)) }
            else if case .cue(let cue) = step { #expect(cue >= 21 + t && cue <= 22.5 + t) }
            else { Issue.record("expected compensated cue") }
        }
    }

    @Test("Persistent -330 ms lag in hidden following re-cues ahead into cue-and-release on attempt 1")
    func followingLagReCuesInsteadOfStalling() {
        var prime = VideoSync.Priming()
        // Initial cue lands at target -> enters .following(1), then lags -330 ms without catching up.
        #expect(prime.step(at: 0.0, frame: frame(10.0, count: 1), target: 40.0, rate: 1, source: .bridge) == .cue(41.5))
        #expect(prime.step(at: 0.55, frame: frame(40.55, count: 2), target: 40.55, rate: 1, source: .bridge) == .wait)
        guard case .rate(let firstRate) = prime.step(at: 0.70, frame: frame(40.37, count: 3), target: 40.70, rate: 1, source: .bridge) else {
            Issue.record("expected initial catch-up rate")
            return
        }
        #expect(abs(firstRate - 1.35) < 0.01)
        // Still behind by -330 ms across 0.45 s (e.g. AV1 decode ceiling): re-cues ahead cleanly.
        guard case .cue(let reCue) = prime.step(at: 1.16, frame: frame(40.83, count: 4), target: 41.16, rate: 1, source: .bridge) else {
            Issue.record("expected forward re-cue when -330 ms lag persists in .following")
            return
        }
        #expect(abs(reCue - 42.59) < 0.01)
    }

    @Test("Active cue-and-release hold crossing 4 s finishes countdown and locks on attempt 1 instead of aborting")
    func activeHoldPastFourSecondsLocksInsteadOfAborting() {
        var prime = VideoSync.Priming()
        // Replay observed 13:29 live sequence: cue #1 -> cue #2 lands ahead at t = 2.1 s
        // so countdown crosses t = 4.0 s with +470 ms remaining.
        #expect(prime.step(at: 0.0, frame: frame(10.0, count: 1), target: 40.0, rate: 1, source: .bridge) == .cue(41.5))
        guard case .cue(let secondCue) = prime.step(at: 0.7, frame: frame(40.35, count: 2), target: 40.7, rate: 1, source: .bridge) else {
            Issue.record("expected compensated second cue")
            return
        }
        #expect(secondCue > 42.0 && secondCue <= 43.2)
        // Seek #2 finishes at t = 2.1 s, landing on a keyframe at 44.47 (+2.37 s ahead of target 42.1).
        #expect(prime.step(at: 2.1, frame: frame(44.47, count: 3), target: 42.1, rate: 1, source: .bridge) == .pause)
        // Even if pause hasn't landed on the next 25 ms sample, it must not prematurely release.
        #expect(prime.step(at: 2.15, frame: frame(44.47, count: 3, paused: false), target: 42.15, rate: 1, source: .bridge) == .pause)
        // At t = 4.0 s (+470 ms left), it must keep holding instead of aborting as .retryable!
        #expect(prime.step(at: 4.0, frame: frame(44.47, count: 3, paused: true), target: 44.0, rate: 1, source: .bridge) == .wait)
        // At t = 4.43 s (+40 ms <= 50 ms lead), it releases cleanly and verifies sustained frame progress.
        #expect(prime.step(at: 4.43, frame: frame(44.47, count: 3, paused: true), target: 44.43, rate: 1, source: .bridge) == .play)
        #expect(prime.step(at: 4.48, frame: frame(44.48, count: 4), target: 44.48, rate: 1, source: .bridge) == .wait)
        #expect(prime.step(at: 4.55, frame: frame(44.55, count: 5), target: 44.55, rate: 1, source: .bridge) == .wait)
        #expect(prime.step(at: 4.61, frame: frame(44.61, count: 6), target: 44.61, rate: 1, source: .bridge) == .wait)
        #expect(prime.step(at: 4.74, frame: frame(44.74, count: 7), target: 44.74, rate: 1, source: .bridge) == .finish(.locked(errorMs: 0)))
    }

    @Test("Hot buffer uses tight cue lead and skips seeking when already on target")
    func hotBufferFastLock() throws {
        func hotFrame(_ time: Double, count: Int, paused: Bool = false) throws -> YouTubeEmbed.Frame {
            try #require(YouTubeEmbed.Frame(status: [
                "time": time, "at": t0.timeIntervalSince1970 * 1000, "rate": 1.0, "readyState": 4,
                "paused": paused, "seeking": false, "serial": 1, "bufferedAhead": 18.0, "presented": count
            ], now: t0))
        }
        // Already within 150 ms of target: locks without issuing any seek!
        var onTarget = VideoSync.Priming()
        #expect(onTarget.step(at: 0.0, frame: try hotFrame(10.02, count: 1), target: 10.0, rate: 1, source: .bridge) == .wait)
        #expect(onTarget.step(at: 0.08, frame: try hotFrame(10.10, count: 2), target: 10.08, rate: 1, source: .bridge) == .wait)
        #expect(onTarget.step(at: 0.14, frame: try hotFrame(10.16, count: 3), target: 10.14, rate: 1, source: .bridge) == .wait)
        #expect(onTarget.step(at: 0.21, frame: try hotFrame(10.23, count: 4), target: 10.21, rate: 1, source: .bridge) == .wait)
        #expect(onTarget.step(at: 0.34, frame: try hotFrame(10.36, count: 5), target: 10.34, rate: 1, source: .bridge) == .finish(.locked(errorMs: 20)))

        // Needs seek with 18 s buffered ahead: cues only +1.2 s ahead instead of +1.5 s!
        var hotSeek = VideoSync.Priming()
        #expect(hotSeek.step(at: 0.0, frame: try hotFrame(0.5, count: 1), target: 3.0, rate: 1, source: .bridge) == .cue(4.2))
        // If a slow AV1 keyframe MSE seek still undershoots after 1.4 s, retry #2 adapts using measured latency.
        guard case .cue(let retryCue) = hotSeek.step(at: 1.4, frame: try hotFrame(4.1, count: 2), target: 4.4, rate: 1, source: .bridge) else {
            Issue.record("expected latency-adapted retry cue after slow buffered seek")
            return
        }
        #expect(retryCue >= 6.4 && retryCue <= 6.9)
    }

    @Test("Post-release priming avoids playbackRate churn during resume spinup and learns settled play delay")
    func postReleaseSpinupDoesNotChurnPlaybackRate() {
        var prime = VideoSync.Priming(playStartLead: 0.24)
        #expect(prime.step(at: 0.0, frame: frame(10.0, count: 1), target: 20.0, rate: 1, source: .bridge) == .cue(21.5))
        #expect(prime.step(at: 0.55, frame: frame(21.5, count: 2), target: 20.55, rate: 1, source: .bridge) == .pause)
        // Release 220 ms early when within playStartLead.
        #expect(prime.step(at: 1.28, frame: frame(21.5, count: 2, paused: true), target: 21.28, rate: 1, source: .bridge) == .play)
        // During the 500 ms resume spinup, even if mediaTime is still settling ahead/behind, never spam playbackRate!
        for step in 1...12 {
            let t = 1.28 + Double(step) * 0.03
            let action = prime.step(at: t, frame: frame(21.5, count: 2), target: 20.0 + t, rate: 1, source: .bridge)
            #expect(action == .wait, "must not mutate playbackRate during resume spinup (got \(action) at t=\(t))")
        }
        // At +0.47 s after release, WebKit settles after ~210 ms real play delay (error = +10 ms) and locks smoothly.
        #expect(prime.step(at: 1.75, frame: frame(21.76, count: 3), target: 21.75, rate: 1, source: .bridge) == .wait)
        #expect(prime.playStartLead > 0.20 && prime.playStartLead < 0.25)
        #expect(prime.step(at: 1.85, frame: frame(21.86, count: 5), target: 21.85, rate: 1, source: .bridge) == .wait)
        #expect(prime.step(at: 1.95, frame: frame(21.96, count: 8), target: 21.95, rate: 1, source: .bridge) == .wait)
        #expect(prime.step(at: 2.01, frame: frame(22.02, count: 10), target: 22.01, rate: 1, source: .bridge) == .finish(.locked(errorMs: 10)))
    }

    @Test("Audible delay precedes segment selection at non-unit speed")
    func audibleClock() throws {
        let song = snapshot(id: "meta:1", title: "A", elapsed: 10.1, rate: 1.5)
        let map = try #require(SongClipMap(segments: [
            .init(video: 0, song: 0, duration: 10), .init(video: 20, song: 10, duration: 10)
        ]))
        let audible = VideoSync.audibleSong(song, at: t0, delay: 0.2)
        #expect(abs(map.videoPosition(song: audible) - 9.8) < 0.001)
        #expect(VideoSync.audibleSong(song, at: t0, delay: 12) == 0)
    }

    // MARK: - 5. Late `.clip` capability / reconnect bounded retry & hearing retry

    @Test("Late .clip capability and reconnect trigger bounded pairing retries; permanent .noPairing stops retries")
    func bridgeAvailabilityBoundedRetries() {
        var coord = WallpaperSyncCoordinator()
        let gen = coord.beginSession(snapshot: snapshot(id: "sp:1", source: .spotify, title: "Glass Harbor"))
        let cid = "youtube:ahenkVid001"

        // Initial attempt fails transiently with `.noCapability`.
        let beganInitial = coord.beginPairing(candidateID: cid, isRetry: false)
        #expect(beganInitial)
        let fin0 = coord.finishPairing(candidateID: cid, generation: gen, outcome: .transient(.noCapability))
        #expect(fin0.accepted && !fin0.shouldRetryImmediately)

        // 1st `onClipBridgeAvailable`: eligible for bounded retry #1.
        let retryList1 = coord.clipBridgeBecameAvailable(candidateIDs: [cid], verifiedIDs: [])
        #expect(retryList1 == [cid])
        let beganRetry1 = coord.beginPairing(candidateID: cid, isRetry: true)
        #expect(beganRetry1)
        #expect(coord.pairingRetries[cid] == 1)
        _ = coord.finishPairing(candidateID: cid, generation: gen, outcome: .transient(.disconnected))

        // 2nd `onClipBridgeAvailable`: eligible for bounded retry #2; while in-flight, another reconnect queues retry #3!
        let retryList2 = coord.clipBridgeBecameAvailable(candidateIDs: [cid], verifiedIDs: [])
        #expect(retryList2 == [cid])
        let beganRetry2 = coord.beginPairing(candidateID: cid, isRetry: true)
        #expect(beganRetry2)
        #expect(coord.pairingRetries[cid] == 2)
        // Reconnect while retry #2 is in-flight queues an immediate follow-up if #2 fails transiently.
        let retryWhileInFlight = coord.clipBridgeBecameAvailable(candidateIDs: [cid], verifiedIDs: [])
        #expect(retryWhileInFlight.isEmpty)
        let fin2 = coord.finishPairing(candidateID: cid, generation: gen, outcome: .transient(.timedOut))
        #expect(fin2.accepted && fin2.shouldRetryImmediately)

        // Retry #3 executes and exhausts the retry cap (`maxPairingRetries = 3`).
        let beganRetry3 = coord.beginPairing(candidateID: cid, isRetry: true)
        #expect(beganRetry3)
        #expect(coord.pairingRetries[cid] == 3)
        _ = coord.finishPairing(candidateID: cid, generation: gen, outcome: .transient(.tabMissing))
        let exhaustedRetries = coord.clipBridgeBecameAvailable(candidateIDs: [cid], verifiedIDs: [])
        #expect(exhaustedRetries.isEmpty, "retry budget is bounded")

        // Confirmed `.noPairing` never retries on bridge availability.
        let cid2 = "youtube:ahenkVid002"
        let beganCid2 = coord.beginPairing(candidateID: cid2, isRetry: false)
        #expect(beganCid2)
        _ = coord.finishPairing(candidateID: cid2, generation: gen, outcome: .noPairing)
        let noPairingRetries = coord.clipBridgeBecameAvailable(candidateIDs: [cid2], verifiedIDs: [])
        #expect(noPairingRetries.isEmpty)

        // Transient hearing failures schedule bounded retries without player recreation.
        let h1 = coord.nextHearingRetryDelay(candidateID: cid)
        let h2 = coord.nextHearingRetryDelay(candidateID: cid)
        let h3 = coord.nextHearingRetryDelay(candidateID: cid)
        let h4 = coord.nextHearingRetryDelay(candidateID: cid)
        #expect(h1 == 1.5 && h2 == 3.0 && h3 == 4.5 && h4 == nil)
    }

    // MARK: - 6. BridgeClip.direction == .counterpart & songVideoType

    @Test("BridgeClip.direction == .counterpart and songVideoType wire cleanly into SongClipMap and ClipPairingOutcome")
    func counterpartDirectionAndSongVideoType() throws {
        // Extension 1.7.6 reversed wrapper (primary=ATV song, counterpart=OMV video) normalized into video/song order.
        let counterpartClip = BridgeClip(
            videoID: "ahenkTex00V",
            songID: "ahenkTex00S",
            songSeconds: 106,
            direction: .counterpart,
            songVideoType: "MUSIC_VIDEO_TYPE_ATV",
            segments: [
                .init(video: 44.46, song: 0, duration: 60),
                .init(video: 120.46, song: 60, duration: 46),
            ]
        )
        let map = try #require(SongClipMap(
            counterpartClip, songID: "ahenkTex00S", videoID: "ahenkTex00V", songDuration: 106, videoDuration: 202
        ))
        #expect(map.isVerified && map.segments.count == 2)
        #expect(abs(map.videoPosition(song: 10) - 54.46) < 0.001)
        #expect(abs(map.videoPosition(song: 70) - 130.46) < 0.001)

        // Also verified through `ClipPairingOutcome.resolve`.
        let track = Track(id: "https://music.youtube.com/watch?v=ahenkTex00S", source: .youtubeMusic, title: "TEXAS", artist: "Artist", duration: 106)
        let resolved = ClipPairingOutcome.resolve(.success(counterpartClip), track: track, videoID: "ahenkTex00V", videoDuration: 202)
        #expect(resolved == .mapped(map))

        // Forward clip whose `songVideoType` is NOT an art track (e.g. OMV or podcast) is rejected!
        let badTypeClip = BridgeClip(
            videoID: "ahenkTex00V", songID: "ahenkTex00S", songSeconds: 106,
            direction: .counterpart, songVideoType: "MUSIC_VIDEO_TYPE_OMV",
            segments: [.init(video: 44.46, song: 0, duration: 106)]
        )
        #expect(SongClipMap(badTypeClip, songID: "ahenkTex00S", videoID: "ahenkTex00V", songDuration: 106, videoDuration: 202) == nil)
        #expect(SongClipMap(badTypeClip, songDuration: 106) == nil)

        // Untyped `.counterpart` without songID, songVideoType, or songSeconds is rejected.
        let ungrounded = BridgeClip(
            videoID: "ahenkTex00V", songID: "ahenkTex00S", songSeconds: nil,
            direction: .counterpart, songVideoType: nil,
            segments: [.init(video: 44.46, song: 0, duration: 106)]
        )
        #expect(SongClipMap(ungrounded, songID: nil, videoID: "ahenkTex00V", songDuration: 106, videoDuration: 202) == nil)
        #expect(SongClipMap(ungrounded, songDuration: 106) == nil)

        // Unnormalized reversed axes (`videoID == songID`, `songID == videoID`) still swap axes when type allows video,
        // and reject when `songVideoType` claims the counterpart is an ATV.
        let unnormalizedReversed = BridgeClip(
            videoID: "ahenkTex00S", songID: "ahenkTex00V", songSeconds: 202,
            direction: .counterpart, songVideoType: "MUSIC_VIDEO_TYPE_OMV",
            segments: [.init(video: 0, song: 44.46, duration: 106)]
        )
        let swapped = try #require(SongClipMap(
            unnormalizedReversed, songID: "ahenkTex00S", videoID: "ahenkTex00V", songDuration: 106, videoDuration: 202
        ))
        #expect(abs(swapped.videoPosition(song: 10) - 54.46) < 0.001)

        let invalidReversedATV = BridgeClip(
            videoID: "ahenkTex00S", songID: "ahenkTex00V", songSeconds: 202,
            direction: .counterpart, songVideoType: "MUSIC_VIDEO_TYPE_ATV",
            segments: [.init(video: 0, song: 44.46, duration: 106)]
        )
        #expect(SongClipMap(invalidReversedATV, songID: "ahenkTex00S", videoID: "ahenkTex00V", songDuration: 106, videoDuration: 202) == nil)

        // Failure mapping distinguishes transient failures from permanent `.noPairing`.
        #expect(ClipPairingOutcome.resolve(.failure(.noCapability), track: track, videoID: "ahenkTex00V", videoDuration: 202) == .transient(.noCapability))
        #expect(ClipPairingOutcome.resolve(.failure(.disconnected), track: track, videoID: "ahenkTex00V", videoDuration: 202) == .transient(.disconnected))
        #expect(ClipPairingOutcome.resolve(.failure(.timedOut), track: track, videoID: "ahenkTex00V", videoDuration: 202) == .transient(.timedOut))
        #expect(ClipPairingOutcome.resolve(.failure(.tabMissing), track: track, videoID: "ahenkTex00V", videoDuration: 202) == .transient(.tabMissing))
        #expect(ClipPairingOutcome.resolve(.failure(.noPairing), track: track, videoID: "ahenkTex00V", videoDuration: 202) == .noPairing)
    }

    // MARK: - 7. Incremental audio alignment, mid-song starts, jitter resilience & caption race

    @Test("ClipSampleBuffer preserves accumulated samples across >50 ms jitter, overlaps, and inter-window gaps")
    func sampleBufferJitterResilience() {
        let rate = 1_000.0
        var buf = ClipSampleBuffer()
        let first = [Float](repeating: 1, count: 5_000) // 0.0 -> 5.0 s
        buf.append(first, from: 0, rate: rate)
        #expect(buf.start == 0 && abs(buf.end - 5.0) < 0.001)

        // 180 ms forward timestamp jitter (>50 ms old cutoff!) preserves `first` via exact zero-padding!
        let second = [Float](repeating: 2, count: 4_000) // 5.18 -> 9.18 s
        buf.append(second, from: 5.18, rate: rate)
        #expect(buf.start == 0)
        #expect(abs(buf.end - 9.18) < 0.002)
        #expect(buf.samples[0] == 1 && buf.samples[5_050] == 0 && buf.samples[5_200] == 2)

        // Slight backward overlap (-120 ms) trims overlap without throwing away prior samples!
        let third = [Float](repeating: 3, count: 2_000) // 9.06 -> 11.06 s
        buf.append(third, from: 9.06, rate: rate)
        #expect(buf.start == 0 && abs(buf.end - 11.06) < 0.002)
        #expect(buf.samples[0] == 1 && buf.samples.last == 3)

        // Genuine large seek (+25 s) resets cleanly to the new position.
        let jumped = [Float](repeating: 4, count: 4_000)
        buf.append(jumped, from: 36.0, rate: rate)
        #expect(buf.start == 36.0 && buf.samples.count == 4_000 && buf.samples[0] == 4)
    }

    @Test("Incremental bridge alignment handles mid-song starts past 72 s, long intros, and rejects unknown positions")
    func incrementalBridgeAlignmentMidSongAndLongIntro() async throws {
        let rate = Self.sampleRate
        let song = makeMusic(seconds: 140, seed: 404)
        let offset = 45.0 // mid-song at 95 s matches clip at 140 s (far beyond old 72 s / 6-chunk cap!)
        let clip = makeClip(from: song, offset: offset, clipDuration: 210, introSeed: 505)

        let slice: @Sendable ([Float], TimeInterval, TimeInterval) -> ClipAudioChunk = { buffer, from, seconds in
            let lo = max(0, Int((from * rate).rounded()))
            let hi = min(buffer.count, Int(((from + seconds) * rate).rounded()))
            guard hi - lo >= Int(AudioClipAligner.minimumOverlapSeconds * rate) else { return .notYet(heldUntil: Double(buffer.count) / rate) }
            return .sound(HeldSound(start: Double(lo) / rate, sampleRate: rate, samples: Array(buffer[lo..<hi])))
        }

        // Unknown position must refuse alignment cleanly without poisoning state.
        let unknownResult = await ClipAlignmentEngine.correlateBridgeAudio(
            songAt: 95, isPositionKnown: false, songDuration: 140, videoDuration: 210,
            allowed: SongClip.possibleOffsets(songDuration: 140, videoDuration: 210)!,
            fetchSong: { from, sec in slice(song, from, sec) },
            fetchClip: { from, sec in slice(clip, from, sec) },
            onLikely: { _ in }, pollDelay: .milliseconds(1)
        )
        #expect(unknownResult.match == nil && unknownResult.transientFailure)

        // Mid-song start at 95 s adapts clip cursor away from 0 s and recovers +45 s cleanly!
        let requestedStarts = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])
        let midSongResult = await ClipAlignmentEngine.correlateBridgeAudio(
            songAt: 95, isPositionKnown: true, songDuration: 140, videoDuration: 210,
            allowed: SongClip.possibleOffsets(songDuration: 140, videoDuration: 210)!,
            fetchSong: { from, sec in slice(song, from, sec) },
            fetchClip: { from, sec in
                requestedStarts.withLock { $0.append(from) }
                return slice(clip, from, sec)
            },
            onLikely: { _ in }, pollDelay: .milliseconds(1)
        )
        let match = try #require(midSongResult.match)
        #expect(match.isConfident)
        #expect(abs(match.offset - offset) < 0.05)
        let firstClipRequest = try #require(requestedStarts.withLock { $0.first })
        #expect(firstClipRequest >= 80, "mid-song start must adapt clip read cursor near song position instead of starting at 0 s")

        // Long 92 s cinematic intro from t = 0 s (beyond old 72 s cap) recovers +92 s!
        let longOffset = 92.0
        let shortSong = makeMusic(seconds: 40, seed: 606)
        let longIntroClip = makeClip(from: shortSong, offset: longOffset, clipDuration: 150, introSeed: 707)
        let longIntroResult = await ClipAlignmentEngine.correlateBridgeAudio(
            songAt: 0, isPositionKnown: true, songDuration: 40, videoDuration: 150,
            allowed: SongClip.possibleOffsets(songDuration: 40, videoDuration: 150)!,
            fetchSong: { from, sec in slice(shortSong, from, sec) },
            fetchClip: { from, sec in slice(longIntroClip, from, sec) },
            onLikely: { _ in }, pollDelay: .milliseconds(1)
        )
        let longMatch = try #require(longIntroResult.match)
        #expect(longMatch.isConfident)
        #expect(abs(longMatch.offset - longOffset) < 0.05)
    }

    @Test("Incremental system audio starts at 5 s, forwards songPlaybackRate, and preserves samples across gaps")
    func incrementalSystemAudioWithPlaybackRate() async throws {
        let rate = Self.sampleRate
        let playbackRate = 1.2
        let song = makeMusic(seconds: 40, seed: 808)
        let trueOffset = 18.5
        let clip = makeClip(from: song, offset: trueOffset, clipDuration: 70, introSeed: 909)

        // Resample song to wall-clock speed `1.2x` to simulate a sped-up process tap capture.
        let wallCount = Int(Double(song.count) / playbackRate)
        let wallSong: [Float] = (0..<wallCount).map { i in
            let x = Double(i) * playbackRate
            let idx = min(Int(x), song.count - 1)
            let next = min(idx + 1, song.count - 1)
            return song[idx] + Float(x - Double(idx)) * (song[next] - song[idx])
        }

        let track = Track(id: "sp:varispeed", source: .spotify, title: "Fast Pulse", artist: "Nova Atlas", duration: 40)
        let cursor = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)
        let requestedDurations = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])

        let result = await ClipAlignmentEngine.correlateSystemAudio(
            track: track,
            videoDuration: 70,
            allowed: SongClip.possibleOffsets(songDuration: 40, videoDuration: 70)!,
            snapshot: {
                let wall = cursor.withLock { $0 }
                return NowPlayingSnapshot(
                    track: track, elapsedTime: wall * playbackRate, playbackRate: playbackRate,
                    timestamp: t0.addingTimeInterval(wall), isPositionKnown: true, contentKind: .music
                )
            },
            listen: { seconds in
                requestedDurations.withLock { $0.append(seconds) }
                let wallStart = cursor.withLock { $0 }
                let lo = Int((wallStart * rate).rounded())
                let hi = min(wallSong.count, Int(((wallStart + seconds) * rate).rounded()))
                guard hi > lo else { return nil }
                // Advance cursor with an extra 0.5 s gap to simulate inter-window correlation latency!
                cursor.withLock { $0 = wallStart + seconds + 0.5 }
                let began = t0.addingTimeInterval(wallStart)
                return SystemAudioWindow(
                    samples: Array(wallSong[lo..<hi]), sampleRate: rate,
                    beganAt: began, endedAt: began.addingTimeInterval(Double(hi - lo) / rate)
                )
            },
            fetchClip: { from, seconds in
                let lo = max(0, Int((from * rate).rounded()))
                let hi = min(clip.count, Int(((from + seconds) * rate).rounded()))
                guard hi - lo >= Int(AudioClipAligner.minimumOverlapSeconds * rate) else {
                    return .notYet(heldUntil: Double(clip.count) / rate)
                }
                return .sound(HeldSound(start: Double(lo) / rate, sampleRate: rate, samples: Array(clip[lo..<hi])))
            },
            onLikely: { _ in },
            now: { t0 },
            pollDelay: .milliseconds(1)
        )

        #expect(requestedDurations.withLock { $0.first } == 5.0, "first system window must start incrementally at 5 s, not 12 s")
        let match = try #require(result.match)
        #expect(match.isConfident)
        #expect(abs(match.offset - trueOffset) < 0.08)
    }

    @Test("Caption guidance remains provisional and never cancels acoustic verification")
    func provisionalCaptions() async {
        let captionMap = SongClipMap(offset: 44.46, sharedSeconds: 106)
        let verified = SongClipMap(offset: 44.61, sharedSeconds: 106)
        let (stream, continuation) = AsyncStream<SongClipMap>.makeStream()
        let outcome = await ClipAlignmentEngine.race(
            audio: {
                for await map in stream {
                    #expect(map == captionMap.provisional)
                    #expect(!Task.isCancelled)
                    return ClipAlignmentEngine.AudioRunResult(map: verified)
                }
                return ClipAlignmentEngine.AudioRunResult(transientFailure: true)
            },
            captions: { captionMap },
            onLikely: { map in
                continuation.yield(map)
                continuation.finish()
            }
        )
        #expect(outcome == .matched(verified, source: .audio))

        // When captions return nil quickly, race continues waiting for audio and returns audio's match.
        let audioMap = SongClipMap(offset: 12.25, sharedSeconds: 180, confidence: .verified)
        let audioWins = await ClipAlignmentEngine.race(
            audio: {
                await Task.yield()
                return ClipAlignmentEngine.AudioRunResult(map: audioMap)
            },
            captions: { nil }
        )
        #expect(audioWins == .matched(audioMap, source: .audio))
    }

    // MARK: - 8. Smooth `.setRate` micro-slew vs hard `.seek` on discontinuities

    @Test("ClockDriver applies bounded micro-slew and restores nominal rate for minor drift, and hard-seeks on discontinuities")
    func smoothMicroSlewVsHardSeekDiscontinuity() {
        // ClockSource selection across bridge vs MediaRemote / desktop sources.
        let bridgeSnap = snapshot(id: "https://music.youtube.com/watch?v=x1234567890", instance: "webapp/42", title: "A")
        let safariWebAppSnap = snapshot(id: "meta:1", bundle: "com.apple.Safari.WebApp.ABC", instance: nil, title: "A")
        let spotifySnap = snapshot(id: "spotify:track:1", source: .spotify, bundle: "com.spotify.client", instance: nil, title: "A")
        let localSnap = snapshot(id: "local:1", source: .local, bundle: nil, instance: nil, title: "A")
        #expect(VideoSync.clockSource(for: bridgeSnap) == .bridge)
        #expect(VideoSync.clockSource(for: localSnap) == .bridge)
        #expect(VideoSync.clockSource(for: safariWebAppSnap) == .mediaRemote)
        #expect(VideoSync.clockSource(for: spotifySnap) == .mediaRemote)

        // Clamping stays safely within ±12% of nominal.
        #expect(VideoSync.clampedPlaybackRate(1.5, nominal: 1.0) == 1.12)
        #expect(VideoSync.clampedPlaybackRate(0.5, nominal: 1.0) == 0.88)
        #expect(abs(VideoSync.clampedPlaybackRate(1.5, nominal: 1.2) - 1.344) < 0.0001)

        // 1. Sustained minor drift (-0.25 s) on bridge clock converges quickly via smooth `.setRate` with ZERO hard seeks!
        var driver = VideoSync.ClockDriver()
        var videoPos = 20.0 - 0.25
        var decoderRate = 1.0
        var rateChanges = 0
        var seeks = 0
        var convergedAt: Double?
        for step in 0..<(40 * 4) {
            let elapsed = Double(step) * 0.25
            let target = 20.0 + elapsed
            if step > 0 { videoPos += 0.25 * decoderRate }
            let cmd = driver.step(
                time: videoPos, target: target, duration: 210,
                rate: 1.0, sampledRate: decoderRate, now: t0.addingTimeInterval(elapsed),
                source: .bridge
            )
            switch cmd {
            case .none:
                break
            case .setRate(let r):
                #expect((0.88...1.12).contains(r))
                decoderRate = r
                if abs(r - 1.0) > 0.001 { rateChanges += 1 }
            case .seek:
                seeks += 1
            }
            if convergedAt == nil, abs(videoPos - target) <= 0.06, decoderRate == 1.0 {
                convergedAt = elapsed
            }
        }
        #expect(seeks == 0 && driver.corrections == 0, "minor drift must converge smoothly via micro-slew")
        #expect(rateChanges > 0)
        #expect(convergedAt != nil && convergedAt! <= 3.0, "250 ms drift should converge within ~3 s via ±12% slew")
        #expect(decoderRate == 1.0, "nominal rate must be restored once converged inside deadband")
        #expect(abs(videoPos - (20.0 + 39.75)) <= 0.06)

        // 1b. If the embedded player silently resets playbackRate back to 1.0 mid-slew, ClockDriver re-applies the active slew.
        var resetDriver = VideoSync.ClockDriver()
        _ = resetDriver.step(time: 10.0 - 0.22, target: 10.0, duration: 210, rate: 1.0, sampledRate: 1.0, now: t0, source: .bridge)
        guard case .setRate(let slewed) = resetDriver.step(
            time: 10.25 - 0.22, target: 10.25, duration: 210, rate: 1.0, sampledRate: 1.0, now: t0 + 0.25, source: .bridge
        ), slewed > 1.05 else {
            Issue.record("expected initial micro-slew rate > 1.05")
            return
        }
        let reasserted = resetDriver.step(
            time: 10.50 - 0.22, target: 10.50, duration: 210, rate: 1.0, sampledRate: 1.0, now: t0 + 0.50, source: .bridge
        )
        #expect(reasserted == .setRate(slewed), "must re-assert micro-slew if YouTube resets video.playbackRate back to 1.0")

        // 2. Discontinuity during buffering is preserved and triggers a hard seek on the first non-buffering frame.
        driver.markDiscontinuity()
        let whileBuffering = driver.step(
            time: nil, target: 85.0, duration: 210,
            rate: 1.0, sampledRate: 1.0, now: t0.addingTimeInterval(41),
            source: .bridge, buffering: true
        )
        #expect(whileBuffering == .none && driver.pendingDiscontinuity)

        let afterBuffering = driver.step(
            time: 60.0, target: 85.0, duration: 210,
            rate: 1.0, sampledRate: 1.03, now: t0.addingTimeInterval(41.25),
            source: .bridge, buffering: false
        )
        guard case .seek(let seekPos, let resetRate) = afterBuffering else {
            Issue.record("expected hard seek after preserved discontinuity, got \(afterBuffering)")
            return
        }
        #expect(seekPos > 85.0 && resetRate == 1.0 && driver.corrections == 1 && !driver.pendingDiscontinuity)

        // 3. Song nominal playback rate change (1.0 -> 1.25) updates decoder cleanly without seeking.
        let rateShift = driver.step(
            time: 85.5, target: 85.5, duration: 210,
            rate: 1.25, sampledRate: 1.0, now: t0.addingTimeInterval(42),
            source: .bridge
        )
        #expect(rateShift == .setRate(1.25))
    }
}
