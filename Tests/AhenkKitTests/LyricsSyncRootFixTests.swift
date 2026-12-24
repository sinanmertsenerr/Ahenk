import Foundation
import Testing
@testable import AhenkKit

@Suite("Audible clock and recording-specific lyric timing")
struct LyricsSyncRootFixTests {
    private let video = "testVideo01"
    private let album = "testAlbum01"

    private func track(_ id: String, duration: Double = 100) -> Track {
        Track(id: id, source: .youtubeMusic, title: "Paper Lanterns", artist: "The Tin Orchard", duration: duration)
    }

    @Test("Hardware and effects latency follow the playback rate", arguments: [0.027, 0.15, 0.30], [0.75, 1, 1.5])
    func audiblePosition(latency: Double, rate: Double) {
        let anchor = Date(timeIntervalSince1970: 100)
        let snapshot = NowPlayingSnapshot(track: track(video), elapsedTime: 10, playbackRate: rate, timestamp: anchor)
        let delay = AudibleClock.totalDelay(effectsDelay: 0.08, outputLatency: latency, playbackRate: rate)
        #expect(abs(delay - (0.08 + latency) * rate) < 1e-9)
        let position = AudibleClock.position(for: snapshot, at: anchor.addingTimeInterval(2), effectsDelay: 0.08, outputLatency: latency)
        #expect(abs(position - (10 + 2 * rate - delay)) < 1e-9)
        #expect(AudibleClock.position(for: snapshot, at: anchor.addingTimeInterval(-30), effectsDelay: 0, outputLatency: latency) == 0)
        #expect(AudibleClock.position(for: snapshot, at: anchor.addingTimeInterval(200), effectsDelay: 0, outputLatency: latency) == 100)
    }

    @Test("A pause keeps a stable route delay and an unknown duration stays open-ended")
    func pausedClock() {
        let anchor = Date(timeIntervalSince1970: 20)
        let snapshot = NowPlayingSnapshot(track: track(video, duration: 0), elapsedTime: 9, playbackRate: 0, timestamp: anchor)
        let position = AudibleClock.position(for: snapshot, at: anchor.addingTimeInterval(30), effectsDelay: 0.2, outputLatency: 0.3)
        #expect(position == 8.5)
        #expect(AudibleClock.totalDelay(effectsDelay: .nan, outputLatency: -0.02, playbackRate: 1) == 0)
    }

    @Test("Low Life startup interruptions leave four measurements and retries are bounded")
    func budget() {
        var sync = LyricsSyncSession(key: video, fingerprint: "catalog")
        for _ in 0..<2 {
            sync.beginWindow()
            sync.abortWindow()
        }
        #expect(sync.abortedAttempts == 2 && sync.completedMeasurements == 0)
        let rejected = LyricOffsetEstimator.Diagnostics(stage: .flatNovelty, leadSeconds: 0, prominence: 0, zScore: 0)
        for index in 0..<4 {
            sync.beginWindow()
            #expect(!sync.isFinished && sync.completedMeasurements == index)
            sync.add(rejected)
        }
        #expect(sync.isFinished && sync.completedMeasurements == 4 && sync.abortedAttempts == 2)
        sync.add(rejected)
        #expect(sync.windows.count == 4)

        var flapping = LyricsSyncSession(key: video, fingerprint: "unstable")
        for _ in 0..<LyricsSyncSession.maximumAbortedAttempts {
            #expect(!flapping.isFinished)
            flapping.beginWindow()
            flapping.abortWindow()
        }
        #expect(flapping.isFinished && flapping.abortedAttempts == 12 && flapping.completedMeasurements == 0)
    }

    @Test("The pump preserves the first host timestamp, including split buffers and backlogged callbacks")
    func timestamps() {
        let pipeline = AudioAnalysisPipeline(store: AudioFeatureStore())
        let tap = AudioAnalysisPipeline.TapInput(ring: AudioRingBuffer(capacity: 16_384))
        pipeline.configure(sampleRate: 48_000, tap: tap)
        pipeline.setGate(open: true, at: 1)
        let capture = LyricsSyncCapture(seconds: 0.2) { _ in }
        pipeline.lyricsCapture = capture
        let chunk = [Float](repeating: 0.25, count: 4_800)
        tap.writer.write(chunk, count: chunk.count, hostTime: 34.25)
        tap.writer.write(chunk, count: chunk.count, hostTime: 34.35)
        pipeline.pump(now: 36)
        #expect(capture.startHostTime == 34.25 && capture.isFinished && !capture.hasDiscontinuity)
        #expect(capture.samples.count == 3_200 && pipeline.lyricsCapture == nil)
    }

    @Test("A timestamp gap or reversal inside a single pump invalidates the capture immediately", arguments: [10.04, 9.99])
    func discontinuity(second: Double) {
        let pipeline = AudioAnalysisPipeline(store: AudioFeatureStore())
        let tap = AudioAnalysisPipeline.TapInput(ring: AudioRingBuffer(capacity: 1_024))
        pipeline.configure(sampleRate: 48_000, tap: tap)
        pipeline.setGate(open: true, at: 0)
        let capture = LyricsSyncCapture(seconds: 10) { _ in }
        pipeline.lyricsCapture = capture
        let chunk = [Float](repeating: 0.25, count: 480)
        tap.writer.write(chunk, count: chunk.count, hostTime: 10)
        tap.writer.write(chunk, count: chunk.count, hostTime: second)
        pipeline.pump(now: 11)
        #expect(capture.hasDiscontinuity && capture.isFinished && capture.samples.isEmpty)
        #expect(pipeline.lyricsCapture == nil)
    }

    @Test("Estimated callback jitter is tolerated while real gaps and sample-rate changes break continuity")
    func estimatedTimestamp() {
        let pipeline = AudioAnalysisPipeline(store: AudioFeatureStore())
        let tap = AudioAnalysisPipeline.TapInput(ring: AudioRingBuffer(capacity: 16_384))
        pipeline.configure(sampleRate: 48_000, tap: tap)
        pipeline.setGate(open: true, at: 0)
        let capture = LyricsSyncCapture(seconds: 0.06) { _ in }
        pipeline.lyricsCapture = capture
        let chunk = [Float](repeating: 0.1, count: 480)
        // Contiguous 10 ms callbacks with ±20 ms scheduling jitter finish cleanly.
        let jitters = [0.0, 0.020, -0.015, 0.025, 0.0, -0.010]
        for (index, jitter) in jitters.enumerated() {
            tap.writer.write(chunk, count: 480, hostTime: 10 + Double(index) * 0.01 + jitter, estimated: true)
        }
        pipeline.pump(now: 11)
        #expect(capture.isFinished && !capture.hasDiscontinuity && capture.startHostTime == 10)
        #expect(capture.samples.count == 960)

        // Repeated sub-threshold real gaps accumulate and are caught.
        let drifting = LyricsSyncCapture(seconds: 2) { _ in }
        pipeline.lyricsCapture = drifting
        tap.writer.write(chunk, count: 480, hostTime: 20.000, estimated: true)
        tap.writer.write(chunk, count: 480, hostTime: 20.040, estimated: true)
        tap.writer.write(chunk, count: 480, hostTime: 20.080, estimated: true)
        pipeline.pump(now: 21)
        #expect(drifting.isFinished && drifting.hasDiscontinuity && drifting.samples.isEmpty)

        // A single large gap under estimated timestamps is caught immediately.
        let singleGap = LyricsSyncCapture(seconds: 2) { _ in }
        pipeline.lyricsCapture = singleGap
        tap.writer.write(chunk, count: 480, hostTime: 30.000, estimated: true)
        tap.writer.write(chunk, count: 480, hostTime: 30.070, estimated: true)
        pipeline.pump(now: 31)
        #expect(singleGap.isFinished && singleGap.hasDiscontinuity)

        // Transitioning back to exact timestamps restores strict gap detection,
        // and a sample-rate change always breaks continuity.
        let mixed = LyricsSyncCapture(seconds: 2) { _ in }
        pipeline.lyricsCapture = mixed
        tap.writer.write(chunk, count: 480, hostTime: 40.000, estimated: true)
        tap.writer.write(chunk, count: 480, hostTime: 40.015, estimated: false)
        tap.writer.write(chunk, count: 480, hostTime: 40.025, estimated: false)
        pipeline.pump(now: 41)
        #expect(!mixed.hasDiscontinuity)
        tap.writer.write(chunk, count: 480, hostTime: 40.045, estimated: false)
        pipeline.pump(now: 41.1)
        #expect(mixed.isFinished && mixed.hasDiscontinuity)

        let rateChanged = LyricsSyncCapture(seconds: 2) { _ in }
        chunk.withUnsafeBufferPointer { buffer in
            rateChanged.append(buffer.baseAddress!, count: 480, rate: 48_000, hostTime: 50.0, tolerance: 0.05)
            rateChanged.append(buffer.baseAddress!, count: 480, rate: 44_100, hostTime: 50.01, tolerance: 0.05)
        }
        #expect(rateChanged.isFinished && rateChanged.hasDiscontinuity)
    }

    @Test("Ring overflow and a same-rate tap rebuild each invalidate a window")
    func rebuild() {
        let pipeline = AudioAnalysisPipeline(store: AudioFeatureStore())
        let tap = AudioAnalysisPipeline.TapInput(ring: AudioRingBuffer(capacity: 512))
        pipeline.configure(sampleRate: 48_000, tap: tap)
        pipeline.setGate(open: true, at: 0)
        let chunk = [Float](repeating: 0, count: 480)
        let dropped = LyricsSyncCapture(seconds: 12) { _ in }
        pipeline.lyricsCapture = dropped
        tap.writer.write(chunk, count: 480, hostTime: 10)
        tap.writer.write(chunk, count: 480, hostTime: 10.01)
        pipeline.pump(now: 10.02)
        tap.writer.write(chunk, count: 480, hostTime: 10.01)
        pipeline.pump(now: 10.03)
        #expect(dropped.hasDiscontinuity)
        let rebuilt = LyricsSyncCapture(seconds: 12) { _ in }
        pipeline.lyricsCapture = rebuilt
        pipeline.configure(sampleRate: 48_000, tap: .init(ring: AudioRingBuffer(capacity: 512)))
        #expect(rebuilt.isFinished && rebuilt.hasDiscontinuity && pipeline.lyricsCapture == nil)
    }

    private var lyrics: SyncedLyrics {
        SyncedLyrics(lines: [
            LyricLine(start: 3, end: 10, text: "One", words: [.init(text: "One", start: 4, end: 5)]),
            LyricLine(start: 10, end: 14, text: "Two three", words: [
                .init(text: "Two", start: 10, end: 11), .init(text: "three", start: 12, end: 13)
            ]),
            LyricLine(start: 18, text: "Four"),
        ])
    }

    @Test("Short and long intros shift each catalog line, end and word", arguments: [1.02, 40.4])
    func intro(seconds: Double) throws {
        let clip = BridgeClip(videoID: video, songID: album, songSeconds: 100, direction: .counterpart,
                              songVideoType: "MUSIC_VIDEO_TYPE_ATV", segments: [.init(video: seconds, song: 0, duration: 100)])
        let segments = try #require(VideoLyricsMapping.validatedSegments(for: clip, playingVideoID: video, lyrics: lyrics, videoDuration: 100 + seconds))
        let mapped = VideoLyricsMapping.mapLyrics(lyrics, segments: segments, videoDuration: 100 + seconds)
        #expect(mapped == lyrics.shifted(by: seconds))
    }

    @Test("Reversed music videos require explicit moving-picture evidence and swap the two axes", arguments: ["OMV", "UGC"])
    func reversed(type: String) throws {
        var clip = BridgeClip(videoID: album, songID: video, songSeconds: 115, direction: .counterpart,
                              segments: [.init(video: 0, song: 2, duration: 10), .init(video: 10, song: 25, duration: 90)])
        func segments(_ input: BridgeClip) -> [VideoLyricsMapping.Segment]? {
            VideoLyricsMapping.validatedSegments(for: input, playingVideoID: video, lyrics: lyrics, videoDuration: 115)
        }
        #expect(segments(clip) == nil)
        clip.songVideoType = "MUSIC_VIDEO_TYPE_ATV"
        #expect(segments(clip) == nil)
        clip.songVideoType = "MUSIC_VIDEO_TYPE_\(type)"
        let valid = try #require(segments(clip))
        let mapped = VideoLyricsMapping.mapLyrics(lyrics, segments: valid, videoDuration: 115)
        #expect(mapped.lines.map(\.start) == [5, 25, 33])
        #expect(mapped.lines.map(\.end) == [12, 29, nil])
        #expect(mapped.lines[1].words.map(\.start) == [25, 27])
        #expect(mapped.lines[1].words.map(\.end) == [26, 28])
        clip.songSeconds = 185
        #expect(segments(clip) == nil)
    }

    @Test("A scene inside a phrase maps each word independently and cuts preserve ordering")
    func scene() {
        let mapped = VideoLyricsMapping.mapLyrics(lyrics, segments: [
            .init(video: 2, song: 0, duration: 11), .init(video: 30, song: 11, duration: 10),
        ], videoDuration: 40)
        #expect(mapped.lines[1].start == 12 && mapped.lines[1].end == 33)
        #expect(mapped.lines[1].words.map(\.start) == [12, 31])
        #expect(mapped.lines[1].words.map(\.end) == [13, 32])
        let cut = VideoLyricsMapping.mapLyrics(lyrics, segments: [
            .init(video: 0, song: 0, duration: 8), .init(video: 8, song: 16, duration: 10),
        ], videoDuration: 18)
        #expect(cut.lines.count == 3 && cut.lines.last?.start == 10)
        #expect(cut.lines[1].words[0].start < cut.lines[1].words[1].start)
        #expect(zip(cut.lines, cut.lines.dropFirst()).allSatisfy { $0.start < $1.start && ($0.end ?? $0.start) <= $1.start })
    }

    @Test("A cut at the origin leaves even coincident line and word timings valid")
    func cutAtZero() {
        let result = VideoLyricsMapping.mapLyrics(lyrics, segments: [.init(video: 0, song: 18, duration: 20)], videoDuration: 20)
        #expect(result.lines.count == 3 && result.lines[0].start >= 0)
        #expect(zip(result.lines, result.lines.dropFirst()).allSatisfy { $0.start < $1.start && ($0.end ?? $0.start) <= $1.start })
        for line in result.lines {
            for word in line.words {
                #expect(word.start >= line.start && (word.end ?? 0) > word.start && (word.end ?? 0) <= (line.end ?? 20))
            }
        }
    }

    @Test("Multi-segment cuts collapsing several lines and words to zero preserve strict ordering and valid end bounds")
    func multiSegmentZeroCollapse() {
        let dense = SyncedLyrics(lines: [
            LyricLine(start: 1, end: 4, text: "First line", words: [
                .init(text: "First", start: 1, end: 2), .init(text: "line", start: 3, end: 4),
            ]),
            LyricLine(start: 5, end: 9, text: "Second line", words: [
                .init(text: "Second", start: 5, end: nil), .init(text: "line", start: 7, end: nil),
            ]),
            LyricLine(start: 12, end: 18, text: "Third line"),
            LyricLine(start: 20, end: 20.002, text: "Fourth line", words: [
                .init(text: "Fourth", start: 20, end: 20.001), .init(text: "line", start: 20.001, end: 20.002),
            ]),
            LyricLine(start: 25, end: 35, text: "Fifth line", words: [
                .init(text: "Fifth", start: 25, end: 29), .init(text: "line", start: 30, end: 35),
            ]),
            LyricLine(start: 40, end: 48, text: "Sixth line", words: [
                .init(text: "Sixth", start: 40, end: 43), .init(text: "line", start: 44, end: 48),
            ]),
            LyricLine(start: 55, end: 60, text: "Seventh line"),
        ])
        let segments: [VideoLyricsMapping.Segment] = [
            .init(video: 0, song: 20, duration: 0.002),
            .init(video: 0.002, song: 40, duration: 10),
            .init(video: 10.002, song: 58, duration: 5),
        ]
        let videoDuration = 15.002
        let mapped = VideoLyricsMapping.mapLyrics(dense, segments: segments, videoDuration: videoDuration)
        #expect(mapped.lines.count == dense.lines.count)
        #expect(mapped.lines[0].start >= 0)
        for (index, line) in mapped.lines.enumerated() {
            if let end = line.end {
                #expect(end > line.start && end <= videoDuration)
            }
            if index + 1 < mapped.lines.count {
                let next = mapped.lines[index + 1]
                #expect(line.start < next.start)
                #expect((line.end ?? line.start) <= next.start)
            }
            for (wordIndex, word) in line.words.enumerated() {
                #expect(word.start >= line.start)
                if let wordEnd = word.end {
                    #expect(wordEnd > word.start && wordEnd <= (line.end ?? videoDuration))
                } else if let lineEnd = line.end {
                    #expect(word.start < lineEnd)
                }
                if wordIndex + 1 < line.words.count {
                    let nextWord = line.words[wordIndex + 1]
                    #expect(word.start < nextWord.start)
                    #expect((word.end ?? word.start) <= nextWord.start)
                }
            }
        }
    }

    @Test("Reject unrelated videos, wrong types, implausible catalog spans and overlapping segments")
    func invalidMap() {
        var clip = BridgeClip(videoID: video, songID: album, songSeconds: 100, songVideoType: "MUSIC_VIDEO_TYPE_ATV",
                              segments: [.init(video: 0, song: 0, duration: 100)])
        func rejected(_ input: BridgeClip) -> Bool {
            VideoLyricsMapping.validatedSegments(for: input, playingVideoID: video, lyrics: lyrics, videoDuration: 105) == nil
        }
        clip.videoID = "otherVideo1"
        #expect(rejected(clip))
        clip.videoID = video
        clip.songVideoType = "MUSIC_VIDEO_TYPE_OMV"
        #expect(rejected(clip))
        clip.songVideoType = "MUSIC_VIDEO_TYPE_ATV"
        clip.segments.append(.init(video: 20, song: 5, duration: 10))
        #expect(rejected(clip))
        clip.segments = [.init(video: 0, song: 0, duration: 8)]
        clip.songSeconds = 8
        #expect(rejected(clip))
    }

    @Test("A recording survives duration refinements and gains an ID without sharing video preferences")
    func identity() {
        let initial = LyricsQuery(track: track("meta:paper", duration: 0))
        let audio = LyricsQuery(track: track(album))
        let movie = LyricsQuery(track: track("https://music.youtube.com/watch?v=\(video)"), isMusicVideo: true)
        #expect(initial.canReuseLyrics(for: movie))
        #expect(movie.youtubeVideoID == video && movie.sanitized.cacheKey == movie.cacheKey)
        for seconds in [0, 99.6, 101, 103] {
            let refined = LyricsQuery(track: track(video, duration: seconds), isMusicVideo: true)
            #expect(movie.canReuseLyrics(for: refined) && movie.cacheKey == refined.cacheKey)
        }
        #expect(!movie.canReuseLyrics(for: LyricsQuery(track: track(video, duration: 104), isMusicVideo: true)))
        #expect(!audio.canReuseLyrics(for: movie) && audio.cacheKey != movie.cacheKey)
        let unclassified = LyricsQuery(track: track(video))
        let store = LyricsSongStore(fileURL: nil)
        store.setManualOffset(0.4, for: unclassified.cacheKey)
        store.setManualOffset(0.8, for: audio.cacheKey)
        #expect(store.entry(for: movie.cacheKey) == nil)
    }

    @Test("Controller observation tolerates startup refinements but detects new recordings")
    func handoff() {
        func identity(_ id: String, _ duration: Double, _ kind: SongVideoKind?, source: MusicSource = .youtubeMusic) -> LyricsRecordingIdentity {
            var item = track(id, duration: duration)
            item.source = source
            return LyricsRecordingIdentity(.init(track: item, elapsedTime: 0, playbackRate: 1, timestamp: Date(), songVideoKind: kind))
        }
        var current = identity("meta:paper", 0, nil, source: .otherApp)
        let handoff = current.update(to: identity(video, 0, nil))
        #expect(handoff == .refined)
        let late = current.update(to: identity(video, 0, .officialVideo))
        #expect(late == .refined && current.query.isMusicVideo)
        for seconds in [101.0, 102.5, 104, 0] {
            let change = current.update(to: identity(video, seconds, .officialVideo))
            #expect(change == .unchanged)
        }
        let temporary = current.update(to: identity("meta:paper", 101, nil, source: .otherApp))
        #expect(temporary == .unchanged && current.query.youtubeVideoID == video && current.query.isMusicVideo)
        let drifted = current.update(to: identity(video, 105, .officialVideo))
        #expect(drifted == .replaced)
        let other = current.update(to: identity(album, 105, .artTrack))
        #expect(other == .replaced)
    }

    @Test("Unknown-to-known duration updates refine metadata cache keys and keep ID-backed recordings without losing duration")
    func durationUpdatesAfterUnknown() {
        func identity(_ id: String, _ duration: Double, _ kind: SongVideoKind?, source: MusicSource) -> LyricsRecordingIdentity {
            var item = track(id, duration: duration)
            item.source = source
            return LyricsRecordingIdentity(.init(track: item, elapsedTime: 0, playbackRate: 1, timestamp: Date(), songVideoKind: kind))
        }

        // Metadata-keyed track (Apple Music): gaining its first known length
        // updates cacheKey from "unknown" to "180" via .refined, and a later
        // transient 0 keeps the anchored 180 s length without reloading.
        var metadata = identity("apple:1", 0, nil, source: .appleMusic)
        let unknownKey = metadata.query.cacheKey
        #expect(metadata.update(to: identity("apple:1", 180, nil, source: .appleMusic)) == .refined)
        #expect(metadata.query.duration == 180 && metadata.query.cacheKey != unknownKey)
        #expect(metadata.update(to: identity("apple:1", 0, nil, source: .appleMusic)) == .unchanged)
        #expect(metadata.query.duration == 180)

        // ID-backed track (YouTube): gaining its length keeps the same cacheKey
        // (.unchanged) and a subsequent classification with transient duration 0
        // preserves the known length.
        var yt = identity(video, 0, nil, source: .youtubeMusic)
        #expect(yt.update(to: identity(video, 120, nil, source: .youtubeMusic)) == .unchanged)
        #expect(yt.query.duration == 120)
        #expect(yt.update(to: identity(video, 0, .officialVideo, source: .youtubeMusic)) == .refined)
        #expect(yt.query.isMusicVideo && yt.query.duration == 120)

        // LyricsTimeline reflects the updated duration (removing a spurious outro).
        let short = SyncedLyrics(lines: [LyricLine(start: 96, end: 98, text: "Final line")])
        let openEnded = LyricsTimeline(short, duration: nil)
        let bounded = LyricsTimeline(short, duration: 100)
        #expect(openEnded.gaps.contains { $0.kind == .outro })
        #expect(!bounded.gaps.contains { $0.kind == .outro })
    }

    @Test("Browser lyrics and caption words cannot borrow another upload's identity")
    func site() async throws {
        let provider = BrowserLyricsProvider()
        let query = LyricsQuery(track: track(video), isMusicVideo: true)
        let song = BridgeSong(title: query.title, artist: query.artist, duration: 101, url: "https://youtu.be/\(album)")
        let words = (0..<8).map { BridgeLyricWord(start: Double($0), text: "word") }
        var entry = BridgeSiteLyrics(tabID: 1, site: "youtubeMusic", song: song, lines: [.init(start: 0, text: "One", words: words)])
        provider.store(entry, tabKey: "1")
        entry.heard = true
        provider.store(entry, tabKey: "1")
        #expect(provider.heardWords(for: query) == nil)
        let wrong = try await provider.fetchResponse(query)
        #expect(wrong.result == .notFound && wrong.timingAuthority.allowsAutomaticCorrection)
        entry.song.url = "https://www.youtube.com/watch?v=\(video)&list=other"
        provider.store(entry, tabKey: "1")
        #expect(provider.heardWords(for: query)?.words.count == 8)
        entry.heard = false
        provider.store(entry, tabKey: "1")
        #expect(try await provider.fetchResponse(query).timingAuthority == .canonicalRecording)
        #expect(provider.lookup(LyricsQuery(track: track(album))) != nil)
    }

    @Test("LRCLIB metadata ties follow search order regardless of which timeline is duplicated", arguments: [0.0, 1.5])
    func tiedRows(duplicatedShift: Double) async throws {
        let exact = LyricsFixtures.row(id: 1, synced: LyricsFixtures.shiftedLRC(1.5))
        let first = LyricsFixtures.row(id: 2)
        let copy = LyricsFixtures.row(id: 3, synced: LyricsFixtures.shiftedLRC(duplicatedShift))
        for pool in [[first, exact], [first, copy, exact]] {
            let provider = LRCLIBProvider(http: RouteFetcher([
                ("/api/get", exact, 200), ("/api/search", "[\(pool.joined(separator: ","))]", 200),
            ]))
            #expect(try await provider.fetch(LyricsFixtures.query) == .synced(LRCParser.parse(LyricsFixtures.lrc)))
        }
    }

    @Test("Duplicate uploads count once and the winner keeps its original candidate index")
    func votes() {
        func candidate(_ shift: Double, _ score: Int) -> LyricsConsensus.Candidate {
            let lines = (1...10).map { LyricLine(start: Double($0) * 3 + shift, text: "Line \($0)") }
            return .init(lyrics: SyncedLyrics(lines: lines), score: score)
        }
        let copies = [candidate(2, 10), candidate(2, 11), candidate(2.01, 12), candidate(1.99, 80)]
        #expect(LyricsConsensus.pick(copies + [candidate(0, 1)]) == nil)
        #expect(LyricsConsensus.pick(copies + [candidate(0, 1), candidate(0.1, 3), candidate(0, 8)]) == 6)
    }
}
