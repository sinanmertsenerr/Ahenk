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
    // A single 24/25 fps frame plus clock jitter is cheaper to leave
    // alone than to stall the renderer for another seek.
    private static let seekTolerance: TimeInterval = 0.06

    /// Changing WebKit playback rate itself stalls playback. Use the
    /// song's rate, and seek only on sustained drift or a discontinuity.
    public struct Tracking: Sendable {
        private var drift: (positive: Bool, since: Date)?
        private var lastCorrection: Date?
        private var attempts = 0
        // With muted audio running, WebKit typically resumes about 420 ms
        // after an in-buffer seek. Learn this player's actual delay once
        // frames are moving again. This is independent of the song offset.
        private var lead = 0.42
        private var landing: (target: Double, rate: Double)?

        public init() {}

        public mutating func correction(
            time: TimeInterval, target: TimeInterval, duration: TimeInterval?, rate: Double, now: Date
        ) -> TimeInterval? {
            guard time.isFinite, target.isFinite, rate.isFinite, rate > 0,
                  duration.map({ target < $0 - 0.1 }) ?? true else { return nil }
            let error = time - target
            if let landing, let lastCorrection {
                let age = now.timeIntervalSince(lastCorrection)
                guard age >= 0.55 else { return nil }
                self.landing = nil
                if age < 1.2, rate == landing.rate,
                   abs(target - landing.target - age * rate) < 0.08,
                   abs(error) > seekTolerance {
                    lead = min(0.75, max(0, lead - error / rate))
                }
            }
            if abs(error) <= seekTolerance {
                drift = nil
                attempts = 0
                return nil
            }
            // Timer ticks and immediate refreshes can coincide. Demand
            // persistence in wall time, not a count of callbacks. Large
            // seeks and scene changes still move the picture immediately.
            if drift?.positive != (error > 0) { drift = (error > 0, now) }
            if abs(error) < 0.25, let drift {
                let patience = abs(error) < 0.1 ? 0.45 : 0.18
                guard now.timeIntervalSince(drift.since) >= patience else { return nil }
            }
            // Bound retries on a struggling decoder. A new seek or map
            // resets the tracker, bypassing the cooldown.
            if let lastCorrection, now.timeIntervalSince(lastCorrection) < (attempts >= 2 ? 3 : 0.55) { return nil }
            drift = nil
            lastCorrection = now
            attempts += 1
            landing = (target, rate)
            let position = max(0, target + lead * rate)
            return duration.map { min(position, max(0, $0 - 0.1)) } ?? position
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
