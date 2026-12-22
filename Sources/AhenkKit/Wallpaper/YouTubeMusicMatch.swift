import Foundation

/// One result of a YouTube Music search, as YouTube itself describes it.
public struct YouTubeMusicEntry: Hashable, Sendable, Codable {
    /// What YouTube says the upload is.
    public enum Kind: String, Sendable, Codable {
        /// The artist's or label's own video of the song.
        case officialVideo
        /// The label's recording over the cover (an "art track").
        case artTrack
        /// Somebody else's upload: a copy, a lyric video, an edit.
        case userUpload
    }

    public var id: String
    public var title: String
    /// The artists YouTube credits, in its order.
    public var artists: [String]
    public var duration: TimeInterval?
    public var kind: Kind

    public init(id: String, title: String, artists: [String], duration: TimeInterval?, kind: Kind) {
        self.id = id
        self.title = title
        self.artists = artists
        self.duration = duration
        self.kind = kind
    }

    public var video: YouTubeVideo {
        YouTubeVideo(
            id: id, title: title, channel: artists.joined(separator: ", "), duration: duration,
            isOfficialArtistChannel: kind != .userUpload, isArtTrack: kind == .artTrack
        )
    }
}

/// What YouTube Music lists for words somebody typed, as its own search
/// page does: the result it puts on top, its songs and its videos.
public struct YouTubeMusicResults: Hashable, Sendable, Codable {
    /// The site's top result when it is something that plays (a song or a
    /// video); `nil` when it is an artist, an album or a playlist, or the
    /// site's page could not be read.
    public var top: YouTubeMusicEntry?
    public var songs: [YouTubeMusicEntry]
    public var videos: [YouTubeMusicEntry]

    public init(top: YouTubeMusicEntry? = nil, songs: [YouTubeMusicEntry] = [], videos: [YouTubeMusicEntry] = []) {
        self.top = top
        self.songs = songs
        self.videos = videos
    }
}

/// The song's own video, as YouTube files it.
public struct YouTubeMusicMatch: Hashable, Sendable, Codable {
    public var entry: YouTubeMusicEntry?

    public init(entry: YouTubeMusicEntry?) {
        self.entry = entry
    }
}

/// Pairs a song with its video the way YouTube does, instead of guessing
/// from titles. YouTube Music's search says of every result whether it is
/// an official music video, the label's recording (an "art track") or
/// somebody's upload, and credits its artists one by one; a plain YouTube
/// search says none of that, so a fan's copy named after the song used to
/// beat the real video named after something else.
///
/// The rules, in order:
/// 1. An **official music video** by the song's artists that is named
///    after the song, or (for a song with several artists) by at least two
///    of them and exactly as long as the song: a session or a series
///    titles its video after itself.
///    When that video is far from the song's length and an upload named
///    after the song and its artists is much closer, the upload is the
///    video (`closerUpload`).
/// 2. Else the **label's recording** of the song (its cover as a still):
///    the right song without a video beats another song's video.
/// 3. Else nothing: the caller falls back to ranking a plain search.
///
/// No account and no key: the same public search the site's own pages use.
public final class YouTubeMusicMatcher: Sendable {
    static let lifetime: TimeInterval = 30 * 86_400
    static let missLifetime: TimeInterval = 86_400
    static let endpoint = URL(string: "https://music.youtube.com/youtubei/v1/search?prettyPrint=false")!
    /// The site's own filters for "videos" and for "songs".
    static let videosFilter = "EgWKAQIQAWoMEA4QChADEAQQCRAF"
    static let songsFilter = "EgWKAQIIAWoMEA4QChADEAQQCRAF"

    private let fetcher: any HTTPFetching
    private let region: @Sendable () -> String
    private let cache: CatalogCache
    private let clock: @Sendable () -> Date
    private static let log = AhenkLogger(category: "wallpaper")

    public init(
        fetcher: any HTTPFetching,
        region: @escaping @Sendable () -> String,
        cache: CatalogCache = CatalogCache(directory: nil),
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fetcher = fetcher
        self.region = region
        self.cache = cache
        self.clock = clock
    }

    /// The song's video (or its recording), or `nil` when YouTube Music
    /// has neither or cannot be asked. When `forPlayingClip` is true, the
    /// source is already playing a video clip of known length, so exact
    /// length matches are preferred even among non-OMV uploads of the song.
    public func match(title: String, artist: String, duration: TimeInterval?, forPlayingClip: Bool = false) async -> YouTubeMusicEntry? {
        let names = VideoRanking.artistNames(artist)
        let core = TrackMatching.coreTitle(title)
        guard !core.isEmpty, let whole = names.first else { return nil }
        let mode = forPlayingClip ? "clip" : "song"
        let key = "ytm-match:v6:\(mode):\(whole)|\(core)|\(Int((duration ?? 0).rounded()))"
        if let stored = cache.value(YouTubeMusicMatch.self, forKey: key, maxAge: Self.lifetime, now: clock()) {
            if let entry = stored.entry { return entry }
            if cache.value(YouTubeMusicMatch.self, forKey: key, maxAge: Self.missLifetime, now: clock()) != nil { return nil }
        }
        let query = "\(artist) \(WallpaperRequest.plainTitle(title))"
        guard let videos = await search(query, filter: Self.videosFilter) else { return nil }
        var effectiveArtist = artist
        var recording: YouTubeMusicEntry?
        var found = await pickVerifiedVideo(
            among: videos, title: title, artist: effectiveArtist, duration: duration, forPlayingClip: forPlayingClip
        )
        if found == nil, let topMatch = await topConsensusVideo(
            among: videos, query: query, title: title, artist: effectiveArtist, duration: duration
        ) {
            found = topMatch
        }
        if found == nil, !forPlayingClip, let songs = await search(query, filter: Self.songsFilter) {
            recording = Self.recording(among: songs, title: title, artist: artist, duration: duration)
            // The recording credits everyone on the song; a player may
            // have named only the first artist. Look for the video again
            // with all of them (a session's video is found by its artists).
            if let recording, recording.artists.count > 1 {
                effectiveArtist = recording.artists.joined(separator: ", ")
                found = await pickVerifiedVideo(
                    among: videos, title: title, artist: effectiveArtist, duration: duration, forPlayingClip: false
                )
            }
            if found == nil { found = recording }
        }
        cache.store(YouTubeMusicMatch(entry: found), forKey: key, onDisk: true, now: clock())
        return found
    }

    struct RealInfo: Sendable {
        var title: String
        var channel: String
    }

    /// Verifies candidate videos against their real YouTube title and channel
    /// (oEmbed). YouTube Music files many fan lyric/TikTok/audio uploads as
    /// `MUSIC_VIDEO_TYPE_OMV` under the song's clean name, often closer in
    /// length to the studio track than the real official video with an intro.
    private func pickVerifiedVideo(
        among videos: [YouTubeMusicEntry], title: String, artist: String, duration: TimeInterval?, forPlayingClip: Bool
    ) async -> YouTubeMusicEntry? {
        let candidates = Self.videoCandidates(
            among: videos, title: title, artist: artist, duration: duration, includeExactUploads: forPlayingClip
        )
        guard !candidates.isEmpty else { return nil }
        let names = VideoRanking.artistNames(artist)
        var disqualified: [YouTubeMusicEntry] = []
        var verified: [(entry: YouTubeMusicEntry, info: RealInfo?, order: Int)] = []
        for (order, candidate) in candidates.prefix(4).enumerated() {
            guard !Task.isCancelled else { return nil }
            let info = await realInfo(of: candidate.id)
            if let info, Self.isNotTheVideo(info.title, songTitle: title) {
                Self.log.info("YouTube's video for the song is \u{201C}\(info.title)\u{201D} (\(info.channel)); skipping")
                disqualified.append(candidate)
                continue
            }
            verified.append((candidate, info, order))
        }
        if let chosen = Self.bestVerified(
            verified, title: title, names: names, duration: duration, forPlayingClip: forPlayingClip
        ) {
            if !forPlayingClip, chosen.kind == .officialVideo,
               let stand = Self.closerUpload(than: chosen, among: videos, title: title, artist: artist, duration: duration) {
                if let info = await realInfo(of: stand.id), Self.isNotTheVideo(info.title, songTitle: title) {
                    return chosen
                }
                return stand
            }
            return chosen
        }
        // Every OMV candidate was disqualified as a lyric/audio/fan edit:
        // check whether a clean re-upload of the real video sits above it.
        for bad in disqualified {
            if let stand = Self.uploadAbove(bad, among: videos, title: title, artist: artist, duration: duration) {
                if let info = await realInfo(of: stand.id), Self.isNotTheVideo(info.title, songTitle: title) { continue }
                return stand
            }
        }
        return nil
    }

    /// When an official video uses a different spelling or alternate title
    /// than the studio song (for example "B2LA" vs "BACK2LA"), YouTube Music's
    /// unfiltered Top Result and filtered Videos #1 often agree on the exact
    /// same official music video of the same artist and length.
    private func topConsensusVideo(
        among videos: [YouTubeMusicEntry], query: String, title: String, artist: String, duration: TimeInterval?
    ) async -> YouTubeMusicEntry? {
        guard let firstVideo = videos.first, firstVideo.kind == .officialVideo else { return nil }
        let names = VideoRanking.artistNames(artist)
        guard Self.sharedArtists(firstVideo, names: names) > 0,
              !Self.isNotTheVideo(firstVideo.title, songTitle: title),
              let song = duration, song > 30, let length = firstVideo.duration, abs(length - song) <= 10
        else { return nil }
        guard let top = await ask(query, filter: nil).flatMap(Self.topEntry(from:)),
              top.kind == .officialVideo, top.id == firstVideo.id
        else { return nil }
        if let info = await realInfo(of: firstVideo.id), Self.isNotTheVideo(info.title, songTitle: title) {
            Self.log.info("YouTube's top video for the song is \u{201C}\(info.title)\u{201D} (\(info.channel)); skipping")
            return nil
        }
        return firstVideo
    }

    /// Picks the strongest oEmbed-verified candidate. For a song, genuine
    /// artist/VEVO channels and explicit official-video markers outrank
    /// third-party uploads even when a fan copy is slightly closer in length.
    /// For an already-playing clip, matching the playing video's exact length
    /// takes priority.
    static func bestVerified(
        _ verified: [(entry: YouTubeMusicEntry, info: RealInfo?, order: Int)],
        title: String, names: [String], duration: TimeInterval?, forPlayingClip: Bool
    ) -> YouTubeMusicEntry? {
        let core = TrackMatching.coreTitle(title)
        var best: (entry: YouTubeMusicEntry, score: Double, order: Int)?
        for item in verified {
            let entry = item.entry
            let named = Self.titleMatches(core: core, in: TrackMatching.normalized(entry.title)).matched
            let diff = duration.flatMap { song in entry.duration.map { abs($0 - song) } }
            let channel = item.info.map { VideoRanking.channelMatch($0.channel, names: names) }
            let marker = item.info.map { VideoRanking.markerStrength(TrackMatching.normalized($0.title)) } ?? 0
            let ownChannel = (channel?.isArtist == true) || (channel?.isVEVO == true) || (channel?.sharesName == true)

            var score = named ? 20.0 : 0.0
            if entry.kind == .officialVideo { score += 4.0 }
            if channel?.isVEVO == true { score += 8.0 }
            else if channel?.isArtist == true { score += 7.0 }
            else if channel?.sharesName == true { score += 5.0 }
            score += marker * 1.5

            if forPlayingClip {
                if let diff {
                    if diff <= 3 { score += 18.0 }
                    else if diff <= 6 { score += 10.0 }
                    else { score -= min(12.0, diff / 10.0) }
                }
            } else {
                // Real official videos often add an intro or outro; do not let
                // a small length advantage override an artist/VEVO channel.
                if let diff {
                    if diff <= 6 { score += 3.0 }
                    else if diff <= 25 { score += 2.0 }
                    else if diff <= 65 { score += 1.0 }
                    else { score -= min(6.0, (diff - 65.0) / 15.0) }
                }
                if !ownChannel && marker == 0 { score -= 2.0 }
            }
            // Mild preference for YouTube Music's own ordering on near-ties.
            score -= Double(item.order) * 0.25

            if let current = best {
                if score > current.score || (score == current.score && item.order < current.order) {
                    best = (entry, score, item.order)
                }
            } else {
                best = (entry, score, item.order)
            }
        }
        guard var winner = best?.entry else { return nil }
        if forPlayingClip && winner.kind == .userUpload { winner.kind = .officialVideo }
        return winner
    }

    /// The upload's real title and channel on YouTube itself (its public
    /// oEmbed answer).
    private func realInfo(of id: String) async -> RealInfo? {
        guard let url = URL(string: "https://www.youtube.com/oembed?format=json&url=https%3A%2F%2Fwww.youtube.com%2Fwatch%3Fv%3D\(id)"),
              let (data, status) = try? await fetcher.get(url), status == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let title = object["title"] as? String, !title.isEmpty
        else { return nil }
        return RealInfo(title: title, channel: (object["author_name"] as? String) ?? "")
    }

    // MARK: The rules

    /// How many of the song's artists `entry` credits.
    static func sharedArtists(_ entry: YouTubeMusicEntry, names: [String]) -> Int {
        // The first name is the whole credit ("a and b"); its parts follow.
        let parts = names.count > 1 ? Array(names.dropFirst()) : names
        let credited = entry.artists.map(TrackMatching.normalized)
        return parts.filter { part in
            credited.contains { $0 == part || VideoRanking.contains(words: part, in: $0) || VideoRanking.contains(words: $0, in: part) }
        }.count
    }

    /// Another take of the song (live, a remix, an acoustic version) that
    /// the song's own title does not announce.
    static func isAnotherTake(_ videoTitle: String, songTitle: String) -> Bool {
        let song = TrackMatching.normalized(songTitle)
        let text = TrackMatching.normalized(videoTitle)
        let takes = ["live", "canli", "konser", "concert", "remix", "akustik", "acoustic", "cover", "slowed", "sped up", "speed up",
                     "nightcore", "karaoke", "instrumental", "beat", "reverb", "8d", "bass boosted", "mashup"]
        return takes.contains { VideoRanking.contains(words: $0, in: text) && !VideoRanking.contains(words: $0, in: song) }
    }

    /// Words of an upload that is about the song but is not its video.
    static let extras = [
        "lyrics", "lyric", "lyric video", "sozleri", "sozler", "ceviri", "cevirisi", "translation",
        "reaction", "tepki video", "audio", "official audio", "audio only", "432hz", "432 hz",
        "tiktok", "tik tok", "fan made", "fanmade", "1 hour", "one hour", "10 hours", "loop",
        "teaser", "trailer", "snippet", "preview",
    ]

    /// A title that says the upload is another take, a lyric video or the
    /// like, when the song's own title does not say so.
    public static func isNotTheVideo(_ videoTitle: String, songTitle: String) -> Bool {
        if isAnotherTake(videoTitle, songTitle: songTitle) { return true }
        let text = TrackMatching.normalized(videoTitle)
        let song = TrackMatching.normalized(songTitle)
        return extras.contains { VideoRanking.contains(words: $0, in: text) && !VideoRanking.contains(words: $0, in: song) }
    }

    /// Named after the song and its artists (two of them, or the only
    /// one) and not another take or a lyric video.
    static func isNamedVideo(_ entry: YouTubeMusicEntry, title: String, artist: String) -> Bool {
        let names = VideoRanking.artistNames(artist)
        let parts = names.count > 1 ? Array(names.dropFirst()) : names
        let text = TrackMatching.normalized(entry.title)
        return VideoRanking.contains(words: TrackMatching.coreTitle(title), in: text)
            && parts.filter({ VideoRanking.contains(words: $0, in: text) }).count >= min(2, parts.count)
            && !isNotTheVideo(entry.title, songTitle: title)
    }

    /// With the official video ruled out: the first upload YouTube ranks
    /// above it that is named after the song and its artists and is not
    /// far longer than the song (a re-upload of a video whose own upload
    /// is gone). Handed back as the song's video.
    static func uploadAbove(
        _ official: YouTubeMusicEntry, among entries: [YouTubeMusicEntry], title: String, artist: String, duration: TimeInterval?
    ) -> YouTubeMusicEntry? {
        guard let index = entries.firstIndex(where: { $0.id == official.id }) else { return nil }
        for entry in entries.prefix(upTo: index) where entry.kind == .userUpload && isNamedVideo(entry, title: title, artist: artist) {
            if let song = duration, let length = entry.duration, abs(length - song) > 120 { continue }
            var stand = entry
            stand.kind = .officialVideo
            return stand
        }
        return nil
    }

    /// Matches the song's normalized core title against a video's normalized
    /// title: whole words first, then space-collapsed spelling variants
    /// ("back 2 la" ↔ "back2la", "s o s" ↔ "sos"), then strict single-token
    /// abbreviations or initialisms ("b2la" ↔ "back2la" / "back 2 la").
    static func titleMatches(core: String, in text: String) -> (matched: Bool, exact: Bool) {
        guard !core.isEmpty, !text.isEmpty else { return (false, false) }
        if VideoRanking.contains(words: core, in: text) { return (true, true) }
        let words = text.split(separator: " ").map(String.init)
        let compact = core.replacingOccurrences(of: " ", with: "")
        if compact.count >= 3 {
            if words.contains(compact) { return (true, true) }
            if words.count >= 2 {
                for start in 0..<(words.count - 1) {
                    var joined = words[start]
                    for end in (start + 1)..<min(words.count, start + 4) {
                        joined += words[end]
                        if joined == compact { return (true, true) }
                        if joined.count >= compact.count { break }
                    }
                }
            }
        }
        guard !core.contains(" "), (3...8).contains(core.count) else { return (false, false) }
        let hasDigit = core.contains(where: \.isNumber)
        for word in words where word.count > core.count && word.count <= core.count * 3 {
            if word.first == core.first, word.last == core.last,
               isOrderedSubsequence(core, in: word),
               hasDigit || (core.count >= 4 && hasContiguousPair(core, in: word)) {
                return (true, false)
            }
        }
        if words.count >= 2 {
            for start in 0..<(words.count - 1) {
                let maxEnd = min(words.count, start + min(5, core.count))
                for end in (start + 2)...maxEnd {
                    let slice = words[start..<end]
                    if slice.count == core.count, String(slice.compactMap(\.first)) == core {
                        return (true, false)
                    }
                    if hasDigit, slice.count <= 3 {
                        let joined = slice.joined()
                        if joined.count > core.count, joined.count <= core.count * 3,
                           slice.first?.first == core.first, slice.last?.last == core.last,
                           isOrderedSubsequence(core, in: joined) {
                            return (true, false)
                        }
                    }
                }
            }
        }
        return (false, false)
    }

    private static func isOrderedSubsequence(_ needle: String, in haystack: String) -> Bool {
        var index = haystack.startIndex
        for ch in needle {
            guard let found = haystack[index...].firstIndex(of: ch) else { return false }
            index = haystack.index(after: found)
        }
        return true
    }

    private static func hasContiguousPair(_ needle: String, in haystack: String) -> Bool {
        let chars = Array(needle)
        guard chars.count >= 2 else { return false }
        for i in 0..<(chars.count - 1) {
            if haystack.contains(String(chars[i...(i + 1)])) { return true }
        }
        return false
    }

    /// All qualifying official video candidates (and exact-length named uploads
    /// when matching an already-playing clip), ordered by YouTube Music's own
    /// relevance with named matches first.
    static func videoCandidates(
        among entries: [YouTubeMusicEntry], title: String, artist: String, duration: TimeInterval?,
        includeExactUploads: Bool = false
    ) -> [YouTubeMusicEntry] {
        let names = VideoRanking.artistNames(artist)
        let core = TrackMatching.coreTitle(title)
        let artistCount = max(1, names.count > 1 ? names.count - 1 : 1)
        var scored: [(entry: YouTubeMusicEntry, rank: Double, index: Int)] = []
        for (index, entry) in entries.enumerated() {
            if entry.kind == .officialVideo {
                let shared = sharedArtists(entry, names: names)
                guard shared > 0, !isNotTheVideo(entry.title, songTitle: title) else { continue }
                let difference = duration.flatMap { song in entry.duration.map { abs($0 - song) } }
                let match = Self.titleMatches(core: core, in: TrackMatching.normalized(entry.title))
                let accepted: Bool
                let base: Double
                if match.exact {
                    accepted = difference.map { $0 <= 120 } ?? true
                    base = 0.0
                } else if match.matched {
                    accepted = difference.map { $0 <= 30 } ?? (index == 0)
                    base = 20.0
                } else {
                    accepted = artistCount >= 2 && shared >= 2 && (difference.map { $0 <= 6 } ?? false)
                    base = 1_000.0
                }
                guard accepted else { continue }
                let rank = base + (includeExactUploads ? (difference ?? 60.0) : Double(index) * 5.0 + min(40.0, difference ?? 20.0))
                scored.append((entry, rank, index))
            } else if includeExactUploads, entry.kind == .userUpload,
                      let song = duration, song > 0, let length = entry.duration, abs(length - song) <= 4,
                      !isNotTheVideo(entry.title, songTitle: title),
                      Self.titleMatches(core: core, in: TrackMatching.normalized(entry.title)).matched,
                      sharedArtists(entry, names: names) > 0 || isNamedVideo(entry, title: title, artist: artist) {
                let rank = 100.0 + abs(length - song)
                scored.append((entry, rank, index))
            }
        }
        return scored.sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.index < $1.index }.map(\.entry)
    }

    /// Rule 1.
    public static func officialVideo(among entries: [YouTubeMusicEntry], title: String, artist: String, duration: TimeInterval?) -> YouTubeMusicEntry? {
        let names = VideoRanking.artistNames(artist)
        let core = TrackMatching.coreTitle(title)
        let artistCount = max(1, names.count > 1 ? names.count - 1 : 1)
        var best: (entry: YouTubeMusicEntry, distance: Double)?
        for (index, entry) in entries.enumerated() where entry.kind == .officialVideo {
            let shared = sharedArtists(entry, names: names)
            guard shared > 0, !isNotTheVideo(entry.title, songTitle: title) else { continue }
            let difference = duration.flatMap { song in entry.duration.map { abs($0 - song) } }
            let match = Self.titleMatches(core: core, in: TrackMatching.normalized(entry.title))
            let accepted: Bool
            let base: Double
            if match.exact {
                // Videos add an intro or an outro; a far longer one is a
                // film or a medley.
                accepted = difference.map { $0 <= 120 } ?? true
                base = 0
            } else if match.matched {
                accepted = difference.map { $0 <= 30 } ?? (index == 0)
                base = 100
            } else {
                accepted = artistCount >= 2 && shared >= 2 && (difference.map { $0 <= 6 } ?? false)
                base = 1_000
            }
            guard accepted else { continue }
            // Named after the song first, then the closest in length.
            let distance = base + (difference ?? 60)
            if best == nil || distance < best!.distance { best = (entry, distance) }
        }
        if let official = best?.entry, let stand = closerUpload(than: official, among: entries, title: title, artist: artist, duration: duration) {
            return stand
        }
        return best?.entry
    }

    /// An official video this far from the song's length may be another
    /// take that its title does not announce (a live cut filed under the
    /// artists' own channel, while the real video sits on the label's).
    static let doubtfulDifference: TimeInterval = 30

    /// The upload that is the song's video after all, when YouTube's
    /// "official" one is far from the song's length: named after the song
    /// and its artists (two of them, or the only one), not another take or
    /// a lyric video, within an intro's length of the song and much closer
    /// to it than the official one, and ranked above the official one by
    /// YouTube. It is handed back as the song's video.
    static func closerUpload(
        than official: YouTubeMusicEntry, among entries: [YouTubeMusicEntry], title: String, artist: String, duration: TimeInterval?
    ) -> YouTubeMusicEntry? {
        guard let song = duration, let officialLength = official.duration, abs(officialLength - song) > doubtfulDifference else { return nil }
        // Only what YouTube itself ranks above its official video: the
        // song's real video on a label's channel is the top result, while
        // a cut-down copy with a few views (which fits a shortened release
        // better than the real, longer video does) comes far below it.
        let above = entries.firstIndex(of: official).map { entries.prefix(upTo: $0) } ?? []
        for entry in above where entry.kind == .userUpload {
            guard let length = entry.duration else { continue }
            let difference = abs(length - song)
            guard difference <= 25, difference + 20 <= abs(officialLength - song), isNamedVideo(entry, title: title, artist: artist)
            else { continue }
            var stand = entry
            stand.kind = .officialVideo
            return stand
        }
        return nil
    }

    /// Rule 2.
    public static func recording(among entries: [YouTubeMusicEntry], title: String, artist: String, duration: TimeInterval?) -> YouTubeMusicEntry? {
        let names = VideoRanking.artistNames(artist)
        let core = TrackMatching.coreTitle(title)
        var best: (entry: YouTubeMusicEntry, distance: Double)?
        for entry in entries where entry.kind == .artTrack {
            guard TrackMatching.coreTitle(entry.title) == core, sharedArtists(entry, names: names) > 0 else { continue }
            guard !isAnotherTake(entry.title, songTitle: title) else { continue }
            let difference = duration.flatMap { song in entry.duration.map { abs($0 - song) } }
            if let difference, difference > 5 { continue }
            let distance = difference ?? 5
            if best == nil || distance < best!.distance { best = (entry, distance) }
        }
        return best?.entry
    }

    // MARK: Asking

    /// YouTube Music's songs for words somebody typed (its "Songs"
    /// results); `nil` when it could not be asked.
    public func songs(matching query: String) async -> [YouTubeMusicEntry]? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return await search(trimmed, filter: Self.songsFilter)
    }

    /// How long a typed search's answer is kept in memory: typing back to
    /// words searched a moment ago lists them at once.
    static let typedLifetime: TimeInterval = 10 * 60

    /// What YouTube Music lists for words somebody typed: its top result,
    /// its songs and its videos, asked at once (three of the site's own
    /// searches: without a filter for the top result, then with its
    /// "Songs" and "Videos" filters). `nil` when neither list could be
    /// had; a top result that could not be read is left out.
    public func results(matching query: String) async -> YouTubeMusicResults? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return YouTubeMusicResults() }
        let key = "ytm-search:v1:\(country)|\(trimmed.lowercased())"
        if let kept = cache.value(YouTubeMusicResults.self, forKey: key, maxAge: Self.typedLifetime, now: clock()) { return kept }
        async let everything = ask(trimmed, filter: nil)
        async let songs = search(trimmed, filter: Self.songsFilter)
        async let videos = search(trimmed, filter: Self.videosFilter)
        let (top, songList, videoList) = await (everything.flatMap(Self.topEntry(from:)), songs, videos)
        guard songList != nil || videoList != nil else { return nil }
        let found = YouTubeMusicResults(top: top, songs: songList ?? [], videos: videoList ?? [])
        // Only a whole answer is kept: a list that did not come is asked
        // again with the next search.
        if songList != nil, videoList != nil { cache.store(found, forKey: key, onDisk: false, now: clock()) }
        return found
    }

    /// The region the site is asked for (two letters; "US" otherwise).
    private var country: String {
        let code = region().uppercased()
        return code.count == 2 && code.allSatisfy({ $0.isASCII && $0.isLetter }) ? code : "US"
    }

    private func search(_ query: String, filter: String) async -> [YouTubeMusicEntry]? {
        await ask(query, filter: filter).flatMap(Self.entries(from:))
    }

    /// The site's answer to a search, with one of its filters or none.
    private func ask(_ query: String, filter: String?) async -> Data? {
        var body: [String: Any] = [
            "query": query,
            "context": ["client": ["clientName": "WEB_REMIX", "clientVersion": "1.20251103.01.00", "hl": "en", "gl": country]],
        ]
        if let filter { body["params"] = filter }
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var request = URLRequest(url: Self.endpoint, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.httpBody = payload
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
        guard let (data, status) = try? await fetcher.send(request), status == 200 else {
            Self.log.info("YouTube Music did not answer a search")
            return nil
        }
        return data
    }

    /// The result the site puts on top of a search without a filter (its
    /// card above the list), when it plays: a song or a video. An artist,
    /// an album or a playlist there, and an answer without the card, are
    /// `nil`.
    public static func topEntry(from data: Data) -> YouTubeMusicEntry? {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return nil }
        var cards: [[String: Any]] = []
        collect("musicCardShelfRenderer", in: root, into: &cards)
        guard let card = cards.first,
              let watch = (card["onTap"] as? [String: Any])?["watchEndpoint"] as? [String: Any],
              let id = watch["videoId"] as? String, BrowserSite.youtubeVideoID(id) == id
        else { return nil }
        let kind: YouTubeMusicEntry.Kind
        switch first("musicVideoType", in: watch) as? String {
        case "MUSIC_VIDEO_TYPE_OMV": kind = .officialVideo
        case "MUSIC_VIDEO_TYPE_ATV": kind = .artTrack
        case "MUSIC_VIDEO_TYPE_UGC": kind = .userUpload
        // A podcast's episode, or a type the site added since.
        default: return nil
        }
        let title = ((card["title"] as? [String: Any])?["runs"] as? [[String: Any]] ?? [])
            .compactMap { $0["text"] as? String }.joined().trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return nil }
        // "Video • Artist & Artist • 6.7M views • 3:51": what the result
        // is comes first; the credits follow it as in the lists.
        let subtitle = (card["subtitle"] as? [String: Any])?["runs"] as? [[String: Any]] ?? []
        let firstBullet = subtitle.firstIndex { ($0["text"] as? String)?.trimmingCharacters(in: .whitespaces) == "\u{2022}" }
        let credits = firstBullet.map { Array(subtitle[subtitle.index(after: $0)...]) } ?? subtitle
        let (artists, duration) = Self.credits(credits)
        return YouTubeMusicEntry(id: id, title: title, artists: artists, duration: duration, kind: kind)
    }

    /// The results in an answer, in its order; `nil` when it is not one.
    public static func entries(from data: Data) -> [YouTubeMusicEntry]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return nil }
        var items: [[String: Any]] = []
        collect("musicResponsiveListItemRenderer", in: root, into: &items)
        return items.compactMap(entry)
    }

    private static func collect(_ key: String, in value: Any, into found: inout [[String: Any]]) {
        if let dictionary = value as? [String: Any] {
            for (name, child) in dictionary {
                if name == key, let item = child as? [String: Any] {
                    found.append(item)
                } else {
                    collect(key, in: child, into: &found)
                }
            }
        } else if let array = value as? [Any] {
            for child in array { collect(key, in: child, into: &found) }
        }
    }

    private static func first(_ key: String, in value: Any) -> Any? {
        if let dictionary = value as? [String: Any] {
            if let hit = dictionary[key] { return hit }
            for child in dictionary.values {
                if let hit = first(key, in: child) { return hit }
            }
        } else if let array = value as? [Any] {
            for child in array {
                if let hit = first(key, in: child) { return hit }
            }
        }
        return nil
    }

    private static func runs(ofColumn index: Int, in item: [String: Any]) -> [[String: Any]] {
        guard let columns = item["flexColumns"] as? [[String: Any]], columns.indices.contains(index),
              let column = columns[index]["musicResponsiveListItemFlexColumnRenderer"] as? [String: Any],
              let text = column["text"] as? [String: Any]
        else { return [] }
        return text["runs"] as? [[String: Any]] ?? []
    }

    static func entry(_ item: [String: Any]) -> YouTubeMusicEntry? {
        guard let id = first("videoId", in: item) as? String, id.count == 11 else { return nil }
        let title = runs(ofColumn: 0, in: item).compactMap { $0["text"] as? String }.joined().trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return nil }
        let (artists, duration) = credits(runs(ofColumn: 1, in: item))
        let kind: YouTubeMusicEntry.Kind
        switch first("musicVideoType", in: item) as? String {
        case "MUSIC_VIDEO_TYPE_OMV": kind = .officialVideo
        case "MUSIC_VIDEO_TYPE_ATV": kind = .artTrack
        default: kind = .userUpload
        }
        return YouTubeMusicEntry(id: id, title: title, artists: artists, duration: duration, kind: kind)
    }

    /// "Artist, Artist & Artist • Album or views • 3:28": the artists are
    /// the pieces before the first bullet that link somewhere (a channel),
    /// or the plain text there when none does; the length is the piece
    /// after it that reads as one.
    static func credits(_ detail: [[String: Any]]) -> (artists: [String], duration: TimeInterval?) {
        var artists: [String] = []
        var plain: [String] = []
        var duration: TimeInterval?
        var pastArtists = false
        for run in detail {
            guard let text = run["text"] as? String else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if trimmed == "\u{2022}" {
                pastArtists = true
                continue
            }
            if !pastArtists {
                if run["navigationEndpoint"] != nil, !trimmed.isEmpty {
                    artists.append(trimmed)
                } else if !trimmed.isEmpty, ![",", "&", "and", "ve"].contains(trimmed) {
                    plain.append(trimmed)
                }
            } else if let seconds = seconds(trimmed) {
                duration = seconds
            }
        }
        return (artists.isEmpty ? plain : artists, duration)
    }

    /// "3:28" or "1:02:03" in seconds.
    static func seconds(_ text: String) -> TimeInterval? {
        let parts = text.split(separator: ":")
        guard (2...3).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return nil }
        return parts.reduce(0) { $0 * 60 + (Double($1) ?? 0) }
    }
}
