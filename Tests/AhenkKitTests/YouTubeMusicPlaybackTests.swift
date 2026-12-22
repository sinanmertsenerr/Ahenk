import Foundation
import Testing
@testable import AhenkKit

// Synthetic Safari installations, metadata and catalog answers. No installed
// application or user library is read, and no app or network request is opened.
@Suite("YouTube Music Dock playback")
struct YouTubeMusicPlaybackTests {
    private let appID = "com.apple.Safari.WebApp.ED5C1DEE-C38C-4AAA-B6AC-01B760144108"
    private let otherApp = "com.apple.Safari.WebApp.32C72657-CC82-4901-A49D-D96718E4B3AA"
    private let title = "Lake Aurora"
    private let artist = "North Garden"
    private let watch = "https://music.youtube.com/watch?v=YTmusic_Id1"
    private let now = Date(timeIntervalSince1970: 1_790_123_456)
    private var app: YouTubeMusicPlayback { .init(bundleIdentifiers: [appID]) }
    private var resolver: SourceResolver { SourceResolver(additionalBrowsers: [appID], youtubeMusic: app) }

    private struct Search: SourceSongSearching {
        let matches: [CatalogSong]
        let asked = Recorder<String>()
        func songs(_ term: String, limit: Int) async throws -> [CatalogSong] {
            asked.append(term)
            return Array(matches.prefix(limit))
        }
    }

    private func song(_ id: String = "YTmusic_Id1", artist: String? = nil, duration: Double = 180) -> CatalogSong {
        let track = Track(id: id, source: .youtubeMusic, title: title, artist: artist ?? self.artist, duration: duration)
        return CatalogSong(playing: track)
    }

    private func snapshot(owner: String, tab: String? = nil, playing: Bool = true) -> NowPlayingSnapshot {
        NowPlayingSnapshot(
            track: Track(id: watch, source: .youtubeMusic, title: title, artist: artist, duration: 180),
            bundleIdentifier: owner, instanceIdentifier: tab, elapsedTime: 24, playbackRate: playing ? 1 : 0,
            timestamp: now, capabilities: .transport, contentKind: .music
        )
    }

    @Test("WebKit's parent identifies only the verified web app, independent of the displayed name")
    func identifiesInstalledApp() throws {
        let fields: [String: Any] = [
            "bundleIdentifier": "com.apple.WebKit.GPU", "parentApplicationBundleIdentifier": appID,
            "processIdentifier": 1616, "title": title, "artist": artist, "album": "Still Water",
            "playing": true, "elapsedTime": 21, "uniqueIdentifier": 98765, "contentItemIdentifier": "12345678"
        ]
        let payload = AdapterPayload(fields: fields, artworkData: Data([1, 2, 3]))
        let snapshot = try #require(payload.snapshot(resolver: resolver, artworkAspectRatio: 1, now: now))
        #expect(snapshot.bundleIdentifier == appID)
        #expect(snapshot.processIdentifier == 1616)
        #expect(snapshot.track.source == .youtubeMusic && snapshot.contentKind == .music)
        #expect(snapshot.track.id == TrackMatching.metadataKey(title: title, artist: artist, album: "Still Water"))
        #expect(snapshot.elapsedTime == 21 && snapshot.artworkData == Data([1, 2, 3]))
        #expect(snapshot.capabilities.contains(.playPause) && snapshot.capabilities.contains(.seek))
        #expect(!resolver.isBrowser(appID))
        #expect(resolver.kind(of: otherApp) == .browser)
        #expect(resolver.kind(of: KnownApps.search) == .browser)
        #expect(resolver.kind(of: KnownApps.spotify) == .musicApp(.spotify))
        var other = payload
        other.parentBundleIdentifier = otherApp
        #expect(other.snapshot(resolver: resolver, artworkAspectRatio: 1, now: now)?.track.source == .otherApp)
        #expect(!YouTubeMusicPlayback(bundleIdentifiers: [KnownApps.safari, KnownApps.search]).installed)
    }

    @Test("Direct owner reports clean branded titles and preserve a real watch link")
    func directOwner() throws {
        var payload = AdapterPayload(bundleIdentifier: appID, title: title + " – YouTube Music", artist: artist + " - Topic",
                                     playing: true, trackIdentifier: watch + "&list=PL1")
        let direct = try #require(payload.snapshot(resolver: resolver, artworkAspectRatio: nil, now: now))
        #expect(direct.track.title == title && direct.track.artist == artist)
        #expect(direct.track.source == .youtubeMusic && direct.track.id == watch)
        payload.isAdvertisement = true
        #expect(payload.snapshot(resolver: resolver, artworkAspectRatio: nil, now: now)?.contentKind == .advertisement)
    }

    @Test("Continue Playing recovers old generic entries without modifying another app's history")
    func history() {
        let track = Track(id: "mr:81234567", source: .otherApp, title: title, artist: artist + " - Topic")
        let saved = RecentlyPlayedItem(track: track, bundleIdentifier: appID, playedAt: now)
        let recovered = app.recentSong(saved)
        #expect(recovered.origin?.source == .youtubeMusic && recovered.artistName == artist)
        #expect(YouTubeMusicPlayback.watchURL(for: recovered) == nil)
        #expect(saved.track == track)
        var unrelated = saved
        unrelated.bundleIdentifier = otherApp
        #expect(app.recentSong(unrelated).origin?.source == .otherApp)
        #expect(YouTubeMusicPlayback().recentSong(saved).origin?.source == .otherApp)
    }

    @Test("Exact search picks and known history links never repeat a metadata search")
    func directPicks() async throws {
        let search = Search(matches: [])
        let url = try #require(URL(string: watch))
        for direct in [song(), song(watch), CatalogSong(id: "youtubeMusic:YTmusic_Id1", title: title, artistName: artist)] {
            let target = await YouTubeMusicPlayback.destination(for: direct, search: search, interactive: false)
            #expect(target == .watch(url))
        }
        #expect(search.asked.values.isEmpty)
    }

    @Test("Albums and metadata-only history select the right artist and closest recording")
    func albumMatch() async throws {
        let candidates = [
            song("YTmusic_Id2", artist: "A Different Band"), song("YTmusic_Id3", duration: 278),
            song("YTmusic_Id4", duration: 189), song()
        ]
        let search = Search(matches: candidates)
        let album = CatalogSong(id: "itunes:777", title: title, artistName: artist, duration: 180)
        let url = try #require(URL(string: watch))
        for item in [album, song("mr:12345678")] {
            let target = await YouTubeMusicPlayback.destination(for: item, search: search, interactive: false)
            #expect(target == .watch(url))
        }
        #expect(search.asked.values == ["Lake Aurora North Garden", "Lake Aurora North Garden"])
    }

    @Test("Interactive misses show a safe app search. Queue misses never open a page")
    func noMatch() async throws {
        let search = Search(matches: [song("YTmusic_Id2", artist: "Different")])
        let item = CatalogSong(id: "itunes:71", title: "Göl + İpek & Su #2", artistName: artist)
        let destination = await YouTubeMusicPlayback.destination(for: item, search: search, interactive: true)
        guard case .search(let url) = destination else { Issue.record("missing manual search"); return }
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "https" && components.host == "music.youtube.com" && components.path == "/search")
        #expect(components.queryItems == [URLQueryItem(name: "q", value: item.title + " " + artist)])
        #expect(components.percentEncodedQuery?.contains("%2B") == true)
        #expect(await YouTubeMusicPlayback.destination(for: item, search: search, interactive: false) == nil)
    }

    @Test("YT links drop tracking parameters, validate IDs and never redirect")
    func links() throws {
        let url = try #require(URL(string: watch))
        #expect(YouTubeMusicPlayback.link(watch + "&list=PL12&si=tracking") == .track(url))
        #expect(YouTubeMusicPlayback.link(" https://youtu.be/YTmusic_Id1?t=15 ") == .track(url))
        let list = try #require(URL(string: "https://music.youtube.com/playlist?list=PL_A1-2"))
        #expect(YouTubeMusicPlayback.link("https://www.youtube.com/playlist?list=PL_A1-2&si=tracking") == .playlist(list))
        for invalid in [
            "YTmusic_Id1", "javascript:alert(1)", "https://music.youtube.com.example.org/watch?v=YTmusic_Id1",
            "https://music.youtube.com@other.example/watch?v=YTmusic_Id1", "https://x@music.youtube.com/watch?v=YTmusic_Id1",
            "https://music.youtube.com:8443/watch?v=YTmusic_Id1", "https://music.youtube.com/watch?v=short",
            "https://music.youtube.com/playlist?list=PL1%2Fother", "https://music.youtube.com/playlist?list="
        ] { #expect(YouTubeMusicPlayback.link(invalid) == nil, "\(invalid)") }
        #expect(YouTubeMusicPlayback.playlistURL(id: String(repeating: "a", count: 129)) == nil)
    }

    @Test("Pinning YouTube Music excludes Search even while Search plays and the app is paused")
    func pinnedHub() {
        let tab = snapshot(owner: KnownApps.search, tab: "search/1")
        let paused = snapshot(owner: appID, playing: false)
        var hub = HubCore(configuration: .init(selection: .pinned(.youtubeMusic), youtubeMusic: app))
        hub.ingest([tab], from: "bridge", now: now)
        #expect(hub.state.activeID == nil)
        #expect(hub.provider(for: .play, on: .init(snapshot: tab)) == nil)
        hub.ingest([paused], from: "system", now: now)
        #expect(hub.state.activeID?.bundleIdentifier == appID)
        #expect(hub.provider(for: .play, on: .init(snapshot: paused)) == "system")
        hub.setConfiguration(.init(selection: .automatic, youtubeMusic: app), now: now)
        #expect(hub.state.activeID?.bundleIdentifier == KnownApps.search)
        hub.setConfiguration(.init(selection: .pinned(.youtubeMusic)), now: now)
        #expect(hub.provider(for: .play, on: .init(snapshot: tab)) == "bridge")
    }

    @Test("A Dock queue cannot be confirmed, advanced or resumed by the same title in Search")
    func queueOwnership() throws {
        var queue = PlayQueue()
        queue.start([song(), song("YTmusic_Id2")], at: 0, context: .continuePlaying)
        let first = try #require(queue.current)
        var attempt = PlaybackAttempt(entryID: first.id, song: first.song, source: .youtubeMusic,
                                      requestedAt: now, youtubeMusic: app)
        let tab = snapshot(owner: KnownApps.search, tab: "search/1")
        var playing = snapshot(owner: appID)
        #expect(QueueConductorPolicy.decide(attempt: attempt, queue: queue, snapshot: tab, lastOwn: nil, now: now) == .none)
        #expect(QueueConductorPolicy.decide(attempt: attempt, queue: queue, snapshot: playing, lastOwn: nil, now: now) == .confirmed)
        attempt.confirmedAt = now
        #expect(QueueConductorPolicy.wakeTime(attempt: attempt, snapshot: tab, now: now) == nil)
        #expect(QueueConductorPolicy.decide(attempt: attempt, queue: queue, snapshot: tab, lastOwn: playing, now: now) == .takenOver)
        playing.elapsedTime = 179.9
        #expect(QueueConductorPolicy.decide(attempt: attempt, queue: queue, snapshot: playing, lastOwn: playing, now: now) == .advance)
    }

    @Test("Only an explicitly active tab in Automatic can use tab-only controls when the app is installed")
    func bridgeBoundaries() {
        let dock = PlayerID(source: .youtubeMusic, bundleIdentifier: appID)
        let tab = PlayerID(source: .youtubeMusic, bundleIdentifier: KnownApps.search, instance: "search/1")
        #expect(!app.allowsBridge(for: .youtubeMusic, intent: .pick, active: tab, pinned: false))
        #expect(!app.allowsBridge(for: .youtubeMusic, active: dock, pinned: false))
        #expect(!app.allowsBridge(for: .youtubeMusic, active: tab, pinned: true))
        #expect(!app.allowsBridge(for: .youtubeMusic, active: nil, pinned: false))
        #expect(app.allowsBridge(for: .youtubeMusic, active: tab, pinned: false))
        #expect(!app.allowsBridge(for: .youtube, intent: .captions, active: dock, pinned: false))
        #expect(app.allowsBridge(for: .youtube, intent: .pick, active: dock, pinned: false))
        #expect(app.allowsBridge(for: .soundCloud, active: dock, pinned: true))
        #expect(YouTubeMusicPlayback().allowsBridge(for: .youtubeMusic, intent: .pick, active: nil, pinned: false))
    }
}
