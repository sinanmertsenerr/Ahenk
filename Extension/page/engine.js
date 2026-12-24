// Ahenk browser bridge, page world: reads what the tab plays (the site's
// Media Session data, its media elements and the site profile in
// page/sites.js), reports changes to the extension, and carries out
// Ahenk's commands and requests. Talks to content/relay.js through
// window.postMessage; never to the network.
//
// An updated extension puts its scripts into the pages that are open (see
// background.js): the engine that ran here steps down (`retire`) and this
// one goes on with the page's hooks, so a tab that plays needs no reload.
(function () {
  'use strict';
  const before = window.__ahenkEngine;
  // An engine from before 1.5.0 cannot step down: the page keeps its
  // scripts until it loads again.
  if (before === true || !window.__ahenkHooks || !window.__ahenkSites || !window.AhenkCommon) return;
  if (before && typeof before.retire === 'function') {
    try {
      before.retire();
    } catch (_) {
      // It is gone either way: its messages are no longer answered.
    }
  }
  const C = window.AhenkCommon;
  const L = window.AhenkLyrics;
  const S = window.AhenkSound;
  const hooks = window.__ahenkHooks;
  const profile = window.__ahenkSites.forHost(location.hostname);
  if (!profile) return;
  const { $, until, wait } = window.__ahenkSites.helpers;
  const site = profile.id;

  // The speed Ahenk asked this tab to play at (its sound effects); null
  // when it asked for none, and the tab's own speed is left alone.
  let wantedRate = null;

  // MARK: Messages to the extension

  /** True once a newer engine took this page over. */
  let retired = false;

  function post(message) {
    if (retired) return;
    window.postMessage({ __ahenk: 'page', message }, location.origin);
  }

  // MARK: Reading

  function sessionMetadata() {
    const metadata = navigator.mediaSession && navigator.mediaSession.metadata;
    if (!metadata || !metadata.title) return null;
    return {
      title: String(metadata.title || ''),
      artist: String(metadata.artist || ''),
      album: String(metadata.album || ''),
      artwork: C.bestArtwork(metadata.artwork),
    };
  }

  function mediaElements() {
    const known = hooks.state.media.slice();
    for (const element of document.querySelectorAll('video, audio')) if (!known.includes(element)) known.unshift(element);
    return known.filter((element) => element.isConnected || hooks.state.media.includes(element));
  }

  /** The element that plays (or played last). */
  function activeElement() {
    const elements = mediaElements();
    const playing = elements.filter((element) => !element.paused && !element.ended && element.readyState >= 2);
    if (playing.length) return playing[playing.length - 1];
    const loaded = elements.filter((element) => !element.paused && !element.ended && element.readyState > 0);
    if (loaded.length) return loaded[loaded.length - 1];
    const waiting = elements.find((element) => !element.paused && !element.ended);
    if (waiting) return waiting;
    const used = hooks.state.media.slice().reverse().find((element) => element.currentSrc || element.src);
    return used || null;
  }

  function call(fn, fallback) {
    try {
      const value = fn();
      return value === undefined ? fallback : value;
    } catch (_) {
      return fallback;
    }
  }

  function has(handler) {
    return hooks.state.handlers.has(handler);
  }

  function control(name) {
    const selectors = profile.buttons && profile.buttons[name];
    return selectors ? $(selectors) : null;
  }

  let previousVideo = null;
  let timeline = null;

  // During SPA navigation getVideoData can switch before either clock.
  // Qualify the clocks independently: one resetting must not let the other
  // put the previous recording back on screen. Time alone is never proof.
  function onTimeline(id, source, position, timing) {
    if (!Number.isFinite(position) || position < 0) return false;
    if (!previousVideo || !id) return true;
    if (previousVideo.id !== id && timeline?.id !== id) {
      timeline = { id, old: previousVideo, ready: new Set() };
    }
    if (timeline?.id !== id || timeline.ready.has(source)) return true;
    const old = timeline.old;
    const elapsed = Math.max(0, Date.now() - old.sampledAt) / 1000;
    const reset = position < 3 && (old.position >= 3 || position < old.position || position === 0);
    // Also allow a deep link / resumed song when the new duration is
    // confirmed and its clock is outside the old playhead's path.
    const distinct = !timing?.durationMismatch && !timing?.idMismatch && timing?.liveDataReady
      && (position < old.position - 2.5 || position > old.position + elapsed * (old.rate || 1) + 2.5);
    if (!reset && !distinct) return false;
    timeline.ready.add(source);
    return true;
  }

  let transitionSince = 0;
  let transitionTrackId = null;
  let transitioning = false;
  let loadingTrack = null;

  // The Music bar can keep a featured-artist credit that getVideoData
  // omits. Keep version qualifiers (live, remix, etc.) significant.
  function titleKey(title) {
    return C.normalize(String(title || '').replace(/\s*[(\[]\s*(?:feat\.?|ft\.?|featuring)\s+[^)\]]+[)\]]\s*$/i, ''));
  }

  function read() {
    transitioning = false;
    const timing = profile.timing ? call(() => profile.timing(), null) : null;
    const element = timing?.video || activeElement();
    // Injection into a tab already playing missed its initial play event.
    if (element && !element.paused && !hooks.state.media.includes(element)) hooks.remember(element);
    const now = Date.now();
    const sessionState = navigator.mediaSession ? navigator.mediaSession.playbackState : 'none';
    const positionState = hooks.state.position;
    const isYouTube = site === 'youtube' || site === 'youtubeMusic';
    const trackId = timing?.videoId || (profile.trackId && call(() => profile.trackId(), null)) || undefined;
    let session = sessionMetadata();
    let own = profile.meta ? call(() => profile.meta(), null) : null;
    if (isYouTube) {
      if (timing?.transitioning) {
        if (!transitionSince || (trackId && transitionTrackId !== trackId)) {
          transitionSince = now;
          transitionTrackId = trackId || null;
        }
        // Keep transition suppression strictly bounded: on YouTube Music SPA,
        // getPlayerResponse().videoDetails.videoId can lag or stay stale
        // indefinitely relative to live getVideoData(). Once getVideoData() +
        // live duration are playing (or the brief 800 ms grace expires), report
        // the live track while musicVideoType() safely omits the stale type.
        const liveReady = timing.idMismatch && timing.liveDataReady && timing.playing;
        if (!liveReady && now - transitionSince < 800) {
          transitioning = true;
          return null;
        }
      } else {
        transitionSince = 0;
        transitionTrackId = null;
      }
      // The bar and MediaSession update independently of the player. Never
      // fill a new player's album, artwork or artist from the previous song.
      const title = timing?.title;
      if (title && own && titleKey(own.title) !== titleKey(title)) own = null;
      const expected = title || own?.title;
      if (session && expected && titleKey(session.title) !== titleKey(expected)) session = null;
      if (!own && title) own = { title, artist: C.cleanYouTubeArtist(timing.author), album: '' };
      if (trackId && previousVideo && previousVideo.id !== trackId) {
        if (session && titleKey(session.title) === titleKey(previousVideo.title)) session = null;
        if (own && titleKey(own.title) === titleKey(previousVideo.title)) {
          own = title ? { title, artist: C.cleanYouTubeArtist(timing.author), album: '' } : null;
        }
        if (!session && !own) {
          if (!transitionSince || transitionTrackId !== trackId) {
            transitionSince = now;
            transitionTrackId = trackId;
          }
          if (now - transitionSince < 800) transitioning = true;
        }
      }
    }
    const meta = session || own;
    if (!meta || !meta.title) return null;
    if (session && own) {
      meta.artist = meta.artist || own.artist;
      meta.album = meta.album || own.album;
    }
    if (!meta.artwork && own && own.artwork) meta.artwork = own.artwork;

    let position;
    let duration;
    let rate = 1;
    let sampledAt = now;
    let coarseClock = false;
    // Whether it plays: the media element knows best, then the site's own
    // report to the system, then the site's controls.
    let playing;
    if (element) playing = !element.paused && !element.ended;
    else if (sessionState === 'playing' || sessionState === 'paused') playing = sessionState === 'playing';
    else playing = !!(timing && timing.playing);
    const stalled = timing?.buffering || (element && (!isYouTube || element.isConnected)
      && (element.readyState < 2 || element.seeking || (element.readyState < 3 && hooks.state.stalled?.has(element))));
    if (stalled) playing = false;
    // A new id often spends only one poll in buffering. Coalesce that
    // transition without delaying a pause or a seek on the current song.
    if (site === 'youtubeMusic' && last?.state === 'playing' && last.trackId && trackId
        && trackId !== last.trackId && timing?.buffering && !timing.ad && !timing.transitioning) {
      if (loadingTrack?.id !== trackId) loadingTrack = { id: trackId, since: now };
      if (now - loadingTrack.since < 250) {
        transitioning = true;
        return null;
      }
    } else {
      loadingTrack = null;
    }
    const matchesDuration = element && Number.isFinite(element.duration) && element.duration > 0
      && (!timing?.duration || Math.abs(element.duration - timing.duration) <= 2.5);
    if (isYouTube && timing) {
      duration = timing.duration;
      playing = !!timing.playing && !stalled;
      const direct = !timing.ad && duration && matchesDuration && element.isConnected
        && !element.seeking && element.readyState >= 2 && element.localName === 'video';
      if (direct) {
        const time = element.currentTime;
        sampledAt = Date.now();
        if (onTimeline(trackId, 'video', time, timing)) position = time;
        if (element.paused || element.ended) playing = false;
      }
      if (position === undefined && timing.known
          && (timing.ad || onTimeline(trackId, 'player', timing.position, timing))) {
        position = timing.position;
        sampledAt = timing.sampledAt;
      }
    } else if (positionState && positionState.duration > 0
        && (hooks.state.positionSetAt ?? hooks.state.positionAt) >= hooks.state.metadataAt - 1000) {
      sampledAt = Date.now();
      const elapsed = playing && hooks.state.positionRunning !== false
        ? Math.max(0, sampledAt - hooks.state.positionAt) / 1000 * (positionState.playbackRate || 1) : 0;
      position = Math.min(positionState.duration, positionState.position + elapsed);
      duration = positionState.duration;
      rate = positionState.playbackRate || 1;
    } else if (matchesDuration) {
      position = element.currentTime;
      sampledAt = Date.now();
      duration = element.duration;
      rate = element.playbackRate || 1;
    } else if (timing && Number.isFinite(timing.position)) {
      position = timing.position;
      duration = timing.duration;
      coarseClock = !!timing.coarseClock;
    }
    if (isYouTube && !timing && !onTimeline(trackId, 'fallback', position, timing)) position = undefined;
    if (duration === undefined && timing && timing.duration) duration = timing.duration;
    if (element) {
      // The site starts every song at its own speed again: put Ahenk's back.
      const correction = C.rateCorrection(wantedRate, element.playbackRate);
      if (correction !== null) call(() => { element.playbackRate = correction; }, null);
      // Whatever told the position, the element knows how fast it moves.
      const actual = element.playbackRate;
      if (rate === 1 && Number.isFinite(actual) && actual > 0) rate = actual;
    }

    const can = [];
    if (has('play') || has('pause') || (profile.api && profile.api.play) || control('playPause') || element) can.push('playPause');
    if (has('nexttrack') || control('next') || (profile.api && profile.api.next)) can.push('next');
    if (has('previoustrack') || control('previous') || (profile.api && profile.api.previous)) can.push('previous');
    if (has('seekto') || (profile.api && profile.api.seek) || (element && Number.isFinite(element.duration))) can.push('seek');
    const liked = profile.liked ? call(() => profile.liked(), null) : null;
    const shuffle = profile.shuffle ? call(() => profile.shuffle(), null) : null;
    const repeat = profile.repeat ? call(() => profile.repeat(), null) : null;
    if (shuffle !== null) can.push('shuffle');
    if (repeat !== null) {
      can.push('repeat');
      if ((profile.repeatModes || []).includes('one')) can.push('repeatOne');
    }
    if (liked !== null) can.push('like', 'unlike');
    if (profile.search) can.push('search');
    if (profile.playlists) can.push('playlists');
    if (profile.queue) {
      can.push('queue');
      if (profile.queue.remove) can.push('queueEdit');
    }
    const volume = readVolume(element);
    if (volume !== null) can.push('volume');
    if (element) can.push('rate');
    if (heldSound(element)) can.push('sound');
    if (profile.clip && profile.network && call(() => profile.network(), null)) can.push('clip');

    return {
      site,
      url: location.href,
      title: meta.title,
      artist: meta.artist,
      album: meta.album,
      artwork: meta.artwork || undefined,
      duration: Number.isFinite(duration) && duration > 0 ? duration : undefined,
      position: Number.isFinite(position) ? Math.max(0, position) : undefined,
      sampledAt,
      coarseClock,
      rate: playing ? rate : 0,
      state: playing ? 'playing' : 'paused',
      liked: liked === null ? undefined : liked,
      shuffle: shuffle === null ? undefined : shuffle,
      repeat: repeat === null ? undefined : repeat,
      trackId,
      trackUrl: isYouTube && trackId ? C.siteURL(site, 'track', trackId)
        : (profile.trackUrl && call(() => profile.trackUrl(), null)) || undefined,
      kind: profile.kind ? call(() => profile.kind(meta), 'music') : 'music',
      musicVideoType: (profile.musicVideoType && call(() => profile.musicVideoType(), null)) || undefined,
      can,
      volume: volume === null ? undefined : volume,
    };
  }

  function readVolume(element) {
    if (profile.api && profile.api.volume) {
      const value = call(() => profile.api.volume(), null);
      if (value !== null) return value;
    }
    if (profile.volume) {
      const value = call(() => profile.volume(), null);
      if (value !== null) return value;
    }
    return null;
  }

  // MARK: Reporting

  let last = null;
  let lastSentAt = 0;
  let recoveryUntil = 0;
  let reported = false;
  let timer = null;

  function report(force) {
    if (retired) return;
    const state = read();
    const now = Date.now();
    if (!state) {
      if (transitioning) {
        schedule();
        return;
      }
      if (reported) post({ kind: 'gone' });
      reported = false;
      last = null;
      return;
    }
    if ((site === 'youtubeMusic' || site === 'youtube') && state.trackId
        && state.kind !== 'advertisement' && Number.isFinite(state.position)) {
      previousVideo = { id: state.trackId, title: state.title, position: state.position, sampledAt: state.sampledAt, rate: state.rate };
    }
    captions(state);
    if (!last || last.trackId !== state.trackId || last.title !== state.title || last.state !== state.state
        || (!Number.isFinite(last.position) && Number.isFinite(state.position))) recoveryUntil = now + 10000;
    const interval = state.coarseClock ? 10000 : lastSentAt < recoveryUntil ? 2000 : 5000;
    const due = state.state === 'playing' && now - lastSentAt >= interval;
    if (force || !reported || due || C.noticeableChange(last, state, now)) {
      post({ kind: 'state', state });
      last = state;
      lastSentAt = now;
      reported = true;
    }
  }

  function schedule() {
    clearTimeout(timer);
    if (retired) return;
    const playing = last && last.state === 'playing';
    const delay = transitioning ? 250 : playing ? 1000 : document.hidden ? 5000 : 2000;
    timer = setTimeout(() => {
      report(false);
      schedule();
    }, delay);
  }

  let pending = null;
  const unsubscribe = hooks.subscribe((reason) => {
    if (reason) {
      clearTimeout(pending);
      pending = null;
      if (reason === 'seeked' || reason === 'playing') recoveryUntil = Date.now() + 10000;
      report(false);
      schedule();
    } else if (!pending) {
      pending = setTimeout(() => {
        pending = null;
        report(false);
      }, 120);
    }
  });
  const onVisibility = () => schedule();
  document.addEventListener('visibilitychange', onVisibility);

  // MARK: Lyrics the site loads for itself

  const onJSON = {
    wants: (url) => L.wants(site, url),
    deliver(url, json) {
      const found = L.extract(site, url, json);
      // What plays right now (the last report may still name the song
      // before: a site loads the new song's lyrics as soon as it changes).
      const current = read() || last;
      if (!found || !current) return;
      if (found.trackId && current.trackId && String(found.trackId) !== String(current.trackId)) return;
      const lastLine = found.lines[found.lines.length - 1];
      if (current.duration && lastLine && lastLine.start > current.duration + 2) return;
      post({
        kind: 'lyrics',
        song: { title: current.title, artist: current.artist, album: current.album, duration: current.duration, trackId: current.trackId },
        lines: found.lines,
      });
    },
  };
  hooks.state.onJSON = onJSON;

  // MARK: A video's own captions as lyrics

  // YouTube and YouTube Music: a music video often carries captions its
  // uploader wrote, timed for this very video (the lyrics catalogs time
  // the album's recording, which a video with an intro runs ahead of).
  // Asked once per video, from the player's own data; nothing is clicked.
  let captionsFor = null;
  /** The video `captions` last asked about, while its answer was pending. */
  let captionsAsking = null;

  /** A video's captions as `{lines, heard}`, read from the player's own
   *  data, or null when the player does not hold this video (or it has no
   *  captions). The door the player itself uses: the same data the report
   *  presses in, asked by Ahenk for one video. */
  async function readCaptions(videoId) {
    if (site !== 'youtubeMusic' && site !== 'youtube') return null;
    if (C.youtubeVideoId(videoId) !== videoId) return null;
    const player = document.getElementById('movie_player');
    let response = player && typeof player.getPlayerResponse === 'function' ? call(() => player.getPlayerResponse(), null) : null;
    if (!response || !response.videoDetails || response.videoDetails.videoId !== videoId) {
      response = null;
      if (profile.player) {
        try {
          response = await profile.player(videoId);
        } catch (_) {
          response = null;
        }
      }
    }
    if (!response || !response.videoDetails || response.videoDetails.videoId !== videoId) return null;
    const list = response.captions && response.captions.playerCaptionsTracklistRenderer && response.captions.playerCaptionsTracklistRenderer.captionTracks;
    // Captions somebody wrote are the lyrics; automatic ones only say
    // when each word is sung (Ahenk times the real lyrics with them).
    const written = L.pickCaptionTrack(list, navigator.language);
    const track = written || L.pickHeardTrack(list);
    if (!track) return null;
    const heard = !written;
    try {
      const answer = await fetch(track.baseUrl + (track.baseUrl.indexOf('?') === -1 ? '?' : '&') + 'fmt=json3', { credentials: 'include' });
      if (!answer.ok) return null;
      const json = await answer.json();
      const lines = json && (heard ? L.fromYouTubeAutoCaptions(json) : L.fromYouTubeCaptions(json));
      return lines && lines.length ? { lines, heard } : null;
    } catch (_) {
      return null;
    }
  }

  function captions(state) {
    if (site !== 'youtubeMusic' && site !== 'youtube') return;
    if (!state || !state.trackId || state.kind !== 'music' || captionsFor === state.trackId) return;
    const asked = state.trackId;
    // Asked by Ahenk just now: its answer is the report's.
    if (captionsAsking === asked) return;
    const player = document.getElementById('movie_player');
    const response = player && typeof player.getPlayerResponse === 'function' ? call(() => player.getPlayerResponse(), null) : null;
    // The player still shows the video before: the next report asks again.
    if (!response || !response.videoDetails || response.videoDetails.videoId !== asked) return;
    captionsFor = asked;
    readCaptions(asked)
      .then((found) => {
        const current = read() || last;
        if (!found || !current || current.trackId !== asked) return;
        const lines = found.lines;
        const lastLine = lines[lines.length - 1];
        if (current.duration && lastLine && lastLine.start > current.duration + 2) return;
        post({
          kind: 'lyrics',
          heard: found.heard || undefined,
          song: { title: current.title, artist: current.artist, album: current.album, duration: current.duration, trackId: current.trackId },
          lines,
        });
      })
      .catch(() => {});
  }

  // MARK: The sound the player holds ahead

  /** The audio stream the tab's player was handed for what it plays (see
   *  page/hooks.js), or null: another site, a page that loaded before the
   *  extension, a stream whose beginning is not known. */
  function heldSound(element) {
    if (!S || !hooks.sound || (site !== 'youtubeMusic' && site !== 'youtube')) return null;
    return call(() => hooks.sound.held(element), null);
  }

  /** The stream as 16 kHz mono samples from its `start`. Decoded by the
   *  browser, and again only once more of it arrived. */
  async function heldSamples(held) {
    const known = held.decoded;
    if (known && known.run === held.run && known.bytes === held.bytes) return known.samples;
    const run = held.run;
    const bytes = held.bytes;
    const context = new OfflineAudioContext({ numberOfChannels: 1, length: 1, sampleRate: S.RATE });
    const buffer = await context.decodeAudioData(S.stream(held).buffer);
    const channels = [];
    for (let i = 0; i < buffer.numberOfChannels; i += 1) channels.push(buffer.getChannelData(i));
    const samples = S.mono(channels);
    held.decoded = { run, bytes, samples };
    return samples;
  }

  /** `job.seconds` of the playing video's sound from `job.from` (seconds
   *  of the video), or from where the held stream begins. Without
   *  `samples` in the answer the player does not hold that much yet. */
  async function readSound(job) {
    const now = read();
    const wanted = job.song && job.song.trackId;
    if (!now || (wanted && String(wanted) !== String(now.trackId || ''))) return { ok: false, error: 'another song plays' };
    const element = activeElement();
    const held = heldSound(element);
    if (!held) return { ok: false, error: 'no sound is held here' };
    // An advertisement plays through the same player.
    if (now.kind === 'advertisement' || $('.html5-video-player.ad-showing')) return { ok: true, sound: {} };
    const seconds = Math.max(1, Math.min(15, Number(job.seconds) || 10));
    const from = Math.max(Number(job.from) || 0, held.start);
    const sound = { from: held.start, until: held.until };
    if (held.until < from + seconds - 0.05) return { ok: true, sound };
    const run = held.run;
    const samples = await heldSamples(held);
    // A seek while it was decoded: what was read is of another stretch.
    if (held.run !== run) return { ok: true, sound: {} };
    const piece = S.cut(held.start, samples, from, seconds);
    if (!piece) return { ok: true, sound };
    return { ok: true, sound: Object.assign(sound, { start: piece.start, rate: S.RATE, samples: S.pcm16(piece.samples) }) };
  }

  // MARK: Commands

  function invoke(action, details) {
    const handler = hooks.state.handlers.get(action);
    if (!handler) return false;
    try {
      handler(Object.assign({ action }, details || {}));
      return true;
    } catch (_) {
      return false;
    }
  }

  /** Presses play or pause the way the site has it. True when something
   *  was pressed; whether the page then plays is another matter. */
  async function press(on) {
    if (invoke(on ? 'play' : 'pause')) return true;
    if (profile.api && (on ? profile.api.play : profile.api.pause) && call(() => (on ? profile.api.play() : profile.api.pause()), false)) return true;
    const specific = control(on ? 'play' : 'pause');
    if (specific && (specific.click(), true)) return true;
    const toggle = control('playPause');
    if (toggle) {
      toggle.click();
      return true;
    }
    const element = activeElement();
    if (!element) return false;
    try {
      if (on) await element.play();
      else element.pause();
      return true;
    } catch (_) {
      return false;
    }
  }

  // MARK: Starting sound

  // A browser may let a page start sound only from a click: WebKit does,
  // until the page's player was once started by one. A start the page asks
  // for by itself is then refused and what it shows stays still, which is
  // every pick and every Play from Ahenk in a page nobody clicked in (a tab
  // that just opened, was loaded again or woke up). The extension's own
  // script in the page counts as that click (background.js runs `take` and
  // `start` so), and it is asked for one when the page alone could not.

  function isPlaying() {
    return (read() || {}).state === 'playing';
  }

  /** True when the browser refused the page a start since `since` (ms). */
  function refusedSince(since) {
    return (hooks.state.refusedAt || 0) >= since;
  }

  /** Waits until the page plays: false when the browser refused it a start
   *  since `since`, or after `limit` ms. */
  async function started(since, limit) {
    const end = Date.now() + limit;
    for (;;) {
      if (isPlaying()) return true;
      if (refusedSince(since) || Date.now() >= end) return false;
      await wait(50);
    }
  }

  /** The element that holds what the page would play. */
  function heldElement() {
    return activeElement() || mediaElements().find((element) => element.currentSrc || element.src) || null;
  }

  /**
   * Starts what the page holds, all in this very call: the extension runs
   * it as its own script, which the browser counts as the user's click,
   * and only what happens before the call returns is covered by that. In
   * ways that cannot stop a song: the site's own play, then the element
   * itself where that did not reach it, and a button that also pauses only
   * when there is nothing else.
   */
  function start() {
    if (retired) return false;
    if (isPlaying()) return true;
    let asked = invoke('play') || !!(profile.api && profile.api.play && call(() => profile.api.play(), false));
    if (!asked) {
      const button = control('play');
      if (button) {
        button.click();
        asked = true;
      }
    }
    const element = heldElement();
    if (element && element.paused && (element.currentSrc || element.src)) {
      try {
        const playing = element.play();
        if (playing && typeof playing.then === 'function') playing.then(undefined, () => {});
        asked = true;
      } catch (_) {
        // The site's own way is all there is.
      }
    }
    if (!asked) {
      const toggle = control('playPause');
      if (toggle) {
        toggle.click();
        asked = true;
      }
    }
    return asked;
  }

  /** Requests for the extension's start that wait for its word, by id. */
  const leaves = new Map();
  let leaveCount = 0;

  /** Asks the extension to start the page as a click would (`start`, run
   *  by background.js). True once it says it did. */
  function askLeave() {
    return new Promise((resolve) => {
      leaveCount += 1;
      const id = 'leave' + leaveCount;
      const timer = setTimeout(() => {
        leaves.delete(id);
        resolve(false);
      }, 1500);
      leaves.set(id, (ok) => {
        clearTimeout(timer);
        leaves.delete(id);
        resolve(!!ok);
      });
      post({ kind: 'leave', id });
    });
  }

  /** Plays or pauses. True when the page then does what was asked: a
   *  start is looked at, and one the page may not make itself is made with
   *  the extension's leave. */
  async function setPlaying(on) {
    const now = read();
    if (now && (now.state === 'playing') === on) return true;
    if (!on) return press(false);
    const since = Date.now();
    const pressed = await press(true);
    if (await started(since, pressed ? 700 : 0)) return true;
    if (await askLeave()) return !!(await until(isPlaying, 2500, 50));
    return isPlaying();
  }

  /** After the page was asked for sound some other way (a row pressed, the
   *  next song): true when it plays within `limit` ms, with the
   *  extension's leave where the browser refused the page. */
  async function soundFollows(since, limit) {
    if (await started(since, limit)) return true;
    return refusedSince(since) ? setPlaying(true) : false;
  }

  function skip(forward) {
    const since = Date.now();
    let done = false;
    if (invoke(forward ? 'nexttrack' : 'previoustrack')) done = true;
    else {
      const button = control(forward ? 'next' : 'previous');
      if (button) {
        button.click();
        done = true;
      } else {
        const api = profile.api && (forward ? profile.api.next : profile.api.previous);
        done = api ? call(api, false) : false;
      }
    }
    // The next song is the page's own start: refused, it gets the leave.
    if (done) soundFollows(since, 2500).catch(() => {});
    return done;
  }

  function seek(seconds) {
    if (!Number.isFinite(seconds)) return false;
    const target = Math.max(0, seconds);
    if (invoke('seekto', { seekTime: target, fastSeek: false })) return true;
    if (profile.api && profile.api.seek && call(() => profile.api.seek(target), false)) return true;
    const element = activeElement();
    if (element && Number.isFinite(element.duration)) {
      element.currentTime = Math.min(target, element.duration);
      return true;
    }
    return false;
  }

  async function setVolume(value) {
    const volume = Math.max(0, Math.min(1, Number(value)));
    if (!Number.isFinite(volume)) return false;
    if (profile.api && profile.api.setVolume && call(() => profile.api.setVolume(volume), false)) return true;
    if (profile.setVolume && (await profile.setVolume(volume))) return true;
    const element = activeElement();
    if (!element) return false;
    element.volume = volume;
    return true;
  }

  /** Plays at `value` times the song's speed; 1 gives the tab its own speed back. */
  function setRate(value) {
    const rate = C.playbackRate(value);
    const element = activeElement();
    if (!element) return false;
    // Keep it over song changes, until Ahenk asks for the song's own speed.
    wantedRate = rate === 1 ? null : rate;
    element.playbackRate = rate;
    schedule();
    return true;
  }

  /** Whether the page holds something it could start. */
  function holdsSong() {
    return !!read() && (has('play') || !!(profile.api && profile.api.play) || !!control('play') || !!control('playPause') || !!heldElement());
  }

  /** Play in a page that has only just loaded (a tab woken for it, see
   *  background.js `wake`): waits until the page holds its song, and asks
   *  again while it still settles. */
  async function playWhenThere() {
    const end = Date.now() + 9000;
    await until(holdsSong, 8000, 100);
    for (;;) {
      if (await setPlaying(true)) return true;
      if (Date.now() >= end) return false;
      await wait(400);
    }
  }

  async function runCommand(message) {
    switch (message.command) {
      case 'play':
        return message.patient ? playWhenThere() : setPlaying(true);
      case 'pause':
        return setPlaying(false);
      case 'toggle': {
        const now = read();
        return setPlaying(!(now && now.state === 'playing'));
      }
      case 'next':
        return skip(true);
      case 'previous':
        return skip(false);
      case 'seek':
        return seek(Number(message.position));
      case 'shuffle':
        return profile.setShuffle ? !!(await profile.setShuffle(!!message.on)) : false;
      case 'repeat':
        return profile.setRepeat ? !!(await profile.setRepeat(String(message.mode || 'off'))) : false;
      case 'like':
        return profile.setLiked ? !!(await profile.setLiked(!!message.on)) : false;
      case 'volume':
        return setVolume(message.volume);
      case 'rate':
        return setRate(message.rate);
      default:
        return false;
    }
  }

  // MARK: Requests

  /** True once the tab plays something that matches `song`. */
  function playsSong(song) {
    const now = read();
    if (!now) return false;
    if (song.trackId && now.trackId && String(song.trackId) === String(now.trackId)) return true;
    return C.matchScore(song, now) >= 0.5;
  }

  /** Shows `url` in this page, without loading a new one, where the site
   *  can (`profile.show`): what plays goes on, the site has nothing to ask
   *  before leaving, and the browser lets the next song start by itself (a
   *  newly loaded page may play only after a click in it). True once the
   *  page is at that address. */
  async function showInPage(url, there) {
    if (!profile.show || !url || !call(() => profile.show(url), false)) return false;
    return !!(await until(() => C.sameAddress(location.href, url) || (!!there && there()), 3000, 100));
  }

  /** Whether the page's player holds the song with the site's ID `id`. */
  function holdsTrack(id) {
    return !!id && !!profile.trackId && String(call(() => profile.trackId(), '') || '') === String(id);
  }

  /** `since`: when the page was asked for the song (ms). A start the
   *  browser refused the page from then on is not waited for: it is made
   *  with the extension's leave at once (see "Starting sound"). */
  async function confirmStarted(song, since) {
    const matched = await until(() => playsSong(song), 10000, 100);
    if (!matched) return { ok: false, outcome: 'failed', error: 'another song plays' };
    let playing = await started(since || Date.now(), 2500);
    if (!playing) playing = (await setPlaying(true)) || !!(await until(isPlaying, 1500, 100));
    return playing ? { ok: true, outcome: 'started' } : { ok: true, outcome: 'opened' };
  }

  function rowSong(row) {
    const trackUrl = row.url || (row.trackId ? C.siteURL(site, 'track', row.trackId) : undefined);
    return { title: row.title, artist: row.artist || '', album: row.album || undefined, duration: row.duration || undefined, trackId: row.trackId || undefined, url: trackUrl || undefined, artwork: row.artwork || undefined };
  }

  async function playSong(job) {
    const song = job.song || {};
    if (!song.title) return { ok: false, outcome: 'failed', error: 'no song' };
    if (playsSong(song) && isPlaying()) return { ok: true, outcome: 'started' };
    const phase = job.phase || 1;
    const since = Date.now();
    // The site's own page opens the song it knows by ID, in place.
    let waited = false;
    // (A site may keep the address it was at while its player takes the
    // song, as YouTube Music does over a search: the player says so.)
    if (phase === 1 && song.trackId && profile.show && (await showInPage(C.siteURL(site, 'track', song.trackId), () => holdsTrack(song.trackId)))) {
      waited = true;
      const answer = await confirmStarted(song, since);
      if (answer.ok) return answer;
      // An advertisement first: the song follows it. Anything else (the
      // video is gone, or not for this listener): the site's search.
      if ((read() || {}).kind === 'advertisement') return { ok: true, outcome: 'opened' };
    }
    // The page already shows that very song (a tab opened on it, or a pick
    // repeated while it loads): it only has to start.
    if (!waited && holdsTrack(song.trackId)) {
      const answer = await confirmStarted(song, since);
      if (answer.ok || phase > 1) return answer;
    }
    const direct = profile.playByID ? call(() => profile.playByID(song), null) : null;
    if (direct) {
      if (location.href.split('?')[0] !== direct.split('?')[0]) {
        if (phase > 2) return { ok: false, outcome: 'failed', error: 'the track page did not open' };
        return { navigate: direct };
      }
      // The song's own page: wait for its play button, then press it.
      if (profile.trackPageButton) await until(() => profile.trackPageButton(), 8000);
      if (profile.trackPagePlay) profile.trackPagePlay();
      return confirmStarted(song, since);
    }
    if (!profile.search) return { ok: false, outcome: 'failed', error: 'the site cannot search' };
    const expected = C.siteURL(site, 'search', C.searchQuery(song));
    let best = null;
    if (phase === 1 && !C.sameAddress(location.href, expected)) {
      if (!(await showInPage(expected))) return { navigate: expected };
      // The page before may have been a search too: its rows stay until
      // the new ones arrive, so only a row that matches is waited for.
      best = await until(() => C.pickBest(song, profile.search.results() || [], 0.5), 10000, 300);
    } else {
      const results = await until(() => profile.search.results(), 10000, 300);
      best = C.pickBest(song, results || [], 0.5);
    }
    if (!best) return { ok: false, outcome: 'notFound' };
    best.play();
    return confirmStarted(Object.assign({}, song, { trackId: best.trackId || song.trackId }), since);
  }

  async function openPlaylist(job) {
    const lists = profile.playlists;
    if (lists.isOpen && lists.isOpen(job.playlistId)) return true;
    const link = lists.link ? lists.link(job.playlistId) : null;
    if (!link) return false;
    link.click();
    return !!(await until(() => lists.isOpen(job.playlistId) && lists.rows().length > 0, 8000, 250));
  }

  async function runRequest(job) {
    switch (job.request) {
      case 'play':
        return playSong(job);
      case 'playlists': {
        if (!profile.playlists) return { ok: false, error: 'no playlists here' };
        const lists = (await until(() => profile.playlists.read(), 2500, 250)) || [];
        return { ok: true, playlists: lists };
      }
      case 'playlistSongs': {
        if (!profile.playlists) return { ok: false, error: 'no playlists here' };
        if (!(await openPlaylist(job))) return { ok: false, error: 'the playlist is not reachable from this page' };
        return { ok: true, songs: profile.playlists.rows().slice(0, 200).map(rowSong) };
      }
      case 'playPlaylist': {
        if (!profile.playlists) return { ok: false, outcome: 'failed', error: 'no playlists here' };
        if (!(await openPlaylist(job))) {
          const phase = job.phase || 1;
          const lists = profile.playlists;
          // In place: the rows of a list shown before do not count.
          const inPlace = !!job.playlistUrl && phase === 1 && (await showInPage(job.playlistUrl));
          if (job.playlistUrl && phase === 1 && !inPlace) return { navigate: job.playlistUrl };
          if (!(await until(() => (!inPlace || !lists.isOpen || lists.isOpen(job.playlistId)) && lists.rows().length > 0, 8000))) return { ok: false, outcome: 'notFound' };
        }
        const rows = profile.playlists.rows();
        const row = Number.isInteger(job.index) ? rows[job.index] : null;
        const since = Date.now();
        if (row) row.play();
        else if (!profile.playlists.playAll()) return { ok: false, outcome: 'failed', error: 'no play button' };
        return (await soundFollows(since, 8000)) ? { ok: true, outcome: 'started' } : { ok: true, outcome: 'opened' };
      }
      case 'queue': {
        if (!profile.queue) return { ok: false, error: 'no queue here' };
        const items = profile.queue.read().slice(0, 200);
        return { ok: true, queue: items.map((item) => ({ index: item.index, current: !!item.current, song: rowSong(item) })) };
      }
      case 'playQueueItem': {
        const since = Date.now();
        const ok = !!(profile.queue && Number.isInteger(job.index) && (await profile.queue.play(job.index)));
        // The row is the page's own start: refused, it gets the leave.
        if (ok) soundFollows(since, 2500).catch(() => {});
        return { ok };
      }
      case 'removeQueueItem':
        return { ok: !!(profile.queue && profile.queue.remove && Number.isInteger(job.index) && (await profile.queue.remove(job.index))) };
      case 'volume': {
        const volume = readVolume(activeElement());
        return volume === null ? { ok: false } : { ok: true, volume };
      }
      case 'setVolume':
        return { ok: await setVolume(job.volume) };
      case 'sound':
        return readSound(job);
      case 'clip': {
        if (!profile.clip) return { ok: false, error: 'no-capability' };
        const clip = await profile.clip(String(job.videoId || ''), job.expectedSongId);
        return clip ? { ok: true, clip } : { ok: false, outcome: 'notFound' };
      }
      case 'captions': {
        const videoId = C.youtubeVideoId(String(job.videoId || ''));
        if (videoId !== job.videoId) return { ok: false, error: 'no such video' };
        captionsAsking = videoId;
        try {
          const found = await readCaptions(videoId);
          return found ? { ok: true, captions: found.lines } : { ok: false, error: 'the video has no captions to read' };
        } finally {
          captionsAsking = null;
        }
      }
      default:
        return { ok: false, error: 'unknown request' };
    }
  }

  // MARK: Messages from the extension

  /** Carries out a command or a job. Its answer: a `result`, or
   *  `navigating` for a job that loads another page (the page that comes
   *  goes on with it). */
  function carryOut(message) {
    if (message.kind === 'command') {
      return Promise.resolve(runCommand(message))
        .catch(() => false)
        .then((ok) => ({ kind: 'result', id: message.id, ok: !!ok }));
    }
    return Promise.resolve(runRequest(message.job || {}))
      .catch((error) => ({ ok: false, outcome: 'failed', error: String((error && error.message) || error) }))
      .then((answer) => {
        if (answer && answer.navigate) {
          setTimeout(() => {
            // A newer engine took the page over meanwhile: no page is
            // loaded for an answer that is nobody's.
            if (retired) return;
            // Ahenk's user picked this: the site does not ask about it.
            if (hooks.leaveQuietly) hooks.leaveQuietly();
            location.assign(answer.navigate);
          }, 80);
          return { kind: 'navigating', id: message.id, phase: (message.job || {}).phase };
        }
        return Object.assign({ kind: 'result', id: message.id }, answer);
      });
  }

  /** What was asked of this page, by the message's id, with the answer to
   *  come (kept for a while after). */
  const taken = new Map();

  /**
   * Takes a command or a job from the extension: through the relay, or
   * handed over by the extension's own script in this page (`take`), which
   * also reaches a page whose relay is gone and lets what is done before
   * the call returns start sound (see "Starting sound"). Carried out once,
   * however it arrives, and answered through the relay.
   */
  function accept(message) {
    if (retired || !message || (message.kind !== 'command' && message.kind !== 'job') || message.id === undefined) return false;
    const id = String(message.id);
    if (taken.has(id)) return true;
    const answer = carryOut(message).then((result) => {
      // A newer engine took the page over meanwhile: this answer is nobody's.
      if (retired || taken.get(id) !== answer) return null;
      post(result);
      if (result.kind === 'result') setTimeout(() => report(false), 150);
      return result;
    });
    taken.set(id, answer);
    setTimeout(() => { if (taken.get(id) === answer) taken.delete(id); }, 60000);
    return true;
  }

  /** The answer to a message this page took, when it is there (`null`: no
   *  such message here). The extension waits on it in its own script: a
   *  page the browser would put aside stays awake until its work is done,
   *  and the answer arrives even where the relay does not. */
  function settled(id) {
    return taken.get(String(id)) || null;
  }

  function onMessage(event) {
    if (retired || event.source !== window || !event.data || event.data.__ahenk !== 'ext') return;
    const message = event.data.message || {};
    if (message.kind === 'resync') {
      if (message.newSession) taken.clear();
      post({ kind: 'ready', site });
      report(true);
      return;
    }
    if (message.kind === 'left') {
      const waiting = leaves.get(message.id);
      if (waiting) waiting(message.ok);
      return;
    }
    accept(message);
  }
  window.addEventListener('message', onMessage);

  /** Steps down for the engine of an updated extension: nothing is read,
   *  reported or answered from here on. What the page plays is untouched. */
  function retire() {
    retired = true;
    clearTimeout(timer);
    clearTimeout(pending);
    window.removeEventListener('message', onMessage);
    document.removeEventListener('visibilitychange', onVisibility);
    if (typeof unsubscribe === 'function') unsubscribe();
    if (hooks.state.onJSON === onJSON) hooks.state.onJSON = null;
  }

  Object.defineProperty(window, '__ahenkEngine', {
    value: Object.freeze({ retire, take: accept, settled, start }),
    enumerable: false,
    configurable: true,
  });
  post({ kind: 'ready', site });
  report(true);
  schedule();
})();
