import AhenkKit
import AppKit

/// The song's clip, live and away from whatever plays on this Mac
/// (`--smoke --smoke-only clipLive --wallpaper-song "Title|Artist|seconds"`):
/// asks YouTube for the song's official video and the lyric catalogs for
/// its timed lyrics, plays the clip silent in a window nobody sees, reads
/// its sound and says where the song falls in it. Needs the network and
/// whisper on this Mac; nothing is kept.
@MainActor
enum SongClipCheck {
    static func runLive(song: (title: String, artist: String, duration: Double), settings: AppSettings) async throws -> String {
        let log = AhenkLogger(category: "smoke")
        let fetcher = URLSessionFetcher(timeout: 12)
        let cache = CatalogCache(directory: nil)
        let matcher = YouTubeMusicMatcher(fetcher: fetcher, region: { "US" }, cache: cache)
        let filed = await matcher.match(title: song.title, artist: song.artist, duration: song.duration > 0 ? song.duration : nil)
        guard let found = SongClip.clip(from: filed, songDuration: song.duration) else {
            throw SmokeFailure("YouTube files no official video for the song (\(filed.map { "\($0.kind.rawValue) \u{201C}\($0.title)\u{201D}" } ?? "nothing found"))")
        }
        let video = found.video
        let about = "clip \u{201C}\(video.title)\u{201D} (\(video.id), \(Int(video.duration ?? 0)) s against the song's \(Int(song.duration)) s)"

        let query = LyricsQuery(title: song.title, artist: song.artist, duration: song.duration > 0 ? song.duration : nil)
        let lookup = await LyricsChain.standard(http: fetcher).fetch(query)
        guard case .synced(let lyrics) = lookup.response.result, lyrics.lines.count >= LyricShiftEstimator.minimumLines else {
            throw SmokeFailure("\(about); no timed lyrics for the song")
        }
        let tools = WhisperLocator.system.locate(executableOverride: settings.lyrics.whisperExecutablePath, modelOverride: settings.lyrics.whisperModelPath)
        guard let executable = tools.executable, let model = tools.model else { throw SmokeFailure("\(about); whisper or its model is not on this Mac") }

        let size = CGSize(width: 302, height: 170)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0.01
        // As the wallpaper does it: the clip starts at the song's likely
        // place in it (here for a song that is 20 s in).
        let guess = SongClip.guess(songDuration: song.duration, videoDuration: video.duration)
        let start = guess?.videoPosition(song: 20) ?? 20
        let media = YouTubeMediaView(
            candidate: .youtube(video, kind: .songVideo), videoID: video.id, start: start, loops: false, plan: SongClip.hearingPlan,
            frame: NSRect(origin: .zero, size: size), playsWhenCovered: true, hearsSound: true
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

        let range = SongClip.possibleOffsets(songDuration: song.duration, videoDuration: video.duration)
        let allowed = range ?? (-4...60)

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

        if let captionMatch, captionMatch.isConfident {
            let offset = abs(captionMatch.offset) < SongClip.smallestOffset ? 0 : captionMatch.offset
            return "\(about); \(lyrics.lines.count) timed lines from \(lookup.response.source); "
                + "captions (\(captionWords.count) words): the song falls \(String(format: "%+.1f", offset)) s into the clip "
                + "(\(captionMatch.lines) lines and \(captionMatch.words) words agree, \(String(format: "%.1f", captionMatch.score)) against \(String(format: "%.1f", captionMatch.rivalScore)), "
                + "sung end \(String(format: "%.1f", captionMatch.sungEnd)) s) in \(String(format: "%.1f", Date().timeIntervalSince(started))) s; \(pcmNote)"
        }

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
}
