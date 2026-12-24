// Page-engine regression tests (Extension/page/sites.js + Extension/page/engine.js):
// WebKit readyState === 2 playback detection and bounded YouTube SPA transition handling.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const repository = fileURLToPath(new URL('../../', import.meta.url));

function readScript(relPath) {
  return readFileSync(`${repository}${relPath}`, 'utf8');
}

function createYouTubeMusicEnv({
  hostname = 'music.youtube.com',
  withElement = true,
  videoId = 'ahenkLive01',
  title = 'Trap House',
  author = 'Nova Atlas',
  duration = 195,
  currentTime = 44.2,
  playerState = 1,
  responseVideoId = 'ahenkLive01',
  responseTitle = 'Trap House',
  responseAuthor = 'Nova Atlas',
  responseLengthSeconds = 195,
  responseMusicVideoType = 'MUSIC_VIDEO_TYPE_ATV',
  barTitle = null,
  barByline = null,
  readyState = 2,
  paused = false,
  ended = false,
  seeking = false,
  playbackRate = 1,
  initialNow = 1_762_700_000_000,
  networkFetch = async () => ({}),
} = {}) {
  let clock = initialNow;
  const posted = [];
  const timers = new Map();
  let nextTimerId = 1;
  const messageListeners = [];

  class Media extends EventTarget {
    play() { return Promise.resolve(); }
  }
  class Session {
    setPositionState() {}
    get playbackState() { return this.status || 'none'; }
    set playbackState(value) { this.status = value; }
    get metadata() { return this.meta; }
    set metadata(value) { this.meta = value; }
  }
  const media = Object.assign(new Media(), {
    localName: 'video',
    isConnected: true,
    paused,
    ended,
    seeking,
    readyState,
    currentTime,
    duration,
    playbackRate,
    currentSrc: 'blob:https://music.youtube.com/stream',
    src: '',
    volume: 1,
  });

  const state = {
    videoId,
    title,
    author,
    duration,
    currentTime,
    playerState,
    responseVideoId,
    responseTitle,
    responseAuthor,
    responseLengthSeconds,
    responseMusicVideoType,
    barTitle,
    barByline,
  };

  const player = {
    classList: { contains: () => !!state.ad },
    getPlayerState: () => state.playerState,
    getDuration: () => state.duration,
    getCurrentTime: () => state.currentTime,
    getVideoData: () => ({
      video_id: state.videoId,
      title: state.title,
      author: state.author,
    }),
    getPlayerResponse: () => ({
      videoDetails: {
        videoId: state.responseVideoId,
        title: state.responseTitle,
        author: state.responseAuthor,
        lengthSeconds: String(state.responseLengthSeconds),
        musicVideoType: state.responseMusicVideoType,
      },
    }),
  };

  const bar = {
    querySelector(selector) {
      if (selector === '.title' || selector === 'yt-formatted-string.title') {
        return state.barTitle ? { textContent: state.barTitle } : null;
      }
      if (selector === '.byline' || selector === '.subtitle') {
        return state.barByline ? { textContent: state.barByline } : null;
      }
      return null;
    },
  };

  const ytMusicApp = {
    networkManager: { fetch: networkFetch },
  };

  class FakeDate extends Date {
    constructor(...args) {
      if (args.length === 0) super(clock);
      else super(...args);
    }
    static now() {
      return clock;
    }
  }

  const context = {
    HTMLMediaElement: Media,
    MediaSession: Session,
    XMLHttpRequest: class { open() {} },
    Date: FakeDate,
    URL,
    URLSearchParams,
    console,
    Math,
    Number,
    String,
    Array,
    Object,
    Map,
    Set,
    Promise,
    CustomEvent: class CustomEvent {
      constructor(type, init) {
        this.type = type;
        this.detail = init?.detail;
      }
    },
    setTimeout(fn, delay) {
      const id = nextTimerId++;
      timers.set(id, { fn, at: clock + (delay || 0), delay: delay || 0 });
      return id;
    },
    clearTimeout(id) {
      timers.delete(id);
    },
    location: {
      hostname,
      origin: 'https://music.youtube.com',
      href: `https://music.youtube.com/watch?v=${videoId}`,
      pathname: '/watch',
      search: `?v=${videoId}`,
    },
    navigator: {
      language: 'en-US',
      mediaSession: new Session(),
    },
    document: {
      hidden: false,
      getElementById(id) {
        return id === 'movie_player' ? player : null;
      },
      querySelector(selector) {
        if (selector === 'ytmusic-player-bar') return state.barTitle ? bar : null;
        if (selector === 'ytmusic-app') return ytMusicApp;
        return null;
      },
      querySelectorAll(selector) {
        if (selector === 'video, audio' && withElement) return [media];
        return [];
      },
      addEventListener() {},
      removeEventListener() {},
    },
    postMessage(payload) {
      if (payload && payload.__ahenk === 'page') posted.push(payload.message);
    },
    addEventListener(type, fn) {
      if (type === 'message') messageListeners.push(fn);
    },
    removeEventListener(type, fn) {
      if (type === 'message') {
        const index = messageListeners.indexOf(fn);
        if (index !== -1) messageListeners.splice(index, 1);
      }
    },
  };
  context.window = context;
  context.globalThis = context;
  vm.createContext(context);

  for (const script of [
    'Extension/lib/common.js',
    'Extension/lib/lyrics.js',
    'Extension/lib/sound.js',
    'Extension/page/hooks.js',
    'Extension/page/sites.js',
    'Extension/page/engine.js',
  ]) {
    vm.runInContext(readScript(script), context, { filename: script });
    if (withElement && script.endsWith('hooks.js')) context.__ahenkHooks.remember(media);
  }
  const vmWindow = vm.runInContext('window', context);

  return {
    context,
    media,
    state,
    posted,
    advance(ms) {
      clock += ms;
    },
    async event(type) {
      media.dispatchEvent(new Event(type));
      await Promise.resolve();
    },
    poll(ms) {
      clock += ms;
      for (const [id, timer] of [...timers]) {
        if (timer.at <= clock && timers.delete(id)) timer.fn();
      }
    },
    resync() {
      for (const listener of messageListeners) {
        listener({ source: vmWindow, data: { __ahenk: 'ext', message: { kind: 'resync' } } });
      }
    },
    latestState() {
      const states = posted.filter((m) => m.kind === 'state');
      return states.length ? states[states.length - 1].state : null;
    },
    retire() {
      context.__ahenkEngine.retire();
    },
  };
}

test('WebKit readyState === 2 (HAVE_CURRENT_DATA) with !paused && !ended reports state playing', () => {
  const env = createYouTubeMusicEnv({
    videoId: 'ahenkWebK02',
    responseVideoId: 'ahenkWebK02',
    title: 'Glass Harbor',
    author: 'Nova Atlas',
    readyState: 2,
    paused: false,
    ended: false,
    seeking: false,
    playerState: 1,
  });
  try {
    const reported = env.latestState();
    assert.ok(reported, 'tab with readyState === 2 must be reported');
    assert.equal(reported.state, 'playing', 'WebKit readyState === 2 must report playing, not stalled/paused');
    assert.equal(reported.rate, 1);
    assert.equal(reported.trackId, 'ahenkWebK02');
    assert.equal(reported.musicVideoType, 'MUSIC_VIDEO_TYPE_ATV');

    // readyState === 1 (HAVE_METADATA) is genuinely stalled -> paused.
    env.media.readyState = 1;
    env.resync();
    assert.equal(env.latestState().state, 'paused', 'readyState < 2 must still be treated as stalled');

    // Restoring readyState === 2 while seeking is stalled; once seeking clears it reports playing again.
    env.media.readyState = 2;
    env.media.seeking = true;
    env.resync();
    assert.equal(env.latestState().state, 'paused', 'seeking element must report paused');

    env.media.seeking = false;
    env.resync();
    assert.equal(env.latestState().state, 'playing', 'readyState === 2 after seeking finishes must report playing');
  } finally {
    env.retire();
  }
});

test('persistent stale getPlayerResponse().videoDetails.videoId does not silence live YT Music tab', () => {
  const env = createYouTubeMusicEnv({
    videoId: 'ahenkNew002',
    title: 'Trap House',
    author: 'Shoreline Mafia',
    duration: 196,
    currentTime: 12.5,
    playerState: 1,
    // Stale getPlayerResponse still holds the previous song permanently!
    responseVideoId: 'ahenkOld001',
    responseTitle: 'Previous Song',
    responseAuthor: 'Old Artist',
    responseLengthSeconds: 240,
    responseMusicVideoType: 'MUSIC_VIDEO_TYPE_PODCAST_EPISODE',
    readyState: 2,
  });
  try {
    const reported = env.latestState();
    assert.ok(reported, 'live playing track with valid getVideoData() must not be silenced by stale getPlayerResponse');
    assert.equal(reported.trackId, 'ahenkNew002');
    assert.equal(reported.title, 'Trap House');
    assert.equal(reported.artist, 'Shoreline Mafia');
    assert.equal(reported.duration, 196);
    assert.equal(reported.state, 'playing');
    assert.equal(reported.kind, 'music', 'stale podcast response must not poison live track kind');
    assert.equal(reported.musicVideoType, undefined, 'musicVideoType must be omitted while responseId !== videoId');
    assert.ok(!env.posted.some((m) => m.kind === 'gone'), 'must never emit gone for a live playing tab');
  } finally {
    env.retire();
  }
});

test('stale idMismatch while paused and durationMismatch are strictly bounded to 800 ms grace', () => {
  // 1. Paused track with persistent stale getPlayerResponse videoId.
  const pausedMismatch = createYouTubeMusicEnv({
    videoId: 'ahenkNew003',
    title: 'Night Drive',
    author: 'Nova Atlas',
    duration: 210,
    playerState: 2, // paused
    paused: true,
    responseVideoId: 'ahenkOld001',
    responseMusicVideoType: 'MUSIC_VIDEO_TYPE_OMV',
    readyState: 2,
  });
  try {
    assert.equal(pausedMismatch.latestState(), null, 'briefly suppresses while transitioning within 800 ms');
    pausedMismatch.advance(400);
    pausedMismatch.resync();
    assert.equal(pausedMismatch.latestState(), null, 'still within 800 ms grace');

    pausedMismatch.advance(450); // total 850 ms
    pausedMismatch.resync();
    const afterGrace = pausedMismatch.latestState();
    assert.ok(afterGrace, 'must stop suppressing once 800 ms grace elapses');
    assert.equal(afterGrace.trackId, 'ahenkNew003');
    assert.equal(afterGrace.title, 'Night Drive');
    assert.equal(afterGrace.state, 'paused');
    assert.equal(afterGrace.musicVideoType, undefined);
  } finally {
    pausedMismatch.retire();
  }

  // 2. Persistent durationMismatch (stale lengthSeconds vs live player.getDuration()).
  const durationMismatch = createYouTubeMusicEnv({
    videoId: 'ahenkDur004',
    responseVideoId: 'ahenkDur004',
    title: 'Copper Moon',
    author: 'Lumen Vale',
    duration: 205,
    responseLengthSeconds: 215, // 10 s discrepancy
    playerState: 1,
    readyState: 2,
  });
  try {
    assert.equal(durationMismatch.latestState(), null, 'briefly holds during 800 ms grace for duration mismatch');
    durationMismatch.advance(850);
    durationMismatch.resync();
    const afterGrace = durationMismatch.latestState();
    assert.ok(afterGrace, 'live playing tab must not be dropped forever on durationMismatch');
    assert.equal(afterGrace.trackId, 'ahenkDur004');
    assert.equal(afterGrace.duration, 205, 'trusts live player.getDuration() after grace');
    assert.equal(afterGrace.state, 'playing');
  } finally {
    durationMismatch.retire();
  }
});

test('background soundRuns treats WebKit readyState >= 2 as playing', () => {
  const bg = readScript('Extension/background.js');
  assert.match(bg, /media\.readyState\s*>=\s*2/, 'background.js soundRuns must use readyState >= 2 for WebKit');
});

for (const hostname of ['www.youtube.com', 'music.youtube.com']) {
  test(hostname + ' prefers a live, validated video sample and respects the player state', () => {
    const env = createYouTubeMusicEnv({ hostname, currentTime: 20 });
    try {
      env.media.currentTime = 20.32;
      env.resync();
      assert.equal(env.latestState().position, 20.32);
      for (const [key, invalid] of Object.entries({ isConnected: false, seeking: true, readyState: 1, currentTime: NaN, duration: 198, localName: 'audio' })) {
        const original = env.media[key];
        env.media[key] = invalid;
        env.resync();
        assert.equal(env.latestState().position, 20, key);
        env.media[key] = original;
      }
      env.state.playerState = 3;
      env.resync();
      assert.equal(env.latestState().state, 'paused');
      env.state.ad = true;
      env.resync();
      assert.equal(env.latestState().kind, 'advertisement');
      assert.equal(env.latestState().position, 20);
    } finally {
      env.retire();
    }
  });
}

test('sample time is read beside currentTime, before expensive metadata and capability reads', () => {
  const env = createYouTubeMusicEnv();
  const before = env.context.Date.now();
  Object.defineProperty(env.media, 'currentTime', { get() { env.advance(87); return 10; } });
  env.resync();
  assert.equal(env.latestState().sampledAt, before + 87);
  env.retire();
});

test('urgent events bypass debounce, freeze on genuine stalls, ignore MSE network stalled, and report a paused 80 ms seek', async () => {
  const env = createYouTubeMusicEnv({ currentTime: 15 });
  // HTML5 'stalled' fires whenever MSE stops downloading ahead on a full buffer (readyState >= 3);
  // playback continues smoothly and MUST NOT report a fake pause.
  env.media.readyState = 4;
  await env.event('stalled');
  assert.equal(env.latestState().state, 'playing', 'MSE network stalled with readyState 4 must stay playing');
  assert.equal(env.latestState().rate, 1);

  for (const event of ['waiting', 'seeking']) {
    if (event === 'waiting') env.media.readyState = 2;
    else env.media.seeking = true;
    await env.event(event);
    assert.equal(env.latestState().state, 'paused', event);
    assert.equal(env.latestState().rate, 0);
    env.advance(2000);
    env.resync();
    assert.equal(env.latestState().position, 15);
    env.media.readyState = 4;
    env.media.seeking = false;
    await env.event(event === 'seeking' ? 'seeked' : 'playing');
    assert.equal(env.latestState().state, 'playing');
  }
  env.media.playbackRate = 1.5;
  await env.event('ratechange');
  assert.equal(env.latestState().rate, 1.5);
  env.media.paused = true;
  await env.event('pause');
  assert.equal(env.latestState().state, 'paused');
  env.media.currentTime = 15.08;
  await env.event('seeked');
  assert.equal(env.latestState().position, 15.08);
  env.retire();
});

test('direct clocks report drift on the next sample and refresh at 2 s then 5 s', async () => {
  const env = createYouTubeMusicEnv({ currentTime: 10 });
  const count = () => env.posted.filter((message) => message.kind === 'state').length;
  for (let second = 1; second <= 15; second++) {
    env.media.currentTime += 1;
    env.poll(1000);
    assert.equal(count(), 1 + Math.floor(Math.min(10, second) / 2) + (second === 15 ? 1 : 0));
  }
  for (const drift of [0.08, 0.3]) {
    env.media.currentTime += 1 + drift;
    env.poll(1000);
    assert.equal(env.latestState().position, env.media.currentTime);
  }
  env.media.currentTime = 75;
  await env.event('seeked');
  assert.equal(env.latestState().position, 75);
  env.media.currentTime = 77;
  env.poll(2000);
  assert.equal(env.latestState().position, 77);
  env.retire();
});

test('a new Music track skips transient buffering but reports a real stall after one poll', () => {
  for (const resumes of [true, false]) {
    const env = createYouTubeMusicEnv();
    const id = 'ahenkNew002';
    Object.assign(env.state, { videoId: id, responseVideoId: id, playerState: 3, title: 'Lake', currentTime: 0 });
    env.media.currentTime = 0;
    env.resync();
    assert.equal(env.latestState().trackId, 'ahenkLive01');
    env.advance(100);
    if (resumes) env.state.playerState = 1;
    env.resync();
    if (!resumes) env.poll(250);
    assert.equal(env.latestState().trackId, id);
    assert.equal(env.latestState().state, resumes ? 'playing' : 'paused');
    assert.equal(env.latestState().position, 0);
    assert.equal(env.posted.some(m => m.kind === 'gone'), false);
    env.retire();
  }
});

test('Music keeps featured credits but rejects metadata from a different version', () => {
  const env = createYouTubeMusicEnv({ title: 'Lake', barTitle: 'Lake (feat. North)', barByline: 'Atlas • Aurora • 2026' });
  assert.equal(env.latestState().title, 'Lake (feat. North)');
  env.state.title = 'Lake (Live)';
  env.resync();
  assert.equal(env.latestState().title, 'Lake (Live)');
  assert.equal(env.latestState().album, '');
  env.retire();
});

test('SPA navigation does not reuse the 122 s timeline, even past the metadata grace', () => {
  for (const first of ['video', 'player']) {
    const env = createYouTubeMusicEnv({ currentTime: 122 });
    Object.assign(env.state, { title: 'New song', videoId: 'ahenkNew002' });
    env.resync();
    env.advance(1000);
    env.resync();
    assert.equal(env.latestState().trackId, 'ahenkNew002');
    assert.equal(env.latestState().position, undefined);
    env.state.responseVideoId = env.state.videoId;
    env.advance(1000);
    env.state.currentTime = env.media.currentTime = 124;
    env.resync();
    assert.equal(env.latestState().position, undefined);
    if (first === 'video') env.media.currentTime = 0.12;
    else env.state.currentTime = 0.12;
    env.resync();
    assert.equal(env.latestState().position, 0.12);
    env.advance(1000);
    env.resync();
    assert.equal(env.latestState().position, 0.12);
    env.media.currentTime = 1.12;
    env.resync();
    assert.equal(env.latestState().position, 1.12);
    const leaked = env.posted.some(({ state }) => state?.trackId === 'ahenkNew002' && state.position >= 122);
    assert.equal(leaked, false);
    env.retire();
  }
});

for (const withElement of [true, false]) {
  test('MediaSession reanchors on ' + (withElement ? 'active element' : 'session') + ' pause and resume', async () => {
    const env = createYouTubeMusicEnv({ hostname: 'open.spotify.com', withElement });
    const session = env.context.navigator.mediaSession;
    session.metadata = { title: 'North', artist: 'Lake' };
    session.playbackState = 'playing';
    session.setPositionState({ position: 10, duration: 180, playbackRate: 1.5 });
    await Promise.resolve();
    env.advance(4000);
    if (withElement) {
      env.media.paused = true;
      await env.event('pause');
    } else {
      session.playbackState = 'paused';
      await Promise.resolve();
    }
    assert.equal(env.latestState().position, 16);
    env.advance(30000);
    env.resync();
    assert.equal(env.latestState().position, 16);
    if (withElement) {
      env.media.paused = false;
      await env.event('playing');
    } else {
      session.playbackState = 'playing';
      await Promise.resolve();
    }
    assert.equal(env.latestState().position, 16);
    env.advance(2000);
    env.resync();
    assert.equal(env.latestState().position, 19);
    env.retire();
  });
}

test('clip job forwards expectedSongId through engine and sites to select the exact counterpart', async () => {
  const renderer = (videoId, length, musicVideoType) => ({
    playlistPanelVideoRenderer: {
      videoId,
      lengthText: { runs: [{ text: length }] },
      ...(musicVideoType ? {
        navigationEndpoint: {
          watchEndpoint: {
            watchEndpointMusicSupportedConfigs: {
              watchEndpointMusicConfig: { musicVideoType },
            },
          },
        },
      } : {}),
    },
  });
  const nextResponse = {
    contents: [{
      playlistPanelVideoWrapperRenderer: {
        primaryRenderer: renderer('ahenkMock0V', '4:22', 'MUSIC_VIDEO_TYPE_OMV'),
        counterpart: [
          {
            counterpartRenderer: renderer('ahenkMock01', '3:34', 'MUSIC_VIDEO_TYPE_ATV'),
            segmentMap: { segment: [{ primaryVideoStartTimeMilliseconds: '10000', counterpartVideoStartTimeMilliseconds: '0', durationMilliseconds: '60000' }] },
          },
          {
            counterpartRenderer: renderer('ahenkMock02', '3:38', 'MUSIC_VIDEO_TYPE_ATV'),
            segmentMap: { segment: [{ primaryVideoStartTimeMilliseconds: '41000', counterpartVideoStartTimeMilliseconds: '613', durationMilliseconds: '120000' }] },
          },
          {
            counterpartRenderer: renderer('ahenkMock03', '3:40'),
            segmentMap: { segment: [{ primaryVideoStartTimeMilliseconds: '25000', counterpartVideoStartTimeMilliseconds: '500', durationMilliseconds: '90000' }] },
          },
        ],
      },
    }],
  };
  const fetched = [];
  const env = createYouTubeMusicEnv({
    networkFetch: async (path, body) => {
      fetched.push({ path, body });
      return nextResponse;
    },
  });
  try {
    const engine = env.context.__ahenkEngine;
    assert.equal(engine.take({ kind: 'job', id: 'clip-exact', job: { request: 'clip', site: 'youtubeMusic', videoId: 'ahenkMock0V', expectedSongId: 'ahenkMock02' } }), true);
    const exact = await engine.settled('clip-exact');
    assert.equal(exact.ok, true);
    assert.deepEqual(JSON.parse(JSON.stringify(exact.clip)), {
      videoId: 'ahenkMock0V',
      songId: 'ahenkMock02',
      songSeconds: 218,
      songVideoType: 'MUSIC_VIDEO_TYPE_ATV',
      segments: [{ video: 41, song: 0.613, duration: 120 }],
    });

    // Exact recording beats an earlier explicitly typed ATV counterpart.
    assert.equal(engine.take({ kind: 'job', id: 'clip-untyped', job: { request: 'clip', site: 'youtubeMusic', videoId: 'ahenkMock0V', expectedSongId: 'ahenkMock03' } }), true);
    const untyped = await engine.settled('clip-untyped');
    assert.equal(untyped.ok, true);
    assert.equal(untyped.clip.songId, 'ahenkMock03');
    assert.deepEqual(JSON.parse(JSON.stringify(untyped.clip.segments)), [{ video: 25, song: 0.5, duration: 90 }]);

    // Without expectedSongId, the first typed ATV counterpart wins.
    assert.equal(engine.take({ kind: 'job', id: 'clip-default', job: { request: 'clip', site: 'youtubeMusic', videoId: 'ahenkMock0V' } }), true);
    const fallback = await engine.settled('clip-default');
    assert.equal(fallback.ok, true);
    assert.equal(fallback.clip.songId, 'ahenkMock01');
    assert.equal(fetched.length, 3);
    assert.equal(fetched[0].path, '/next');
    assert.equal(fetched[0].body.videoId, 'ahenkMock0V');
  } finally {
    env.retire();
  }
});
