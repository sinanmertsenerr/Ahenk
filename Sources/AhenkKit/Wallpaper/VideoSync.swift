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

    /// Clamps a decoder micro-slew rate safely within ±12% of the song's nominal
    /// rate and within valid HTMLMediaElement bounds (`0.25...4.0`).
    public static func clampedPlaybackRate(_ desired: Double, nominal: Double) -> Double {
        let base = nominal.isFinite && nominal > 0 ? min(4.0, max(0.25, nominal)) : 1.0
        guard desired.isFinite, desired > 0 else { return base }
        let low = max(0.25, base * 0.88)
        let high = min(4.0, base * 1.12)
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
                let clamped = VideoSync.clampedPlaybackRate(desired, nominal: base)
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
            let fromDistance: Double
            let fromDiscontinuity: Bool
        }

        private var drift: (positive: Bool, since: Date)?
        private var lastCorrection: Date?
        private var attempts = 0
        private var settledSince: Date?
        private var lead = 0.18
        private var landing: Landing?
        private var appliedRate: Double?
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
            let deadband = coarse ? 0.14 : 0.06
            let hardSeekThreshold = coarse ? 0.45 : 0.35
            let rapidSettleThreshold = coarse ? 0.22 : 0.14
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
                landing = nil
                lastCorrection = nil
                rapidSettleUntil = now.addingTimeInterval(2.5)
                rapidSnapped = false
            }
            var postSeekRapidSnap = false
            if let landing, let lastCorrection {
                let age = now.timeIntervalSince(lastCorrection)
                guard age >= 0.45 else { return .none }
                self.landing = nil
                if age < 1.5, rate == landing.rate, distance < 0.75 {
                    let targetDrift = abs(target - landing.target - age * rate)
                    if !coarse, targetDrift < 0.08 {
                        lead = min(0.60, max(0, lead - error / rate))
                    } else if coarse, targetDrift < 0.25, distance > 0.10 {
                        // Bounded damped calibration so MediaRemote never stays
                        // stuck ahead or behind after a landing overshoot.
                        lead = min(0.45, max(0, lead - (error / rate) * 0.6))
                    }
                }
                let wasBigSeek = landing.fromDiscontinuity || landing.fromDistance + 1e-9 >= hardSeekThreshold
                let madeProgress = landing.fromDistance >= 0.5
                    ? distance < landing.fromDistance * 0.5
                    : distance < landing.fromDistance - 0.05
                if wasBigSeek, madeProgress, !rapidSnapped,
                   let rapidSettleUntil, now <= rapidSettleUntil,
                   distance + 1e-9 >= rapidSettleThreshold {
                    postSeekRapidSnap = true
                }
            }
            if distance <= deadband + 1e-9 {
                drift = nil
                if settledSince == nil { settledSince = now }
                if let settledSince, now.timeIntervalSince(settledSince) >= 1 { attempts = 0 }
                return restoreRate(rate)
            }
            settledSince = nil
            if discontinuity || postSeekRapidSnap || distance + 1e-9 >= hardSeekThreshold {
                drift = nil
                guard attempts < 3 else { return restoreRate(rate) }
                if !postSeekRapidSnap,
                   let lastCorrection, now.timeIntervalSince(lastCorrection) < (attempts == 1 ? 2 : 6) {
                    return restoreRate(rate)
                }
                if postSeekRapidSnap { rapidSnapped = true }
                lastCorrection = now
                attempts += 1
                landing = Landing(target: target, rate: rate, fromDistance: distance, fromDiscontinuity: discontinuity)
                appliedRate = nil
                let position = target + lead * rate
                return .seek(duration.map { min(position, $0 - 0.1) } ?? position)
            }
            // Count elapsed time, not callbacks. Coarse clocks must agree
            // across more than one MediaRemote reporting interval.
            if drift?.positive != (error > 0) {
                drift = (error > 0, now)
                return restoreRate(rate)
            }
            guard let drift, now.timeIntervalSince(drift.since) + 1e-9 >= (coarse ? 0.55 : 0.25) else { return .none }
            let desired = rate * (1 - min(0.12, max(-0.12, error / 1.8)))
            if let appliedRate, abs(desired - appliedRate) < 0.005 { return .none }
            appliedRate = desired
            return .setRate(desired)
        }

        private mutating func restoreRate(_ rate: Double) -> Action {
            guard appliedRate != nil else { return .none }
            appliedRate = nil
            return .setRate(rate)
        }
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
