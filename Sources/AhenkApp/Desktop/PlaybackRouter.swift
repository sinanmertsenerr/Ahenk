import AhenkKit
import AppKit

/// Plays a pick from the catalog in the chosen source, and reads what each
/// source shares (playlists, volume).
///
/// - Demo: the demo provider plays the invented song.
/// - Apple Music: a library song plays through AppleScript (by its ID when
///   it came from Music, else by title and artist). Music's scripting has no
///   access to the Apple Music catalog, so a song that is not in the library
///   is opened on its catalog page in Music, where one click plays it.
/// - Spotify: `play track "spotify:track:…"`, with the track ID from the
///   song's own ID (Continue Playing) or from `SpotifyTrackFinding`
///   (Spotify's own search page, read off screen, then a mapping service);
///   an unmatched song opens Spotify's search instead.
/// - YouTube Music: the verified Safari Dock app when installed. The system
///   player confirms audio. No tab is requested if the app declines a link.
/// - Other music sites: through `BrowserPlaybackRouting` (the browser extension):
///   the site's tab searches for the pick and plays it (a tab of the site
///   opens when none is), its playlists play in the site's own order, its
///   queue and volume are read there. Without the extension the player says
///   it is needed.
///
/// Playing a pick is something the user asked for, so the source's app is
/// launched if needed (in the background) and macOS may ask once for the
/// Automation permission. Spotify comes to the front by itself when it is
/// told to play a song, so a user signed in to Spotify (`SpotifyRemoteSession`)
/// gets the song started through Spotify's remote instead, in the background;
/// without the sign-in the front is given back at once (`AppFocusKeeper`). When Ahenk's queue moves on by itself
/// (`interactive: false`), nothing is brought to the front: a song that
/// would need the user's click is skipped instead. Reading playlists and
/// the volume never launches an app and never asks.
@MainActor
final class PlaybackRouter {
    enum Outcome: Equatable {
        case started
        /// The web app accepted a watch URL. Only the matching Now Playing
        /// session can tell the conductor that playback really started.
        case requested
        /// The source's app shows the song; the user starts it there.
        case shown(String)
        /// Only the user can start this song (it would need a click in the
        /// source's app); returned when the queue moves on by itself.
        case needsUser
        case unavailable(String)
        case failed(String)
    }

    enum PlaylistsAnswer: Equatable {
        case playlists([CatalogPlaylist])
        case unavailable(String)
    }

    /// The sources the picker offers, in order.
    static let listenable = ListeningSourceChoice.offered

    private let services: NowPlayingServices
    private let demo: DemoProvider?
    private let log = AhenkLogger(category: "player")
    private let spotifyFocus = AppFocusKeeper(bundleIdentifier: KnownApps.spotify)

    init(services: NowPlayingServices, demo: DemoProvider?) {
        self.services = services
        self.demo = demo
    }

    var isDemo: Bool { demo != nil }

    /// New picks always go to the installed Dock app. Auxiliary controls
    /// on a manually playing browser tab remain available in Automatic.
    func usesDockApp(for source: MusicSource) -> Bool {
        !isDemo && source == .youtubeMusic && services.youtubeMusic.installed
    }

    func hasSiteControls(for source: MusicSource) -> Bool {
        let configuration = services.hub.configuration
        return configuration.youtubeMusic.allowsBridge(
            for: source, active: services.hub.currentState.activeID, pinned: configuration.pinsYouTubeMusicApp
        )
    }

    private var hasLiveYouTubeMusicBridgeTab: Bool {
        guard services.youtubeMusic.hasBridgeCapableApp, let server = services.bridgeServer else { return false }
        let configuration = services.hub.configuration
        let access = configuration.youtubeMusic.allowedBridgeBundles(
            for: .youtubeMusic, intent: .pick, active: services.hub.currentState.activeID, pinned: configuration.pinsYouTubeMusicApp
        )
        guard access.isAllowed else { return false }
        return server.currentTabs.contains { tab in
            tab.site == .youtubeMusic
                && tab.browserTabID != nil
                && tab.connectionID != nil
                && access.allows(bundleIdentifier: tab.browserBundleIdentifier)
        }
    }

    /// How long the demo takes to start a song, when set (`--demo-scene
    /// loading` holds the loading state on screen with it).
    var demoStartDelay: TimeInterval?

    /// Why a source cannot be picked right now (`nil`: it can).
    func unavailableReason(for source: MusicSource) -> String? {
        if isDemo { return source == .demo ? nil : "Not in demo mode".l10n }
        switch source {
        case .appleMusic: return services.apps.isInstalled(KnownApps.appleMusic) ? nil : "Not installed".l10n
        case .spotify: return services.apps.isInstalled(KnownApps.spotify) ? nil : "Not installed".l10n
        case .demo, .otherApp, .local: return "Not available".l10n
        default: return nil
        }
    }

    // MARK: Playing

    func play(
        _ song: CatalogSong, in source: MusicSource, context: QueueContext?, startDelay: TimeInterval, interactive: Bool = true
    ) async -> Outcome {
        if isDemo {
            guard source == .demo else { return .unavailable("In demo mode, songs play in the demo player.".l10n) }
            return playDemo(song, startDelay: demoStartDelay ?? startDelay)
        }
        // Whether the pick is the source's own song (opened by its ID) or
        // one from elsewhere that the source is searched for by its title.
        let known = song.originID(in: source) != nil ? "by its own ID there" : "from \(song.origin?.source.rawValue ?? "the catalog"), found there by title"
        log.info("Playing \u{201C}\(song.title)\u{201D} in \(source.rawValue) (\(known))\(interactive ? "" : " (queue)")")
        if usesDockApp(for: source) {
            return await playInYouTubeMusic(song, interactive: interactive)
        }
        switch source {
        case .appleMusic: return await playInMusic(song, context: context, interactive: interactive)
        case .spotify: return await playInSpotify(song, interactive: interactive)
        case .demo: return playDemo(song, startDelay: startDelay)
        case .otherApp, .local: return .unavailable("This source cannot play songs from the catalog.".l10n)
        case .youtubeMusic, .soundCloud, .amazonMusic, .deezer, .tidal, .spotifyWeb, .youtube:
            return await playInBrowser(song, site: source)
        }
    }

    private func playInYouTubeMusic(_ song: CatalogSong, interactive: Bool) async -> Outcome {
        if hasLiveYouTubeMusicBridgeTab, let bridge = services.browserPlayback {
            let answer = await bridge.play(BrowserPlayRequest(site: .youtubeMusic, song: song))
            guard !Task.isCancelled else { return .needsUser }
            switch answer {
            case .noExtension, .noTab:
                break
            default:
                return outcome(of: answer, song: true)
            }
        }
        let destination = await YouTubeMusicPlayback.destination(
            for: song, search: services.songSearch(for: .youtubeMusic), interactive: interactive
        )
        guard !Task.isCancelled else { return .needsUser }
        switch destination {
        case .watch(let url):
            return await openYouTubeMusic(.track(url))
        case .search(let url):
            guard await DockYouTubeMusic.open(url) else { return dockFailure }
            return .shown("Choose the song in YT Music to start playback.".l10n)
        case nil:
            return interactive ? .failed("No matching song was found in YT Music.".l10n) : .needsUser
        }
    }

    private var dockFailure: Outcome {
        .failed("The YT Music app could not open this link.".l10n)
    }

    func openYouTubeMusic(_ link: YouTubeMusicPlayback.Link) async -> Outcome {
        guard usesDockApp(for: .youtubeMusic), !Task.isCancelled else { return dockFailure }
        switch link {
        case .track(let url):
            guard await DockYouTubeMusic.open(url, activate: false) else { return dockFailure }
            return .requested
        case .playlist(let url):
            guard await DockYouTubeMusic.open(url) else { return dockFailure }
            return .shown("Press Play in YT Music to start this playlist.".l10n)
        }
    }

    private func playDemo(_ song: CatalogSong, startDelay: TimeInterval) -> Outcome {
        guard let demo, let demoSong = demo.library.demoSong(id: song.originID(in: .demo) ?? song.id) else {
            return .failed("This song is not part of the demo.".l10n)
        }
        demo.play(demoSong, startDelay: startDelay)
        return .started
    }

    private func playInMusic(_ song: CatalogSong, context: QueueContext?, interactive: Bool) async -> Outcome {
        guard let scripts = services.scripts else { return .unavailable("Not available".l10n) }
        guard services.apps.isInstalled(KnownApps.appleMusic) else { return .unavailable("Music is not installed.".l10n) }
        guard await ensureRunning(KnownApps.appleMusic) else { return .failed("Music did not open.".l10n) }
        guard await scripts.automationPermission(for: KnownApps.appleMusic, askIfNeeded: interactive) == .granted else {
            return .failed("Allow Ahenk to control Music in System Settings › Privacy & Security › Automation.".l10n)
        }
        var playlistID: String?
        if case .playlist(let id, _) = context, id.hasPrefix("music:playlist:") {
            playlistID = MusicAppScripts.persistentID(in: id)
        }
        if let id = song.originID(in: .appleMusic).flatMap(MusicAppScripts.persistentID(in:)),
           let script = MusicAppScripts.playLibraryTrack(persistentID: id, playlistID: playlistID),
           case .success(let value) = await scripts.run(script), case .played = ScriptPlayResult.parse(value) {
            return .started
        }
        let byName = MusicAppScripts.playLibraryMatch(title: song.title, artist: song.artistName, album: song.albumTitle)
        if case .success(let value) = await scripts.run(byName), case .played = ScriptPlayResult.parse(value) {
            return .started
        }
        guard interactive else { return .needsUser }
        if let page = await catalogPage(for: song) {
            NSWorkspace.shared.open(page)
            return .shown("This song is not in your Music library. Music shows it now: press Play there.".l10n)
        }
        return .failed("This song is not in your Music library.".l10n)
    }

    /// The song's page in Music: its own catalog link, or (for a song that
    /// played elsewhere) the catalog's match for it.
    private func catalogPage(for song: CatalogSong) async -> URL? {
        if let page = MusicAppScripts.catalogPageURL(for: song) { return page }
        guard let origin = song.origin, let match = try? await services.catalog.artist(for: origin),
              let found = match.song
        else { return nil }
        return MusicAppScripts.catalogPageURL(for: found)
    }

    private func playInSpotify(_ song: CatalogSong, interactive: Bool) async -> Outcome {
        guard let scripts = services.scripts else { return .unavailable("Not available".l10n) }
        guard services.apps.isInstalled(KnownApps.spotify) else { return .unavailable("Spotify is not installed.".l10n) }
        var trackID = song.originID(in: .spotify).flatMap(SpotifyAppScripts.trackID(in:))
        if trackID == nil, let finder = services.spotifyFinder {
            let query = SongQuery(song: song)
            trackID = await finder.spotifyTrackIDs(for: [query])[query]
        }
        guard let trackID, let script = SpotifyAppScripts.playTrack(id: trackID) else {
            log.notice("No Spotify ID for the song\(interactive ? "; Spotify shows its search" : "")")
            guard interactive else { return .needsUser }
            if let search = SpotifyAppScripts.searchURI(for: song) { NSWorkspace.shared.open(search) }
            return .shown("This song could not be found on Spotify. Spotify shows its search results instead.".l10n)
        }
        guard await ensureRunning(KnownApps.spotify) else { return .failed("Spotify did not open.".l10n) }
        // Signed in to Spotify: the song starts through Spotify's remote
        // and the app stays where it is.
        if let remote = services.spotifyRemote {
            if await remote.play(trackID: trackID) {
                // Spotify takes any track it is sent, also one it cannot
                // play (then it stops and plays nothing): look.
                if await spotifyRefused(trackID: trackID, scripts: scripts) {
                    log.notice("Spotify took the song and plays nothing: the track cannot be played there")
                    return .failed("Spotify cannot play this song: it is not available there.".l10n)
                }
                return .started
            }
            if interactive { remote.offerOnce() }
        }
        guard await scripts.automationPermission(for: KnownApps.spotify, askIfNeeded: interactive) == .granted else {
            return .failed("Allow Ahenk to control Spotify in System Settings › Privacy & Security › Automation.".l10n)
        }
        // `play track` brings Spotify to the front by itself: the front
        // goes back to the app the user works in.
        return await spotifyFocus.keepingInBackground {
            // A Spotify that has only just opened takes the song without
            // starting it: ask what it does and say it again until it plays.
            for attempt in 0..<6 {
                guard case .success(let value) = await scripts.run(script), case .played = ScriptPlayResult.parse(value) else {
                    if attempt == 0 { return .failed("Spotify did not start the song.".l10n) }
                    break
                }
                try? await Task.sleep(for: .milliseconds(attempt == 0 ? 700 : 1400))
                guard case .success(let check) = await scripts.run(SpotifyAppScripts.playbackCheckScript),
                      let playing = SpotifyAppScripts.isPlaying(trackID: trackID, check: check)
                else { return .started }
                if playing { return .started }
                log.notice("Spotify has not started the song yet (try \(attempt + 1)); asking again")
            }
            return .started
        }
    }

    /// After Spotify took a track through its remote: `true` when the app
    /// stands stopped with no track at all, which is what it does with a
    /// track it cannot play. Anything else (it plays, it still loads, it
    /// cannot be asked) is left to the queue's own look at what plays.
    private func spotifyRefused(trackID: String, scripts: any ScriptRunning) async -> Bool {
        guard await scripts.automationPermission(for: KnownApps.spotify, askIfNeeded: false) == .granted else { return false }
        for attempt in 0..<6 {
            try? await Task.sleep(for: .milliseconds(attempt == 0 ? 600 : 450))
            guard case .success(let check) = await scripts.run(SpotifyAppScripts.playbackCheckScript) else { return false }
            if SpotifyAppScripts.isPlaying(trackID: trackID, check: check) == true { return false }
            // Stopped with no track, and still so a moment later.
            if SpotifyAppScripts.isEmpty(check: check), attempt >= 3 { return true }
        }
        return false
    }

    private func playInBrowser(_ song: CatalogSong, site: MusicSource) async -> Outcome {
        guard let bridge = services.browserPlayback else {
            return .unavailable("Playing in the browser needs the Ahenk browser extension.".l10n)
        }
        var spotifyID: String?
        if site == .spotifyWeb, let finder = services.spotifyFinder {
            let query = SongQuery(song: song)
            spotifyID = await finder.spotifyTrackIDs(for: [query])[query]
        }
        return outcome(of: await bridge.play(BrowserPlayRequest(site: site, song: song, spotifyTrackID: spotifyID)), song: true)
    }

    private func outcome(of answer: BrowserPlayOutcome, song: Bool) -> Outcome {
        // An extension older than the one Ahenk carries starts picks the
        // old way (or not at all): say what would put it right.
        let outdated = services.browserPlayback?.extensionNeedsReload == true
        switch answer {
        case .started: return .started
        case .opened:
            return .shown(outdated
                ? "Press Play on the site. The browser's Ahenk extension is out of date: reload it on the extensions page.".l10n
                : "The site shows it now: press Play there.".l10n)
        case .notFound where outdated, .failed where outdated:
            if case .failed(let reason) = answer { log.notice("Browser playback failed: \(reason)") }
            return .failed("The browser's Ahenk extension is out of date: reload it on the extensions page.".l10n)
        case .notFound: return .failed(song ? "The site did not find this song.".l10n : "The site did not find this playlist.".l10n)
        case .noTab: return .failed("Open the site in your browser first.".l10n)
        case .noExtension: return .unavailable("Playing on music sites needs the Ahenk browser extension.".l10n)
        case .failed(let reason):
            log.notice("Browser playback failed: \(reason)")
            return .failed("The browser did not start the song.".l10n)
        }
    }

    /// A site's playlist plays in the site itself, from `index` on, in its
    /// own order (the site's queue carries on from there).
    func playSitePlaylist(_ playlist: CatalogPlaylist, from index: Int?, in source: MusicSource) async -> Outcome {
        if usesDockApp(for: source) {
            if hasLiveYouTubeMusicBridgeTab, let bridge = services.browserPlayback {
                log.info("Playing a playlist of \(source.rawValue)\(index.map { " from song \($0 + 1)" } ?? "")")
                let answer = await bridge.playPlaylist(playlist.id, from: index, on: source)
                switch answer {
                case .noExtension, .noTab:
                    break
                default:
                    return outcome(of: answer, song: false)
                }
            }
            guard let (site, id) = BrowserPlaybackPolicy.parsePlaylistID(playlist.id), site == .youtubeMusic,
                  let url = YouTubeMusicPlayback.playlistURL(id: id) else { return dockFailure }
            return await openYouTubeMusic(.playlist(url))
        }
        guard let bridge = services.browserPlayback else {
            return .unavailable("Playing on music sites needs the Ahenk browser extension.".l10n)
        }
        log.info("Playing a playlist of \(source.rawValue)\(index.map { " from song \($0 + 1)" } ?? "")")
        return outcome(of: await bridge.playPlaylist(playlist.id, from: index, on: source), song: false)
    }

    /// Whether a playlist belongs to a music site (it then plays there).
    static func isSitePlaylist(_ playlist: CatalogPlaylist) -> Bool {
        BrowserPlaybackPolicy.parsePlaylistID(playlist.id) != nil
    }

    // MARK: The site's own queue

    /// The queue of the site that plays (`nil`: not a site, or it shows none).
    func siteQueue(of source: MusicSource) async -> BrowserQueue? {
        guard hasSiteControls(for: source), let bridge = services.browserPlayback else { return nil }
        return await bridge.queue(on: source)
    }

    func playSiteQueueItem(_ index: Int, in source: MusicSource) async -> Bool {
        guard hasSiteControls(for: source) else { return false }
        return await services.browserPlayback?.playQueueItem(index, on: source) ?? false
    }

    func removeSiteQueueItem(_ index: Int, in source: MusicSource) async -> Bool {
        guard hasSiteControls(for: source) else { return false }
        return await services.browserPlayback?.removeQueueItem(index, on: source) ?? false
    }

    /// Launches the app in the background when it is not running and waits
    /// until it answers.
    private func ensureRunning(_ bundleIdentifier: String) async -> Bool {
        let presence = services.presence
        if presence?.isRunning(bundleIdentifier) == true { return true }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        log.notice("Opening \(bundleIdentifier) to play a song")
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        for _ in 0..<60 {
            if presence?.isRunning(bundleIdentifier) ?? true {
                // Scripting answers a moment after the app appears.
                try? await Task.sleep(for: .seconds(1.5))
                return true
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    // MARK: Reading

    /// The playlists a source shares. Never launches an app or asks.
    func playlists(of source: MusicSource) async -> PlaylistsAnswer {
        if isDemo, let demo, source == .demo { return .playlists(demo.library.playlists) }
        switch source {
        case .appleMusic:
            guard let status = services.statuses[.appleMusic], status.isRunning else {
                return .unavailable("Open Music to see its playlists.".l10n)
            }
            guard status.permission == .granted, let scripts = services.scripts else {
                return .unavailable("Allow access to Music in Settings › Sources to see its playlists.".l10n)
            }
            if case .success(let value) = await scripts.run(MusicAppScripts.playlistsScript) {
                return .playlists(MusicAppScripts.parsePlaylists(value))
            }
            return .unavailable("Music did not answer.".l10n)
        case .spotify:
            return .unavailable("The Spotify app does not share its playlists with other apps.".l10n)
        case .youtubeMusic, .soundCloud, .amazonMusic, .deezer, .tidal, .spotifyWeb, .youtube:
            guard hasSiteControls(for: source) else {
                return .unavailable("Paste a playlist link into Ahenk’s search field to open it in YT Music.".l10n)
            }
            guard let bridge = services.browserPlayback, bridge.isConnected else {
                return .unavailable("Playlists from music sites need the Ahenk browser extension.".l10n)
            }
            guard let lists = await bridge.playlists(on: source) else {
                return .unavailable("Open the site in your browser to see its playlists.".l10n)
            }
            return .playlists(lists)
        case .demo, .otherApp, .local:
            return .unavailable("Not available".l10n)
        }
    }

    func songs(of playlist: CatalogPlaylist, in source: MusicSource) async -> [CatalogSong] {
        if let demo, playlist.id.hasPrefix("demo:") { return demo.library.songs(ofPlaylist: playlist.id) }
        switch source {
        case .appleMusic:
            guard services.statuses[.appleMusic]?.hasFullAccess == true, let scripts = services.scripts,
                  let id = MusicAppScripts.persistentID(in: playlist.id),
                  let script = MusicAppScripts.playlistSongsScript(playlistID: id),
                  case .success(let value) = await scripts.run(script)
            else { return [] }
            return MusicAppScripts.parsePlaylistSongs(value)
        default:
            guard hasSiteControls(for: source) else { return [] }
            return await services.browserPlayback?.songs(ofPlaylist: playlist.id, on: source) ?? []
        }
    }

    /// The volume of the player that plays (`nil`: it has none Ahenk can
    /// read without asking).
    func volume(of source: MusicSource) async -> Double? {
        switch source {
        case .demo:
            return demo?.volume
        case .appleMusic, .spotify:
            guard services.statuses[source]?.hasFullAccess == true, let scripts = services.scripts else { return nil }
            let script = source == .appleMusic ? MusicAppScripts.volumeScript : SpotifyAppScripts.volumeScript
            guard case .success(let value) = await scripts.run(script) else { return nil }
            return MusicAppScripts.parseVolume(value)
        case .youtubeMusic, .soundCloud, .amazonMusic, .deezer, .tidal, .spotifyWeb, .youtube:
            guard hasSiteControls(for: source) else { return nil }
            return await services.browserPlayback?.volume(on: source)
        case .otherApp, .local:
            return nil
        }
    }

    func setVolume(_ volume: Double, of source: MusicSource) async {
        switch source {
        case .demo:
            demo?.setVolume(volume)
        case .appleMusic, .spotify:
            guard services.statuses[source]?.hasFullAccess == true, let scripts = services.scripts else { return }
            let script = source == .appleMusic ? MusicAppScripts.setVolumeScript(volume) : SpotifyAppScripts.setVolumeScript(volume)
            _ = await scripts.run(script)
        case .youtubeMusic, .soundCloud, .amazonMusic, .deezer, .tidal, .spotifyWeb, .youtube:
            guard hasSiteControls(for: source) else { return }
            await services.browserPlayback?.setVolume(volume, on: source)
        case .otherApp, .local:
            break
        }
    }

    /// Whether the volume control should show for the playing source.
    func hasVolume(_ source: MusicSource) -> Bool {
        switch source {
        case .demo: demo != nil
        case .appleMusic, .spotify: services.statuses[source]?.hasFullAccess == true
        case .youtubeMusic, .soundCloud, .amazonMusic, .deezer, .tidal, .spotifyWeb, .youtube:
            hasSiteControls(for: source) && services.browserPlayback?.hasVolume(on: source) == true
        case .otherApp, .local: false
        }
    }
}
