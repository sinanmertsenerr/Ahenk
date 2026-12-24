import Foundation

/// How a wallpaper video runs.
public enum VideoSyncMode: Equatable, Sendable {
    /// Starts at the song's position and stays roughly in step with it.
    case followsSong
    /// Plays on its own, round and round.
    case loops
}

/// Keeping the song's own video in step with the song. The wallpaper is
/// muted: the song plays in its own app, the video only shows. Only the
/// song's own video follows the song, and only when the two are about as
/// long (a music video often adds an intro or an outro; a different cut
/// would never line up); everything else loops.
public enum VideoSync {
    /// Seconds of difference in length still followed (or this share of the
    /// song, if larger).
    public static let lengthTolerance: TimeInterval = 10
    public static let lengthShare = 0.06
    /// Coarse fallback for players without a direct media clock.
    public static let driftTolerance: TimeInterval = 1.5
    public static let checkInterval: TimeInterval = 2
    public static let jumpLead: TimeInterval = 0.9
    public static let settleTime: TimeInterval = 4
    public static let mappedTolerance: TimeInterval = 0.6
    public static let leadRange: ClosedRange<TimeInterval> = 0...3

    public static let clockInterval: TimeInterval = 0.25
    public static let frameTolerance: TimeInterval = 0.04
    /// Below this distance a visible decoder can catch up without discarding its buffer.
    public static let seekThreshold: TimeInterval = 0.75
    public enum ClockSource: Equatable, Hashable, Sendable {
        case bridge
        case mediaRemote
    }

    public enum Action: Equatable, Sendable {
        /// Leave the last command in effect.
        case none
        /// Absolute decoder rate, including the return to the song rate.
        case setRate(Double)
        /// Restore the song rate and seek to this compensated position.
        case seek(TimeInterval)
    }

    /// Selects the clock precision tier for a snapshot: browser extension tabs
    /// and in-process local/demo players carry a direct clock; MediaRemote and
    /// AppleScript sources carry coarser reporting jitter.
    public static func clockSource(for snapshot: NowPlayingSnapshot) -> ClockSource {
        if snapshot.instanceIdentifier != nil || snapshot.track.source == .local || snapshot.track.source == .demo {
            return .bridge
        }
        return .mediaRemote
    }

    /// Clamps a decoder slew to ±12% (±16% during seek backoff) of the song's nominal
    /// rate and within valid HTMLMediaElement bounds (`0.25...4.0`).
    public static func clampedPlaybackRate(_ desired: Double, nominal: Double, catchingUp: Bool = false) -> Double {
        let base = nominal.isFinite && nominal > 0 ? min(4.0, max(0.25, nominal)) : 1.0
        guard desired.isFinite, desired > 0 else { return base }
        let low = max(0.25, base * (catchingUp ? 0.84 : 0.88))
        let high = min(4.0, base * (catchingUp ? 1.16 : 1.12))
        return min(high, max(low, desired))
    }

    /// Stateful per-decoder driver pairing `Tracking` with bounded playback-rate
    /// slewing, nominal rate restoration, and discontinuity preservation across
    /// transient buffering frames.
    public struct ClockDriver: Sendable {
        public enum Command: Equatable, Sendable {
            case none
            case setRate(Double)
            case seek(position: TimeInterval, resetRate: Double)
        }

        public private(set) var tracking = Tracking()
        public private(set) var nominalRate: Double = 1.0
        public private(set) var appliedRate: Double?
        public private(set) var corrections = 0
        public private(set) var pendingDiscontinuity = false

        public init() {}

        public mutating func reset(restoringRate nominal: Double? = nil) {
            tracking = Tracking()
            appliedRate = nil
            pendingDiscontinuity = false
            if let nominal, nominal.isFinite, nominal > 0 {
                nominalRate = min(4.0, max(0.25, nominal))
            }
        }

        public mutating func markDiscontinuity() {
            pendingDiscontinuity = true
        }

        public mutating func step(
            time: TimeInterval?, target: TimeInterval?, duration: TimeInterval?,
            rate: Double, sampledRate: Double?, now: Date,
            source: ClockSource = .bridge, buffering: Bool = false, discontinuity: Bool = false
        ) -> Command {
            let base = rate.isFinite && rate > 0 ? min(4.0, max(0.25, rate)) : 1.0
            if discontinuity { pendingDiscontinuity = true }
            if abs(base - nominalRate) > 0.005 {
                nominalRate = base
                tracking = Tracking()
                appliedRate = nil
                return .setRate(base)
            }
            let effectiveDiscontinuity = pendingDiscontinuity
            let validFrame = !buffering && (time.map { $0.isFinite && $0 >= 0 } ?? false)
                && (target.map { $0.isFinite && $0 >= 0 } ?? false)
            if validFrame {
                pendingDiscontinuity = false
            }
            let action = tracking.action(
                time: time, target: target, duration: duration, rate: base, now: now,
                source: source, buffering: buffering, discontinuity: effectiveDiscontinuity
            )
            switch action {
            case .none:
                let wantedRate = appliedRate ?? base
                if let sampledRate, abs(sampledRate - wantedRate) > 0.005 {
                    return .setRate(wantedRate)
                }
                return .none
            case .setRate(let desired):
                let clamped = VideoSync.clampedPlaybackRate(desired, nominal: base, catchingUp: true)
                appliedRate = abs(clamped - base) <= 0.001 ? nil : clamped
                return .setRate(clamped)
            case .seek(let position):
                appliedRate = nil
                corrections += 1
                return .seek(position: position, resetRate: base)
            }
        }
    }

    /// One tracker per decoder. Pass the song's nominal rate on every
    /// sample, never the temporary rate applied to the muted video.
    public struct Tracking: Sendable {
        private struct Landing: Sendable {
            let target: Double
            let rate: Double
            let position: Double
            let fromDistance: Double
        }

        private var drift: (positive: Bool, since: Date)?
        private var lastCorrection: Date?
        private var attempts = 0
        private var settledSince: Date?
        public private(set) var lead = 0.25
        private var failedLandings = 0
        /// An unresponsive decoder needs a fresh hidden cue, not more visible seeks.
        public private(set) var needsReacquisition = false
        private var landing: Landing?
        private var appliedRate: Double?
        private var lastRateAt: Date?
        private var lastObservation: Date?
        private var rapidSettleUntil: Date?
        private var rapidSnapped = false

        public init() {}

        /// Compatibility for seek-only decoders.
        public mutating func correction(
            time: TimeInterval, target: TimeInterval, duration: TimeInterval?, rate: Double, now: Date
        ) -> TimeInterval? {
            if case .seek(let position) = action(time: time, target: target, duration: duration, rate: rate, now: now) {
                return position
            }
            return nil
        }

        /// Pass nil for an unknown position. Signal a user seek or a new
        /// segment once with discontinuity, even during retry backoff.
        public mutating func action(
            time: TimeInterval?, target: TimeInterval?, duration: TimeInterval?, rate: Double, now: Date,
            source: ClockSource = .bridge, buffering: Bool = false, discontinuity: Bool = false
        ) -> Action {
            guard !buffering, let time, time.isFinite, time >= 0,
                  let target, target.isFinite, target >= 0, rate.isFinite, rate > 0,
                  duration.map({ target < $0 - 0.1 }) ?? true else {
                drift = nil
                settledSince = nil
                if target == nil || !(target?.isFinite ?? false) {
                    landing = nil
                }
                return .none
            }
            let error = time - target
            let distance = abs(error)
            let coarse = source == .mediaRemote
            let deadband = coarse ? 0.12 : 0.05
            let hardSeekThreshold = VideoSync.seekThreshold
            if lastObservation == nil {
                rapidSettleUntil = now.addingTimeInterval(2.5)
                rapidSnapped = false
            } else if let lastObservation, now.timeIntervalSince(lastObservation) > 1.5 {
                drift = nil
                settledSince = nil
            }
            lastObservation = now
            if discontinuity {
                attempts = 0
                failedLandings = 0
                needsReacquisition = false
                landing = nil
                lastCorrection = nil
                rapidSettleUntil = now.addingTimeInterval(2.5)
                rapidSnapped = false
            }
            var postSeekRapidSnap = false
            if let landing, let lastCorrection {
                let age = now.timeIntervalSince(lastCorrection)
                // A fresh frame can still be the pre-seek frame. Keep large
                // residuals moving while waiting for a reliable latency sample.
                guard age >= 0.45 else {
                    if distance >= hardSeekThreshold {
                        return slew(error: error, rate: rate, catchingUp: distance > 0.35, now: now)
                    }
                    return restoreRate(rate)
                }
                self.landing = nil
                // Subtract media played since the actual command from wall time.
                // An intervening song seek, stale reply or ignored command teaches nothing.
                let targetDrift = abs(target - landing.target - age * rate)
                if age <= 4, rate == landing.rate, targetDrift < (coarse ? 0.25 : 0.08) {
                    if distance > 2.5, distance >= landing.fromDistance - 0.10 {
                        failedLandings += 1
                        needsReacquisition = failedLandings >= 2
                    } else {
                        failedLandings = 0
                        let latency = age - (time - landing.position) / rate
                        let limit = coarse ? 1.2 : 1.8
                        lead = min(limit, max(0, lead + (latency - lead) * (coarse ? 0.6 : 0.75)))
                    }
                }
                if distance < landing.fromDistance * 0.5, !rapidSnapped,
                   let rapidSettleUntil, now <= rapidSettleUntil,
                   distance + 1e-9 >= hardSeekThreshold {
                    postSeekRapidSnap = true
                }
            }
            if distance <= deadband + 1e-9 {
                drift = nil
                failedLandings = 0
                needsReacquisition = false
                if settledSince == nil { settledSince = now }
                if let settledSince, now.timeIntervalSince(settledSince) >= 1 { attempts = 0 }
                return restoreRate(rate)
            }
            settledSince = nil
            if distance + 1e-9 >= hardSeekThreshold {
                let age = lastCorrection.map { now.timeIntervalSince($0) } ?? .infinity
                // Refill one slot after a quiet interval even if the decoder never
                // reached the deadband. Sustained good lock refills all slots above.
                if attempts >= 3, age >= 12 { attempts = 2 }
                let cooldown: TimeInterval = attempts == 0 ? 0 : (attempts == 1 ? 2 : 6)
                if attempts < 3, postSeekRapidSnap || age >= cooldown {
                    drift = nil
                    if postSeekRapidSnap { rapidSnapped = true }
                    lastCorrection = now
                    attempts += 1
                    let wanted = target + min(lead, coarse ? 1.2 : 1.8) * rate
                    let position = duration.map { min(wanted, $0 - 0.1) } ?? wanted
                    landing = Landing(target: target, rate: rate, position: position, fromDistance: distance)
                    appliedRate = nil
                    lastRateAt = nil
                    return .seek(position)
                }
                // Backoff only limits seeks. Keep converging through the
                // threshold into ordinary proportional control.
                if drift?.positive != (error > 0) { drift = (error > 0, now) }
                return slew(error: error, rate: rate, catchingUp: distance > 0.35, now: now)
            }
            // Count elapsed time, not callbacks. Coarse clocks must agree
            // across more than one MediaRemote reporting interval.
            if drift?.positive != (error > 0) {
                drift = (error > 0, now)
                return restoreRate(rate)
            }
            guard let drift, now.timeIntervalSince(drift.since) + 1e-9 >= (coarse ? 0.55 : 0.25) else { return .none }
            return slew(error: error, rate: rate, catchingUp: distance >= 0.30, now: now)
        }

        private mutating func slew(error: Double, rate: Double, catchingUp: Bool, now: Date) -> Action {
            let desired = VideoSync.clampedPlaybackRate(
                rate * (1 - min(0.16, max(-0.16, error / 1.55))), nominal: rate, catchingUp: catchingUp
            )
            if let appliedRate {
                let sameDirection = (appliedRate - rate) * (desired - rate) > 0
                if abs(desired - appliedRate) < 0.005 { return .none }
                // Changing playbackRate in WebKit MSE incurs a ~220 ms stall.
                // Hold the active slew steady in the same direction until the
                // deadband restores nominal speed (at most 2 rate writes total).
                if sameDirection { return .none }
            }
            appliedRate = desired
            lastRateAt = now
            return .setRate(desired)
        }

        private mutating func restoreRate(_ rate: Double) -> Action {
            guard appliedRate != nil else { return .none }
            appliedRate = nil
            lastRateAt = nil
            return .setRate(rate)
        }
    }

    /// Visible playback may stall despite an advancing JS clock. Track actual
    /// presentation where available, and give an ignored rate change a bounded
    /// opportunity to close the gap before retrying behind the cover.
    public struct FrameMonitor: Sendable {
        private var lastFrame: (time: Double, count: Int?, at: Date)?
        private var missingSince: Date?
        private var consecutiveMissing = 0
        private var correction: (error: Double, at: Date)?

        public init() {}

        public mutating func needsCover(
            time: Double?, mediaTime: Double? = nil, presented: Int?, target: Double, rate: Double,
            source: ClockSource = .bridge, now: Date
        ) -> Bool {
            guard let time, time.isFinite else {
                correction = nil
                consecutiveMissing += 1
                let since = missingSince ?? lastFrame?.at ?? now
                missingSince = since
                let elapsed = now.timeIntervalSince(since)
                // Two consecutive missing samples cover at 500 ms; a single
                // delayed probe timeout needs a longer gap before flashing the cover.
                return elapsed >= (consecutiveMissing >= 2 ? 0.5 : 0.75)
            }
            missingSince = nil
            consecutiveMissing = 0
            let raw = (mediaTime.flatMap { $0.isFinite ? $0 : nil }) ?? time
            if let lastFrame, raw == lastFrame.time || (presented != nil && presented == lastFrame.count) {
                return now.timeIntervalSince(lastFrame.at) >= 0.5
            }
            lastFrame = (raw, presented, now)
            let error = time - target
            guard abs(error) >= 0.25 else {
                correction = nil
                return false
            }
            let checkWindow: TimeInterval = source == .mediaRemote ? 3.0 : 2.5
            if let correction, correction.error.sign == error.sign {
                guard now.timeIntervalSince(correction.at) >= checkWindow else { return false }
                if abs(correction.error) - abs(error) < 0.06 * min(1, rate) { return true }
            }
            correction = (error, now)
            return false
        }
    }

    /// Keep an ended native decoder paused across refreshes until a real seek.
    public struct NativePlayback: Sendable {
        public var loops: Bool
        public var wantsPlaying = false
        public private(set) var holdingEnd = false
        public var shouldPlay: Bool { wantsPlaying && !holdingEnd }
        public init(loops: Bool = true) { self.loops = loops }

        public mutating func reachedEnd() -> Bool {
            holdingEnd = !loops
            return loops
        }

        public mutating func didSeek() { holdingEnd = false }
    }

    public static func audibleSong(_ snapshot: NowPlayingSnapshot, at now: Date, delay: TimeInterval) -> TimeInterval {
        guard snapshot.isPlaying else { return snapshot.elapsed(at: now) }
        return AudibleClock.position(for: snapshot, at: now, effectsDelay: delay, outputLatency: 0)
    }

    /// Refreshes can be closer together than a timer tick. Repeated
    /// observations of the same moment alone are not evidence of a stall.
    public struct Motion: Sendable {
        private var anchor: (position: TimeInterval, at: Date)?

        public init() {}

        public mutating func stalled(at position: TimeInterval, now: Date) -> Bool {
            guard let anchor, abs(position - anchor.position) < 0.01 else {
                anchor = (position, now)
                return false
            }
            return now.timeIntervalSince(anchor.at) >= 0.45
        }
    }

    /// The lead for the next jump, from where the last one landed: `error`
    /// is how far the video was ahead of where it should be once it had
    /// settled (negative: behind). Most of the error is taken out at once;
    /// one that large was not a landing (the song was moved meanwhile) and
    /// teaches nothing.
    public static func adjustedLead(_ lead: TimeInterval, error: TimeInterval) -> TimeInterval {
        guard lead.isFinite, error.isFinite, abs(error) < 3 else { return lead }
        return min(leadRange.upperBound, max(leadRange.lowerBound, lead - error * 0.7))
    }

    public static func mode(isSongVideo: Bool, syncEnabled: Bool, songDuration: TimeInterval?, videoDuration: TimeInterval?) -> VideoSyncMode {
        guard isSongVideo, syncEnabled else { return .loops }
        guard let song = songDuration, song > 0, let video = videoDuration, video > 0 else { return .loops }
        return abs(video - song) <= max(lengthTolerance, song * lengthShare) ? .followsSong : .loops
    }

    /// Where a following video starts when the song is at `songPosition`:
    /// a little ahead, by the time the player needs to start (`lead`), and
    /// never past its last seconds.
    public static func startPosition(songPosition: TimeInterval, lead: TimeInterval, videoDuration: TimeInterval?) -> TimeInterval {
        let wanted = max(0, songPosition + max(0, lead))
        guard let videoDuration, videoDuration > 1 else { return wanted }
        return min(wanted, videoDuration - 1)
    }

    /// Where the video should jump to (a little ahead of the song, see
    /// `jumpLead`), or `nil` when it is close enough. Past the video's end
    /// (a longer song), it holds its last moments.
    public static func correction(
        songPosition: TimeInterval, videoPosition: TimeInterval, videoDuration: TimeInterval?, tolerance: TimeInterval = driftTolerance,
        lead: TimeInterval = jumpLead
    ) -> TimeInterval? {
        guard songPosition.isFinite, videoPosition.isFinite else { return nil }
        var target = max(0, songPosition)
        var last = TimeInterval.infinity
        if let videoDuration, videoDuration > 1 {
            guard target < videoDuration - 0.5 else { return nil }
            last = videoDuration - 1
            target = min(target, last)
        }
        guard abs(videoPosition - target) > tolerance else { return nil }
        return min(target + max(0, lead), last)
    }
}

public enum PrimeOutcome: Equatable, Sendable {
    case locked(errorMs: Int)
    case retryable
    case unavailable
    case cancelled
}

extension VideoSync {
    /// Hidden decoder control. All timestamps are seconds since the start
    /// of this attempt on a monotonic clock. The target is re-read on every
    /// sample so a seek, rate change or new segment cannot release a stale cue.
    public struct Priming: Sendable {
        public enum Step: Equatable, Sendable {
            case wait
            case cue(Double)
            case pause
            case play
            case rate(Double)
            case finish(PrimeOutcome)
        }

        private enum Phase: Sendable {
            case waiting
            case seeking(at: Double, position: Double, serial: Int)
            case holding(since: Double)
            case following
        }

        // Require sustained decoded motion, even when a single timestamp
        // happens to agree right after a seek.
        private static let revealWindow = 0.24
        private var phase = Phase.waiting
        private var seeks = 0
        private var deadline = 4.0
        private var released: (at: Double, position: Double)?
        private var previous: (at: Double, frame: YouTubeEmbed.Frame)?
        private var tightSince: Double?
        private var nearSince: Double?
        private var followingBehind: (since: Double, error: Double)?
        private var lastRateAt: Double?
        public private(set) var playStartLead: Double
        public var diagnosticDeadline: Double { deadline }
        public var diagnosticPhase: String {
            switch phase {
            case .waiting: "waiting(\(seeks))"
            case .seeking: "seeking(\(seeks))"
            case .holding: "holding(\(seeks))"
            case .following: "following(\(seeks))"
            }
        }

        public init(playStartLead: Double = 0.05, deadline: Double = 4.0) {
            self.playStartLead = playStartLead
            self.deadline = deadline
        }

        public mutating func step(
            at now: Double, frame: YouTubeEmbed.Frame?, target: Double?, rate: Double, source: ClockSource,
            buffering: Bool = false, canSeek: Bool = true
        ) -> Step {
            let expired = now >= deadline
            guard let target, target.isFinite, target >= 0, rate.isFinite, rate > 0,
                  let frame, frame.time.isFinite, frame.time >= 0 else {
                resetEvidence()
                return expired ? .finish(.unavailable) : .wait
            }
            let error = frame.time - target
            let tolerance = source == .bridge ? 0.06 : 0.12
            let holdLimit = max(2.5, 2.5 * rate)
            let ready = !buffering && !frame.seeking && frame.bufferedAhead >= 0.05
                && (frame.readyState >= 3 || (frame.readyState == 2 && frame.bufferedAhead >= 0.25))
            if !ready || frame.paused { resetEvidence() }
            if case .following = phase, ready, !frame.paused {
                if let release = released, frame.mediaTime > release.position, now - release.at >= 0.45 {
                    let delay = now - release.at - (frame.time - release.position) / rate
                    playStartLead = 0.6 * playStartLead + 0.4 * min(0.60, max(0, delay))
                    released = nil
                }
                var advanced = false
                if let last = previous {
                    advanced = frame.mediaTime > last.frame.mediaTime && frame.seekSerial == last.frame.seekSerial
                        && (frame.presented.map { $0 > (last.frame.presented ?? -1) } ?? true)
                    if frame.mediaTime < last.frame.mediaTime || frame.seekSerial != last.frame.seekSerial {
                        resetEvidence()
                    } else if now - last.at > 0.18 {
                        // A stalled clock or a long polling gap: previous
                        // near-lock evidence cannot vouch for this sample.
                        tightSince = nil
                        nearSince = nil
                    }
                } else {
                    advanced = true
                }
                if advanced {
                    previous = (now, frame)
                    tightSince = abs(error) <= tolerance ? tightSince ?? now : nil
                    nearSince = abs(error) <= 0.25 ? nearSince ?? now : nil
                }
                // A duplicate poll can still drive rate and cue decisions,
                // but even at the deadline it cannot prove the video moved.
                if advanced, now - (tightSince ?? now) >= Self.revealWindow, frame.bufferedAhead >= 0.35 * rate {
                    return .finish(.locked(errorMs: Int((error * 1000).rounded())))
                }
                // A 25 fps decoder can return a duplicate on the deadline.
                // Count only the interval proven by distinct frames, and
                // recheck the live target even on that final duplicate.
                if expired, abs(error) <= 0.25, let last = previous, let nearSince,
                   now - last.at <= 0.08, last.at - nearSince >= Self.revealWindow, frame.bufferedAhead >= 0.35 * rate {
                    return .finish(.locked(errorMs: Int((error * 1000).rounded())))
                }
            }
            guard !expired else { return .finish(.retryable) }
            guard ready else { return .wait }

            switch phase {
            case .waiting:
                if abs(error) <= 0.30 {
                    phase = .following
                    followingBehind = nil
                } else if error > 0.30, error <= 1.2 * rate {
                    phase = .holding(since: now)
                    deadline = max(deadline, min(7.5, now + error / rate + 1.2))
                    resetEvidence()
                    return .pause
                } else if canSeek {
                    let lead = Self.targetIsBuffered(error: error, ahead: frame.bufferedAhead) ? 1.2 * rate : 1.5 * rate
                    return cue(target + lead, at: now, serial: frame.seekSerial)
                } else {
                    phase = .following
                }
            case .seeking(let sent, let position, let serial):
                // The iframe API queues seekTo. Ignore pre-command samples;
                // a direct element seek may take longer to report 'seeking'.
                guard frame.seekSerial != serial || now - sent >= 0.50 else { return .wait }
                if canSeek, seeks < 3 {
                    if error < -0.10 {
                        let latency = now - sent
                        let snap = max(0, position - frame.time)
                        let lead: Double
                        if Self.targetIsBuffered(error: error, ahead: frame.bufferedAhead) {
                            lead = min(2.5 * rate, max(1.2 * rate, (1.0 + min(1.0, latency)) * rate + min(0.5 * rate, snap)))
                        } else {
                            lead = min(2.5 * rate, (1.2 + min(1.0, latency)) * rate + snap)
                        }
                        return cue(target + lead, at: now, serial: frame.seekSerial)
                    }
                    if error > holdLimit {
                        return cue(target + rate, at: now, serial: frame.seekSerial)
                    }
                }
                phase = .following
                followingBehind = nil
            case .holding(let enteredAt):
                if canSeek, seeks < 3, error > holdLimit || error < -0.5 {
                    return cue(target + rate, at: now, serial: frame.seekSerial)
                }
                if error > playStartLead * rate {
                    if frame.paused { return .wait }
                    if now - enteredAt < 0.25 { return .pause }
                }
                phase = .following
                followingBehind = nil
                released = (now, frame.mediaTime)
                lastRateAt = nil
                return .play
            case .following:
                // Capture may have finished or a map may have changed since
                // the first sample. Large jumps need a fresh hidden cue.
                if canSeek, seeks < 3, abs(error) > holdLimit {
                    return cue(target + rate, at: now, serial: frame.seekSerial)
                }
                // If hidden rate catch-up fails to close a >220 ms lag (e.g.
                // AV1 decode ceiling or player rate reset), re-cue ahead into
                // cue-and-release instead of sitting behind until timeout.
                if canSeek, seeks < 3, error < -0.22 {
                    if let behind = followingBehind {
                        if now - behind.since >= 0.45 {
                            if error <= behind.error + 0.08 {
                                if deadline - now < 1.8 {
                                    deadline = max(deadline, min(7.5, now + 2.8))
                                }
                                if deadline - now >= 1.8 {
                                    return cue(target + min(2.0 * rate, 1.1 * rate + min(0.8 * rate, -error)), at: now, serial: frame.seekSerial)
                                }
                            }
                            followingBehind = (now, error)
                        }
                    } else {
                        followingBehind = (now, error)
                    }
                } else {
                    followingBehind = nil
                }
            }
            if error > 0.30, error <= holdLimit, released == nil {
                phase = .holding(since: now)
                // Do not abort an active, bounded cue-and-release countdown right
                // before the song catches up to the paused video frame.
                deadline = max(deadline, min(7.5, now + error / rate + 1.2))
                resetEvidence()
                return .pause
            }
            if frame.paused { return .play }
            // Let WebKit's media pipeline resume cleanly after .play() before
            // touching playbackRate; hammering playbackRate mid-resume flushes
            // AVFoundation's render synchronizer and freezes AV1 decode.
            if let release = released, now - release.at < 0.50 { return .wait }
            let desired: Double
            if error > tolerance {
                desired = min(4, max(0.25, rate * (1 - min(0.25, max(0.15, error * 1.5)))))
            } else if error < -tolerance {
                desired = min(4, max(0.25, rate * (1 + min(0.35, max(0.25, -error * 2)))))
            } else {
                desired = rate
            }
            if desired == rate {
                if abs(frame.rate - rate) > 0.01 {
                    lastRateAt = now
                    return .rate(rate)
                }
                return .wait
            }
            // A rate change in WebKit MSE stalls ~220 ms; only engage for
            // meaningful lag/lead and hold the rate long enough to pay back the stall.
            let rateThreshold = max(tolerance, 0.12)
            let rateCooledDown = lastRateAt.map { now - $0 >= 0.90 } ?? true
            if abs(error) > rateThreshold, abs(frame.rate - desired) >= 0.05, rateCooledDown {
                lastRateAt = now
                return .rate(desired)
            }
            return .wait
        }

        /// Whether `target` lies inside the ahead-buffered range with margin.
        private static func targetIsBuffered(error: Double, ahead: Double) -> Bool {
            if error <= 0 { return -error + 2.0 <= ahead }
            return ahead >= 1.5
        }

        private mutating func cue(_ position: Double, at now: Double, serial: Int) -> Step {
            seeks += 1
            // Give late seeks time to land, without an unbounded retry loop.
            deadline = max(deadline, min(7.5, now + 1.8))
            released = nil
            followingBehind = nil
            lastRateAt = nil
            phase = .seeking(at: now, position: position, serial: serial)
            resetEvidence()
            return .cue(position)
        }

        private mutating func resetEvidence() {
            previous = nil
            tightSince = nil
            nearSince = nil
        }
    }
}
