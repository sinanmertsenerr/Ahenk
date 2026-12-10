import Foundation

/// Where a song falls in its music video, from words alone: the lines of
/// the video's own caption track (timed for this very video) lined up with
/// the song's timed lyrics, which then end where the video's sung words do.
///
/// Same votes as `LyricShiftEstimator`: a line heard at 40 s whose lyrics
/// put it at 35 is a vote for the video starting 5 s into the song (the
/// album's timing is what the lyrics carry). Unlike it, the votes are kept
/// with the place they came from, so how far the shared content runs can be
/// told as well: the last sung line of the video gives where the overlap
/// ends, which is what the clip's outro begins after.
public enum SongClipCaptionMatch: Sendable {
    /// The offset (how far into the video the song's first second is, as
    /// `SongClipMap.offset`), and how much of the song the video shares
    /// from there (its sung part, the song's own end at most).
    public struct Match: Sendable, Equatable {
        public var offset: TimeInterval
        public var length: TimeInterval
        public var lines: Int
        public var words: Int
        public var score: Double
        public var rivalScore: Double
        public var isConfident: Bool
        /// How far into the video the sung part ends.
        public var sungEnd: TimeInterval
    }

    public static let minimumLines = 4
    public static let minimumWords = 8
    /// The answer collects this many times what the best other one does.
    public static let minimumLead = 2.0
    /// Lines and words kept this share of the words heard.
    public static let minimumKeptShare = 0.4
    static let step = 0.5
    static let tolerance = 0.75
    static let rivalDistance = 2.0
    /// A word's line ends this far after its own start when the caption
    /// carries no end: lines are short.
    public static let lineTail = 3.0

    /// - Parameters:
    ///   - clipWords: the words heard in the video, at the video's times.
    ///   - songWords: the same for the video the song plays in, when there
    ///     is one (`[]` otherwise): the sung part of it ends the song.
    ///   - lines: the song's timed lyrics.
    ///   - songOutro: how long the playing recording goes on after its last
    ///     sung word, when known.
    ///   - allowed: the offsets that are possible at all.
    public static func match(
        clipWords: [RecognizedWord], songWords: [RecognizedWord], lines: [LyricLine],
        clipDuration: TimeInterval?, songDuration: TimeInterval, songOutro: TimeInterval?,
        allowed: ClosedRange<TimeInterval>, lengths: ClosedRange<TimeInterval>?
    ) -> Match? {
        struct Place {
            var key: String
            var time: Double
            var line: Int
            var position: Int
        }
        let sung = lines.filter { LyricsTimeline.isSung($0.text) }.sorted { $0.start < $1.start }
        guard sung.count >= minimumLines, !clipWords.isEmpty else { return nil }
        var places: [Place] = []
        for (index, line) in sung.enumerated() {
            let keys = LyricAligner.words(of: line.text)
            guard !keys.isEmpty else { continue }
            let next = index + 1 < sung.count ? sung[index + 1].start : line.start + 4
            let room = max(0.2, min(line.end ?? next, next) - line.start)
            let span = min(room, 0.45 * Double(keys.count) + 0.3)
            for (position, key) in keys.enumerated() {
                places.append(Place(key: key, time: line.start + span * Double(position) / Double(keys.count), line: index, position: position))
            }
        }
        guard !places.isEmpty else { return nil }

        struct Vote {
            var shift: Double
            var weight: Double
            var place: Int
            /// Where in the video the word was heard.
            var at: Double
            var end: Double
            var word: Int
        }
        var votes: [Vote] = []
        var heardWordCount = 0
        for word in clipWords where word.start.isFinite {
            let wordEnd = word.end.isFinite && word.end > word.start ? word.end : word.start + lineTail
            let keys = LyricAligner.words(of: word.text)
            // Written captions arrive as one line-level entry containing several
            // words: distribute their timestamps along the line's span with the
            // same pacing as `places` so later words do not skew the shift early.
            let lineSpan: Double
            if keys.count > 1 {
                let room = word.end.isFinite && word.end > word.start ? max(0.2, word.end - word.start) : 4.0
                lineSpan = min(room, 0.45 * Double(keys.count) + 0.3)
            } else {
                lineSpan = 0
            }
            for (position, key) in keys.enumerated() {
                let matches = places.indices.filter { LyricAligner.similarity(places[$0].key, key) >= LyricAligner.fuzzyThreshold }
                // A word says nothing unless this song has it somewhere.
                guard !matches.isEmpty else { continue }
                let wordTime = word.start + (keys.count > 1 ? lineSpan * Double(position) / Double(keys.count) : 0)
                for place in matches {
                    let shift = wordTime - places[place].time
                    if !allowed.contains(shift) { continue }
                    votes.append(Vote(shift: shift, weight: 1 / Double(matches.count), place: place, at: wordTime, end: wordEnd, word: heardWordCount))
                }
                // Each word in the lyrics heard in the video counts as one heard word.
                heardWordCount += 1
            }
        }
        guard !votes.isEmpty else { return nil }

        var tally: [Int: Double] = [:]
        for vote in votes { tally[Int((vote.shift / step).rounded()), default: 0] += vote.weight }
        func around(_ slot: Int) -> Double { (tally[slot - 1] ?? 0) + (tally[slot] ?? 0) + (tally[slot + 1] ?? 0) }
        guard let best = tally.keys.max(by: { (around($0), -$0) < (around($1), -$1) }) else { return nil }
        let center = Double(best) * step
        // The rival is a distinct peak, not the answer's own skirt: a vote
        // a tolerance away still belongs to the answer, and counting it as
        // a rival halves the lead of every honest match.
        let rival = tally.keys
            .filter { abs(Double($0) * step - center) >= rivalDistance }
            .map { slot -> Double in
                [-1, 0, 1].reduce(0) { sum, delta in
                    let neighbor = slot + delta
                    return abs(Double(neighbor) * step - center) <= tolerance ? sum : sum + (tally[neighbor] ?? 0)
                }
            }.max() ?? 0

        let agreeing = votes.filter { abs($0.shift - center) <= tolerance }
        // A line's shift is that of its earliest heard word.
        var byLine: [Int: Vote] = [:]
        for vote in agreeing {
            let line = places[vote.place].line
            if let known = byLine[line], places[known.place].position <= places[vote.place].position { continue }
            byLine[line] = vote
        }
        let lineShifts = byLine.values.map(\.shift).sorted()
        guard !lineShifts.isEmpty else { return nil }
        let shift = lineShifts[lineShifts.count / 2]
        let lineCount = byLine.count
        let wordCount = Set(agreeing.map(\.word)).count
        let score = around(best)

        // How much of what was heard is explained: a caption track of some
        // other language lines few of its words up with the lyrics.
        let left = max(0, heardWordCount - wordCount)
        guard wordCount >= minimumWords, lineCount >= minimumLines,
              Double(wordCount) >= minimumKeptShare * Double(wordCount + left)
        else { return nil }
        let isConfident = score >= rival * minimumLead

        // Where the sung part ends: a clip word at clip time `t` belongs to the
        // song (`0...songDuration`) when `t - shift` falls inside it; a word
        // from the playing song's own captions is already in song time.
        func clipBelongsInSong(at: TimeInterval) -> Bool { at >= shift - 1 && at <= songDuration + shift + 1 }
        func songBelongsInSong(at: TimeInterval) -> Bool { at >= -1 && at <= songDuration + 1 }
        let sungClip = clipWords.filter { $0.start.isFinite && clipBelongsInSong(at: $0.start) }
        guard !sungClip.isEmpty else { return nil }
        func lastEnd(_ words: [RecognizedWord]) -> Double? {
            words.map { $0.end.isFinite && $0.end > $0.start ? $0.end : $0.start + lineTail }.max()
        }
        let lastSong = songWords.filter { $0.start.isFinite && songBelongsInSong(at: $0.start) }
        let matchedClipEnd = agreeing.map(\.end).max()
        var sungEndSong: Double
        if let songEnd = lastEnd(lastSong), let clipEnd = lastEnd(sungClip) {
            // The two tracks heard the same words: where both stop singing is
            // the sung end. A word the clip alone heard past the song's last
            // word is a spoken outro unless it actually matched the lyrics.
            sungEndSong = min(songEnd, clipEnd - shift)
            if let matchedClipEnd, matchedClipEnd - shift > songEnd + 4 {
                sungEndSong = matchedClipEnd - shift
            }
        } else if let clipEnd = lastEnd(sungClip) {
            // Without song captions, ignore spoken outro words in the clip that
            // trail well past the last matched lyric line.
            if let matchedClipEnd, clipEnd > matchedClipEnd + 8 {
                sungEndSong = matchedClipEnd - shift
            } else {
                sungEndSong = clipEnd - shift
            }
        } else if let songEnd = lastEnd(lastSong) {
            sungEndSong = songEnd
        } else {
            sungEndSong = songDuration
        }
        if let songOutro { sungEndSong = min(sungEndSong, songDuration - songOutro) }
        // The song's own length is where its sung words stop (a solo, a
        // fade after them): the video shares no more than that. The sung
        // end in the video never passes the clip's own end either.
        let shared = max(0, sungEndSong - max(0, -shift))
        var shared2 = min(shared, songDuration)
        if let clipDuration { shared2 = min(shared2, clipDuration - max(0, shift)) }
        let length = shared2
        // How long the two are the same recording at all: once the clip's
        // intro (`max(0, shift)`) is accounted for, a clip still much longer
        // than the song is another take (a live version, an extended remix)
        // and is refused by the same slack `SongClip.possibleLengths` allows.
        if lengths != nil, let clipDuration {
            let slack = max(15, 0.25 * min(songDuration, clipDuration))
            guard clipDuration - max(0, shift) <= songDuration + slack else { return nil }
        }
        return Match(
            offset: shift, length: length, lines: lineCount, words: wordCount, score: score, rivalScore: rival,
            isConfident: isConfident, sungEnd: sungEndSong + shift
        )
    }
}
