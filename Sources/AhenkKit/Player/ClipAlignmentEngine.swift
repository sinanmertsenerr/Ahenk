import Foundation

/// Outcome of asking YouTube Music's bridge for a song/clip pairing, keeping
/// transient transport/capability errors separate from confirmed `.noPairing`.
public enum ClipPairingOutcome: Equatable, Sendable {
    case mapped(SongClipMap)
    /// Confirmed no pairing for this video or incompatible recording/duration.
    case noPairing
    /// Transient transport, capability, or reconnect failure: retryable.
    case transient(BridgeFailure)

    public static func resolve(
        _ result: Result<BridgeClip, BridgeFailure>,
        track: Track,
        videoID: String,
        videoDuration: TimeInterval?
    ) -> ClipPairingOutcome {
        switch result {
        case .failure(let failure):
            switch failure {
            case .noPairing, .rejected:
                return .noPairing
            case .disconnected, .timedOut, .tabMissing, .noCapability, .invalidResponse:
                return .transient(failure)
            }
        case .success(let clip):
            guard let map = SongClipMap(
                clip,
                songID: SongClip.recordingID(track),
                videoID: videoID,
                songDuration: track.duration,
                videoDuration: videoDuration
            ) else {
                return .noPairing
            }
            return .mapped(map)
        }
    }
}

/// Answer returned by either a song tab (`heldSoundResult`) or the embedded
/// clip player (`YouTubeMediaView.sound`) for a requested audio window.
public enum ClipAudioChunk: Equatable, Sendable {
    case sound(HeldSound)
    /// Player buffers up to `heldUntil` seconds so far (more not buffered yet).
    case notYet(heldUntil: Double?)
    case failed(String)
}

/// A wall-clock captured slice of the playing app's audio (process tap).
public struct SystemAudioWindow: Equatable, Sendable {
    public var samples: [Float]
    public var sampleRate: Double
    public var beganAt: Date
    public var endedAt: Date

    public init(samples: [Float], sampleRate: Double, beganAt: Date, endedAt: Date) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.beganAt = beganAt
        self.endedAt = endedAt
    }

    public var seconds: TimeInterval { Double(samples.count) / max(1, sampleRate) }
}

/// Accumulates audio chunks without discarding valid buffers on small clock
/// jitter (>50 ms), minor overlaps, or inter-window correlation pauses.
public struct ClipSampleBuffer: Equatable, Sendable {
    public private(set) var samples: [Float] = []
    public private(set) var start: TimeInterval = 0
    public private(set) var sampleRate: Double = 0
    /// Playback speed of wall-clock samples (`1.0` for decoded media PCM).
    public private(set) var playbackRate: Double = 1.0

    /// Sub-40 ms rounding jitter appends directly without injecting silence.
    public static let contiguousTolerance: TimeInterval = 0.04
    /// Forward gaps up to 10 s (e.g. inter-window FFT/fetch pauses or clock
    /// jitter) are zero-padded so both windows stay aligned at exact media times.
    public static let maximumBridgeableGap: TimeInterval = 10.0

    public init() {}

    public var isEmpty: Bool { samples.isEmpty }

    public var wallDuration: TimeInterval {
        sampleRate > 0 ? Double(samples.count) / sampleRate : 0
    }

    public var mediaDuration: TimeInterval {
        wallDuration * playbackRate
    }

    public var end: TimeInterval {
        start + mediaDuration
    }

    /// Appends `chunk` starting at media timestamp `at`, preserving existing
    /// samples across jitter, overlaps, and bounded gaps; resets only on rate
    /// changes or genuine large seeks.
    public mutating func append(
        _ chunk: [Float],
        from at: TimeInterval,
        rate: Double,
        playbackRate: Double = 1.0,
        maxSpan: TimeInterval = 120.0
    ) {
        guard !chunk.isEmpty, rate.isFinite, rate > 0, at.isFinite, at >= 0,
              playbackRate.isFinite, playbackRate > 0
        else { return }

        if samples.isEmpty || abs(sampleRate - rate) >= 1 || abs(self.playbackRate - playbackRate) >= 0.02 {
            samples = chunk
            start = at
            sampleRate = rate
            self.playbackRate = playbackRate
            return
        }

        let gap = at - end
        if abs(gap) <= Self.contiguousTolerance {
            samples.append(contentsOf: chunk)
            return
        }

        if gap < -Self.contiguousTolerance, at >= start - 0.5 {
            // Overlapping chunk (e.g. clock jitter backwards or overlapping read):
            // trim only the overlapping prefix and keep all prior samples intact.
            let overlapMedia = max(0, end - at)
            let skip = Int((overlapMedia / playbackRate * rate).rounded())
            if skip >= chunk.count { return }
            if skip > 0 {
                samples.append(contentsOf: chunk[skip...])
            } else {
                samples.append(contentsOf: chunk)
            }
            return
        }

        if at < start {
            // Earlier chunk (e.g. backward sweep for negative offsets): prepend when contiguous or bridgeable.
            let chunkMedia = Double(chunk.count) / rate * playbackRate
            let chunkEnd = at + chunkMedia
            let gapBefore = start - chunkEnd
            let projectedSpan = end - at
            if projectedSpan <= maxSpan {
                if abs(gapBefore) <= Self.contiguousTolerance {
                    samples = chunk + samples
                    start = at
                    return
                }
                if gapBefore < -Self.contiguousTolerance, chunkEnd > start {
                    let keepMedia = max(0, start - at)
                    let keep = min(chunk.count, Int((keepMedia / playbackRate * rate).rounded()))
                    if keep > 0 {
                        samples = Array(chunk[..<keep]) + samples
                        start = at
                    }
                    return
                }
                if gapBefore > Self.contiguousTolerance, gapBefore <= Self.maximumBridgeableGap {
                    let padSamples = Int((gapBefore / playbackRate * rate).rounded())
                    var combined: [Float] = []
                    combined.reserveCapacity(chunk.count + padSamples + samples.count)
                    combined.append(contentsOf: chunk)
                    if padSamples > 0 {
                        combined.append(contentsOf: repeatElement(Float(0), count: padSamples))
                    }
                    combined.append(contentsOf: samples)
                    samples = combined
                    start = at
                    return
                }
            }
        }

        if gap > Self.contiguousTolerance, gap <= Self.maximumBridgeableGap {
            let chunkMedia = Double(chunk.count) / rate * playbackRate
            let projectedSpan = (at + chunkMedia) - start
            if projectedSpan <= maxSpan {
                let padSamples = Int((gap / playbackRate * rate).rounded())
                if padSamples > 0 {
                    samples.append(contentsOf: repeatElement(Float(0), count: padSamples))
                }
                samples.append(contentsOf: chunk)
                return
            }
        }

        // Genuine large seek or exceeded span budget: start fresh at the new location.
        samples = chunk
        start = at
        sampleRate = rate
        self.playbackRate = playbackRate
    }

    /// Linearly resamples mono PCM when song and clip sample rates differ.
    public static func resample(_ samples: [Float], from sourceRate: Double, to targetRate: Double) -> [Float] {
        guard !samples.isEmpty, sourceRate > 0, targetRate > 0, abs(sourceRate - targetRate) > 1 else { return samples }
        let ratio = sourceRate / targetRate
        let count = Int((Double(samples.count) / ratio).rounded(.down))
        guard count > 0 else { return [] }
        var output = [Float](repeating: 0, count: count)
        let last = samples.count - 1
        for i in 0..<count {
            let pos = Double(i) * ratio
            let idx = Int(pos)
            if idx >= last {
                output[i] = samples[last]
            } else {
                let frac = Float(pos - Double(idx))
                output[i] = samples[idx] + (samples[idx + 1] - samples[idx]) * frac
            }
        }
        return output
    }
}

/// Plans incremental audio capture windows and adaptive clip decode ranges for
/// cold starts, mid-song starts, and long cinematic intros.
public enum ClipAlignmentPlanner {
    /// Incremental system-audio capture durations (totaling up to ~56 s).
    /// Starts at 5 s to hit `AudioClipAligner.minimumOverlapSeconds` (4 s) fast.
    public static let systemWindowSchedule: [TimeInterval] = [5, 4, 5, 8, 10, 12, 12]
    /// Progressive bridge-tab chunk sizes for rapid early lock (~5 s, ~11 s, ~21 s, ...).
    public static let bridgeChunkSchedule: [TimeInterval] = [5, 6, 10, 12, 15]
    public static let maximumSongSeconds: TimeInterval = 56
    public static let maximumSystemAudioSeconds: TimeInterval = 75

    public struct ClipReadWindow: Equatable, Sendable {
        public var initialCursor: TimeInterval
        public var forwardEnd: TimeInterval
        public var earliestReachable: TimeInterval
        public var maxCollectedSeconds: TimeInterval
        public var maxChunks: Int
    }

    public static func systemWindowSeconds(forAttempt index: Int) -> TimeInterval {
        guard !systemWindowSchedule.isEmpty else { return 5 }
        return systemWindowSchedule[min(max(0, index), systemWindowSchedule.count - 1)]
    }

    public static func bridgeChunkSeconds(forAttempt index: Int) -> TimeInterval {
        guard !bridgeChunkSchedule.isEmpty else { return 12 }
        return bridgeChunkSchedule[min(max(0, index), bridgeChunkSchedule.count - 1)]
    }

    /// Computes where to begin and how far to read clip audio given the song's
    /// current position and `SongClip.possibleOffsets`, avoiding rigid 0 s / 72 s
    /// limits that break mid-song starts and long intros.
    public static func clipReadWindow(
        songStart: TimeInterval,
        songDuration: TimeInterval,
        videoDuration: TimeInterval?,
        allowed: ClosedRange<TimeInterval>
    ) -> ClipReadWindow {
        let clipLimit = (videoDuration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }) ?? .infinity
        let safeSongStart = max(0, songStart.isFinite ? songStart : 0)
        let earliest = max(0, safeSongStart + allowed.lowerBound)
        let minChunk = AudioClipAligner.minimumOverlapSeconds

        let initialCursor: TimeInterval
        if safeSongStart <= 10 {
            initialCursor = earliest
        } else {
            let preferred = max(earliest, safeSongStart - 8)
            initialCursor = clipLimit.isFinite ? min(preferred, max(0, clipLimit - minChunk)) : preferred
        }

        let extraVideo = max(0, (clipLimit.isFinite ? clipLimit : 0) - max(0, songDuration))
        let searchAhead = max(96.0, extraVideo + 30.0)
        let boundedUpper = min(max(0, allowed.upperBound), searchAhead)
        let desiredEnd = safeSongStart + max(24.0, boundedUpper) + 15.0
        let forwardEnd = min(clipLimit, desiredEnd)

        let span = forwardEnd.isFinite ? max(120.0, min(210.0, (forwardEnd - initialCursor) + 12.0)) : 180.0
        let maxChunks = max(12, Int(ceil(span / 12.0)) + 4)

        return ClipReadWindow(
            initialCursor: initialCursor,
            forwardEnd: forwardEnd,
            earliestReachable: earliest,
            maxCollectedSeconds: span,
            maxChunks: maxChunks
        )
    }
}

/// Pure Swift 6 concurrency engine for racing audio alignment against caption
/// alignment and running incremental bridge/system audio correlation.
public enum ClipAlignmentEngine {
    public enum MatchSource: Equatable, Sendable {
        case audio
        case captions
    }

    public struct AudioRunResult: Equatable, Sendable {
        public var map: SongClipMap?
        public var playerGone: Bool
        public var transientFailure: Bool

        public init(map: SongClipMap? = nil, playerGone: Bool = false, transientFailure: Bool = false) {
            self.map = map
            self.playerGone = playerGone
            self.transientFailure = transientFailure
        }
    }

    public enum RaceOutcome: Equatable, Sendable {
        case matched(SongClipMap, source: MatchSource)
        case noMatch(playerGone: Bool, transientFailure: Bool)
    }

    /// Runs audio alignment and caption alignment concurrently; whichever
    /// produces a confident `SongClipMap` first wins immediately and cancels
    /// the other (captions are never blocked behind slow audio capture).
    public static func race(
        audio: @Sendable @escaping () async -> AudioRunResult,
        captions: @Sendable @escaping () async -> SongClipMap?
    ) async -> RaceOutcome {
        enum Branch: Sendable {
            case audio(AudioRunResult)
            case captions(SongClipMap?)
        }

        return await withTaskGroup(of: Branch.self) { group in
            group.addTask { .audio(await audio()) }
            group.addTask { .captions(await captions()) }

            var audioResult: AudioRunResult?
            var captionsDone = false

            while let branch = await group.next() {
                switch branch {
                case .audio(let result):
                    if let map = result.map {
                        group.cancelAll()
                        return .matched(map, source: .audio)
                    }
                    if result.playerGone {
                        group.cancelAll()
                        return .noMatch(playerGone: true, transientFailure: result.transientFailure)
                    }
                    audioResult = result
                    if captionsDone {
                        return .noMatch(playerGone: false, transientFailure: result.transientFailure)
                    }
                case .captions(let map):
                    if let map {
                        group.cancelAll()
                        return .matched(map, source: .captions)
                    }
                    captionsDone = true
                    if let result = audioResult {
                        return .noMatch(playerGone: result.playerGone, transientFailure: result.transientFailure)
                    }
                }
            }
            let finalAudio = audioResult ?? AudioRunResult()
            return .noMatch(playerGone: finalAudio.playerGone, transientFailure: finalAudio.transientFailure)
        }
    }

    /// Incremental bridge-audio correlation: adapts clip read cursor and budget
    /// to mid-song starts and long intros, checks alignment as soon as overlap
    /// reaches `AudioClipAligner.minimumOverlapSeconds` (4 s), preserves samples
    /// across jitter/gaps, and requires a known song position.
    public static func correlateBridgeAudio(
        songAt: TimeInterval,
        isPositionKnown: Bool,
        songDuration: TimeInterval,
        videoDuration: TimeInterval?,
        allowed: ClosedRange<TimeInterval>,
        fetchSong: @Sendable (TimeInterval, TimeInterval) async -> ClipAudioChunk,
        fetchClip: @Sendable (TimeInterval, TimeInterval) async -> ClipAudioChunk?,
        onLikely: @Sendable (SongClipMap) async -> Void,
        pollDelay: Duration = .milliseconds(400)
    ) async -> (match: AudioClipMatch?, transientFailure: Bool) {
        guard isPositionKnown, songAt.isFinite, songAt >= 0 else {
            return (nil, true)
        }
        let clipLimit = (videoDuration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }) ?? .infinity
        let songLimit = songDuration > 0 ? songDuration : .infinity
        let minOverlap = AudioClipAligner.minimumOverlapSeconds

        var songBuffer = ClipSampleBuffer()
        var clipBuffer = ClipSampleBuffer()
        var songChunks = 0
        var clipChunks = 0
        var songCursor: TimeInterval?
        var best: AudioClipMatch?
        var toldLikely = false

        func consumeSong(from: TimeInterval, seconds: TimeInterval) async -> HeldSound? {
            var requested = max(minOverlap, seconds)
            var polls = 0
            for _ in 0..<24 {
                if Task.isCancelled { return nil }
                switch await fetchSong(from, requested) {
                case .sound(let sound):
                    return sound
                case .failed:
                    return nil
                case .notYet(let heldUntil):
                    polls += 1
                    if let heldUntil, heldUntil.isFinite {
                        let available = floor((heldUntil - from - 0.1) * 10) / 10
                        if available >= minOverlap + 0.1, available < requested - 0.05 {
                            requested = available
                            continue
                        }
                        if available < minOverlap + 0.1 { return nil }
                    }
                    if polls >= 12 { return nil }
                    try? await Task.sleep(for: pollDelay)
                }
            }
            return nil
        }

        // Step 1: Acquire an initial incremental song chunk near the playing position.
        let firstSongSpan = min(ClipAlignmentPlanner.bridgeChunkSeconds(forAttempt: 0), max(minOverlap, songLimit - max(0, songAt)))
        var firstSong = await consumeSong(from: max(0, songAt), seconds: firstSongSpan)
        if firstSong == nil, songAt > 2 {
            firstSong = await consumeSong(from: max(0, songAt - 2), seconds: firstSongSpan)
        }
        if firstSong == nil, songAt > 0 {
            firstSong = await consumeSong(from: 0, seconds: ClipAlignmentPlanner.bridgeChunkSeconds(forAttempt: 0))
        }
        guard let firstSong, !Task.isCancelled else { return (nil, true) }
        songBuffer.append(firstSong.samples, from: firstSong.start, rate: firstSong.sampleRate, maxSpan: 80)
        songChunks = 1
        songCursor = firstSong.start + firstSong.seconds

        // Step 2: Plan adaptive clip read window anchored at actual `songBuffer.start`.
        let plan = ClipAlignmentPlanner.clipReadWindow(
            songStart: songBuffer.start, songDuration: songDuration, videoDuration: videoDuration, allowed: allowed
        )
        var clipCursor = plan.initialCursor
        var clipWantAt = plan.initialCursor
        var clipWantedSpan: TimeInterval?
        var clipMisses = 0
        var clipFailures = 0

        func readOneClipChunk() async -> Bool? {
            guard clipChunks < plan.maxChunks,
                  clipBuffer.mediaDuration < plan.maxCollectedSeconds,
                  clipCursor + minOverlap <= clipLimit
            else { return nil }
            let remaining = plan.maxCollectedSeconds - clipBuffer.mediaDuration
            let stepSpan = ClipAlignmentPlanner.bridgeChunkSeconds(forAttempt: clipChunks)
            let defaultSpan = min(stepSpan, clipLimit - clipCursor, remaining)
            let span = min(defaultSpan, clipWantedSpan ?? defaultSpan)
            let at = min(clipCursor, clipWantAt)
            clipWantedSpan = nil
            guard span >= minOverlap else { return nil }
            guard let answer = await fetchClip(at, span) else { return nil }
            switch answer {
            case .failed:
                clipFailures += 1
                if clipFailures >= 18 { return nil }
                try? await Task.sleep(for: pollDelay)
                return false
            case .notYet(let heldUntil):
                guard let heldUntil, heldUntil.isFinite else {
                    clipMisses += 1
                    if clipMisses >= 25 { return nil }
                    try? await Task.sleep(for: pollDelay)
                    return false
                }
                if at > heldUntil + 0.5 {
                    clipCursor = max(plan.earliestReachable, heldUntil - span)
                    clipWantAt = clipCursor
                    clipMisses = 0
                    return false
                }
                let available = floor((heldUntil - at - 0.1) * 10) / 10
                if available >= minOverlap + 0.1, available < span - 0.05 {
                    clipWantedSpan = available
                    clipWantAt = at
                    return false
                }
                clipMisses += 1
                if clipMisses >= 25 { return nil }
                try? await Task.sleep(for: pollDelay)
                return false
            case .sound(let chunk):
                clipMisses = 0
                clipFailures = 0
                clipChunks += 1
                clipBuffer.append(chunk.samples, from: chunk.start, rate: chunk.sampleRate, maxSpan: plan.maxCollectedSeconds + 15)
                clipCursor = max(clipCursor + 1, chunk.start + chunk.seconds)
                clipWantAt = clipCursor
                return true
            }
        }

        // Grab first clip chunk before entering incremental correlation loop.
        while clipBuffer.isEmpty, !Task.isCancelled {
            guard let status = await readOneClipChunk() else { return (nil, true) }
            if status { break }
        }
        guard !clipBuffer.isEmpty, !Task.isCancelled else { return (nil, true) }

        while !Task.isCancelled {
            if songBuffer.mediaDuration >= minOverlap, clipBuffer.mediaDuration >= minOverlap {
                let rate = clipBuffer.sampleRate
                let songPCM = abs(songBuffer.sampleRate - rate) < 1
                    ? songBuffer.samples
                    : ClipSampleBuffer.resample(songBuffer.samples, from: songBuffer.sampleRate, to: rate)
                let clipPCM = clipBuffer.samples
                let atSong = songBuffer.start
                let atClip = clipBuffer.start
                let match = await Task.detached(priority: .utility) {
                    AudioClipAligner.align(
                        songSamples: songPCM, songStart: atSong, clipSamples: clipPCM, clipStart: atClip,
                        sampleRate: rate, allowedOffsets: allowed, songPlaybackRate: 1.0
                    )
                }.value
                guard !Task.isCancelled else { return (nil, true) }
                if let match {
                    best = match
                    if match.isConfident { return (match, false) }
                    if match.isLikely, !toldLikely {
                        toldLikely = true
                        await onLikely(SongClipMap(audio: match, songDuration: songDuration, videoDuration: videoDuration))
                    }
                }
            }

            let songEnd = songBuffer.end
            let clipEnd = clipBuffer.end
            let wantClipUntil = min(clipLimit, max(plan.forwardEnd, songEnd + max(0, allowed.upperBound)))

            func extendSong() async -> Bool {
                guard songChunks < 6, songBuffer.mediaDuration < 44, let next = songCursor, next + minOverlap <= songLimit else {
                    return false
                }
                let span = min(ClipAlignmentPlanner.bridgeChunkSeconds(forAttempt: songChunks), songLimit - next)
                guard span >= minOverlap, let more = await consumeSong(from: next, seconds: span) else {
                    songCursor = nil
                    return false
                }
                songBuffer.append(more.samples, from: more.start, rate: more.sampleRate, maxSpan: 80)
                songChunks += 1
                songCursor = more.start + more.seconds
                return true
            }

            if clipEnd >= songEnd + minOverlap, songBuffer.mediaDuration < 16, await extendSong() {
                continue
            }
            var grew = false
            if clipEnd + 1 < wantClipUntil {
                while !Task.isCancelled {
                    guard let status = await readOneClipChunk() else { break }
                    if status { grew = true; break }
                }
            }
            if !grew { grew = await extendSong() }
            if !grew, clipBuffer.start > plan.earliestReachable + 1, clipChunks < plan.maxChunks,
               clipBuffer.mediaDuration < plan.maxCollectedSeconds {
                let backSpan = min(15.0, clipBuffer.start - plan.earliestReachable)
                if backSpan >= minOverlap {
                    let backAt = max(plan.earliestReachable, clipBuffer.start - backSpan)
                    if let answer = await fetchClip(backAt, backSpan), case .sound(let chunk) = answer,
                       chunk.start < clipBuffer.start - 0.5 {
                        clipChunks += 1
                        clipBuffer.append(chunk.samples, from: chunk.start, rate: chunk.sampleRate, maxSpan: plan.maxCollectedSeconds + 15)
                        grew = true
                    }
                }
            }
            if !grew { break }
        }
        return (best, false)
    }

    /// Incremental system-audio correlation (process tap): starts with a fast
    /// 5 s window (matching `AudioClipAligner.minimumOverlapSeconds` = 4 s),
    /// adapts clip read cursor to mid-song starts & long intros, preserves
    /// accumulated samples across jitter/gaps, passes actual `songPlaybackRate`,
    /// and requires a known song position.
    public static func correlateSystemAudio(
        track: Track,
        videoDuration: TimeInterval?,
        allowed: ClosedRange<TimeInterval>,
        snapshot: @Sendable () async -> NowPlayingSnapshot?,
        listen: @Sendable (TimeInterval) async -> SystemAudioWindow?,
        fetchClip: @Sendable (TimeInterval, TimeInterval) async -> ClipAudioChunk?,
        onLikely: @Sendable (SongClipMap) async -> Void,
        now: @Sendable () -> Date = { Date() },
        pollDelay: Duration = .milliseconds(400)
    ) async -> (match: AudioClipMatch?, playerGone: Bool, transientFailure: Bool) {
        let clipLimit = (videoDuration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }) ?? .infinity
        let minOverlap = AudioClipAligner.minimumOverlapSeconds
        let started = now()

        var songBuffer = ClipSampleBuffer()
        var clipBuffer = ClipSampleBuffer()
        var clipCursor: TimeInterval?
        var windows = 0
        var misses = 0
        var chunks = 0
        var best: AudioClipMatch?
        var toldLikely = false

        while windows < ClipAlignmentPlanner.systemWindowSchedule.count,
              songBuffer.mediaDuration < ClipAlignmentPlanner.maximumSongSeconds,
              now().timeIntervalSince(started) < ClipAlignmentPlanner.maximumSystemAudioSeconds {
            if Task.isCancelled { return (nil, false, true) }
            guard let before = await snapshot() else { return (nil, true, false) }
            guard before.isPlaying, before.isPositionKnown else {
                misses += 1
                if misses >= 3 { break }
                try? await Task.sleep(for: pollDelay)
                continue
            }

            let windowDuration = ClipAlignmentPlanner.systemWindowSeconds(forAttempt: windows)
            guard let heard = await listen(windowDuration) else {
                misses += 1
                if misses >= 3 { break }
                continue
            }
            misses = 0

            guard let after = await snapshot(), after.isPlaying,
                  after.track.id == before.track.id
                      || (before.track.id.hasPrefix("meta:") && TrackMatching.coreTitle(after.track.title) == TrackMatching.coreTitle(before.track.title))
            else {
                return (nil, true, false)
            }
            guard after.isPositionKnown else { continue }
            guard abs(after.playbackRate - before.playbackRate) < 0.02, after.playbackRate > 0 else { continue }

            let atStart = before.elapsed(at: heard.beganAt)
            let fromAfter = after.elapsed(at: heard.beganAt)
            // Reject windows containing a user seek or pause, but allow realistic clock jitter.
            guard abs(fromAfter - atStart) < 0.6, heard.seconds * after.playbackRate >= minOverlap - 0.1 else {
                continue
            }
            let beganAt = max(0, (atStart + fromAfter) / 2)
            songBuffer.append(
                heard.samples, from: beganAt, rate: heard.sampleRate,
                playbackRate: after.playbackRate, maxSpan: ClipAlignmentPlanner.maximumSongSeconds + 20
            )
            windows += 1

            let plan = ClipAlignmentPlanner.clipReadWindow(
                songStart: songBuffer.start, songDuration: track.duration, videoDuration: videoDuration, allowed: allowed
            )
            var cursor = clipCursor ?? plan.initialCursor
            let targetEnd = min(clipLimit, max(plan.forwardEnd, songBuffer.end + min(max(0, allowed.upperBound), 120)))
            var shortChunks = 0
            var wantedSpan: TimeInterval?

            chunkLoop: while chunks < plan.maxChunks, cursor + 1 < targetEnd,
                             clipBuffer.isEmpty || clipBuffer.end < targetEnd {
                if Task.isCancelled { return (nil, false, true) }
                let stepSpan = ClipAlignmentPlanner.bridgeChunkSeconds(forAttempt: chunks)
                let defaultSpan = min(stepSpan, clipLimit - cursor)
                let span = min(defaultSpan, wantedSpan ?? defaultSpan)
                wantedSpan = nil
                guard span >= minOverlap else { break chunkLoop }
                guard let answer = await fetchClip(cursor, span) else {
                    return (nil, true, false)
                }
                switch answer {
                case .sound(let chunk):
                    shortChunks = 0
                    chunks += 1
                    clipBuffer.append(chunk.samples, from: chunk.start, rate: chunk.sampleRate, maxSpan: plan.maxCollectedSeconds + 15)
                    cursor = max(cursor + 1, chunk.start + chunk.seconds)
                case .notYet(let heldUntil):
                    if let heldUntil, heldUntil.isFinite {
                        let available = floor((heldUntil - cursor - 0.1) * 10) / 10
                        if available >= minOverlap + 0.1, available < span - 0.05 {
                            wantedSpan = available
                            continue chunkLoop
                        }
                        if !clipBuffer.isEmpty, cursor >= heldUntil - (minOverlap + 0.2) {
                            break chunkLoop
                        }
                    }
                    shortChunks += 1
                    if shortChunks >= 4 { break chunkLoop }
                    try? await Task.sleep(for: pollDelay)
                case .failed:
                    shortChunks += 1
                    if shortChunks >= 3 { break chunkLoop }
                    try? await Task.sleep(for: pollDelay)
                }
            }
            clipCursor = cursor

            guard songBuffer.mediaDuration >= minOverlap, clipBuffer.mediaDuration >= minOverlap else { continue }
            let rate = clipBuffer.sampleRate
            let songPCM = abs(songBuffer.sampleRate - rate) < 1
                ? songBuffer.samples
                : ClipSampleBuffer.resample(songBuffer.samples, from: songBuffer.sampleRate, to: rate)
            let clipPCM = clipBuffer.samples
            let atSong = songBuffer.start
            let atClip = clipBuffer.start
            let playbackRate = songBuffer.playbackRate

            let match = await Task.detached(priority: .utility) {
                AudioClipAligner.align(
                    songSamples: songPCM, songStart: atSong, clipSamples: clipPCM, clipStart: atClip,
                    sampleRate: rate, allowedOffsets: allowed, songPlaybackRate: playbackRate
                )
            }.value
            if Task.isCancelled { return (nil, false, true) }
            if let match {
                best = match
                if match.isConfident { return (match, false, false) }
                if match.isLikely, !toldLikely {
                    toldLikely = true
                    await onLikely(SongClipMap(audio: match, songDuration: track.duration, videoDuration: videoDuration))
                }
            }
        }
        return (best, false, true)
    }
}
