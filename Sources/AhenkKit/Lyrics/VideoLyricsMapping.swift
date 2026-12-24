import Foundation

/// Maps catalog timestamps (the art track) onto a playing music video.
/// The bridge normally sends normalized axes even for a counterpart.
public enum VideoLyricsMapping: Sendable {
    public typealias Segment = SongClipMap.Segment

    public static func validatedSegments(
        for clip: BridgeClip, playingVideoID: String, lyrics: SyncedLyrics, videoDuration: TimeInterval?
    ) -> [Segment]? {
        guard let other = clip.songID, other != clip.videoID,
              clip.videoID == playingVideoID || other == playingVideoID,
              !clip.segments.isEmpty, clip.segments.count <= 64 else { return nil }
        let reversed = other == playingVideoID
        let kind = SongVideoKind(youTubeType: clip.songVideoType)
        if reversed {
            // Here songSeconds and songVideoType describe the playing video.
            guard kind?.isMovingPicture == true else { return nil }
        } else {
            // Older bridges omit the type. Require a length in that case.
            guard kind == .artTrack || (clip.songVideoType == nil && clip.songSeconds != nil) else { return nil }
        }
        let songLength = reversed ? nil : clip.songSeconds
        guard let map = SongClipMap(
            clip, songID: reversed ? clip.videoID : other, videoID: playingVideoID,
            songDuration: songLength ?? 0, videoDuration: videoDuration
        ), map.segments.count == clip.segments.count, let last = map.segments.last else { return nil }

        // Providers do not always supply the album length. The last sung
        // timestamp is a lower bound, never the video's own duration.
        let sung = lyrics.lines.filter { LyricsTimeline.isSung($0.text) }
        guard let final = sung.last else { return nil }
        let span = max(final.start, final.end ?? 0, final.words.last.map { $0.end ?? $0.start } ?? 0)
        let end = songLength ?? (last.song + last.duration)
        guard end.isFinite, span.isFinite, span <= end + max(3, end * 0.02) else { return nil }
        let covered = sung.filter { line in
            map.segments.contains { line.start >= $0.song - 0.001 && line.start < $0.song + $0.duration }
        }
        guard covered.count * 2 >= sung.count else { return nil }
        return map.segments
    }

    /// A scene inserted exactly on a boundary belongs to neither phrase:
    /// the old phrase ends before it and the new one starts afterwards.
    /// A removed stretch collapses to the cut. Preserve source order at
    /// coincident timestamps, including words within a single edited line.
    public static func mapLyrics(_ lyrics: SyncedLyrics, segments: [Segment], videoDuration: TimeInterval?) -> SyncedLyrics {
        guard let map = SongClipMap(segments: segments), map.segments.count == segments.count else { return lyrics }
        let limit = videoDuration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? Double.greatestFiniteMagnitude
        func project(_ time: Double, end: Bool = false) -> Double {
            let value: Double
            if end, let previous = map.segments.last(where: { $0.song < time }) {
                value = previous.video + min(previous.duration, time - previous.song)
            } else {
                value = map.videoPosition(song: time)
            }
            return min(limit, max(0, value))
        }

        // Work backwards so starts at a collapsed cut stay strictly before
        // the next real anchor and the video's end.
        // Reserve one millisecond per collapsed start (LRC precision).
        // A cut at zero needs room on its right as well.
        var slots = lyrics.lines.reduce(0) { $0 + max(1, $1.words.count) }
        let step = min(0.001, limit / Double(slots + 1))
        func startTime(_ time: Double, before next: Double) -> Double {
            slots -= 1
            return max(Double(slots) * step, min(project(time), next - step))
        }

        var lines: [LyricLine] = []
        var nextLine = limit
        for line in lyrics.lines.reversed() {
            var nextWord = nextLine
            var words: [LyricWord] = []
            for word in line.words.reversed() {
                let start = startTime(word.start, before: nextWord)
                let end = word.end.map { min(nextWord, max(start + step, project($0, end: true))) }
                words.append(LyricWord(text: word.text, start: start, end: end))
                nextWord = start
            }
            // The line and its first word can share a start.
            let start = words.isEmpty ? startTime(line.start, before: nextLine)
                : min(nextWord, max(Double(slots) * step, project(line.start)))
            let lastWord = words.first.map { $0.end ?? ($0.start + step) } ?? start
            let end = line.end.map { min(nextLine, max(start + step, lastWord, project($0, end: true))) }
            lines.append(LyricLine(start: start, end: end, text: line.text, words: words.reversed()))
            nextLine = start
        }
        return SyncedLyrics(lines: lines.reversed())
    }
}
