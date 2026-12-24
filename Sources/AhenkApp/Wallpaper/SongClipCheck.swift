import AhenkKit
import AppKit

/// The song's clip, live and away from whatever plays on this Mac
/// (`--smoke --smoke-only clipLive --wallpaper-song "Title|Artist|seconds"`):
/// asks YouTube for the song's official video and the lyric catalogs for
/// its timed lyrics, plays the clip silent in a window nobody sees, reads
/// its sound and says where the song falls in it. AHENK_SONG_VIDEO_ID
/// selects a second muted player to verify the two real recordings.
@MainActor
enum SongClipCheck {
    static func runLive(song: (title: String, artist: String, duration: Double), settings: AppSettings) async throws -> String {
        let log = AhenkLogger(category: "smoke")
        let fetcher = URLSessionFetcher(timeout: 12)
        let cache = CatalogCache(directory: nil)
        let matcher = YouTubeMusicMatcher(fetcher: fetcher, region: { "US" }, cache: cache)
        let matchOutcome = await matcher.rankedMatch(title: song.title, artist: song.artist, duration: song.duration > 0 ? song.duration : nil)
        let filed: YouTubeMusicEntry?
        switch matchOutcome {
        case .videos(let entries): filed = entries.first
        case .recording(let entry): filed = entry
        default: filed = nil
        }
        guard let found = SongClip.clip(from: filed, songDuration: song.duration) else {
            throw SmokeFailure("YouTube files no official video for the song (\(filed.map { "\($0.kind.rawValue) \u{201C}\($0.title)\u{201D}" } ?? String(describing: matchOutcome)))")
        }
        let video = found.video
        let about = "clip \u{201C}\(video.title)\u{201D} (\(video.id), \(Int(video.duration ?? 0)) s against the song's \(Int(song.duration)) s)"

        let clockTest = ProcessInfo.processInfo.environment["AHENK_CLIP_CLOCK"] == "1"
        let size = clockTest ? CGSize(width: 960, height: 540) : CGSize(width: 302, height: 170)
        var full = SongClip.hearingPlan
        full.maximumVideoSide = 1920
        let origin = clockTest ? (NSScreen.main?.frame.origin ?? .zero) : NSPoint(x: -30_000, y: -30_000)
        let window = NSWindow(contentRect: NSRect(origin: origin, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        if clockTest {
            window.level = WallpaperWindow.level
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        }
        window.alphaValue = 0.01
        // Exercise a cold start or a later section of the same recording.
        let songAt = ProcessInfo.processInfo.environment["AHENK_CLIP_START"].flatMap(Double.init) ?? 20
        guard songAt.isFinite, songAt >= 0, songAt < song.duration || song.duration <= 0 else {
            throw SmokeFailure("Invalid song start")
        }
        let guess = SongClip.guess(songDuration: song.duration, videoDuration: video.duration)
        let start = guess?.videoPosition(song: songAt) ?? songAt
        let media = YouTubeMediaView(
            candidate: .youtube(video, kind: .songVideo), videoID: video.id, start: start, loops: false, plan: clockTest ? full : SongClip.hearingPlan,
            frame: NSRect(origin: .zero, size: size), playsWhenCovered: true, hearsSound: !clockTest
        )
        var failure: String?
        media.onFailure = { (reason: WallpaperMediaFailure) in failure = reason.detail }
        window.contentView = media
        window.orderFrontRegardless()
        defer {
            media.tearDown()
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        media.setPlaying(true)
        let started = Date()
        while !media.isReady, failure == nil, Date().timeIntervalSince(started) < 25 {
            try await Task.sleep(for: .milliseconds(200))
        }
        if let failure { throw SmokeFailure("\(about); the embedded player did not play it (\(failure))") }
        guard media.isReady else { throw SmokeFailure("\(about); the embedded player did not start within 25 s") }

        // Reproduce a cached map at desktop resolution. A few in-sync
        // samples immediately after a seek cannot establish smooth playback.
        if clockTest {
            let outcome = await media.primeClock { (start + Date().timeIntervalSince(started), 1) }
            guard case .locked(let revealErrorMs) = outcome else {
                throw SmokeFailure("clock: prime did not lock (\(outcome))")
            }
            let before = media.corrections
            let visible = Date()
            var errors: [Double] = []
            var missing = 0
            while Date().timeIntervalSince(visible) < 32 {
                if let time = await sample(media), media.sampledRate != nil {
                    let now = Date()
                    let target = start + now.timeIntervalSince(started)
                    media.follow(time: time, target: target, duration: media.duration, rate: 1, now: now)
                    if now.timeIntervalSince(visible) >= 2 { errors.append(abs(time - target)) }
                } else { missing += 1 }
                try await Task.sleep(for: .seconds(VideoSync.clockInterval))
            }
            let note = String(format: "clock: reveal %+d ms, %d visible corrections, %d missing, %d samples, peak %.0f ms after warmup",
                              revealErrorMs, media.corrections - before, missing, errors.count, (errors.max() ?? 99) * 1000)
            guard errors.count >= 100, media.corrections == before, (errors.max() ?? 99) < 0.1 else { throw SmokeFailure(note) }
            return note
        }

        let range = SongClip.possibleOffsets(songDuration: song.duration, videoDuration: video.duration)
        let allowed = range ?? (-4...60)

        // An explicit song ID exercises the production two-buffer matcher
        // against a second muted player without needing an open browser tab.
        if let id = ProcessInfo.processInfo.environment["AHENK_SONG_VIDEO_ID"] {
            guard BrowserSite.youtubeVideoID(id) == id, id != video.id else { throw SmokeFailure("Invalid song ID") }
            let audio = YouTubeVideo(id: id, title: song.title, channel: song.artist, duration: song.duration, isArtTrack: true)
            let source = YouTubeMediaView(
                candidate: .youtube(audio, kind: .songVideo), videoID: id, start: start, loops: false, plan: SongClip.hearingPlan,
                frame: media.bounds, playsWhenCovered: true, hearsSound: true
            )
            media.addSubview(source)
            defer { source.tearDown(); source.removeFromSuperview() }
            source.setPlaying(true)
            while !source.isReady, !source.hasFailed, Date().timeIntervalSince(started) < 40 {
                try await Task.sleep(for: .milliseconds(100))
            }
            guard source.isReady else { throw SmokeFailure("Song embed unavailable") }
            let began = Date()
            let snapshot = NowPlayingSnapshot(
                track: Track(id: id, source: .youtubeMusic, title: song.title, artist: song.artist, duration: song.duration),
                elapsedTime: start, playbackRate: 1, timestamp: began
            )
            let result = await SongClipTiming.correlate(
                fetch: { _, from, seconds in await source.sound(from: from, seconds: seconds) },
                snapshot: snapshot, songAt: start, songDuration: song.duration, videoDuration: video.duration,
                allowed: allowed, player: { media }, onLikely: { _ in }
            )
            guard let match = result.match, match.isConfident else { throw SmokeFailure("No confident audio match: \(about)") }
            let matched = Date()
            let map = SongClipMap(audio: match, songDuration: song.duration, videoDuration: video.duration)
            guard let anchor = await sample(source) else { throw SmokeFailure("No song clock") }
            let sampled = Date()
            await media.primeClock { (map.videoPosition(song: anchor + Date().timeIntervalSince(sampled)), 1) }
            let ready = Date()
            let before = media.corrections
            var stable = 0
            while Date().timeIntervalSince(matched) < 6 {
                async let position = sample(source)
                async let picture = sample(media)
                if let songTime = await position, let time = await picture, media.sampledRate != nil {
                    let target = map.videoPosition(song: songTime)
                    media.follow(time: time, target: target, duration: media.duration, rate: 1, now: Date())
                    stable = abs(time - target) <= VideoSync.frameTolerance ? stable + 1 : 0
                    if stable >= 3 {
                        return about + String(
                            format: "; offset %+.3f s, match %.0f ms from ready, primed in %.0f ms, drift %+.0f ms, %d visible corrections",
                            match.offset, matched.timeIntervalSince(began) * 1000, ready.timeIntervalSince(matched) * 1000,
                            (time - target) * 1000, media.corrections - before
                        )
                    }
                }
                try await Task.sleep(for: .seconds(VideoSync.clockInterval))
            }
            throw SmokeFailure("Video did not settle after audio match at \(match.offset)")
        }

        let query = LyricsQuery(title: song.title, artist: song.artist, duration: song.duration > 0 ? song.duration : nil)
        let lookup = await LyricsChain.standard(http: fetcher).fetch(query)
        guard case .synced(let lyrics) = lookup.response.result, lyrics.lines.count >= LyricShiftEstimator.minimumLines else {
            throw SmokeFailure("\(about); no timed lyrics for the song")
        }
        // Check both caption alignment (straight from the embed) and muted PCM
        // capture so live verification exercises the whole clip stack.
        let captionWords = await media.captions() ?? []
        let captionMatch: SongClipCaptionMatch.Match? = captionWords.count >= SongClipTiming.fewestWords
            ? SongClipCaptionMatch.match(
                clipWords: captionWords, songWords: [], lines: lyrics.lines,
                clipDuration: video.duration, songDuration: song.duration, songOutro: nil,
                allowed: allowed, lengths: SongClip.possibleLengths(songDuration: song.duration, videoDuration: video.duration)
            )
            : nil

        // Probe muted embed PCM (up to 36 s when AHENK_SONG_PCM is given to
        // verify real audio-to-audio alignment end to end, else one 12 s chunk).
        let songPCMPath = ProcessInfo.processInfo.environment["AHENK_SONG_PCM"]
        let wantedClipChunks = songPCMPath == nil ? 1 : 3
        var clipSamples: [Float] = []
        var clipStart: TimeInterval = 0
        var clipRate: Double = 16_000
        var cursor: TimeInterval = 0
        var chunks = 0
        var misses = 0
        while chunks < wantedClipChunks, misses < 20 {
            switch await media.sound(from: cursor, seconds: 12) {
            case .sound(let held):
                misses = 0
                if clipSamples.isEmpty {
                    clipStart = held.start
                    clipRate = held.sampleRate
                    clipSamples = held.samples
                } else {
                    clipSamples.append(contentsOf: held.samples)
                }
                cursor = held.start + held.seconds
                chunks += 1
            case .notYet, .failed:
                misses += 1
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
        var pcmNote = "pcm unavailable"
        if !clipSamples.isEmpty {
            let rms = sqrt(clipSamples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(clipSamples.count))
            let secs = Double(clipSamples.count) / max(1, clipRate)
            pcmNote = String(format: "pcm %.1fs@%.0fs (rms %.3f)", secs, clipStart, rms)
            if let songPCMPath, let data = try? Data(contentsOf: URL(fileURLWithPath: songPCMPath)) {
                let songAll = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                let mid = (allowed.lowerBound + allowed.upperBound) / 2
                let s0 = max(0, min(clipStart - mid, Double(songAll.count) / clipRate - 36))
                let lo = Int(s0 * clipRate)
                let hi = min(songAll.count, Int((s0 + 36) * clipRate))
                if hi > lo + 16_000 * 8 {
                    let songSlice = Array(songAll[lo..<hi])
                    if let m = AudioClipAligner.align(
                        songSamples: songSlice, songStart: s0, clipSamples: clipSamples, clipStart: clipStart,
                        sampleRate: clipRate, allowedOffsets: allowed
                    ) {
                        pcmNote += String(
                            format: "; audio %+.3fs (score %.2f vs %.2f, split %.0fms, conf=%@)",
                            m.offset, m.score, m.rivalScore, m.splitDisagreement * 1000, m.isConfident ? "yes" : "no"
                        )
                    } else {
                        pcmNote += "; audio nil"
                    }
                }
            }
        }

        pcmNote += try await checkClock(media)
        if let captionMatch, captionMatch.isConfident {
            let offset = abs(captionMatch.offset) < SongClip.smallestOffset ? 0 : captionMatch.offset
            return "\(about); \(lyrics.lines.count) timed lines from \(lookup.response.source); "
                + "captions (\(captionWords.count) words): the song falls \(String(format: "%+.1f", offset)) s into the clip "
                + "(\(captionMatch.lines) lines and \(captionMatch.words) words agree, \(String(format: "%.1f", captionMatch.score)) against \(String(format: "%.1f", captionMatch.rivalScore)), "
                + "sung end \(String(format: "%.1f", captionMatch.sungEnd)) s) in \(String(format: "%.1f", Date().timeIntervalSince(started))) s; \(pcmNote)"
        }

        let tools = WhisperLocator.system.locate(executableOverride: settings.lyrics.whisperExecutablePath, modelOverride: settings.lyrics.whisperModelPath)
        guard let executable = tools.executable, let model = tools.model else { throw SmokeFailure("\(about); whisper or its model is not on this Mac") }

        var likely: (seconds: Double, after: Double)?
        let outcome = await SongClipOffsetFinder.hear({ media }, length: video.duration, lines: lyrics.lines, runner: WhisperRunner(executable: executable, model: model), log: log, within: range) { shift in
            if likely == nil { likely = (shift.seconds, Date().timeIntervalSince(started)) }
        }
        switch outcome {
        case .heard(let shift):
            let offset = SongClip.offset(from: shift)
            return "\(about); \(lyrics.lines.count) timed lines from \(lookup.response.source); the song falls \(String(format: "%+.1f", offset)) s into the clip "
                + "(\(shift.lines) lines and \(shift.words) words agree, \(String(format: "%.1f", shift.score)) against \(String(format: "%.1f", shift.rivalScore))), "
                + "heard in \(String(format: "%.1f", Date().timeIntervalSince(started))) s from the clip's start at \(Int(start)) s (guessed \(String(format: "%+.1f", guess?.offset ?? 0)) s); \(pcmNote)"
                + (likely.map { "; likely \(String(format: "%+.1f", $0.seconds)) s after \(String(format: "%.1f", $0.after)) s" } ?? "")
        case .cannotTell(let reason):
            throw SmokeFailure("\(about); \(reason); \(pcmNote)")
        }
    }

    private static func sample(_ media: YouTubeMediaView) async -> TimeInterval? {
        await withCheckedContinuation { continuation in
            media.position { time, _ in continuation.resume(returning: time) }
        }
    }

    /// Test the live muted decoder against a synthetic 1x reference: minor
    /// drift converges smoothly via bounded `.setRate` micro-slew into the
    /// bridge deadband with zero hard seeks, while a large discontinuity snaps.
    private static func checkClock(_ media: YouTubeMediaView) async throws -> String {
        defer { media.track(rate: 1) }
        var notes: [String] = []
        // 1. Minor drift converges via micro-slew with zero hard seeks.
        for drift in [0.22, -0.28] {
            guard let start = await sample(media), media.sampledRate != nil else {
                throw SmokeFailure("No direct video clock")
            }
            let began = Date()
            let reference = start - drift
            let before = media.corrections
            var time = start
            var stable = 0
            media.resetSync()
            while Date().timeIntervalSince(began) < 10 {
                let now = Date()
                media.follow(
                    time: time, target: reference + now.timeIntervalSince(began),
                    duration: media.duration, rate: 1, now: now, source: .bridge
                )
                try await Task.sleep(for: .seconds(VideoSync.clockInterval))
                guard let next = await sample(media), media.sampledRate != nil else { stable = 0; continue }
                time = next
                let elapsed = Date().timeIntervalSince(began)
                let error = time - (reference + elapsed)
                stable = abs(error) <= 0.08 ? stable + 1 : 0
                if stable >= 3 {
                    guard media.corrections == before else {
                        throw SmokeFailure("Minor drift \(drift) s triggered a hard seek instead of micro-slew")
                    }
                    notes.append(String(format: "slew %+.0f to %+.0f ms in %.1f s", drift * 1000, error * 1000, elapsed))
                    break
                }
            }
            guard stable >= 3 else { throw SmokeFailure("Live clock did not slew-settle for drift \(drift) s") }
        }
        // 2. Explicit discontinuity snaps via hard seek.
        if let start = await sample(media), media.sampledRate != nil {
            let before = media.corrections
            let target = max(1, start + 6)
            media.resetSync()
            let command = media.follow(
                time: start, target: target, duration: media.duration,
                rate: 1, now: Date(), source: .bridge, discontinuity: true
            )
            guard case .seek = command, media.corrections == before + 1 else {
                throw SmokeFailure("Discontinuity did not trigger a hard seek")
            }
            notes.append("discontinuity seek ok")
        }
        return "; synthetic drift on live video: " + notes.joined(separator: ", ")
    }
}
