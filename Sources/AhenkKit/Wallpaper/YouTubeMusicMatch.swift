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

/// Search metadata identifies candidates. Only a successful oEmbed check
/// can put a candidate on the playback list. Other artist videos stay manual.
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

    public enum Outcome: Equatable, Sendable {
        /// Best first. Only clip mode can include an exact-length user upload.
        case videos([YouTubeMusicEntry])
        case recording(YouTubeMusicEntry)
        case notFound
        case transportFailure
        case unrecognizedPayload
        case cancelled
    }

    private struct Cached: Codable {
        let videos: [YouTubeMusicEntry]
        let recording: YouTubeMusicEntry?

        var outcome: Outcome {
            if !videos.isEmpty { return .videos(videos) }
            if let recording { return .recording(recording) }
            return .notFound
        }
    }

    public func match(title: String, artist: String, duration: TimeInterval?, forPlayingClip: Bool = false) async -> YouTubeMusicEntry? {
        switch await rankedMatch(title: title, artist: artist, duration: duration, forPlayingClip: forPlayingClip) {
        case .videos(let videos): return videos.first
        case .recording(let entry): return entry
        default: return nil
        }
    }

    /// Try each video in order on embed/playback failure. Pass the playing
    /// recording's stable ID when available. Partial successes are usable
    /// immediately, but only complete searches are cached.
    public func rankedMatch(
        title: String, artist: String, duration: TimeInterval?, forPlayingClip: Bool = false, recordingID: String? = nil
    ) async -> Outcome {
        guard !Task.isCancelled else { return .cancelled }
        let artist = TrackMatching.artistCredit(artist)
        let core = TrackMatching.coreTitle(title)
        let edition = TrackMatching.editionTitle(title)
        guard !core.isEmpty, let whole = VideoRanking.artistNames(artist).first else { return .notFound }
        let mode = forPlayingClip ? "clip" : "song"
        let country = self.country
        let length = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let key = "ytm-match:v7:\(country)|\(mode)|\(recordingID ?? "")|\(whole)|\(edition)|\((length ?? 0).rounded())"
        if let stored = cache.value(Cached.self, forKey: key, maxAge: Self.lifetime, now: clock()),
           stored.outcome != .notFound || cache.value(Cached.self, forKey: key, maxAge: Self.missLifetime, now: clock()) != nil {
            return Task.isCancelled ? .cancelled : stored.outcome
        }

        let query = "\(artist) \(WallpaperRequest.plainTitle(title))"
        do {
            let videos = try await search(query, filter: Self.videosFilter, country: country)
            var checked = Set<String>()
            var verified: [Verified] = []
            var failure: Outcome?
            var recording: YouTubeMusicEntry?
            var credit = artist
            // A recording can supply missing co-artists for a session.
            // Never re-verify the same ID through another search path.
            for pass in 0...1 {
                let candidates = Self.videoCandidates(
                    among: videos, title: title, artist: credit, duration: length, includeExactUploads: forPlayingClip
                ).filter { checked.insert($0.id).inserted }
                for (order, entry) in candidates.enumerated() {
                    try Task.checkCancellation()
                    do {
                        guard let info = try await realInfo(of: entry.id) else { continue }
                        guard !Self.isNotTheVideo(info.title, songTitle: title),
                              !TrackMatching.normalized(info.channel).hasSuffix(" topic"),
                              Self.titleMatches(core: core, in: TrackMatching.normalized(info.title)).matched
                                || (Self.isSession(entry.title) && Self.isSession(info.title))
                        else { continue }
                        verified.append((entry, info, order))
                    } catch {
                        let problem = Self.failure(error)
                        if problem == .cancelled { return .cancelled }
                        failure = problem
                    }
                }
                guard verified.isEmpty, !forPlayingClip, pass == 0 else { break }
                let songs = try await search(query, filter: Self.songsFilter, country: country)
                recording = Self.recording(among: songs, title: title, artist: artist, duration: length)
                guard let recording, recording.artists.count > 1 else { break }
                credit = recording.artists.joined(separator: ", ")
            }
            let ranked = Self.rankedVerified(
                verified, title: title, names: VideoRanking.artistNames(credit), duration: length, forPlayingClip: forPlayingClip
            )
            let result = Cached(videos: ranked, recording: recording)
            let now = clock()
            try Task.checkCancellation()
            if let failure { return ranked.isEmpty ? failure : result.outcome }
            cache.store(result, forKey: key, onDisk: true, now: now)
            return result.outcome
        } catch {
            return Self.failure(error)
        }
    }

    private enum LookupError: Error { case transport, payload }

    private static func failure(_ error: Error) -> Outcome {
        if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return .cancelled }
        if case LookupError.payload = error { return .unrecognizedPayload }
        return .transportFailure
    }

    private struct RealInfo {
        let title: String
        let channel: String
    }

    private typealias Verified = (entry: YouTubeMusicEntry, info: RealInfo, order: Int)

    /// Picks the strongest oEmbed-verified candidate. For a song, genuine
    /// artist/VEVO channels and explicit official-video markers outrank
    /// third-party uploads even when a fan copy is slightly closer in length.
    /// For an already-playing clip, matching the playing video's exact length
    /// takes priority.
    private static func rankedVerified(
        _ verified: [Verified],
        title: String, names: [String], duration: TimeInterval?, forPlayingClip: Bool
    ) -> [YouTubeMusicEntry] {
        let core = TrackMatching.coreTitle(title)
        var ranked: [(entry: YouTubeMusicEntry, score: Double, order: Int)] = []
        for item in verified {
            let entry = item.entry
            let named = Self.titleMatches(core: core, in: TrackMatching.normalized(entry.title)).matched
            let diff = duration.flatMap { song in entry.duration.map { abs($0 - song) } }
            let channel = VideoRanking.channelMatch(item.info.channel, names: names)
            let marker = VideoRanking.markerStrength(TrackMatching.normalized(item.info.title))
            let ownChannel = (channel.isArtist == true) || (channel.isVEVO == true) || (channel.sharesName == true)

            var score = named ? 20.0 : 0.0
            if entry.kind == .officialVideo { score += 4.0 }
            if channel.isVEVO == true { score += 8.0 }
            else if channel.isArtist == true { score += 7.0 }
            else if channel.sharesName == true { score += 5.0 }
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

            ranked.append((entry, score, item.order))
        }
        return ranked.sorted { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }.map(\.entry)
    }

    /// Returns `nil` when YouTube definitively says the video cannot be embedded
    /// (HTTP 401) or does not exist (HTTP 404); throws on transient transport or
    /// unrecognized payload failures so callers never cache an incomplete result.
    private func realInfo(of id: String) async throws -> RealInfo? {
        guard let url = URL(string: "https://www.youtube.com/oembed?format=json&url=https%3A%2F%2Fwww.youtube.com%2Fwatch%3Fv%3D\(id)")
        else { throw LookupError.payload }
        let (data, status) = try await fetcher.get(url)
        try Task.checkCancellation()
        if status == 401 || status == 404 { return nil }
        guard status == 200 else { throw LookupError.transport }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let title = object["title"] as? String, !TrackMatching.normalized(title).isEmpty,
              let channel = object["author_name"] as? String, !TrackMatching.normalized(channel).isEmpty,
              object["type"] == nil || object["type"] as? String == "video"
        else { throw LookupError.payload }
        return RealInfo(title: title, channel: channel)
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

    /// Another take of the song (live, a remix, an acoustic version, etc.)
    /// when one title announces that take and the other does not.
    static func isAnotherTake(_ videoTitle: String, songTitle: String) -> Bool {
        let song = TrackMatching.normalized(songTitle)
        let text = TrackMatching.normalized(videoTitle)
        let takeGroups: [[String]] = [
            ["live", "canli", "konser", "concert"],
            ["acoustic", "akustik", "unplugged"],
            ["remix"],
            ["instrumental", "beat"],
            ["karaoke"],
            ["slowed", "reverb"],
            ["sped up", "speed up", "nightcore"],
            ["8d", "bass boosted"],
            ["cover"],
            ["mashup"],
            ["demo"],
        ]
        return takeGroups.contains { group in
            let inVideo = group.contains { VideoRanking.contains(words: $0, in: text) }
            let inSong = group.contains { VideoRanking.contains(words: $0, in: song) }
            return inVideo != inSong
        }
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
        if videoTitle.range(of: #"(?i)\bofficial\s+audio\b|/\s*audio\b"#, options: .regularExpression) != nil { return true }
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

    private static func isSession(_ title: String) -> Bool {
        let text = TrackMatching.normalized(title)
        return ["session", "sessions", "64 bars", "colors", "tiny desk", "freestyle", "cypher", "on the radar"]
            .contains { VideoRanking.contains(words: $0, in: text) }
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
                    accepted = isSession(entry.title) && artistCount >= 2 && shared >= 2 && (difference.map { $0 <= 6 } ?? false)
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
                accepted = isSession(entry.title) && artistCount >= 2 && shared >= 2 && (difference.map { $0 <= 6 } ?? false)
                base = 1_000
            }
            guard accepted else { continue }
            // Named after the song first, then the closest in length.
            let distance = base + (difference ?? 60)
            if best == nil || distance < best!.distance { best = (entry, distance) }
        }
        return best?.entry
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
        return try? await search(trimmed, filter: Self.songsFilter, country: country)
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
        let country = self.country
        let key = "ytm-search:v2:\(country)|\(trimmed.lowercased())"
        if let kept = cache.value(YouTubeMusicResults.self, forKey: key, maxAge: Self.typedLifetime, now: clock()) { return kept }
        async let everything = try? ask(trimmed, filter: nil, country: country)
        async let songs = try? search(trimmed, filter: Self.songsFilter, country: country)
        async let videos = try? search(trimmed, filter: Self.videosFilter, country: country)
        let (top, songList, videoList) = await (everything.flatMap(Self.topEntry(from:)), songs, videos)
        guard songList != nil || videoList != nil else { return nil }
        let found = YouTubeMusicResults(top: top, songs: songList ?? [], videos: videoList ?? [])
        // Only a whole answer is kept: a list that did not come is asked
        // again with the next search.
        if !Task.isCancelled, top != nil, songList != nil, videoList != nil { cache.store(found, forKey: key, onDisk: false, now: clock()) }
        return found
    }

    /// The region the site is asked for (two letters; "US" otherwise).
    private var country: String {
        let code = region().uppercased()
        return code.count == 2 && code.allSatisfy({ $0.isASCII && $0.isLetter }) ? code : "US"
    }

    private func search(_ query: String, filter: String, country: String) async throws -> [YouTubeMusicEntry] {
        let data = try await ask(query, filter: filter, country: country)
        guard let entries = Self.entries(from: data) else { throw LookupError.payload }
        return entries
    }

    /// The site's answer to a search, with one of its filters or none.
    private func ask(_ query: String, filter: String?, country: String) async throws -> Data {
        try Task.checkCancellation()
        var body: [String: Any] = [
            "query": query,
            "context": ["client": ["clientName": "WEB_REMIX", "clientVersion": "1.20251103.01.00", "hl": "en", "gl": country]],
        ]
        if let filter { body["params"] = filter }
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else { throw LookupError.payload }
        var request = URLRequest(url: Self.endpoint, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.httpBody = payload
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
        let (data, status) = try await fetcher.send(request)
        try Task.checkCancellation()
        guard status == 200 else { throw LookupError.transport }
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
        let entries = items.compactMap(entry)
        if !entries.isEmpty { return entries }
        // Unknown layout, consent screens and API errors are retryable.
        guard first("musicNoResultsRenderer", in: root) is [String: Any]
            || (first("musicShelfRenderer", in: root) as? [String: Any])?["contents"] as? [Any] != nil
                && ((first("musicShelfRenderer", in: root) as? [String: Any])?["contents"] as? [Any])?.isEmpty == true
        else { return nil }
        return []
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
        guard let id = first("videoId", in: item) as? String, BrowserSite.youtubeVideoID(id) == id else { return nil }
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
