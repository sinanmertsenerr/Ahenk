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

    @Test("Session-scoped request IDs are unique across server restarts and never restart at r1")
    func sessionScopedRequestIDs() async throws {
        var receivedIDs: [String] = []
        for _ in 0..<2 {
            let server = makeServer(base: base())
            server.start()
            defer { server.stop() }
            let client = BridgeLoopbackClient(port: try await port(of: server), origin: BridgeLoopbackClient.extensionOrigin)
            defer { client.close() }
            _ = try await client.greet(profile: "restart")
            try await client.send(.tabs([BridgeTab(
                tabID: 7, site: "youtubeMusic", title: "Harbor Lights", artist: "North Garden",
                sampledAt: Date().timeIntervalSince1970 * 1000, state: .playing, capabilities: [.playPause, .volume]
            )]))
            try await waitFor { server.currentTabs.count == 1 }
            async let ok = server.send(.pause, toTab: "restart/7")
            guard case .command(let cmd) = try await client.receive() else { Issue.record("no command"); return }
            receivedIDs.append(cmd.id)
            try await client.send(.result(BridgeResult(id: cmd.id, ok: true)))
            #expect(await ok)
        }
        #expect(receivedIDs.count == 2)
        #expect(receivedIDs[0] != receivedIDs[1])
        #expect(!receivedIDs.contains("r1"))
        #expect(receivedIDs[0].hasSuffix("-1") && receivedIDs[1].hasSuffix("-1"))
    }

    @Test("Simultaneous Search and Search Web App with identical numeric tab IDs stay isolated")
    func identicalTabIDIsolation() async throws {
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

        let searchClient = BridgeLoopbackClient(port: port, origin: BridgeLoopbackClient.extensionOrigin)
        let webAppClient = BridgeLoopbackClient(port: port, origin: BridgeLoopbackClient.extensionOrigin)
        defer { searchClient.close(); webAppClient.close() }
        _ = try await searchClient.greet(profile: "search", browser: "Search")
        _ = try await webAppClient.greet(profile: "webapp", browser: "Search")

        let nowMs = Date().timeIntervalSince1970 * 1000
        try await searchClient.send(.tabs([BridgeTab(
            tabID: 42, site: "youtubeMusic", title: "Regular Search Song", artist: "Quiet Skies",
            sampledAt: nowMs, state: .playing, capabilities: [.volume, .clip]
        )]))
        try await webAppClient.send(.tabs([BridgeTab(
            tabID: 42, site: "youtubeMusic", title: "Web App Song", artist: "North Garden",
            sampledAt: nowMs, state: .playing, capabilities: [.volume, .clip]
        )]))
        try await waitFor { server.currentTabs.count == 2 }

        let ytm = YouTubeMusicPlayback(bundleIdentifiers: [webAppID])
        let activeSearch = PlayerID(source: .youtubeMusic, bundleIdentifier: KnownApps.search, instance: "search/42")
        let searchRouter = BridgePlaybackRouter(server: server, activePlayer: { activeSearch }, access: { site, intent in
            ytm.allowedBridgeBundles(for: site, intent: intent, active: activeSearch, pinned: false)
        })
        #expect(searchRouter.clipTab?.tabID == "search/42")
        async let searchClip = searchRouter.clipResult(ofVideo: "YTmusic_Id1")
        guard case .request(let req1) = try await searchClient.receive() else { Issue.record("expected clip on regular Search"); return }
        #expect(req1.kind == .clip && req1.tabID == 42)
        try await searchClient.send(.result(BridgeResult(
            id: req1.id, ok: true, tabID: 42,
            clip: BridgeClip(videoID: "YTmusic_Id1", songID: "SongAudio01", segments: [BridgeClip.Segment(video: 10, song: 0, duration: 180)])
        )))
        #expect((try? (await searchClip).get())?.songID == "SongAudio01")

        let activeWebApp = PlayerID(source: .youtubeMusic, bundleIdentifier: webAppID, instance: "webapp/42")
        let webAppRouter = BridgePlaybackRouter(server: server, activePlayer: { activeWebApp }, access: { site, intent in
            ytm.allowedBridgeBundles(for: site, intent: intent, active: activeWebApp, pinned: false)
        })
        #expect(webAppRouter.clipTab?.tabID == "webapp/42")
        async let appClip = webAppRouter.clipResult(ofVideo: "YTmusic_Id2")
        guard case .request(let req2) = try await webAppClient.receive() else { Issue.record("expected clip on Search Web App"); return }
        #expect(req2.kind == .clip && req2.tabID == 42)
        try await webAppClient.send(.result(BridgeResult(
            id: req2.id, ok: true, tabID: 42,
            clip: BridgeClip(videoID: "YTmusic_Id2", songID: "SongAudio02", direction: .counterpart, songVideoType: "MUSIC_VIDEO_TYPE_ATV", segments: [BridgeClip.Segment(video: 20, song: 0, duration: 180)])
        )))
        let got = try (await appClip).get()
        #expect(got.songID == "SongAudio02" && got.direction == .counterpart && got.songVideoType == "MUSIC_VIDEO_TYPE_ATV")
    }

    @Test("clipResult preserves explicit failure reasons for Stage 2 retry lifecycle")
    func clipFailureOutcomes() async throws {
        let webAppID = "com.officecommun.search.webapp.9B7E1C44-2D8F-4A12-8C31-5E9F0A7B2C11"
        let server = makeServer(base: base(), identify: { _, _, _ in
            BridgeBrowserProcess(processIdentifier: 801, bundleIdentifier: webAppID)
        })
        server.start()
        defer { server.stop() }
        let port = try await port(of: server)

        let ytm = YouTubeMusicPlayback(bundleIdentifiers: [webAppID])
        let router = BridgePlaybackRouter(server: server, access: { site, intent in
            ytm.allowedBridgeBundles(for: site, intent: intent, active: nil, pinned: true)
        })

        // Invalid video ID & disconnected before any browser connects.
        #expect(await router.clipResult(ofVideo: "short") == .failure(.rejected("invalid-video-id")))
        #expect(await router.clipResult(ofVideo: "YTmusic_Id1") == .failure(.disconnected))

        // Denied access (e.g., Safari Web App only).
        let safariOnly = YouTubeMusicPlayback(bundleIdentifiers: ["com.apple.Safari.WebApp.ED5C1DEE-C38C-4AAA-B6AC-01B760144108"])
        let deniedRouter = BridgePlaybackRouter(server: server, access: { site, intent in
            safariOnly.allowedBridgeBundles(for: site, intent: intent, active: nil, pinned: true)
        })
        #expect(await deniedRouter.clipResult(ofVideo: "YTmusic_Id1") == .failure(.noCapability))

        let client = BridgeLoopbackClient(port: port, origin: BridgeLoopbackClient.extensionOrigin)
        defer { client.close() }
        _ = try await client.greet(profile: "webapp", browser: "Search")
        try await waitFor { server.connectedBrowsers.first?.bundleIdentifier == webAppID }

        // Connected with no YTM tab -> tabMissing.
        #expect(await router.clipResult(ofVideo: "YTmusic_Id1") == .failure(.tabMissing))

        // Connected with YTM tab lacking .clip capability -> noCapability.
        let nowMs = Date().timeIntervalSince1970 * 1000
        try await client.send(.tabs([BridgeTab(
            tabID: 42, site: "youtubeMusic", title: "Lake Aurora", artist: "North Garden",
            sampledAt: nowMs, state: .playing, capabilities: [.playPause]
        )]))
        try await waitFor { server.currentTabs.count == 1 }
        #expect(await router.clipResult(ofVideo: "YTmusic_Id1") == .failure(.noCapability))

        // Add .clip capability and verify each extension-reported failure reason.
        try await client.send(.tabs([BridgeTab(
            tabID: 42, site: "youtubeMusic", title: "Lake Aurora", artist: "North Garden",
            sampledAt: nowMs, state: .playing, capabilities: [.playPause, .clip]
        )]))
        try await waitFor { server.currentTabs.first?.bridgeCapabilities.contains(.clip) == true }

        let cases: [(BridgeResult, BridgeFailure)] = [
            (BridgeResult(id: "", ok: false, outcome: .failed, error: "tab-missing"), .tabMissing),
            (BridgeResult(id: "", ok: false, outcome: .failed, error: "no-capability"), .noCapability),
            (BridgeResult(id: "", ok: false, outcome: .notFound), .noPairing),
            (BridgeResult(id: "", ok: false, outcome: .failed, error: "invalid-pairing-response"), .rejected("invalid-pairing-response")),
            (BridgeResult(id: "", ok: true, tabID: 99, clip: BridgeClip(videoID: "YTmusic_Id1", songID: "SongAudio01", segments: [BridgeClip.Segment(video: 1, song: 0, duration: 10)])), .invalidResponse),
            (BridgeResult(id: "", ok: true, tabID: 42, clip: BridgeClip(videoID: "YTmusic_Id1", songID: "YTmusic_Id1", segments: [BridgeClip.Segment(video: 1, song: 0, duration: 10)])), .invalidResponse),
        ]
        for (reply, expected) in cases {
            async let result = router.clipResult(ofVideo: "YTmusic_Id1")
            guard case .request(let req) = try await client.receive() else { Issue.record("expected clip request"); return }
            var wire = reply
            wire.id = req.id
            try await client.send(.result(wire))
            #expect(await result == .failure(expected))
        }
    }

    @Test("heldSoundResult checks track identity and survives profile reconnect without stale connection IDs")
    func heldSoundReconnectAndTrackGuard() async throws {
        let server = makeServer(base: base())
        server.start()
        defer { server.stop() }
        let port = try await port(of: server)

        let first = BridgeLoopbackClient(port: port, origin: BridgeLoopbackClient.extensionOrigin)
        defer { first.close() }
        _ = try await first.greet(profile: "sound-prof")
        let nowMs = Date().timeIntervalSince1970 * 1000
        try await first.send(.tabs([BridgeTab(
            tabID: 8, site: "youtubeMusic", title: "Lake Aurora", artist: "North Garden",
            sampledAt: nowMs, state: .playing, trackID: "YTmusic_Id1", capabilities: [.sound, .volume]
        )]))
        try await waitFor { server.currentTabs.count == 1 }
        let report = try #require(server.currentTabs.first)

        // Mismatched trackID is rejected before sending over the socket.
        #expect(await server.heldSoundResult(inTab: "sound-prof/8", trackID: "https://music.youtube.com/watch?v=OtherTrack1", from: 0, seconds: 8) == .failure(.tabMissing))

        // Reconnect from the same profile: carried-over tab immediately reflects the new connection ID.
        let second = BridgeLoopbackClient(port: port, origin: BridgeLoopbackClient.extensionOrigin)
        defer { second.close() }
        _ = try await second.greet(profile: "sound-prof")
        try await waitFor { server.currentTabs.first?.connectionID != report.connectionID }

        let router = BridgePlaybackRouter(server: server)
        #expect(router.hasVolume(on: .youtubeMusic), "carried-over tab stays usable right after reconnect")

        async let sound = server.heldSoundResult(inTab: "sound-prof/8", trackID: report.snapshot.track.id, from: 5, seconds: 10)
        guard case .request(let req) = try await second.receive() else { Issue.record("expected sound request on new connection"); return }
        #expect(req.kind == .sound && req.tabID == 8 && req.from == 5 && req.seconds == 10)
        try await second.send(.result(BridgeResult(id: req.id, ok: true, tabID: 8, sound: BridgeSound(heldFrom: 0, heldUntil: 20))))
        let reply = try (await sound).get()
        #expect(reply.ok && reply.sound?.heldUntil == 20)
    }
}
