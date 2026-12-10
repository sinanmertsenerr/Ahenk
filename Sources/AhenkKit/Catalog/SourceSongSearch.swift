import Foundation

/// A music source's own search: the songs it has for a typed term, each
/// with the source's own ID, so a pick plays that very song there instead
/// of the source's best guess for a title from another catalog.
public protocol SourceSongSearching: Sendable {
    /// Songs for `term`, in the source's order; empty when it knows none.
    func songs(_ term: String, limit: Int) async throws -> [CatalogSong]
    /// What the search lists for `term`: the source's songs, and its music
    /// videos where it has them, with its own best match on top.
    func results(_ term: String, limit: Int) async throws -> CatalogSearchResults
    /// Somebody starts to type: what takes a moment to get ready (a page
    /// to open) can start now.
    func prepare()
}

extension SourceSongSearching {
    public func results(_ term: String, limit: Int) async throws -> CatalogSearchResults {
        SourceSearch.results(songs: try await songs(term, limit: limit), limit: limit)
    }

    public func prepare() {}
}

/// What the desktop player's search lists for the source picks play in:
/// that source's own songs and nothing else. A song from another catalog
/// may not be in the source at all, and then cannot be played there; so
/// nothing from elsewhere is put beside the source's songs, and when the
/// source does not answer the search says so instead of listing another
/// catalog's songs.
public enum SourceSearch {
    /// The source's songs and videos, each list at most `limit` long. On
    /// top: the source's own best match (`top`), else the first song, else
    /// the first video.
    public static func results(
        songs: [CatalogSong], videos: [CatalogSong] = [], top: CatalogTopResult? = nil, limit: Int = 50
    ) -> CatalogSearchResults {
        let songs = Array(songs.prefix(max(0, limit)))
        let videos = Array(videos.prefix(max(0, limit)))
        let top = top ?? songs.first.map { .song($0) } ?? videos.first.map { .video($0) }
        return CatalogSearchResults(songs: songs, videos: videos, top: top)
    }

    /// Asks the source. Its error is the search's error.
    public static func search(_ term: String, in source: any SourceSongSearching, limit: Int) async throws -> CatalogSearchResults {
        try await source.results(term, limit: limit)
    }
}

// MARK: YouTube

/// YouTube's videos, played as songs (`YouTubeSongs`): listed as videos.
public struct YouTubeSongSearch: SourceSongSearching {
    private let videos: any YouTubeVideoSearching

    public init(videos: any YouTubeVideoSearching) {
        self.videos = videos
    }

    public func songs(_ term: String, limit: Int) async throws -> [CatalogSong] {
        try await videos.search(term).compactMap(YouTubeSongs.song(from:))
    }

    public func results(_ term: String, limit: Int) async throws -> CatalogSearchResults {
        SourceSearch.results(songs: [], videos: try await songs(term, limit: limit), limit: limit)
    }
}

// MARK: YouTube Music

/// YouTube Music's own search for a term, as the site lists it: its top
/// result, its songs and its videos (the "Songs" and "Videos" filters).
public struct YouTubeMusicSongSearch: SourceSongSearching {
    public static let idPrefix = "youtubeMusic:"
    private let matcher: YouTubeMusicMatcher

    public init(matcher: YouTubeMusicMatcher) {
        self.matcher = matcher
    }

    public func songs(_ term: String, limit: Int) async throws -> [CatalogSong] {
        guard let entries = await matcher.songs(matching: term) else { throw CatalogError.offline }
        return entries.compactMap(Self.song(from:))
    }

    public func results(_ term: String, limit: Int) async throws -> CatalogSearchResults {
        guard let found = await matcher.results(matching: term) else { throw CatalogError.offline }
        return Self.results(found, limit: limit)
    }

    /// The site's lists as the search's. Its top result stays on top when
    /// it is a song or a video (an artist, an album or a playlist there is
    /// a page Ahenk does not open; the first song stands in for it).
    public static func results(_ found: YouTubeMusicResults, limit: Int) -> CatalogSearchResults {
        let songs = found.songs.compactMap(song(from:))
        let videos = found.videos.compactMap(song(from:))
        let top: CatalogTopResult? = found.top.flatMap { entry in
            song(from: entry).map { entry.kind == .artTrack ? .song($0) : .video($0) }
        }
        return SourceSearch.results(songs: songs, videos: videos, top: top, limit: limit)
    }

    /// The entry as a song opened by its own address on YouTube Music. Its
    /// picture is the album's cover in the middle of the video's frame.
    public static func song(from entry: YouTubeMusicEntry) -> CatalogSong? {
        guard BrowserSite.youtubeVideoID(entry.id) == entry.id, let watch = BrowserSite.youtubeMusic.watchURL(videoID: entry.id) else { return nil }
        let artist = entry.artists.joined(separator: ", ")
        let picture = YouTubeSongs.thumbnailURL(videoID: entry.id)
        let duration = entry.duration ?? 0
        let track = Track(id: watch.absoluteString, source: .youtubeMusic, title: entry.title, artist: artist, duration: duration, artworkURL: picture)
        return CatalogSong(
            id: idPrefix + entry.id, title: entry.title, artistName: artist, duration: duration,
            artwork: picture.map { .remote($0) }, url: watch, origin: track
        )
    }
}

// MARK: Spotify

/// Spotify's own search as songs, for the Spotify app or its web player
/// (`source`): each with its track ID, so the pick is that track. Read
/// from Spotify's search page, which Ahenk keeps open off screen while
/// somebody searches (`SpotifySearchPageReading`); a song Spotify lists
/// and cannot play is not among them.
public struct SpotifySongSearch: SourceSongSearching {
    private let reader: any SpotifySearchPageReading
    private let source: MusicSource

    public init(reader: any SpotifySearchPageReading, source: MusicSource) {
        self.reader = reader
        self.source = source
    }

    public func songs(_ term: String, limit: Int) async throws -> [CatalogSong] {
        guard let url = SpotifySearchPage.url(forTerm: term) else { return [] }
        guard let rows = await reader.rows(for: url) else { throw CatalogError.offline }
        return rows.map { Self.song(from: $0, source: source) }
    }

    public func prepare() {
        reader.prepare()
    }

    public static func song(from row: SpotifySearchRow, source: MusicSource) -> CatalogSong {
        let uri = "spotify:track:\(row.id)"
        let artist = row.artists.joined(separator: ", ")
        let cover = row.artworkURL.flatMap(URL.init(string:)).map(SpotifySearchPage.largeCover(of:))
        let duration = row.duration ?? 0
        let track = Track(id: uri, source: source, title: row.title, artist: artist, album: row.album ?? "", duration: duration, artworkURL: cover)
        return CatalogSong(
            id: uri, title: row.title, artistName: artist, albumTitle: row.album ?? "", duration: duration,
            artwork: cover.map { .remote($0) }, url: URL(string: "https://open.spotify.com/track/\(row.id)"), origin: track
        )
    }
}

// MARK: Deezer

/// Deezer's public search (`api.deezer.com/search`, no account or key).
public struct DeezerSongSearch: SourceSongSearching {
    private let fetcher: any HTTPFetching

    public init(fetcher: any HTTPFetching) {
        self.fetcher = fetcher
    }

    public static func url(forTerm term: String, limit: Int) -> URL? {
        var components = URLComponents(string: "https://api.deezer.com/search")
        components?.queryItems = [URLQueryItem(name: "q", value: term), URLQueryItem(name: "limit", value: String(max(1, min(50, limit))))]
        return components?.url
    }

    public func songs(_ term: String, limit: Int) async throws -> [CatalogSong] {
        guard let url = Self.url(forTerm: term, limit: limit) else { return [] }
        guard let (data, status) = try? await fetcher.get(url) else { throw CatalogError.offline }
        guard status == 200 else { throw status == 429 ? CatalogError.rateLimited : CatalogError.badStatus(status) }
        guard let songs = Self.songs(from: data) else { throw CatalogError.unreadable }
        return songs
    }

    /// The songs in an answer; `nil` when it is not one (Deezer answers
    /// its errors with status 200 and an `error` object).
    public static func songs(from data: Data) -> [CatalogSong]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let items = object["data"] as? [[String: Any]] else { return nil }
        return items.compactMap { item in
            guard let number = item["id"] as? NSNumber, let title = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
                  let page = URL(string: "https://www.deezer.com/track/\(number.int64Value)")
            else { return nil }
            let artist = (item["artist"] as? [String: Any])?["name"] as? String ?? ""
            let album = item["album"] as? [String: Any]
            let cover = ((album?["cover_big"] ?? album?["cover_medium"]) as? String).flatMap(URL.init(string:))
            let duration = (item["duration"] as? NSNumber)?.doubleValue ?? 0
            let albumTitle = album?["title"] as? String ?? ""
            let track = Track(id: page.absoluteString, source: .deezer, title: title, artist: artist, album: albumTitle, duration: duration, artworkURL: cover)
            return CatalogSong(
                id: "deezer:\(number.int64Value)", title: title, artistName: artist, albumTitle: albumTitle, duration: duration,
                isExplicit: (item["explicit_lyrics"] as? Bool) ?? false, artwork: cover.map { .remote($0) }, url: page, origin: track
            )
        }
    }
}
