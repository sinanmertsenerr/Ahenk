import AhenkKit
import AppKit
import WebKit

/// A YouTube video on one display: YouTube's embedded player
/// (privacy-enhanced, muted, no controls) in a web view that never takes a
/// click. The page is loaded with the app's bundle ID as its origin, which
/// YouTube asks of apps that embed its player (see `YouTubeEmbed`).
///
/// The player chooses its quality from its size, so the web view is laid
/// out smaller than the screen and scaled up: about 1080p normally, 720p
/// when running lighter (the wallpaper is dimmed; 4K would only cost power).
/// Nothing is stored: the web view uses a private, in-memory data store.
@MainActor
final class YouTubeMediaView: WallpaperMediaView {
    /// A moment for the first frames after the player says it plays (its
    /// own title and buttons are hidden, see `pictureOnlyScript`).
    static let settleDelay: TimeInterval = 0.4
    /// A video that has not started by then counts as failed.
    static let startTimeout: TimeInterval = 20

    private let videoID: String
    private let origin: URL
    private var start: TimeInterval
    private var pageReady = false
    private var queuedStart: TimeInterval?
    private var loops: Bool
    private var plan: WallpaperPowerPlan
    /// The wallpaper runs under whatever covers it; the player's clip is
    /// left to WebKit, which pauses a covered silent video by itself.
    private var playsWhenCovered: Bool
    /// The player's sound is held as it arrives, to be read (`sound`).
    let hearsSound: Bool
    private var soundAnswers: [Int: CheckedContinuation<ClipSoundAnswer, Never>] = [:]
    private var captionAnswers: [Int: CheckedContinuation<[RecognizedWord]?, Never>] = [:]
    private var cachedCaptions: [RecognizedWord]??
    private var nextSoundID = 1
    private let canvas = NSView()
    private var webView: WKWebView?
    private var messages: MessageProxy?
    private var wantsPlaying = false
    private var videoFrame: WKFrameInfo?
    private(set) var sampledRate: Double?
    private var lastSentRate: (rate: Double, at: ContinuousClock.Instant)?
    var corrections: Int { clockDriver.corrections }
    var needsReacquisition: Bool { clockDriver.tracking.needsReacquisition }
    private var playStartLead = 0.05
    private var lastSeekKind = "none"
    private var clockDriver = VideoSync.ClockDriver()
    private var lastPlayerState: YouTubeEmbed.PlayerState?
    private var isVideoElementBuffering = false
    var isBuffering: Bool {
        lastPlayerState == .buffering || lastPlayerState == .unstarted || isVideoElementBuffering
    }
    private var lastDuration: TimeInterval?
    private var settle: DispatchWorkItem?
    private var timeout: DispatchWorkItem?
    private static let log = AhenkLogger(category: "wallpaper")

    /// One in-memory store for every wallpaper web view: nothing reaches the
    /// disk, and YouTube's script is fetched once per run.
    private static let dataStore = WKWebsiteDataStore.nonPersistent()

    /// Mutes every media element in every frame (the player's frame too)
    /// before the page's own scripts run: the wallpaper is never heard, on
    /// top of the player's own `mute`.
    private static let muteScript = WKUserScript(
        source: """
        (function () {
          var reported = '';
          var hush = function (event) {
            var media = event.target;
            if (media && (media.tagName === 'VIDEO' || media.tagName === 'AUDIO')) {
              if (!media.muted) media.muted = true;
              if (media.volume !== 0) media.volume = 0;
              // What the element really does, once per change (the app logs it).
              var state = media.muted + '/' + media.volume;
              if (state !== reported) {
                reported = state;
                try {
                  window.webkit.messageHandlers.\(YouTubeEmbed.messageHandler).postMessage({ type: 'media', muted: media.muted, volume: media.volume });
                } catch (e) {}
              }
            }
          };
          ['play', 'playing', 'volumechange', 'loadedmetadata'].forEach(function (name) {
            document.addEventListener(name, hush, true);
          });
          // The picture's size and how many frames a second really show.
          var measured = false;
          document.addEventListener('playing', function (event) {
            var media = event.target;
            if (!media || media.tagName !== 'VIDEO') return;
            if (media !== window.ahenkVideo) {
              window.ahenkVideo = media;
              try {
                window.webkit.messageHandlers.\(YouTubeEmbed.messageHandler).postMessage({ type: 'videoClock' });
              } catch (e) {}
            }
            if (measured) return;
            measured = true;
            // Playback quality counts decoded batches. Count frames
            // actually submitted to the compositor during this short probe.
            var frames = 0, gap = 0, last = 0, began = performance.now();
            if (media.requestVideoFrameCallback) {
              var probe = function (now) {
                if (last) gap = Math.max(gap, now - last);
                last = now;
                frames++;
                if (now - began < 8000) media.requestVideoFrameCallback(probe);
              };
              media.requestVideoFrameCallback(probe);
            }
            var first = media.getVideoPlaybackQuality ? media.getVideoPlaybackQuality().totalVideoFrames : 0;
            setTimeout(function () {
              var q = media.getVideoPlaybackQuality ? media.getVideoPlaybackQuality() : null;
              try {
                window.webkit.messageHandlers.\(YouTubeEmbed.messageHandler).postMessage({
                  type: 'stats', width: media.videoWidth, height: media.videoHeight,
                  fps: (frames || (q ? q.totalVideoFrames - first : 0)) * 1000 / (performance.now() - began), gap: gap, dropped: q ? q.droppedVideoFrames : 0,
                  box: Math.round(media.clientWidth) + 'x' + Math.round(media.clientHeight) + '@' + window.devicePixelRatio,
                  nerd: (function () {
                    try {
                      var p = document.getElementById('movie_player');
                      var n = p && p.getStatsForNerds ? p.getStatsForNerds() : null;
                      return n ? [n.codecs, n.resolution, n.color, n.optimal_res || ''].join(' | ') : 'none';
                    } catch (e) { return 'error ' + e; }
                  })()
                });
              } catch (e) {}
            }, 8000);
          }, true);
        })();
        """,
        injectionTime: .atDocumentStart, forMainFrameOnly: false
    )

    /// Inside the player's own frame, only the picture shows: its title,
    /// logo, "more videos" and end screen come back whenever it pauses,
    /// seeks or starts again, and a wallpaper has no use for them. Whatever
    /// is not the video (or does not hold it) is hidden, so a redesigned
    /// player needs no new list of names.
    private static let pictureOnlyScript = WKUserScript(
        source: """
        (function () {
          var host = location.hostname || '';
          if (!/(^|\\.)youtube(-nocookie)?\\.com$/.test(host)) return;
          var style = document.createElement('style');
          style.textContent =
            'body *:not(video):not(:has(video)) { visibility: hidden !important; opacity: 0 !important; pointer-events: none !important; }' +
            'html, body { background: #000 !important; }' +
            // The player's own title, logo, cards and end screen by name
            // as well: they are gone before the rule above is worked out
            // for a player that is still building itself.
            '.ytp-chrome-top, .ytp-chrome-bottom, .ytp-gradient-top, .ytp-gradient-bottom, .ytp-title, .ytp-watermark,' +
            '.ytp-pause-overlay, .ytp-ce-element, .ytp-cards-teaser, .ytp-cards-button, .ytp-paid-content-overlay,' +
            '.ytp-endscreen-content, .ytp-spinner, .ytp-bezel, .ytp-cued-thumbnail-overlay, .ytp-large-play-button,' +
            '.iv-branding, .annotation, .ytp-impression-link, .ytp-overflow-button, .ytp-tooltip, .ytp-popup' +
            '{ display: none !important; }';
          (document.head || document.documentElement).appendChild(style);
        })();
        """,
        injectionTime: .atDocumentStart, forMainFrameOnly: false
    )

    init(
        candidate: WallpaperCandidate, videoID: String, start: TimeInterval, loops: Bool, plan: WallpaperPowerPlan, frame: NSRect,
        playsWhenCovered: Bool = true, hearsSound: Bool = false
    ) {
        self.playsWhenCovered = playsWhenCovered
        self.hearsSound = hearsSound
        self.videoID = videoID
        self.start = start
        self.loops = loops
        self.plan = plan
        origin = YouTubeEmbed.origin(bundleIdentifier: AppInfo.bundleIdentifier)
        super.init(candidate: candidate, frame: frame)
        canvas.wantsLayer = true
        canvas.layer?.backgroundColor = NSColor.black.cgColor
        addSubview(canvas)
        load()
    }

    override func layout() {
        super.layout()
        layoutCanvas()
    }

    /// The web view at a size whose player asks for at most
    /// `plan.maximumVideoSide` pixels, scaled up to cover the view.
    private func layoutCanvas() {
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        // The player covers the screen at 16:9, so its width is the larger
        // of the two.
        let playerWidth = max(size.width, size.height * 16 / 9) * scale
        let factor = max(1, playerWidth / CGFloat(max(320, plan.maximumVideoSide)))
        canvas.frame = bounds
        canvas.bounds = CGRect(origin: .zero, size: CGSize(width: size.width / factor, height: size.height / factor))
        webView?.frame = canvas.bounds
    }

    private func load() {
        guard let page = YouTubeEmbed.page(videoID: videoID, start: start, loops: loops, origin: origin) else {
            fail(.thisVideo("not a video ID"))
            return
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = Self.dataStore
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.allowsAirPlayForMediaPlayback = false
        configuration.preferences.isElementFullscreenEnabled = false
        configuration.suppressesIncrementalRendering = false
        let proxy = MessageProxy(owner: self)
        configuration.userContentController.add(proxy, name: YouTubeEmbed.messageHandler)
        configuration.userContentController.addUserScript(Self.muteScript)
        configuration.userContentController.addUserScript(Self.pictureOnlyScript)
        if hearsSound {
            Self.soundScripts.forEach(configuration.userContentController.addUserScript)
        }
        messages = proxy
        let webView = WKWebView(frame: canvas.bounds, configuration: configuration)
        webView.navigationDelegate = proxy
        webView.uiDelegate = proxy
        webView.allowsMagnification = false
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.setAccessibilityElement(false)
        if playsWhenCovered { Self.keepPlayingWhenCovered(webView) }
        canvas.addSubview(webView)
        self.webView = webView
        layoutCanvas()
        webView.loadHTMLString(page, baseURL: origin)
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, !self.isReady else { return }
            self.fail(.thisVideo("did not start"))
        }
        self.timeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.startTimeout, execute: timeout)
    }

    /// WebKit counts a page in a covered window (app windows over the whole
    /// desktop, a full-screen Space) as hidden and pauses its silent video
    /// by itself; coming back, the video was behind the song by as long as
    /// it had been covered. The wallpaper runs under whatever is in front
    /// of it (see `WallpaperController.isVisible`), so the web view is told
    /// not to look at that. The setter is WebKit's own but not in its
    /// public headers: without it the video pauses as before.
    private static func keepPlayingWhenCovered(_ webView: WKWebView) {
        if !setOcclusionDetection(false, in: webView) {
            log.info("This WebKit cannot keep a covered wallpaper video playing; it will pause while covered")
        }
    }

    @discardableResult
    private static func setOcclusionDetection(_ enabled: Bool, in webView: WKWebView) -> Bool {
        let setter = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        guard webView.responds(to: setter), let method = webView.method(for: setter) else { return false }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(method, to: Setter.self)(webView, setter, enabled)
        return true
    }

    // MARK: The player's sound

    /// The extension's own scripts that hold a YouTube player's audio
    /// stream as it is handed to the browser, and a reader that answers
    /// with a stretch of it. Empty when the extension's files are not
    /// there (then nothing is heard).
    private static let soundScripts: [WKUserScript] = {
        guard let sound = BrowserExtensionInstaller.script("lib/sound.js"), let hooks = BrowserExtensionInstaller.script("page/hooks.js") else { return [] }
        let lyrics = BrowserExtensionInstaller.script("lib/lyrics.js")
        let reader = """
        (function () {
          if (window.top === window || !/(^|\\.)youtube(-nocookie)?\\.com$/.test(location.hostname)) return;
          var S = window.AhenkSound, hooks = window.__ahenkHooks;
          var answer = function (message) {
            try { window.webkit.messageHandlers.\(YouTubeEmbed.messageHandler).postMessage(message); } catch (e) {}
          };
          var samplesOf = async function (held) {
            var known = held.decoded;
            if (known && known.run === held.run && known.bytes === held.bytes) return known.samples;
            var run = held.run, bytes = held.bytes;
            var context = new OfflineAudioContext({ numberOfChannels: 1, length: 1, sampleRate: S.RATE });
            var buffer = await context.decodeAudioData(S.stream(held).buffer);
            var channels = [];
            for (var i = 0; i < buffer.numberOfChannels; i += 1) channels.push(buffer.getChannelData(i));
            var samples = S.mono(channels);
            held.decoded = { run: run, bytes: bytes, samples: samples };
            return samples;
          };
          var readCaptions = async function () {
            var L = window.AhenkLyrics;
            if (!L) return null;
            var player = document.getElementById('movie_player');
            var response = player && typeof player.getPlayerResponse === 'function' ? player.getPlayerResponse() : null;
            if (!response || !response.captions) response = window.ytInitialPlayerResponse || null;
            var list = response && response.captions && response.captions.playerCaptionsTracklistRenderer
              && response.captions.playerCaptionsTracklistRenderer.captionTracks;
            if (!Array.isArray(list) || !list.length) return null;
            var written = L.pickCaptionTrack(list, navigator.language);
            var track = written || L.pickHeardTrack(list);
            if (!track || !track.baseUrl) return null;
            var url = track.baseUrl + (track.baseUrl.indexOf('?') === -1 ? '?' : '&') + 'fmt=json3';
            var fetched = await fetch(url);
            if (!fetched.ok) return null;
            var json = await fetched.json();
            var lines = json && (written ? L.fromYouTubeCaptions(json) : L.fromYouTubeAutoCaptions(json));
            return lines && lines.length ? lines : null;
          };
          window.addEventListener('message', async function (event) {
            var askCaptions = event.data && event.data.ahenkCaptions;
            if (askCaptions) {
              var reply = { type: 'captions', id: askCaptions.id };
              try {
                var lines = await readCaptions();
                if (lines) reply.lines = lines;
              } catch (error) {
                reply.error = String(error);
              }
              answer(reply);
              return;
            }
            var ask = event.data && event.data.ahenkSound;
            if (!ask) return;
            var message = { type: 'sound', id: ask.id };
            try {
              var player = document.getElementById('movie_player');
              var held = S && hooks && hooks.sound ? hooks.sound.held(document.querySelector('video')) : null;
              if (!held) message.error = 'no sound is held (' + (hooks && hooks.sound && hooks.sound.describe ? hooks.sound.describe() : 'no hooks') + ')';
              else if (player && (player.classList.contains('ad-showing') || player.classList.contains('ad-interrupting'))) message.error = 'an advertisement plays';
              else {
                message.from = held.start;
                message.until = held.until;
                var from = Math.max(Number(ask.from) || 0, held.start);
                var seconds = Math.max(1, Math.min(15, Number(ask.seconds) || 10));
                if (held.until >= from + seconds - 0.05) {
                  var run = held.run;
                  var samples = await samplesOf(held);
                  var piece = held.run === run ? S.cut(held.start, samples, from, seconds) : null;
                  if (piece) {
                    message.start = piece.start;
                    message.rate = S.RATE;
                    message.samples = S.pcm16(piece.samples);
                  }
                }
              }
            } catch (error) {
              message.error = String(error);
            }
            answer(message);
          });
        })();
        """
        var scripts = [sound, hooks]
        if let lyrics { scripts.append(lyrics) }
        scripts.append(reader)
        return scripts.map { WKUserScript(source: $0, injectionTime: .atDocumentStart, forMainFrameOnly: false) }
    }()

    /// The clip video's own captions, read directly from the embedded player's
    /// frame (works for any music source, even with no browser extension).
    func captions() async -> [RecognizedWord]? {
        if let cached = cachedCaptions { return cached }
        guard hearsSound, !Self.soundScripts.isEmpty, let webView else { return nil }
        let id = nextSoundID
        nextSoundID += 1
        let words: [RecognizedWord]? = await withCheckedContinuation { continuation in
            captionAnswers[id] = continuation
            let ask = "{ahenkCaptions:{id:\(id)}}"
            webView.evaluateJavaScript("(function(){var f=document.querySelector('iframe');if(f&&f.contentWindow)f.contentWindow.postMessage(\(ask),'*');})()", completionHandler: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                self?.captionAnswers.removeValue(forKey: id)?.resume(returning: nil)
            }
        }
        if let words, !words.isEmpty { cachedCaptions = words }
        return words
    }

    private func receivedCaptions(_ message: [String: Any]) {
        guard let id = (message["id"] as? NSNumber)?.intValue, let continuation = captionAnswers.removeValue(forKey: id) else { return }
        guard let rawLines = message["lines"] as? [[String: Any]], !rawLines.isEmpty else {
            continuation.resume(returning: nil)
            return
        }
        var words: [RecognizedWord] = []
        for line in rawLines {
            if let rawWords = line["words"] as? [[String: Any]], !rawWords.isEmpty {
                for word in rawWords {
                    guard let text = word["text"] as? String, !text.isEmpty,
                          let start = (word["start"] as? NSNumber)?.doubleValue, start.isFinite, start >= 0
                    else { continue }
                    let end = (word["end"] as? NSNumber)?.doubleValue
                    words.append(RecognizedWord(text: text, start: start, end: (end.flatMap { $0.isFinite && $0 > start ? $0 : nil }) ?? start + 0.3))
                }
            } else if let text = (line["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
                      let start = (line["start"] as? NSNumber)?.doubleValue, start.isFinite, start >= 0 {
                let end = (line["end"] as? NSNumber)?.doubleValue
                words.append(RecognizedWord(text: text, start: start, end: (end.flatMap { $0.isFinite && $0 > start ? $0 : nil }) ?? start + 3))
            }
        }
        continuation.resume(returning: words.isEmpty ? nil : words)
    }

    /// The player is there (not let go yet).
    var isLoaded: Bool { webView != nil }

    /// `seconds` of the video's sound from `from` (seconds of the video),
    /// from what the player holds: the samples, `.notYet` while it holds
    /// less, `.failed` when it cannot be read here.
    func sound(from: TimeInterval, seconds: TimeInterval) async -> ClipSoundAnswer {
        guard hearsSound, !Self.soundScripts.isEmpty, let webView else { return .failed("the player's sound is not held") }
        let id = nextSoundID
        nextSoundID += 1
        return await withCheckedContinuation { continuation in
            soundAnswers[id] = continuation
            let ask = "{ahenkSound:{id:\(id),from:\(String(format: "%.2f", max(0, from))),seconds:\(String(format: "%.2f", seconds))}}"
            webView.evaluateJavaScript("(function(){var f=document.querySelector('iframe');if(f&&f.contentWindow)f.contentWindow.postMessage(\(ask),'*');})()", completionHandler: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                self?.soundAnswers.removeValue(forKey: id)?.resume(returning: .failed("no answer"))
            }
        }
    }

    private func receivedSound(_ message: [String: Any]) {
        guard let id = (message["id"] as? NSNumber)?.intValue, let continuation = soundAnswers.removeValue(forKey: id) else { return }
        if let error = message["error"] as? String {
            continuation.resume(returning: .failed(error))
            return
        }
        let sound = BridgeSound(
            heldFrom: (message["from"] as? NSNumber)?.doubleValue, heldUntil: (message["until"] as? NSNumber)?.doubleValue,
            start: (message["start"] as? NSNumber)?.doubleValue, rate: (message["rate"] as? NSNumber)?.doubleValue,
            samples: message["samples"] as? String
        )
        continuation.resume(returning: sound.window.map(ClipSoundAnswer.sound) ?? .notYet(heldUntil: sound.heldUntil))
    }

    /// Whether the video goes on while its window is covered (see
    /// `keepPlayingWhenCovered`): on while its sound is read, off after.
    func setPlaysWhenCovered(_ on: Bool) {
        guard on != playsWhenCovered, let webView else { return }
        playsWhenCovered = on
        Self.setOcclusionDetection(!on, in: webView)
    }

    // MARK: Control

    override func resetSync() {
        super.resetSync()
        lastSentRate = nil
        clockDriver.reset(restoringRate: clockDriver.nominalRate)
    }

    override func markDiscontinuity() {
        super.markDiscontinuity()
        clockDriver.markDiscontinuity()
    }

    override func setPlaying(_ playing: Bool) {
        guard playing != wantsPlaying else { return }
        wantsPlaying = playing
        resetSync()
        if !playing {
            setPlaybackRate(clockDriver.nominalRate, nominal: clockDriver.nominalRate)
        }
        run(playing ? "window.ahenk && window.ahenk.play()" : "window.ahenk && window.ahenk.pause()")
        // Measurement: the video stays on screen, stopped on one frame.
        if playing, Experiment.has("videoPaused") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                self?.run("window.ahenk && window.ahenk.pause()")
            }
        }
    }

    override func hold(_ held: Bool) {
        guard wantsPlaying else { return }
        if held {
            setPlaybackRate(clockDriver.nominalRate, nominal: clockDriver.nominalRate)
        }
        run(held ? "window.ahenk && window.ahenk.pause()" : "window.ahenk && window.ahenk.play()")
    }

    override func seek(to seconds: TimeInterval) {
        guard seconds.isFinite else { return }
        start = max(0, seconds)
        // The top-level document may not even have installed window.ahenk
        // when a pairing arrives. Keep only the most recent destination.
        guard pageReady else {
            queuedStart = start
            return
        }
        lastSeekKind = "player"
        run("window.ahenk && window.ahenk.seek(\(String(format: "%.4f", start)))")
    }

    override func setLoops(_ loops: Bool) {
        guard loops != self.loops else { return }
        self.loops = loops
        if loops {
            clockDriver.reset(restoringRate: 1)
            setPlaybackRate(1, nominal: 1)
            if wantsPlaying { run("window.ahenk && window.ahenk.play()") }
        }
        run("window.ahenk && window.ahenk.setLoops(\(loops ? "true" : "false"))")
    }

    override func apply(_ plan: WallpaperPowerPlan) {
        guard plan.maximumVideoSide != self.plan.maximumVideoSide else { return }
        self.plan = plan
        layoutCanvas()
    }

    override func position(_ answer: @escaping @MainActor (TimeInterval?, TimeInterval?) -> Void) {
        guard let webView, isReady, !hasFailed else {
            answer(nil, lastDuration)
            return
        }
        let generation = syncGeneration
        // Read the actual element in its own WebKit frame. The parent
        // iframe API may still be reporting a previous time after a seek.
        if let videoFrame {
            let read = """
            (() => {
              const v = window.ahenkVideo;
              if (!v || !v.isConnected) return null;
              const buffering = v.seeking || v.readyState < 2;
              return { time: buffering ? null : v.currentTime, at: Date.now(), paused: v.paused,
                       buffering: buffering, duration: v.duration, rate: v.playbackRate };
            })()
            """
            webView.evaluateJavaScript(read, in: videoFrame, in: .page) { [weak self, weak webView] result in
                guard let self else { answer(nil, nil); return }
                guard let webView, self.syncGeneration == generation, self.webView === webView, !self.hasFailed else {
                    answer(nil, self.lastDuration)
                    return
                }
                guard case .success(let value) = result, let status = value as? [String: Any] else {
                    if self.videoFrame === videoFrame { self.videoFrame = nil }
                    self.sampledRate = nil
                    answer(nil, self.lastDuration)
                    return
                }
                self.isVideoElementBuffering = status["buffering"] as? Bool ?? false
                self.sampledRate = status["rate"] as? Double
                // Compare clocks at the same instant even when the main
                // thread was busy between WebKit's sample and its reply.
                var time = status["time"] as? Double
                if let stamp = status["at"] as? Double, let rate = self.sampledRate,
                   let value = time, status["paused"] as? Bool == false {
                    let age = Date().timeIntervalSince1970 - stamp / 1000
                    time = age < 0.15 ? value + max(0, age) * rate : nil
                }
                answer(time, status["duration"] as? Double ?? self.lastDuration)
            }
            return
        }
        sampledRate = nil
        webView.evaluateJavaScript("window.ahenk ? window.ahenk.status() : null") { [weak self, weak webView] result, _ in
            MainActor.assumeIsolated {
                guard let self, let webView, self.syncGeneration == generation, self.webView === webView, !self.hasFailed else {
                    answer(nil, self?.lastDuration)
                    return
                }
                let status = result as? [String: Any]
                let reported = (status?["duration"] as? NSNumber)?.doubleValue
                let duration = reported.flatMap { $0 > 0 ? $0 : nil } ?? self.lastDuration
                let state = (status?["state"] as? NSNumber)?.intValue
                if let state, let parsed = YouTubeEmbed.PlayerState(rawValue: state) {
                    self.lastPlayerState = parsed
                }
                // While buffering or unstarted, getCurrentTime() still reports
                // the pre-seek position; skip syncing until playback resumes.
                if state == YouTubeEmbed.PlayerState.buffering.rawValue || state == YouTubeEmbed.PlayerState.unstarted.rawValue {
                    answer(nil, duration)
                    return
                }
                let time = (status?["time"] as? NSNumber)?.doubleValue
                answer(time.flatMap { $0.isFinite ? $0 : nil }, duration)
            }
        }
    }

    /// The iframe API's cached clock cannot prove a frame was presented.
    /// Bound each read as well as the overall attempt in case WebKit hangs.
    private func directFrame() async -> YouTubeEmbed.Frame? {
        guard let webView, let videoFrame else { return nil }
        return await withCheckedContinuation { continuation in
            var pending: CheckedContinuation<YouTubeEmbed.Frame?, Never>? = continuation
            webView.evaluateJavaScript(YouTubeEmbed.frameProbe, in: videoFrame, in: .page) { [weak self] result in
                guard let reply = pending else { return }
                pending = nil
                guard self?.videoFrame === videoFrame, case .success(let value) = result,
                      let status = value as? [String: Any] else {
                    reply.resume(returning: nil)
                    return
                }
                reply.resume(returning: YouTubeEmbed.Frame(status: status, now: Date()))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                pending?.resume(returning: nil)
                pending = nil
            }
        }
    }

    private func controlElement(_ command: String) {
        guard let videoFrame else { return }
        let script = "(() => { const v = window.ahenkVideo; if (v && v.isConnected) { \(command) } })()"
        webView?.evaluateJavaScript(script, in: videoFrame, in: .page, completionHandler: nil)
    }

    /// Seeks directly on the buffered HTML5 video element to avoid YouTube's
    /// 1.5–2.5 s iframe `seekTo` buffering stall whenever the target is
    /// already in the MSE buffer; falls back to `player.seekTo` otherwise.
    private func fastSeek(to seconds: TimeInterval) {
        guard seconds.isFinite else { return }
        let target = max(0, seconds)
        start = target
        guard let webView, let videoFrame else {
            seek(to: target)
            return
        }
        let script = """
        (() => {
          const v = window.ahenkVideo;
          if (!v || !v.isConnected || v.readyState < 2) return false;
          const t = \(String(format: "%.4f", target));
          for (let i = 0; i < v.buffered.length; i++) {
            if (v.buffered.start(i) <= t && v.buffered.end(i) >= t + 2.0) {
              v.currentTime = t;
              return true;
            }
          }
          return false;
        })()
        """
        let generation = syncGeneration
        webView.evaluateJavaScript(script, in: videoFrame, in: .page) { [weak self] result in
            guard let self, self.syncGeneration == generation, self.isLoaded, !self.hasFailed else { return }
            if case .success(let handled as Bool) = result, handled {
                self.lastSeekKind = "element"
                return
            }
            self.lastSeekKind = "player"
            self.seek(to: target)
        }
    }

    @discardableResult
    func primeClock(canSeek: () -> Bool = { true }, _ target: () -> (position: Double, rate: Double, source: VideoSync.ClockSource)?) async -> PrimeOutcome {
        let began = ContinuousClock.now
        var prime = VideoSync.Priming(playStartLead: playStartLead)
        var nominal = clockDriver.nominalRate
        var generation = syncGeneration
        _ = consumeDiscontinuity()
        defer {
            playStartLead = prime.playStartLead
            if wantsPlaying, !loops, !Task.isCancelled {
                track(rate: nominal)
            }
        }
        while isLoaded, wantsPlaying, !loops, !hasFailed, !Task.isCancelled {
            let frame = await directFrame()
            guard isLoaded, wantsPlaying, !loops, !hasFailed, !Task.isCancelled else { break }
            let current = target()
            let elapsed = began.duration(to: .now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            if generation != syncGeneration {
                // A verified map superseded a guess during this attempt.
                // Reset the state machine but keep a bounded deadline from now.
                generation = syncGeneration
                _ = consumeDiscontinuity()
                prime = VideoSync.Priming(
                    playStartLead: prime.playStartLead,
                    deadline: min(7.5, max(4.0, seconds + 2.5))
                )
                // The sample was requested before the seek or map change.
                continue
            }
            if let frame { sampledRate = frame.rate }
            if let rate = current?.rate, rate.isFinite, rate > 0 { nominal = min(4, max(0.25, rate)) }
            let step = prime.step(
                at: seconds, frame: frame, target: current?.position, rate: nominal,
                source: current?.source ?? .bridge, buffering: frame == nil && lastPlayerState == .buffering, canSeek: canSeek()
            )
            switch step {
            case .wait: break
            case .cue(let position):
                track(rate: nominal)
                fastSeek(to: position)
            case .pause:
                controlElement("v.pause();")
                run("window.ahenk && window.ahenk.pause()")
            case .play:
                controlElement("v.playbackRate = \(nominal); v.play().catch(() => {});")
                run("window.ahenk && window.ahenk.play()")
            case .rate(let rate):
                controlElement("v.playbackRate = \(rate);")
            case .finish(let outcome):
                if case .locked(let errorMs) = outcome {
                    let discontinuity = pendingDiscontinuity
                    super.resetSync()
                    if discontinuity { pendingDiscontinuity = true }
                    lastSentRate = nil
                    clockDriver.reset(restoringRate: nominal)
                    Self.log.info("Verified video reveal error \(errorMs) ms (\(prime.diagnosticPhase), \(String(format: "%.2f", seconds)) s)")
                } else {
                    let errMs = (frame != nil && current != nil) ? "\(Int(((frame!.time - current!.position) * 1000).rounded())) ms" : "nil"
                    let ahead = frame.map { String(format: "%.2f s", $0.bufferedAhead) } ?? "nil"
                    Self.log.info("Video prime \(String(describing: outcome)): phase=\(prime.diagnosticPhase), at=\(String(format: "%.2f", seconds))/\(String(format: "%.2f", prime.diagnosticDeadline))s, err=\(errMs), readyState=\(frame?.readyState ?? -1), paused=\(frame?.paused.description ?? "?"), seeking=\(frame?.seeking.description ?? "?"), ahead=\(ahead), rate=\(frame.map { String(format: "%.2f", $0.rate) } ?? "nil"), seekKind=\(lastSeekKind), presented=\(frame?.presented.map(String.init) ?? "nil"), videoFrame=\(videoFrame != nil), playerState=\(String(describing: lastPlayerState))")
                    controlElement("v.play().catch(() => {});")
                    run("window.ahenk && window.ahenk.play()")
                }
                return outcome
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return .cancelled
    }

    @discardableResult
    func primeClock(_ target: () -> (position: Double, rate: Double)?) async -> PrimeOutcome {
        await primeClock { target().map { ($0.position, $0.rate, .bridge) } }
    }

    /// Lets an in-flight seek settle before the next priming attempt starts.
    func waitForSeekSettle(timeout: TimeInterval = 1.2) async {
        let until = ContinuousClock.now.advanced(by: .seconds(timeout))
        while ContinuousClock.now < until, isLoaded, !hasFailed, !Task.isCancelled {
            if let frame = await directFrame(), !frame.seeking, frame.readyState >= 2 { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Two-tier clock tracking: applies bounded smooth `.setRate` micro-slew
    /// for minor drift and restores nominal rate on convergence, reserving hard
    /// `.seek` for large offsets and explicit discontinuities.
    @discardableResult
    func follow(
        time: TimeInterval?, target: TimeInterval?, duration: TimeInterval?,
        rate: Double, now: Date,
        source: VideoSync.ClockSource = .bridge,
        buffering: Bool = false,
        discontinuity: Bool = false
    ) -> VideoSync.ClockDriver.Command {
        let command = clockDriver.step(
            time: time, target: target, duration: duration,
            rate: rate, sampledRate: sampledRate, now: now,
            source: source, buffering: buffering || isBuffering, discontinuity: discontinuity
        )
        switch command {
        case .none:
            break
        case .setRate(let desired):
            setPlaybackRate(desired, nominal: rate, catchingUp: true)
        case .seek(let position, let resetRate):
            setPlaybackRate(resetRate, nominal: rate)
            let driftMs = (time != nil && target != nil) ? Int(((time! - target!) * 1000).rounded()) : 0
            Self.log.info("Video clock correction #\(clockDriver.corrections), drift \(driftMs) ms")
            seek(to: position)
        }
        return command
    }

    /// Clamps playback rate safely around `nominal` and applies
    /// it only to the muted wallpaper video element.
    func setPlaybackRate(_ rate: Double, nominal: Double, catchingUp: Bool = false) {
        guard let videoFrame, rate.isFinite, rate > 0 else { return }
        let clamped = VideoSync.clampedPlaybackRate(rate, nominal: nominal, catchingUp: catchingUp)
        let now = ContinuousClock.now
        if let lastSentRate, abs(clamped - lastSentRate.rate) <= 0.002,
           lastSentRate.at.duration(to: now) < .milliseconds(200),
           let sampledRate, abs(clamped - sampledRate) <= 0.002 {
            return
        }
        let script = "if (window.ahenkVideo) window.ahenkVideo.playbackRate = \(String(format: "%.4f", clamped))"
        webView?.evaluateJavaScript(script, in: videoFrame, in: .page, completionHandler: nil)
        lastSentRate = (clamped, now)
    }

    /// Only the muted wallpaper changes speed, never the song tab.
    func track(rate: Double) {
        setPlaybackRate(rate, nominal: rate)
    }

    var duration: TimeInterval? { lastDuration }

    override func tearDown() {
        super.tearDown()
        syncGeneration &+= 1
        clockDriver.reset(restoringRate: 1)
        lastPlayerState = nil
        isVideoElementBuffering = false
        sampledRate = nil
        lastSentRate = nil
        settle?.cancel()
        timeout?.cancel()
        for continuation in soundAnswers.values { continuation.resume(returning: .failed("the player is gone")) }
        soundAnswers = [:]
        for continuation in captionAnswers.values { continuation.resume(returning: nil) }
        captionAnswers = [:]
        cachedCaptions = nil
        if let webView {
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            webView.configuration.userContentController.removeScriptMessageHandler(forName: YouTubeEmbed.messageHandler)
            webView.configuration.userContentController.removeAllUserScripts()
            webView.stopLoading()
            webView.removeFromSuperview()
        }
        videoFrame = nil
        webView = nil
        messages = nil
    }

    private func run(_ script: String) {
        webView?.evaluateJavaScript(script, completionHandler: nil)
    }

    // MARK: The page's messages

    fileprivate func received(_ body: Any, from frame: WKFrameInfo) {
        if let message = body as? [String: Any], message["type"] as? String == "videoClock" {
            if !frame.isMainFrame, ["www.youtube-nocookie.com", "www.youtube.com"].contains(frame.securityOrigin.host) {
                videoFrame = frame
            }
            return
        }
        if let message = body as? [String: Any], message["type"] as? String == "media" {
            let muted = message["muted"] as? Bool ?? false
            let volume = (message["volume"] as? NSNumber)?.doubleValue ?? 1
            if muted, volume == 0 {
                Self.log.info("Wallpaper video element: muted, volume 0")
            } else {
                Self.log.error("Wallpaper video element not silent (muted \(muted), volume \(volume)); muting again")
                run("window.ahenk && window.ahenk.play()")
            }
            return
        }
        if let message = body as? [String: Any], message["type"] as? String == "sound" {
            receivedSound(message)
            return
        }
        if let message = body as? [String: Any], message["type"] as? String == "captions" {
            receivedCaptions(message)
            return
        }
        if let message = body as? [String: Any], message["type"] as? String == "stats" {
            Self.log.info("Wallpaper video: \(message["width"] ?? 0)x\(message["height"] ?? 0), \(message["fps"] ?? 0) frames a second, longest gap \(message["gap"] ?? 0) ms, \(message["dropped"] ?? 0) dropped, shown at \(message["box"] ?? "?"); \(message["nerd"] ?? "")")
            return
        }
        guard let event = YouTubeEmbed.event(from: body) else { return }
        switch event {
        case .ready(let duration):
            lastDuration = duration ?? lastDuration
            pageReady = true
            if let queuedStart {
                self.queuedStart = nil
                seek(to: queuedStart)
            }
            if !wantsPlaying { run("window.ahenk && window.ahenk.pause()") }
        case .state(let state, _, let duration, let muted):
            lastPlayerState = state
            lastDuration = duration ?? lastDuration
            if muted == false { run("window.ahenk && window.ahenk.play()") }
            if state == .playing, !isReady, settle == nil {
                timeout?.cancel()
                let settle = DispatchWorkItem { [weak self] in self?.markReady() }
                self.settle = settle
                // A following clip aligns while still off stage. Its
                // buffer is available as soon as the first frame plays.
                DispatchQueue.main.asyncAfter(deadline: .now() + (loops ? Self.settleDelay : 0), execute: settle)
            }
            if state == .playing, !wantsPlaying {
                run("window.ahenk && window.ahenk.pause()")
            }
        case .error(let failure):
            Self.log.info("YouTube player error for a wallpaper video: \(String(describing: failure))")
            fail(failure.isAboutThisVideo ? .thisVideo(String(describing: failure)) : .everyVideo(String(describing: failure)))
        }
    }

    fileprivate func loadFailed(_ error: Error) {
        fail(.everyVideo(error.localizedDescription))
    }

    /// The page stays the player: links (the player's own "watch on
    /// YouTube") never open in the wallpaper.
    fileprivate static func allows(_ action: WKNavigationAction) -> Bool {
        if action.targetFrame?.isMainFrame == false { return true }
        guard let url = action.request.url else { return false }
        return url.scheme == "about" || url.host == YouTubeEmbed.origin(bundleIdentifier: AppInfo.bundleIdentifier).host
    }
}

/// Keeps WebKit's strong references off the media view, so tearing it down
/// releases everything.
private final class MessageProxy: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    weak var owner: YouTubeMediaView?

    init(owner: YouTubeMediaView) {
        self.owner = owner
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let body = message.body
        MainActor.assumeIsolated { owner?.received(body, from: message.frameInfo) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        decisionHandler(MainActor.assumeIsolated { YouTubeMediaView.allows(navigationAction) } ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated { owner?.loadFailed(error) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        MainActor.assumeIsolated { owner?.loadFailed(URLError(.cancelled)) }
    }

    /// Never a new window.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        nil
    }
}

/// What the embedded player answered when asked for a stretch of its sound.
typealias ClipSoundAnswer = ClipAudioChunk
