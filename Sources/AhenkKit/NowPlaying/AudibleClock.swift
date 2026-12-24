import Foundation

/// Projects the source clock onto what reaches the listener. Device and
/// effects delays belong to the current route, never to a recording.
public enum AudibleClock: Sendable {
    public static func totalDelay(effectsDelay: TimeInterval, outputLatency: TimeInterval, playbackRate: Double) -> TimeInterval {
        let effects = effectsDelay.isFinite ? max(0, effectsDelay) : 0
        let output = outputLatency.isFinite ? max(0, outputLatency) : 0
        let rate = playbackRate.isFinite && playbackRate > 0 ? playbackRate : 1
        return (effects + output) * rate
    }

    public static func position(
        for snapshot: NowPlayingSnapshot, at date: Date, effectsDelay: TimeInterval, outputLatency: TimeInterval
    ) -> TimeInterval {
        let delay = totalDelay(effectsDelay: effectsDelay, outputLatency: outputLatency, playbackRate: snapshot.playbackRate)
        var audible = snapshot
        audible.elapsedTime -= delay
        return audible.elapsed(at: date)
    }
}
