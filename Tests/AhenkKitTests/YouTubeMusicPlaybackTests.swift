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

    @Test("Dock YouTube Music distinguishes open video clips from album songs via thumbnail ratio, album and title")
    func distinguishesClipFromSong() throws {
        // Album song: square cover and album name → artTrack (not a clip).
        let songPayload = AdapterPayload(
            bundleIdentifier: "com.apple.WebKit.GPU", parentBundleIdentifier: appID,
            title: title, artist: artist, album: "Still Water", duration: 234, playing: true
        )
        let song = try #require(songPayload.snapshot(resolver: resolver, artworkAspectRatio: 1.0, now: now))
        #expect(song.songVideoKind == .artTrack && !song.isMusicVideo)

        // Open music video clip: empty album and 16:9 thumbnail → officialVideo (clip).
        let clipPayload = AdapterPayload(
            bundleIdentifier: "com.apple.WebKit.GPU", parentBundleIdentifier: appID,
            title: title, artist: artist, album: "", duration: 287, playing: true
        )
        let clip = try #require(clipPayload.snapshot(resolver: resolver, artworkAspectRatio: 400.0 / 225.0, now: now))
        #expect(clip.songVideoKind == .officialVideo && clip.isMusicVideo && clip.contentKind == .music)

        // Single with empty album but square cover → still a song, not a clip.
        let squareSingle = try #require(clipPayload.snapshot(resolver: resolver, artworkAspectRatio: 1.0, now: now))
        #expect(squareSingle.songVideoKind == .artTrack && !squareSingle.isMusicVideo)

        // Explicit video marker in title with empty album → recognized as clip even before artwork arrives.
        let titledClip = AdapterPayload(
            bundleIdentifier: "com.apple.WebKit.GPU", parentBundleIdentifier: appID,
            title: "\(title) (Official Music Video)", artist: artist, album: "", duration: 242, playing: true
        )
        let early = try #require(titledClip.snapshot(resolver: resolver, artworkAspectRatio: nil, now: now))
        #expect(early.songVideoKind == .officialVideo && early.isMusicVideo)

        // A video mediaType on the Dock app marks a clip without demoting contentKind out of music.
        var videoMedia = clipPayload
        videoMedia.mediaType = "MRMediaRemoteMediaTypeVideo"
        let typed = try #require(videoMedia.snapshot(resolver: resolver, artworkAspectRatio: nil, now: now))
        #expect(typed.contentKind == .music && typed.songVideoKind == .officialVideo && typed.isMusicVideo)
    }

    @Test("Video evidence takes precedence over an album and square artwork")
    func videoAlbum() {
        var payload = AdapterPayload(bundleIdentifier: appID, title: title, artist: artist, album: "Still Water")
        #expect(payload.snapshot(resolver: resolver, artworkAspectRatio: 1.78, now: now)?.songVideoKind == .officialVideo)
        payload.mediaType = "Video"
        #expect(payload.snapshot(resolver: resolver, artworkAspectRatio: 1, now: now)?.songVideoKind == .officialVideo)
        payload.mediaType = nil
        payload.title = "\(title) (Official Video)"
        #expect(payload.snapshot(resolver: resolver, artworkAspectRatio: 1, now: now)?.songVideoKind == .officialVideo)
    }

    @Test("Discovery replaces both owner sets in one snapshot, including a migration while registration is pending")
    func migration() {
        let url = URL(fileURLWithPath: "/Applications/Music.app")
        let safari = YouTubeMusicWebApp.Installation(url: url, identifier: appID)
        let search = YouTubeMusicWebApp.Installation(url: url, identifier: searchAppID, kind: .searchWebApp)
        var current = YouTubeMusicPlayback(installations: [safari])
        #expect(current.bundleIdentifiers == [appID] && current.bridgeBundleIdentifiers.isEmpty)
        current = YouTubeMusicPlayback(installations: [])
        #expect(!current.installed && !current.hasBridgeCapableApp)
        current = YouTubeMusicPlayback(installations: [search])
        #expect(current.bundleIdentifiers == [searchAppID] && current.bridgeBundleIdentifiers == [searchAppID])
        #expect(!YouTubeMusicPlayback.isValidBundleIdentifier(searchAppID + ".helper"))
        #expect(!YouTubeMusicPlayback.isValidBundleIdentifier("com.apple.Safari.WebApp.fake"))
        #expect(!YouTubeMusicPlayback.BridgeAccess.anyBrowser.allows(bundleIdentifier: searchAppID))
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

    // MARK: Search Dock Web App

    private let searchUUID = "9B7E1C44-2D8F-4A12-8C31-5E9F0A7B2C11"
    private var searchAppID: String { "com.officecommun.search.webapp.\(searchUUID)" }
    private let otherSearchAppID = "com.officecommun.search.webapp.0E6F2D99-44A1-4B28-9E15-2C3D4E5F6A7B"

    private func searchPlist(
        uuid: String? = nil,
        bundleID: String? = nil,
        host: Any? = KnownApps.search,
        version: Any? = 1,
        flag: Any? = true,
        executable: Any? = "SearchWebApp",
        startURL: Any? = "https://music.youtube.com/",
        scope: Any? = "https://music.youtube.com/"
    ) -> [String: Any] {
        let resolvedUUID = uuid ?? searchUUID
        var info: [String: Any] = [
            "CFBundleIdentifier": bundleID ?? "com.officecommun.search.webapp.\(resolvedUUID)",
            "SearchWebAppUUID": resolvedUUID,
        ]
        if let flag { info["SearchWebApp"] = flag }
        if let version { info["SearchWebAppVersion"] = version }
        if let host { info["SearchWebAppHostBundleIdentifier"] = host }
        if let executable { info["CFBundleExecutable"] = executable }
        if let startURL { info["SearchWebAppStartURL"] = startURL }
        if let scope { info["SearchWebAppScope"] = scope }
        return info
    }

    private func safariPlist(uuid: String = "ED5C1DEE-C38C-4AAA-B6AC-01B760144108") -> [String: Any] {
        [
            "CFBundleIdentifier": "com.apple.Safari.WebApp.\(uuid)",
            "LSTemplateApplication": true,
            "LSTemplateApplicationParameters": [
                "CFBundleIdentifier": "com.apple.Safari.WebApp",
                "TemplateAppUUID": uuid,
            ],
            "WKManifestURL": "https://music.youtube.com/manifest.webmanifest",
            "Manifest": [
                "start_url": "https://music.youtube.com/?source=pwa",
                "scope": "/",
            ],
        ]
    }

    private func writeBundle(
        at appURL: URL,
        info: [String: Any],
        executableName: String? = nil,
        createMacOSDir: Bool = false
    ) throws {
        let fm = FileManager.default
        let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        if createMacOSDir || executableName != nil {
            let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
            try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
            if let executableName {
                try Data("#!/bin/sh\n".utf8).write(to: macOS.appendingPathComponent(executableName))
            }
        }
    }

    @Test("Search Web App and Safari Web App manifest and bundle verification enforce strict contract and symlink containment")
    func webAppManifestAndBundleVerification() throws {
        let scratch = ScratchDirectory()
        let base = scratch.url.resolvingSymlinksInPath()
        let userApps = base.appendingPathComponent("UserApps", isDirectory: true)
        let outside = base.appendingPathComponent("Outside", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: userApps, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)

        // Valid Search Web App + valid Safari Web App discovered together.
        let searchBundle = userApps.appendingPathComponent("YouTube Music Search.app", isDirectory: true)
        try writeBundle(at: searchBundle, info: searchPlist(), executableName: "SearchWebApp")

        let pwaBundle = userApps.appendingPathComponent("YouTube Music PWA.app", isDirectory: true)
        let pwaUUID = "11223344-5566-4777-8888-99AABBCCDDEE"
        try writeBundle(
            at: pwaBundle,
            info: searchPlist(uuid: pwaUUID, startURL: "https://music.youtube.com/?source=pwa", scope: "/"),
            executableName: "SearchWebApp"
        )

        let noScopeBundle = userApps.appendingPathComponent("YouTube Music NoScope.app", isDirectory: true)
        let noScopeUUID = "22334455-6677-4888-9999-AABBCCDDEEFF"
        try writeBundle(
            at: noScopeBundle,
            info: searchPlist(uuid: noScopeUUID, scope: nil),
            executableName: "SearchWebApp"
        )

        let safariBundle = userApps.appendingPathComponent("YouTube Music Safari.app", isDirectory: true)
        try writeBundle(at: safariBundle, info: safariPlist())

        let discovered = YouTubeMusicWebApp.discover(in: [userApps]) { _, _ in true }
        #expect(discovered.count == 4)
        func hasInstall(_ url: URL, _ id: String, _ kind: YouTubeMusicWebApp.Installation.Kind) -> Bool {
            discovered.contains {
                $0.identifier == id
                    && $0.kind == kind
                    && $0.url.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path
            }
        }
        #expect(hasInstall(searchBundle, searchAppID, .searchWebApp))
        #expect(hasInstall(pwaBundle, "com.officecommun.search.webapp.\(pwaUUID)", .searchWebApp))
        #expect(hasInstall(noScopeBundle, "com.officecommun.search.webapp.\(noScopeUUID)", .searchWebApp))
        #expect(hasInstall(safariBundle, appID, .safariWebApp))

        // Unregistered bundles are rejected even with valid manifests.
        #expect(YouTubeMusicWebApp.installation(at: searchBundle, registered: { _, _ in false }) == nil)
        #expect(YouTubeMusicWebApp.installation(at: safariBundle, registered: { _, _ in false }) == nil)

        // Safari Web App with Contents/MacOS is rejected.
        let spoofedSafari = scratch.url.appendingPathComponent("SpoofedSafari.app", isDirectory: true)
        try writeBundle(at: spoofedSafari, info: safariPlist(), createMacOSDir: true)
        #expect(YouTubeMusicWebApp.installation(at: spoofedSafari, registered: { _, _ in true }) == nil)

        // Manifest-level rejections for Search Web App.
        let invalidManifests: [[String: Any]] = [
            searchPlist(host: "com.google.Chrome"),
            searchPlist(version: 2),
            searchPlist(version: true),
            searchPlist(version: 1.0),
            searchPlist(flag: false),
            searchPlist(flag: 1),
            searchPlist(uuid: "not-a-uuid"),
            searchPlist(bundleID: "com.officecommun.search.webapp.00000000-0000-4000-8000-000000000000"),
            searchPlist(executable: nil),
            searchPlist(executable: ""),
            searchPlist(executable: "../bin/sh"),
            searchPlist(executable: "sub/SearchWebApp"),
            searchPlist(executable: ".."),
            searchPlist(startURL: "http://music.youtube.com/"),
            searchPlist(startURL: "https://evil.example/"),
            searchPlist(startURL: "https://music.youtube.com:8443/"),
            searchPlist(startURL: "https://user@music.youtube.com/"),
            searchPlist(startURL: "https://music.youtube.com/#frag"),
            searchPlist(startURL: "https://music.youtube.com/watch?v=YTmusic_Id1"),
            searchPlist(startURL: "https://music.youtube.com/?source=other"),
            searchPlist(scope: "https://evil.example/"),
            searchPlist(scope: "/watch"),
        ]
        for bad in invalidManifests {
            #expect(YouTubeMusicWebApp.verifiedManifest(in: bad) == nil, "should reject \(bad)")
        }

        // Missing executable file on disk.
        let missingExec = scratch.url.appendingPathComponent("MissingExec.app", isDirectory: true)
        try writeBundle(at: missingExec, info: searchPlist(), createMacOSDir: true)
        #expect(YouTubeMusicWebApp.installation(at: missingExec, registered: { _, _ in true }) == nil)

        // Executable path is a directory, not a regular file.
        let dirExec = scratch.url.appendingPathComponent("DirExec.app", isDirectory: true)
        try writeBundle(at: dirExec, info: searchPlist(), createMacOSDir: true)
        try fm.createDirectory(at: dirExec.appendingPathComponent("Contents/MacOS/SearchWebApp"), withIntermediateDirectories: true)
        #expect(YouTubeMusicWebApp.installation(at: dirExec, registered: { _, _ in true }) == nil)

        // Executable symlinks outside the bundle.
        let externalBinary = outside.appendingPathComponent("real-bin")
        try Data("#!/bin/sh\n".utf8).write(to: externalBinary)
        let symlinkExec = scratch.url.appendingPathComponent("SymlinkExec.app", isDirectory: true)
        try writeBundle(at: symlinkExec, info: searchPlist(), createMacOSDir: true)
        try fm.createSymbolicLink(at: symlinkExec.appendingPathComponent("Contents/MacOS/SearchWebApp"), withDestinationURL: externalBinary)
        #expect(YouTubeMusicWebApp.installation(at: symlinkExec, registered: { _, _ in true }) == nil)

        // Info.plist symlinks outside the bundle.
        let externalPlist = outside.appendingPathComponent("Info.plist")
        try PropertyListSerialization.data(fromPropertyList: searchPlist(), format: .xml, options: 0).write(to: externalPlist)
        let symlinkPlist = scratch.url.appendingPathComponent("SymlinkPlist.app", isDirectory: true)
        try fm.createDirectory(at: symlinkPlist.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: symlinkPlist.appendingPathComponent("Contents/MacOS/SearchWebApp"))
        try fm.createSymbolicLink(at: symlinkPlist.appendingPathComponent("Contents/Info.plist"), withDestinationURL: externalPlist)
        #expect(YouTubeMusicWebApp.installation(at: symlinkPlist, registered: { _, _ in true }) == nil)

        // Contents directory symlinks outside the bundle.
        let externalContents = outside.appendingPathComponent("Contents", isDirectory: true)
        try fm.createDirectory(at: externalContents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: searchPlist(), format: .xml, options: 0)
            .write(to: externalContents.appendingPathComponent("Info.plist"))
        try Data("#!/bin/sh\n".utf8).write(to: externalContents.appendingPathComponent("MacOS/SearchWebApp"))
        let symlinkContents = scratch.url.appendingPathComponent("SymlinkContents.app", isDirectory: true)
        try fm.createDirectory(at: symlinkContents, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: symlinkContents.appendingPathComponent("Contents"), withDestinationURL: externalContents)
        #expect(YouTubeMusicWebApp.installation(at: symlinkContents, registered: { _, _ in true }) == nil)

        // Bundle itself is a symlink inside Applications root.
        let symlinkBundle = scratch.url.appendingPathComponent("SymlinkBundle.app", isDirectory: true)
        try fm.createSymbolicLink(at: symlinkBundle, withDestinationURL: searchBundle)
        #expect(YouTubeMusicWebApp.installation(at: symlinkBundle, registered: { _, _ in true }) == nil)
    }

    @Test("Delivery prefers active -> running Search -> running Safari -> installed Search -> installed Safari")
    func deliveryPreferenceOrder() {
        let safari = YouTubeMusicWebApp.Installation(url: URL(fileURLWithPath: "/Applications/YTM Safari.app"), identifier: appID, kind: .safariWebApp)
        let search = YouTubeMusicWebApp.Installation(url: URL(fileURLWithPath: "/Applications/YTM Search.app"), identifier: searchAppID, kind: .searchWebApp)
        let apps = [safari, search]

        // Active running Safari wins when user actively focused it.
        #expect(YouTubeMusicWebApp.preferredInstallation(from: apps, isActive: { $0 == safari }, isRunning: { _ in true }) == safari)
        // Running Search wins over running Safari when neither is active.
        #expect(YouTubeMusicWebApp.preferredInstallation(from: apps, isActive: { _ in false }, isRunning: { _ in true }) == search)
        // Running Safari wins over non-running Search.
        #expect(YouTubeMusicWebApp.preferredInstallation(from: apps, isActive: { _ in false }, isRunning: { $0 == safari }) == safari)
        // Installed Search wins over installed Safari when neither is running.
        #expect(YouTubeMusicWebApp.preferredInstallation(from: apps, isActive: { _ in false }, isRunning: { _ in false }) == search)
        // Safari alone still selected when Search is not installed.
        #expect(YouTubeMusicWebApp.preferredInstallation(from: [safari], isActive: { _ in false }, isRunning: { _ in false }) == safari)
    }

    @Test("Search Web App owns both extension tabs and MediaRemote fallback while Safari stays MediaRemote-only")
    func searchWebAppOwnershipAndResolver() throws {
        let searchOnly = YouTubeMusicPlayback(bundleIdentifiers: [searchAppID])
        #expect(searchOnly.installed && searchOnly.hasBridgeCapableApp)
        #expect(searchOnly.bridgeBundleIdentifiers == [searchAppID])
        #expect(searchOnly.isBridgeCapable(searchAppID) && !searchOnly.isBridgeCapable(appID))

        let both = YouTubeMusicPlayback(bundleIdentifiers: [appID, searchAppID])
        #expect(both.bundleIdentifiers == [appID, searchAppID])
        #expect(both.bridgeBundleIdentifiers == [searchAppID])
        #expect(both.owns(PlayerID(source: .youtubeMusic, bundleIdentifier: searchAppID, instance: "prof/1")))
        #expect(both.owns(PlayerID(source: .youtubeMusic, bundleIdentifier: searchAppID, instance: nil)))
        #expect(both.owns(PlayerID(source: .youtubeMusic, bundleIdentifier: appID, instance: nil)))
        #expect(!both.owns(PlayerID(source: .youtubeMusic, bundleIdentifier: appID, instance: "prof/1")))
        #expect(!both.owns(PlayerID(source: .youtubeMusic, bundleIdentifier: KnownApps.search, instance: "search/1")))
        #expect(!both.owns(PlayerID(source: .soundCloud, bundleIdentifier: searchAppID, instance: "prof/1")))

        let resolver = SourceResolver(youtubeMusic: searchOnly)
        #expect(resolver.kind(of: searchAppID) == .musicApp(.youtubeMusic))
        #expect(!resolver.isBrowser(searchAppID))
        #expect(resolver.kind(of: otherSearchAppID) == .browser)
        #expect(resolver.isBrowser(otherSearchAppID))
        #expect(resolver.kind(of: KnownApps.search) == .browser)
        #expect(resolver.kind(of: KnownApps.safari) == .browser)

        // MediaRemote fallback from WebKit GPU before the extension connects.
        let payload = AdapterPayload(
            bundleIdentifier: "com.apple.WebKit.GPU", parentBundleIdentifier: searchAppID,
            title: title, artist: artist, album: "Still Water", duration: 180, playing: true
        )
        let fallback = try #require(payload.snapshot(resolver: resolver, artworkAspectRatio: 1, now: now))
        #expect(fallback.bundleIdentifier == searchAppID && fallback.track.source == .youtubeMusic)
        #expect(fallback.instanceIdentifier == nil && searchOnly.owns(PlayerID(snapshot: fallback)))
    }

    @Test("Search Web App scopes bridge requests exclusively to its own bundle without bleeding into regular browsers")
    func searchWebAppBridgeScoping() {
        let searchOnly = YouTubeMusicPlayback(bundleIdentifiers: [searchAppID])
        let both = YouTubeMusicPlayback(bundleIdentifiers: [appID, searchAppID])
        let webAppTab = PlayerID(source: .youtubeMusic, bundleIdentifier: searchAppID, instance: "webapp/1")
        let webAppMR = PlayerID(source: .youtubeMusic, bundleIdentifier: searchAppID, instance: nil)
        let safariDock = PlayerID(source: .youtubeMusic, bundleIdentifier: appID, instance: nil)
        let regularSearchTab = PlayerID(source: .youtubeMusic, bundleIdentifier: KnownApps.search, instance: "search/1")

        // Pinned to YT Music: ALL intents route strictly to Search Web App.
        for intent in [BrowserPlaybackPolicy.Intent.controls, .pick, .captions] {
            #expect(searchOnly.allowedBridgeBundles(for: .youtubeMusic, intent: intent, active: nil, pinned: true) == .only([searchAppID]))
            #expect(searchOnly.allowedBridgeBundles(for: .youtubeMusic, intent: intent, active: webAppTab, pinned: true) == .only([searchAppID]))
            #expect(searchOnly.allowedBridgeBundles(for: .youtubeMusic, intent: intent, active: regularSearchTab, pinned: true) == .only([searchAppID]))
        }
        #expect(searchOnly.allowedBridgeBundles(for: .youtube, intent: .captions, active: webAppTab, pinned: true) == .only([searchAppID]))
        #expect(searchOnly.allowedBridgeBundles(for: .soundCloud, intent: .controls, active: webAppTab, pinned: true) == .anyBrowser)
        #expect(searchOnly.allowedBridgeBundles(for: .spotify, intent: .controls, active: webAppTab, pinned: true) == .denied)

        // Automatic mode: Search Web App active (extension or MediaRemote) -> scoped to that Search Web App.
        #expect(searchOnly.allowedBridgeBundles(for: .youtubeMusic, intent: .controls, active: webAppTab, pinned: false) == .only([searchAppID]))
        #expect(searchOnly.allowedBridgeBundles(for: .youtubeMusic, intent: .controls, active: webAppMR, pinned: false) == .only([searchAppID]))
        #expect(searchOnly.allowedBridgeBundles(for: .youtube, intent: .captions, active: webAppTab, pinned: false) == .only([searchAppID]))

        // Automatic mode: regular Search tab active -> controls scoped to regular Search, picks still target Search Web App.
        #expect(searchOnly.allowedBridgeBundles(for: .youtubeMusic, intent: .controls, active: regularSearchTab, pinned: false) == .only([KnownApps.search]))
        #expect(searchOnly.allowedBridgeBundles(for: .youtubeMusic, intent: .pick, active: regularSearchTab, pinned: false) == .only([searchAppID]))

        // Automatic mode with both installed and Safari Web App active -> controls/captions denied for Safari.
        #expect(both.allowedBridgeBundles(for: .youtubeMusic, intent: .controls, active: safariDock, pinned: false) == .denied)
        #expect(both.allowedBridgeBundles(for: .youtube, intent: .captions, active: safariDock, pinned: false) == .denied)
        #expect(both.allowedBridgeBundles(for: .youtubeMusic, intent: .pick, active: safariDock, pinned: false) == .only([searchAppID]))
    }

    @Test("A loading Search track stays selected across stale playing flags and recovers if the bridge freezes")
    func searchTransition() {
        var hub = HubCore(configuration: .init(youtubeMusic: .init(bundleIdentifiers: [searchAppID])),
                          priorities: ["mediaremote": 10, "browser": 20])
        hub.setShadowing(true, for: "browser")
        let first = snapshot(owner: searchAppID, tab: "webapp/1")
        hub.ingest([first], from: "browser", now: now)
        var next = first
        next.track.id = "https://music.youtube.com/watch?v=YTmusic_Id2"
        next.track.title = "Next recording"
        next.setPlaying(false, at: now + 1)
        next.isPositionKnown = false
        hub.ingest([next], from: "browser", now: now + 1)
        var system = snapshot(owner: searchAppID)
        system.timestamp = now + 1.1
        hub.ingest([system], from: "mediaremote", now: now + 1.1)
        #expect(hub.state.players.map(\.snapshot.track.title) == [next.track.title])
        #expect(hub.state.activeSnapshot?.isPlaying == false)
        system.track = next.track
        system.timestamp = now + 1.2
        hub.ingest([system], from: "mediaremote", now: now + 1.2)
        #expect(hub.state.activeID == PlayerID(snapshot: next))
        #expect(hub.nextDeadline == now + 1.2 + HubCore.shadowGrace)
        var frozen = hub
        frozen.tick(now: now + 1.3 + HubCore.shadowGrace)
        #expect(frozen.state.activeID == PlayerID(snapshot: system))
        #expect(frozen.nextDeadline == nil)
        next.isPositionKnown = true
        next.setPlaying(true, at: now + 1.3)
        hub.ingest([next], from: "browser", now: now + 1.3)
        #expect(hub.state.players.map(\.id) == [PlayerID(snapshot: next)])
        #expect(hub.nextDeadline == nil)
    }

    @Test("Search Web App extension cleanly shadows its own MediaRemote snapshot without shadowing regular browsers")
    func searchWebAppHubShadowingAndQueue() throws {
        let searchOnly = YouTubeMusicPlayback(bundleIdentifiers: [searchAppID])
        var hub = HubCore(
            configuration: .init(selection: .pinned(.youtubeMusic), youtubeMusic: searchOnly),
            priorities: ["mediaremote": HubInput.systemPriority, "browser": HubInput.dedicatedPriority]
        )
        hub.setShadowing(true, for: "browser")

        // Before extension connects: MediaRemote fallback is accepted and active while pinned.
        let mrFallback = snapshot(owner: searchAppID, tab: nil)
        let regularSearchTab = snapshot(owner: KnownApps.search, tab: "search/1")
        hub.ingest([mrFallback], from: "mediaremote", now: now)
        hub.ingest([regularSearchTab], from: "browser", now: now)
        #expect(hub.state.players.count == 1)
        #expect(hub.state.activeID == PlayerID(source: .youtubeMusic, bundleIdentifier: searchAppID, instance: nil))

        // Extension connects for Search Web App: shadows its own MediaRemote snapshot with zero duplicates/conflicts.
        let webAppTab = snapshot(owner: searchAppID, tab: "webapp/1")
        hub.ingest([regularSearchTab, webAppTab], from: "browser", now: now.addingTimeInterval(0.5))
        #expect(hub.state.players.map(\.id) == [PlayerID(source: .youtubeMusic, bundleIdentifier: searchAppID, instance: "webapp/1")])
        #expect(hub.state.activeID?.instance == "webapp/1")
        #expect(hub.state.conflict == nil && hub.nextDeadline == nil)
        #expect(hub.provider(for: .play, on: PlayerID(snapshot: webAppTab)) == "browser")
        #expect(hub.provider(for: .play, on: PlayerID(snapshot: regularSearchTab)) == nil)

        // In Automatic mode, Search Web App never shadows Safari, Chrome, or regular Search.
        hub.setConfiguration(.init(selection: .automatic, youtubeMusic: searchOnly), now: now.addingTimeInterval(1))
        let safariMR = snapshot(owner: KnownApps.safari, tab: nil)
        let chromeTab = snapshot(owner: "com.google.Chrome", tab: "chrome/1")
        hub.ingest([mrFallback, safariMR], from: "mediaremote", now: now.addingTimeInterval(1))
        hub.ingest([regularSearchTab, webAppTab, chromeTab], from: "browser", now: now.addingTimeInterval(1))
        #expect(Set(hub.state.players.map(\.id)) == [
            PlayerID(snapshot: webAppTab),
            PlayerID(snapshot: regularSearchTab),
            PlayerID(snapshot: chromeTab),
            PlayerID(snapshot: safariMR),
        ])

        // Queue ownership: Search Web App extension tab and MediaRemote confirm/advance; regular Search cannot.
        var queue = PlayQueue()
        queue.start([song(), song("YTmusic_Id2")], at: 0, context: .continuePlaying)
        let first = try #require(queue.current)
        var attempt = PlaybackAttempt(entryID: first.id, song: first.song, source: .youtubeMusic,
                                      requestedAt: now, youtubeMusic: searchOnly)
        #expect(QueueConductorPolicy.decide(attempt: attempt, queue: queue, snapshot: regularSearchTab, lastOwn: nil, now: now) == .none)
        #expect(QueueConductorPolicy.decide(attempt: attempt, queue: queue, snapshot: webAppTab, lastOwn: nil, now: now) == .confirmed)
        #expect(QueueConductorPolicy.decide(attempt: attempt, queue: queue, snapshot: mrFallback, lastOwn: nil, now: now) == .confirmed)
        attempt.confirmedAt = now
        #expect(QueueConductorPolicy.decide(attempt: attempt, queue: queue, snapshot: regularSearchTab, lastOwn: webAppTab, now: now) == .takenOver)
        var ending = webAppTab
        ending.elapsedTime = 179.9
        #expect(QueueConductorPolicy.decide(attempt: attempt, queue: queue, snapshot: ending, lastOwn: ending, now: now) == .advance)
    }
}
