import Foundation

/// The page a wallpaper web view loads to show one YouTube video: YouTube's
/// IFrame Player API with the privacy-enhanced player
/// (`www.youtube-nocookie.com`), muted, without controls, keyboard or full
/// screen, filling the screen (cover-fit, cut at the edges), looping on its
/// own or held in step with the song by the app.
///
/// YouTube asks apps that embed its player to identify themselves through
/// the HTTP Referer: the page is loaded with the app's bundle ID as its
/// origin (`https://com.sinanmertsener.ahenk`), which becomes the player's
/// referrer and `origin` parameter. Without it the player fails with error
/// 153 ("video player configuration error").
public enum YouTubeEmbed {
    public static let playerHost = "https://www.youtube-nocookie.com"
    public static let apiScript = "https://www.youtube.com/iframe_api"
    /// The script message handler the page reports to.
    public static let messageHandler = "ahenkWallpaper"

    /// `https://<bundle id>` in lower case, as YouTube's embed rules ask.
    public static func origin(bundleIdentifier: String) -> URL {
        let cleaned = bundleIdentifier.lowercased().unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "." || $0 == "-" }
        let host = String(String.UnicodeScalarView(cleaned))
        return URL(string: "https://\(host.isEmpty ? "ahenk.local" : host)") ?? URL(string: "https://ahenk.local")!
    }

    /// The page for `videoID`, starting at `start` seconds; `loops` plays it
    /// round and round (otherwise it holds its last frame at the end).
    /// `nil` for anything that is not a video ID.
    public static func page(videoID: String, start: TimeInterval, loops: Bool, origin: URL) -> String? {
        guard BrowserSite.youtubeVideoID(videoID) == videoID else { return nil }
        let startSeconds = Int(max(0, start.isFinite ? start : 0))
        let originText = origin.absoluteString.hasSuffix("/") ? String(origin.absoluteString.dropLast()) : origin.absoluteString
        guard originText.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ":/.-".contains($0)) }) else { return nil }
        return """
        <!doctype html>
        <html><head><meta charset="utf-8">
        <meta name="referrer" content="strict-origin-when-cross-origin">
        <style>
        html,body{margin:0;width:100%;height:100%;overflow:hidden;background:#000}
        #frame{position:absolute;left:50%;top:50%;width:max(100vw,177.7778vh);height:max(56.25vw,100vh);transform:translate(-50%,-50%)}
        #player,#frame iframe{display:block;width:100%;height:100%;border:0;pointer-events:none}
        </style></head>
        <body><div id="frame"><div id="player"></div></div>
        <script>
        (function () {
          'use strict';
          var post = function (message) {
            try { window.webkit.messageHandlers.\(messageHandler).postMessage(message); } catch (e) {}
          };
          var player = null;
          var ready = false;
          var loops = \(loops ? "true" : "false");
          var report = function (state) {
            post({ type: 'state', state: state, time: player.getCurrentTime(), duration: player.getDuration(), muted: player.isMuted() });
          };
          // A muted player turns captions on by itself; the wallpaper shows
          // none (Ahenk draws its own lyrics).
          var noCaptions = function (target) {
            try { target.unloadModule('captions'); target.unloadModule('cc'); } catch (e) {}
          };
          window.onYouTubeIframeAPIReady = function () {
            player = new YT.Player('player', {
              host: '\(playerHost)',
              videoId: '\(videoID)',
              width: '100%',
              height: '100%',
              playerVars: {
                autoplay: 1, mute: 1, controls: 0, disablekb: 1, fs: 0, iv_load_policy: 3, rel: 0, playsinline: 1,
                cc_load_policy: 0, start: \(startSeconds), origin: '\(originText)', enablejsapi: 1
              },
              events: {
                onReady: function (event) {
                  ready = true;
                  event.target.mute();
                  noCaptions(event.target);
                  event.target.playVideo();
                  post({ type: 'ready', duration: event.target.getDuration() });
                },
                onStateChange: function (event) {
                  if (!event.target.isMuted()) event.target.mute();
                  if (event.data === 1) noCaptions(event.target);
                  // The end never shows the player's "watch next" page: a
                  // looping video goes round; a following clip holds its last
                  // frame instead of jumping back to 0 while the song ends.
                  if (event.data === 0) {
                    if (loops) {
                      event.target.seekTo(0, true);
                      event.target.playVideo();
                    } else {
                      var end = event.target.getDuration();
                      if (end > 0.2) event.target.seekTo(end - 0.15, true);
                      event.target.pauseVideo();
                    }
                  }
                  report(event.data);
                },
                onError: function (event) { post({ type: 'error', code: event.data }); }
              }
            });
          };
          window.ahenk = {
            play: function () { if (ready) { player.mute(); player.playVideo(); } },
            pause: function () { if (ready) player.pauseVideo(); },
            seek: function (seconds) { if (ready) player.seekTo(seconds, true); },
            setLoops: function (value) { loops = !!value; },
            status: function () {
              return ready ? { time: player.getCurrentTime(), duration: player.getDuration(), state: player.getPlayerState(), muted: player.isMuted() } : null;
            }
          };
          var script = document.createElement('script');
          script.src = '\(apiScript)';
          script.onerror = function () { post({ type: 'error', code: -1 }); };
          document.head.appendChild(script);
        })();
        </script>
        </body></html>
        """
    }

    /// The player's states (YouTube's numbers).
    public enum PlayerState: Int, Equatable, Sendable {
        case unstarted = -1
        case ended = 0
        case playing = 1
        case paused = 2
        case buffering = 3
        case cued = 5
    }

    /// Why a video did not play.
    public enum Failure: Equatable, Sendable {
        /// The owner does not allow embedding (101, 150).
        case embeddingDisabled
        /// Removed, private or never there (100).
        case unavailable
        /// A bad request (2).
        case invalid
        /// The player did not accept the page's identity (152, 153).
        case playerConfiguration
        /// The HTML5 player failed (5).
        case playback
        /// The page could not load YouTube's script (offline).
        case offline
        case other(Int)

        public init(code: Int) {
            switch code {
            case 101, 150: self = .embeddingDisabled
            case 100: self = .unavailable
            case 2: self = .invalid
            case 152, 153: self = .playerConfiguration
            case 5: self = .playback
            case -1: self = .offline
            default: self = .other(code)
            }
        }

        /// Another candidate may work (the next video), as opposed to every
        /// embed failing (offline, the page's identity refused).
        public var isAboutThisVideo: Bool {
            switch self {
            case .embeddingDisabled, .unavailable, .invalid, .playback, .other: true
            case .playerConfiguration, .offline: false
            }
        }
    }

    public enum Event: Equatable, Sendable {
        case ready(duration: TimeInterval?)
        case state(PlayerState, time: TimeInterval?, duration: TimeInterval?, muted: Bool?)
        case error(Failure)
    }

    /// A message the page posted (`nil` for anything else).
    public static func event(from body: Any) -> Event? {
        guard let message = body as? [String: Any], let type = message["type"] as? String else { return nil }
        func seconds(_ key: String) -> TimeInterval? {
            guard let value = (message[key] as? NSNumber)?.doubleValue, value.isFinite, value >= 0 else { return nil }
            return value
        }
        switch type {
        case "ready":
            return .ready(duration: seconds("duration").flatMap { $0 > 0 ? $0 : nil })
        case "state":
            guard let raw = (message["state"] as? NSNumber)?.intValue, let state = PlayerState(rawValue: raw) else { return nil }
            return .state(state, time: seconds("time"), duration: seconds("duration").flatMap { $0 > 0 ? $0 : nil }, muted: message["muted"] as? Bool)
        case "error":
            guard let code = (message["code"] as? NSNumber)?.intValue else { return nil }
            return .error(Failure(code: code))
        default:
            return nil
        }
    }
}

extension YouTubeEmbed {
    /// Sample the element in the video's own WKFrameInfo. Keep the frame
    /// callback alive while priming or checking the visible playback clock.
    public static let frameProbe = """
    (() => {
      const v = window.ahenkVideo;
      if (!v || !v.isConnected) return null;
      const nowMs = performance.now();
      if (!v.ahenkProbe) {
        const p = v.ahenkProbe = { serial: 0, frames: 0, running: false, lastAt: 0, handle: 0 };
        v.addEventListener('seeking', () => { p.serial++; });
      }
      const p = v.ahenkProbe;
      if (v.requestVideoFrameCallback) {
        p.until = nowMs + 1000;
        if (p.running && !v.paused && !v.seeking && p.lastAt && nowMs - p.lastAt > 750) {
          if (p.handle && v.cancelVideoFrameCallback) {
            try { v.cancelVideoFrameCallback(p.handle); } catch (e) {}
          }
          p.handle = 0;
          p.running = false;
        }
        if (!p.running) {
          p.running = true;
          p.lastAt = nowMs;
          const arm = function count(now, metadata) {
            p.lastAt = performance.now();
            p.frames++;
            if (now < p.until) {
              p.handle = v.requestVideoFrameCallback(arm);
            } else {
              p.handle = 0;
              p.running = false;
            }
          };
          p.handle = v.requestVideoFrameCallback(arm);
        }
      }
      let ahead = 0;
      const t = v.currentTime;
      for (let i = 0; i < v.buffered.length; i++) {
        if (v.buffered.start(i) <= t + 0.05 && v.buffered.end(i) >= t - 0.05)
          ahead = Math.max(0, v.buffered.end(i) - t);
      }
      return { time: t, duration: Number.isFinite(v.duration) ? v.duration : null, at: Date.now(), readyState: v.readyState, seeking: v.seeking,
               paused: v.paused, rate: v.playbackRate, bufferedAhead: ahead, serial: p.serial,
               presented: v.requestVideoFrameCallback ? p.frames : null };
    })()
    """

    public struct Frame: Sendable {
        /// Raw element time proves progression independently of IPC jitter.
        public let mediaTime: Double
        public let duration: Double?
        public let time: Double
        public let rate: Double
        public let readyState: Int
        public let seeking: Bool
        public let paused: Bool
        public let bufferedAhead: Double
        public let presented: Int?
        public let seekSerial: Int

        public init?(status: [String: Any], now: Date) {
            guard let time = status["time"] as? Double, time.isFinite, time >= 0,
                  let rate = status["rate"] as? Double, rate.isFinite, rate > 0,
                  let readyState = status["readyState"] as? Int,
                  let seeking = status["seeking"] as? Bool, let paused = status["paused"] as? Bool,
                  let stamp = status["at"] as? Double, let serial = status["serial"] as? Int,
                  let ahead = status["bufferedAhead"] as? Double else { return nil }
            let age = now.timeIntervalSince1970 - stamp / 1000
            guard (-0.02...0.25).contains(age) else { return nil }
            duration = (status["duration"] as? Double).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            mediaTime = time
            self.time = time + (paused || seeking ? 0 : max(0, age) * rate)
            self.rate = rate
            self.readyState = readyState
            self.seeking = seeking
            self.paused = paused
            bufferedAhead = ahead
            presented = status["presented"] as? Int
            seekSerial = serial
        }
    }
}
