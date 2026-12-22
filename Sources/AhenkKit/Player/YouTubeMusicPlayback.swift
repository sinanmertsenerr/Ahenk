import Foundation

/// The Dock web app and a browser tab share a service, but are different
/// players. Only the bundle identifiers verified from the installed app's
/// manifest qualify. Never infer the app from an artist, title or Safari PID.
public struct YouTubeMusicPlayback: Sendable, Hashable {
    public let bundleIdentifiers: Set<String>

    public init(bundleIdentifiers: Set<String> = []) {
        self.bundleIdentifiers = bundleIdentifiers.filter {
            $0.hasPrefix("com.apple.Safari.WebApp.") && $0.count > "com.apple.Safari.WebApp.".count
        }
    }

    public var installed: Bool { !bundleIdentifiers.isEmpty }

    public func owns(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return bundleIdentifiers.contains(bundleID)
    }

    public func owns(_ player: PlayerID) -> Bool {
        player.source == .youtubeMusic && player.instance == nil && owns(player.bundleIdentifier)
    }

    /// Keep a user's existing browser session available in Automatic. An
    /// explicit YouTube Music selection always targets the installed app.
    public func allowsBridge(
        for source: MusicSource, intent: BrowserPlaybackPolicy.Intent = .controls, active: PlayerID?, pinned: Bool
    ) -> Bool {
        guard source.isSite else { return false }
        guard installed else { return true }
        if intent == .captions, pinned || active.map(owns) == true { return false }
        guard source == .youtubeMusic else { return true }
        guard intent != .pick, !pinned, let active,
              active.source == .youtubeMusic, active.instance != nil else { return false }
        return !owns(active.bundleIdentifier)
    }

    /// Old Continue Playing records can predate recognition of this Safari
    /// app. Preserve the saved history on disk and correct only its display.
    public func recentSong(_ item: RecentlyPlayedItem) -> CatalogSong {
        var track = item.track
        if owns(item.bundleIdentifier), track.source == .otherApp || track.source == .youtube {
            track.source = .youtubeMusic
            let metadata = WebSiteInference.guess(
                title: track.title, artist: track.artist, album: track.album, artworkAspectRatio: nil
            )
            track.title = metadata.title
            track.artist = metadata.artist
        }
        return CatalogSong(playing: track)
    }

    /// Pasted links are normalized into one of two exact destinations. Never
    /// pass the original URL, extra query fields or redirect targets through.
    public enum Link: Equatable, Sendable {
        case track(URL)
        case playlist(URL)

        public var url: URL {
            switch self {
            case .track(let url), .playlist(let url): url
            }
        }
    }

    public static func link(_ text: String) -> Link? {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: input), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, parts.port == nil,
              let host = parts.host?.lowercased(),
              ["music.youtube.com", "youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be"].contains(host)
        else { return nil }
        if parts.path == "/playlist", host != "youtu.be",
           let id = parts.queryItems?.first(where: { $0.name == "list" })?.value,
           let url = playlistURL(id: id) { return .playlist(url) }
        guard host == "youtu.be" || parts.path == "/watch" || parts.path.hasPrefix("/shorts/"),
              let video = BrowserSite.youtubeVideoID(input),
              let url = BrowserSite.youtubeMusic.watchURL(videoID: video)
        else { return nil }
        return .track(url)
    }

    public static func playlistURL(id: String) -> URL? {
        guard (1...128).contains(id.utf8.count), id.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }) else { return nil }
        return URL(string: "https://music.youtube.com/playlist?list=\(id)")
    }

    /// Only YouTube IDs belong in a watch URL. A MediaRemote ID (mr:…)
    /// identifies a local session, not a recording in the YouTube catalog.
    public static func watchURL(for song: CatalogSong) -> URL? {
        if let origin = song.origin, origin.source == .youtubeMusic || origin.source == .youtube {
            if case .track(let url) = link(origin.id) { return url }
            if let video = BrowserSite.youtubeVideoID(origin.id), video == origin.id {
                return BrowserSite.youtubeMusic.watchURL(videoID: video)
            }
        }
        if let page = song.url, case .track(let url) = link(page.absoluteString) { return url }
        if song.id.hasPrefix(YouTubeMusicSongSearch.idPrefix) {
            let id = String(song.id.dropFirst(YouTubeMusicSongSearch.idPrefix.count))
            if let video = BrowserSite.youtubeVideoID(id), video == id {
                return BrowserSite.youtubeMusic.watchURL(videoID: video)
            }
        }
        return nil
    }

    public enum Destination: Equatable, Sendable {
        case watch(URL)
        case search(URL)
    }

    /// Album picks and system history may carry only metadata. Search songs,
    /// not music videos. An ambiguous result opens the app's search only for
    /// an explicit click, never while advancing a queue in the background.
    public static func destination(
        for song: CatalogSong, search: (any SourceSongSearching)?, interactive: Bool
    ) async -> Destination? {
        guard !Task.isCancelled else { return nil }
        if let url = watchURL(for: song) { return .watch(url) }
        let title = song.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = song.artistName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        let query = [title, artist].filter { !$0.isEmpty }.joined(separator: " ")
        if let search, !artist.isEmpty, let songs = try? await search.songs(query, limit: 20),
           !Task.isCancelled, let match = bestMatch(for: song, among: songs),
           let url = watchURL(for: match) {
            return .watch(url)
        }
        guard !Task.isCancelled, interactive else { return nil }
        var components = URLComponents(string: "https://music.youtube.com/search")
        components?.queryItems = [URLQueryItem(name: "q", value: query)]
        // Preserve a literal plus sign in names such as "Florence + The Machine".
        let encoded = components?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        components?.percentEncodedQuery = encoded
        return components?.url.map(Destination.search)
    }

    private static func bestMatch(for pick: CatalogSong, among songs: [CatalogSong]) -> CatalogSong? {
        let album = TrackMatching.normalized(pick.albumTitle)
        let artist = TrackMatching.normalized(pick.artistName)
        let title = TrackMatching.normalized(pick.title)
        var best: (score: Int, song: CatalogSong)?
        for song in songs {
            guard let track = song.origin, track.source == .youtubeMusic,
                  !track.artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  watchURL(for: song) != nil, SongMatching.matches(pick, track) else { continue }
            var score = TrackMatching.normalized(track.title) == title ? 4 : 0
            if TrackMatching.normalized(track.artist) == artist { score += 2 }
            if !album.isEmpty, TrackMatching.normalized(track.album) == album { score += 2 }
            if pick.duration > 0, track.duration > 0, abs(pick.duration - track.duration) <= 3 { score += 1 }
            if let best, best.score >= score { continue }
            best = (score, song)
        }
        return best?.song
    }
}
