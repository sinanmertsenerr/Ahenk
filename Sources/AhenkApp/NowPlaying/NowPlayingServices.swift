import AhenkKit
import AppKit
import Observation
import os

/// The store country for catalog lookups, readable off the main thread.
final class StorefrontBox: Sendable {
    private let lock: OSAllocatedUnfairLock<String>

    init(_ code: String?) {
        lock = OSAllocatedUnfairLock(initialState: Self.resolve(code))
    }

    var code: String { lock.withLock { $0 } }

    func update(_ code: String?) {
        lock.withLock { $0 = Self.resolve(code) }
    }

    /// The setting, or the Mac's region.
    private static func resolve(_ code: String?) -> String {
        code ?? Locale.current.region?.identifier ?? "US"
    }
}

/// The browsers known right now, shared with the MediaRemote provider.
final class ResolverBox: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: SourceResolver.standard)

    var resolver: SourceResolver { lock.withLock { $0 } }

    func update(_ resolver: SourceResolver) {
        lock.withLock { $0 = resolver }
    }
}

/// Builds and runs the now-playing pipeline: the providers, the hub that
/// merges them, the artwork pipeline and Continue Playing, and publishes
/// what Settings and the menus show (the hub's state, the access status of
/// Apple Music and Spotify, the system reader's health).
///
/// `--demo` and `--smoke` run the demo provider alone: no adapter, no
/// AppleScript, no network.
@MainActor
@Observable
final class NowPlayingServices {
    private(set) var state = HubState()
    private(set) var statuses: [MusicSource: ScriptedSourceStatus] = [:]
    private(set) var adapterHealth: AdapterHealth = .stopped
    /// The browser extension's local server (Settings › Sources).
    private(set) var bridgeStatus: BrowserBridgeServer.Status = .stopped
    /// The browsers connected through the extension, with their tabs.
    private(set) var browsers: [BridgeBrowserSummary] = []

    @ObservationIgnored let hub: NowPlayingHub
    @ObservationIgnored let artwork: any ArtworkProvider
    /// Lyrics: the user's pick, the cache, then the providers (LRCLIB,
    /// Musixmatch, NetEase), or the demo's invented lines.
    @ObservationIgnored let lyricsFinder: LyricsFinder
    /// The chain without the providers turned off in Settings › Lyrics.
    @ObservationIgnored let makeLyricsChain: @Sendable (Set<String>) -> LyricsChain
    @ObservationIgnored let features: (any AudioFeatureSource)?
    @ObservationIgnored let recentlyPlayed: RecentlyPlayedStore
    @ObservationIgnored let apps = AppDirectory()
    @ObservationIgnored let isDemo: Bool
    /// Albums, songs and search for the desktop player (Apple's public
    /// catalog, or the demo library).
    @ObservationIgnored let catalog: any MusicCatalog
    /// The sources that are searched for their own songs (none in the
    /// demo, which never asks the network). The others list the catalog's.
    @ObservationIgnored private let songSearches: [MusicSource: any SourceSongSearching]

    /// The own search of `source`, when Ahenk can ask it.
    func songSearch(for source: MusicSource) -> (any SourceSongSearching)? {
        songSearches[source]
    }
    /// Spotify track IDs for catalog songs (live only).
    @ObservationIgnored let spotifyFinder: (any SpotifyTrackFinding)?
    /// The Spotify sign-in that starts songs in the background (live only).
    @ObservationIgnored let spotifyRemote: SpotifyRemoteSession?
    /// Runs the desktop player's AppleScript (live only).
    @ObservationIgnored let scripts: (any ScriptRunning)?
    @ObservationIgnored let presence: (any AppPresenceMonitoring)?
    /// Cover downloads for catalog items (never used in the demo).
    @ObservationIgnored let fetcher: any HTTPFetching
    /// Playing picks on music sites through the browser extension.
    @ObservationIgnored let browserPlayback: (any BrowserPlaybackRouting)?
    /// The browser extension's local WebSocket server (live only).
    @ObservationIgnored let bridgeServer: BrowserBridgeServer?
    /// Synced lyrics the music sites loaded themselves (live only).
    @ObservationIgnored let siteLyrics: BrowserLyricsProvider?
    @ObservationIgnored private(set) var installedBrowsers: Set<String> = KnownApps.browsers

    @ObservationIgnored private let mediaRemote: MediaRemoteProvider?
    @ObservationIgnored private let appleMusic: AppleMusicProvider?
    @ObservationIgnored private let spotify: SpotifyProvider?
    @ObservationIgnored private let resolver: ResolverBox
    @ObservationIgnored let storefront: StorefrontBox
    @ObservationIgnored private let diskCache: ArtworkDiskCache?
    @ObservationIgnored private let catalogCache: CatalogCache?
    @ObservationIgnored private var bridge: MusicNotificationBridge?
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var observers: [AnyObject] = []
    @ObservationIgnored private var activation: NSObjectProtocol?
    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var discovery: Task<Void, Never>?
    @ObservationIgnored private var pendingOwners: [String: Int] = [:]
    @ObservationIgnored private var clipConnection: Int?
    @ObservationIgnored private var clipInstance: String?
    @ObservationIgnored private var webAppConnections: Set<Int> = []
    /// Retry a pending pairing when its tab becomes capable or a verified
    /// Search Web App connects again. Install with a weak capture.
    @ObservationIgnored var onClipBridgeAvailable: (@MainActor () -> Void)?
    @ObservationIgnored private let log = AhenkLogger(category: "now-playing")

    /// System Settings › Privacy & Security › Automation.
    static let automationSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!

    private init(
        hub: NowPlayingHub, artwork: any ArtworkProvider, lyricsFinder: LyricsFinder,
        makeLyricsChain: @escaping @Sendable (Set<String>) -> LyricsChain, features: (any AudioFeatureSource)?,
        recentlyPlayed: RecentlyPlayedStore, isDemo: Bool, mediaRemote: MediaRemoteProvider?, appleMusic: AppleMusicProvider?,
        spotify: SpotifyProvider?, resolver: ResolverBox, storefront: StorefrontBox, diskCache: ArtworkDiskCache?,
        catalog: any MusicCatalog, catalogCache: CatalogCache?, songSearches: [MusicSource: any SourceSongSearching] = [:],
        spotifyFinder: (any SpotifyTrackFinding)?,
        scripts: (any ScriptRunning)?, presence: (any AppPresenceMonitoring)?, fetcher: any HTTPFetching,
        bridgeServer: BrowserBridgeServer? = nil, siteLyrics: BrowserLyricsProvider? = nil,
        spotifyRemote: SpotifyRemoteSession? = nil
    ) {
        self.hub = hub
        self.youtubeMusic = hub.configuration.youtubeMusic
        self.artwork = artwork
        self.lyricsFinder = lyricsFinder
        self.makeLyricsChain = makeLyricsChain
        self.features = features
        self.recentlyPlayed = recentlyPlayed
        self.isDemo = isDemo
        self.mediaRemote = mediaRemote
        self.appleMusic = appleMusic
        self.spotify = spotify
        self.resolver = resolver
        self.storefront = storefront
        self.diskCache = diskCache
        self.catalog = catalog
        self.catalogCache = catalogCache
        self.songSearches = songSearches
        self.spotifyFinder = spotifyFinder
        self.spotifyRemote = spotifyRemote
        self.scripts = scripts
        self.presence = presence
        self.fetcher = fetcher
        self.bridgeServer = bridgeServer
        self.siteLyrics = siteLyrics
        self.browserPlayback = bridgeServer.map { server in
            BridgePlaybackRouter(server: server, activePlayer: { hub.currentState.activeID }, access: { source, intent in
                guard source == .youtubeMusic || intent == .captions else { return .anyBrowser }
                let configuration = hub.configuration
                return configuration.youtubeMusic.allowedBridgeBundles(
                    for: source, intent: intent, active: hub.currentState.activeID, pinned: configuration.pinsYouTubeMusicApp
                )
            })
        }
        if let appleMusic, let spotify {
            bridge = MusicNotificationBridge(appleMusic: appleMusic, spotify: spotify)
        }
        adapterHealth = isDemo ? .stopped : (mediaRemote == nil ? .missing : .stopped)
    }

    /// Every real source. `features` is the audio engine's store.
    static func live(settings: AppSettings, features: any AudioFeatureSource, local: (any LocalPlaybackEngine)? = nil) -> NowPlayingServices {
        let resolver = ResolverBox()
        let youtubeMusic = DockYouTubeMusic.playback(refresh: true)
        resolver.update(SourceResolver(youtubeMusic: youtubeMusic))
        let mediaRemote = AdapterLocator.invocation().map { invocation in
            MediaRemoteProvider(adapter: MediaRemoteAdapter(invocation: invocation), resolver: { resolver.resolver })
        }
        let runner = AppleScriptRunner()
        let presence = RunningApps()
        let appleMusic = AppleMusicProvider(runner: runner, presence: presence)
        let spotify = SpotifyProvider(runner: runner, presence: presence)
        let bridgeServer = BrowserBridgeServer(configuration: bridgeConfiguration(settings)) { clientPort, serverPort, hello in
            BrowserProcessLookup.identify(clientPort: clientPort, serverPort: serverPort, hello: hello)
        }
        let browser = BrowserProvider(bridge: bridgeServer)
        let localFiles = LocalPlaybackProvider(engine: local)

        var inputs: [HubInput] = [
            .provider(appleMusic, priority: HubInput.dedicatedPriority),
            .provider(spotify, priority: HubInput.dedicatedPriority),
            browser.hubInput,
            .provider(localFiles, priority: HubInput.dedicatedPriority),
        ]
        if let mediaRemote { inputs.append(mediaRemote.hubInput) }

        let disk = ArtworkDiskCache()
        let fetcher = URLSessionFetcher()
        let storefront = StorefrontBox(settings.general.storefront)
        let catalog = ITunesSearch(fetcher: fetcher, storefront: { storefront.code })
        let pipeline = ArtworkPipeline(disk: disk, fetcher: fetcher, catalog: catalog)
        let catalogCache = CatalogCache(directory: CatalogCache.standardDirectory)
        // Lyrics get their own session: their providers can be slow, and a
        // lookup must never hold up covers or the catalog.
        let lyricsFetcher = URLSessionFetcher(timeout: 10)
        // The sites' own lyrics first: they belong to the exact recording.
        let siteLyrics = BrowserLyricsProvider()
        // Spotify's own lyrics for a signed-in user: first for songs from
        // Spotify (the exact recording), last for the others (a Spotify ID
        // found by title and artist may be another edit).
        let remote = SpotifyRemoteSession()
        let spotifyFinder = SpotifyFinderChain([
            SpotifyPageFinder(reader: SpotifySearchWebReader(), cache: catalogCache),
            // The mapping service knows IDs of releases Spotify no longer
            // plays: only a track Spotify can play is passed on.
            PlayableSpotifyFinder(
                ListenBrainzSpotifyFinder(fetcher: fetcher, cache: catalogCache),
                availability: SpotifyTrackAvailability(fetcher: fetcher, cache: catalogCache)
            ),
        ])
        let signedIn: @Sendable () async -> SpotifyRemote.Session? = { await remote.signedInSession() }
        let spotifyExact = SpotifyLyricsProvider(exactOnly: true, fetcher: lyricsFetcher, session: signedIn)
        let spotifyOther = SpotifyLyricsProvider(exactOnly: false, fetcher: lyricsFetcher, session: signedIn) { query in
            let song = SongQuery(title: query.title, artist: query.artist, album: query.album ?? "")
            return await spotifyFinder.spotifyTrackIDs(for: [song])[song]
        }
        let makeChain: @Sendable (Set<String>) -> LyricsChain = { disabled in
            let own: [any LyricsProvider] = disabled.contains(SpotifyLyricsProvider.providerName) ? [] : [spotifyExact]
            let last: [any LyricsProvider] = disabled.contains(SpotifyLyricsProvider.providerName) ? [] : [spotifyOther]
            return LyricsChain(providers: [siteLyrics] + own + LyricsChain.standard(http: lyricsFetcher, disabled: disabled).providers + last)
        }
        let lyricsFinder = LyricsFinder(
            chain: makeChain(settings.lyrics.disabledProviders), cache: LyricsCache(),
            songs: LyricsSongStore(fileURL: LyricsSongStore.standardURL)
        )

        return NowPlayingServices(
            hub: NowPlayingHub(inputs: inputs, configuration: configuration(settings, youtubeMusic: youtubeMusic)),
            artwork: pipeline, lyricsFinder: lyricsFinder, makeLyricsChain: makeChain, features: features,
            recentlyPlayed: RecentlyPlayedStore(fileURL: RecentlyPlayedStore.standardURL),
            isDemo: false, mediaRemote: mediaRemote, appleMusic: appleMusic, spotify: spotify,
            resolver: resolver, storefront: storefront, diskCache: disk,
            catalog: AppleMusicSearchCatalog(
                base: ITunesCatalog(fetcher: fetcher, storefront: { storefront.code }, cache: catalogCache),
                fetcher: fetcher, storefront: { storefront.code },
                tokens: MotionArtworkFinder(fetcher: fetcher, storefront: { storefront.code }, cache: catalogCache),
                cache: catalogCache
            ),
            catalogCache: catalogCache,
            // Each source is searched for its own songs where it can be
            // asked without an account.
            songSearches: youtubeSearches(fetcher: fetcher, region: { storefront.code }, cache: catalogCache).merging([
                .spotify: SpotifySongSearch(reader: SpotifySearchWebReader(), source: .spotify),
                .spotifyWeb: SpotifySongSearch(reader: SpotifySearchWebReader(), source: .spotifyWeb),
                .deezer: DeezerSongSearch(fetcher: fetcher),
            ]) { own, _ in own },
            // Spotify's own search first (it knows every song it has); the
            // mapping service when its page cannot be read.
            spotifyFinder: spotifyFinder,
            scripts: runner, presence: presence, fetcher: fetcher,
            bridgeServer: bridgeServer, siteLyrics: siteLyrics, spotifyRemote: remote
        )
    }

    /// YouTube's and YouTube Music's own searches (also the smoke test's).
    /// A typed search asks more often than the wallpaper's lookups, so
    /// YouTube's keeps its own pace.
    static func youtubeSearches(
        fetcher: any HTTPFetching, region: @escaping @Sendable () -> String, cache: CatalogCache
    ) -> [MusicSource: any SourceSongSearching] {
        [
            .youtube: YouTubeSongSearch(videos: YouTubeVideoSearch(
                fetcher: fetcher, region: region, cache: cache, throttle: RequestThrottle(limit: 24, per: 60, maximumWait: 2)
            )),
            .youtubeMusic: YouTubeMusicSongSearch(matcher: YouTubeMusicMatcher(fetcher: fetcher, region: region, cache: cache)),
        ]
    }

    /// The bridge server's settings: the port range from Settings, 127.0.0.1
    /// only, the extension's origins only.
    static func bridgeConfiguration(_ settings: AppSettings) -> BrowserBridgeServer.Configuration {
        BrowserBridgeServer.Configuration(basePort: settings.sources.browserBridgePort, appVersion: AppInfo.version)
    }

    /// The invented demo songs (`--demo`, `--smoke`). `second` adds another
    /// demo player so the "several sources play" question can be seen.
    /// `features` is the audio engine's store, fed by the demo beat.
    static func demo(
        _ demo: DemoProvider, second: DemoProvider?, settings: AppSettings, features: any AudioFeatureSource, local: (any LocalPlaybackEngine)? = nil
    ) -> NowPlayingServices {
        var inputs: [HubInput] = [.provider(demo, priority: HubInput.dedicatedPriority)]
        if let local { inputs.append(.provider(LocalPlaybackProvider(engine: local), priority: HubInput.dedicatedPriority)) }
        if let second { inputs.append(.provider(second, id: "demo-b", priority: HubInput.dedicatedPriority)) }
        let makeChain: @Sendable (Set<String>) -> LyricsChain = { _ in LyricsChain(providers: [demo]) }
        let services = NowPlayingServices(
            hub: NowPlayingHub(inputs: inputs, configuration: configuration(settings, isDemo: true)),
            artwork: RoutingArtworkProvider(routes: [.demo: demo], fallback: ArtworkPipeline(disk: nil, fetcher: OfflineFetcher(), catalog: nil)),
            lyricsFinder: LyricsFinder(chain: makeChain([]), cache: nil, songs: LyricsSongStore(fileURL: nil)),
            makeLyricsChain: makeChain, features: features,
            recentlyPlayed: demoRecentlyPlayed(demo.library),
            isDemo: true, mediaRemote: nil, appleMusic: nil, spotify: nil,
            resolver: ResolverBox(), storefront: StorefrontBox(nil), diskCache: nil,
            catalog: DemoMusicCatalog(library: demo.library, latency: 0.25), catalogCache: nil,
            spotifyFinder: nil, scripts: nil, presence: nil, fetcher: OfflineFetcher()
        )
        // Settings › Sources shows the extension as it looks with a browser
        // connected (an invented one; no server runs in the demo).
        services.bridgeStatus = .listening(port: UInt16(clamping: settings.sources.browserBridgePort))
        services.browsers = [demoBrowser()]
        return services
    }

    /// A browser with one music tab, for the demo.
    private static func demoBrowser() -> BridgeBrowserSummary {
        let song = DemoCatalog.songs[1].track
        let tab = BrowserTabReport(
            tabID: "demo/1", browserBundleIdentifier: nil, site: .youtubeMusic, title: song.title, artist: song.artist,
            album: song.album, duration: song.duration, isPlaying: false, sampledAt: Date()
        )
        return BridgeBrowserSummary(id: 1, browserName: "Chrome", bundleIdentifier: nil, extensionVersion: "1.0.0", connectedAt: Date(), tabs: [tab])
    }

    /// Continue Playing in the demo starts with a few songs "played" over
    /// the last hours (in memory only).
    private static func demoRecentlyPlayed(_ library: DemoLibrary) -> RecentlyPlayedStore {
        let store = RecentlyPlayedStore(fileURL: nil)
        let earlier = [
            "demo:sodium-lights", "demo:mavi-saat-sarki", "demo:satellite-hearts-song", "demo:kettle-song",
            "demo:afterglow-exit-song", "demo:glasswork-song", "demo:field-notes-song", "demo:rihtimda-dans",
            "demo:orbitals", "demo:moonwake", "demo:bloom-frequency", "demo:cedar-smoke",
        ]
        let now = Date()
        for (index, id) in earlier.enumerated().reversed() {
            guard let song = library.demoSong(id: id) else { continue }
            store.record(song.track, bundleIdentifier: nil, at: now.addingTimeInterval(-Double(index + 1) * 1_500))
        }
        return store
    }

    /// A demo run has only the demo's own players, so the source chosen in
    /// the player's picker for real use (which pins the hub) is left out:
    /// it would leave the demo with nothing to follow.
    static func configuration(
        _ settings: AppSettings, isDemo: Bool = false, youtubeMusic: YouTubeMusicPlayback = .init()
    ) -> HubConfiguration {
        var player = settings.player
        if isDemo { player.listeningSource = nil }
        return HubConfiguration(sources: settings.sources, player: player, youtubeMusic: youtubeMusic)
    }

    private(set) var youtubeMusic: YouTubeMusicPlayback

    /// No polling. Re-check the cached, manifest-verified installation when
    /// Ahenk becomes active or the user asks to play in YouTube Music.
    func refreshYouTubeMusic(force: Bool = false) {
        guard !isDemo else { return }
        let target = DockYouTubeMusic.playback(refresh: force)
        guard target != youtubeMusic else { return }
        var next = hub.configuration
        next.youtubeMusic = target
        youtubeMusic = target
        resolver.update(SourceResolver(additionalBrowsers: installedBrowsers, youtubeMusic: target))
        hub.setConfiguration(next)
        mediaRemote?.refreshMapping()
        updateClipAvailability()
    }

    /// Coalesce reports from Workspace, the adapter and the socket. A
    /// newly created app can precede LaunchServices registration. Retry
    /// only unresolved owners, twice, without polling unrelated apps.
    private func rediscover(_ bundle: String?, running: Bool? = nil) {
        guard isStarted, let bundle, YouTubeMusicPlayback.isValidBundleIdentifier(bundle),
              running != nil || !youtubeMusic.owns(bundle) else { return }
        if running == false {
            pendingOwners[bundle] = 0
        } else if pendingOwners[bundle] == nil || pendingOwners[bundle] == 0 {
            pendingOwners[bundle] = 2
        }
        guard discovery == nil else { return }
        discovery = Task { [weak self] in
            var delay = Duration.milliseconds(100)
            while !Task.isCancelled {
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, self.isStarted, !Task.isCancelled else { return }
                self.refreshYouTubeMusic(force: true)
                self.pendingOwners = self.pendingOwners.filter { id, remaining in
                    remaining > 0 && !self.youtubeMusic.owns(id)
                }.mapValues { $0 - 1 }
                if self.pendingOwners.isEmpty {
                    self.discovery = nil
                    return
                }
                delay = .milliseconds(650)
            }
        }
    }

    private func updateClipAvailability() {
        guard isStarted, let router = browserPlayback as? BridgePlaybackRouter else { return }
        let tab = router.clipTab
        let connections = Set(browsers.filter { youtubeMusic.isBridgeCapable($0.bundleIdentifier) }.map(\.id))
        let available = tab != nil && (clipInstance != tab?.tabID || clipConnection != tab?.connectionID)
        let connected = !connections.isSubset(of: webAppConnections)
        clipInstance = tab?.tabID
        clipConnection = tab?.connectionID
        webAppConnections = connections
        if available || connected { onClipBridgeAvailable?() }
    }

    // MARK: Lifecycle

    func start(settings: AppSettings) {
        guard !isStarted else { return }
        isStarted = true
        let isDemo = self.isDemo
        observers.append(ChangeObserver({ Self.configuration(settings, isDemo: isDemo) }) { [weak self] configuration in
            guard let self else { return }
            var next = configuration
            next.youtubeMusic = self.youtubeMusic
            self.hub.setConfiguration(next)
        })
        let storefront = self.storefront
        storefront.update(settings.general.storefront)
        observers.append(ChangeObserver({ settings.general.storefront }) { code in
            storefront.update(code)
        })
        let hub = self.hub
        let store = recentlyPlayed
        tasks.append(Task { [weak self] in
            for await state in hub.states() {
                let changed = self?.state.activeID != state.activeID
                self?.state = state
                if changed { self?.updateClipAvailability() }
            }
        })
        tasks.append(Task.detached(priority: .utility) {
            for await snapshot in hub.snapshots() {
                if let snapshot { store.notePlaying(snapshot) }
            }
        })
        if let appleMusic {
            tasks.append(Task { [weak self] in
                for await status in appleMusic.statusUpdates() { self?.statuses[.appleMusic] = status }
            })
        }
        if let spotify {
            tasks.append(Task { [weak self] in
                for await status in spotify.statusUpdates() { self?.statuses[.spotify] = status }
            })
        }
        if let presence {
            let changes = presence.changes()
            tasks.append(Task { [weak self] in
                for await change in changes {
                    self?.rediscover(change.bundleIdentifier, running: change.isRunning)
                }
            })
        }
        if let mediaRemote {
            let owners = mediaRemote.ownerUpdates()
            tasks.append(Task { [weak self] in
                for await owner in owners { self?.rediscover(owner) }
            })
            tasks.append(Task { [weak self] in
                for await health in mediaRemote.healthUpdates() { self?.adapterHealth = health }
            })
        }
        if let bridgeServer {
            startBridge(bridgeServer, settings: settings)
        }

        hub.start()
        spotifyRemote?.warmUp()
        mediaRemote?.start()
        appleMusic?.start()
        spotify?.start()
        bridge?.start()

        if !isDemo {
            Task { [weak self] in
                let found = await Task.detached(priority: .utility) {
                    BrowserRegistry.installedBrowsers()
                }.value
                guard let self else { return }
                self.installedBrowsers = KnownApps.browsers.union(found)
                self.resolver.update(SourceResolver(additionalBrowsers: found, youtubeMusic: self.youtubeMusic))
                self.mediaRemote?.refreshMapping()
            }
            diskCache?.prune()
            catalogCache?.prune()
            // Permissions may have changed in System Settings meanwhile.
            activation = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshYouTubeMusic(force: true)
                    self?.refreshPermissions()
                }
            }
        }
        log.info(isDemo ? "Now playing: demo" : "Now playing: \(mediaRemote == nil ? "no system reader" : "system reader"), Apple Music, Spotify")
    }

    /// Stops every provider and terminates the adapter process (on quit).
    func stop() {
        guard isStarted else { return }
        isStarted = false
        discovery?.cancel()
        discovery = nil
        pendingOwners = [:]
        webAppConnections = []
        browsers = []
        clipConnection = nil
        clipInstance = nil
        tasks.forEach { $0.cancel() }
        tasks = []
        observers = []
        if let activation { NotificationCenter.default.removeObserver(activation) }
        bridgeServer?.stop()
        siteLyrics?.removeAll()
        bridge?.stop()
        appleMusic?.stop()
        spotify?.stop()
        mediaRemote?.stop()
        hub.stop()
        recentlyPlayed.flush()
    }

    /// Runs the extension's server while Settings allow it, follows the
    /// port setting, and publishes its state for Settings › Sources.
    private func startBridge(_ server: BrowserBridgeServer, settings: AppSettings) {
        let siteLyrics = self.siteLyrics
        tasks.append(Task { [weak self] in
            for await status in server.statusUpdates() { self?.bridgeStatus = status }
        })
        tasks.append(Task { [weak self] in
            for await browsers in server.summaries() {
                guard let self, !Task.isCancelled else { return }
                for browser in browsers where browser.bundleIdentifier != nil {
                    if !self.browsers.contains(where: { $0.id == browser.id && $0.bundleIdentifier == browser.bundleIdentifier }) {
                        self.rediscover(browser.bundleIdentifier)
                    }
                }
                self.browsers = browsers
                self.updateClipAvailability()
            }
        })
        tasks.append(Task.detached(priority: .utility) {
            for await (tabKey, lyrics) in server.lyricsUpdates() { siteLyrics?.store(lyrics, tabKey: tabKey) }
        })
        observers.append(ChangeObserver({ Self.bridgeConfiguration(settings) }) { configuration in
            server.update(configuration)
        })
        observers.append(ChangeObserver({ settings.sources.browserBridgeEnabled }) { [weak self] enabled in
            if enabled {
                server.start()
            } else {
                server.stop()
                self?.siteLyrics?.removeAll()
            }
        })
        if settings.sources.browserBridgeEnabled { server.start() }
    }

    // MARK: Actions

    /// Asks macOS for Automation access to the source's app (the user
    /// pressed the button; this may show macOS's prompt).
    func requestAccess(to source: MusicSource) {
        guard let provider = scriptedProvider(for: source) else { return }
        log.notice("Asking for Automation access to \(source.rawValue)")
        Task.detached(priority: .userInitiated) {
            _ = await provider.refreshPermission(askIfNeeded: true)
        }
    }

    /// Checks the Automation permission again, without a prompt.
    func refreshPermissions() {
        var providers: [any PermissionRefreshing] = []
        if let appleMusic { providers.append(appleMusic) }
        if let spotify { providers.append(spotify) }
        Task.detached(priority: .utility) {
            for provider in providers { _ = await provider.refreshPermission(askIfNeeded: false) }
        }
    }

    func openAutomationSettings() {
        NSWorkspace.shared.open(Self.automationSettingsURL)
    }

    /// The user's answer to "which one should Ahenk follow?".
    func choose(_ player: PlayerID) {
        let hub = self.hub
        Task.detached(priority: .userInitiated) { await hub.choose(player) }
    }

    func perform(_ command: PlaybackCommand) {
        let hub = self.hub
        Task.detached(priority: .userInitiated) { await hub.perform(command) }
    }

    /// Runs `command` and says whether the player took it.
    func performed(_ command: PlaybackCommand) async -> Bool {
        let hub = self.hub
        return await Task.detached(priority: .userInitiated) { await hub.perform(command) }.value
    }

    /// Pauses every playing player of another source (the desktop player's
    /// source picker, with "pause the previous source" on).
    func pausePlayers(otherThan source: MusicSource) {
        let hub = self.hub
        let others = state.players.filter { $0.isPlaying && $0.id.source != source }.map(\.id)
        guard !others.isEmpty else { return }
        Task.detached(priority: .userInitiated) {
            for player in others { await hub.perform(.pause, on: player) }
        }
    }

    private func scriptedProvider(for source: MusicSource) -> (any PermissionRefreshing)? {
        switch source {
        case .appleMusic: appleMusic
        case .spotify: spotify
        default: nil
        }
    }

    // MARK: Names

    /// "Spotify", "YouTube Music · Search", "VLC".
    func displayName(for player: PlayerID) -> String {
        let appName = player.bundleIdentifier.map { apps.name(for: $0) }
        switch player.source {
        case .otherApp:
            return appName ?? "Other Apps".l10n
        case .local, .appleMusic, .spotify:
            return player.source.title
        case .demo:
            return player.bundleIdentifier == nil ? "Demo".l10n : L10n.format("Demo %@", "2")
        case .spotifyWeb, .youtubeMusic, .soundCloud, .amazonMusic, .deezer, .tidal, .youtube:
            if let id = player.bundleIdentifier, let appName, resolver.resolver.isBrowser(id) {
                return "\(player.source.title) \u{00B7} \(appName)"
            }
            return player.source.title
        }
    }
}

/// Lets the services refresh both scripted providers alike.
protocol PermissionRefreshing: Sendable {
    func refreshPermission(askIfNeeded: Bool) async -> AutomationPermission
}

extension ScriptedPlayerProvider: PermissionRefreshing {}

/// Answers every request with "offline" (the demo and the smoke run never
/// touch the network).
struct OfflineFetcher: HTTPFetching {
    func get(_ url: URL) async throws -> (data: Data, status: Int) {
        throw URLError(.notConnectedToInternet)
    }
}
