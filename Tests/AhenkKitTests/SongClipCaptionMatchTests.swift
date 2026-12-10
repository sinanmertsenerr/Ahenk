import Testing
@testable import AhenkKit

/// Words shaped as a caption track: one line every few seconds, every word
/// of it timed.
private func caption(_ texts: [(time: Double, text: String)]) -> [RecognizedWord] {
    texts.map { RecognizedWord(text: $0.text, start: $0.time, end: $0.time + 0.5) }
}

private let lines = [
    LyricLine(start: 10.0, end: 12.5, text: "Yalnız kalmadım işte"),
    LyricLine(start: 20.0, end: 22.5, text: "Sen yanımda olmayınca"),
    LyricLine(start: 30.0, end: 32.5, text: "Sensiz daha iyi"),
    LyricLine(start: 40.0, end: 42.5, text: "Bensiz daha iyi"),
    LyricLine(start: 50.0, end: 52.5, text: "Bir daha bakma ardına"),
    LyricLine(start: 60.0, end: 62.5, text: "Gözlerimde yaş kalmasın"),
]

private func sungWords(_ shift: Double, upTo: [Double] = [10, 20, 30, 40, 50, 60]) -> [RecognizedWord] {
    var words: [RecognizedWord] = []
    for line in lines where upTo.contains(line.start) {
        for word in line.text.split(separator: " ") {
            words.append(RecognizedWord(text: String(word), start: line.start + shift, end: line.start + shift + 0.5))
        }
    }
    return words
}

@Suite("A clip's captions say where the song falls in it")
struct SongClipCaptionMatchTests {
    @Test("A +4.2 s intro and a 24 s outro the video does not share")
    func introAndOutro() throws {
        let clip = sungWords(4.2)
        let playing = sungWords(0)
        let match = try #require(SongClipCaptionMatch.match(
            clipWords: clip, songWords: playing, lines: lines, clipDuration: 223, songDuration: 199, songOutro: nil,
            allowed: -4...28, lengths: SongClip.possibleLengths(songDuration: 199, videoDuration: 223)
        ))
        #expect(abs(match.offset - 4.2) < 1)
        #expect(match.isConfident && match.words >= 8 && match.lines >= 4)
        // The singing stops half a second after its last word (it starts at
        // 60 s): the 4 s of intro and 20 s of outro are not shared.
        #expect(abs(match.length - 60.5) < 1.5, "the song's sung part is what they share")
        #expect(match.sungEnd > 64 && match.sungEnd < 66)
    }

    @Test("The playing video's own captions say where its recording ends")
    func songOutro() throws {
        var clip = sungWords(4.2)
        clip.append(RecognizedWord(text: "kalmadım", start: 200, end: 201))
        // The playing recording's captions stop at 63 s while it is 199 s long.
        let playing = sungWords(0) + [RecognizedWord(text: "x", start: 63, end: 64)]
        let match = try #require(SongClipCaptionMatch.match(
            clipWords: clip, songWords: playing, lines: lines, clipDuration: 223, songDuration: 199, songOutro: 136,
            allowed: -4...28, lengths: SongClip.possibleLengths(songDuration: 199, videoDuration: 223)
        ))
        #expect(abs(match.offset - 4.2) < 1)
        #expect(abs(match.length - 63) < 1.5, "the recording goes on long after its last word")
        // Even without an explicit songOutro, a stray spoken word in the clip's
        // outro does not override where both tracks' singing ended.
        let withoutExplicitOutro = try #require(SongClipCaptionMatch.match(
            clipWords: clip, songWords: playing, lines: lines, clipDuration: 223, songDuration: 199, songOutro: nil,
            allowed: -4...28, lengths: SongClip.possibleLengths(songDuration: 199, videoDuration: 223)
        ))
        #expect(abs(withoutExplicitOutro.offset - 4.2) < 1)
        #expect(abs(withoutExplicitOutro.length - 64) < 1.5)
    }

    @Test("A long cinematic intro keeps late song lyrics and ignores intro dialogue")
    func longCinematicIntro() throws {
        let lateLines = [
            LyricLine(start: 20.0, end: 22.5, text: "Yalnız kalmadım işte"),
            LyricLine(start: 50.0, end: 52.5, text: "Sen yanımda olmayınca"),
            LyricLine(start: 90.0, end: 92.5, text: "Sensiz daha iyi"),
            LyricLine(start: 130.0, end: 132.5, text: "Bensiz daha iyi"),
            LyricLine(start: 160.0, end: 162.5, text: "Bir daha bakma ardına"),
            LyricLine(start: 185.0, end: 187.5, text: "Gözlerimde yaş kalmasın"),
        ]
        // 55 s cinematic intro with dialogue before the song begins; clip is 260 s, song is 199 s.
        var clip: [RecognizedWord] = [
            RecognizedWord(text: "konuşma", start: 5, end: 6),
            RecognizedWord(text: "sahne", start: 18, end: 19),
            RecognizedWord(text: "başlıyor", start: 35, end: 36),
        ]
        for line in lateLines {
            for word in line.text.split(separator: " ") {
                clip.append(RecognizedWord(text: String(word), start: line.start + 55.0, end: line.start + 55.5))
            }
        }
        let match = try #require(SongClipCaptionMatch.match(
            clipWords: clip, songWords: [], lines: lateLines, clipDuration: 260, songDuration: 199, songOutro: nil,
            allowed: -4...65, lengths: SongClip.possibleLengths(songDuration: 199, videoDuration: 260)
        ))
        #expect(abs(match.offset - 55.0) < 1.0)
        #expect(match.isConfident)
        // Late lyrics at song 185 s (clip 240 s) must not be clipped by a wrong-sign bound.
        #expect(match.sungEnd > 239 && match.sungEnd < 242)
        #expect(abs(match.length - 185.5) < 1.5)
    }

    @Test("Line-level written captions do not bias the offset early")
    func writtenLineLevelCaptions() throws {
        // One RecognizedWord per whole caption line (as YouTube written captions arrive).
        let lineLevelClip = lines.map { line in
            RecognizedWord(text: line.text, start: line.start + 4.2, end: (line.end ?? line.start + 2.5) + 4.2)
        }
        let match = try #require(SongClipCaptionMatch.match(
            clipWords: lineLevelClip, songWords: [], lines: lines, clipDuration: 223, songDuration: 199, songOutro: nil,
            allowed: -4...28, lengths: SongClip.possibleLengths(songDuration: 199, videoDuration: 223)
        ))
        #expect(abs(match.offset - 4.2) < 0.25, "expected +4.2 s without line-pacing bias, got \(match.offset)")
        #expect(match.isConfident)
    }

    @Test("A word said nowhere in the song, and a scene in between: not passed as the place")
    func refusesNonsense() throws {
        // Random words at random times.
        let noise = (0..<200).map { RecognizedWord(text: "zq\($0)", start: Double($0) * 0.9, end: Double($0) * 0.9 + 0.4) }
        #expect(SongClipCaptionMatch.match(
            clipWords: noise, songWords: [], lines: lines, clipDuration: 223, songDuration: 199, songOutro: nil,
            allowed: -4...28, lengths: nil
        ) == nil)
        // A caption of another language.
        let other = sungWords(4.2).map { RecognizedWord(text: "wq\($0.text.count)", start: $0.start, end: $0.end) }
        #expect(SongClipCaptionMatch.match(
            clipWords: other, songWords: [], lines: lines, clipDuration: 223, songDuration: 199, songOutro: nil,
            allowed: -4...28, lengths: nil
        ) == nil)
        // A live take of another length: refused by the lengths.
        let live = sungWords(4.2)
        #expect(SongClipCaptionMatch.match(
            clipWords: live, songWords: [], lines: lines, clipDuration: 420, songDuration: 199, songOutro: nil,
            allowed: 0...221, lengths: SongClip.possibleLengths(songDuration: 199, videoDuration: 420)
        ) == nil)
        #expect(SongClipCaptionMatch.match(
            clipWords: [], songWords: [], lines: lines, clipDuration: 223, songDuration: 199, songOutro: nil,
            allowed: -4...28, lengths: nil
        ) == nil)
    }
}
