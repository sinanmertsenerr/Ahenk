import Foundation

/// One song in the results of Spotify's own search page.
public struct SpotifySearchRow: Equatable, Sendable {
    /// The base-62 track ID.
    public var id: String
    public var title: String
    /// Everyone the row names; empty when the page did not say.
    public var artists: [String]
    /// What the row also shows, when it does: the album, the song's length
    /// in seconds and its cover (a small one; see `largeCover(of:)`).
    public var album: String?
    public var duration: TimeInterval?
    public var artworkURL: String?

    public init(id: String, title: String, artists: [String], album: String? = nil, duration: TimeInterval? = nil, artworkURL: String? = nil) {
        self.id = id
        self.title = title
        self.artists = artists
        self.album = album
        self.duration = duration
        self.artworkURL = artworkURL
    }
}

/// Spotify's public search page (open.spotify.com/search/…/tracks), as
/// anyone sees it without an account: where to find it, how to read its
/// rows and which row is the song that was asked for.
///
/// The mapping services know few new or local releases (see
/// ``ListenBrainzSpotifyFinder``); Spotify's own search knows every song it
/// has. Its Web API needs a key of a paying account, so the page is read
/// instead, in a web view the app keeps off screen
/// (``SpotifySearchPageReading``).
public enum SpotifySearchPage {
    /// The page that lists the songs for `query` ("artist title").
    public static func url(for query: SongQuery) -> URL? {
        let cleaned = query.cleaned
        let text = [cleaned.artist, cleaned.title].filter { !$0.isEmpty }.joined(separator: " ")
        guard !text.isEmpty else { return nil }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let encoded = text.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "https://open.spotify.com/search/\(encoded)/tracks")
    }

    /// The page that lists the songs for words somebody typed.
    public static func url(forTerm term: String) -> URL? {
        let text = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let encoded = text.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "https://open.spotify.com/search/\(encoded)/tracks")
    }

    /// The cover at 640 pixels: Spotify names a cover's size in the first
    /// part of its ID (`ab67616d00004851…` is 64 pixels, `…0000b273…` 640).
    public static func largeCover(of url: URL) -> URL {
        let text = url.absoluteString
        guard url.host == "i.scdn.co", let range = text.range(of: #"/image/ab67616d0000[0-9a-f]{4}"#, options: .regularExpression) else { return url }
        return URL(string: text.replacingCharacters(in: range, with: "/image/ab67616d0000b273")) ?? url
    }

    /// The search page to have open before the first search. It is a
    /// search itself (for one letter): the page then asks Spotify once,
    /// and that question is what later searches ask again with their own
    /// words (`askScript`).
    public static let warmUpURL = URL(string: "https://open.spotify.com/search/a/tracks")!

    /// The words a search page's address asks for (`/search/<words>/tracks`).
    public static func term(of url: URL) -> String? {
        let parts = url.pathComponents
        guard url.host == host, parts.count >= 3, parts[1] == "search" else { return nil }
        let words = parts[2].trimmingCharacters(in: .whitespacesAndNewlines)
        return words.isEmpty ? nil : words
    }

    /// Added to the search page before its own scripts: keeps what the
    /// page itself is answered when it asks Spotify for the songs of a
    /// search (`searchTracks`), by the words searched. That answer is the
    /// whole of it: IDs, artists, album, cover, length, and whether each
    /// song can be played. Nothing is changed in the page's requests.
    public static let answerHookScript = """
    (function () {
      if (window.__ahenkSearchHook) return;
      window.__ahenkSearchHook = true;
      window.__ahenkSearch = {};
      var keep = function (term, json) {
        var items = (((json || {}).data || {}).searchV2 || {}).tracksV2;
        items = items && items.items;
        if (!term || !Array.isArray(items)) return;
        var rows = [];
        for (var i = 0; i < items.length && rows.length < 30; i++) {
          var data = items[i] && items[i].item && items[i].item.data;
          var match = data && /^spotify:track:([A-Za-z0-9]{22})$/.exec(String(data.uri || ''));
          if (!match || !data.name) continue;
          // Listed and not playable for this listener: not a song to pick.
          if (data.playability && data.playability.playable === false) continue;
          var artists = [];
          var named = (data.artists && data.artists.items) || [];
          for (var j = 0; j < named.length; j++) {
            var name = named[j] && named[j].profile && named[j].profile.name;
            if (name) artists.push(String(name));
          }
          var album = data.albumOfTrack || {};
          var sources = (album.coverArt && album.coverArt.sources) || [];
          var cover = null;
          for (var k = 0; k < sources.length; k++) {
            if (sources[k] && sources[k].url && (!cover || (sources[k].width || 0) > cover.width)) cover = { url: sources[k].url, width: sources[k].width || 0 };
          }
          var length = data.duration && data.duration.totalMilliseconds;
          rows.push({ id: match[1], title: String(data.name), artists: artists, album: album.name || null, duration: length > 0 ? length / 1000 : null, artwork: cover ? cover.url : null });
        }
        var kept = Object.keys(window.__ahenkSearch);
        if (kept.length > 12) delete window.__ahenkSearch[kept[0]];
        window.__ahenkSearch[term] = rows;
      };
      var original = window.fetch;
      // The page's own question, asked again with other words: the same
      // address, headers and body the page sent, only the words changed.
      // Its interface is left out of it, so the answer comes in the time
      // the one request takes.
      window.__ahenkAsk = function (words) {
        var asked = window.__ahenkAsked;
        var term = String(words || '').trim().toLowerCase();
        if (!asked || !term) return false;
        var body = JSON.parse(asked.body);
        body.variables.searchTerm = String(words).trim();
        body.variables.offset = 0;
        delete window.__ahenkSearch['!' + term];
        original.call(window, asked.url, { method: 'POST', headers: asked.headers, body: JSON.stringify(body) })
          .then(function (response) { return response.ok ? response.json() : Promise.reject(response.status); })
          .then(function (json) {
            keep(term, json);
            if (!window.__ahenkSearch[term]) window.__ahenkSearch['!' + term] = 'unreadable';
          })
          .catch(function (reason) {
            // Not taken (a session that ran out): the page asks again itself.
            window.__ahenkAsked = null;
            window.__ahenkSearch['!' + term] = String(reason);
          });
        return true;
      };
      window.fetch = function (input, init) {
        var answer = original.apply(this, arguments);
        try {
          var url = typeof input === 'string' ? input : String((input && input.url) || input || '');
          if (url.indexOf('/pathfinder/') !== -1) {
            var asked = null;
            if (init && typeof init.body === 'string' && init.body.indexOf('searchTracks') !== -1) {
              asked = JSON.parse(init.body).variables;
              var headers = {};
              new Headers(init.headers || {}).forEach(function (value, name) { headers[name] = value; });
              if (asked && headers.authorization) window.__ahenkAsked = { url: url, headers: headers, body: init.body };
            }
            else if (url.indexOf('searchTracks') !== -1) asked = JSON.parse(new URL(url).searchParams.get('variables') || 'null');
            var term = asked && String(asked.searchTerm || '').trim().toLowerCase();
            if (term && !asked.offset) {
              answer.then(function (response) { return response.clone().json(); }).then(function (json) { keep(term, json); }).catch(function () {});
            }
          }
        } catch (e) {}
        return answer;
      };
    })();
    """

    /// Run in the page: what the hook kept for `term`, as the JSON
    /// `rows(fromJSON:)` reads, or `null` while the page has no answer.
    public static func answerScript(term: String) -> String {
        let key = term.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let quoted = (try? JSONSerialization.data(withJSONObject: [key])).flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        return "(function(){var kept=window.__ahenkSearch&&window.__ahenkSearch[\(quoted)[0]];return kept?JSON.stringify({rows:kept}):null;})()"
    }

    /// Run in the page: asks Spotify for `term` the way the page itself
    /// last asked (`__ahenkAsk` in the hook). `true` when it was asked;
    /// `false` when the page has not asked anything yet.
    public static func askScript(term: String) -> String {
        let quoted = (try? JSONSerialization.data(withJSONObject: [term])).flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        return "(function(){try{return !!(window.__ahenkAsk&&window.__ahenkAsk(\(quoted)[0]));}catch(e){return false;}})()"
    }

    /// Run in the page: `true` when the question `askScript` asked for
    /// `term` was not answered (the page must ask anew itself).
    public static func refusedScript(term: String) -> String {
        let key = "!" + term.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let quoted = (try? JSONSerialization.data(withJSONObject: [key])).flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        return "(function(){return !!(window.__ahenkSearch&&window.__ahenkSearch[\(quoted)[0]]);})()"
    }

    /// Run in the page: goes to the search for `url` inside the page that
    /// is open (the page's own router; nothing is loaded anew). `true` when
    /// the page is Spotify's and took the address.
    public static func goScript(to url: URL) -> String {
        let quoted = (try? JSONSerialization.data(withJSONObject: [url.path])).flatMap { String(data: $0, encoding: .utf8) } ?? "[\"/search\"]"
        return "(function(){if(location.host!=='\(host)'||!window.__ahenkSearchHook)return false;var path=\(quoted)[0];if(encodeURI(decodeURI(location.pathname))===path||location.pathname===path)return true;history.pushState(null,'',path);window.dispatchEvent(new PopStateEvent('popstate',{state:null}));return true;})()"
    }

    /// Only this host is ever loaded in the reading web view.
    public static let host = "open.spotify.com"

    /// Run in the page: the first songs it lists, as JSON
    /// (`{"rows": [{"id", "title", "artists", "album", "duration", "artwork"}]}`).
    /// A song is a link to `/track/<id>`; its artists and album are the
    /// links of the same row, its length the row's last cell ("3:06").
    /// Nothing is clicked and nothing plays.
    public static let readScript = """
    (function () {
      var rows = [];
      var seen = {};
      var links = document.querySelectorAll('a[href*="/track/"]');
      for (var i = 0; i < links.length && rows.length < 20; i++) {
        var link = links[i];
        var match = /\\/track\\/([A-Za-z0-9]{22})/.exec(link.getAttribute('href') || '');
        var title = (link.textContent || '').trim();
        if (!match || !title || seen[match[1]]) continue;
        seen[match[1]] = true;
        var row = link.closest('[data-testid="tracklist-row"]') || link.closest('[role="row"]');
        var artists = [];
        var album = null, duration = null, artwork = null;
        if (row) {
          var names = row.querySelectorAll('a[href*="/artist/"]');
          for (var j = 0; j < names.length; j++) {
            var name = (names[j].textContent || '').trim();
            if (name) artists.push(name);
          }
          var albumLink = row.querySelector('a[href*="/album/"]');
          album = albumLink ? (albumLink.textContent || '').trim() : null;
          var image = row.querySelector('img');
          artwork = image ? image.getAttribute('src') : null;
          var cells = row.querySelectorAll('[role="gridcell"]');
          var clock = cells.length ? /(\\d{1,3}):(\\d{2})\\s*$/.exec((cells[cells.length - 1].textContent || '').trim()) : null;
          duration = clock ? Number(clock[1]) * 60 + Number(clock[2]) : null;
        }
        rows.push({ id: match[1], title: title, artists: artists, album: album, duration: duration, artwork: artwork });
      }
      return JSON.stringify({ rows: rows });
    })()
    """

    /// The rows the script answered; `nil` when the answer cannot be read.
    /// Rows without a proper track ID or a title are dropped.
    public static func rows(fromJSON text: String) -> [SpotifySearchRow]? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let items = object["rows"] as? [[String: Any]]
        else { return nil }
        return items.compactMap { item in
            guard let id = item["id"] as? String, SpotifyAppScripts.isBase62ID(id),
                  let title = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty
            else { return nil }
            let artists = (item["artists"] as? [String] ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let album = (item["album"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let duration = (item["duration"] as? NSNumber)?.doubleValue
            let artwork = (item["artwork"] as? String).flatMap { $0.hasPrefix("https://") ? $0 : nil }
            return SpotifySearchRow(
                id: id, title: title, artists: artists, album: album?.isEmpty == false ? album : nil,
                duration: duration.flatMap { $0 > 0 && $0 < 86_400 ? $0 : nil }, artworkURL: artwork
            )
        }
    }

    /// The row that is the song asked for, in the page's own order: first
    /// one with the very title, then one with the plain title (asked with
    /// "(feat. …)", listed without), then one whose title differs only in
    /// its decorations ("- Live Version", "- Remastered"). The artist must
    /// be one of the row's (a row that names nobody is taken on its title:
    /// the search itself asked for the artist). `nil`: none of the rows is
    /// the song.
    public static func bestMatch(_ rows: [SpotifySearchRow], for query: SongQuery) -> String? {
        let title = TrackMatching.normalized(query.title)
        let core = TrackMatching.coreTitle(query.title)
        guard !core.isEmpty else { return nil }
        let candidates = rows.filter { performs($0, artist: query.artist) }
        if let exact = candidates.first(where: { TrackMatching.normalized($0.title) == title }) { return exact.id }
        if let plain = candidates.first(where: { TrackMatching.normalized($0.title) == core }) { return plain.id }
        return candidates.first { TrackMatching.coreTitle($0.title) == core }?.id
    }

    /// Whether one of the row's artists is named, in full, in the asked
    /// artist ("A", "A & B", "A feat. B").
    static func performs(_ row: SpotifySearchRow, artist: String) -> Bool {
        let wanted = TrackMatching.normalized(artist)
        guard !wanted.isEmpty, !row.artists.isEmpty else { return true }
        let padded = " \(wanted) "
        return row.artists.contains { name in
            let plain = TrackMatching.normalized(name)
            guard !plain.isEmpty else { return false }
            return padded.contains(" \(plain) ")
        }
    }
}

/// Opens Spotify's search page and reads its rows (the app does it in a
/// web view that is never shown; tests answer from a table).
public protocol SpotifySearchPageReading: Sendable {
    /// The songs the page lists; `nil` when it could not be read (offline,
    /// no rows in time, a page that changed).
    func rows(for url: URL) async -> [SpotifySearchRow]?
    /// Opens the search page ahead of the first search, where that helps.
    func prepare()
}

extension SpotifySearchPageReading {
    public func prepare() {}
}

/// Songs' Spotify track IDs from Spotify's own search page. Answers are
/// kept a month; a song the page does not list is asked again after a day;
/// a page that could not be read is not remembered at all.
public final class SpotifyPageFinder: SpotifyTrackFinding {
    static let hitLifetime: TimeInterval = 30 * 86_400
    static let missLifetime: TimeInterval = 86_400

    private struct Stored: Codable {
        var id: String?
    }

    private let reader: any SpotifySearchPageReading
    private let cache: CatalogCache
    private let clock: @Sendable () -> Date
    private static let log = AhenkLogger(category: "catalog")

    public init(
        reader: any SpotifySearchPageReading,
        cache: CatalogCache = CatalogCache(directory: nil),
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.reader = reader
        self.cache = cache
        self.clock = clock
    }

    public func spotifyTrackIDs(for songs: [SongQuery]) async -> [SongQuery: String] {
        var found: [SongQuery: String] = [:]
        for song in songs where found[song] == nil {
            let query = song.cleaned
            let key = "spotify-page-id:v1:" + query.cacheKey
            let now = clock()
            if let known = cache.value(Stored.self, forKey: key, maxAge: Self.missLifetime, now: now) {
                if let id = known.id { found[song] = id }
                continue
            }
            if let known = cache.value(Stored.self, forKey: key, maxAge: Self.hitLifetime, now: now), let id = known.id {
                found[song] = id
                continue
            }
            guard let url = SpotifySearchPage.url(for: query), let rows = await reader.rows(for: url) else {
                Self.log.notice("Spotify's search page could not be read")
                continue
            }
            let id = SpotifySearchPage.bestMatch(rows, for: query)
            cache.store(Stored(id: id), forKey: key, onDisk: true, now: clock())
            if let id {
                found[song] = id
                Self.log.info("Spotify's search page lists the song (\(rows.count) rows read)")
            } else {
                Self.log.info("Spotify's search page does not list the song (\(rows.count) rows read)")
            }
        }
        return found
    }
}

/// Several finders, asked in order: a later one is asked only for the
/// songs the earlier ones did not find.
public struct SpotifyFinderChain: SpotifyTrackFinding {
    private let finders: [any SpotifyTrackFinding]

    public init(_ finders: [any SpotifyTrackFinding]) {
        self.finders = finders
    }

    public func spotifyTrackIDs(for songs: [SongQuery]) async -> [SongQuery: String] {
        var found: [SongQuery: String] = [:]
        for finder in finders {
            let missing = songs.filter { found[$0] == nil }
            guard !missing.isEmpty else { break }
            found.merge(await finder.spotifyTrackIDs(for: missing)) { first, _ in first }
        }
        return found
    }
}
