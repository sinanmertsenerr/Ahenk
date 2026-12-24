import Accelerate
import Foundation

/// The alignment between the playing song's audio and its music video's audio.
public struct AudioClipMatch: Sendable, Equatable {
    /// `videoTime - songTime` in seconds (positive means clip has an intro before the song starts).
    public let offset: TimeInterval
    /// Normalized multi-band cross-correlation peak score.
    public let score: Double
    /// Best competing peak outside the main spectral lobe (detects repeated-chorus / beat aliasing).
    public let rivalScore: Double
    /// Absolute difference in seconds between first-half and second-half offset estimates.
    public let splitDisagreement: TimeInterval
    /// True when correlation peak, prominence over rival, and split-half agreement all pass.
    public let isConfident: Bool
    /// True when strong enough to guide a provisional lock even before full confidence.
    public let isLikely: Bool

    public init(
        offset: TimeInterval,
        score: Double,
        rivalScore: Double,
        splitDisagreement: TimeInterval,
        isConfident: Bool,
        isLikely: Bool
    ) {
        self.offset = offset
        self.score = score
        self.rivalScore = rivalScore
        self.splitDisagreement = splitDisagreement
        self.isConfident = isConfident
        self.isLikely = isLikely
    }
}

/// Aligns a music video's audio directly against the playing song's audio via
/// phase-invariant multi-band log-spectral-flux cross-correlation (`vDSP` FFT).
///
/// Both streams are reduced to 20 log-spaced frequency bands (80 Hz – 7.5 kHz,
/// 512-sample Hann FFT, 256-sample / 16 ms hop at 16 kHz), log-compressed after
/// loudness normalization, half-wave-rectified into positive spectral flux, and
/// zero-mean unit-variance normalized per band. Multi-band correlation is robust
/// to AAC/Opus re-encoding, mastering/EQ differences, and drum-grid aliasing;
/// parabolic peak interpolation refines the lag to ~5–15 ms, and an independent
/// split-half check rejects noise, repeated choruses, and mid-video scene cuts.
///
/// Pure and deterministic; no audio leaves this function.
public enum AudioClipAligner {
    static let fftSize = 512
    static let hopSize = 256
    static let bandCount = 20
    static let lowFrequency = 80.0
    static let highFrequency = 7_500.0
    static let minimumRMS: Float = 1e-4
    static let targetRMS: Float = 0.1
    public static let minimumOverlapSeconds: TimeInterval = 4.0
    static let minimumHalfOverlapSeconds: TimeInterval = 2.0
    /// Minimum average squared-flux energy per frame in an overlap window so
    /// silent stretches never divide by near-zero noise.
    static let minimumFrameEnergy = 0.05

    static let confidentScore = 0.16
    static let confidentRatio = 1.35
    static let confidentMargin = 0.06
    static let confidentSplitDisagreement: TimeInterval = 0.08

    static let likelyScore = 0.12
    static let likelyRatio = 1.15
    static let likelySplitDisagreement: TimeInterval = 0.15

    /// Check a single uninterrupted stretch of a site pairing. Search only
    /// the two seconds either side of its local offset. Never replace a cut
    /// map with the one offset measured from this window.
    public static func refine(
        _ map: SongClipMap, song: HeldSound, clip: HeldSound, songPlaybackRate: Double = 1
    ) -> SongClipMap? {
        guard map.isVerified, (4_000...384_000).contains(song.sampleRate),
              (4_000...384_000).contains(clip.sampleRate), (0.25...4).contains(songPlaybackRate),
              map.segments.contains(where: {
                  song.start >= $0.song && song.start + song.seconds * songPlaybackRate <= $0.song + $0.duration
              }) else { return nil }
        let expected = map.videoPosition(song: song.start) - song.start
        let samples = ClipSampleBuffer.resample(song.samples, from: song.sampleRate, to: clip.sampleRate)
        guard let match = align(
            songSamples: samples, songStart: song.start, clipSamples: clip.samples, clipStart: clip.start,
            sampleRate: clip.sampleRate, allowedOffsets: (expected - 2)...(expected + 2), songPlaybackRate: songPlaybackRate
        ), match.isConfident, match.splitDisagreement <= confidentSplitDisagreement else { return nil }
        return map.shifted(by: match.offset - expected)
    }

    /// Aligns clip mono PCM (`clipSamples` starting at `clipStart`) against song mono PCM
    /// (`songSamples` starting at `songStart`), searching lags where `videoTime - songTime`
    /// lies inside `allowedOffsets`. Retry with longer buffers if the initial
    /// four seconds are ambiguous. Both starts are media times. For wall-clock
    /// varispeed capture pass songPlaybackRate. Decoded media PCM is always 1x.
    public static func align(
        songSamples: [Float],
        songStart: TimeInterval,
        clipSamples: [Float],
        clipStart: TimeInterval,
        sampleRate: Double = 16_000,
        allowedOffsets: ClosedRange<TimeInterval>,
        songPlaybackRate: Double = 1
    ) -> AudioClipMatch? {
        guard (4_000...384_000).contains(sampleRate), (0.25...4).contains(songPlaybackRate),
              songStart.isFinite, clipStart.isFinite,
              allowedOffsets.lowerBound.isFinite, allowedOffsets.upperBound.isFinite,
              songSamples.count >= fftSize, clipSamples.count >= fftSize
        else { return nil }

        if songPlaybackRate != 1 {
            let count = Int(Double(songSamples.count) * songPlaybackRate)
            let mediaSamples: [Float] = (0..<count).map { index in
                let x = Double(index) / songPlaybackRate
                let i = min(Int(x), songSamples.count - 1)
                let next = min(i + 1, songSamples.count - 1)
                return songSamples[i] + Float(x - Double(i)) * (songSamples[next] - songSamples[i])
            }
            return align(
                songSamples: mediaSamples, songStart: songStart, clipSamples: clipSamples, clipStart: clipStart,
                sampleRate: sampleRate, allowedOffsets: allowedOffsets
            )
        }

        let songRMS = vDSP.rootMeanSquare(songSamples)
        let clipRMS = vDSP.rootMeanSquare(clipSamples)
        guard songRMS.isFinite, songRMS >= minimumRMS,
              clipRMS.isFinite, clipRMS >= minimumRMS
        else { return nil }

        let hopSeconds = Double(hopSize) / sampleRate
        // Count complete FFT windows, including the first window's width.
        let minOverlapFrames = (Int(minimumOverlapSeconds * sampleRate) - fftSize) / hopSize + 1
        let songFrameCount = (songSamples.count - fftSize) / hopSize + 1
        let clipFrameCount = (clipSamples.count - fftSize) / hopSize + 1
        guard songFrameCount >= minOverlapFrames, clipFrameCount >= minOverlapFrames else { return nil }

        let baseOffset = clipStart - songStart
        let lower = (allowedOffsets.lowerBound - baseOffset) / hopSeconds
        let upper = (allowedOffsets.upperBound - baseOffset) / hopSeconds
        let first = max(ceil(lower), Double(minOverlapFrames - songFrameCount))
        let last = min(floor(upper), Double(clipFrameCount - minOverlapFrames))
        guard first <= last else { return nil }
        let searchMin = Int(first)
        let searchMax = Int(last)

        guard let stft = vDSP.FFT(
            log2n: vDSP_Length(log2(Double(fftSize))),
            radix: .radix2,
            ofType: DSPSplitComplex.self
        ) else { return nil }
        let filters = makeFilterbank(sampleRate: sampleRate)
        guard !filters.isEmpty else { return nil }

        guard let songFlux = extractFlux(samples: songSamples, rms: songRMS, filters: filters, fft: stft),
              let clipFlux = extractFlux(samples: clipSamples, rms: clipRMS, filters: filters, fft: stft)
        else { return nil }

        let fftLength = nextPowerOfTwo(max(64, songFlux.frames + clipFlux.frames))
        guard let corrFFT = vDSP.FFT(
            log2n: vDSP_Length(log2(Double(fftLength))),
            radix: .radix2,
            ofType: DSPSplitComplex.self
        ) else { return nil }

        let clipSpectra = forwardSpectra(of: clipFlux, fftLength: fftLength, fft: corrFFT)
        let lags = searchMin...searchMax
        // A four-second initial window may have just one eligible lag.
        // Still check its neighbours for beat aliases using shorter overlaps,
        // without letting a partial overlap win the alignment.
        let rivalMinimum = minOverlapFrames * 3 / 4
        let rivalMin = max(Int(max(ceil(lower), Double(rivalMinimum - songFrameCount))), searchMin - minOverlapFrames / 4)
        let rivalMax = min(Int(min(floor(upper), Double(clipFrameCount - rivalMinimum))), searchMax + minOverlapFrames / 4)
        let scores = correlate(
            song: songFlux, songRange: 0..<songFlux.frames, clip: clipFlux, clipSpectra: clipSpectra,
            lags: rivalMin...rivalMax, minOverlap: rivalMinimum, fftLength: fftLength, fft: corrFFT
        )
        let fullScores = Array(scores[(searchMin - rivalMin)...(searchMax - rivalMin)])

        guard let bestIdx = argMaxPositive(fullScores) else { return nil }
        let bestScore = fullScores[bestIdx]
        let refinedLag = parabolicLag(scores: fullScores, bestIndex: bestIdx, firstLag: searchMin)
        let offset = clamp(baseOffset + refinedLag * hopSeconds, to: allowedOffsets)

        // Adjacent bins describe the same peak. Even a nearby separate
        // maximum (for example a half-second beat) is a serious rival.
        let rivalScore = competingPeak(in: scores, excluding: bestIdx + searchMin - rivalMin, radius: 2)

        // A repeated beat can fool a short half-window even when the
        // recordings are identical. Require a distinct full-window peak,
        // then try to verify the actual waveform at three separate points.
        // Different masters still have the phase-independent path below.
        if bestScore >= confidentScore, bestScore >= max(rivalScore * confidentRatio, rivalScore + confidentMargin),
           let verified = waveformLag(song: songSamples, clip: clipSamples, center: Int(refinedLag.rounded()) * hopSize, rate: sampleRate) {
            let exact = baseOffset + Double(verified.lag) / sampleRate
            if allowedOffsets.contains(exact) {
                return AudioClipMatch(
                    offset: exact, score: bestScore, rivalScore: rivalScore,
                    splitDisagreement: Double(verified.spread) / sampleRate, isConfident: true, isLikely: true
                )
            }
        }

        // Split-half verification across the winning lag's overlapping song stretch.
        let bestLag = searchMin + bestIdx
        let overlapStart = max(0, -bestLag)
        let overlapEnd = min(songFlux.frames, clipFlux.frames - bestLag)
        let overlapMid = overlapStart + (overlapEnd - overlapStart) / 2
        let halfMinFrames = min(
            min(overlapMid - overlapStart, overlapEnd - overlapMid),
            Int((minimumHalfOverlapSeconds / hopSeconds).rounded(.up))
        )

        let splitDisagreement: TimeInterval
        let halvesAgreeWithFull: Bool
        if halfMinFrames >= 4 {
            let firstScores = correlate(
                song: songFlux, songRange: overlapStart..<overlapMid, clip: clipFlux, clipSpectra: clipSpectra,
                lags: lags, minOverlap: halfMinFrames, fftLength: fftLength, fft: corrFFT
            )
            let secondScores = correlate(
                song: songFlux, songRange: overlapMid..<overlapEnd, clip: clipFlux, clipSpectra: clipSpectra,
                lags: lags, minOverlap: halfMinFrames, fftLength: fftLength, fft: corrFFT
            )
            if let idx1 = argMaxPositive(firstScores), let idx2 = argMaxPositive(secondScores) {
                let offset1 = clamp(baseOffset + parabolicLag(scores: firstScores, bestIndex: idx1, firstLag: searchMin) * hopSeconds, to: allowedOffsets)
                let offset2 = clamp(baseOffset + parabolicLag(scores: secondScores, bestIndex: idx2, firstLag: searchMin) * hopSeconds, to: allowedOffsets)
                splitDisagreement = abs(offset1 - offset2)
                halvesAgreeWithFull = abs(offset1 - offset) <= likelySplitDisagreement && abs(offset2 - offset) <= likelySplitDisagreement
            } else {
                splitDisagreement = .infinity
                halvesAgreeWithFull = false
            }
        } else {
            splitDisagreement = .infinity
            halvesAgreeWithFull = false
        }

        let isConfident = halvesAgreeWithFull
            && bestScore >= confidentScore
            && bestScore >= max(rivalScore * confidentRatio, rivalScore + confidentMargin)
            && splitDisagreement <= confidentSplitDisagreement
        let isLikely = isConfident || (
            halvesAgreeWithFull
                && bestScore >= likelyScore
                && bestScore > rivalScore * likelyRatio
                && splitDisagreement <= likelySplitDisagreement
        )

        return AudioClipMatch(
            offset: offset,
            score: bestScore,
            rivalScore: rivalScore,
            splitDisagreement: splitDisagreement,
            isConfident: isConfident,
            isLikely: isLikely
        )
    }

    /// Search only one spectral hop either side of the winning delay.
    /// Each one-second window must independently agree within 2 ms.
    private static func waveformLag(
        song: [Float], clip: [Float], center: Int, rate: Double
    ) -> (lag: Int, spread: Int)? {
        let start = max(0, hopSize - center)
        let end = min(song.count, clip.count - center - hopSize)
        guard Double(end - start) >= 3 * rate else { return nil }
        let width = Int(rate)
        let count = vDSP_Length(width)
        var peaks: [Int] = []
        for at in [start, (start + end - width) / 2, end - width] {
            var best: Float = 0
            var peak = center
            song.withUnsafeBufferPointer { a in
                clip.withUnsafeBufferPointer { b in
                    guard let x = a.baseAddress?.advanced(by: at), let y = b.baseAddress else { return }
                    var energy: Float = 0
                    vDSP_svesq(x, 1, &energy, count)
                    guard energy > Float(width) * minimumRMS * minimumRMS else { return }
                    for lag in (center - hopSize)...(center + hopSize) {
                        let candidate = y.advanced(by: at + lag)
                        var power: Float = 0
                        var dot: Float = 0
                        vDSP_svesq(candidate, 1, &power, count)
                        guard power > Float(width) * minimumRMS * minimumRMS else { continue }
                        vDSP_dotpr(x, 1, candidate, 1, &dot, count)
                        let score = dot / sqrt(energy * power)
                        if score > best { best = score; peak = lag }
                    }
                }
            }
            guard best >= 0.65 else { return nil }
            peaks.append(peak)
        }
        peaks.sort()
        let spread = peaks[2] - peaks[0]
        return Double(spread) <= rate * 0.002 ? (peaks[1], spread) : nil
    }

    // MARK: Feature Extraction

    private struct BandFilter {
        var startBin: Int
        var weights: [Float]
    }

    private struct FluxMatrix {
        var bands: Int
        var frames: Int
        /// Band-major `[band * frames + frame]`, zero-mean unit-variance per active band.
        var data: [Float]
        /// Prefix sum of per-frame squared-flux energy across all bands (`frames + 1` elements).
        var frameEnergyPrefix: [Double]
    }

    /// 20 log-spaced triangular filters spanning `lowFrequency...min(highFrequency, 0.48 * sampleRate)`.
    private static func makeFilterbank(sampleRate: Double) -> [BandFilter] {
        let half = fftSize / 2
        let binHz = sampleRate / Double(fftSize)
        let upper = min(highFrequency, sampleRate * 0.48)
        guard upper > lowFrequency else { return [] }

        let ratio = upper / lowFrequency
        var edges = [Double](repeating: 0, count: bandCount + 2)
        for index in 0..<(bandCount + 2) {
            edges[index] = lowFrequency * pow(ratio, Double(index) / Double(bandCount + 1)) / binHz
        }

        var filters: [BandFilter] = []
        filters.reserveCapacity(bandCount)
        for band in 0..<bandCount {
            let left = edges[band]
            let center = edges[band + 1]
            let right = edges[band + 2]
            let firstBin = max(1, Int(floor(left)))
            let lastBin = min(half - 1, Int(ceil(right)))
            var weights: [Float] = []
            var startBin = firstBin
            var sum: Float = 0

            if firstBin <= lastBin {
                var started = false
                for bin in firstBin...lastBin {
                    let pos = Double(bin)
                    let weight: Double
                    if pos > left, pos <= center {
                        weight = (pos - left) / max(1e-9, center - left)
                    } else if pos > center, pos < right {
                        weight = (right - pos) / max(1e-9, right - center)
                    } else {
                        weight = 0
                    }
                    if weight > 0 {
                        if !started {
                            startBin = bin
                            started = true
                        }
                        weights.append(Float(weight))
                        sum += Float(weight)
                    } else if started {
                        weights.append(0)
                    }
                }
                while weights.last == 0 { weights.removeLast() }
            }

            if sum <= 0 {
                let nearest = max(1, min(half - 1, Int(center.rounded())))
                filters.append(BandFilter(startBin: nearest, weights: [1]))
            } else {
                let inv = 1 / sum
                filters.append(BandFilter(startBin: startBin, weights: weights.map { $0 * inv }))
            }
        }
        return filters
    }

    private static func extractFlux(
        samples: [Float],
        rms: Float,
        filters: [BandFilter],
        fft: vDSP.FFT<DSPSplitComplex>
    ) -> FluxMatrix? {
        let frames = (samples.count - fftSize) / hopSize + 1
        let bands = filters.count
        guard frames >= 2, bands > 0 else { return nil }

        let half = fftSize / 2
        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: fftSize, isHalfWindow: false)
        // Normalize input RMS to `targetRMS` so `log1p(100 * power)` operates
        // in the same dynamic range regardless of mastering loudness differences.
        let gain = targetRMS / rms
        let powerScale = (gain * gain) / Float(fftSize)

        var windowed = [Float](repeating: 0, count: fftSize)
        var real = [Float](repeating: 0, count: half)
        var imag = [Float](repeating: 0, count: half)
        var power = [Float](repeating: 0, count: half)
        var previousLog = [Float](repeating: 0, count: bands)
        var data = [Float](repeating: 0, count: bands * frames)

        for frame in 0..<frames {
            let offset = frame * hopSize
            samples.withUnsafeBufferPointer { buffer in
                vDSP_vmul(buffer.baseAddress! + offset, 1, window, 1, &windowed, 1, vDSP_Length(fftSize))
            }
            windowed.withUnsafeBufferPointer { input in
                real.withUnsafeMutableBufferPointer { realBuf in
                    imag.withUnsafeMutableBufferPointer { imagBuf in
                        var split = DSPSplitComplex(realp: realBuf.baseAddress!, imagp: imagBuf.baseAddress!)
                        input.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                        }
                        fft.forward(input: split, output: &split)
                        vDSP.squareMagnitudes(split, result: &power)
                    }
                }
            }

            for band in 0..<bands {
                let filter = filters[band]
                var bandPower: Float = 0
                for (offsetBin, weight) in filter.weights.enumerated() {
                    bandPower += power[filter.startBin + offsetBin] * weight
                }
                let energy = log1p(100 * bandPower * powerScale)
                if frame > 0 {
                    let delta = energy - previousLog[band]
                    data[band * frames + frame] = delta > 0 ? delta : 0
                }
                previousLog[band] = energy
            }
        }

        // Zero-mean unit-variance normalize each band across time.
        var activeBands = 0
        var frameEnergy = [Double](repeating: 0, count: frames)
        for band in 0..<bands {
            let base = band * frames
            var mean: Double = 0
            for frame in 0..<frames { mean += Double(data[base + frame]) }
            mean /= Double(frames)

            var variance: Double = 0
            for frame in 0..<frames {
                let centered = Double(data[base + frame]) - mean
                variance += centered * centered
            }
            let std = sqrt(variance / Double(frames))
            guard std > 1e-6 else {
                for frame in 0..<frames { data[base + frame] = 0 }
                continue
            }
            activeBands += 1
            let invStd = Float(1 / std)
            let meanF = Float(mean)
            for frame in 0..<frames {
                let normalized = (data[base + frame] - meanF) * invStd
                data[base + frame] = normalized
                frameEnergy[frame] += Double(normalized * normalized)
            }
        }
        guard activeBands > 0 else { return nil }

        var prefix = [Double](repeating: 0, count: frames + 1)
        for frame in 0..<frames {
            prefix[frame + 1] = prefix[frame] + frameEnergy[frame]
        }
        return FluxMatrix(bands: bands, frames: frames, data: data, frameEnergyPrefix: prefix)
    }

    // MARK: FFT Cross-Correlation

    private struct PackedSpectra {
        var bands: Int
        var halfLength: Int
        var real: [Float]
        var imag: [Float]
    }

    private static func forwardSpectra(
        of matrix: FluxMatrix,
        fftLength: Int,
        fft: vDSP.FFT<DSPSplitComplex>
    ) -> PackedSpectra {
        let half = fftLength / 2
        var allReal = [Float](repeating: 0, count: matrix.bands * half)
        var allImag = [Float](repeating: 0, count: matrix.bands * half)
        var padded = [Float](repeating: 0, count: fftLength)
        var real = [Float](repeating: 0, count: half)
        var imag = [Float](repeating: 0, count: half)

        for band in 0..<matrix.bands {
            let srcBase = band * matrix.frames
            for index in 0..<matrix.frames { padded[index] = matrix.data[srcBase + index] }
            for index in matrix.frames..<fftLength { padded[index] = 0 }
            forwardReal(padded, intoReal: &real, imag: &imag, fft: fft)
            let dstBase = band * half
            for bin in 0..<half {
                allReal[dstBase + bin] = real[bin]
                allImag[dstBase + bin] = imag[bin]
            }
        }
        return PackedSpectra(bands: matrix.bands, halfLength: half, real: allReal, imag: allImag)
    }

    /// Multi-band local-energy-normalized cross-correlation over `lags` (`L = clipFrame - songFrame`),
    /// using `song` frames strictly inside `songRange`.
    private static func correlate(
        song: FluxMatrix,
        songRange: Range<Int>,
        clip: FluxMatrix,
        clipSpectra: PackedSpectra,
        lags: ClosedRange<Int>,
        minOverlap: Int,
        fftLength: Int,
        fft: vDSP.FFT<DSPSplitComplex>
    ) -> [Double] {
        let half = fftLength / 2
        var accumReal = [Float](repeating: 0, count: half)
        var accumImag = [Float](repeating: 0, count: half)
        var padded = [Float](repeating: 0, count: fftLength)
        var songReal = [Float](repeating: 0, count: half)
        var songImag = [Float](repeating: 0, count: half)

        for band in 0..<song.bands {
            let srcBase = band * song.frames
            for index in 0..<songRange.lowerBound { padded[index] = 0 }
            for index in songRange { padded[index] = song.data[srcBase + index] }
            for index in songRange.upperBound..<fftLength { padded[index] = 0 }

            forwardReal(padded, intoReal: &songReal, imag: &songImag, fft: fft)

            // Accumulate conj(FS) * FC across all bands; DC (real[0]) and Nyquist (imag[0])
            // are packed real values in vDSP's split-complex real-FFT format.
            let clipBase = band * half
            accumReal[0] += songReal[0] * clipSpectra.real[clipBase]
            accumImag[0] += songImag[0] * clipSpectra.imag[clipBase]
            for bin in 1..<half {
                let sr = songReal[bin]
                let si = songImag[bin]
                let cr = clipSpectra.real[clipBase + bin]
                let ci = clipSpectra.imag[clipBase + bin]
                accumReal[bin] += sr * cr + si * ci
                accumImag[bin] += sr * ci - si * cr
            }
        }

        // One inverse FFT recovers the multi-band dot product for every lag at once.
        // vDSP real-FFT forward×forward×inverse scales by 4 * fftLength.
        var raw = [Float](repeating: 0, count: fftLength)
        accumReal.withUnsafeMutableBufferPointer { realBuf in
            accumImag.withUnsafeMutableBufferPointer { imagBuf in
                var split = DSPSplitComplex(realp: realBuf.baseAddress!, imagp: imagBuf.baseAddress!)
                fft.inverse(input: split, output: &split)
                raw.withUnsafeMutableBufferPointer { outBuf in
                    outBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                        vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(half))
                    }
                }
            }
        }

        let invScale = 1.0 / Double(4 * fftLength)
        var scores = [Double](repeating: 0, count: lags.count)
        for (slot, lag) in lags.enumerated() {
            let sLo = max(songRange.lowerBound, -lag)
            let sHi = min(songRange.upperBound, clip.frames - lag)
            let overlap = sHi - sLo
            guard overlap >= minOverlap else { continue }
            let energySong = song.frameEnergyPrefix[sHi] - song.frameEnergyPrefix[sLo]
            let energyClip = clip.frameEnergyPrefix[sHi + lag] - clip.frameEnergyPrefix[sLo + lag]
            let floor = Double(overlap) * minimumFrameEnergy
            guard energySong >= floor, energyClip >= floor else { continue }
            let rawIndex = lag >= 0 ? lag : fftLength + lag
            let dot = Double(raw[rawIndex]) * invScale
            scores[slot] = max(-1, min(1, dot / sqrt(energySong * energyClip)))
        }
        return scores
    }

    private static func forwardReal(
        _ input: [Float],
        intoReal real: inout [Float],
        imag: inout [Float],
        fft: vDSP.FFT<DSPSplitComplex>
    ) {
        let half = real.count
        input.withUnsafeBufferPointer { inBuf in
            real.withUnsafeMutableBufferPointer { realBuf in
                imag.withUnsafeMutableBufferPointer { imagBuf in
                    var split = DSPSplitComplex(realp: realBuf.baseAddress!, imagp: imagBuf.baseAddress!)
                    inBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                    }
                    fft.forward(input: split, output: &split)
                }
            }
        }
    }

    // MARK: Peak Helpers

    private static func argMaxPositive(_ values: [Double]) -> Int? {
        var bestIndex: Int?
        var bestValue = 0.0
        for (index, value) in values.enumerated() where value.isFinite && value > bestValue {
            bestValue = value
            bestIndex = index
        }
        return bestIndex
    }

    /// Quadratic sub-frame interpolation around `bestIndex`.
    private static func parabolicLag(scores: [Double], bestIndex: Int, firstLag: Int) -> Double {
        let base = Double(firstLag + bestIndex)
        guard bestIndex > 0, bestIndex + 1 < scores.count else { return base }
        let y0 = scores[bestIndex - 1]
        let y1 = scores[bestIndex]
        let y2 = scores[bestIndex + 1]
        let denominator = y0 - 2 * y1 + y2
        guard denominator < -1e-12 else { return base }
        let delta = max(-0.5, min(0.5, 0.5 * (y0 - y2) / denominator))
        return base + delta
    }

    /// Strongest local maximum at least `radius` frames away from `bestIndex`.
    private static func competingPeak(in scores: [Double], excluding bestIndex: Int, radius: Int) -> Double {
        var bestLocal = 0.0
        var bestAny = 0.0
        var foundLocal = false
        for index in scores.indices where abs(index - bestIndex) >= radius {
            let value = scores[index]
            guard value.isFinite, value > 0 else { continue }
            if value > bestAny { bestAny = value }
            let leftOK = index == 0 || value >= scores[index - 1]
            let rightOK = index == scores.count - 1 || value >= scores[index + 1]
            if leftOK, rightOK, value > bestLocal {
                bestLocal = value
                foundLocal = true
            }
        }
        return foundLocal ? bestLocal : bestAny
    }

    private static func nextPowerOfTwo(_ value: Int) -> Int {
        var size = 1
        while size < value { size <<= 1 }
        return size
    }

    private static func clamp(_ value: TimeInterval, to range: ClosedRange<TimeInterval>) -> TimeInterval {
        min(range.upperBound, max(range.lowerBound, value))
    }
}
