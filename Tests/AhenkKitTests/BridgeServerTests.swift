import Foundation
import Testing
@testable import AhenkKit

// Real sockets on 127.0.0.1 with a stand-in extension. Invented songs only.

private func makeServer(base: Int, count: Int = 4, helloTimeout: TimeInterval = 10, identify: BrowserBridgeServer.BrowserIdentifier? = nil) -> BrowserBridgeServer {
    var timing = BridgeRegistry.Timing()
    timing.helloTimeout = helloTimeout
    timing.identifyTimeout = 0.5
    return BrowserBridgeServer(
        configuration: .init(basePort: base, portCount: count, appVersion: "test", timing: timing, commandTimeout: 2),
        identifier: identify ?? { _, _, _ in BridgeBrowserProcess(processIdentifier: 501, bundleIdentifier: "com.google.Chrome") }
    )
}

private func port(of server: BrowserBridgeServer) async throws -> UInt16 {
    for _ in 0..<200 {
        if case .listening(let port) = server.currentStatus { return port }
        if case .failed(let reason) = server.currentStatus { throw SmokeFailure(reason) }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw SmokeFailure("not listening")
}

private func waitFor(_ condition: () -> Bool) async throws {
    for _ in 0..<300 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("timed out")
}

/// A spare range per test, so tests can run side by side.
private func base() -> Int { 46_000 + Int.random(in: 0..<900) * 4 }

@Suite("Bridge server", .serialized)
struct BridgeServerTests {
    @Test("The installed Dock app keeps YouTube Music requests out of the connected browser")
    func dockAppIsolation() async throws {
        let server = makeServer(base: base(), identify: { _, _, _ in
            BridgeBrowserProcess(processIdentifier: 351, bundleIdentifier: KnownApps.search)
        })
        server.start()
        defer { server.stop() }
        let port = try await port(of: server)
        let client = BridgeLoopbackClient(port: port, origin: BridgeLoopbackClient.extensionOrigin)
        defer { client.close() }
        _ = try await client.greet(profile: "isolation")
        let appID = "com.apple.Safari.WebApp.C4E44AB1-42AB-4B67-99E0-4582AB6C2259"
        let dock = YouTubeMusicPlayback(bundleIdentifiers: [appID])
        let active = PlayerID(source: .youtubeMusic, bundleIdentifier: appID)
        let router = BridgePlaybackRouter(server: server) { site, intent in
            dock.allowsBridge(for: site, intent: intent, active: active, pinned: true)
        }
        let song = CatalogSong(id: "youtubeMusic:YTmusic_Id1", title: "Lake Aurora", artistName: "North Garden")
        let request = BrowserPlayRequest(site: .youtubeMusic, song: song)
        // With no site tab, the normal path would ask the connected browser
        // to create one. With a live tab it would replace the user's song.
        #expect(await router.play(request) == .noExtension)
        #expect(await router.playPlaylist("site:youtubeMusic:PL123", from: nil, on: .youtubeMusic) == .noExtension)
        try await client.send(.tabs([BridgeTab(
            tabID: 9, site: "youtubeMusic", title: "Other Song", artist: "Quiet Skies",
            sampledAt: Date().timeIntervalSince1970 * 1000, state: .playing,
            capabilities: [.playlists, .queue, .queueEdit, .volume, .clip]
        )]))
        try await waitFor { server.currentTabs.count == 1 }
        #expect(await router.play(request) == .noExtension)
        #expect(await router.playlists(on: .youtubeMusic) == nil)
        #expect(await router.queue(on: .youtubeMusic) == nil)
        #expect(await router.playQueueItem(1, on: .youtubeMusic) == false)
        #expect(await router.removeQueueItem(1, on: .youtubeMusic) == false)
        #expect(await router.volume(on: .youtubeMusic) == nil)
        #expect(!router.hasVolume(on: .youtubeMusic))
        await router.setVolume(0.3, on: .youtubeMusic)
        #expect(await router.clip(ofVideo: "YTmusic_Id1") == nil)

        // The first message on this socket must be the fallback from an
        // installation with no Dock app. No real browser participates.
        let fallback = BridgePlaybackRouter(server: server)
        async let played = fallback.play(request)
        guard case .request(let message) = try await client.receive() else { Issue.record("no request"); return }
        #expect(message.kind == .play && message.tabID == 9 && message.site == "youtubeMusic")
        try await client.send(.result(BridgeResult(id: message.id, ok: true, outcome: .started)))
        #expect(await played == .started)
    }

    @Test("The extension connects, reports a tab and takes a command")
    func roundTrip() async throws {
        let server = makeServer(base: base())
        server.start()
        defer { server.stop() }
        let port = try await port(of: server)
        let client = BridgeLoopbackClient(port: port, origin: BridgeLoopbackClient.extensionOrigin)
        defer { client.close() }
        guard case .welcome(let welcome) = try await client.greet(profile: "prof") else { Issue.record("no welcome"); return }
        #expect(welcome.protocolVersion == 1 && welcome.app == "Ahenk")

        let tab = BridgeTab(tabID: 5, site: "soundCloud", url: "https://soundcloud.com/kestrel-vale/saffron-static", title: "Saffron Static",
                            artist: "Kestrel & Vale", sampledAt: Date().timeIntervalSince1970 * 1000, state: .playing, capabilities: [.playPause, .like, .rate])
        try await client.send(.tabs([tab]))
        try await waitFor { server.currentTabs.count == 1 }
        let report = try #require(server.currentTabs.first)
        #expect(report.tabID == "prof/5" && report.site == .soundCloud && report.browserBundleIdentifier == "com.google.Chrome")
        #expect(report.bridgeCapabilities.contains(.rate))

        async let sent = server.send(.setLiked(true), toTab: "prof/5")
        guard case .command(let command) = try await client.receive() else { Issue.record("no command"); return }
        #expect(command.command == .like && command.on == true && command.tabID == 5)
        try await client.send(.result(BridgeResult(id: command.id, ok: true)))
        #expect(await sent)

        async let faster = server.setRate(1.25, forTab: "prof/5")
        guard case .command(let rate) = try await client.receive() else { Issue.record("no rate command"); return }
        #expect(rate.command == .rate && rate.rate == 1.25 && rate.tabID == 5)
        try await client.send(.result(BridgeResult(id: rate.id, ok: true)))
        #expect(await faster)
        #expect(await server.setRate(1.25, forTab: "prof/404") == false, "an unknown tab")

        async let unanswered = server.send(.next, toTab: "prof/5")
        _ = try await client.receive()
        #expect(await unanswered == false, "no answer in time is a failure")
        #expect(await server.send(.next, toTab: "prof/404") == false, "an unknown tab")

        try await client.send(.tabRemoved(tabID: 5))
        try await waitFor { server.currentTabs.isEmpty }
    }

    @Test("A web page's origin is refused")
    func refusesWebOrigins() async throws {
        let server = makeServer(base: base())
        server.start()
        defer { server.stop() }
        let port = try await port(of: server)
        for origin in ["https://music.youtube.com", "chrome-extension://abcdefghijklmnopabcdefghijklmnop", nil] as [String?] {
            let client = BridgeLoopbackClient(port: port, origin: origin)
            await #expect(throws: (any Error).self) { _ = try await client.greet(profile: "x", timeout: 1.5) }
            client.close()
        }
        #expect(server.connectedBrowsers.isEmpty)
    }

    @Test("Several browsers at once; a closed connection takes its tabs along")
    func severalBrowsers() async throws {
        let server = makeServer(base: base())
        server.start()
        defer { server.stop() }
        let port = try await port(of: server)
        let a = BridgeLoopbackClient(port: port, origin: BridgeLoopbackClient.extensionOrigin)
        let b = BridgeLoopbackClient(port: port, origin: "moz-extension://8f5c2a6e-3b1d-4c7a-9e0f-1a2b3c4d5e6f")
        _ = try await a.greet(profile: "chrome")
        _ = try await b.greet(profile: "firefox", browser: "Firefox")
        let now = Date().timeIntervalSince1970 * 1000
        try await a.send(.tabs([BridgeTab(tabID: 1, site: "youtubeMusic", title: "Velvet Harbor Lights", artist: "Orchid Telemetry", sampledAt: now, state: .playing)]))
        try await b.send(.tabs([BridgeTab(tabID: 1, site: "deezer", title: "Marmara Neon", artist: "Deniz Ulaş Trio", sampledAt: now, state: .paused)]))
        try await waitFor { server.currentTabs.count == 2 }
        #expect(Set(server.currentTabs.map(\.tabID)) == ["chrome/1", "firefox/1"])
        #expect(server.connectedBrowsers.count == 2)
        a.close()
        try await waitFor { server.currentTabs.count == 1 }
        #expect(server.currentTabs.first?.tabID == "firefox/1")
        b.close()
    }

    @Test("A connection that never says hello is closed")
    func helloTimeout() async throws {
        let server = makeServer(base: base(), helloTimeout: 0.4)
        server.start()
        defer { server.stop() }
        let client = BridgeLoopbackClient(port: try await port(of: server), origin: BridgeLoopbackClient.extensionOrigin)
        guard case .error(let code, _) = try await client.receive(timeout: 3) else { Issue.record("no error"); return }
        #expect(code == "noHello")
    }

    @Test("A taken port moves the server to the next one in the range")
    func portFallback() async throws {
        let first = base()
        let a = makeServer(base: first)
        a.start()
        defer { a.stop() }
        #expect(try await port(of: a) == UInt16(first))
        let b = makeServer(base: first)
        b.start()
        defer { b.stop() }
        #expect(try await port(of: b) == UInt16(first + 1))
        let c = makeServer(base: first, count: 1)
        c.start()
        defer { c.stop() }
        try await waitFor { if case .failed = c.currentStatus { true } else { false } }
    }

    @Test("Requests reach the tab and their answers come back")
    func requests() async throws {
        let server = makeServer(base: base())
        server.start()
        defer { server.stop() }
        let client = BridgeLoopbackClient(port: try await port(of: server), origin: BridgeLoopbackClient.extensionOrigin)
        defer { client.close() }
        _ = try await client.greet(profile: "p")
        try await client.send(.tabs([BridgeTab(tabID: 2, site: "spotify", title: "Lanterns Under Ice", artist: "Mirela Stoica",
                                               sampledAt: Date().timeIntervalSince1970 * 1000, state: .paused, capabilities: [.playlists, .queue, .volume])]))
        try await waitFor { server.currentTabs.count == 1 }
        let router = BridgePlaybackRouter(server: server)
        #expect(router.isConnected && router.hasVolume(on: .spotifyWeb) && !router.hasVolume(on: .tidal))

        async let lists = router.playlists(on: .spotifyWeb)
        guard case .request(let request) = try await client.receive() else { Issue.record("no request"); return }
        #expect(request.kind == .playlists && request.tabID == 2 && request.site == "spotify")
        try await client.send(.result(BridgeResult(id: request.id, ok: true, playlists: [
            BridgePlaylist(id: "37i9mockPlaylist01", name: "Night Shift Mix", url: "https://open.spotify.com/playlist/37i9mockPlaylist01", songCount: 3),
        ])))
        let playlists = try #require(await lists)
        #expect(playlists.map(\.id) == ["site:spotify:37i9mockPlaylist01"] && playlists.first?.songCount == 3)

        async let played = router.playPlaylist(playlists[0].id, from: 1, on: .spotifyWeb)
        guard case .request(let play) = try await client.receive() else { Issue.record("no request"); return }
        #expect(play.kind == .playPlaylist && play.playlistID == "37i9mockPlaylist01" && play.index == 1)
        #expect(play.playlistURL == "https://open.spotify.com/playlist/37i9mockPlaylist01", "the URL read with the list goes along")
        try await client.send(.result(BridgeResult(id: play.id, ok: true, outcome: .opened)))
        #expect(await played == .opened)

        async let queue = router.queue(on: .spotifyWeb)
        guard case .request(let read) = try await client.receive() else { Issue.record("no request"); return }
        try await client.send(.result(BridgeResult(id: read.id, ok: true, queue: [
            BridgeQueueItem(index: 0, song: BridgeSong(title: "Lanterns Under Ice", artist: "Mirela Stoica"), isCurrent: true),
            BridgeQueueItem(index: 1, song: BridgeSong(title: "Quiet Engines", artist: "Nadia Ferro", trackID: "AhenkMockTrackSpotify2")),
        ])))
        let items = try #require(await queue)
        #expect(items.upNext.map(\.song.title) == ["Quiet Engines"] && items.canRemove == false)
        #expect(items.items[1].song.origin?.id == "spotify:track:AhenkMockTrackSpotify2")
    }

    @Test("Search Web App scopes YouTube Music bridge traffic exclusively to its own connection without bleeding into Search or Chrome")
    func searchWebAppBridgeScoping() async throws {
        let webAppID = "com.officecommun.search.webapp.9B7E1C44-2D8F-4A12-8C31-5E9F0A7B2C11"
        let server = makeServer(base: base(), identify: { _, _, hello in
            if hello.profile == "webapp" {
                return BridgeBrowserProcess(processIdentifier: 801, bundleIdentifier: webAppID)
            }
            return BridgeBrowserProcess(processIdentifier: 351, bundleIdentifier: KnownApps.search)
        })
        server.start()
        defer { server.stop() }
        let port = try await port(of: server)

        // Connect regular Search first with a playing YouTube Music tab and a SoundCloud tab.
        let searchClient = BridgeLoopbackClient(port: port, origin: BridgeLoopbackClient.extensionOrigin)
        defer { searchClient.close() }
        _ = try await searchClient.greet(profile: "regular-search", browser: "Search")
        let nowMs = Date().timeIntervalSince1970 * 1000
        try await searchClient.send(.tabs([
            BridgeTab(
                tabID: 10, site: "youtubeMusic", title: "Regular Browser Song", artist: "Quiet Skies",
                sampledAt: nowMs, state: .playing,
                capabilities: [.playlists, .queue, .queueEdit, .volume, .clip]
            ),
            BridgeTab(
                tabID: 11, site: "soundCloud", title: "Harbor Wind", artist: "Kestrel",
                sampledAt: nowMs, state: .paused,
                capabilities: [.playlists, .queue, .volume]
            ),
        ]))
        try await waitFor { server.currentTabs.count == 2 }

        let ytm = YouTubeMusicPlayback(bundleIdentifiers: [webAppID])
        let pinnedRouter = BridgePlaybackRouter(server: server, access: { site, intent in
            ytm.allowedBridgeBundles(for: site, intent: intent, active: nil, pinned: true)
        })

        // Before Search Web App connects, YT Music requests NEVER touch regular Search.
        let song = CatalogSong(id: "youtubeMusic:YTmusic_Id1", title: "Lake Aurora", artistName: "North Garden")
        let request = BrowserPlayRequest(site: .youtubeMusic, song: song)
        #expect(await pinnedRouter.play(request) == .noExtension)
        #expect(await pinnedRouter.playPlaylist("site:youtubeMusic:PL123", from: nil, on: .youtubeMusic) == .noExtension)
        #expect(await pinnedRouter.playlists(on: .youtubeMusic) == nil)
        #expect(await pinnedRouter.queue(on: .youtubeMusic) == nil)
        #expect(await pinnedRouter.volume(on: .youtubeMusic) == nil)
        #expect(!pinnedRouter.hasVolume(on: .youtubeMusic))
        #expect(await pinnedRouter.clip(ofVideo: "YTmusic_Id1") == nil)
        #expect(await pinnedRouter.videoWords(inTab: nil, videoID: "YTmusic_Id1") == nil)

        // Other music sites (SoundCloud) in regular Search remain accessible.
        async let scLists = pinnedRouter.playlists(on: .soundCloud)
        guard case .request(let scReq) = try await searchClient.receive() else { Issue.record("expected soundCloud request on regular Search"); return }
        #expect(scReq.kind == .playlists && scReq.site == "soundCloud" && scReq.tabID == 11)
        try await searchClient.send(.result(BridgeResult(id: scReq.id, ok: true, playlists: [
            BridgePlaylist(id: "sc1", name: "Coastline", url: "https://soundcloud.com/sets/sc1", songCount: 2),
        ])))
        #expect((await scLists)?.map(\.name) == ["Coastline"])

        // Now connect Search Web App with its own YouTube Music tab.
        let webAppClient = BridgeLoopbackClient(port: port, origin: BridgeLoopbackClient.extensionOrigin)
        defer { webAppClient.close() }
        _ = try await webAppClient.greet(profile: "webapp", browser: "Search")
        try await webAppClient.send(.tabs([
            BridgeTab(
                tabID: 42, site: "youtubeMusic", title: "Lake Aurora", artist: "North Garden",
                sampledAt: nowMs, state: .paused,
                capabilities: [.playlists, .queue, .queueEdit, .volume, .clip]
            ),
        ]))
        try await waitFor { server.currentTabs.count == 3 }
        #expect(pinnedRouter.hasVolume(on: .youtubeMusic))

        // play, playlists, queue, clip, and videoWords ALL route strictly to Search Web App (tab 42), never Search (tab 10).
        async let played = pinnedRouter.play(request)
        guard case .request(let playReq) = try await webAppClient.receive() else { Issue.record("expected play on web app"); return }
        #expect(playReq.kind == .play && playReq.tabID == 42 && playReq.site == "youtubeMusic")
        try await webAppClient.send(.result(BridgeResult(id: playReq.id, ok: true, outcome: .started)))
        #expect(await played == .started)

        async let clip = pinnedRouter.clip(ofVideo: "YTmusic_Id1")
        guard case .request(let clipReq) = try await webAppClient.receive() else { Issue.record("expected clip on web app"); return }
        #expect(clipReq.kind == .clip && clipReq.tabID == 42 && clipReq.videoID == "YTmusic_Id1")
        try await webAppClient.send(.result(BridgeResult(
            id: clipReq.id, ok: true,
            clip: BridgeClip(videoID: "YTmusic_Id1", songID: "SongAudio01", segments: [BridgeClip.Segment(video: 12, song: 0, duration: 180)])
        )))
        #expect(await clip?.videoID == "YTmusic_Id1")

        async let ytmLists = pinnedRouter.playlists(on: .youtubeMusic)
        guard case .request(let plReq) = try await webAppClient.receive() else { Issue.record("expected playlists on web app"); return }
        #expect(plReq.kind == .playlists && plReq.tabID == 42)
        try await webAppClient.send(.result(BridgeResult(id: plReq.id, ok: true, playlists: [
            BridgePlaylist(id: "PLapp1", name: "App Mix", url: "https://music.youtube.com/playlist?list=PLapp1", songCount: 5),
        ])))
        #expect((await ytmLists)?.map(\.id) == ["site:youtubeMusic:PLapp1"])

        async let ytmQueue = pinnedRouter.queue(on: .youtubeMusic)
        guard case .request(let qReq) = try await webAppClient.receive() else { Issue.record("expected queue on web app"); return }
        #expect(qReq.kind == .queue && qReq.tabID == 42)
        try await webAppClient.send(.result(BridgeResult(id: qReq.id, ok: true, queue: [
            BridgeQueueItem(index: 0, song: BridgeSong(title: "Lake Aurora", artist: "North Garden"), isCurrent: true),
            BridgeQueueItem(index: 1, song: BridgeSong(title: "Next Wave", artist: "North Garden"), isCurrent: false),
        ])))
        #expect((await ytmQueue)?.upNext.map(\.song.title) == ["Next Wave"])

        async let words = pinnedRouter.videoWords(inTab: nil, videoID: "YTmusic_Id1")
        guard case .request(let capReq) = try await webAppClient.receive() else { Issue.record("expected captions on web app"); return }
        #expect(capReq.kind == .captions && capReq.tabID == 42 && capReq.videoID == "YTmusic_Id1")
        try await webAppClient.send(.result(BridgeResult(
            id: capReq.id, ok: true,
            captions: [BridgeLyricLine(start: 1.0, end: 2.5, text: "Lake Aurora")]
        )))
        #expect((await words)?.map(\.text) == ["Lake Aurora"])

        // Automatic mode with regular Search active: controls stay on regular Search (tab 10), picks still go to Search Web App (tab 42).
        let activeSearch = PlayerID(source: .youtubeMusic, bundleIdentifier: KnownApps.search, instance: "regular-search/10")
        let autoRouter = BridgePlaybackRouter(server: server, access: { site, intent in
            ytm.allowedBridgeBundles(for: site, intent: intent, active: activeSearch, pinned: false)
        })
        async let autoVolume = autoRouter.volume(on: .youtubeMusic)
        guard case .request(let volReq) = try await searchClient.receive() else { Issue.record("expected volume on regular Search"); return }
        #expect(volReq.kind == .volume && volReq.tabID == 10)
        try await searchClient.send(.result(BridgeResult(id: volReq.id, ok: true, volume: 0.65)))
        #expect(await autoVolume == 0.65)

        async let autoPick = autoRouter.play(request)
        guard case .request(let autoPlayReq) = try await webAppClient.receive() else { Issue.record("expected pick on web app"); return }
        #expect(autoPlayReq.kind == .play && autoPlayReq.tabID == 42)
        try await webAppClient.send(.result(BridgeResult(id: autoPlayReq.id, ok: true, outcome: .started)))
        #expect(await autoPick == .started)
    }
}
