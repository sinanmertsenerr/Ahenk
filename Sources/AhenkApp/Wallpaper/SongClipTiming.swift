import AhenkKit
import Foundation

/// Finds where a song falls in its clip (`SongClipMap`; see `SongClip` for
/// the order of the ways), for the live wallpaper:
/// 1. What is kept, then YouTube Music's own pairing through the browser
///    extension (`BridgePlaybackRouter.clipResult`, exact, about a second).
/// 2. The clip's own captions AND incremental audio correlation racing in
///    parallel so neither blocks the other:
///    - Captions: read against the song's timed lyrics (provisional).
///    - Bridge PCM (`BrowserBridgeServer.heldSoundResult`) or process-tap
///      system audio correlated incrementally from `AudioClipAligner.minimumOverlapSeconds`
///      (4 s) upward, adapted to mid-song starts and long cinematic intros.
/// 3. The clip's words heard through Whisper against timed lyrics, when the
///    Mac has Whisper and the song has timed lyrics.
@MainActor
final class SongClipTiming {
    typealias ClippedSound = SystemAudioWindow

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

    private let log = AhenkLogger(category: "wallpaper")

    /// How long the song's timed lyrics are waited for before Whisper reads the clip.
    static let lyricsPatience: TimeInterval = 25
    /// How long caption alignment waits for timed lyrics that are still loading.
    static let captionLyricsPatience: TimeInterval = 6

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

    func flush() {
        maps.flush()
    }

    private var whisper: WhisperRunner? {
        let tools = WhisperLocator.system.locate(
            executableOverride: settings.lyrics.whisperExecutablePath, modelOverride: settings.lyrics.whisperModelPath
        )
        guard let executable = tools.executable, let model = tools.model else { return nil }
        return WhisperRunner(executable: executable, model: model)
    }

    /// The clip's place can be found here: by the two sounds, captions, or Whisper.
    var canHear: Bool {
        songSound != nil || listenToSystemAudio != nil || whisper != nil || clipCaptionWords != nil
    }

    /// YouTube Music's own pairing of the clip with its song, distinguishing
    /// transient transport/capability failures from genuine `.noPairing` so
    /// late `.clip` capability or reconnects can trigger a bounded retry.
    func askResult(
        track: Track, videoID: String, videoDuration: TimeInterval? = nil,
        liveTrack: @MainActor () -> Track? = { nil }
    ) async -> ClipPairingOutcome {
        if let known = maps.known(videoID: videoID, track: liveTrack() ?? track) {
            switch known {
            case .map(let map):
                return .mapped(map)
            case .unknown:
                return .noPairing
            }
        }
        guard let bridge else { return .transient(.disconnected) }
        let started = Date()
        let expectedSongID = SongClip.recordingID(liveTrack() ?? track)
        let result = await bridge.clipResult(ofVideo: videoID, expectedSongID: expectedSongID)
        guard !Task.isCancelled else { return .transient(.timedOut) }
        let track = liveTrack() ?? track
        let outcome = ClipPairingOutcome.resolve(result, track: track, videoID: videoID, videoDuration: videoDuration)
        switch outcome {
        case .mapped(let map):
            maps.remember(.map(map), videoID: videoID, track: track)
            let where_ = map.offset.map { "the song falls \(String(format: "%+.2f", $0)) s into it" }
                ?? "\(map.segments.count) stretches of the song in it"
            log.notice("YouTube Music's own pairing of the clip and the song, in \(Int(Date().timeIntervalSince(started) * 1000)) ms: \(where_); kept for next time")
        case .noPairing:
            if case .success(let clip) = result {
                log.info("YouTube Music paired the clip with another recording or out-of-range segments (\(Int(clip.songSeconds ?? 0)) s against \(Int(track.duration)) s): not used")
            } else if case .failure(let failure) = result {
                log.info("YouTube Music reported no pairing for the clip (\(String(describing: failure)))")
            }
        case .transient(let failure):
            log.info("YouTube Music pairing unavailable transiently (\(String(describing: failure)))")
        }
        return outcome
    }

    /// Convenience wrapper returning only a verified map.
    func ask(track: Track, videoID: String, videoDuration: TimeInterval? = nil) async -> SongClipMap? {
        if case .mapped(let map) = await askResult(track: track, videoID: videoID, videoDuration: videoDuration) {
            return map
        }
        return nil
    }

    var canRefine: Bool {
        songSound != nil || (listenToSystemAudio != nil && systemAudioPermission?() == true)
    }

    /// Optional one-window check after the site pairing is already in use.
    /// Reading held bytes never seeks either player.
    func refine(
        _ map: SongClipMap, videoID: String, media: YouTubeMediaView,
        snapshot: @MainActor () -> NowPlayingSnapshot?
    ) async -> SongClipMap? {
        guard media.hearsSound, media.isReady, let before = snapshot(), before.isPlaying,
              before.isPositionKnown, !Task.isCancelled else { return nil }
        let song: HeldSound
        let rate: Double
        if let songSound, holdsSongSound?(before) == true,
           case .sound(let chunk) = await songSound(before, before.elapsed(at: Date()), 7) {
            song = chunk
            rate = 1
        } else {
            guard !Task.isCancelled, let listenToSystemAudio, systemAudioPermission?() == true,
                  let window = await listenToSystemAudio(6), let after = snapshot(), after.isPlaying,
                  after.isPositionKnown, abs(before.playbackRate - after.playbackRate) < 0.01 else { return nil }
            let start = before.elapsed(at: window.beganAt)
            guard abs(start - after.elapsed(at: window.beganAt)) <= 0.08 else { return nil }
            song = HeldSound(start: start, sampleRate: window.sampleRate, samples: window.samples)
            rate = before.playbackRate
        }
        let from = max(0, map.videoPosition(song: song.start) - 2)
        guard !Task.isCancelled,
              case .sound(let clip) = await media.sound(from: from, seconds: min(15, song.seconds * rate + 4)),
              !Task.isCancelled else { return nil }
        let refined = await Task.detached(priority: .utility) {
            AudioClipAligner.refine(map, song: song, clip: clip, songPlaybackRate: rate)
        }.value
        guard !Task.isCancelled, let refined, let track = snapshot()?.track else { return nil }
        maps.remember(.map(refined), videoID: videoID, track: track)
        log.notice("Refined YouTube Music pairing from the clip's audio")
        return refined
    }

    /// Captions guide playback while independent audio verification continues.
    func hear(
        track: Track, videoID: String, videoDuration: TimeInterval?,
        snapshot: @escaping @MainActor () -> NowPlayingSnapshot?,
        player: @escaping @MainActor () -> YouTubeMediaView?,
        capturing: @escaping @MainActor (Bool) -> Void = { _ in },
        onLikely: @escaping @MainActor (SongClipMap) -> Void
    ) async -> (map: SongClipMap?, mayRetry: Bool) {
        let range = SongClip.possibleOffsets(songDuration: track.duration, videoDuration: videoDuration)
        let allowed = range ?? (-4...60)

        let raceOutcome = await ClipAlignmentEngine.race(
            audio: { @MainActor in
                capturing(true)
                defer { capturing(false) }
                return await self.runAudioAlignment(
                    track: track, videoID: videoID, videoDuration: videoDuration,
                    allowed: allowed, snapshot: snapshot, player: player, onLikely: onLikely
                )
            },
            captions: { @Sendable in
                await self.alignByWords(
                    track: track, videoID: videoID, videoDuration: videoDuration,
                    allowed: allowed, player: player
                )
            },
            onLikely: { @MainActor map in onLikely(map) }
        )
        guard !Task.isCancelled else { return (nil, true) }

        let transientAudioFailure: Bool
        switch raceOutcome {
        case .matched(let map, _):
            return (map, false)
        case .noMatch(let playerGone, let transientFailure):
            if playerGone { return (nil, true) }
            transientAudioFailure = transientFailure
        }

        // Tier 3: Whisper against timed lyrics, when it can help.
        guard let runner = whisper else { return (nil, transientAudioFailure) }
        let lines = await waitForSyncedLyrics(track: track, patience: Self.lyricsPatience)
        guard !Task.isCancelled else { return (nil, true) }
        guard !lines.isEmpty else {
            log.info("The song has no timed lyrics to hear its clip by")
            return (nil, transientAudioFailure)
        }
        log.info("Hearing where the song falls in its clip (\(Int(SongClipOffsetFinder.windowSeconds)) s of its sound at a time)")
        let started = Date()
        var told = false
        let outcome = await SongClipOffsetFinder.hear(player, length: videoDuration, lines: lines, runner: runner, log: log, within: range) { [log] shift in
            if !told {
                told = true
                log.info("Likely \(String(format: "%+.1f", shift.seconds)) s into the clip after \(String(format: "%.1f", Date().timeIntervalSince(started))) s: the clip is moved there while more is heard")
            }
            onLikely(SongClipMap(offset: SongClip.offset(from: shift), confidence: .pending))
        }
        guard !Task.isCancelled else { return (nil, true) }
        switch outcome {
        case .heard(let shift):
            let offset = SongClip.offset(from: shift)
            let map = offsetMap(offset, songDuration: track.duration, videoDuration: videoDuration)
            log.notice("The song falls \(String(format: "%+.1f", map.offset ?? 0)) s into its clip (\(shift.lines) lines and \(shift.words) words agree)")
            return (map, false)
        case .cannotTell(let reason):
            // A transcript mismatch alone cannot establish incompatible recordings.
            let said = reason.contains("did not say")
            if !Task.isCancelled { log.info("Where the song falls in its clip could not be heard (\(reason))") }
            return (nil, !said || transientAudioFailure)
        }
    }

    // MARK: Audio alignment

    private func runAudioAlignment(
        track: Track, videoID: String, videoDuration: TimeInterval?, allowed: ClosedRange<TimeInterval>,
        snapshot: @escaping @MainActor () -> NowPlayingSnapshot?,
        player: @escaping @MainActor () -> YouTubeMediaView?,
        onLikely: @escaping @MainActor (SongClipMap) -> Void
    ) async -> ClipAlignmentEngine.AudioRunResult {
        var transientFailure = false

        if songSound != nil, let current = snapshot(), holdsSongSound?(current) == true {
            let bridgeResult = await alignByAudio(
                track: track, videoID: videoID, videoDuration: videoDuration,
                allowed: allowed, snapshot: snapshot, player: player, onLikely: onLikely
            )
            guard !Task.isCancelled else { return ClipAlignmentEngine.AudioRunResult(transientFailure: true) }
            if bridgeResult.map != nil || bridgeResult.playerGone { return bridgeResult }
            transientFailure = transientFailure || bridgeResult.transientFailure
        }

        if listenToSystemAudio != nil {
            let systemResult = await alignBySystemAudio(
                track: track, videoID: videoID, videoDuration: videoDuration,
                allowed: allowed, snapshot: snapshot, player: player, onLikely: onLikely
            )
            guard !Task.isCancelled else { return ClipAlignmentEngine.AudioRunResult(transientFailure: true) }
            if systemResult.map != nil || systemResult.playerGone { return systemResult }
            transientFailure = transientFailure || systemResult.transientFailure
        }

        return ClipAlignmentEngine.AudioRunResult(
            map: nil, playerGone: player() == nil, transientFailure: transientFailure
        )
    }

    /// Where the song falls in its clip from the words the clip's own
    /// captions hear in it, lined up with the words of the song's timed
    /// lyrics (`SongClipCaptionMatch`): runs independently of audio capture.
    private func alignByWords(
        track: Track, videoID: String, videoDuration: TimeInterval?, allowed: ClosedRange<TimeInterval>,
        player: @escaping @MainActor () -> YouTubeMediaView?
    ) async -> SongClipMap? {
        var clipWords: [RecognizedWord] = []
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
            let songStart = max(0, -offset)
            let videoStart = max(0, offset)
            let videoLeft = videoDuration.map { max(0, $0 - videoStart) } ?? match.length
            let shared = min(match.length, max(0, track.duration - songStart), videoLeft)
            guard shared > 20 else { return nil }
            map = SongClipMap(offset: offset, sharedSeconds: shared)
        } else {
            map = offsetMap(offset, songDuration: track.duration, videoDuration: videoDuration)
        }
        log.notice("Aligned clip to song via captions: \(String(format: "%+.2f", offset)) s (\(match.lines) lines, \(match.words) words)")
        return map.provisional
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
            if let synced = lyrics.lyrics, let query = lyrics.query {
                let lines = SongClip.alignmentLines(synced, query: query, authority: lyrics.timingAuthority, track: track)
                if lines.count >= LyricShiftEstimator.minimumLines { return lines }
            }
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
    ) async -> ClipAlignmentEngine.AudioRunResult {
        guard let fetch = songSound else { return ClipAlignmentEngine.AudioRunResult() }
        guard await waitForReadyPlayer(player, timeout: YouTubeMediaView.startTimeout) != nil else {
            return ClipAlignmentEngine.AudioRunResult(playerGone: player() == nil, transientFailure: true)
        }
        guard !Task.isCancelled else { return ClipAlignmentEngine.AudioRunResult(transientFailure: true) }
        guard let current = snapshot(), current.isPositionKnown, holdsSongSound?(current) == true else {
            return ClipAlignmentEngine.AudioRunResult(transientFailure: true)
        }
        let started = Date()
        let songAt = current.elapsed(at: Date())
        let (match, failed) = await Self.correlate(
            fetch: fetch, snapshot: current, songAt: songAt, songDuration: track.duration,
            videoDuration: videoDuration, allowed: allowed, player: player, onLikely: onLikely
        )
        if !Task.isCancelled, let match, match.isConfident {
            return ClipAlignmentEngine.AudioRunResult(map: recordAudioMatch(
                match, via: "the song tab's sound", started: started, videoID: videoID, track: track, videoDuration: videoDuration
            ))
        }
        return ClipAlignmentEngine.AudioRunResult(playerGone: player() == nil, transientFailure: failed || match != nil)
    }

    private func alignBySystemAudio(
        track: Track, videoID: String, videoDuration: TimeInterval?, allowed: ClosedRange<TimeInterval>,
        snapshot: @escaping @MainActor () -> NowPlayingSnapshot?,
        player: @escaping @MainActor () -> YouTubeMediaView?,
        onLikely: @escaping @MainActor (SongClipMap) -> Void
    ) async -> ClipAlignmentEngine.AudioRunResult {
        guard let listen = listenToSystemAudio, systemAudioPermission?() == true else {
            return ClipAlignmentEngine.AudioRunResult(transientFailure: true)
        }
        guard await waitForReadyPlayer(player, timeout: YouTubeMediaView.startTimeout) != nil else {
            return ClipAlignmentEngine.AudioRunResult(playerGone: player() == nil, transientFailure: true)
        }
        guard !Task.isCancelled else { return ClipAlignmentEngine.AudioRunResult(transientFailure: true) }

        let started = Date()
        let result = await ClipAlignmentEngine.correlateSystemAudio(
            track: track,
            videoDuration: videoDuration,
            allowed: allowed,
            snapshot: { @MainActor in snapshot() },
            listen: { seconds in await listen(seconds) },
            fetchClip: { @MainActor from, seconds in
                guard let media = player(), media.isReady else { return nil }
                return await media.sound(from: from, seconds: seconds)
            },
            onLikely: { @MainActor map in onLikely(map) }
        )
        if !Task.isCancelled, let match = result.match, match.isConfident {
            return ClipAlignmentEngine.AudioRunResult(map: recordAudioMatch(
                match, via: "system audio", started: started, videoID: videoID, track: track, videoDuration: videoDuration
            ))
        }
        return ClipAlignmentEngine.AudioRunResult(
            map: nil, playerGone: result.playerGone || player() == nil, transientFailure: result.transientFailure
        )
    }

    /// Incremental bridge-audio correlation shared with live smoke checks.
    static func correlate(
        fetch: @escaping @Sendable (NowPlayingSnapshot, TimeInterval, TimeInterval) async -> ClipSoundAnswer,
        snapshot: NowPlayingSnapshot, songAt: TimeInterval, songDuration: TimeInterval,
        videoDuration: TimeInterval?, allowed: ClosedRange<TimeInterval>,
        player: @escaping @MainActor () -> YouTubeMediaView?,
        onLikely: @escaping @MainActor (SongClipMap) -> Void
    ) async -> (match: AudioClipMatch?, transientFailure: Bool) {
        await ClipAlignmentEngine.correlateBridgeAudio(
            songAt: songAt,
            isPositionKnown: snapshot.isPositionKnown,
            songDuration: songDuration,
            videoDuration: videoDuration,
            allowed: allowed,
            fetchSong: { from, seconds in
                await fetch(snapshot, from, seconds)
            },
            fetchClip: { @MainActor from, seconds in
                guard let media = player(), media.isReady else { return nil }
                return await media.sound(from: from, seconds: seconds)
            },
            onLikely: { @MainActor map in onLikely(map) }
        )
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
}
