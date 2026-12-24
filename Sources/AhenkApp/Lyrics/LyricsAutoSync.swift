import AhenkKit
import AppKit

/// Keeps the lines on time by listening (Settings › Lyrics › Sync
/// automatically): while a song with synced lyrics plays and nothing has
/// been measured or set for it, the analysed audio of the followed player
/// is lent for a window of 12–32 seconds; the vocal onsets in it are lined
/// up against the lyric lines' starts (`LyricOffsetEstimator`). Only when
/// two separate windows agree is the song's offset stored (with the lyrics'
/// fingerprint); a single window never changes anything, and at most four
/// windows are tried per song and run.
///
/// A music video on YouTube or YouTube Music is another recording than the
/// one the catalogs time: after an intro every line is seconds early, far
/// more than the onsets can tell (they look two seconds either way). So a
/// video is first heard for its words: ten seconds at a time go to whisper
/// (when the tool and a model are on this Mac), one window straight after
/// the other, and where the words fall says how far the video runs from the
/// lyrics (`LyricShiftEstimator`). Each window adds to what was heard, and
/// the first that makes the answer sure ends the listening: more than a
/// second and a half, and the lyrics moved by that much become the song's,
/// kept like lyrics aligned on this Mac; less, and the onsets take over. Up
/// to twelve such windows per song and run (two minutes of the video).
///
/// A window the song jumped in is not used: after a seek it is dropped at
/// once and the next one starts there; a stall shows at the window's end.
///
/// A browser tab with Ahenk's extension need not be listened to: its
/// player holds the video's sound well before it plays it, and hands it
/// over (`heldSound`). The same ten-second windows are then read from what
/// is held, from the video's start, as fast as whisper reads them: the
/// answer is there before the first line is sung. Listening is what is
/// left when the tab cannot be asked.
///
/// Never runs on a tap that hears every app (the fallback), never for
/// lyrics a provider proved for the exact recording, never over the user's
/// own nudge. The audio stays in memory until measured (a video's window is
/// a file for whisper while it is read, then removed).
@MainActor
final class LyricsAutoSync {
    private let lyrics: LyricsController
    private let nowPlaying: NowPlayingModel
    private let audio: AudioTapEngine
    private let settings: AppSettings
    private var sessions: [String: LyricsSyncSession] = [:]
    private var capture: LyricsSyncCapture?
    private var isMeasuring = false
    private var context: Context?
    private var watchdog: DispatchWorkItem?
    private var windowWake: DispatchWorkItem?
    private var awaitingTap = false
    private var observers: [AnyObject] = []
    private var isStarted = false
    /// True while something else has the audio (lyric alignment).
    var isSuspended: () -> Bool = { false }
    /// False while the Mac should run lighter (Low Power Mode, heat): a
    /// video's words are not recognised then.
    var mayRecognize: () -> Bool = { true }
    /// The song's player holds its sound ahead and can be asked for it (a
    /// browser tab with the extension).
    var holdsSound: (NowPlayingSnapshot) -> Bool = { _ in false }
    /// Seconds of the sound the song's player holds, from a place in the song.
    var heldSound: ((_ song: NowPlayingSnapshot, _ from: Double, _ seconds: Double) async -> HeldSoundAnswer)?
    /// The song and timeline whose held sound is being read, and the reading.
    private var readingAhead: String?
    private var reader: Task<Void, Never>?
    /// What was heard of a video's words, per song and timeline.
    private var hearings: [String: Hearing] = [:]
    /// whisper is reading a window…
    private var isRecognizing = false
    /// …and these wait for it, oldest first.
    private var readings: [Reading] = []
    private let work = DispatchQueue(label: "com.sinanmertsener.Ahenk.lyrics-sync", qos: .utility)
    private let log = AhenkLogger(category: "lyrics-sync")

    /// What a capture belongs to.
    private struct Context {
        let session: String
        let tapGeneration: UInt64
        var trackID: String { snapshot.track.id }
        let starts: [Double]
        let fingerprint: String
        let key: String
        /// The song as the capture began (to notice a seek or a pause).
        let snapshot: NowPlayingSnapshot
        /// A window for a video's words: the lyrics they are looked up in.
        var words: (lyrics: SyncedLyrics, query: LyricsQuery, runner: WhisperRunner)?
    }

    /// A window of a video's sound on its way to whisper.
    private struct Reading {
        let samples: [Float]
        let rate: Double
        /// The song's position at the first sample.
        let position: Double
        let context: Context
    }

    /// A video's words so far.
    private struct Hearing {
        /// Windows begun (a seek or a pause spoils one)…
        var attempts = 0
        /// …windows collected that whisper has not read yet…
        var waiting = 0
        /// …and windows whisper read.
        var windows = 0
        /// At the song's own positions.
        var words: [RecognizedWord] = []
        /// No further window is begun.
        var isSettled = false
        /// The words said how the video runs; nothing more is read.
        var isAnswered = false
        /// Reading the sound the player holds: where the next window
        /// starts, answers without sound in a row, and whether the player
        /// is asked at all (it failed to answer, or stopped holding more).
        var readFrom = 0.0
        var misses = 0
        var failures = 0
        var cannotReadAhead = false
    }

    /// What a player says when asked for the sound it holds.
    enum HeldSoundAnswer: Sendable {
        case sound(HeldSound)
        /// It does not hold that much yet.
        case notYet
        /// It could not be asked, or plays something else.
        case failed
    }

    /// A window for a video's words, and how many of them at most. Short
    /// windows: the answer comes with the first few sung lines, and a jump
    /// in the song costs ten seconds.
    static let hearingSeconds = 10.0
    static let shortestHearing = 6.0
    static let maximumHearings = 12
    static let maximumHearingAttempts = 30
    /// A song's position this far from where a window expected it has
    /// jumped: the window's sound no longer says when it played.
    static let largestSlip = 0.3
    /// Words are looked up three quarters of a second either way, so their
    /// window bears twice the slip, timed from the middle of it: no further
    /// off than an onset window may be.
    static let largestHearingSlip = 0.6
    /// A slip this large is a seek (or the page correcting where a new
    /// song stands): the window is dropped without waiting for its end.
    static let seekSlip = 1.0
    /// A player that holds no more is asked again this often, and given
    /// up (for listening) after this many times in a row, or after this
    /// many answers that failed.
    static let readAgainAfter = 2.0
    static let maximumMisses = 45
    static let maximumFailures = 3
    /// A video this close to the lyrics' timing is left to the onsets.
    static let smallestShift = 1.5

    init(lyrics: LyricsController, nowPlaying: NowPlayingModel, audio: AudioTapEngine, settings: AppSettings) {
        self.lyrics = lyrics
        self.nowPlaying = nowPlaying
        self.audio = audio
        self.settings = settings
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        let lyrics = self.lyrics
        let nowPlaying = self.nowPlaying
        let settings = self.settings
        let audio = self.audio
        observers.append(ChangeObserver({
            Trigger(
                enabled: settings.lyrics.autoSync, phase: lyrics.phase, fingerprint: lyrics.lyrics?.timingFingerprint,
                manual: lyrics.manualOffset, measured: lyrics.autoOffset, playing: nowPlaying.snapshot?.isPlaying ?? false,
                anchor: nowPlaying.snapshot?.timestamp, listening: audio.hearsFollowedPlayer,
                timingAuthority: lyrics.timingAuthority, trackID: nowPlaying.snapshot?.track.id, key: lyrics.query?.cacheKey,
                songVideoKind: nowPlaying.snapshot?.songVideoKind, isPositionKnown: nowPlaying.snapshot?.isPositionKnown == true,
                rate: nowPlaying.snapshot?.playbackRate, tapGeneration: audio.tapGeneration
            )
        }) { [weak self] _ in
            self?.evaluate()
        })
        evaluate()
    }

    func stop() {
        isStarted = false
        windowWake?.cancel()
        windowWake = nil
        observers = []
        cancel("stopped")
        stopReading()
    }

    private struct Trigger: Equatable {
        var enabled: Bool
        var phase: LyricsController.Phase
        var fingerprint: String?
        var manual: Double?
        var measured: Double?
        var playing: Bool
        var anchor: Date?
        var listening: Bool
        var timingAuthority: LyricsTimingAuthority
        var trackID: String?
        var key: String?
        var songVideoKind: SongVideoKind?
        var isPositionKnown: Bool
        var rate: Double?
        var tapGeneration: UInt64
    }

    /// Starts a window when everything allows one; stops one that no
    /// longer can finish.
    private func evaluate() {
        guard isStarted, !awaitingTap else { return }
        windowWake?.cancel()
        windowWake = nil
        if let context, context.tapGeneration != audio.tapGeneration { cancel("tap rebuilt") }
        guard settings.lyrics.autoSync, lyrics.phase == .synced, let synced = lyrics.lyrics, let query = lyrics.query,
              lyrics.timingAuthority.allowsAutomaticCorrection, lyrics.manualOffset == nil, lyrics.autoOffset == nil,
              let snapshot = nowPlaying.snapshot, snapshot.isPlaying, snapshot.isPositionKnown, abs(snapshot.playbackRate - 1) < 0.01,
              !isSuspended()
        else {
            cancel("playback or timing no longer eligible")
            stopReading()
            return
        }
        let key = query.cacheKey
        let fingerprint = synced.timingFingerprint
        let sessionKey = key + "\u{1}" + fingerprint
        if readingAhead != nil, readingAhead != sessionKey { stopReading() }
        // A video whose player holds its sound ahead is read, not listened to.
        if Self.isVideo(snapshot), hearings[sessionKey]?.isSettled != true, let runner = readingRunner(sessionKey, snapshot: snapshot) {
            cancel("reading ahead")
            readAhead(sessionKey, snapshot: snapshot, lyrics: synced, query: query, fingerprint: fingerprint, runner: runner)
            return
        }
        stopReading()
        guard audio.hearsFollowedPlayer else {
            cancel("tap unavailable")
            return
        }
        if let context, context.session != sessionKey || context.trackID != snapshot.track.id || context.snapshot.isMusicVideo != snapshot.isMusicVideo {
            cancel("recording or timeline changed")
        }
        // A seek is seen as it happens: the rest of the window is not waited for.
        if let context, capture != nil {
            let now = Date()
            let slip = snapshot.elapsed(at: now) - context.snapshot.elapsed(at: now)
            if abs(slip) >= Self.seekSlip {
                log.info("The song moved \(String(format: "%+.1f", slip)) s during a sync window; the window is dropped")
                cancel("seek")
            }
        }
        var session = sessions[sessionKey] ?? LyricsSyncSession(key: key, fingerprint: fingerprint)
        if sessions[sessionKey] == nil {
            if sessions.count > 64 { sessions = [:] }
            sessions[sessionKey] = session
        }
        guard capture == nil, !isMeasuring else { return }
        let starts = synced.lines.filter { LyricsTimeline.isSung($0.text) }.map(\.start)
        let position = snapshot.elapsed(at: Date())
        if Self.isVideo(snapshot), hearings[sessionKey]?.isSettled != true {
            if let (seconds, runner) = hearingWindow(sessionKey, from: position, snapshot: snapshot) {
                var context = Context(session: sessionKey, tapGeneration: audio.tapGeneration, starts: starts, fingerprint: fingerprint, key: key, snapshot: snapshot)
                context.words = (synced, query, runner)
                begin(seconds: seconds, context: context)
                let window = (hearings[sessionKey]?.windows ?? 0) + (hearings[sessionKey]?.waiting ?? 0) + 1
                log.info("Listening for \(Int(seconds.rounded())) s to hear where the video's words fall (window \(window) of \(Self.maximumHearings))")
                return
            }
        }
        // The onsets wait while whisper reads.
        guard !isRecognizing, !session.isFinished else { return }
        let wait = LyricsSyncPlan.waitBeforeWindow(starts: starts, from: position)
        if wait > 0 {
            let wake = DispatchWorkItem { [weak self] in self?.evaluate() }
            windowWake = wake
            DispatchQueue.main.asyncAfter(deadline: .now() + wait / snapshot.playbackRate, execute: wake)
            return
        }
        guard let seconds = LyricsSyncPlan.window(starts: starts, from: position, songEnd: snapshot.track.duration > 0 ? snapshot.track.duration : nil) else {
            return
        }
        begin(seconds: seconds, context: Context(session: sessionKey, tapGeneration: audio.tapGeneration, starts: starts, fingerprint: fingerprint, key: key, snapshot: snapshot))
        session.beginWindow()
        sessions[sessionKey] = session
        log.info("Listening for \(Int(seconds.rounded())) s to check the lyrics' timing (window \(session.completedMeasurements + 1) of \(LyricsSyncSession.maximumWindows), \(session.abortedAttempts) aborted)")
    }

    /// Lends the analysed audio for `seconds`.
    private func begin(seconds: Double, context: Context) {
        let capture = LyricsSyncCapture(seconds: seconds) { [weak self] finished in
            DispatchQueue.main.async { self?.finished(finished) }
        }
        self.capture = capture
        self.context = context
        audio.listen(forLyrics: capture)
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.capture === capture else { return }
            self.discard("watchdog timeout")
        }
        self.watchdog = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 6, execute: watchdog)
    }

    private func cancel(_ reason: String) {
        guard let context else { return }
        audio.listen(forLyrics: nil)
        watchdog?.cancel()
        watchdog = nil
        capture = nil
        self.context = nil
        if context.words == nil, var session = sessions[context.session] {
            session.abortWindow()
            sessions[context.session] = session
            log.info("Sync cancelled (\(reason)), \(session.completedMeasurements) completed, \(session.abortedAttempts) aborted")
        } else {
            log.info("Video listening cancelled (\(reason))")
        }
    }

    private func discard(_ reason: String) {
        cancel(reason)
        evaluate()
    }

    private func finished(_ capture: LyricsSyncCapture) {
        guard capture === self.capture, let context else { return }
        guard audio.tapGeneration == context.tapGeneration else { discard("tap rebuilt"); return }
        guard !capture.hasDiscontinuity, let start = capture.startHostTime, !capture.samples.isEmpty else {
            awaitingTap = true
            cancel("PCM discontinuity")
            audio.afterPendingChanges { [weak self] in
                self?.awaitingTap = false
                self?.evaluate()
            }
            return
        }
        // Recheck before dispatch. A callback can precede the change observer.
        guard let snapshot = nowPlaying.snapshot, snapshot.track.id == context.trackID, snapshot.isPlaying,
              snapshot.isPositionKnown, abs(snapshot.playbackRate - 1) < 0.01, audio.hearsFollowedPlayer,
              snapshot.isMusicVideo == context.snapshot.isMusicVideo, settings.lyrics.autoSync, !isSuspended(),
              lyrics.query?.cacheKey == context.key, lyrics.lyrics?.timingFingerprint == context.fingerprint,
              lyrics.timingAuthority.allowsAutomaticCorrection, lyrics.manualOffset == nil, lyrics.autoOffset == nil else {
            discard("recording, timing or playback changed")
            return
        }
        // Tap samples precede the output route and effects. Measure against
        // the source clock so neither delay becomes a persisted song offset.
        let startDate = Date().addingTimeInterval(start - AudioClock.now())
        let position = context.snapshot.elapsed(at: startDate)
        let slip = snapshot.elapsed(at: startDate) - position
        guard abs(slip) < (context.words == nil ? Self.largestSlip : Self.largestHearingSlip) else {
            discard("position slipped by \(String(format: "%+.1f", slip)) s")
            return
        }
        watchdog?.cancel()
        watchdog = nil
        self.capture = nil
        self.context = nil
        let samples = capture.samples
        let rate = capture.sampleRate
        if context.words != nil {
            hearings[context.session, default: Hearing()].waiting += 1
            recognize(Reading(samples: samples, rate: rate, position: position + slip / 2, context: context))
            // The next window follows at once, while whisper reads this one.
            evaluate()
            return
        }
        let starts = context.starts
        let features = audio.store.currentFeatures()
        let beat = LyricsSyncSession.beatPeriod(bpm: features.bpm, confidence: features.tempoConfidence)
        isMeasuring = true
        work.async { [weak self] in
            let diagnostics = LyricsSyncSession.measure(samples, sampleRate: rate, starts: starts, position: position + slip / 2, beatPeriod: beat)
            DispatchQueue.main.async {
                self?.measured(diagnostics, context: context)
            }
        }
    }

    private func measured(_ window: LyricOffsetEstimator.Diagnostics, context: Context) {
        isMeasuring = false
        defer { evaluate() }
        guard isStarted, var session = sessions[context.session] else { return }
        let offset = session.add(window)
        sessions[context.session] = session
        log.info("Sync window (\(session.completedMeasurements) completed, \(session.abortedAttempts) aborted): \(window.stage.rawValue), lead \(String(format: "%+.3f", window.leadSeconds)) s, z \(String(format: "%.1f", window.zScore))")
        if let offset {
            log.notice("Two windows agree: the lyrics run \(String(format: "%+.2f", -offset)) s off; corrected for this song")
            lyrics.applyMeasuredOffset(offset, fingerprint: context.fingerprint, for: context.key)
        } else if session.isFinished {
            log.info("No agreement after \(session.completedMeasurements) windows; the lyrics keep their own timing")
        }
    }

    // MARK: A video's words

    /// A music video on YouTube or YouTube Music: moving pictures, as the
    /// page says; on YouTube itself, anything that is not the cover as a
    /// still. (An art track is the album's recording: the catalogs time it.)
    static func isVideo(_ snapshot: NowPlayingSnapshot) -> Bool {
        snapshot.isMusicVideo
    }

    /// The next window for the video's words, counted; `nil` when there is
    /// none: the Mac runs lighter, or (settled, for this song and run)
    /// whisper is not on this Mac, the windows are used up, or too little
    /// of the song is left.
    private func hearingWindow(_ session: String, from position: Double, snapshot: NowPlayingSnapshot) -> (seconds: Double, runner: WhisperRunner)? {
        guard mayRecognize() else { return nil }
        var hearing = hearings[session] ?? Hearing()
        if hearings.count > 64 { hearings = [:] }
        defer { hearings[session] = hearing }
        let duration = snapshot.track.duration
        let seconds = duration > 0 ? min(Self.hearingSeconds, duration - position - 1) : Self.hearingSeconds
        guard hearing.windows + hearing.waiting < Self.maximumHearings, hearing.attempts < Self.maximumHearingAttempts,
              seconds >= Self.shortestHearing
        else {
            // (What whisper still reads is counted when it is heard.)
            hearing.isSettled = true
            return nil
        }
        let tools = WhisperLocator.system.locate(
            executableOverride: settings.lyrics.whisperExecutablePath, modelOverride: settings.lyrics.whisperModelPath
        )
        guard let executable = tools.executable, let model = tools.model else {
            hearing.isSettled = true
            log.info("A video's words cannot be heard (whisper or its model is not on this Mac); the onsets check the timing")
            return nil
        }
        hearing.attempts += 1
        return (seconds, WhisperRunner(executable: executable, model: model))
    }

    /// whisper reads the window, after the ones before it; what it heard
    /// goes to `heard`.
    private func recognize(_ reading: Reading) {
        guard !isRecognizing else {
            readings.append(reading)
            return
        }
        let context = reading.context
        guard let runner = context.words?.runner else { return }
        isRecognizing = true
        let (samples, rate, position) = (reading.samples, reading.rate, reading.position)
        let seconds = Double(samples.count) / max(1, rate)
        Task { [weak self] in
            let wav = FileManager.default.temporaryDirectory.appendingPathComponent("ahenk-sync-\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: wav) }
            let started = Date()
            var transcript: WhisperTranscript?
            do {
                try await Task.detached(priority: .utility) { try WhisperAudio.write(samples, rate: rate, to: wav) }.value
                transcript = try await runner.transcribe(wav, timeout: 180)
            } catch {
                self?.log.error("whisper did not read a video's window: \(error)")
            }
            self?.heard(transcript, seconds: seconds, took: Date().timeIntervalSince(started), position: position, context: context)
        }
    }

    /// A window that was listened to, read by whisper.
    private func heard(_ transcript: WhisperTranscript?, seconds: Double, took: Double, position: Double, context: Context) {
        isRecognizing = false
        defer { readNext() }
        guard let words = context.words else { return }
        var hearing = hearings[context.session] ?? Hearing()
        hearing.waiting = max(0, hearing.waiting - 1)
        hearings[context.session] = hearing
        guard !hearing.isAnswered else { return }
        decide(
            transcript, seconds: seconds, took: took, position: position, session: context.session, fingerprint: context.fingerprint,
            lyrics: words.lyrics, query: words.query, ahead: false
        )
    }

    /// Adds a window's words to the song's and decides: the video runs
    /// apart from the lyrics (they are moved), with them, or it cannot be
    /// told yet. `position` is the song's at the window's first sample;
    /// `ahead`: the window was read from what the player holds.
    private func decide(
        _ transcript: WhisperTranscript?, seconds: Double, took: Double, position: Double, session: String, fingerprint: String,
        lyrics synced: SyncedLyrics, query: LyricsQuery, ahead: Bool
    ) {
        var hearing = hearings[session] ?? Hearing()
        hearing.windows += 1
        // Counts only: words are never written to the log.
        let found = transcript?.words ?? []
        hearing.words += found.map { RecognizedWord(text: $0.text, start: $0.start + position, end: $0.end + position, confidence: $0.confidence) }
        let shift = LyricShiftEstimator.estimate(lines: synced.lines, words: hearing.words)
        let stretch = "\(Int(seconds.rounded())) s of the video"
        let read = "(\(transcript?.language ?? "?"), \(String(format: "%.1f", took)) s)"
        let about = ahead
            ? "Read \(found.count) words in \(stretch) from \(Self.clock(position)), before it plays \(read)"
            : "Heard \(found.count) words in \(stretch) \(read)"
        let evidence = shift.map { "\($0.lines) lines and \($0.words) words say \(String(format: "%+.1f", $0.seconds)) s, \(String(format: "%.1f", $0.score)) against \(String(format: "%.1f", $0.rivalScore))" } ?? "none of them in the lyrics"
        var moved: Double?
        if let shift, shift.isConfident {
            hearing.isSettled = true
            hearing.isAnswered = true
            if abs(shift.seconds) > Self.smallestShift {
                moved = shift.seconds
                log.notice("\(about): the video runs \(String(format: "%+.1f", shift.seconds)) s from the lyrics' timing (\(evidence)); the lyrics are moved for this song")
            } else {
                log.info("\(about): the lyrics' timing fits the video (\(evidence))")
            }
        } else if hearing.windows >= Self.maximumHearings || (hearing.isSettled && hearing.waiting == 0) {
            hearing.isSettled = true
            log.info("\(about): \(evidence); not enough to tell after \(hearing.windows) windows, the lyrics keep their own timing")
        } else {
            log.info("\(about): \(evidence); not enough to tell yet")
        }
        hearings[session] = hearing
        // Nothing more is heard for a song that is settled.
        if hearing.isSettled, self.context?.words != nil, self.context?.session == session { cancel("video timing settled") }
        // The lyrics the words were looked up in must still be the ones shown.
        guard isStarted, let moved, lyrics.query == query, lyrics.lyrics?.timingFingerprint == fingerprint,
              lyrics.timingAuthority.allowsAutomaticCorrection, lyrics.manualOffset == nil, lyrics.choice == nil else {
            evaluate()
            return
        }
        let lyrics = self.lyrics
        Task {
            guard lyrics.query == query, lyrics.lyrics?.timingFingerprint == fingerprint,
                  lyrics.timingAuthority.allowsAutomaticCorrection, lyrics.manualOffset == nil, lyrics.choice == nil else { return }
            await lyrics.adoptAligned(synced.shifted(by: moved), for: query)
        }
    }

    /// 0:42.
    private static func clock(_ seconds: Double) -> String {
        let whole = Int(max(0, seconds).rounded())
        return "\(whole / 60):" + String(format: "%02d", whole % 60)
    }

    // MARK: A video's sound, read before it plays

    /// whisper for the sound the song's player holds, when the player can
    /// be asked for it and this song has not shown that it cannot.
    private func readingRunner(_ session: String, snapshot: NowPlayingSnapshot) -> WhisperRunner? {
        guard heldSound != nil, hearings[session]?.cannotReadAhead != true, mayRecognize(), holdsSound(snapshot) else { return nil }
        let tools = WhisperLocator.system.locate(
            executableOverride: settings.lyrics.whisperExecutablePath, modelOverride: settings.lyrics.whisperModelPath
        )
        // Without whisper, listening says so (and leaves the song to the onsets).
        guard let executable = tools.executable, let model = tools.model else { return nil }
        return WhisperRunner(executable: executable, model: model)
    }

    private func stopReading() {
        reader?.cancel()
        reader = nil
        readingAhead = nil
    }

    /// Reads the sound the player holds, a window after the other from
    /// where the last reading stopped, until the words answer, the windows
    /// are used up or the player has no more to give.
    private func readAhead(_ session: String, snapshot: NowPlayingSnapshot, lyrics synced: SyncedLyrics, query: LyricsQuery, fingerprint: String, runner: WhisperRunner) {
        guard readingAhead == nil, let heldSound else { return }
        readingAhead = session
        if hearings.count > 64 { hearings = [:] }
        if hearings[session] == nil {
            hearings[session] = Hearing()
            log.info("The browser holds the video's sound ahead of the song: reading it \(Int(Self.hearingSeconds)) s at a time")
        }
        reader = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.readingAhead == session else { return }
                // One whisper at a time.
                if self.isRecognizing {
                    try? await Task.sleep(for: .milliseconds(300))
                    continue
                }
                var hearing = self.hearings[session] ?? Hearing()
                guard !hearing.isSettled, !hearing.cannotReadAhead, hearing.windows < Self.maximumHearings, self.mayRecognize() else { break }
                let answer = await heldSound(snapshot, hearing.readFrom, Self.hearingSeconds)
                guard !Task.isCancelled, self.readingAhead == session else { return }
                hearing = self.hearings[session] ?? Hearing()
                switch answer {
                case .failed:
                    hearing.failures += 1
                    if hearing.failures >= Self.maximumFailures {
                        hearing.cannotReadAhead = true
                        self.log.info("The browser did not give the video's sound; listening instead")
                    }
                    self.hearings[session] = hearing
                    try? await Task.sleep(for: .seconds(1))
                case .notYet:
                    hearing.misses += 1
                    if hearing.misses >= Self.maximumMisses {
                        hearing.cannotReadAhead = true
                        self.log.info("The browser holds no more of the video's sound; listening instead")
                    }
                    self.hearings[session] = hearing
                    try? await Task.sleep(for: .seconds(Self.readAgainAfter))
                case .sound(let sound):
                    let wav = FileManager.default.temporaryDirectory.appendingPathComponent("ahenk-sync-\(UUID().uuidString).wav")
                    let started = Date()
                    var transcript: WhisperTranscript?
                    do {
                        try await Task.detached(priority: .utility) { try WhisperAudio.write(sound.samples, rate: sound.sampleRate, to: wav) }.value
                        transcript = try await runner.transcribe(wav, timeout: 180)
                    } catch {
                        self.log.error("whisper did not read a video's window: \(error)")
                    }
                    try? FileManager.default.removeItem(at: wav)
                    // A reading that was stopped meanwhile is read again later.
                    guard !Task.isCancelled, self.readingAhead == session else { return }
                    hearing = self.hearings[session] ?? Hearing()
                    hearing.misses = 0
                    hearing.failures = 0
                    hearing.readFrom = sound.start + sound.seconds
                    self.hearings[session] = hearing
                    self.decide(
                        transcript, seconds: sound.seconds, took: Date().timeIntervalSince(started), position: sound.start,
                        session: session, fingerprint: fingerprint, lyrics: synced, query: query, ahead: true
                    )
                }
            }
            guard let self, self.readingAhead == session else { return }
            self.readingAhead = nil
            self.reader = nil
            self.evaluate()
        }
    }

    /// Hands whisper the oldest window still worth reading: one of the
    /// playing song, whose words have not answered yet.
    private func readNext() {
        while !isRecognizing, !readings.isEmpty {
            let next = readings.removeFirst()
            let session = next.context.session
            if hearings[session]?.isAnswered == true || nowPlaying.snapshot?.track.id != next.context.trackID {
                if let waiting = hearings[session]?.waiting { hearings[session]?.waiting = max(0, waiting - 1) }
                continue
            }
            recognize(next)
        }
    }
}
