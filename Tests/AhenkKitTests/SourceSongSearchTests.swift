import Foundation
import Testing
@testable import AhenkKit

// Invented songs, artists and IDs only.

private struct TableReader: SpotifySearchPageReading {
    var rows: [SpotifySearchRow]?
    func rows(for url: URL) async -> [SpotifySearchRow]? { rows }
}

/// YouTube Music's search as a stand-in: answers by the filter a request
/// names (none, "Songs" or "Videos"), and records what was asked.
private struct YouTubeMusicSite: HTTPFetching {
    var everything: String?
    var songs: String?
    var videos: String?
    let asked = Recorder<String>()

    func get(_ url: URL) async throws -> (data: Data, status: Int) { throw URLError(.unsupportedURL) }

    func send(_ request: URLRequest) async throws -> (data: Data, status: Int) {
        guard let data = request.httpBody, let body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw URLError(.badURL) }
        let filter = body["params"] as? String
        let name = filter == YouTubeMusicMatcher.songsFilter ? "songs" : filter == YouTubeMusicMatcher.videosFilter ? "videos" : "everything"
        asked.append(name)
        let answer = name == "songs" ? songs : name == "videos" ? videos : everything
        guard let answer else { throw URLError(.timedOut) }
        return (Data(answer.utf8), 200)
    }
}

/// One row of a YouTube Music list, as the site writes it.
private func row(_ id: String, _ title: String, artists: [String], detail: String, type: String) -> String {
    let credits = artists.map { #"{"text":"\#($0)","navigationEndpoint":{"browseEndpoint":{"browseId":"UC\#($0.count)"}}}"# }.joined(separator: #",{"text":" & "},"#)
    return """
    {"musicResponsiveListItemRenderer":{"flexColumns":[
      {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"\(title)","navigationEndpoint":{"watchEndpoint":{"videoId":"\(id)",
        "watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"\(type)"}}}}}]}}},
      {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[\(credits),{"text":" • "},{"text":"\(detail)"}]}}}
    ]}}
    """
}

/// The card YouTube Music puts above a search's list.
private func card(tap: String, title: String, subtitle: String) -> String {
    #"{"contents":{"tabbedSearchResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[{"musicCardShelfRenderer":{"#
        + #""title":{"runs":[{"text":"\#(title)"}]},"subtitle":{"runs":\#(subtitle)},"onTap":\#(tap)}}]}}}}]}}}"#
}

@Suite("A source's own search")
struct SourceSongSearchTests {
    @Test("Spotify's rows are songs with their track ID, album, length and a large cover")
    func spotify() async throws {
        let json = """
        {"rows": [
          {"id": "4uLU6hMCjMI75M1A2tKUQC", "title": " Velvet Harbor Lights ", "artists": ["Orchid Telemetry", "Nadia Ferro"], "album": "Tidal Glass", "duration": 214,
           "artwork": "https://i.scdn.co/image/ab67616d00004851aabbccddeeff00112233445566"},
          {"id": "1301WleyT98MSxVHPZCA6M", "title": "Quiet Engines", "artists": [], "album": "", "duration": null, "artwork": "data:image/png;base64,xx"},
          {"id": "short", "title": "Not a track"}
        ]}
        """
        let rows = try #require(SpotifySearchPage.rows(fromJSON: json))
        #expect(rows.count == 2)
        #expect(rows[0] == SpotifySearchRow(
            id: "4uLU6hMCjMI75M1A2tKUQC", title: "Velvet Harbor Lights", artists: ["Orchid Telemetry", "Nadia Ferro"], album: "Tidal Glass",
            duration: 214, artworkURL: "https://i.scdn.co/image/ab67616d00004851aabbccddeeff00112233445566"
        ))
        #expect(rows[1] == SpotifySearchRow(id: "1301WleyT98MSxVHPZCA6M", title: "Quiet Engines", artists: []))

        let songs = try await SpotifySongSearch(reader: TableReader(rows: rows), source: .spotify).songs("velvet harbor", limit: 50)
        let song = try #require(songs.first)
        #expect(song.id == "spotify:track:4uLU6hMCjMI75M1A2tKUQC" && song.artistName == "Orchid Telemetry, Nadia Ferro")
        #expect(song.albumTitle == "Tidal Glass" && song.duration == 214)
        #expect(song.artwork == .remote(URL(string: "https://i.scdn.co/image/ab67616d0000b273aabbccddeeff00112233445566")!))
        // The pick is that very track, in the app and in the web player.
        #expect(song.originID(in: .spotify) == "spotify:track:4uLU6hMCjMI75M1A2tKUQC")
        let web = SpotifySongSearch.song(from: rows[0], source: .spotifyWeb)
        #expect(BrowserPlaybackPolicy.bridgeSong(web, on: .spotifyWeb, spotifyTrackID: nil).trackID == "4uLU6hMCjMI75M1A2tKUQC")
        // A page that could not be read is an error (the catalog's results stand); no words, no search.
        await #expect(throws: CatalogError.offline) { try await SpotifySongSearch(reader: TableReader(rows: nil), source: .spotify).songs("velvet", limit: 50) }
        #expect(try await SpotifySongSearch(reader: TableReader(rows: rows), source: .spotify).songs("  ", limit: 50).isEmpty)
        #expect(SpotifySearchPage.url(forTerm: "Kıyıdan Sesler & co")?.absoluteString == "https://open.spotify.com/search/K%C4%B1y%C4%B1dan%20Sesler%20%26%20co/tracks")
        // Only Spotify's covers are resized.
        let other = URL(string: "https://example.com/image/ab67616d00004851aabb")!
        #expect(SpotifySearchPage.largeCover(of: other) == other)
    }

    @Test("A YouTube Music entry is a song opened by its own address there")
    func youtubeMusic() throws {
        let entry = YouTubeMusicEntry(id: "ahenkMock01", title: "Velvet Harbor Lights", artists: ["Orchid Telemetry", "Nadia Ferro"], duration: 214, kind: .artTrack)
        let song = try #require(YouTubeMusicSongSearch.song(from: entry))
        #expect(song.id == "youtubeMusic:ahenkMock01" && song.artistName == "Orchid Telemetry, Nadia Ferro" && song.duration == 214)
        #expect(!YouTubeSongs.isVideo(song), "a song, not one of YouTube's videos")
        let asked = BrowserPlaybackPolicy.bridgeSong(song, on: .youtubeMusic, spotifyTrackID: nil)
        #expect(asked.trackID == "ahenkMock01" && asked.url == "https://music.youtube.com/watch?v=ahenkMock01")
        #expect(YouTubeMusicSongSearch.song(from: YouTubeMusicEntry(id: "bad", title: "x", artists: [], duration: nil, kind: .userUpload)) == nil)
    }

    @Test("YouTube Music's top result is read from its card when it plays; an artist, an album or an episode is not")
    func youtubeMusicTop() throws {
        let video = card(
            tap: #"{"watchEndpoint":{"videoId":"ahenkMock07","watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"MUSIC_VIDEO_TYPE_OMV"}}}}"#,
            title: "Velvet Harbor Lights",
            subtitle: #"[{"text":"Video"},{"text":" • "},{"text":"Orchid Telemetry","navigationEndpoint":{"browseEndpoint":{"browseId":"UC1"}}},{"text":" & "},"#
                + #"{"text":"Nadia Ferro","navigationEndpoint":{"browseEndpoint":{"browseId":"UC2"}}},{"text":" • "},{"text":"6.7M views"},{"text":" • "},{"text":"3:51"}]"#
        )
        let top = try #require(YouTubeMusicMatcher.topEntry(from: Data(video.utf8)))
        #expect(top == YouTubeMusicEntry(id: "ahenkMock07", title: "Velvet Harbor Lights", artists: ["Orchid Telemetry", "Nadia Ferro"], duration: 231, kind: .officialVideo))
        // A song's card: its recording, the artists as plain text.
        let song = card(
            tap: #"{"watchEndpoint":{"videoId":"ahenkMock08","watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"MUSIC_VIDEO_TYPE_ATV"}}}}"#,
            title: "Quiet Engines", subtitle: #"[{"text":"Song"},{"text":" • "},{"text":"Nadia Ferro"},{"text":" • "},{"text":"Tidal Glass"},{"text":" • "},{"text":"3:07"}]"#
        )
        #expect(YouTubeMusicMatcher.topEntry(from: Data(song.utf8)) == YouTubeMusicEntry(id: "ahenkMock08", title: "Quiet Engines", artists: ["Nadia Ferro"], duration: 187, kind: .artTrack))
        let artist = card(
            tap: #"{"browseEndpoint":{"browseId":"UC1","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ARTIST"}}}}"#,
            title: "Orchid Telemetry", subtitle: #"[{"text":"Artist"},{"text":" • "},{"text":"1.1M monthly audience"}]"#
        )
        #expect(YouTubeMusicMatcher.topEntry(from: Data(artist.utf8)) == nil)
        let episode = card(
            tap: #"{"watchEndpoint":{"videoId":"ahenkMock09","watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"MUSIC_VIDEO_TYPE_PODCAST_EPISODE"}}}}"#,
            title: "Harbor Talk", subtitle: #"[{"text":"Episode"},{"text":" • "},{"text":"Mar 17"}]"#
        )
        #expect(YouTubeMusicMatcher.topEntry(from: Data(episode.utf8)) == nil)
        #expect(YouTubeMusicMatcher.topEntry(from: Data(#"{"contents":{}}"#.utf8)) == nil)
    }

    @Test("YouTube Music lists its songs and its videos apart, with its own top result on top")
    func youtubeMusicLists() throws {
        let song = YouTubeMusicEntry(id: "ahenkMock01", title: "Velvet Harbor Lights", artists: ["Orchid Telemetry"], duration: 187, kind: .artTrack)
        let clip = YouTubeMusicEntry(id: "ahenkMock02", title: "Velvet Harbor Lights", artists: ["Orchid Telemetry"], duration: 231, kind: .officialVideo)
        let copy = YouTubeMusicEntry(id: "ahenkMock03", title: "Orchid Telemetry - Velvet Harbor Lights (Lyrics)", artists: ["A Channel"], duration: 188, kind: .userUpload)
        let listed = YouTubeMusicSongSearch.results(YouTubeMusicResults(top: clip, songs: [song], videos: [clip, copy]), limit: 50)
        #expect(listed.songs.map(\.id) == ["youtubeMusic:ahenkMock01"])
        #expect(listed.videos.map(\.id) == ["youtubeMusic:ahenkMock02", "youtubeMusic:ahenkMock03"])
        #expect(listed.top == .video(listed.videos[0]) && listed.firstPlayable == listed.videos[0])
        #expect(listed.artists.isEmpty && listed.albums.isEmpty, "nothing from another catalog")
        // A video is played on YouTube Music by its own ID, as a song is.
        let asked = BrowserPlaybackPolicy.bridgeSong(listed.videos[1], on: .youtubeMusic, spotifyTrackID: nil)
        #expect(asked.trackID == "ahenkMock03" && asked.url == "https://music.youtube.com/watch?v=ahenkMock03")
        // A song on top is a song; without the site's top result the first
        // song stands, and without songs the first video.
        #expect(YouTubeMusicSongSearch.results(YouTubeMusicResults(top: song, songs: [song], videos: [clip]), limit: 50).top == .song(listed.songs[0]))
        #expect(YouTubeMusicSongSearch.results(YouTubeMusicResults(songs: [song], videos: [clip]), limit: 50).top == .song(listed.songs[0]))
        let onlyVideos = YouTubeMusicSongSearch.results(YouTubeMusicResults(videos: [copy, clip]), limit: 1)
        #expect(onlyVideos.top == .video(onlyVideos.videos[0]) && onlyVideos.videos.count == 1)
        #expect(YouTubeMusicSongSearch.results(YouTubeMusicResults(), limit: 50).isEmpty)
    }

    @Test("YouTube Music is asked three times at once; a whole answer is kept, a site that does not answer is an error")
    func youtubeMusicAsking() async throws {
        let everything = card(
            tap: #"{"watchEndpoint":{"videoId":"ahenkMock02","watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"MUSIC_VIDEO_TYPE_OMV"}}}}"#,
            title: "Velvet Harbor Lights", subtitle: #"[{"text":"Video"},{"text":" • "},{"text":"Orchid Telemetry"},{"text":" • "},{"text":"3:51"}]"#
        )
        let songs = #"{"contents":["# + row("ahenkMock01", "Velvet Harbor Lights", artists: ["Orchid Telemetry"], detail: "3:07", type: "MUSIC_VIDEO_TYPE_ATV") + "]}"
        let videos = #"{"contents":["# + row("ahenkMock02", "Velvet Harbor Lights", artists: ["Orchid Telemetry"], detail: "3:51", type: "MUSIC_VIDEO_TYPE_OMV") + ","
            + row("ahenkMock03", "Velvet Harbor Lights (Lyrics)", artists: ["A Channel"], detail: "3:08", type: "MUSIC_VIDEO_TYPE_UGC") + "]}"
        let site = YouTubeMusicSite(everything: everything, songs: songs, videos: videos)
        let search = YouTubeMusicSongSearch(matcher: YouTubeMusicMatcher(fetcher: site, region: { "tr" }))
        let found = try await search.results("velvet harbor", limit: 50)
        #expect(found.top == .video(try #require(found.videos.first)))
        #expect(found.songs.map(\.title) == ["Velvet Harbor Lights"] && found.songs[0].duration == 187)
        #expect(found.videos.map(\.id) == ["youtubeMusic:ahenkMock02", "youtubeMusic:ahenkMock03"])
        #expect(Set(site.asked.values) == ["everything", "songs", "videos"] && site.asked.values.count == 3)
        // The same words again (in other letters) are listed from memory.
        #expect(try await search.results("  Velvet HARBOR ", limit: 50) == found)
        #expect(site.asked.values.count == 3)

        // The top result's card could not be had: the first song is on top.
        let noCard = YouTubeMusicSite(everything: nil, songs: songs, videos: videos)
        let plain = try await YouTubeMusicSongSearch(matcher: YouTubeMusicMatcher(fetcher: noCard, region: { "TR" })).results("velvet", limit: 50)
        #expect(plain.top == .song(plain.songs[0]) && plain.videos.count == 2)
        // One list came: it is listed, and the next search asks again.
        let halfSite = YouTubeMusicSite(everything: everything, songs: songs, videos: nil)
        let half = YouTubeMusicSongSearch(matcher: YouTubeMusicMatcher(fetcher: halfSite, region: { "TR" }))
        #expect(try await half.results("velvet", limit: 50).videos.isEmpty)
        _ = try await half.results("velvet", limit: 50)
        #expect(halfSite.asked.values.count == 6)
        // Neither list: the search says the site did not answer.
        let silent = YouTubeMusicSongSearch(matcher: YouTubeMusicMatcher(fetcher: YouTubeMusicSite(), region: { "TR" }))
        await #expect(throws: CatalogError.offline) { try await silent.results("velvet", limit: 50) }
        #expect(try await silent.results("   ", limit: 50).isEmpty, "no words, no search")
    }

    @Test("Deezer's answer is read; its error object is not an answer")
    func deezer() throws {
        let answer = """
        {"data": [
          {"id": 3769517842, "title": "Velvet Harbor Lights", "duration": 214, "explicit_lyrics": true, "link": "https://www.deezer.com/track/3769517842",
           "artist": {"name": "Orchid Telemetry"}, "album": {"title": "Tidal Glass", "cover_big": "https://cdn-images.dzcdn.net/images/cover/abc/500x500-000000-80-0-0.jpg"}},
          {"id": 12, "title": "  "}
        ], "total": 2}
        """
        let songs = try #require(DeezerSongSearch.songs(from: Data(answer.utf8)))
        #expect(songs.count == 1)
        let song = songs[0]
        #expect(song.id == "deezer:3769517842" && song.title == "Velvet Harbor Lights" && song.artistName == "Orchid Telemetry")
        #expect(song.albumTitle == "Tidal Glass" && song.duration == 214 && song.isExplicit)
        #expect(song.origin?.source == .deezer && song.origin?.id == "https://www.deezer.com/track/3769517842")
        #expect(BrowserPlaybackPolicy.bridgeSong(song, on: .deezer, spotifyTrackID: nil).url == "https://www.deezer.com/track/3769517842")
        #expect(DeezerSongSearch.songs(from: Data(#"{"error": {"type": "Exception", "code": 4}}"#.utf8)) == nil)
        #expect(DeezerSongSearch.url(forTerm: "velvet harbor", limit: 500)?.absoluteString == "https://api.deezer.com/search?q=velvet%20harbor&limit=50")
    }

    @Test("The search page's address names its words, and is gone to inside the open page")
    func page() throws {
        let url = try #require(SpotifySearchPage.url(forTerm: "Kıyıdan Sesler & co"))
        #expect(SpotifySearchPage.term(of: url) == "Kıyıdan Sesler & co")
        #expect(SpotifySearchPage.term(of: SpotifySearchPage.warmUpURL) == "a")
        #expect(SpotifySearchPage.term(of: URL(string: "https://open.spotify.com/search")!) == nil)
        #expect(SpotifySearchPage.askScript(term: #"a"];alert(1);//"#).contains(#"\"];alert(1);"#))
        #expect(SpotifySearchPage.term(of: URL(string: "https://example.com/search/piano/tracks")!) == nil)
        // The scripts carry the words as data, never as code.
        let tricky = try #require(SpotifySearchPage.url(forTerm: #"a"];alert(1);//"#))
        #expect(SpotifySearchPage.goScript(to: tricky).contains(#"\"];alert(1);"#))
        #expect(SpotifySearchPage.answerScript(term: #"  A"B  "#).contains(#"["a\"b"]"#), "lower case, trimmed, quoted")
        // The page's own answer is kept by the hook as the rows the reader reads.
        #expect(SpotifySearchPage.answerHookScript.contains("searchTracks") && SpotifySearchPage.answerHookScript.contains("playable === false"))
    }
}
