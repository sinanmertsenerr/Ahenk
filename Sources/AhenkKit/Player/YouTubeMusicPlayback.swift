import Foundation

/// The Dock web app and a browser tab share a service, but are different
/// players. Only the bundle identifiers verified from the installed app's
/// manifest qualify. Never infer the app from an artist, title or Safari PID.
public struct YouTubeMusicPlayback: Sendable, Hashable {
    public static let safariWebAppPrefix = YouTubeMusicWebApp.safariWebApp + "."
    public static let searchWebAppPrefix = YouTubeMusicWebApp.searchWebApp + "."

    public enum BridgeAccess: Equatable, Sendable {
        case denied
        case anyBrowser
        case only(Set<String>)

        public var isAllowed: Bool {
            switch self {
            case .denied: false
            case .anyBrowser: true
            case .only(let bundles): !bundles.isEmpty
            }
        }

        public func allows(bundleIdentifier: String?) -> Bool {
            switch self {
            case .denied: false
            case .anyBrowser:
                // Standalone apps require an explicit, verified grant.
                bundleIdentifier.map { !$0.hasPrefix(searchWebAppPrefix) && !$0.hasPrefix(safariWebAppPrefix) } ?? true
            case .only(let bundles): bundleIdentifier.map(bundles.contains) ?? false
            }
        }
    }

    public let bundleIdentifiers: Set<String>
    public let bridgeBundleIdentifiers: Set<String>

    public init(bundleIdentifiers: Set<String> = [], bridgeBundleIdentifiers: Set<String>? = nil) {
        let valid = bundleIdentifiers.filter(Self.isValidBundleIdentifier)
        self.bundleIdentifiers = valid
        if let bridgeBundleIdentifiers {
            self.bridgeBundleIdentifiers = bridgeBundleIdentifiers.filter {
                valid.contains($0) && Self.isSearchWebAppIdentifier($0)
            }
        } else {
            self.bridgeBundleIdentifiers = valid.filter(Self.isSearchWebAppIdentifier)
        }
    }

    public init(installations: [YouTubeMusicWebApp.Installation]) {
        self.init(
            bundleIdentifiers: Set(installations.map(\.identifier)),
            bridgeBundleIdentifiers: Set(installations.filter { $0.kind == .searchWebApp }.map(\.identifier))
        )
    }

    public static func isSafariWebAppIdentifier(_ bundleID: String) -> Bool {
        bundleID.hasPrefix(safariWebAppPrefix) && UUID(uuidString: String(bundleID.dropFirst(safariWebAppPrefix.count))) != nil
    }

    public static func isSearchWebAppIdentifier(_ bundleID: String) -> Bool {
        bundleID.hasPrefix(searchWebAppPrefix) && UUID(uuidString: String(bundleID.dropFirst(searchWebAppPrefix.count))) != nil
    }

    /// A discovery hint only. Ownership requires a verified installation.
    public static func isValidBundleIdentifier(_ bundleID: String) -> Bool {
        isSafariWebAppIdentifier(bundleID) || isSearchWebAppIdentifier(bundleID)
    }

    public var installed: Bool { !bundleIdentifiers.isEmpty }
    public var hasBridgeCapableApp: Bool { !bridgeBundleIdentifiers.isEmpty }

    public func isBridgeCapable(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return bridgeBundleIdentifiers.contains(bundleID)
    }

    public func owns(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return bundleIdentifiers.contains(bundleID)
    }

    public func owns(_ player: PlayerID) -> Bool {
        guard player.source == .youtubeMusic, owns(player.bundleIdentifier) else { return false }
        return player.instance == nil || isBridgeCapable(player.bundleIdentifier)
    }

    /// Which browser extension connections may handle a request for `source`:
    /// - A Search Web App owns its own extension bridge (`.only(bridgeBundleIdentifiers)`),
    ///   never bleeding into regular Search, Chrome, or Safari.
    /// - A Safari Web App has no extension bridge (`.denied`).
    /// - In Automatic mode, an actively playing regular browser tab keeps its
    ///   own controls while new YouTube Music picks still target the Dock app.
    public func allowedBridgeBundles(
        for source: MusicSource,
        intent: BrowserPlaybackPolicy.Intent = .controls,
        active: PlayerID?,
        pinned: Bool
    ) -> BridgeAccess {
        guard source.isSite else { return .denied }
        guard installed else { return .anyBrowser }

        let activeIsOwned = active.map(owns) == true
        let activeBridgeBundle: String? = {
            guard let id = active?.bundleIdentifier, isBridgeCapable(id) else { return nil }
            return id
        }()

        if intent == .captions, activeIsOwned, activeBridgeBundle == nil { return .denied }
        if intent == .captions, pinned || activeIsOwned {
            if let activeBridgeBundle { return .only([activeBridgeBundle]) }
            return hasBridgeCapableApp ? .only(bridgeBundleIdentifiers) : .denied
        }

        guard source == .youtubeMusic else { return .anyBrowser }

        if pinned {
            if let activeBridgeBundle { return .only([activeBridgeBundle]) }
            return hasBridgeCapableApp ? .only(bridgeBundleIdentifiers) : .denied
        }

        if intent == .pick {
            return hasBridgeCapableApp ? .only(bridgeBundleIdentifiers) : .denied
        }

        if let activeBridgeBundle {
            return .only([activeBridgeBundle])
        }
        if activeIsOwned {
            return .denied
        }
        guard let active, active.source == .youtubeMusic, active.instance != nil, !owns(active.bundleIdentifier) else {
            return .denied
        }
        if let bundle = active.bundleIdentifier {
            return .only([bundle])
        }
        return .anyBrowser
    }

    /// Keep a user's existing browser session available in Automatic. An
    /// explicit YouTube Music selection always targets the installed app.
    public func allowsBridge(
        for source: MusicSource, intent: BrowserPlaybackPolicy.Intent = .controls, active: PlayerID?, pinned: Bool
    ) -> Bool {
        allowedBridgeBundles(for: source, intent: intent, active: active, pinned: pinned).isAllowed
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
