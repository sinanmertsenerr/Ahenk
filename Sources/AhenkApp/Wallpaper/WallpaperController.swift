import AhenkKit
import AppKit
import Observation

/// Where the live wallpaper looks things up. Live: Apple's catalog (the
/// player's own, shared cache and pace) for the album, the motion artwork
/// finder, the keyless YouTube search. Demo: nothing (generated motion).
struct WallpaperLookups {
    let catalog: (any MusicCatalog)?
    let videos: YouTubeVideoSearch?
    let motion: MotionArtworkFinder?
    let store: WallpaperSongStore
    /// Everyone on a Spotify song (the app names only the first artist).
    var spotifyArtists: SpotifyTrackArtists?
    /// The song's video as YouTube itself files it (asked first).
    var musicMatcher: YouTubeMusicMatcher?

    var isOffline: Bool { catalog == nil && videos == nil && motion == nil }

    @MainActor
    static func live(services: NowPlayingServices) -> WallpaperLookups {
        let fetcher = URLSessionFetcher()
        let cache = CatalogCache(directory: CatalogCache.standardDirectory)
        let storefront = services.storefront
        return WallpaperLookups(
            catalog: services.catalog,
            videos: YouTubeVideoSearch(fetcher: fetcher, region: { storefront.code }, cache: cache),
            motion: MotionArtworkFinder(fetcher: fetcher, storefront: { storefront.code }, cache: cache),
            store: WallpaperSongStore(fileURL: WallpaperSongStore.standardURL),
            spotifyArtists: SpotifyTrackArtists(fetcher: fetcher, cache: cache),
            musicMatcher: YouTubeMusicMatcher(fetcher: fetcher, region: { storefront.code }, cache: cache)
        )
    }

    /// `--wallpaper-song` in demo mode: real lookups for one named song,
    /// with caches in memory only.
    static func online(storefront: String) -> WallpaperLookups {
        let fetcher = URLSessionFetcher()
        let cache = CatalogCache(directory: nil)
        return WallpaperLookups(
            catalog: ITunesCatalog(fetcher: fetcher, storefront: { storefront }, cache: cache),
            videos: YouTubeVideoSearch(fetcher: fetcher, region: { storefront }, cache: cache),
            motion: MotionArtworkFinder(fetcher: fetcher, storefront: { storefront }, cache: cache),
            store: WallpaperSongStore(fileURL: nil)
        )
    }

    static let offline = WallpaperLookups(catalog: nil, videos: nil, motion: nil, store: WallpaperSongStore(fileURL: nil))
}

/// One display's live wallpaper: its window, its stage (see
/// `WallpaperStage`) and the media on it.
@MainActor
final class WallpaperScreen {
    let id: String
    let displayID: CGDirectDisplayID
    private(set) var frame: CGRect
    /// The part apps can cover (without the menu bar and the Dock), in
    /// CoreGraphics' coordinates (top-left origin), as window lists use.
    var usableArea: CGRect = .zero
    let window: WallpaperWindow
    /// The wallpaper's top edge again, behind the menu bar.
    let menuBarStrip = WallpaperMenuBarWindow()
    /// How much of the top the strip covers (the menu bar and the shadow
    /// the system draws under it).
    var menuBarStripHeight: CGFloat = 0
    var stage = WallpaperStage()
    var media: [String: WallpaperMediaView] = [:]
    var ready: Set<String> = []
    /// The candidate brought to the front last.
    var front: String?
    var isOccluded = false
    var occlusion: NSObjectProtocol?

    init(id: String, displayID: CGDirectDisplayID, frame: CGRect) {
        self.id = id
        self.displayID = displayID
        self.frame = frame
        window = WallpaperWindow(frame: frame)
    }

    var aspectRatio: Double {
        frame.height > 0 ? Double(frame.width / frame.height) : 16.0 / 10
    }

    func move(to frame: CGRect) {
        self.frame = frame
        if window.frame != frame { window.setFrame(frame, display: false) }
        if menuBarStrip.isVisible { showMenuBarStrip() }
    }

    /// Puts the strip behind the menu bar (again); the wallpaper window
    /// must be on screen. Tries once more when it has not been drawn yet.
    func showMenuBarStrip(retries: Int = 3) {
        guard window.isVisible, !Experiment.has("noStrip") else { return }
        if menuBarStrip.mirror(window, screenFrame: frame, height: menuBarStripHeight) || retries <= 0 { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.showMenuBarStrip(retries: retries - 1)
        }
    }

    func close() {
        if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
        occlusion = nil
        for view in media.values {
            view.tearDown()
            view.removeFromSuperview()
        }
        media = [:]
        ready = []
        menuBarStrip.orderOut(nil)
        menuBarStrip.close()
        window.orderOut(nil)
        window.close()
    }
}

/// Runs the live wallpaper on every display: a layer just above the desktop
/// picture that melts in while a song plays and back out to the user's own
/// wallpaper. What it shows, in the order Settings › Live Wallpaper prefers:
/// the album's motion artwork (Apple's catalog), the song's own music video
/// or another by the artist (YouTube's embedded player), the moving cover;
/// or a video from the user's list. The picker dots above the player choose
/// among them.
///
/// Inputs: the settings (and the menu bar's Live Wallpaper switch), the
/// followed song and its play state, the cover, power (lighter on battery,
/// the cover only in Low Power Mode), the displays, and
/// whether each window can be seen (covered, asleep, locked, behind a
/// full-screen app): hidden media pauses and is let go after ten minutes.
@MainActor
@Observable
final class WallpaperController {
    enum Status: Equatable, CustomStringConvertible {
        case off
        case waitingForMusic
        case looking
        case showing(WallpaperCandidate.Kind, LightFramePlan.Reason)
        case nothingToShow
        /// Covered, asleep, behind a full-screen app.
        case hidden
        /// Settings switch it off on every display.
        case everyDisplayOff

        var description: String {
            switch self {
            case .off: "off"
            case .waitingForMusic: "waiting for music"
            case .looking: "looking"
            case .showing(let kind, let reason): "showing \(kind.rawValue) (\(reason.rawValue))"
            case .nothingToShow: "nothing to show"
            case .hidden: "hidden"
            case .everyDisplayOff: "off on every display"
            }
        }
    }

    /// What the picker dots show.
    enum PickerPhase: Equatable {
        /// No song the wallpaper follows.
        case idle
        case looking
        case ready
        /// Nothing but the cover: the artist's name can be typed.
        case nothingFound
    }

    private(set) var status: Status = .off
    /// The picker dots, in order (the user's videos at the end).
    private(set) var offer: [WallpaperCandidate] = []
    /// What shows now (or is about to).
    private(set) var currentID: String?
    private(set) var phase: PickerPhase = .idle
    /// The artist name searched with (typed, or the player's).
    private(set) var artistName = ""
    /// The user typed the artist's name for this song's artist.
    private(set) var isArtistTyped = false

    /// Demo captures: keep playing while app windows cover the desktop.
    @ObservationIgnored static var drawsWhenCovered = false

    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let nowPlaying: NowPlayingModel
    @ObservationIgnored private let power: PowerMonitor
    @ObservationIgnored private let demo: DemoProvider?
    @ObservationIgnored private let lookups: WallpaperLookups
    @ObservationIgnored private let audibleDelay: @MainActor () -> TimeInterval
    /// Finds where a song falls in its clip (`nil` in the demo and in checks).
    @ObservationIgnored private let clipTiming: SongClipTiming?
    /// The song's place in each of its clips (by candidate), once known.
    @ObservationIgnored private var clipMaps: [String: SongClipMap] = [:]
    @ObservationIgnored private var pairingTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var clipTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var capturingAudio: Set<String> = []
    @ObservationIgnored private var refinementTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var hearingRetryTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var embedTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var primeTasks: [String: Task<Void, Never>] = [:]
    /// Where the song most likely falls in a clip (`SongClip.guess`): the
    /// clip runs from there until its map is known.
    @ObservationIgnored private var clipGuesses: [String: SongClipMap] = [:]
    /// Clips awaiting a pairing or an audio measurement…
    @ObservationIgnored private var clipsToHear: Set<String> = []
    /// …and the ones that were heard (or are being heard) for this song.
    @ObservationIgnored private var clipsHeard: Set<String> = []
    @ObservationIgnored private let songOverride: (title: String, artist: String, duration: Double)?
    @ObservationIgnored private let forcedKind: WallpaperCandidate.Kind?
    @ObservationIgnored private let desktop = DesktopWatcher()
    @ObservationIgnored private var screens: [String: WallpaperScreen] = [:]
    @ObservationIgnored private var players: [String: SharedVideoPlayer] = [:]
    @ObservationIgnored private var observers: [AnyObject] = []
    @ObservationIgnored private var tokens: [(NotificationCenter, NSObjectProtocol)] = []
    @ObservationIgnored private var isStarted = false

    // The song and its lookups.
    @ObservationIgnored private var coordinator = WallpaperSyncCoordinator()
    @ObservationIgnored private var request: WallpaperRequest?
    @ObservationIgnored private var requestIdentity: String?
    @ObservationIgnored private var found: [WallpaperCandidate] = []
    @ObservationIgnored private var pending: Set<WallpaperCandidate.Kind> = []
    @ObservationIgnored private var lookupStarted = Date.distantPast
    @ObservationIgnored private var lookupTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var wanted: WallpaperCandidate?
    /// An unverified `.pending` clip preloading silently behind artwork while
    /// pairing or audio alignment runs (up to `defaultDelayedRevealDeadline`).
    @ObservationIgnored private var preloadCandidate: WallpaperCandidate?
    @ObservationIgnored private var delayedRevealWakeAt: Date?
    /// The choice before the embedding check (what the dots highlight).
    @ObservationIgnored private var chosenID: String?

    // Music.
    @ObservationIgnored private var music: WallpaperMusic = .stopped(since: .distantPast)
    @ObservationIgnored private var lastPosition: (elapsed: TimeInterval, at: Date, rate: Double)?
    @ObservationIgnored private var pausedJump = false

    // Visibility.
    @ObservationIgnored private var screensAsleep = false
    @ObservationIgnored private var sessionLocked = false
    /// Displays whose desktop other apps' windows cover (see
    /// `WallpaperCoverage`), looked at while music plays.
    @ObservationIgnored private var coveredDisplays: Set<CGDirectDisplayID> = []
    @ObservationIgnored private var coverageTimer: Timer?

    // Timers.
    @ObservationIgnored private var wake: DispatchWorkItem?
    @ObservationIgnored private var wakeAt: Date?
    @ObservationIgnored private var patience: DispatchWorkItem?
    @ObservationIgnored private var syncTimer: Timer?
    @ObservationIgnored private var lastLook: (dimming: Double, blur: Double)?

    private static let log = AhenkLogger(category: "wallpaper")
    /// While pairing is in flight, do not spin up the hidden player before
    /// this many seconds have passed from delayed-reveal start; if pairing
    /// takes longer, boot it anyway so it is warm by the reveal deadline.
    private static let preloadBootGrace: TimeInterval = 1.8

    init(
        settings: AppSettings, nowPlaying: NowPlayingModel, power: PowerMonitor, demo: DemoProvider?, lookups: WallpaperLookups,
        songOverride: (title: String, artist: String, duration: Double)? = nil, forcedKind: WallpaperCandidate.Kind? = nil,
        clipTiming: SongClipTiming? = nil, audibleDelay: @escaping @MainActor () -> TimeInterval = { 0 }
    ) {
        self.audibleDelay = audibleDelay
        self.clipTiming = clipTiming
        self.settings = settings
        self.nowPlaying = nowPlaying
        self.power = power
        self.demo = demo
        self.lookups = lookups
        self.songOverride = songOverride
        self.forcedKind = forcedKind
        status = settings.wallpaper.enabled ? .waitingForMusic : .off
    }

    // MARK: Lifecycle

    func start() {
        guard !isStarted else { return }
        isStarted = true
        let settings = self.settings
        let nowPlaying = self.nowPlaying
        let power = self.power
        observers.append(ChangeObserver({ settings.wallpaper }) { [weak self] wallpaper in
            self?.settingsChanged(wallpaper)
        })
        observers.append(ChangeObserver({
            LightFrameInputs(
                lighterOnBattery: settings.general.lighterOnBattery,
                isOnBattery: power.isOnBattery, isLowPowerMode: power.isLowPowerMode, isThermallyConstrained: power.isThermallyConstrained
            )
        }) { [weak self] _ in
            self?.refresh()
        })
        observers.append(ChangeObserver({ nowPlaying.snapshot }) { [weak self] _ in
            self?.snapshotChanged()
        })
        observers.append(ChangeObserver({ nowPlaying.artwork?.identifier }) { [weak self] _ in
            self?.coverChanged()
        })
        listen(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification) { $0.rebuildScreens() }
        let workspace = NSWorkspace.shared.notificationCenter
        listen(workspace, NSWorkspace.screensDidSleepNotification) { $0.screensAsleep = true; $0.refresh() }
        listen(workspace, NSWorkspace.screensDidWakeNotification) { $0.screensAsleep = false; $0.refresh() }
        listen(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.sessionLocked = true; $0.refresh() }
        listen(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { $0.sessionLocked = false; $0.refresh() }
        let distributed = DistributedNotificationCenter.default()
        listen(distributed, Notification.Name("com.apple.screenIsLocked")) { $0.sessionLocked = true; $0.refresh() }
        listen(distributed, Notification.Name("com.apple.screenIsUnlocked")) { $0.sessionLocked = false; $0.refresh() }
        desktop.onChange = { [weak self] in
            self?.readCoverage()
            self?.refresh()
        }
        desktop.start()

        lastLook = nil
        rebuildScreens()
        snapshotChanged()
        Self.log.info("Live wallpaper \(settings.wallpaper.enabled ? "on" : "off")\(lookups.isOffline ? " (no lookups: demo)" : "")")
    }

    /// Closes every window and lets every player go (on quit). The user's
    /// own wallpaper was never changed, so there is nothing to restore.
    func stop() {
        guard isStarted else { return }
        isStarted = false
        observers = []
        for (center, token) in tokens { center.removeObserver(token) }
        tokens = []
        desktop.stop()
        cancelSessionTasks()
        coordinator.endSession()
        wake?.cancel()
        wake = nil
        wakeAt = nil
        coverageTimer?.invalidate()
        coverageTimer = nil
        screens.values.forEach { $0.close() }
        screens = [:]
        players.values.forEach { $0.tearDown() }
        players = [:]
        lookups.store.flush()
        clipTiming?.flush()
    }

    /// Cancels all in-flight lookup, embedding, pairing, hearing, retry, and
    /// priming tasks and invalidates sync on every existing media view.
    private func cancelSessionTasks() {
        lookupTasks.forEach { $0.cancel() }
        lookupTasks = []
        embedTasks.values.forEach { $0.cancel() }
        embedTasks = [:]
        pairingTasks.values.forEach { $0.cancel() }
        pairingTasks = [:]
        clipTasks.values.forEach { $0.cancel() }
        clipTasks = [:]
        capturingAudio = []
        refinementTasks.values.forEach { $0.cancel() }
        refinementTasks = [:]
        hearingRetryTasks.values.forEach { $0.cancel() }
        hearingRetryTasks = [:]
        primeTasks.values.forEach { $0.cancel() }
        primeTasks = [:]
        patience?.cancel()
        patience = nil
        syncTimer?.invalidate()
        syncTimer = nil
        for screen in screens.values {
            for view in screen.media.values {
                view.resetSync()
            }
        }
    }

    private func listen(_ center: NotificationCenter, _ name: Notification.Name, _ handler: @escaping @MainActor (WallpaperController) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                handler(self)
            }
        }
        tokens.append((center, token))
    }

    // MARK: The picker dots

    /// A dot was clicked: show it for this song (a video from the user's
    /// list is pinned until another dot is chosen).
    func choose(_ candidateID: String) {
        if candidateID.hasPrefix("user:") {
            settings.wallpaper.selectVideo(id: String(candidateID.dropFirst("user:".count)))
            return
        }
        settings.wallpaper.selectedVideoID = nil
        if let request { lookups.store.setPick(candidateID, forSong: request.songKey) }
        coordinator.allowManualChoice(candidateID)
        refresh()
    }

    /// The artist's name typed in the picker: search again with it (also for
    /// later songs credited the same way).
    func searchArtist(_ name: String) {
        guard let request else { return }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let original = request.reportedArtist.isEmpty ? request.title : request.reportedArtist
        lookups.store.setArtistName(clean.isEmpty || clean == request.reportedArtist ? nil : clean, for: original)
        requestIdentity = nil
        snapshotChanged()
    }

    var hasSong: Bool { request != nil && settings.wallpaper.enabled }

    // MARK: The user's videos

    /// Adds a YouTube link (or ID) or the web address of a video to the
    /// list and shows it; `false` when the text is neither. A YouTube
    /// video's title is asked of YouTube afterwards.
    @discardableResult
    func addVideo(fromAddress text: String) -> Bool {
        guard let video = WallpaperVideoInput.savedVideo(from: text), video.kind != .file else { return false }
        add(video)
        return true
    }

    /// Adds a video file from this Mac and shows it; `false` for a file
    /// type the list does not play.
    @discardableResult
    func addVideoFile(_ url: URL) -> Bool {
        guard url.isFileURL, let video = WallpaperVideoInput.fileVideo(path: url.path) else { return false }
        add(video)
        return true
    }

    private func add(_ video: SavedVideo) {
        let entry = settings.wallpaper.addVideo(video)
        settings.wallpaper.selectVideo(id: entry.id)
        Self.log.info("Added a \(entry.kind.rawValue) video to the wallpaper list")
        guard entry.kind == .youtube, entry.title == entry.reference, let search = lookups.videos else { return }
        Task { [weak self] in
            guard let title = await search.embedInfo(of: entry.reference)?.title else { return }
            self?.settings.wallpaper.renameVideo(id: entry.id, to: title)
        }
    }

    // MARK: Inputs

    private func settingsChanged(_ wallpaper: WallpaperSettings) {
        if !wallpaper.enabled, status != .off { Self.log.info("Live wallpaper off") }
        // Turning sources on or off, or the preference, looks again.
        let key = "\(wallpaper.useMotionArtwork)|\(wallpaper.useMusicVideos)|\(wallpaper.useArtworkFallback)"
        if key != sourcesKey {
            sourcesKey = key
            requestIdentity = nil
        }
        snapshotChanged()
    }

    @ObservationIgnored private var sourcesKey = ""

    private func snapshotChanged() {
        guard isStarted else { return }
        let now = Date()
        let snapshot = nowPlaying.snapshot
        let follows = snapshot.map(WallpaperRequest.follows) ?? false
        let wasPlaying = music == .playing
        // Music state, with the time of each change (the pause grace).
        if let snapshot, follows, snapshot.isPlaying {
            music = .playing
        } else if snapshot != nil, follows {
            if case .paused = music {} else { music = .paused(since: now) }
        } else if case .stopped = music {} else {
            music = .stopped(since: now)
        }
        var transitioned = false
        // A stronger clock, stable ID or settled metadata can arrive while
        // the first lookup, pairing and player are already in flight.
        if let snapshot, follows, settings.wallpaper.enabled {
            let next = makeRequest(snapshot)
            let identity = settings.wallpaper.preferredSource.rawValue
            if identity != requestIdentity || request?.isPlayingClip != next.isPlayingClip
                || !coordinator.updateSession(snapshot: snapshot) {
                transitioned = true
                requestIdentity = identity
                lastPosition = nil
                pausedJump = false
                startLookup(next, snapshot: snapshot)
            } else if let previous = request, previous != next {
                request = next
                artistName = next.artist
                isArtistTyped = next.artist != next.reportedArtist
                if !previous.isSearchable, next.isSearchable {
                    startSearches(next, generation: coordinator.generation)
                }
                for candidate in found where candidate.kind == .songVideo {
                    if clipGuesses[candidate.id]?.offset == 0 || clipGuesses[candidate.id] == nil,
                       clipVideoID(candidate) != nil,
                       let guess = SongClip.guess(songDuration: next.duration, videoDuration: candidate.duration) {
                        clipGuesses[candidate.id] = guess
                    }
                    prepareClip(candidate)
                }
            }
        } else if snapshot == nil || !follows || !settings.wallpaper.enabled {
            if request != nil || coordinator.session != nil {
                transitioned = true
                request = nil
                requestIdentity = nil
                lastPosition = nil
                pausedJump = false
                cancelSessionTasks()
                coordinator.endSession()
                found = []
                pending = []
                clipMaps = [:]
                clipGuesses = [:]
                clipsToHear = []
                clipsHeard = []
                preloadCandidate = nil
                delayedRevealWakeAt = nil
            }
        }
        // A seek or a resume on the SAME track brings a following video back in step.
        // Outgoing videos from an earlier generation never receive sync commands.
        if let snapshot, !transitioned, snapshot.isPositionKnown {
            let position = snapshot.elapsed(at: now)
            if let last = lastPosition {
                let expected = last.elapsed + now.timeIntervalSince(last.at) * last.rate
                let jumped = abs(expected - position) >= VideoSync.seekThreshold
                if music != .playing {
                    if jumped { pausedJump = true }
                } else if !wasPlaying || jumped {
                    let needsCover = jumped || (!wasPlaying && pausedJump)
                    pausedJump = false
                    let generation = coordinator.generation
                    for screen in screens.values {
                        let activeIDs = Set([screen.front, wanted?.id].compactMap { $0 })
                        for id in activeIDs {
                            if let view = screen.media[id], view.ownerGeneration == generation {
                                view.resetSync()
                                view.markDiscontinuity()
                                if needsCover, id == wanted?.id, view is YouTubeMediaView,
                                   syncMode(of: view.candidate) == .followsSong {
                                    screen.ready.remove(id)
                                    primeTasks.removeValue(forKey: "\(screen.id)|\(id)")?.cancel()
                                }
                            }
                        }
                    }
                    needsSync = true
                }
            }
            lastPosition = (position, now, snapshot.playbackRate)
        } else if let snapshot, snapshot.isPositionKnown {
            lastPosition = (snapshot.elapsed(at: now), now, snapshot.playbackRate)
        } else {
            lastPosition = nil
        }
        if music == .playing, !wasPlaying, !transitioned {
            resumePendingHearing()
        }
        refresh()
    }

    @ObservationIgnored private var needsSync = false

    private func makeRequest(_ snapshot: NowPlayingSnapshot) -> WallpaperRequest {
        var song = snapshot
        if let songOverride {
            // `--wallpaper-song`: the demo plays, the lookups are for this song.
            song.track.title = songOverride.title
            song.track.artist = songOverride.artist
            song.track.source = .appleMusic
            song.track.id = "override:\(songOverride.artist)|\(songOverride.title)"
            // The demo song's length says nothing about the real one.
            song.track.duration = songOverride.duration
            song.songVideoKind = nil
        }
        let plain = WallpaperRequest(snapshot: song)
        let original = plain.reportedArtist.isEmpty ? plain.title : plain.reportedArtist
        guard let typed = lookups.store.artistName(for: original) else { return plain }
        return WallpaperRequest(snapshot: song, artistOverride: typed)
    }

    private func coverChanged() {
        for screen in screens.values {
            for case let view as CoverMotionView in screen.media.values {
                feedCover(view)
            }
        }
    }

    private func feedCover(_ view: CoverMotionView) {
        let artwork = nowPlaying.artwork
        let palette = artwork?.palette ?? demoSong?.palette ?? .neutral
        view.setCover(artwork?.image, palette: palette, key: artwork?.identifier ?? "palette:\(palette.colors.map(\.hex).joined())")
    }

    private var demoSong: DemoSong? {
        guard let demo, let track = nowPlaying.snapshot?.track else { return nil }
        return demo.song(for: track)
    }

    // MARK: Lookups

    private func startLookup(_ request: WallpaperRequest, snapshot: NowPlayingSnapshot?) {
        cancelSessionTasks()
        let generation = coordinator.beginSession(snapshot: snapshot)
        self.request = request
        found = []
        pending = []
        clipMaps = [:]
        clipGuesses = [:]
        clipsToHear = []
        clipsHeard = []
        preloadCandidate = nil
        delayedRevealWakeAt = nil
        lookupStarted = Date()
        artistName = request.artist
        isArtistTyped = request.artist != request.reportedArtist
        let wallpaper = settings.wallpaper
        if let song = demoSong, songOverride == nil {
            found = WallpaperDemo.candidates(for: song).filter { $0.kind != .artwork || wallpaper.useArtworkFallback }
        } else {
            if wallpaper.useMusicVideos, let tab = request.tabVideo { found.append(tab) }
            if wallpaper.useArtworkFallback { found.append(.artwork) }
            startSearches(request, generation: generation)
        }
    }

    private func startSearches(_ request: WallpaperRequest, generation: UInt64) {
        let wallpaper = settings.wallpaper
        if wallpaper.useMotionArtwork, lookups.motion != nil, lookups.catalog != nil, request.isSearchable {
            pending.insert(.motionArtwork)
            lookupTasks.append(Task { [weak self] in await self?.findMotionArtwork(request, generation: generation) })
        }
        if wallpaper.useMusicVideos, lookups.videos != nil, request.isSearchable {
            pending.formUnion([.songVideo, .artistVideo])
            lookupTasks.append(Task { [weak self] in await self?.findVideos(request, generation: generation) })
        }
        Self.log.info("Looking up the wallpaper for the playing song (\(pending.map(\.rawValue).sorted().joined(separator: ", ")))")
        patience?.cancel()
        if !pending.isEmpty {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.coordinator.generation == generation else { return }
                self.refresh()
            }
            patience = work
            DispatchQueue.main.asyncAfter(deadline: .now() + WallpaperSelection.patience + 0.05, execute: work)
        }
    }

    private func findMotionArtwork(_ request: WallpaperRequest, generation: UInt64) async {
        defer { finish(.motionArtwork, for: request, generation: generation) }
        guard let catalog = lookups.catalog, let finder = lookups.motion else { return }
        let track = Track(id: request.trackID, source: request.source, title: request.title, artist: request.artist,
                          album: request.album, duration: request.duration)
        let match: CatalogArtistMatch?
        do {
            match = try await catalog.artist(for: track)
        } catch {
            Self.log.info("Motion artwork: the catalog did not answer (\(String(describing: error)))")
            return
        }
        guard !Task.isCancelled, coordinator.generation == generation else { return }
        guard let album = match?.albumID.flatMap(ITunesCatalog.number(in:)) else {
            Self.log.info("Motion artwork: the song's album is not in the catalog (\(match == nil ? "no match" : "artist only"))")
            return
        }
        let lookup = await finder.artwork(albumID: album)
        switch lookup {
        case .found(let artwork):
            guard !Task.isCancelled, coordinator.generation == generation,
                  let url = artwork.url(forAspectRatio: mainAspectRatio) else { return }
            Self.log.info("Motion artwork found for the song's album")
            add([.motion(artwork, url: url)], for: request, generation: generation)
        case .none:
            Self.log.info("Motion artwork: the album has none")
        case .failed:
            Self.log.info("Motion artwork: the catalog did not answer")
        }
    }

    private func findVideos(_ request: WallpaperRequest, generation: UInt64) async {
        guard let search = lookups.videos else {
            finish(.songVideo, for: request, generation: generation)
            finish(.artistVideo, for: request, generation: generation)
            return
        }
        // Search with everyone on the song: Spotify's app names only the
        // first artist, and the video is often on another one's channel.
        // (A name the user typed for the artist stays as typed.)
        let asked = request
        var request = request
        if asked.source == .spotify || asked.source == .spotifyWeb, asked.artist == asked.reportedArtist,
           let names = await lookups.spotifyArtists?.artists(of: asked.trackID), names.count > 1 {
            request.artist = SpotifyTrackArtists.credit(names)
            Self.log.info("The song's artists on Spotify: \(request.artist)")
        }
        guard !Task.isCancelled, coordinator.generation == generation else { return }
        let length = request.duration > 0 ? request.duration : nil
        let recordingID = SongClip.recordingID(
            Track(id: asked.trackID, source: asked.source, title: asked.title, artist: asked.reportedArtist, duration: asked.duration)
        )
        let outcome: YouTubeMusicMatcher.Outcome?
        if let matcher = lookups.musicMatcher {
            outcome = await matcher.rankedMatch(
                title: request.title, artist: request.artist, duration: length,
                forPlayingClip: asked.isPlayingClip, recordingID: recordingID
            )
        } else {
            outcome = nil
        }
        guard !Task.isCancelled, coordinator.generation == generation else { return }

        let resolution = WallpaperSyncCoordinator.resolveMusicMatch(outcome: outcome, request: self.request ?? asked)
        if resolution.shouldStop {
            // Cancelled lookup must stop cleanly without entering fallback search.
            return
        }
        if resolution.wasTransientFailure {
            Self.log.info("YouTube Music lookup failed transiently (\(String(describing: outcome))); trying fallback search")
        }
        if let coArtists = resolution.recordingArtists, asked.artist == asked.reportedArtist {
            request.artist = SpotifyTrackArtists.credit(coArtists)
        }
        var excludedForSongSearch = resolution.excludedArtTrackIDs
        if asked.tabVideo != nil, let tabID = asked.tabVideoID {
            excludedForSongSearch.insert(tabID)
        }
        var artistExcludedIDs = resolution.artistExcludedIDs

        coordinator.storeRankedAlternates(resolution.alternateCandidates, forGeneration: generation)
        if !resolution.primaryCandidates.isEmpty {
            if let first = resolution.primaryCandidates.first {
                Self.log.info("YouTube matched \u{201C}\(first.title)\u{201D} for the song (\(resolution.alternateCandidates.count) alternate(s) retained)")
            }
            add(resolution.primaryCandidates, for: asked, generation: generation)
        }

        if resolution.shouldRunFallbackSearch {
            do {
                let results = try await search.search(request.songQuery)
                guard !Task.isCancelled, coordinator.generation == generation else { return }
                var ranked = VideoRanking.songVideos(results, title: request.title, artist: request.artist, duration: length)
                if ranked.isEmpty, let session = VideoRanking.songVideosByLength(results, title: request.title, artist: request.artist, duration: length).first {
                    Self.log.info("The song's video goes by another name: \u{201C}\(session.video.title)\u{201D}")
                    ranked = [session]
                }
                if ranked.isEmpty, asked.isPlayingClip, let length {
                    let exact = VideoRanking.songUploads(results, title: request.title, artist: request.artist, duration: length)
                        .filter { !$0.video.isArtTrack && ($0.video.duration.map { abs($0 - length) <= 4 } ?? false) }
                    if let match = exact.first {
                        Self.log.info("Matched the playing clip by title and length: \u{201C}\(match.video.title)\u{201D}")
                        ranked = [match]
                    }
                }
                let videos = ranked.prefix(3)
                    .filter { !excludedForSongSearch.contains($0.video.id) }
                    .map { WallpaperCandidate.youtube($0.video, kind: .songVideo) }
                artistExcludedIDs.formUnion(ranked.map(\.video.id))
                if let first = videos.first {
                    coordinator.storeRankedAlternates(Array(videos.dropFirst()), forGeneration: generation)
                    add([first], for: asked, generation: generation)
                }
            } catch is CancellationError {
                return
            } catch {
                Self.log.info("Video search for the song failed: \(String(describing: error))")
            }
        }
        guard !Task.isCancelled, coordinator.generation == generation else { return }
        finish(.songVideo, for: asked, generation: generation)
        do {
            let results = try await search.search(asked.artistQuery)
            guard !Task.isCancelled, coordinator.generation == generation else { return }
            let ranked = VideoRanking.artistVideos(results, artist: request.artist, excluding: artistExcludedIDs, songTitle: request.title, limit: 4)
            add(ranked.map { WallpaperCandidate.youtube($0.video, kind: .artistVideo) }, for: asked, generation: generation)
        } catch is CancellationError {
            return
        } catch {
            Self.log.info("Video search for the artist failed: \(String(describing: error))")
        }
        finish(.artistVideo, for: asked, generation: generation)
    }

    private func add(_ candidates: [WallpaperCandidate], for request: WallpaperRequest, generation: UInt64) {
        guard generation == coordinator.generation, !candidates.isEmpty else { return }
        var added: [WallpaperCandidate] = []
        for candidate in candidates where !found.contains(where: { $0.id == candidate.id }) {
            found.append(candidate)
            added.append(candidate)
        }
        guard !added.isEmpty else { return }
        added.forEach(prepareClip)
        refresh()
    }

    // MARK: The song's place in its clip

    /// The video of a candidate that needs pairing/audio alignment with the
    /// playing song (`WallpaperRequest.needsAudioAlignment` ensures replacement
    /// clips still align even when the source is in video mode).
    private func clipVideoID(_ candidate: WallpaperCandidate) -> String? {
        guard clipTiming != nil, candidate.kind == .songVideo, case .youtube(let id) = candidate.media,
              let request, request.needsAudioAlignment(videoID: id),
              let snapshot = nowPlaying.snapshot,
              snapshot.track.source != .demo, AudioCapturePolicy.reactsTo(snapshot),
              !snapshot.track.title.trimmingCharacters(in: .whitespaces).isEmpty,
              !snapshot.track.artist.trimmingCharacters(in: .whitespaces).isEmpty
        else { return nil }
        return id
    }

    /// Called by `NowPlayingServices.onClipBridgeAvailable` when late `.clip`
    /// capability arrives or a verified Search Web App reconnects: uses a
    /// cached map immediately or runs a bounded pairing retry for the rest.
    func clipBridgeBecameAvailable() {
        guard isStarted, let clipTiming, let track = nowPlaying.snapshot?.track else { return }
        let generation = coordinator.generation
        let eligible = found.compactMap { candidate -> (WallpaperCandidate, String)? in
            guard let id = clipVideoID(candidate) else { return nil }
            return (candidate, id)
        }
        guard !eligible.isEmpty else { return }
        var remaining: [(WallpaperCandidate, String)] = []
        for (candidate, videoID) in eligible where clipMaps[candidate.id]?.isVerified != true {
            switch clipTiming.known(track: track, videoID: videoID) {
            case .map(let map):
                applyKnownClip(map, for: candidate, generation: generation)
            case .unknown:
                _ = coordinator.finishPairing(candidateID: candidate.id, generation: generation, outcome: .noPairing)
                clipsToHear.insert(candidate.id)
                clipsHeard.insert(candidate.id)
            case nil:
                remaining.append((candidate, videoID))
            }
        }
        guard !remaining.isEmpty else { return }
        let verified = Set(clipMaps.compactMap { $0.value.isVerified ? $0.key : nil })
        let retryIDs = Set(coordinator.clipBridgeBecameAvailable(candidateIDs: remaining.map(\.0.id), verifiedIDs: verified))
        for (candidate, videoID) in remaining where retryIDs.contains(candidate.id) {
            Self.log.info("Retrying clip pairing after bridge became available")
            startPairing(candidate, videoID: videoID, track: track, isRetry: true)
        }
    }

    /// Applies a verified cached map immediately, cancelling any in-flight
    /// pairing/hearing work that the map supersedes.
    private func applyKnownClip(_ map: SongClipMap, for candidate: WallpaperCandidate, generation: UInt64) {
        guard generation == coordinator.generation else { return }
        pairingTasks.removeValue(forKey: candidate.id)?.cancel()
        clipTasks.removeValue(forKey: candidate.id)?.cancel()
        capturingAudio.remove(candidate.id)
        hearingRetryTasks.removeValue(forKey: candidate.id)?.cancel()
        _ = coordinator.finishPairing(candidateID: candidate.id, generation: generation, outcome: .mapped(map))
        Self.log.info("The song's place in its clip is known\(map.offset.map { " (\(String(format: "%+.1f", $0)) s into it)" } ?? "")")
        clipFound(map, for: candidate, generation: generation)
    }

    /// What is kept about the clip, else the site's own pairing (about a
    /// second, so the clip usually starts in step); hearing is left for
    /// when its player is there (`hearClip`).
    private func prepareClip(_ candidate: WallpaperCandidate) {
        guard let clipTiming, let id = clipVideoID(candidate), clipMaps[candidate.id]?.isVerified != true,
              let track = nowPlaying.snapshot?.track else { return }
        if clipGuesses[candidate.id] == nil || clipGuesses[candidate.id]?.offset == 0 {
            clipGuesses[candidate.id] = SongClip.guess(songDuration: track.duration, videoDuration: candidate.duration)
                ?? SongClipMap(offset: 0, confidence: .pending)
        }
        switch clipTiming.known(track: track, videoID: id) {
        case .map(let map):
            applyKnownClip(map, for: candidate, generation: coordinator.generation)
            return
        case .unknown:
            // Confirmed incompatibility from an earlier full read: do not retry for now.
            clipsToHear.insert(candidate.id)
            clipsHeard.insert(candidate.id)
            return
        case nil:
            break
        }
        guard clipTasks[candidate.id] == nil, !clipsToHear.contains(candidate.id) else { return }
        // Load the site pairing in parallel with the player. A slow
        // browser response must not block a ready audio comparison.
        clipsToHear.insert(candidate.id)
        startPairing(candidate, videoID: id, track: track, isRetry: false)
    }

    private func startPairing(_ candidate: WallpaperCandidate, videoID id: String, track: Track, isRetry: Bool) {
        guard let clipTiming, pairingTasks[candidate.id] == nil, clipMaps[candidate.id]?.isVerified != true,
              coordinator.beginPairing(candidateID: candidate.id, isRetry: isRetry)
        else { return }
        let generation = coordinator.generation
        pairingTasks[candidate.id] = Task { [weak self] in
            let outcome = await clipTiming.askResult(track: track, videoID: id, videoDuration: candidate.duration) {
                guard let self, self.coordinator.generation == generation else { return nil }
                return self.nowPlaying.snapshot?.track
            }
            guard let self, !Task.isCancelled, self.coordinator.generation == generation else { return }
            self.pairingTasks[candidate.id] = nil
            let (accepted, shouldRetryNow) = self.coordinator.finishPairing(
                candidateID: candidate.id, generation: generation, outcome: outcome
            )
            guard accepted else { return }
            switch outcome {
            case .mapped(let map):
                // The site can describe scene cuts that one audio window
                // cannot. Prefer it even when audio alignment is still running.
                self.clipTasks.removeValue(forKey: candidate.id)?.cancel()
                self.capturingAudio.remove(candidate.id)
                self.hearingRetryTasks.removeValue(forKey: candidate.id)?.cancel()
                self.clipFound(map, for: candidate, generation: generation)
                self.refinePairingIfReady(candidate)
            case .noPairing:
                self.refresh()
            case .transient:
                if shouldRetryNow {
                    self.startPairing(candidate, videoID: id, track: track, isRetry: true)
                } else {
                    self.refresh()
                }
            }
        }
    }

    /// Schedule once per live pairing, independently of the reveal gate.
    private func refinePairingIfReady(_ candidate: WallpaperCandidate) {
        let key = candidate.id
        guard let clipTiming, clipTiming.canRefine, refinementTasks[key] == nil,
              coordinator.pairingState[key] == .verified, let map = clipMaps[key],
              let id = clipVideoID(candidate), let media = hearingPlayer(of: candidate),
              screens.values.contains(where: { $0.media[key] === media && $0.ready.contains(key) }) else { return }
        let generation = coordinator.generation
        refinementTasks[key] = Task { [weak self, weak media] in
            guard let media else { return }
            let refined = await clipTiming.refine(map, videoID: id, media: media) { [weak self] in
                guard let self, self.coordinator.generation == generation, self.clipMaps[key] == map,
                      let snapshot = self.nowPlaying.snapshot, self.coordinator.session?.matches(snapshot) == true else { return nil }
                return snapshot
            }
            guard let self, !Task.isCancelled, let refined, self.coordinator.generation == generation,
                  self.clipMaps[key] == map else { return }
            // Preserve the controller's current slew and seek budget.
            self.clipMaps[key] = refined
            self.needsSync = true
            self.refresh()
        }
    }

    /// Whether the clip's player should hold its sound: the site's pairing
    /// is not known (yet), and this Mac can hear.
    private func clipNeedsHearing(_ candidate: WallpaperCandidate) -> Bool {
        guard let clipTiming, clipVideoID(candidate) != nil, clipMaps[candidate.id]?.isVerified != true,
              !clipsHeard.contains(candidate.id)
        else { return false }
        return clipTiming.canHear
    }

    /// Hears the clip through its player on a display, with bounded retry on
    /// transient failures (without requiring player recreation).
    private func hearClip(_ candidate: WallpaperCandidate) {
        guard let clipTiming, let id = clipVideoID(candidate), clipMaps[candidate.id]?.isVerified != true,
              clipTasks[candidate.id] == nil, clipsToHear.contains(candidate.id), !clipsHeard.contains(candidate.id),
              let track = nowPlaying.snapshot?.track, hearingPlayer(of: candidate) != nil
        else { return }
        hearingRetryTasks.removeValue(forKey: candidate.id)?.cancel()
        clipsHeard.insert(candidate.id)
        let generation = coordinator.generation
        clipTasks[candidate.id] = Task { [weak self] in
            let (map, mayRetry) = await clipTiming.hear(
                track: track, videoID: id, videoDuration: candidate.duration,
                snapshot: { [weak self] in
                    guard let self, self.coordinator.generation == generation else { return nil }
                    return self.nowPlaying.snapshot
                },
                player: { [weak self] in
                    guard let self, self.coordinator.generation == generation else { return nil }
                    return self.hearingPlayer(of: candidate)
                },
                capturing: { [weak self] active in
                    guard let self, self.coordinator.generation == generation, !Task.isCancelled else { return }
                    if active { self.capturingAudio.insert(candidate.id) }
                    else { self.capturingAudio.remove(candidate.id) }
                }
            ) { [weak self] likely in
                guard let self, !Task.isCancelled, self.coordinator.generation == generation,
                      self.clipMaps[candidate.id] == nil, self.clipGuesses[candidate.id] != likely
                else { return }
                self.clipGuesses[candidate.id] = likely
                for screen in self.screens.values {
                    if let view = screen.media[candidate.id], view.ownerGeneration == generation {
                        view.resetSync()
                        view.markDiscontinuity()
                    }
                }
                self.needsSync = true
                self.refresh()
            }
            guard let self, !Task.isCancelled, self.coordinator.generation == generation else { return }
            self.clipTasks[candidate.id] = nil
            if let map {
                self.clipFound(map, for: candidate, generation: generation)
            } else if mayRetry {
                self.clipsHeard.remove(candidate.id)
                self.scheduleHearingRetry(for: candidate, generation: generation)
            }
        }
    }

    private func scheduleHearingRetry(for candidate: WallpaperCandidate, generation: UInt64) {
        guard coordinator.generation == generation, clipMaps[candidate.id]?.isVerified != true,
              hearingRetryTasks[candidate.id] == nil,
              let delay = coordinator.nextHearingRetryDelay(candidateID: candidate.id)
        else { return }
        Self.log.info("Scheduling clip hearing retry in \(String(format: "%.1f", delay)) s")
        hearingRetryTasks[candidate.id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, self.coordinator.generation == generation else { return }
            self.hearingRetryTasks[candidate.id] = nil
            guard self.music == .playing, self.clipMaps[candidate.id]?.isVerified != true else { return }
            self.hearClip(candidate)
        }
    }

    private func resumePendingHearing() {
        guard music == .playing else { return }
        for candidate in found where clipsToHear.contains(candidate.id) && !clipsHeard.contains(candidate.id)
            && clipTasks[candidate.id] == nil && hearingRetryTasks[candidate.id] == nil {
            hearClip(candidate)
        }
    }

    /// The clip's player that holds its sound, on whichever display has one.
    private func hearingPlayer(of candidate: WallpaperCandidate) -> YouTubeMediaView? {
        let generation = coordinator.generation
        return screens.values
            .compactMap { $0.media[candidate.id] as? YouTubeMediaView }
            .first { $0.ownerGeneration == generation && $0.hearsSound && !$0.hasFailed && $0.isLoaded }
    }

    /// The clip follows the song from here on, at the song's place in it.
    private func clipFound(_ map: SongClipMap, for candidate: WallpaperCandidate, generation: UInt64) {
        guard generation == coordinator.generation else { return }
        clipMaps[candidate.id] = map
        hearingRetryTasks.removeValue(forKey: candidate.id)?.cancel()
        for screen in screens.values {
            guard let view = screen.media[candidate.id], view.ownerGeneration == generation else { continue }
            view.setLoops(syncMode(of: candidate) != .followsSong)
            view.resetSync()
            view.markDiscontinuity()
            primeTasks.removeValue(forKey: "\(screen.id)|\(candidate.id)")?.cancel()
            if let youtube = view as? YouTubeMediaView, !youtube.isReady {
                // The player is still booting with the pre-map start: queue a
                // seek to the verified place so it does not buffer from zero.
                youtube.seek(to: startPosition(lead: 0, duration: candidate.duration, in: candidate))
            }
        }
        needsSync = true
        refresh()
    }

    private func finish(_ kind: WallpaperCandidate.Kind, for request: WallpaperRequest, generation: UInt64) {
        guard generation == coordinator.generation, pending.remove(kind) != nil else { return }
        if pending.isEmpty {
            let videos = found.filter { $0.kind.isVideo }.count
            Self.log.info("Wallpaper lookups done: \(videos) video\(videos == 1 ? "" : "s") for the playing song")
        }
        refresh()
    }

    /// Whether YouTube allows the video in an embedded player (asked per
    /// session, strictly bound to its originating generation; a previously
    /// rejected ID never bypasses validation on replay).
    private func checkEmbedding(_ candidate: WallpaperCandidate) {
        let generation = coordinator.generation
        guard case .youtube(let id) = candidate.media, let search = lookups.videos else {
            _ = coordinator.finishEmbedCheck(candidateID: candidate.id, generation: generation, status: .embeddable, titleMismatch: false)
            return
        }
        guard coordinator.beginEmbedCheck(candidateID: candidate.id) else {
            if coordinator.unembeddableIDs.contains(candidate.id),
               let alternate = coordinator.popNextAlternate(), let asked = request {
                add([alternate], for: asked, generation: generation)
            }
            return
        }
        embedTasks[candidate.id] = Task { [weak self] in
            let info = await search.embedInfo(of: id)
            guard let self, !Task.isCancelled, self.coordinator.generation == generation else { return }
            self.embedTasks[candidate.id] = nil
            let asked = self.request
            let titleMismatch: Bool
            if candidate.kind == .songVideo, let asked, !asked.isPlayingClip,
               asked.tabVideo?.id != candidate.id,
               self.lookups.store.pick(forSong: asked.songKey) != candidate.id,
               let realTitle = info?.title {
                titleMismatch = YouTubeMusicMatcher.isNotTheVideo(realTitle, songTitle: asked.title)
            } else {
                titleMismatch = false
            }
            let decision = self.coordinator.finishEmbedCheck(
                candidateID: candidate.id, generation: generation, status: info?.status, titleMismatch: titleMismatch
            )
            switch decision {
            case .ignored:
                return
            case .allowed:
                break
            case .rejected(let alternate):
                if let status = info?.status, status != .embeddable {
                    Self.log.info("A wallpaper video does not allow embedding (\(status.rawValue)); trying the next")
                } else if let realTitle = info?.title, titleMismatch {
                    Self.log.info("A wallpaper candidate is not a music video (\u{201C}\(realTitle)\u{201D}); skipping")
                }
                if let alternate, let asked {
                    self.add([alternate], for: asked, generation: generation)
                    return
                }
            }
            self.refresh()
        }
    }

    // MARK: Choosing

    private var powerPlan: WallpaperPowerPlan {
        WallpaperPowerPolicy.plan(LightFrameInputs(
            lighterOnBattery: settings.general.lighterOnBattery,
            isOnBattery: power.isOnBattery, isLowPowerMode: power.isLowPowerMode, isThermallyConstrained: power.isThermallyConstrained
        ))
    }

    private var userCandidates: [WallpaperCandidate] {
        settings.wallpaper.savedVideos.compactMap(WallpaperCandidate.user)
    }

    private func updateWanted(plan: WallpaperPowerPlan, now: Date) {
        let wallpaper = settings.wallpaper
        // When the player itself is playing a music video / clip, always prefer
        // showing that clip over the album's motion artwork.
        let preference: WallpaperSourcePreference = request?.isPlayingClip == true ? .musicVideo : wallpaper.preferredSource
        var ordered = WallpaperSelection.ordered(found + userCandidates, preference: preference)
        let pinned = wallpaper.selectedVideoID.map { "user:\($0)" }
        var pick = request.flatMap { lookups.store.pick(forSong: $0.songKey) }
        if pick == nil, let forcedKind { pick = ordered.first { $0.kind == forcedKind }?.id }
        let waited = now.timeIntervalSince(lookupStarted) >= WallpaperSelection.patience
        var choice = request == nil && pinned == nil ? nil : WallpaperSelection.choose(
            ordered, preference: preference, pinned: pinned, pick: pick, failed: coordinator.failed,
            pending: pending, waited: waited, allowsVideo: plan.allowsVideo
        )
        // A YouTube video is asked about embedding before it loads.
        var gated: WallpaperCandidate?
        for _ in 0..<4 {
            guard let candidate = choice, candidate.isEmbedded, !coordinator.canSkipEmbedCheck(candidateID: candidate.id) else {
                break
            }
            if coordinator.unembeddableIDs.contains(candidate.id) {
                _ = coordinator.beginEmbedCheck(candidateID: candidate.id)
                if let alternate = coordinator.popNextAlternate(), !found.contains(where: { $0.id == alternate.id }) {
                    found.append(alternate)
                    prepareClip(alternate)
                    ordered = WallpaperSelection.ordered(found + userCandidates, preference: preference)
                }
                choice = WallpaperSelection.choose(
                    ordered, preference: preference, pinned: pinned, pick: pick, failed: coordinator.failed,
                    pending: pending, waited: waited, allowsVideo: plan.allowsVideo
                )
                continue
            }
            checkEmbedding(candidate)
            gated = candidate
            choice = nil
            break
        }

        // Respect `.pending` / `needsDelayedReveal`: keep unverified large-offset
        // clips hidden behind artwork while preloading and aligning in background.
        let target: (visible: WallpaperCandidate?, preload: WallpaperCandidate?, wakeAt: Date?)
        if let choice {
            let isManual = pick == choice.id || pinned == choice.id
            let aligning = pairingTasks[choice.id] != nil || clipTasks[choice.id] != nil || clipNeedsHearing(choice)
            let estimate = clipGuesses[choice.id]
            let guess = estimate.flatMap { _ in SongClip.guess(songDuration: request?.duration ?? 0, videoDuration: choice.duration) }
            target = coordinator.presentationTarget(
                choice: choice, ordered: ordered, allowsVideo: plan.allowsVideo,
                map: clipMaps[choice.id] ?? estimate, guess: guess,
                isManualPick: (isManual && !aligning) || !wallpaper.followSong, now: now,
                provisionalDeadline: aligning ? WallpaperSyncCoordinator.provisionalGrace : 0
            )
        } else {
            target = (nil, nil, nil)
        }

        if target.visible?.id != wanted?.id, let visible = target.visible {
            Self.log.info("Wallpaper: \(visible.kind.rawValue)\(visible.title.isEmpty ? "" : " \u{201C}\(visible.title)\u{201D}")")
        }
        wanted = target.visible
        preloadCandidate = target.preload
        delayedRevealWakeAt = target.wakeAt
        chosenID = gated?.id ?? target.visible?.id
        if offer != ordered { offer = ordered }
        let videos = ordered.contains { $0.kind.isVideo && $0.kind != .userVideo }
        let nextPhase: PickerPhase
        if request == nil {
            // No song: only the user's own videos can be chosen.
            nextPhase = pinned == nil ? .idle : .ready
        } else if !pending.isEmpty, !videos {
            nextPhase = .looking
        } else if !videos, pending.isEmpty, wallpaper.useMusicVideos, lookups.videos != nil {
            nextPhase = .nothingFound
        } else {
            nextPhase = .ready
        }
        if phase != nextPhase { phase = nextPhase }
    }

    private func candidate(_ id: String) -> WallpaperCandidate? {
        offer.first { $0.id == id }
            ?? (wanted?.id == id ? wanted : nil)
            ?? (preloadCandidate?.id == id ? preloadCandidate : nil)
    }

    // MARK: Screens

    private func rebuildScreens() {
        var seen: Set<String> = []
        for nsScreen in NSScreen.screens {
            guard let id = DisplayIdentity.stableID(of: nsScreen), let displayID = DisplayIdentity.displayID(of: nsScreen) else { continue }
            seen.insert(id)
            let usable = Self.quartzRect(of: nsScreen.visibleFrame)
            // A hidden menu bar still slides in with its strip.
            let menuBar = max(nsScreen.frame.maxY - nsScreen.visibleFrame.maxY, nsScreen.safeAreaInsets.top, NSStatusBar.system.thickness)
            let stripHeight = min(nsScreen.frame.height, menuBar + WallpaperMenuBarWindow.reachBelowMenuBar)
            if let existing = screens[id] {
                existing.menuBarStripHeight = stripHeight
                existing.move(to: nsScreen.frame)
                existing.usableArea = usable
                continue
            }
            let screen = WallpaperScreen(id: id, displayID: displayID, frame: nsScreen.frame)
            screen.usableArea = usable
            screen.menuBarStripHeight = stripHeight
            screen.occlusion = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: screen.window, queue: .main
            ) { [weak self, weak screen] _ in
                MainActor.assumeIsolated {
                    guard let self, let screen else { return }
                    let covered = screen.window.isVisible && !screen.window.occlusionState.contains(.visible)
                    guard covered != screen.isOccluded else { return }
                    screen.isOccluded = covered
                    self.refresh()
                }
            }
            screens[id] = screen
        }
        for (id, screen) in screens where !seen.contains(id) {
            for candidateID in screen.media.keys {
                primeTasks.removeValue(forKey: "\(id)|\(candidateID)")?.cancel()
            }
            screen.close()
            screens[id] = nil
        }
        lastLook = nil
        refresh()
    }

    private var mainAspectRatio: Double {
        let main = NSScreen.screens.first?.frame.size ?? CGSize(width: 16, height: 10)
        return main.height > 0 ? Double(main.width / main.height) : 1.6
    }

    private func isEnabled(on screen: WallpaperScreen) -> Bool {
        settings.wallpaper.isEnabled(onDisplay: screen.id)
    }

    private func isVisible(_ screen: WallpaperScreen) -> Bool {
        // Only a dark or locked screen stops the wallpaper. It used to
        // pause under app windows and full-screen apps too, and coming
        // back showed a video that jumped to catch up with the song; it
        // now runs on whatever is in front of it.
        return !(screensAsleep || sessionLocked)
    }

    /// AppKit's coordinates (bottom-left origin) → CoreGraphics' (top-left).
    private static func quartzRect(of rect: CGRect) -> CGRect {
        let height = NSScreen.screens.first?.frame.height ?? rect.maxY
        return CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
    }

    /// Which displays other apps' windows cover (bounds, owners and levels
    /// only: no window contents, no permission).
    private func readCoverage() {
        guard !Self.drawsWhenCovered else { return }
        let me = ProcessInfo.processInfo.processIdentifier
        let windows = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [])
            .compactMap { info -> CGRect? in
                guard (info[kCGWindowLayer as String] as? Int) == 0,
                      (info[kCGWindowOwnerPID as String] as? Int32) != me,
                      (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.5,
                      let raw = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: raw)
                else { return nil }
                return bounds
            }
        let covered = Set(screens.values.filter { WallpaperCoverage.isHidden($0.usableArea, by: windows) }.map(\.displayID))
        guard covered != coveredDisplays else { return }
        coveredDisplays = covered
        Self.log.info("Desktop covered by app windows on \(covered.count) display(s)")
        // A video that stood still while covered catches up at once.
        needsSync = true
        refresh()
    }

    /// App windows no longer pause the wallpaper (see `isVisible`), so
    /// nothing watches how much of the desktop they cover.
    private func updateCoverageWatch() {
        coverageTimer?.invalidate()
        coverageTimer = nil
        if !coveredDisplays.isEmpty { coveredDisplays = [] }
    }

    // MARK: Applying

    private func refresh() {
        guard isStarted else { return }
        let now = Date()
        let plan = powerPlan
        updateWanted(plan: plan, now: now)
        applyLook()
        let wallpaper = settings.wallpaper
        var nextWake: Date? = delayedRevealWakeAt
        let generation = coordinator.generation
        // Outgoing views may crossfade, but a reused ID must get fresh
        // callbacks, decoder state and readiness in the new generation.
        let requested = Set([wanted?.id, preloadCandidate?.id, WallpaperCandidate.artwork.id].compactMap { $0 })
        for screen in screens.values {
            for id in requested {
                guard let stale = screen.media[id], stale.ownerGeneration != generation else { continue }
                if screen.stage.front == id || screen.stage.back == id {
                    screen.stage = WallpaperStage()
                    screen.front = nil
                }
                stale.tearDown()
                stale.removeFromSuperview()
                screen.media[id] = nil
                screen.ready.remove(id)
                if let player = players[id], player.users <= 0 {
                    player.tearDown()
                    players[id] = nil
                }
            }
        }
        for screen in screens.values {
            let follows = wanted.map {
                $0.isEmbedded && syncMode(of: $0) == .followsSong
            } ?? false
            let artwork = offer.first { $0.kind == .artwork && !coordinator.failed.contains($0.id) }
            var canPrime = true
            if follows, let wanted,
               let snapshot = nowPlaying.snapshot, snapshot.isPositionKnown, music == .playing {
                let id = wanted.id
                let song = VideoSync.audibleSong(snapshot, at: now, delay: audibleDelay())
                let youtubeDuration = (screen.media[id] as? YouTubeMediaView)?.duration
                let gap = inactiveVideoWindow(for: wanted, videoDuration: youtubeDuration, song: song)
                if gap.inactive {
                    canPrime = false
                    if screen.ready.remove(id) != nil {
                        screen.media[id]?.resetSync()
                    }
                    primeTasks.removeValue(forKey: "\(screen.id)|\(id)")?.cancel()
                    if let next = gap.wakeSong, snapshot.playbackRate > 0 {
                        let at = now.addingTimeInterval((next - song) / snapshot.playbackRate)
                        nextWake = min(nextWake ?? at, at)
                    }
                }
            }
            let inputs = WallpaperStage.Inputs(
                isEnabled: isEnabled(on: screen), music: music, returnsOnPause: wallpaper.returnsOnPause, wanted: wanted?.id,
                ready: screen.ready, isVisible: isVisible(screen), crossfade: wallpaper.crossfadeDuration
            )
            let stagePlan = follows
                ? screen.stage.updateFollowingVideo(inputs, artworkID: artwork?.id, now: now)
                : screen.stage.update(inputs, now: now)
            apply(stagePlan, to: screen, power: plan, now: now)
            if let at = stagePlan.wakeAt { nextWake = min(nextWake ?? at, at) }
            // A clip that loaded while hidden behind artwork reveals as soon as
            // its verified map arrives or the delayed-reveal deadline expires.
            if let wanted, preloadCandidate?.id != wanted.id,
               let youtube = screen.media[wanted.id] as? YouTubeMediaView,
               youtube.isReady, !screen.ready.contains(wanted.id),
               youtube.ownerGeneration == generation {
                if syncMode(of: youtube.candidate) == .followsSong {
                    guard canPrime, music == .playing, inputs.isEnabled, inputs.isVisible else { continue }
                    let key = "\(screen.id)|\(wanted.id)"
                    if primeTasks[key] == nil {
                        primeAndShow(youtube, candidateID: wanted.id, on: screen, generation: generation)
                    }
                } else {
                    showReadyMedia(wanted.id, on: screen, generation: generation)
                }
            }
        }
        for (id, player) in players where player.users <= 0 {
            player.tearDown()
            players[id] = nil
        }
        if let preload = preloadCandidate, pairingTasks[preload.id] != nil, clipMaps[preload.id] == nil,
           let started = coordinator.delayedRevealStarted[preload.id] {
            let cap = started.addingTimeInterval(Self.preloadBootGrace)
            if now < cap { nextWake = min(nextWake ?? cap, cap) }
        }
        schedule(nextWake)
        updateSync()
        updateCoverageWatch()
        updateStatus(plan: plan)
        let shown = screens.values.compactMap { $0.stage.isShowing ? $0.front : nil }.first
        let current = request == nil && settings.wallpaper.selectedVideoID == nil ? nil : (chosenID ?? shown)
        if currentID != current { currentID = current }
    }

    private func applyLook() {
        let look = (settings.wallpaper.dimming, settings.wallpaper.blur)
        guard lastLook.map({ $0 != look }) ?? true else { return }
        lastLook = look
        for screen in screens.values {
            screen.window.content.setLook(dimming: look.0, blur: look.1)
        }
    }

    private func apply(_ plan: WallpaperStage.Plan, to screen: WallpaperScreen, power: WallpaperPowerPlan, now: Date) {
        let fade = plan.fade
        let preloadID = (isEnabled(on: screen) && isVisible(screen) && (music == .playing || plan.isUp)) ? preloadCandidate?.id : nil
        let keep = preloadID.map { plan.keep.union([$0]) } ?? plan.keep
        let windowUp = plan.isUp || preloadID != nil
        // Let go of what is no longer needed.
        for (id, view) in screen.media where !keep.contains(id) {
            primeTasks.removeValue(forKey: "\(screen.id)|\(id)")?.cancel()
            view.tearDown()
            view.removeFromSuperview()
            screen.media[id] = nil
            screen.ready.remove(id)
            if screen.front == id { screen.front = nil }
        }
        // Create what is wanted (and any hidden delayed-reveal preload).
        for id in keep where screen.media[id] == nil {
            guard let candidate = candidate(id), !coordinator.failed.contains(id) else { continue }
            // Wait briefly for pairing so a verified map chooses the player's
            // start position instead of booting it at the pre-map guess.
            if id == preloadID, pairingTasks[id] != nil, clipMaps[id] == nil,
               let started = coordinator.delayedRevealStarted[id],
               now.timeIntervalSince(started) < Self.preloadBootGrace {
                continue
            }
            guard let view = makeMedia(candidate, on: screen, power: power) else {
                _ = coordinator.markFailed(candidateID: id, isSongVideo: candidate.kind == .songVideo, everyEmbedded: false, offer: offer)
                continue
            }
            view.alphaValue = 0
            screen.media[id] = view
            screen.window.content.host(view)
        }
        if windowUp, !screen.window.isVisible {
            screen.window.alphaValue = 1
            screen.window.orderFrontRegardless()
            if plan.isUp { screen.showMenuBarStrip() }
        }
        screen.window.content.setOpacity(plan.opacity, duration: fade)
        // The strip behind the menu bar follows every change of picture.
        if plan.isUp { screen.showMenuBarStrip(retries: 0) }
        // The front one on top: at once for the first picture (the whole
        // layer fades in), crossfading over the one before otherwise.
        if let front = plan.front, let view = screen.media[front] {
            if screen.front != front {
                let crossfades = screen.front != nil && plan.back != nil
                let backPresentation = plan.back.flatMap { screen.media[$0]?.layer?.presentation()?.opacity }
                screen.window.content.bringToFront(view)
                if crossfades {
                    let startAlpha: CGFloat
                    if let backPresentation, backPresentation < 0.99, view is CoverMotionView {
                        startAlpha = CGFloat(max(0, min(1, 1 - backPresentation)))
                    } else {
                        startAlpha = 0
                    }
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = 0
                        view.animator().alphaValue = startAlpha
                    }
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = fade
                        context.allowsImplicitAnimation = true
                        view.animator().alphaValue = 1
                    }
                } else {
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = 0
                        view.animator().alphaValue = 1
                    }
                }
                screen.front = front
            }
        } else {
            screen.front = nil
        }
        for (id, view) in screen.media where id != plan.front && id != plan.back {
            // Keep hidden priming YouTube views composited at or above the
            // 8-bit alpha floor so WebKit does not throttle frames before reveal.
            view.alphaValue = (view is YouTubeMediaView && music == .playing && (id == wanted?.id || id == preloadID)) ? 0.01 : 0
        }
        if let back = plan.back, let backView = screen.media[back] {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                backView.animator().alphaValue = 1
            }
        }
        let shouldPlay = (plan.playback == .play) || (preloadID != nil && isVisible(screen) && music == .playing && isEnabled(on: screen))
        for view in screen.media.values {
            view.apply(power)
            view.setLoops(syncMode(of: view.candidate) != .followsSong)
            if !shouldPlay || view.candidate.id != wanted?.id {
                primeTasks.removeValue(forKey: "\(screen.id)|\(view.candidate.id)")?.cancel()
            }
            let hiddenCover = view is CoverMotionView && view.candidate.id != plan.front && view.candidate.id != plan.back
            view.setPlaying(shouldPlay && !hiddenCover)
        }
        if !windowUp, screen.window.isVisible {
            screen.menuBarStrip.hide()
            screen.window.orderOut(nil)
        }
    }

    private func makeMedia(_ candidate: WallpaperCandidate, on screen: WallpaperScreen, power: WallpaperPowerPlan) -> WallpaperMediaView? {
        let frame = NSRect(origin: .zero, size: screen.frame.size)
        let follows = syncMode(of: candidate) == .followsSong
        let generation = coordinator.generation
        let view: WallpaperMediaView
        switch candidate.media {
        case .youtube(let id):
            let start = follows ? startPosition(lead: 0, duration: candidate.duration, in: candidate) : 0
            view = YouTubeMediaView(
                candidate: candidate, videoID: id, start: start, loops: !follows, plan: power, frame: frame,
                hearsSound: clipNeedsHearing(candidate)
                    || (coordinator.pairingState[candidate.id] == .verified && clipTiming?.canRefine == true)
            )
        case .stream(let url), .file(let url):
            let shared = players[candidate.id] ?? {
                let made = SharedVideoPlayer(candidate: candidate, url: url, plan: power, loops: !follows)
                made.onFailure = { [weak self] failure in self?.mediaFailed(candidate.id, failure, generation: generation) }
                players[candidate.id] = made
                if follows { made.seek(to: startPosition(lead: 0.3, duration: candidate.duration, in: candidate)) }
                return made
            }()
            shared.loops = !follows
            view = VideoPlayerMediaView(candidate: candidate, shared: shared, frame: frame)
        case .artwork:
            let cover = CoverMotionView(candidate: candidate, plan: power, frame: frame)
            feedCover(cover)
            view = cover
        case .generated(let look):
            let palette = nowPlaying.artwork?.palette ?? demoSong?.palette ?? .neutral
            let generated = GeneratedMotionView(candidate: candidate, look: look, colors: WallpaperDemo.colors(look: look, palette: palette), plan: power, frame: frame)
            if follows { generated.seek(to: startPosition(lead: 0, duration: candidate.duration, in: candidate)) }
            view = generated
        }
        view.ownerGeneration = generation
        view.setLoops(!follows)
        if follows { Self.log.info("The song's video follows the song (\(candidate.media.kindName))") }
        let id = candidate.id
        let screenID = screen.id
        view.onReady = { [weak self] in self?.mediaReady(id, on: screenID, generation: generation) }
        view.onFailure = { [weak self] failure in self?.mediaFailed(id, failure, generation: generation) }
        return view
    }

    private func mediaReady(_ id: String, on screenID: String, generation: UInt64) {
        guard generation == coordinator.generation,
              let screen = screens[screenID], let view = screen.media[id],
              view.ownerGeneration == generation
        else { return }
        if view is YouTubeMediaView {
            // Start matching on the first playable frame, without polling
            // for a player that was previously still loading.
            hearClip(view.candidate)
            // Keep unverified `.pending` clips hidden behind artwork until a
            // verified map arrives or the bounded deadline expires.
            if preloadCandidate?.id == id {
                return
            }
            if syncMode(of: view.candidate) == .followsSong {
                // Use the same cover, cut and visibility gates as a re-sync.
                refresh()
                return
            }
        }
        showReadyMedia(id, on: screen, generation: generation)
    }

    private func primeAndShow(_ youtube: YouTubeMediaView, candidateID id: String, on screen: WallpaperScreen, generation: UInt64) {
        let key = "\(screen.id)|\(id)"
        // A missing song clock is not a decoder failure. The next snapshot
        // calls refresh again when the browser has a reliable position.
        guard primeTasks[key] == nil, screen.stage.canPrime(id),
              nowPlaying.snapshot?.isPositionKnown == true else { return }
        primeTasks[key] = Task { [weak self, weak screen, weak youtube] in
            guard let self, let screen, let youtube else { return }
            defer {
                if !Task.isCancelled { self.primeTasks[key] = nil }
            }
            @MainActor func current() -> Bool {
                !Task.isCancelled && self.coordinator.generation == generation
                    && youtube.ownerGeneration == generation && self.screens[screen.id] === screen
                    && screen.media[id] === youtube && self.music == .playing && self.wanted?.id == id
                    && screen.stage.canPrime(id) && !screen.ready.contains(id)
                    && self.preloadCandidate?.id != id && self.isVisible(screen) && self.isEnabled(on: screen)
                    && self.syncMode(of: youtube.candidate) == .followsSong
            }
            for attempt in 0..<3 {
                guard current() else { return }
                let outcome = await youtube.primeClock(canSeek: {
                    !youtube.hearsSound || !self.capturingAudio.contains(id)
                }) {
                    guard current(), let snapshot = self.nowPlaying.snapshot, snapshot.isPositionKnown,
                          self.coordinator.session?.matches(snapshot) == true else { return nil }
                    let song = VideoSync.audibleSong(snapshot, at: Date(), delay: self.audibleDelay())
                    return (self.wantedPosition(in: youtube.candidate, song: song),
                            snapshot.playbackRate, VideoSync.clockSource(for: snapshot))
                }
                guard current() else { return }
                switch outcome {
                case .locked:
                    if youtube.consumeDiscontinuity() { continue }
                    self.showReadyMedia(id, on: screen, generation: generation)
                    return
                case .cancelled:
                    return
                case .unavailable, .retryable:
                    if attempt < 2 {
                        if outcome == .retryable {
                            await youtube.waitForSeekSettle(timeout: 0.9)
                            try? await Task.sleep(for: .milliseconds(550))
                        } else {
                            try? await Task.sleep(for: .milliseconds(200))
                        }
                    }
                }
            }
            if current(), self.nowPlaying.snapshot?.isPositionKnown == true {
                self.mediaFailed(id, .thisVideo("could not verify advancing video frames in sync"), generation: generation)
            }
        }
    }

    private func showReadyMedia(_ id: String, on screen: WallpaperScreen, generation: UInt64) {
        guard generation == coordinator.generation, screen.media[id]?.ownerGeneration == generation else { return }
        screen.ready.insert(id)
        if let candidate = screen.media[id]?.candidate { refinePairingIfReady(candidate) }
        if syncMode(of: candidate(id)) == .followsSong { needsSync = true }
        refresh()
    }

    private func mediaFailed(_ id: String, _ failure: WallpaperMediaFailure, generation: UInt64) {
        guard generation == coordinator.generation || id.hasPrefix("user:") else { return }
        Self.log.info("A wallpaper candidate failed (\(id.split(separator: ":").first ?? "?")): \(failure.detail)")
        let everyEmbedded: Bool
        if case .everyVideo = failure, id.hasPrefix("youtube:") {
            everyEmbedded = true
        } else {
            everyEmbedded = false
        }
        let isSongVideo = candidate(id)?.kind == .songVideo
        if let alternate = coordinator.markFailed(
            candidateID: id, isSongVideo: isSongVideo, everyEmbedded: everyEmbedded, offer: offer
        ), let asked = request {
            Self.log.info("Promoting ranked alternate official video \u{201C}\(alternate.title)\u{201D}")
            add([alternate], for: asked, generation: generation)
            return
        }
        refresh()
    }

    // MARK: Following the song

    private func syncMode(of candidate: WallpaperCandidate?) -> VideoSyncMode {
        guard let candidate, nowPlaying.snapshot != nil else { return .loops }
        // A clip whose place in the song is known follows it whatever its
        // length (an intro, a scene in between).
        if clipMaps[candidate.id] ?? clipGuesses[candidate.id] != nil, candidate.kind == .songVideo, settings.wallpaper.followSong { return .followsSong }
        return VideoSync.mode(
            isSongVideo: candidate.kind == .songVideo, syncEnabled: settings.wallpaper.followSong,
            songDuration: request?.duration ?? nowPlaying.snapshot?.track.duration, videoDuration: candidate.duration
        )
    }

    private func startPosition(lead: TimeInterval, duration: TimeInterval?, in candidate: WallpaperCandidate) -> TimeInterval {
        guard let snapshot = nowPlaying.snapshot, snapshot.isPositionKnown else { return 0 }
        return VideoSync.startPosition(songPosition: wantedPosition(in: candidate, song: VideoSync.audibleSong(snapshot, at: Date(), delay: audibleDelay())), lead: lead, videoDuration: duration)
    }

    /// Where the candidate's video is when the song is at `song`.
    private func wantedPosition(in candidate: WallpaperCandidate, song: TimeInterval) -> TimeInterval {
        (clipMaps[candidate.id] ?? clipGuesses[candidate.id])?.videoPosition(song: song) ?? song
    }

    /// Whether the video has no moving picture at `song` (omitted intro, cut
    /// interlude, past `sharedEndSong`, or past the video's own end).
    private func inactiveVideoWindow(
        for candidate: WallpaperCandidate, videoDuration: TimeInterval?, song: TimeInterval
    ) -> (inactive: Bool, wakeSong: TimeInterval?) {
        let map = clipMaps[candidate.id] ?? clipGuesses[candidate.id]
        if let map {
            let next = map.nextMovingSongPosition(at: song)
            if next != song { return (true, next) }
        }
        if let duration = videoDuration ?? candidate.duration, duration > 1 {
            let position = map?.videoPosition(song: song) ?? song
            if position >= duration - 0.5 { return (true, nil) }
        }
        return (false, nil)
    }

    /// While a following video shows and the song plays, compare the two
    /// more frequently for the direct YouTube media clock.
    private func updateSync() {
        let generation = coordinator.generation
        let followers = screens.values.compactMap { screen -> WallpaperMediaView? in
            guard isVisible(screen), let front = screen.front, front == wanted?.id, screen.ready.contains(front), let view = screen.media[front],
                  view.ownerGeneration == generation, syncMode(of: view.candidate) == .followsSong else { return nil }
            return view
        }
        let active = !followers.isEmpty && music == .playing
        let interval = followers.contains { $0 is YouTubeMediaView } ? VideoSync.clockInterval : VideoSync.checkInterval
        if !active || syncTimer?.timeInterval != interval {
            syncTimer?.invalidate()
            syncTimer = nil
        }
        if active, syncTimer == nil {
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncFollowingVideos() }
            }
            timer.tolerance = interval * 0.1
            RunLoop.main.add(timer, forMode: .common)
            syncTimer = timer
            needsSync = true
        }
        if active, needsSync {
            needsSync = false
            syncFollowingVideos()
        }
    }

    private func syncFollowingVideos() {
        guard music == .playing, let session = coordinator.session,
              let liveSnapshot = nowPlaying.snapshot, session.matches(liveSnapshot)
        else { return }
        let generation = coordinator.generation
        for screen in screens.values {
            guard isVisible(screen), let front = screen.front, front == wanted?.id, screen.ready.contains(front), let view = screen.media[front],
                  view.ownerGeneration == generation, syncMode(of: view.candidate) == .followsSong
            else { continue }
            view.syncGeneration &+= 1
            let syncGuard = WallpaperSyncCoordinator.SyncGuard(
                session: session, candidateID: front,
                viewOwnerGeneration: view.ownerGeneration, syncGeneration: view.syncGeneration
            )
            view.position { [weak self, weak view, weak screen] time, length in
                guard let self, let view, let screen, screen.media[front] === view,
                      self.isVisible(screen), self.syncMode(of: view.candidate) == .followsSong,
                      syncGuard.isValid(
                          liveGeneration: self.coordinator.generation,
                          liveSession: self.coordinator.session,
                          liveSnapshot: self.nowPlaying.snapshot,
                          liveWantedID: self.wanted?.id,
                          liveFrontID: screen.front,
                          liveViewOwnerGeneration: view.ownerGeneration,
                          liveSyncGeneration: view.syncGeneration,
                          isPlaying: self.music == .playing
                      ),
                      let snapshot = self.nowPlaying.snapshot
                else { return }

                let now = Date()
                let youtube = view as? YouTubeMediaView
                // A seek invalidates the held MSE run. Whisper transcription
                // and caption waiting do not own the audio capture window.
                if youtube?.hearsSound == true, self.capturingAudio.contains(front),
                   self.clipMaps[front]?.isVerified != true { return }
                let precise = youtube?.sampledRate != nil
                let clockSource = VideoSync.clockSource(for: snapshot)

                guard snapshot.isPositionKnown else {
                    // Never issue seeks when the song's position is unknown.
                    if let youtube, precise {
                        youtube.follow(
                            time: time, target: nil, duration: length ?? view.candidate.duration,
                            rate: snapshot.playbackRate, now: now, source: clockSource,
                            buffering: youtube.isBuffering, discontinuity: false
                        )
                    }
                    return
                }
                let song = VideoSync.audibleSong(snapshot, at: now, delay: self.audibleDelay())
                let map = self.clipMaps[front] ?? self.clipGuesses[front]
                if let map, map.segments.count > 1 {
                    let segmentIndex = map.segments.lastIndex { $0.song <= song } ?? 0
                    if let previous = view.lastSegmentIndex, previous != segmentIndex {
                        view.markDiscontinuity()
                    }
                    view.lastSegmentIndex = segmentIndex
                }
                let wanted = map?.videoPosition(song: song) ?? song
                let duration = length ?? view.candidate.duration
                if let youtube {
                    // The visible decoder may change speed, never position.
                    // Reuse it under the cover once the fade has completed.
                    var cover = self.inactiveVideoWindow(for: view.candidate, videoDuration: duration, song: song).inactive
                    if !cover {
                        cover = youtube.needsCover(
                            time: time, target: wanted, rate: snapshot.playbackRate, source: clockSource, now: now
                        )
                    }
                    if !cover, let time, time.isFinite {
                        if precise {
                            let command = youtube.follow(
                                time: time, target: wanted, duration: duration,
                                rate: snapshot.playbackRate, now: now,
                                source: clockSource, buffering: youtube.isBuffering,
                                discontinuity: view.consumeDiscontinuity()
                            )
                            if case .seek = command { cover = true }
                        } else {
                            cover = abs(time - wanted) >= VideoSync.seekThreshold
                        }
                    }
                    if cover {
                        screen.ready.remove(front)
                        youtube.resetSync()
                        self.refresh()
                    }
                    return
                }
                guard let time, time.isFinite else { return }
                let error = time - wanted
                let ended = map?.sharedEndSong.map { song >= $0 } ?? false
                let stalled = view.motion.stalled(at: wanted, now: now)
                if ended || stalled {
                    if !view.isHeld {
                        view.isHeld = true
                        view.awaitsLanding = false
                        view.hold(true)
                        if abs(error) > VideoSync.mappedTolerance {
                            view.seek(to: wanted)
                        }
                    }
                    return
                }
                if view.isHeld {
                    view.isHeld = false
                    view.hold(false)
                    view.resetSync()
                    view.markDiscontinuity()
                }
                if let last = view.lastJump, now.timeIntervalSince(last) < VideoSync.settleTime { return }
                if view.awaitsLanding {
                    view.awaitsLanding = false
                    view.learnedLead = VideoSync.adjustedLead(view.learnedLead, error: error)
                }
                guard let target = VideoSync.correction(
                    songPosition: wanted, videoPosition: time, videoDuration: duration,
                    tolerance: self.clipMaps[front] != nil ? VideoSync.mappedTolerance : VideoSync.driftTolerance,
                    lead: view.learnedLead
                ) else { return }
                view.lastJump = now
                view.awaitsLanding = true
                Self.log.info("Video drift \(String(format: "%+.3f", error)) s, seeking to \(String(format: "%.3f", target)) s")
                view.seek(to: target)
            }
        }
    }

    // MARK: Timers and status

    private func schedule(_ date: Date?) {
        guard date != wakeAt else { return }
        wake?.cancel()
        wakeAt = date
        guard let date else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.wakeAt = nil
            self?.refresh()
        }
        wake = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.01, date.timeIntervalSinceNow), execute: work)
    }

    private func updateStatus(plan: WallpaperPowerPlan) {
        let next: Status
        let shown = screens.values.compactMap { $0.stage.isShowing ? $0.front : nil }.first
        if !settings.wallpaper.enabled {
            next = .off
        } else if let shown, let candidate = candidate(shown) {
            next = .showing(candidate.kind, plan.reason)
        } else if music != .playing, settings.wallpaper.selectedVideoID == nil || nowPlaying.snapshot == nil {
            next = .waitingForMusic
        } else if !screens.values.contains(where: isEnabled(on:)) {
            next = .everyDisplayOff
        } else if !screens.values.contains(where: { isEnabled(on: $0) && isVisible($0) }) {
            next = .hidden
        } else if wanted != nil || preloadCandidate != nil || !pending.isEmpty || !coordinator.embedChecking.isEmpty {
            next = .looking
        } else if request == nil, music == .playing {
            next = .waitingForMusic
        } else {
            next = .nothingToShow
        }
        guard next != status else { return }
        status = next
        Self.log.info("Live wallpaper: \(next)")
    }

    // MARK: Checks

    /// The windows (smoke checks).
    var windows: [WallpaperWindow] { screens.values.map(\.window) }
}

extension WallpaperCandidate.Media {
    /// For the log: what plays it, never what it is.
    var kindName: String {
        switch self {
        case .youtube: "embedded player"
        case .stream: "stream"
        case .file: "file"
        case .artwork: "cover"
        case .generated: "generated"
        }
    }
}
