import Foundation
import Testing
@testable import AhenkKit

@Suite("Audio-to-audio clip alignment")
struct AudioClipAlignerTests {
    private static let sampleRate = 16_000.0

    /// Deterministic xorshift64* PRNG so tests never depend on platform randomness.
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

    /// Synthesizes a multi-band musical signal (bass, evolving chords, melody,
    /// and irregular percussive/consonant transients) spanning 80 Hz – 7 kHz.
    private func makeMusic(seconds: Double, seed: UInt64, rate: Double = AudioClipAlignerTests.sampleRate) -> [Float] {
        let count = Int((seconds * rate).rounded())
        var out = [Float](repeating: 0, count: count)
        var rng = DeterministicRNG(state: seed == 0 ? 1 : seed)

        // Generate note/transient events with non-uniform musical phrasing.
        struct Event {
            var start: Int
            var length: Int
            var freq: Double
            var amp: Double
            var decay: Double
            var noise: Double
        }

        let scale = [110.0, 123.47, 130.81, 146.83, 164.81, 174.61, 196.0, 220.0, 261.63, 293.66, 329.63, 392.0, 440.0, 523.25, 659.25]
        var events: [Event] = []
        var cursor = 0.08
        while cursor < seconds - 0.15 {
            let step = 0.14 + rng.nextUnit() * 0.42
            let baseFreq = scale[Int(rng.nextUnit() * Double(scale.count)) % scale.count]
            let lengthSec = 0.12 + rng.nextUnit() * 0.45
            events.append(Event(
                start: Int(cursor * rate),
                length: min(count - Int(cursor * rate), Int(lengthSec * rate)),
                freq: baseFreq,
                amp: 0.12 + rng.nextUnit() * 0.18,
                decay: 4.0 + rng.nextUnit() * 14.0,
                noise: rng.nextUnit() < 0.45 ? (0.08 + rng.nextUnit() * 0.14) : 0
            ))
            cursor += step
        }

        for event in events where event.length > 0 {
            let twoPi = 2.0 * Double.pi
            let f1 = event.freq
            let f2 = min(rate * 0.45, f1 * 2.0)
            let f3 = min(rate * 0.45, f1 * 3.01)
            let f4 = min(rate * 0.45, f1 * 5.02)
            for idx in 0..<event.length {
                let pos = event.start + idx
                if pos >= count { break }
                let t = Double(idx) / rate
                let attack = min(1.0, t / 0.008)
                let env = attack * exp(-t * event.decay)
                let tonal = sin(twoPi * f1 * t)
                    + 0.65 * sin(twoPi * f2 * t)
                    + 0.40 * sin(twoPi * f3 * t)
                    + 0.25 * sin(twoPi * f4 * t)
                let transient = event.noise * exp(-t * 45.0) * Double(rng.nextSigned())
                out[pos] += Float(event.amp * env * tonal + transient)
            }
        }
        return out
    }

    /// Simulates YouTube MV re-encoding / mastering differences: gain change,
    /// single-pole high-pass + low-pass tilt, and additive noise.
    private func distort(_ input: [Float], gain: Float = 0.25, noiseAmp: Float = 0.015, seed: UInt64 = 999) -> [Float] {
        var rng = DeterministicRNG(state: seed)
        var out = [Float](repeating: 0, count: input.count)
        var hpPrevIn: Float = 0
        var hpPrevOut: Float = 0
        var lpPrev: Float = 0
        let hpAlpha: Float = 0.94
        let lpAlpha: Float = 0.65
        for index in input.indices {
            let x = input[index] * gain
            // High-pass then gentle low-pass (introduces both EQ tilt and phase shift).
            let hp = hpAlpha * (hpPrevOut + x - hpPrevIn)
            hpPrevIn = x
            hpPrevOut = hp
            let lp = lpPrev + lpAlpha * (hp - lpPrev)
            lpPrev = lp
            out[index] = lp + noiseAmp * rng.nextSigned()
        }
        return out
    }

    /// Builds a clip where the song begins at `offset` seconds into the clip
    /// (`videoTime = songTime + offset`), padded with unrelated intro/outro music.
    private func makeClip(
        from song: [Float],
        offset: Double,
        clipDuration: Double,
        introSeed: UInt64 = 777,
        outroSeed: UInt64 = 888,
        distortClip: Bool = true
    ) -> [Float] {
        let rate = Self.sampleRate
        let count = Int((clipDuration * rate).rounded())
        var clip = makeMusic(seconds: clipDuration, seed: introSeed)
        let outro = makeMusic(seconds: clipDuration, seed: outroSeed)
        let shiftSamples = Int((offset * rate).rounded())
        let body = distortClip ? distort(song) : song

        for clipIndex in 0..<count {
            let songIndex = clipIndex - shiftSamples
            if songIndex >= 0, songIndex < body.count {
                clip[clipIndex] = body[songIndex]
            } else if songIndex >= body.count {
                clip[clipIndex] = outro[clipIndex] * 0.5
            } else {
                clip[clipIndex] *= 0.4
            }
        }
        return clip
    }

    @Test("Three waveform windows recover a delay between spectral frames")
    func waveformPrecision() throws {
        let song = makeMusic(seconds: 12, seed: 723)
        let offset = 0.137375
        let clip = makeClip(from: song, offset: offset, clipDuration: 16, distortClip: false)
        let match = try #require(AudioClipAligner.align(
            songSamples: song, songStart: 0, clipSamples: clip, clipStart: 0,
            sampleRate: Self.sampleRate, allowedOffsets: -4...10
        ))
        #expect(match.isConfident)
        #expect(abs(match.offset - offset) < 1 / Self.sampleRate)
    }

    @Test("Sub-second leads and lags survive audio matching and video mapping", arguments: [-0.352, 0.288, 2.928])
    func preciseMapping(offset: Double) throws {
        let song = makeMusic(seconds: 12, seed: 101)
        let clip = makeClip(from: song, offset: offset, clipDuration: 16)
        let match = try #require(AudioClipAligner.align(
            songSamples: song, songStart: 0, clipSamples: clip, clipStart: 0,
            sampleRate: Self.sampleRate, allowedOffsets: -4...29
        ))
        try #require(match.isConfident)
        let map = SongClipMap(audio: match, songDuration: 199, videoDuration: 224)
        #expect(abs(map.videoPosition(song: 20) - (20 + offset)) < 0.025)
        #expect(map.sharedEndSong == 199)
    }

    @Test("Recovers +3.3 s intro offset within 25 ms under gain, EQ tilt, and noise")
    func introThreePointThreeSeconds() throws {
        let song = makeMusic(seconds: 18, seed: 101)
        let clip = makeClip(from: song, offset: 3.3, clipDuration: 26)
        let match = try #require(AudioClipAligner.align(
            songSamples: song, songStart: 0, clipSamples: clip, clipStart: 0,
            sampleRate: Self.sampleRate, allowedOffsets: -4...29
        ))
        #expect(abs(match.offset - 3.3) <= 0.025, "expected +3.3 s, got \(match.offset)")
        #expect(match.isConfident && match.isLikely)
        #expect(match.splitDisagreement <= 0.08)
        #expect(match.score > match.rivalScore * 1.35)
    }

    @Test("Recovers +25.0 s intro offset within 25 ms with non-zero window starts")
    func introTwentyFiveSeconds() throws {
        let fullSong = makeMusic(seconds: 24, seed: 202)
        let fullClip = makeClip(from: fullSong, offset: 25.0, clipDuration: 52)
        // Extract song from 2..18 s and clip from 20..46 s.
        let songStart = 2.0
        let clipStart = 20.0
        let songSlice = Array(fullSong[Int(songStart * Self.sampleRate)..<Int(18.0 * Self.sampleRate)])
        let clipSlice = Array(fullClip[Int(clipStart * Self.sampleRate)..<Int(46.0 * Self.sampleRate)])

        let match = try #require(AudioClipAligner.align(
            songSamples: songSlice, songStart: songStart, clipSamples: clipSlice, clipStart: clipStart,
            sampleRate: Self.sampleRate, allowedOffsets: -4...32
        ))
        #expect(abs(match.offset - 25.0) <= 0.025, "expected +25.0 s, got \(match.offset)")
        #expect(match.isConfident && match.isLikely)
        #expect(match.splitDisagreement <= 0.08)
    }

    @Test("Recovers 0.0 s and -2.5 s offsets within 25 ms")
    func zeroAndNegativeOffsets() throws {
        let song = makeMusic(seconds: 18, seed: 303)

        let zeroClip = makeClip(from: song, offset: 0.0, clipDuration: 20)
        let zeroMatch = try #require(AudioClipAligner.align(
            songSamples: song, songStart: 0, clipSamples: zeroClip, clipStart: 0,
            sampleRate: Self.sampleRate, allowedOffsets: -4...10
        ))
        #expect(abs(zeroMatch.offset) <= 0.025, "expected 0.0 s, got \(zeroMatch.offset)")
        #expect(zeroMatch.isConfident)

        let negClip = makeClip(from: song, offset: -2.5, clipDuration: 18)
        let negMatch = try #require(AudioClipAligner.align(
            songSamples: song, songStart: 0, clipSamples: negClip, clipStart: 0,
            sampleRate: Self.sampleRate, allowedOffsets: -4...10
        ))
        #expect(abs(negMatch.offset - (-2.5)) <= 0.025, "expected -2.5 s, got \(negMatch.offset)")
        #expect(negMatch.isConfident)
    }

    @Test("Repeated chorus: rejects pure identical repeat, locks once a unique verse breaks ambiguity")
    func repeatedChorusTrap() throws {
        let chorus = makeMusic(seconds: 10, seed: 404)
        // Pure ambiguity: 10 s chorus vs clip containing two identical back-to-back copies.
        let ambiguousClip = makeMusic(seconds: 3, seed: 405).map { $0 * 0.2 } + chorus + chorus + makeMusic(seconds: 3, seed: 406).map { $0 * 0.2 }
        if let ambiguous = AudioClipAligner.align(
            songSamples: chorus, songStart: 0, clipSamples: ambiguousClip, clipStart: 0,
            sampleRate: Self.sampleRate, allowedOffsets: -4...20
        ) {
            #expect(!ambiguous.isConfident, "pure identical repeat must not claim confidence (score=\(ambiguous.score), rival=\(ambiguous.rivalScore))")
        }

        // Disambiguated: chorus + unique 6 s verse vs intro (3.3 s) + chorus + chorus + verse.
        let verse = makeMusic(seconds: 6, seed: 407)
        let songWithVerse = chorus + verse
        let introPad = makeMusic(seconds: 3.3, seed: 408).map { $0 * 0.25 }
        let fullClip = introPad + distort(chorus + chorus + verse, gain: 0.4, noiseAmp: 0.01)
        // True alignment of `chorus + verse` lies at `3.3 + 10.0 = 13.3 s`.
        let resolved = try #require(AudioClipAligner.align(
            songSamples: songWithVerse, songStart: 0, clipSamples: fullClip, clipStart: 0,
            sampleRate: Self.sampleRate, allowedOffsets: -4...20
        ))
        #expect(abs(resolved.offset - 13.3) <= 0.025, "expected +13.3 s, got \(resolved.offset)")
        #expect(resolved.isConfident)
    }

    @Test("Mid-video scene cut triggers split-half disagreement and refuses confidence")
    func midVideoSceneCut() {
        let song = makeMusic(seconds: 16, seed: 505)
        let half = song.count / 2
        let intro = makeMusic(seconds: 3.0, seed: 506).map { $0 * 0.2 }
        let scene = makeMusic(seconds: 5.0, seed: 507).map { $0 * 0.2 }
        // First 8 s sits at +3.0 s; second 8 s jumps to +8.0 s after a 5 s scene.
        let clip = intro + distort(Array(song[..<half])) + scene + distort(Array(song[half...]))
        if let match = AudioClipAligner.align(
            songSamples: song, songStart: 0, clipSamples: clip, clipStart: 0,
            sampleRate: Self.sampleRate, allowedOffsets: -4...15
        ) {
            #expect(match.splitDisagreement > 1.0)
            #expect(!match.isConfident)
        }
    }

    @Test("Unrelated audio is never reported as confident")
    func unrelatedAudio() {
        let song = makeMusic(seconds: 16, seed: 601)
        let other = makeMusic(seconds: 22, seed: 909)
        if let match = AudioClipAligner.align(
            songSamples: song, songStart: 0, clipSamples: other, clipStart: 0,
            sampleRate: Self.sampleRate, allowedOffsets: -4...12
        ) {
            #expect(!match.isConfident, "unrelated music must not pass confidence (score=\(match.score), rival=\(match.rivalScore), split=\(match.splitDisagreement))")
        }
    }

    @Test("Silence, near-silence, too-short audio, and impossible offset ranges return nil")
    func edgeCases() {
        let song = makeMusic(seconds: 12, seed: 701)
        let silence = [Float](repeating: 0, count: Int(12 * Self.sampleRate))
        let tiny = song.map { $0 * 1e-6 }
        let short = makeMusic(seconds: 2.5, seed: 702)

        #expect(AudioClipAligner.align(songSamples: silence, songStart: 0, clipSamples: song, clipStart: 0, sampleRate: Self.sampleRate, allowedOffsets: -4...4) == nil)
        #expect(AudioClipAligner.align(songSamples: song, songStart: 0, clipSamples: tiny, clipStart: 0, sampleRate: Self.sampleRate, allowedOffsets: -4...4) == nil)
        #expect(AudioClipAligner.align(songSamples: short, songStart: 0, clipSamples: song, clipStart: 0, sampleRate: Self.sampleRate, allowedOffsets: -4...4) == nil)
        // Allowed offsets leave less than 4 s of overlap.
        #expect(AudioClipAligner.align(songSamples: song, songStart: 0, clipSamples: song, clipStart: 0, sampleRate: Self.sampleRate, allowedOffsets: 9.5...12.0) == nil)
    }

    @Test("TEXAS 106 s song vs 202 s video recovers +44.46 s offset over full bidirectional range")
    func texasLongIntro() throws {
        let song = makeMusic(seconds: 16, seed: 801)
        let offset = 44.46
        let clip = makeClip(from: song, offset: offset, clipDuration: 68)
        let allowed = try #require(SongClip.possibleOffsets(songDuration: 106, videoDuration: 202))
        #expect(allowed.contains(offset))
        let match = try #require(AudioClipAligner.align(
            songSamples: song, songStart: 0, clipSamples: clip, clipStart: 0,
            sampleRate: Self.sampleRate, allowedOffsets: allowed
        ))
        #expect(match.isConfident)
        #expect(abs(match.offset - offset) <= 0.025, "expected +44.46 s, got \(match.offset)")
        let map = SongClipMap(audio: match, songDuration: 106, videoDuration: 202)
        #expect(map.isVerified && !map.needsDelayedReveal)
        #expect(abs(map.videoPosition(song: 10) - (10 + offset)) <= 0.025)
    }

    @Test("Intro-cut edit at -10.0 s aligns cleanly beyond the old -4 s floor")
    func negativeTenSecondEdit() throws {
        let song = makeMusic(seconds: 24, seed: 802)
        let offset = -10.0
        let clip = makeClip(from: song, offset: offset, clipDuration: 20)
        let allowed = try #require(SongClip.possibleOffsets(songDuration: 186, videoDuration: 150))
        #expect(allowed.contains(offset))
        let match = try #require(AudioClipAligner.align(
            songSamples: song, songStart: 0, clipSamples: clip, clipStart: 0,
            sampleRate: Self.sampleRate, allowedOffsets: allowed
        ))
        #expect(match.isConfident)
        #expect(abs(match.offset - offset) <= 0.025, "expected -10.0 s, got \(match.offset)")
    }

    @Test("Incremental 4 s overlap aligns fast without waiting for 12 s")
    func shortFourSecondOverlap() throws {
        let song = makeMusic(seconds: 4.5, seed: 803)
        let clip = makeClip(from: song, offset: 6.2, clipDuration: 14)
        let match = try #require(AudioClipAligner.align(
            songSamples: song, songStart: 0, clipSamples: clip, clipStart: 0,
            sampleRate: Self.sampleRate, allowedOffsets: -4...10
        ))
        #expect(match.isConfident)
        #expect(abs(match.offset - 6.2) <= 0.025, "expected +6.2 s, got \(match.offset)")
    }

    @Test("Repetitive 0.8 s pattern triggers rival peak within 1.5 s and refuses false confidence")
    func shortRepetitivePatternRejected() {
        let bar = makeMusic(seconds: 0.8, seed: 804)
        let song = Array((0..<8).flatMap { _ in bar })
        let clip = Array((0..<12).flatMap { _ in bar })
        if let match = AudioClipAligner.align(
            songSamples: song, songStart: 0, clipSamples: clip, clipStart: 0,
            sampleRate: Self.sampleRate, allowedOffsets: -2...4
        ) {
            #expect(match.rivalScore > 0.5, "0.8 s beat alias inside 1.5 s must be detected as a rival")
            #expect(!match.isConfident, "repetitive pattern must not claim confidence")
        }
    }

    @Test("Non-1x wall-clock playback rate aligns accurately")
    func varispeedPlaybackRate() throws {
        let song = makeMusic(seconds: 16, seed: 805)
        let offset = 3.5
        let clip = makeClip(from: song, offset: offset, clipDuration: 24)
        let rate = 1.25
        // Simulate wall-clock capture of song played at 1.25x speed.
        let capturedCount = Int(Double(song.count) / rate)
        let captured: [Float] = (0..<capturedCount).map { idx in
            let x = Double(idx) * rate
            let i = min(Int(x), song.count - 1)
            let next = min(i + 1, song.count - 1)
            return song[i] + Float(x - Double(i)) * (song[next] - song[i])
        }
        let match = try #require(AudioClipAligner.align(
            songSamples: captured, songStart: 0, clipSamples: clip, clipStart: 0,
            sampleRate: Self.sampleRate, allowedOffsets: -4...12, songPlaybackRate: rate
        ))
        #expect(match.isConfident)
        #expect(abs(match.offset - offset) <= 0.035, "expected +3.5 s at 1.25x, got \(match.offset)")
    }

    @Test("Acoustic refinement measures the residual in the active segment and preserves cuts")
    func narrowRefinement() throws {
        let map = try #require(SongClipMap(segments: [
            .init(video: 1.02, song: 0, duration: 30),
            .init(video: 40, song: 30, duration: 60)
        ]))
        let pcm = makeMusic(seconds: 8, seed: 177)
        let song = HeldSound(start: 40, sampleRate: Self.sampleRate, samples: pcm)
        // At song time 40 the site map predicts video time 50.
        let clip = HeldSound(start: 48, sampleRate: Self.sampleRate, samples: makeClip(
            from: pcm, offset: 2.346, clipDuration: 12, distortClip: false
        ))
        let refined = try #require(AudioClipAligner.refine(map, song: song, clip: clip))
        #expect(refined.isVerified && refined.segments.count == 2)
        #expect(abs(refined.videoPosition(song: 1) - 2.366) < 0.001)
        #expect(abs(refined.videoPosition(song: 40) - 50.346) < 0.001)
        #expect(refined.sharedEndSong == map.sharedEndSong)
        #expect(AudioClipAligner.refine(refined, song: song, clip: clip) == nil)
        #expect(map.shifted(by: 0.08) == nil && map.shifted(by: -2.001) == nil)
        #expect(map.shifted(by: -2)?.videoPosition(song: 40) == 48)
        let crossesCut = HeldSound(start: 26, sampleRate: Self.sampleRate, samples: pcm)
        #expect(AudioClipAligner.refine(map, song: crossesCut, clip: clip) == nil)
    }
}
