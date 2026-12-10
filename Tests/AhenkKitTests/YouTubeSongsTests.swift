import Foundation
import Testing
@testable import AhenkKit

// Invented videos, channels and songs only.

private struct StubVideos: YouTubeVideoSearching {
    var videos: [YouTubeVideo] = []
    var fails = false
    func search(_ query: String) async throws -> [YouTubeVideo] {
        if fails { throw CatalogError.rateLimited }
        return videos
    }
}

@Suite("YouTube's videos in the player's search")
struct YouTubeSongsTests {
    let clip = YouTubeVideo(id: "ahenkMock01", title: "Orchid Telemetry - Velvet Harbor Lights (Official Video)", channel: "Tidal Glass Records", duration: 214)
    let topic = YouTubeVideo(id: "ahenkMock02", title: "Quiet Engines", channel: "Nadia Ferro - Topic", duration: 187, isArtTrack: true)
    let live = YouTubeVideo(id: "ahenkMock03", title: "Saffron Static (Live Now)", channel: "Kestrel & Vale", isLive: true)
    let catalogSong = CatalogSong(id: "itunes:1", title: "Velvet Harbor Lights", artistName: "Orchid Telemetry", albumTitle: "Tidal Glass", duration: 214)

    @Test("A video becomes a song that is opened by its own address")
    func videoAsSong() throws {
        let song = try #require(YouTubeSongs.song(from: clip))
        #expect(song.id == "youtube:ahenkMock01" && YouTubeSongs.isVideo(song))
        #expect(song.title == clip.title && song.artistName == "Tidal Glass Records" && song.duration == 214)
        #expect(song.url?.absoluteString == "https://www.youtube.com/watch?v=ahenkMock01")
        #expect(song.artwork == .remote(URL(string: "https://i.ytimg.com/vi/ahenkMock01/mqdefault.jpg")!))
        // The site is asked for that very video, not for a search by title.
        let asked = BrowserPlaybackPolicy.bridgeSong(song, on: .youtube, spotifyTrackID: nil)
        #expect(asked.trackID == "ahenkMock01" && asked.url == "https://www.youtube.com/watch?v=ahenkMock01")
        // What the tab then reports is recognised as this pick.
        let playing = Track(id: "https://www.youtube.com/watch?v=ahenkMock01", source: .youtube, title: "Another title the site shows", artist: "Somebody")
        #expect(SongMatching.matches(song, playing))
        // On another site the video's ID means nothing: found by title there.
        #expect(BrowserPlaybackPolicy.bridgeSong(song, on: .youtubeMusic, spotifyTrackID: nil).trackID == nil)
    }

    @Test("The channel's decorations are not the artist; a live stream is not a song")
    func channelsAndStreams() throws {
        #expect(try #require(YouTubeSongs.song(from: topic)).artistName == "Nadia Ferro")
        #expect(YouTubeSongs.song(from: live) == nil)
        #expect(YouTubeSongs.song(from: YouTubeVideo(id: "not an id", title: "x", channel: "y")) == nil)
        #expect(!YouTubeSongs.isVideo(catalogSong))
    }

    @Test("A video several channels share names them all, not \u{201C}and 2 more\u{201D}")
    func sharedVideo() throws {
        let json = #"""
        {"contents":[{"videoRenderer":{"videoId":"ahenkMock04","title":{"runs":[{"text":"Orchid Telemetry - Velvet Harbor Lights"}]},"lengthText":{"simpleText":"3:51"},
          "ownerText":{"runs":[{"text":"Tidal Glass Records and 2 more","navigationEndpoint":{"showDialogCommand":{"panelLoadingStrategy":{"inlineContent":{"dialogViewModel":{
            "header":{"dialogHeaderViewModel":{"headline":{"content":"Collaborators"}}},
            "customContent":{"listViewModel":{"listItems":[
              {"listItemViewModel":{"title":{"content":"Tidal Glass Records"},"subtitle":{"content":"@tidalglass"}}},
              {"listItemViewModel":{"title":{"content":"Orchid Telemetry"},"subtitle":{"content":"@orchid"}}},
              {"listItemViewModel":{"title":{"content":"Nadia Ferro - Topic"},"subtitle":{"content":"@nadia"}}}]}}}}}}}}]}}},
         {"videoRenderer":{"videoId":"ahenkMock05","title":{"runs":[{"text":"Quiet Engines"}]},"ownerText":{"runs":[{"text":"Nadia Ferro","navigationEndpoint":{"browseEndpoint":{"browseId":"UC1"}}}]}}}]}
        """#
        let videos = try YouTubeSearchDecoder.videos(fromJSON: Data(json.utf8))
        #expect(videos.map(\.collaborators) == [["Tidal Glass Records", "Orchid Telemetry", "Nadia Ferro - Topic"], nil])
        #expect(videos[0].channel == "Tidal Glass Records and 2 more", "the wallpaper's ranking reads the channel as before")
        #expect(try #require(YouTubeSongs.song(from: videos[0])).artistName == "Tidal Glass Records, Orchid Telemetry, Nadia Ferro")
        #expect(try #require(YouTubeSongs.song(from: videos[1])).artistName == "Nadia Ferro")
    }

    @Test("The source's videos are the whole list: nothing from another catalog beside them")
    func results() {
        let results = YouTubeSongs.results(videos: [clip, live, topic])
        #expect(results.videos.map(\.id) == ["youtube:ahenkMock01", "youtube:ahenkMock02"])
        #expect(results.songs.isEmpty && results.albums.isEmpty && results.artists.isEmpty)
        #expect(results.top == .video(results.videos[0]) && results.firstPlayable == results.videos[0])
        #expect(YouTubeSongs.results(videos: [clip, topic], limit: 1).videos.count == 1)
        #expect(YouTubeSongs.results(videos: []).isEmpty)
    }

    @Test("A source that does not answer is an error, not another catalog's songs")
    func search() async throws {
        let found = try await SourceSearch.search("velvet", in: YouTubeSongSearch(videos: StubVideos(videos: [clip])), limit: 50)
        #expect(found.videos.map(\.id) == ["youtube:ahenkMock01"] && found.songs.isEmpty && found.artists.isEmpty && found.albums.isEmpty)
        // It knows none: an empty list (the search says "nothing found").
        #expect(try await SourceSearch.search("velvet", in: YouTubeSongSearch(videos: StubVideos()), limit: 50).isEmpty)
        await #expect(throws: CatalogError.rateLimited) {
            try await SourceSearch.search("velvet", in: YouTubeSongSearch(videos: StubVideos(fails: true)), limit: 50)
        }
    }

    @Test("A clip shows its own picture; a song played over its album cover keeps the cover")
    func clipPictures() {
        func playing(_ source: MusicSource, id: String, kind: SongVideoKind?) -> NowPlayingSnapshot {
            NowPlayingSnapshot(
                track: Track(id: id, source: source, title: "Velvet Harbor Lights", artist: "Orchid Telemetry"),
                elapsedTime: 0, playbackRate: 1, timestamp: .distantPast, contentKind: .music, songVideoKind: kind
            )
        }
        let wide = ["https://i.ytimg.com/vi/ahenkMock01/hq720.jpg", "https://i.ytimg.com/vi/ahenkMock01/mqdefault.jpg"]
        #expect(YouTubeSongs.widePictureURLs(videoID: "ahenkMock01").map(\.absoluteString) == wide)
        #expect(YouTubeSongs.widePictureURLs(videoID: "not an id").isEmpty)
        let clip = playing(.youtubeMusic, id: "https://music.youtube.com/watch?v=ahenkMock01", kind: .officialVideo)
        #expect(YouTubeSongs.clipPictureURLs(for: clip).map(\.absoluteString) == wide)
        #expect(YouTubeSongs.clipPictureURLs(for: playing(.youtube, id: "https://www.youtube.com/watch?v=ahenkMock01", kind: .userVideo)).count == 2)
        // On YouTube itself a video is a clip unless its page calls it a still.
        #expect(YouTubeSongs.clipPictureURLs(for: playing(.youtube, id: "https://www.youtube.com/watch?v=ahenkMock01", kind: nil)).count == 2)
        // The album's cover over the song: the cover stays, and may come larger from the catalog.
        let still = playing(.youtubeMusic, id: "https://music.youtube.com/watch?v=ahenkMock01", kind: .artTrack)
        #expect(YouTubeSongs.clipPictureURLs(for: still).isEmpty)
        #expect(YouTubeSongs.clipPictureURLs(for: playing(.youtubeMusic, id: "https://music.youtube.com/watch?v=ahenkMock01", kind: nil)).isEmpty)
        #expect(YouTubeSongs.clipPictureURLs(for: playing(.spotify, id: "spotify:track:x", kind: nil)).isEmpty)
        #expect(ArtworkPolicy.allowsCatalogLookup(source: .youtubeMusic, kind: .music, isMusicVideo: still.isMusicVideo))
        // The catalog's cover is the song's, not the clip's.
        #expect(!ArtworkPolicy.allowsCatalogLookup(source: .youtubeMusic, kind: .music, isMusicVideo: clip.isMusicVideo))
        #expect(!ArtworkPolicy.allowsCatalogLookup(source: .youtube, kind: .music, isMusicVideo: true))
    }
}
