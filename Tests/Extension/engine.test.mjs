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
} = {}) {
  let clock = initialNow;
  const posted = [];
  const timers = new Map();
  let nextTimerId = 1;
  const messageListeners = [];

  const media = {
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
  };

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
    classList: { contains: () => false },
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
    networkManager: { fetch: async () => ({}) },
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
      hostname: 'music.youtube.com',
      origin: 'https://music.youtube.com',
      href: `https://music.youtube.com/watch?v=${videoId}`,
      pathname: '/watch',
      search: `?v=${videoId}`,
    },
    navigator: {
      language: 'en-US',
      mediaSession: {
        metadata: null,
        playbackState: 'none',
      },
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
        if (selector === 'video, audio') return [media];
        return [];
      },
      addEventListener() {},
      removeEventListener() {},
    },
    __ahenkHooks: {
      state: {
        media: [media],
        handlers: new Map(),
        position: null,
        positionAt: 0,
        metadataAt: 0,
        onJSON: null,
      },
      subscribe: () => () => {},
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
    'Extension/page/sites.js',
    'Extension/page/engine.js',
  ]) {
    vm.runInContext(readScript(script), context, { filename: script });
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
