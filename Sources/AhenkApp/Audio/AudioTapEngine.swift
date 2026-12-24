import AhenkKit
import AppKit
import Observation

/// Listening, as the rest of the app sees it.
///
/// - ``store`` is where every consumer reads the audio features
///   (`currentFeatures()` / `features(at:)`: lock-free, any thread, every
///   frame). It is also `services.features`, so the now-playing model and
///   later steps get it from there.
/// - ``ticker`` calls UI code on the main thread at display rate, only
///   while there is something to show.
/// - ``permission`` and ``status`` drive Settings › Sound and the menu.
///
/// Live mode listens to the followed player's app through a Core Audio
/// process tap (``AudioCaptureController``); `--demo` and `--smoke` play
/// the demo beat through the same analysis instead, with no permission.
@MainActor
@Observable
final class AudioTapEngine {
    private(set) var permission: AudioCapturePermission = .unknown
    private(set) var status = AudioEngineStatus()

    /// Hardware latency only. The local player has its own playback clock.
    var outputLatencySeconds: TimeInterval {
        status.isRunning && !isDemo && !status.isOwnPlayback ? status.presentationDelay : 0
    }

    var tapGeneration: UInt64 { status.tapGeneration }

    @ObservationIgnored let store = AudioFeatureStore()
    @ObservationIgnored let isDemo: Bool
    @ObservationIgnored private(set) lazy var ticker = AudioFeatureTicker(store: store)
    @ObservationIgnored private let controller: AudioCaptureController
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var observers: [AnyObject] = []
    @ObservationIgnored private var activation: NSObjectProtocol?
    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var isRequesting = false
    private static let log = AhenkLogger(category: "audio")

    /// `ownAudio`: the local player's audio, heard from inside Ahenk.
    init(demo: DemoProvider?, ownAudio: OwnAudioTap? = nil) {
        isDemo = demo != nil
        controller = AudioCaptureController(store: store, demo: demo, ownAudio: ownAudio)
    }

    // MARK: Lifecycle

    /// Follows the hub's player and starts listening when music plays.
    func start(hub: NowPlayingHub, settings: AppSettings) {
        guard !isStarted else { return }
        isStarted = true
        controller.onStatus = { [weak self] status in
            DispatchQueue.main.async { if self?.isStarted == true { self?.status = status } }
        }
        controller.setSensitivity(settings.audio.sensitivity)
        observers.append(ChangeObserver({ settings.audio.sensitivity }) { [weak self] sensitivity in
            self?.controller.setSensitivity(sensitivity)
        })
        let controller = self.controller
        tasks.append(Task.detached(priority: .userInitiated) {
            for await snapshot in hub.snapshots() {
                controller.update(snapshot: snapshot)
            }
        })
        tasks.append(Task.detached(priority: .userInitiated) {
            for await event in hub.events() {
                if case .trackChanged = event { controller.trackChanged() }
            }
        })
        refreshPermission()
        // The permission may change in System Settings while Ahenk waits.
        activation = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPermission() }
        }
        Self.log.info(isDemo ? "Audio: demo beat through the analyzer" : "Audio: process taps when music plays")
    }

    /// Tears the tap down (on quit).
    func stop() {
        guard isStarted else { return }
        isStarted = false
        tasks.forEach { $0.cancel() }
        tasks = []
        observers = []
        if let activation { NotificationCenter.default.removeObserver(activation) }
        activation = nil
        controller.stop()
        status = AudioEngineStatus(tapGeneration: tapGeneration)
    }

    // MARK: Permission

    /// Reads the system-audio permission without any prompt.
    func refreshPermission() {
        Task { [weak self] in
            let permission = await Task.detached(priority: .utility) { SystemAudioPermission.status() }.value
            self?.apply(permission)
        }
    }

    /// "Allow Listening…": the only place that may make macOS ask.
    func requestPermission() {
        guard !isRequesting else { return }
        Self.log.notice("Asking macOS for system audio access (the user pressed Allow Listening)")
        if permission == .unknown || !SystemAudioPermission.canRequest {
            // macOS cannot be asked directly: listen, and building the tap
            // lets macOS ask by itself.
            controller.allowListening()
            return
        }
        isRequesting = true
        SystemAudioPermission.request { [weak self] granted in
            Task { @MainActor in
                guard let self else { return }
                self.isRequesting = false
                Self.log.notice("System audio access \(granted ? "granted" : "not granted")")
                self.refreshPermission()
            }
        }
    }

    func openPrivacySettings() {
        NSWorkspace.shared.open(SystemAudioPermission.settingsURL)
    }

    private func apply(_ permission: AudioCapturePermission) {
        if permission != self.permission {
            Self.log.info("System audio access: \(permission.rawValue)")
        }
        self.permission = permission
        controller.update(permission: permission)
    }

    /// Lends the analysed audio to automatic lyrics sync for one window
    /// (`nil` takes it back). Nothing is recorded: the capture lives in
    /// memory until it has been measured.
    func listen(forLyrics capture: LyricsSyncCapture?) {
        controller.setLyricsCapture(capture)
    }

    func afterPendingChanges(_ completion: @escaping @MainActor @Sendable () -> Void) {
        controller.afterPendingChanges(completion)
    }

    /// Ends a lyrics capture early; `completion` runs on the main thread
    /// once the analysis no longer writes to it.
    func stopListening(forLyrics completion: @escaping @MainActor () -> Void) {
        controller.endLyricsCapture {
            DispatchQueue.main.async { MainActor.assumeIsolated { completion() } }
        }
    }

    /// Lends the analysed audio to live wallpaper clip alignment for one
    /// window (`nil` takes it back), independently of lyrics sync.
    func listen(forClip capture: LyricsSyncCapture?) {
        controller.setClipCapture(capture)
    }

    /// Ends a clip capture early; `completion` runs on the main thread
    /// once the analysis no longer writes to it.
    func stopClipListening(_ completion: @escaping @MainActor () -> Void) {
        controller.endClipCapture {
            DispatchQueue.main.async { MainActor.assumeIsolated { completion() } }
        }
    }

    /// Sound effects for another app's sound (`nil` ends them); see
    /// `AudioCaptureController.setEffects`.
    func setEffects(_ sink: EffectsTapSink?, for target: AudioTapTarget?) {
        controller.setEffects(sink, for: target)
    }

    /// The sound effects hold the sound back by `seconds`; the features
    /// wait that long on top of the output's latency.
    func setEffectsDelay(_ seconds: Double) {
        controller.setEffectsDelay(seconds)
    }

    /// The effects' output stopped by itself; the tap is built again.
    nonisolated func effectsInterrupted() {
        controller.effectsInterrupted()
    }

    /// Ahenk hears every app at once (the followed app's own sound was not
    /// found), so that app's sound cannot be taken for the effects.
    var hearsEverything: Bool {
        if case .listening(.everything) = status.state { return true }
        return false
    }

    /// The analysis hears the followed player itself (a tap on its
    /// processes, or the demo), not every app at once.
    var hearsFollowedPlayer: Bool {
        status.isRunning && (isDemo || status.processCount > 0 || status.isOwnPlayback)
    }

    /// True when the menu should offer "Allow Listening…".
    var needsPermission: Bool {
        !isDemo && (permission == .notDetermined || permission == .unknown)
    }
}
