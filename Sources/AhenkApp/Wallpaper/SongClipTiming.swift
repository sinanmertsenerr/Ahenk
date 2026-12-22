import AhenkKit
import Foundation

/// Finds where a song falls in its clip (`SongClipMap`; see `SongClip` for
/// the order of the ways), for the live wallpaper:
/// 1. What is kept, then YouTube Music's own pairing through the browser
///    extension (exact, about a second).
/// 2. The clip's own captions, read against the words of the song's timed
///    lyrics (no sound, no permission): an uploaded caption track is timed
///    for this very video, so it holds where the song falls in it, and where
///    the singing stops.
/// 3. The two sounds themselves: the song tab hands over the PCM its player
///    holds, the clip's player hands over its own, and a multi-band
///    cross-correlation says exactly where they line up. No lyrics, no
///    captions, no Whisper, no system-audio permission.
/// 4. The playing app heard through a process tap, for players that are not
///    a browser tab (Spotify, Apple Music, a file), when access was granted.
/// 5. The clip's words heard through Whisper and looked up in the song's
///    timed lyrics, when the Mac has Whisper and the song has lyrics.
@MainActor
final class SongClipTiming {
    private let settings: AppSettings
    private let lyrics: LyricsController
    private let bridge: BridgePlaybackRouter?
    private let maps: SongClipMaps
    private let holdsSongSound: (@MainActor (NowPlayingSnapshot) -> Bool)?
    private let songSound: (@Sendable (NowPlayingSnapshot, TimeInterval, TimeInterval) async -> ClipSoundAnswer)?
    /// Hears the playing app itself for a window (`seconds` long), with the
    /// times the window began and ended.
    private let listenToSystemAudio: (@MainActor @Sendable (TimeInterval) async -> ClippedSound?)?
    /// Whether macOS lets Ahenk hear other apps' sound.
    private let systemAudioPermission: (@MainActor @Sendable () -> Bool)?
    /// The words a clip's own captions heard in it, with the clip's times.
    private let clipCaptionWords: (@MainActor @Sendable (String) async -> [RecognizedWord]?)?
    /// The words an uploaded caption track of the playing song's video
    /// holds, timed for the song exactly as it plays.
    private let songCaptionWords: (@MainActor @Sendable () -> [RecognizedWord])?

    /// A stretch of the playing app's own sound.
    struct ClippedSound: Sendable {
        var samples: [Float]
        var sampleRate: Double
        var beganAt: Date
        var endedAt: Date
        var seconds: TimeInterval { Double(samples.count) / max(1, sampleRate) }
    }
    private let log = AhenkLogger(category: "wallpaper")

    /// How long the song's timed lyrics are waited for before Whisper reads the clip.
    static let lyricsPatience: TimeInterval = 25
    /// How long caption alignment waits for timed lyrics that are still loading.
    static let captionLyricsPatience: TimeInterval = 6
    /// Audio-to-audio chunk size and limits.
    static let audioChunkSeconds: TimeInterval = 12
    static let maximumSongChunks = 3
    static let maximumAudioChunks = 6
    static let maximumCollectedClipSeconds: TimeInterval = 72
    /// System audio: how long a window is, how many at most, and how long
    /// the whole attempt may take. Twelve seconds is enough for spectral-flux
    /// correlation to lock on the first window while still growing up to 50 s.
    static let systemWindowSeconds: TimeInterval = 12
    static let maximumAudioWindows = 5
    static let maximumSongSeconds: TimeInterval = 50
    static let systemAudioSeconds: TimeInterval = 75
    /// How far ahead of the song's place the clip is read for a match (covers
    /// long cinematic intros like 45–90 s on the very first audio window).
    static let maximumSystemReadAhead: TimeInterval = 96
    static let maximumSystemChunks = 10

    init(
        settings: AppSettings, lyrics: LyricsController, bridge: BridgePlaybackRouter?, cache: CatalogCache,
        holdsSongSound: (@MainActor (NowPlayingSnapshot) -> Bool)? = nil,
        songSound: (@Sendable (NowPlayingSnapshot, TimeInterval, TimeInterval) async -> ClipSoundAnswer)? = nil,
        listenToSystemAudio: (@MainActor @Sendable (TimeInterval) async -> ClippedSound?)? = nil,
        systemAudioPermission: (@MainActor @Sendable () -> Bool)? = nil,
        clipCaptionWords: (@MainActor @Sendable (String) async -> [RecognizedWord]?)? = nil,
        songCaptionWords: (@MainActor @Sendable () -> [RecognizedWord])? = nil
    ) {
        self.clipCaptionWords = clipCaptionWords
        self.songCaptionWords = songCaptionWords
        self.listenToSystemAudio = listenToSystemAudio
        self.systemAudioPermission = systemAudioPermission
        self.settings = settings
        self.lyrics = lyrics
        self.bridge = bridge
        self.holdsSongSound = holdsSongSound
        self.songSound = songSound
        maps = SongClipMaps(cache: cache)
    }

    /// What is kept about the song and the clip.
    func known(track: Track, videoID: String) -> SongClipMaps.Known? {
        maps.known(videoID: videoID, track: track)
    }

    private var whisper: WhisperRunner? {
        let tools = WhisperLocator.system.locate(
            executableOverride: settings.lyrics.whisperExecutablePath, modelOverride: settings.lyrics.whisperModelPath
        )
        guard let executable = tools.executable, let model = tools.model else { return nil }
        return WhisperRunner(executable: executable, model: model)
    }

    /// The clip's place can be found here: by the two sounds, or by Whisper.
    var canHear: Bool {
        songSound != nil || listenToSystemAudio != nil || whisper != nil || clipCaptionWords != nil
    }

    /// YouTube Music's own pairing of the clip with its song, asked of a
    /// signed-in tab: about a second. `nil`: no such tab, no pairing, or a
    /// pairing with another recording than the one that plays.
    func ask(track: Track, videoID: String) async -> SongClipMap? {
        guard let bridge else { return nil }
        let started = Date()
        guard let clip = await bridge.clip(ofVideo: videoID), !Task.isCancelled else { return nil }
        if let recording = SongClip.recordingID(track), clip.songID != recording { return nil }
        guard let map = SongClipMap(clip, songDuration: track.duration) else {
            log.info("YouTube Music pairs the clip with a song of another length (\(Int(clip.songSeconds ?? 0)) s against \(Int(track.duration)) s): not used")
            return nil
        }
        maps.remember(.map(map), videoID: videoID, track: track)
        let where_ = map.offset.map { "the song falls \(String(format: "%+.2f", $0)) s into it" } ?? "\(map.segments.count) stretches of the song in it"
        log.notice("YouTube Music's own pairing of the clip and the song, in \(Int(Date().timeIntervalSince(started) * 1000)) ms: \(where_); kept for next time")
        return map
    }

    /// The two sounds and the clip's words. `nil` with `mayRetry` when the
    /// player went away or the song has no lyrics yet.
    /// `onLikely` gets a map that is likely before it is sure, for the clip
    /// to move at once.
    func hear(
        track: Track, videoID: String, videoDuration: TimeInterval?,
        snapshot: @escaping @MainActor () -> NowPlayingSnapshot?,
        player: @escaping @MainActor () -> YouTubeMediaView?,
        onLikely: @escaping @MainActor (SongClipMap) -> Void
    ) async -> (map: SongClipMap?, mayRetry: Bool) {
        let range = SongClip.possibleOffsets(songDuration: track.duration, videoDuration: videoDuration)

        // Captions can take several seconds or never arrive. Start both
        // reads together and let confident PCM finish without waiting for
        // a pending WebKit/bridge caption request.
        let captions = Task { @MainActor in
            await self.alignByWords(
                track: track, videoID: videoID, videoDuration: videoDuration, allowed: range ?? (-4...60),
                player: player
            )
        }
        defer { captions.cancel() }
        var audio = AudioAttempt()
        if songSound != nil {
            audio = await alignByAudio(
                track: track, videoID: videoID, videoDuration: videoDuration,
                allowed: range ?? (-4...60), snapshot: snapshot, player: player, onLikely: onLikely
            )
            guard !Task.isCancelled else { return (nil, true) }
            if let map = audio.map { return (map, false) }
        }
        if audio.playerGone { return (nil, true) }
        // Players without a browser-extension sound stream (Safari Web Apps,
        // Spotify, Apple Music, local files) should start system-audio capture
        // immediately rather than stalling 6–16 s on caption/lyrics timeouts;
        // captions run in parallel as a fallback when system audio cannot lock.
        if listenToSystemAudio != nil {
            let heard = await alignBySystemAudio(
                track: track, videoID: videoID, videoDuration: videoDuration,
                allowed: range ?? (-4...60), snapshot: snapshot, player: player, onLikely: onLikely
            )
            if let map = heard.map { return (map, false) }
            audio.transientFailure = audio.transientFailure || heard.transientFailure
            audio.playerGone = heard.playerGone
            guard !Task.isCancelled else { return (nil, true) }
            if audio.playerGone { return (nil, true) }
        }
        let captionMap = await withTaskCancellationHandler {
            await captions.value
        } onCancel: {
            captions.cancel()
        }
        guard !Task.isCancelled else { return (nil, true) }
        // Lyrics can be over a second off. Never move the visible player
        // on a caption guess while the audio comparison is still running,
        // or let that guess prevent a better measurement on a later play.
        if let captionMap { return (captionMap, false) }

        // Tier 3: Whisper against timed lyrics, when it can help.
        guard let runner = whisper else { return (nil, audio.transientFailure) }
        let lines = await waitForSyncedLyrics(track: track, patience: Self.lyricsPatience)
        guard !Task.isCancelled else { return (nil, true) }
        guard !lines.isEmpty else {
            log.info("The song has no timed lyrics to hear its clip by")
            return (nil, audio.transientFailure)
        }
        log.info("Hearing where the song falls in its clip (\(Int(SongClipOffsetFinder.windowSeconds)) s of its sound at a time)")
        let started = Date()
        var told = false
        let outcome = await SongClipOffsetFinder.hear(player, length: videoDuration, lines: lines, runner: runner, log: log, within: range) { [log] shift in
            if !told {
                told = true
                log.info("Likely \(String(format: "%+.1f", shift.seconds)) s into the clip after \(String(format: "%.1f", Date().timeIntervalSince(started))) s: the clip is moved there while more is heard")
            }
            onLikely(SongClipMap(offset: SongClip.offset(from: shift)))
        }
        guard !Task.isCancelled else { return (nil, true) }
        switch outcome {
        case .heard(let shift):
            let offset = SongClip.offset(from: shift)
            let map = offsetMap(offset, songDuration: track.duration, videoDuration: videoDuration)
            log.notice("The song falls \(String(format: "%+.1f", map.offset ?? 0)) s into its clip (\(shift.lines) lines and \(shift.words) words agree)")
            return (map, false)
        case .cannotTell(let reason):
            // Read and not told: not tried again for a few days.
            let said = reason.contains("did not say")
            if said && !audio.transientFailure { maps.remember(.unknown, videoID: videoID, track: track) }
            if !Task.isCancelled { log.info("Where the song falls in its clip could not be heard (\(reason))") }
            return (nil, !said)
        }
    }

    // MARK: Audio-to-audio

    private struct AudioAttempt {
        var map: SongClipMap?
        var playerGone = false
        var transientFailure = false
    }

    /// Where the song falls in its clip from the words the clip's own
    /// captions hear in it, lined up with the words of the song's timed
    /// lyrics (`SongClipCaptionMatch`): no sound is read, and the captions
    /// are timed for this very video.
    private func alignByWords(
        track: Track, videoID: String, videoDuration: TimeInterval?, allowed: ClosedRange<TimeInterval>,
        player: @escaping @MainActor () -> YouTubeMediaView?
    ) async -> SongClipMap? {
        var clipWords: [RecognizedWord] = []
        // First ask the browser extension when a YouTube tab can answer right
        // away; otherwise read the captions straight from the clip's own
        // embedded player (works for Spotify, Apple Music and local files too).
        if let clipCaptionWords {
            clipWords = await clipCaptionWords(videoID) ?? []
        }
        guard !Task.isCancelled else { return nil }
        if clipWords.count < Self.fewestWords {
            if let media = await waitForReadyPlayer(player, timeout: min(8, YouTubeMediaView.startTimeout)) {
                clipWords = await media.captions() ?? []
            }
        }
        guard !Task.isCancelled, clipWords.count >= Self.fewestWords else { return nil }

        let lines = await waitForSyncedLyrics(track: track, patience: Self.captionLyricsPatience)
        guard !Task.isCancelled, !lines.isEmpty else { return nil }

        let songWords = songCaptionWords?() ?? []
        // The playing recording goes on a while after its last word (a solo,
        // a fade): its sung part ends where its captions' words do.
        let songOutro = Self.outro(of: songWords, songDuration: track.duration)

        let lengths = SongClip.possibleLengths(songDuration: track.duration, videoDuration: videoDuration)
        let match = await Task.detached(priority: .utility) {
            SongClipCaptionMatch.match(
                clipWords: clipWords, songWords: songWords, lines: lines,
                clipDuration: videoDuration, songDuration: track.duration, songOutro: songOutro,
                allowed: allowed, lengths: lengths
            )
        }.value
        guard !Task.isCancelled, let match, match.isConfident else { return nil }
        let offset = abs(match.offset) < SongClip.smallestOffset ? 0 : match.offset
        let lastLyricEnd = lines.filter { LyricsTimeline.isSung($0.text) }
            .map { $0.end ?? ($0.start + SongClipCaptionMatch.lineTail) }
            .max()
        let map: SongClipMap
        if let lastLyricEnd, match.sungEnd - offset < lastLyricEnd - 8 {
            // The clip stopped singing well before the song's last lyric line:
            // hold the clip where its sung overlap ends.
            let songStart = max(0, -offset)
            let videoStart = max(0, offset)
            let videoLeft = videoDuration.map { max(0, $0 - videoStart) } ?? match.length
            let shared = min(match.length, max(0, track.duration - songStart), videoLeft)
            guard shared > 20 else { return nil }
            map = SongClipMap(offset: offset, sharedSeconds: shared)
        } else {
            // The clip sang through the song's lyrics: let any instrumental
            // outro play out to the end of the shared recording, then hold.
            map = offsetMap(offset, songDuration: track.duration, videoDuration: videoDuration)
        }
        return map
    }

    private func waitForReadyPlayer(
        _ player: @escaping @MainActor () -> YouTubeMediaView?, timeout: TimeInterval
    ) async -> YouTubeMediaView? {
        let readyDeadline = Date().addingTimeInterval(timeout)
        var absent = 0
        while Date() < readyDeadline, !Task.isCancelled {
            guard let media = player() else {
                absent += 1
                if absent >= SongClipOffsetFinder.maximumAbsences { return nil }
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }
            absent = 0
            if media.isReady { return media }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return player().flatMap { $0.isReady ? $0 : nil }
    }

    private func waitForSyncedLyrics(track: Track, patience: TimeInterval) async -> [LyricLine] {
        let waitUntil = Date().addingTimeInterval(patience)
        while Date() < waitUntil, !Task.isCancelled {
            if let synced = lyrics.lyrics, let query = lyrics.query,
               TrackMatching.coreTitle(query.title) == TrackMatching.coreTitle(track.title),
               synced.lines.count >= LyricShiftEstimator.minimumLines {
                let shift = lyrics.songOffset
                return shift == 0 ? synced.lines : synced.lines.map {
                    LyricLine(start: max(0, $0.start - shift), end: $0.end.map { max(0, $0 - shift) }, text: $0.text, words: $0.words)
                }
            }
            // Stop waiting immediately if the lyrics lookup already settled
            // without timed lyrics (or lyrics are disabled).
            if !settings.lyrics.enabled { return [] }
            if let query = lyrics.query, TrackMatching.coreTitle(query.title) == TrackMatching.coreTitle(track.title),
               lyrics.phase == .plain || lyrics.phase == .instrumental || lyrics.phase == .notFound || lyrics.phase == .failed {
                return []
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return []
    }

    private func alignByAudio(
        track: Track, videoID: String, videoDuration: TimeInterval?, allowed: ClosedRange<TimeInterval>,
        snapshot: @escaping @MainActor () -> NowPlayingSnapshot?,
        player: @escaping @MainActor () -> YouTubeMediaView?,
        onLikely: @escaping @MainActor (SongClipMap) -> Void
    ) async -> AudioAttempt {
        guard let fetch = songSound else { return AudioAttempt() }

        guard let _ = await waitForReadyPlayer(player, timeout: YouTubeMediaView.startTimeout) else {
            return AudioAttempt(playerGone: player() == nil, transientFailure: true)
        }
        guard !Task.isCancelled else { return AudioAttempt() }
        guard let current = snapshot(), holdsSongSound?(current) == true else {
            return AudioAttempt(transientFailure: true)
        }
        let started = Date()
        let songAt = current.elapsed(at: Date())
        let (match, failed) = await Self.correlate(
            fetch: fetch, snapshot: current, songAt: songAt, songDuration: track.duration,
            videoDuration: videoDuration, allowed: allowed, player: player, onLikely: onLikely
        )
        if !Task.isCancelled, let match, match.isConfident {
            return AudioAttempt(map: recordAudioMatch(
                match, via: "the song tab's sound", started: started, videoID: videoID, track: track, videoDuration: videoDuration
            ))
        }
        return AudioAttempt(playerGone: player() == nil, transientFailure: failed || match != nil)
    }

    /// Listens to the playing app itself through a Core Audio process tap
    /// (the same hearing the lyrics sync uses), for players that are not a
    /// browser tab: Spotify, Apple Music, a file. Needs system audio access;
    /// what is heard stays in memory until it has been compared, and the
    /// windows line up with what was played because the song's position is
    /// read before and after each one.
    private func alignBySystemAudio(
        track: Track, videoID: String, videoDuration: TimeInterval?, allowed: ClosedRange<TimeInterval>,
        snapshot: @escaping @MainActor () -> NowPlayingSnapshot?,
        player: @escaping @MainActor () -> YouTubeMediaView?,
        onLikely: @escaping @MainActor (SongClipMap) -> Void
    ) async -> AudioAttempt {
        guard let listen = listenToSystemAudio, systemAudioPermission?() == true else {
            return AudioAttempt(transientFailure: true)
        }
        guard let media = await waitForReadyPlayer(player, timeout: YouTubeMediaView.startTimeout) else {
            return AudioAttempt(playerGone: player() == nil, transientFailure: true)
        }
        guard !Task.isCancelled else { return AudioAttempt() }

        let started = Date()
        var clipSamples: [Float] = []
        var clipStart: TimeInterval = 0
        var clipRate: Double = 0
        var songSamples: [Float] = []
        var songStart: TimeInterval = 0
        var songRate: Double = 0
        var cursor = 0.0
        var windows = 0
        var misses = 0
        var chunks = 0

        while windows < Self.maximumAudioWindows, Double(songSamples.count) / max(1, songRate) < Self.maximumSongSeconds,
              Date().timeIntervalSince(started) < Self.systemAudioSeconds {
            if Task.isCancelled { return AudioAttempt() }
            guard let before = snapshot() else { return AudioAttempt(playerGone: true) }
            guard let heard = await listen(Self.systemWindowSeconds) else {
                misses += 1
                if misses >= 3 { break }
                continue
            }
            misses = 0
            guard let after = snapshot(), after.isPlaying,
                  after.track.id == before.track.id
                      || (before.track.id.hasPrefix("meta:") && TrackMatching.coreTitle(after.track.title) == TrackMatching.coreTitle(before.track.title))
            else {
                return AudioAttempt(playerGone: true)
            }
            // Compare where the song stood at the capture's real start time as
            // predicted before vs after: a seek or pause inside the window shows
            // as a slip between the two.
            let atStart = before.elapsed(at: heard.beganAt)
            let fromAfter = after.elapsed(at: heard.beganAt)
            guard abs(fromAfter - atStart) < 0.4, heard.seconds >= 6 else { continue }
            let beganAt = max(0, (atStart + fromAfter) / 2)
            Self.append(heard.samples, from: beganAt, rate: heard.sampleRate, to: &songSamples, start: &songStart, rate: &songRate)
            windows += 1

            // The clip's sound for the span the window could fall in, read a
            // piece at a time while the match is unsure. Start from `needStart`
            // on mid-song playback so chunks are not wasted on unreachable
            // earlier portions of the clip, and cover long intros up to 120 s.
            let needStart = max(0, beganAt + allowed.lowerBound)
            if clipSamples.isEmpty, needStart > cursor { cursor = needStart }
            let readAhead = min(120.0, max(Self.maximumSystemReadAhead, allowed.upperBound + heard.seconds + 8))
            let targetEnd = min(videoDuration ?? .infinity, beganAt + heard.seconds + allowed.upperBound, needStart + readAhead)
            var shortChunks = 0
            var wantedSpan: TimeInterval?
            chunkLoop: while chunks < Self.maximumSystemChunks, cursor + 1 < targetEnd,
                             clipSamples.isEmpty || clipStart + Double(clipSamples.count) / max(1, clipRate) < targetEnd {
                if Task.isCancelled { return AudioAttempt() }
                let defaultSpan = min(Self.audioChunkSeconds, (videoDuration ?? .infinity) - cursor)
                let span = min(defaultSpan, wantedSpan ?? defaultSpan)
                wantedSpan = nil
                guard span >= 4 else { break chunkLoop }
                switch await media.sound(from: cursor, seconds: span) {
                case .sound(let chunk):
                    shortChunks = 0
                    chunks += 1
                    Self.append(chunk.samples, from: chunk.start, rate: chunk.sampleRate, to: &clipSamples, start: &clipStart, rate: &clipRate)
                    cursor = max(cursor + 1, chunk.start + chunk.seconds)
                case .notYet(let heldUntil):
                    if let heldUntil, heldUntil.isFinite {
                        let available = floor((heldUntil - cursor - 0.1) * 10) / 10
                        if available >= 4.2, available < span - 0.05 {
                            wantedSpan = available
                            continue chunkLoop
                        }
                        // If we already hold clip audio up to the player's
                        // buffer frontier, run alignment now instead of
                        // waiting for distant seconds that may not be needed.
                        if !clipSamples.isEmpty, cursor >= heldUntil - 4.2 {
                            break chunkLoop
                        }
                    }
                    shortChunks += 1
                    if shortChunks >= 4 { break chunkLoop }
                    try? await Task.sleep(for: .milliseconds(400))
                case .failed:
                    shortChunks += 1
                    if shortChunks >= 3 { break chunkLoop }
                    try? await Task.sleep(for: .milliseconds(400))
                }
            }

            guard !clipSamples.isEmpty, !songSamples.isEmpty else { continue }
            if songRate != clipRate {
                songSamples = Self.resample(songSamples, from: songRate, to: clipRate)
                songRate = clipRate
            }
            let songPCM = songSamples
            let clipPCM = clipSamples
            let atSong = songStart
            let atClip = clipStart
            let rate = clipRate
            let match = await Task.detached(priority: .utility) {
                AudioClipAligner.align(
                    songSamples: songPCM, songStart: atSong, clipSamples: clipPCM, clipStart: atClip,
                    sampleRate: rate, allowedOffsets: allowed
                )
            }.value
            if !Task.isCancelled, let match, match.isConfident {
                return AudioAttempt(map: recordAudioMatch(
                    match, via: "system audio", started: started, videoID: videoID, track: track, videoDuration: videoDuration
                ))
            }
            if let match, match.isLikely {
                onLikely(offsetMap(match.offset, songDuration: track.duration, videoDuration: videoDuration))
            }
        }
        if Task.isCancelled { return AudioAttempt() }
        // No sound despite access (a muted pause, a lock): still a moment
        // to try again, not a sign that nothing can be done.
        return AudioAttempt(playerGone: player() == nil, transientFailure: true)
    }

    /// Asks for `seconds` of the song at `from`, waiting for the tab to hold
    /// that much. A player that holds a different window than asked for
    /// still answers with what it holds, which is used as it is.
    private static func consume(
        _ fetch: @Sendable (NowPlayingSnapshot, TimeInterval, TimeInterval) async -> ClipSoundAnswer,
        snapshot: NowPlayingSnapshot, from: TimeInterval, seconds: TimeInterval
    ) async -> HeldSound? {
        var requested = seconds
        var polls = 0
        for _ in 0..<24 {
            if Task.isCancelled { return nil }
            switch await fetch(snapshot, from, requested) {
            case .sound(let sound):
                return sound
            case .failed:
                return nil
            case .notYet(let heldUntil):
                polls += 1
                if let heldUntil, heldUntil.isFinite {
                    let available = floor((heldUntil - from - 0.1) * 10) / 10
                    if available >= 4.2, available < requested - 0.05 {
                        requested = available
                        continue
                    }
                    if available < 4.2 { return nil }
                }
                if polls >= 12 { return nil }
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
        return nil
    }

    /// Collects chunks of one stream that follow each other, in `samples`
    /// starting at `start` (`rate` per second).
    private static func append(
        _ chunk: [Float], from at: TimeInterval, rate: Double,
        to samples: inout [Float], start: inout TimeInterval, rate startRate: inout Double
    ) {
        guard !chunk.isEmpty, rate > 0 else { return }
        guard !samples.isEmpty, abs(startRate - rate) < 1,
              abs(at - (start + Double(samples.count) / rate)) < 0.05
        else {
            samples = chunk
            start = at
            startRate = rate
            return
        }
        samples.append(contentsOf: chunk)
    }

    /// Pulls clip audio chunks from the embedded player and song audio chunks
    /// from the song tab, growing the song window up to 36 s and the clip
    /// window up to 72 s until multi-band flux cross-correlation locks.
    static func correlate(
        fetch: @Sendable (NowPlayingSnapshot, TimeInterval, TimeInterval) async -> ClipSoundAnswer,
        snapshot: NowPlayingSnapshot, songAt: TimeInterval, songDuration: TimeInterval,
        videoDuration: TimeInterval?, allowed: ClosedRange<TimeInterval>,
        player: @escaping @MainActor () -> YouTubeMediaView?,
        onLikely: @escaping @MainActor (SongClipMap) -> Void
    ) async -> (match: AudioClipMatch?, transientFailure: Bool) {
        let clipLimit = videoDuration ?? .infinity
        let songLimit = songDuration > 0 ? songDuration : .infinity
        var clipSamples: [Float] = []
        var clipStart: TimeInterval = 0
        var clipRate: Double = 0
        var clipChunks = 0
        var clipCursor = 0.0
        var clipWantAt = 0.0
        var clipWantedSpan: TimeInterval?

        var songSamples: [Float] = []
        var songStart: TimeInterval = 0
        var songRate: Double = 0
        var songChunks = 0
        var songCursor: TimeInterval?

        var misses = 0
        var failures = 0
        var best: AudioClipMatch?
        var toldLikely = false

        func readOneClipChunk() async -> Bool? {
            guard clipChunks < Self.maximumAudioChunks,
                  Double(clipSamples.count) / max(1, clipRate) < Self.maximumCollectedClipSeconds,
                  clipCursor + 4 < clipLimit
            else { return nil }
            guard let media = player(), media.isReady else { return nil }
            let remaining = Self.maximumCollectedClipSeconds - Double(clipSamples.count) / max(1, clipRate)
            let defaultSpan = min(15, clipLimit - clipCursor, remaining)
            let span = min(defaultSpan, clipWantedSpan ?? defaultSpan)
            let at = min(clipCursor, clipWantAt)
            clipWantedSpan = nil
            guard span >= 4 else { return nil }
            switch await media.sound(from: at, seconds: span) {
            case .failed:
                failures += 1
                if failures >= 18 { return nil }
                try? await Task.sleep(for: .milliseconds(400))
                return false
            case .notYet(let heldUntil):
                guard let heldUntil, heldUntil.isFinite else {
                    misses += 1
                    if misses >= 25 { return nil }
                    try? await Task.sleep(for: .milliseconds(400))
                    return false
                }
                if at > heldUntil + 0.5 {
                    clipCursor = max(0, heldUntil - span)
                    clipWantAt = clipCursor
                    misses = 0
                    return false
                }
                let available = floor((heldUntil - at - 0.1) * 10) / 10
                if available >= 4.2, available < span - 0.05 {
                    clipWantedSpan = available
                    clipWantAt = at
                    return false
                }
                misses += 1
                if misses >= 25 { return nil }
                try? await Task.sleep(for: .milliseconds(400))
                return false
            case .sound(let chunk):
                misses = 0
                failures = 0
                clipChunks += 1
                Self.append(chunk.samples, from: chunk.start, rate: chunk.sampleRate, to: &clipSamples, start: &clipStart, rate: &clipRate)
                clipCursor = max(clipCursor + 1, chunk.start + chunk.seconds)
                clipWantAt = clipCursor
                return true
            }
        }

        // First grab one clip chunk so we know where the clip's buffer really
        // begins (e.g. if SongClip.guess started the embed partway in).
        while clipSamples.isEmpty, !Task.isCancelled {
            guard let status = await readOneClipChunk() else { return (nil, true) }
            if status { break }
        }
        guard !clipSamples.isEmpty, !Task.isCancelled else { return (nil, true) }

        // A long outro must not put the requested song window entirely
        // before the clip. Keep at least half the first chunk in common
        // for zero offset, then extend the clip to search for longer intros.
        let midpoint = min(Self.audioChunkSeconds / 2, (allowed.lowerBound + allowed.upperBound) / 2)
        let idealSongStart = min(max(0, clipStart - midpoint), max(0, songLimit - Self.audioChunkSeconds))
        var firstSong = await Self.consume(fetch, snapshot: snapshot, from: idealSongStart, seconds: Self.audioChunkSeconds)
        if firstSong == nil, abs(idealSongStart - max(0, songAt - 2)) > 2 {
            firstSong = await Self.consume(fetch, snapshot: snapshot, from: max(0, songAt - 2), seconds: Self.audioChunkSeconds)
        }
        if firstSong == nil {
            firstSong = await Self.consume(fetch, snapshot: snapshot, from: songAt + 1, seconds: Self.audioChunkSeconds)
        }
        guard let firstSong else { return (nil, true) }
        Self.append(firstSong.samples, from: firstSong.start, rate: firstSong.sampleRate, to: &songSamples, start: &songStart, rate: &songRate)
        songChunks = 1
        songCursor = firstSong.start + firstSong.seconds

        while !Task.isCancelled {
            // Align what we have so far.
            let songPCM = songRate == clipRate ? songSamples : Self.resample(songSamples, from: songRate, to: clipRate)
            let clipPCM = clipSamples
            let atSong = songStart
            let atClip = clipStart
            let rate = clipRate
            let match = await Task.detached(priority: .utility) {
                AudioClipAligner.align(
                    songSamples: songPCM, songStart: atSong, clipSamples: clipPCM, clipStart: atClip,
                    sampleRate: rate, allowedOffsets: allowed
                )
            }.value
            guard !Task.isCancelled else { return (nil, true) }
            if let match {
                best = match
                if match.isConfident { return (match, false) }
                if match.isLikely, !toldLikely {
                    toldLikely = true
                    onLikely(SongClipMap(audio: match, songDuration: songDuration, videoDuration: videoDuration))
                }
            }

            let songEnd = songStart + Double(songSamples.count) / max(1, songRate)
            let clipEnd = clipStart + Double(clipSamples.count) / max(1, clipRate)
            let wantClipUntil = min(clipLimit, songEnd + allowed.upperBound)

            // A longer clip can just have credits. When we already
            // have enough clip to compare more song, use those buffered
            // samples before waiting for distant parts of the clip.
            func extendSong() async -> Bool {
                guard songChunks < Self.maximumSongChunks, let next = songCursor, next + 4 < songLimit else { return false }
                let span = min(Self.audioChunkSeconds, songLimit - next)
                guard let more = await Self.consume(fetch, snapshot: snapshot, from: next, seconds: span) else {
                    songCursor = nil
                    return false
                }
                Self.append(more.samples, from: more.start, rate: more.sampleRate, to: &songSamples, start: &songStart, rate: &songRate)
                songChunks += 1
                songCursor = more.start + more.seconds
                return true
            }
            if clipEnd >= songEnd + Self.audioChunkSeconds, await extendSong() { continue }
            var grew = false
            if clipEnd + 1 < wantClipUntil {
                while !Task.isCancelled {
                    guard let status = await readOneClipChunk() else { break }
                    if status { grew = true; break }
                }
            }
            if !grew { grew = await extendSong() }
            if !grew { break }
        }
        return (best, false)
    }

    private func recordAudioMatch(
        _ match: AudioClipMatch, via source: String, started: Date, videoID: String, track: Track,
        videoDuration: TimeInterval?
    ) -> SongClipMap {
        let offset = match.offset
        let map = SongClipMap(audio: match, songDuration: track.duration, videoDuration: videoDuration)
        maps.remember(.map(map), videoID: videoID, track: track)
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        log.notice(
            "Aligned clip to song via \(source) in \(ms) ms: \(String(format: "%+.2f", offset)) s "
                + "(score \(String(format: "%.2f", match.score)) vs \(String(format: "%.2f", match.rivalScore)), "
                + "split \(Int((match.splitDisagreement * 1000).rounded())) ms); kept for next time"
        )
        return map
    }

    /// The fewest words worth reading (one voice's worth of "la la la").
    static let fewestWords = 6

    /// How long a recording goes on after its last sung word, when it does
    /// so for long enough to be sure the singing stopped.
    private static func outro(of words: [RecognizedWord], songDuration: TimeInterval) -> TimeInterval? {
        guard words.count >= fewestWords, songDuration > 0, let last = words.map(\.end).max(),
              last.isFinite, last < songDuration - 12
        else { return nil }
        return songDuration - last
    }

    /// A single-offset map that knows where the shared content ends, so the
    /// clip's outro never plays as if it were the song.
    private func offsetMap(_ offset: TimeInterval, songDuration: TimeInterval, videoDuration: TimeInterval?) -> SongClipMap {
        let videoStart = max(0, offset)
        let songStart = max(0, -offset)
        let songLeft = songDuration.isFinite && songDuration > 0 ? max(0, songDuration - songStart) : nil
        let videoLeft = videoDuration.flatMap { $0.isFinite && $0 > 0 ? max(0, $0 - videoStart) : nil }
        return SongClipMap(offset: offset, sharedSeconds: [songLeft, videoLeft].compactMap { $0 }.min())
    }

    /// Linearly resamples mono PCM when the song tab's rate differs from the
    /// embed's 16 kHz stream.
    private static func resample(_ samples: [Float], from sourceRate: Double, to targetRate: Double) -> [Float] {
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
