import Foundation

/// Whether Spotify can play a track at all. A track ID may outlive its
/// song: a release that was taken down, or put out again under another ID,
/// keeps its old page with nothing to play. Told to play such a track, the
/// Spotify app stops what plays and starts nothing. An ID that did not
/// come from Spotify's own search (a mapping service's, an old one) is
/// therefore looked at first: the track's public embed page says whether
/// it plays. Read once per track, without an account, and kept.
public final class SpotifyTrackAvailability: Sendable {
    static let playableLifetime: TimeInterval = 7 * 86_400
    static let unplayableLifetime: TimeInterval = 86_400

    private struct Stored: Codable {
        var isPlayable: Bool
    }

    private let fetcher: any HTTPFetching
    private let cache: CatalogCache
    private let clock: @Sendable () -> Date

    public init(fetcher: any HTTPFetching, cache: CatalogCache = CatalogCache(directory: nil), clock: @escaping @Sendable () -> Date = { Date() }) {
        self.fetcher = fetcher
        self.cache = cache
        self.clock = clock
    }

    /// `false`: Spotify has the track's page and nothing to play; `nil`:
    /// it could not be told (offline, a page that changed).
    public func isPlayable(trackID: String) async -> Bool? {
        guard SpotifyAppScripts.isBase62ID(trackID) else { return false }
        let key = "spotify-playable:v1:\(trackID)"
        if let stored = cache.value(Stored.self, forKey: key, maxAge: Self.playableLifetime, now: clock()) {
            if stored.isPlayable { return true }
            if cache.value(Stored.self, forKey: key, maxAge: Self.unplayableLifetime, now: clock()) != nil { return false }
        }
        guard let url = URL(string: "https://open.spotify.com/embed/track/\(trackID)") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        guard let (data, status) = try? await fetcher.send(request) else { return nil }
        // No such track at all.
        if status == 404 {
            cache.store(Stored(isPlayable: false), forKey: key, onDisk: true, now: clock())
            return false
        }
        guard status == 200, data.count < 4_000_000, let html = String(data: data, encoding: .utf8),
              let playable = Self.isPlayable(inEmbedPage: html)
        else { return nil }
        cache.store(Stored(isPlayable: playable), forKey: key, onDisk: true, now: clock())
        return playable
    }

    /// What the embed page's data says about its track; `nil` when it does not say.
    public static func isPlayable(inEmbedPage html: String) -> Bool? {
        guard let start = html.range(of: #"<script id="__NEXT_DATA__"[^>]*>"#, options: .regularExpression),
              let end = html.range(of: "</script>", range: start.upperBound..<html.endIndex),
              let root = try? JSONSerialization.jsonObject(with: Data(html[start.upperBound..<end.lowerBound].utf8)) as? [String: Any],
              let props = (root["props"] as? [String: Any])?["pageProps"] as? [String: Any],
              let entity = ((props["state"] as? [String: Any])?["data"] as? [String: Any])?["entity"] as? [String: Any]
        else { return nil }
        return entity["isPlayable"] as? Bool
    }
}

/// A finder whose IDs are only passed on when Spotify can play them
/// (`SpotifyTrackAvailability`): for IDs that are not Spotify's own answer
/// to a search. An ID that could not be looked at is passed on (the app
/// still says when a song did not start).
public struct PlayableSpotifyFinder: SpotifyTrackFinding {
    private let base: any SpotifyTrackFinding
    private let availability: SpotifyTrackAvailability
    private static let log = AhenkLogger(category: "catalog")

    public init(_ base: any SpotifyTrackFinding, availability: SpotifyTrackAvailability) {
        self.base = base
        self.availability = availability
    }

    public func spotifyTrackIDs(for songs: [SongQuery]) async -> [SongQuery: String] {
        var found = await base.spotifyTrackIDs(for: songs)
        for (song, id) in found where await availability.isPlayable(trackID: id) == false {
            Self.log.info("The mapping service's Spotify track for a song cannot be played on Spotify: not used")
            found[song] = nil
        }
        return found
    }
}
