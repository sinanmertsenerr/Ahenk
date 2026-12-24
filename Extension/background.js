// Ahenk browser bridge, background (Chrome's service worker, Firefox's
// event page): keeps one WebSocket to Ahenk on this Mac (127.0.0.1, the
// first port of a small range that answers as Ahenk), reports the music
// tabs, and passes Ahenk's commands and requests to them.
//
// MV3 rules: the worker sleeps when idle, so the socket sends a ping every
// 20 s (Chrome 116+ counts WebSocket traffic as activity), the music tabs
// beat every 20 s, and an alarm wakes the worker every 30 s to reconnect.
'use strict';

if (typeof importScripts === 'function') {
  importScripts('lib/common.js', 'lib/protocol.js');
}

const ext = globalThis.browser || globalThis.chrome;
const P = globalThis.AhenkProtocol;
const C = globalThis.AhenkCommon;

/** tabId → { port, ready, state, site, windowId, active, lastActive, goneTimer, soundAskedAt } */
const tabs = new Map();
/** request id → { request, tabId, phase, waiting, timer } */
const jobs = new Map();
/** tabId → { message, timer }: a command that waits for a tab to wake. */
const waking = new Map();
/** tabId → true: a woken tab that stands in front of its window until its
 *  sound runs (see `bringForward`). */
const shown = new Map();
/** The ids of commands Ahenk waits for an answer to. An answer may come
 *  twice (through the relay and from the extension's own script): the
 *  first one is passed on. Jobs are kept in `jobs` the same way. */
const owed = new Set();

const bridge = {
  socket: null,
  status: 'idle', // idle, connecting, open
  port: null,
  lastFromApp: 0,
  attempt: 0,
  reconnectTimer: null,
  heartbeat: null,
  lastError: null,
  appVersion: null,
  /** The extension version the connected Ahenk carries, when it is newer than this one. */
  newerVersion: null,
};

const settings = { basePort: P.DEFAULT_PORT, profile: null, loaded: null };

/** What was done lately to reach a tab, newest last (the popup's status
 *  carries it, for whoever looks into a tab that did not start). */
const notes = [];
function note(text) {
  notes.push(new Date().toISOString().slice(11, 23) + ' ' + text);
  if (notes.length > 40) notes.shift();
}

function loadSettings() {
  if (!settings.loaded) {
    settings.loaded = ext.storage.local.get(['profile', 'basePort']).then(async (stored) => {
      settings.basePort = Number.isInteger(stored.basePort) ? stored.basePort : P.DEFAULT_PORT;
      settings.profile = typeof stored.profile === 'string' && stored.profile ? stored.profile : null;
      if (!settings.profile) {
        const bytes = new Uint8Array(12);
        crypto.getRandomValues(bytes);
        settings.profile = Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
        await ext.storage.local.set({ profile: settings.profile });
      }
    });
  }
  return settings.loaded;
}

function browserInfo() {
  const data = navigator.userAgentData;
  const brands = data && Array.isArray(data.brands) ? data.brands.map((b) => String(b.brand)) : [];
  const meaningful = brands.filter((b) => !/not.?a.?brand/i.test(b));
  const specific = meaningful.find((b) => !/^chromium$/i.test(b));
  const agent = navigator.userAgent || '';
  let name = specific || meaningful[0] || '';
  if (!name) name = /Firefox\//.test(agent) ? 'Firefox' : /Edg\//.test(agent) ? 'Microsoft Edge' : /Chrome\//.test(agent) ? 'Chromium' : 'Browser';
  const version = (agent.match(/(?:Firefox|Edg|Chrome)\/([\d.]+)/) || [])[1];
  return { name, version, brands: meaningful };
}

// MARK: The socket

function send(message) {
  if (bridge.status !== 'open' || !bridge.socket) return false;
  try {
    bridge.socket.send(JSON.stringify(message));
    return true;
  } catch (_) {
    return false;
  }
}

async function connect() {
  if (bridge.status !== 'idle') return;
  bridge.status = 'connecting';
  clearTimeout(bridge.reconnectTimer);
  await loadSettings();
  const ports = P.ports(settings.basePort);
  const manifest = ext.runtime.getManifest();
  const hello = P.hello({
    extensionVersion: manifest.version,
    extensionOrigin: ext.runtime.getURL('').replace(/\/$/, ''),
    browser: browserInfo(),
    profile: settings.profile,
  });

  const tryPort = (index) => {
    if (index >= ports.length) {
      bridge.status = 'idle';
      scheduleReconnect();
      return;
    }
    let socket;
    try {
      socket = new WebSocket('ws://127.0.0.1:' + ports[index]);
    } catch (_) {
      tryPort(index + 1);
      return;
    }
    let welcomed = false;
    const timeout = setTimeout(() => {
      if (!welcomed) socket.close();
    }, 3000);
    socket.onopen = () => socket.send(JSON.stringify(hello));
    socket.onmessage = (event) => {
      const message = P.parse(event.data);
      if (!message) return;
      bridge.lastFromApp = Date.now();
      if (!welcomed) {
        if (P.acceptsWelcome(message)) {
          welcomed = true;
          clearTimeout(timeout);
          opened(socket, ports[index], message);
        } else if (message.type === 'error') {
          bridge.lastError = String(message.message || message.code || 'refused');
        }
        return;
      }
      fromApp(message);
    };
    socket.onclose = () => {
      clearTimeout(timeout);
      if (welcomed) closed(socket);
      else tryPort(index + 1);
    };
    socket.onerror = () => {};
  };
  tryPort(0);
}

function opened(socket, port, welcome) {
  bridge.socket = socket;
  bridge.status = 'open';
  bridge.port = port;
  bridge.attempt = 0;
  bridge.lastError = null;
  bridge.appVersion = welcome.appVersion || null;
  takeUpNewer(welcome.extensionVersion);
  const every = Math.max(5, Math.min(60, Number(welcome.heartbeat) || P.HEARTBEAT)) * 1000;
  clearInterval(bridge.heartbeat);
  bridge.heartbeat = setInterval(() => {
    if (Date.now() - bridge.lastFromApp > P.SILENCE_LIMIT * 1000) {
      socket.close();
      return;
    }
    send(P.ping());
  }, every);
  // A worker may wake hours after its last sample. Let each page supply
  // its own first anchor, including paused tabs. Activation must not replay
  // the old state while a resync is in flight.
  for (const tab of tabs.values()) {
    tab.state = null;
    tab.resyncAt = Date.now();
    throughRelay(tab, { kind: 'resync', newSession: true });
  }
}

// MARK: A newer extension in Ahenk's folder

/**
 * Ahenk carries the extension in its own folder and says in its welcome
 * which version that is. When it is newer than this one, the browser
 * still runs the scripts it read before Ahenk was updated: the extension
 * takes itself up again, which reads the folder afresh (loaded unpacked)
 * or installs an update the store already has. Once per version: a
 * browser that keeps a copy of its own comes back as old as before, and
 * Ahenk then tells its user to reload the extension by hand.
 */
async function takeUpNewer(shipped) {
  const own = ext.runtime.getManifest().version;
  bridge.newerVersion = C.versionNewer(shipped, own) ? String(shipped) : null;
  if (!bridge.newerVersion) return;
  try {
    const stored = await ext.storage.local.get(['reloadedFor']);
    if (!C.takesUpNewer(shipped, own, stored.reloadedFor)) return;
    await ext.storage.local.set({ reloadedFor: bridge.newerVersion });
    if (typeof ext.runtime.requestUpdateCheck === 'function') {
      try {
        await ext.runtime.requestUpdateCheck();
      } catch (_) {
        // Not from a store, or asked too often.
      }
    }
    ext.runtime.reload();
  } catch (_) {
    // Without storage the reload could repeat forever: left to the user.
  }
}

function closed(socket) {
  if (bridge.socket !== socket) return;
  clearInterval(bridge.heartbeat);
  bridge.socket = null;
  bridge.status = 'idle';
  bridge.port = null;
  // Nobody waits for answers from the old session.
  owed.clear();
  for (const job of jobs.values()) clearTimeout(job.timer);
  jobs.clear();
  for (const waiting of waking.values()) clearTimeout(waiting.timer);
  waking.clear();
  // Ahenk went away: a tab it sped up or slowed down (its sound effects)
  // gets the song's own speed back.
  for (const tab of tabs.values()) {
    if (!tab.port) continue;
    try {
      tab.port.postMessage({ kind: 'command', id: 'ahenk-gone', command: 'rate', rate: 1 });
    } catch (_) {
      // The tab is gone too.
    }
  }
  scheduleReconnect();
}

function scheduleReconnect() {
  clearTimeout(bridge.reconnectTimer);
  const delay = C.backoff(bridge.attempt) * 1000;
  bridge.attempt += 1;
  bridge.reconnectTimer = setTimeout(connect, delay);
}

function reconnectNow() {
  bridge.attempt = 0;
  if (bridge.socket) {
    const socket = bridge.socket;
    closed(socket);
    socket.onclose = null;
    socket.close();
  }
  clearTimeout(bridge.reconnectTimer);
  bridge.status = 'idle';
  connect();
}

// MARK: Messages from Ahenk

function fromApp(message) {
  switch (message.type) {
    case 'ping':
      send(P.pong());
      break;
    case 'command':
      forwardCommand(message);
      break;
    case 'request':
      startJob(message);
      break;
    case 'error':
      bridge.lastError = String(message.message || message.code || '');
      break;
    default:
      break;
  }
}

function forwardCommand(message) {
  if (!tabs.has(message.tabId)) {
    send(P.result(message.id, false, { error: 'tab-missing' }));
    return;
  }
  owed.add(message.id);
  handOver(message.tabId, { kind: 'command', id: message.id, command: message.command, position: message.position, on: message.on, mode: message.mode, volume: message.volume, rate: message.rate });
}

// MARK: Reaching a tab's page

// A message reaches a page through its relay (content/relay.js), or is
// handed to the page by the extension's own script there
// (`scripting.executeScript`, page/engine.js `take`). The script goes
// first where the browser has it, for three reasons:
//
// - A browser may let a page start sound only from a click (WebKit, until
//   the page's player was once started by one), and counts the extension's
//   own script as that click. Play from Ahenk in a tab nobody clicked in
//   was refused by the browser and nothing was heard.
// - It reaches a page whose relay no longer answers, and wakes one the
//   browser has put aside; waited on (`settled`), the page stays awake
//   until its work is done.
// - Where no script of the extension runs in the tab at all, it has no
//   page (asleep, or its page died): asked for sound, it is woken (`wake`).

/** Whether Ahenk's user asked a tab for sound with this message. */
function wantsSound(message) {
  if (message.kind === 'command') return message.command === 'play' || message.command === 'toggle';
  const request = (message.job || {}).request;
  return request === 'play' || request === 'playPlaylist' || request === 'playQueueItem';
}

/** False once the browser showed that it runs the extension's script
 *  beside a page and not in the page's own world (an older Firefox):
 *  everything then goes through the relays. */
let pageWorld = true;

/** Runs `func` in the tab's page as the extension's own script.
 *  `{ value }`: what it returned; `null`: the page took no script. */
async function inPage(tabId, func, args) {
  if (!ext.scripting || !pageWorld) return null;
  try {
    const answers = await ext.scripting.executeScript({ target: { tabId }, world: 'MAIN', func, args: args || [] });
    return { value: answers && answers[0] ? answers[0].result : undefined };
  } catch (_) {
    return null;
  }
}

/** Whether the tab holds a page that runs a script of the extension at
 *  all. A tab asleep, or one whose page died, runs none. */
async function hasPage(tabId) {
  try {
    const answers = await ext.scripting.executeScript({ target: { tabId }, func: () => true });
    return !!(answers && answers[0] && answers[0].result === true);
  } catch (_) {
    return false;
  }
}

/** What a page says about a message it was given: through its relay, or
 *  as the outcome of the extension's own script in it. */
function fromPage(message) {
  if (!message || message.id === undefined) return;
  if (message.kind === 'result') {
    if (jobs.has(message.id)) finishJob(message.id, message);
    else if (owed.delete(message.id)) send(P.result(message.id, !!message.ok, message.error ? { error: message.error } : undefined));
  } else if (message.kind === 'navigating') {
    // The page loads another one for the job: the page that comes goes on.
    const job = jobs.get(message.id);
    if (job && !job.waiting && (message.phase === undefined || message.phase === job.phase)) {
      job.phase += 1;
      job.waiting = true;
    }
  }
}

function throughRelay(tab, message) {
  if (!tab.port) return false;
  try {
    tab.port.postMessage(message);
    return true;
  } catch (_) {
    return false;
  }
}

function describe(message) {
  return message.kind === 'command' ? `command ${message.command}` : `request ${(message.job || {}).request}`;
}

/** Gives a command or a job to the tab's page. `woken`: the tab was just
 *  woken for it, and is not woken again. */
async function handOver(tabId, message, woken) {
  const tab = tabs.get(tabId);
  if (!tab) return;
  const sound = wantsSound(message);
  if (sound || (message.kind === 'command' && (message.command === 'next' || message.command === 'previous'))) tab.soundAskedAt = Date.now();
  if (ext.scripting && (message.kind === 'command' || sound)) {
    const took = await inPage(tabId, (given) => {
      const engine = window.__ahenkEngine;
      return engine && typeof engine.take === 'function' ? engine.take(given) : null;
    }, [message]);
    if (took && took.value === true) {
      note(`${describe(message)}: taken by the page of tab ${tabId}`);
      inPage(tabId, (id) => {
        const engine = window.__ahenkEngine;
        return engine && typeof engine.settled === 'function' ? engine.settled(id) : null;
      }, [message.id]).then((settled) => {
        if (settled && settled.value && typeof settled.value === 'object') fromPage(settled.value);
      });
      return;
    }
    if (!took && pageWorld) {
      if (await hasPage(tabId)) {
        // A page is there and only its own world is closed to the extension.
        pageWorld = false;
        note('this browser runs no script of the extension in a page\'s own world: relays only from here on');
      } else if (sound && !woken) {
        note(`${describe(message)}: tab ${tabId} holds no page; waking it`);
        wake(tabId, message);
        return;
      }
    }
  }
  // The page that was there may have gone while the script was tried.
  if (throughRelay(tabs.get(tabId) || tab, message)) {
    note(`${describe(message)}: through the relay of tab ${tabId}`);
    return;
  }
  note(`${describe(message)}: tab ${tabId} could not be reached`);
  if (message.kind === 'command') fromPage({ kind: 'result', id: message.id, ok: false, error: 'tab-missing' });
  else {
    const job = jobs.get(message.id);
    if (job) job.waiting = true;
  }
}

/**
 * A tab that holds no page (the browser put it to sleep, or its page
 * died) and was asked for sound: it is loaded again and the page that
 * comes takes the message. A job's tab goes straight to where the job's
 * song is, as a new tab would. (It stands in front of its window until its
 * sound runs, see `bringForward`.)
 */
async function wake(tabId, message) {
  if (message.kind === 'job') {
    const job = jobs.get(message.id);
    if (!job) return;
    const url = jobURL(job.request);
    job.waiting = true;
    if (url) job.phase = 2;
    try {
      if (url) await ext.tabs.update(tabId, { url });
      else await ext.tabs.reload(tabId);
      bringForward(tabId);
    } catch (error) {
      finishJob(job.id, { ok: false, outcome: 'failed', error: 'the tab did not wake: ' + String(error && error.message) });
    }
    return;
  }
  const before = waking.get(tabId);
  if (before) {
    clearTimeout(before.timer);
    fromPage({ kind: 'result', id: before.message.id, ok: false, error: 'asked again' });
  }
  const give = () => {
    waking.delete(tabId);
    fromPage({ kind: 'result', id: message.id, ok: false, error: 'the tab did not wake' });
  };
  // A page that just loaded is still, and takes a moment until it holds
  // its song: what was asked of it is Play, with patience.
  waking.set(tabId, { message: Object.assign({}, message, { command: 'play', patient: true }), timer: setTimeout(give, 15000) });
  try {
    await ext.tabs.reload(tabId);
    bringForward(tabId);
  } catch (_) {
    const waiting = waking.get(tabId);
    if (waiting) clearTimeout(waiting.timer);
    give();
  }
}

/**
 * A page that was never on screen loads no sound: a tab woken in the
 * background says it plays and stands still at the song's start. So a tab
 * that is woken is put in front of its window, and as soon as its sound
 * runs the tab that was there gets its place back, unless somebody chose
 * another one meanwhile. A tab whose sound never comes stays in front,
 * where its page can be looked at.
 */
async function bringForward(tabId) {
  if (shown.has(tabId)) return;
  shown.set(tabId, true);
  try {
    const tab = await ext.tabs.get(tabId);
    if (tab.active) return;
    const front = await ext.tabs.query({ active: true, windowId: tab.windowId });
    const before = front && front[0] ? front[0].id : null;
    await ext.tabs.update(tabId, { active: true });
    note(`tab ${tabId} put in front of tab ${before} until its sound runs`);
    const end = Date.now() + 25000;
    while (Date.now() < end) {
      await new Promise((resolve) => setTimeout(resolve, 400));
      if (!(await soundRuns(tabId))) continue;
      const now = await ext.tabs.query({ active: true, windowId: tab.windowId });
      const back = before !== null && now && now[0] && now[0].id === tabId;
      if (back) await ext.tabs.update(before, { active: true });
      note(`tab ${tabId} plays; ${back ? `tab ${before} is in front again` : 'the front was left as it is'}`);
      return;
    }
    note(`tab ${tabId} did not start its sound; it stays in front`);
  } catch (error) {
    // The tab, or the one that was in front, is gone: nothing to put back.
    note(`tab ${tabId} could not be put in front: ${String(error && error.message)}`);
  } finally {
    shown.delete(tabId);
  }
}

/** Whether sound runs in the tab's page: an element that plays and has
 *  moved on from where it started; without a look into the page, what the
 *  page reports. */
async function soundRuns(tabId) {
  const look = await inPage(tabId, () => Array.from(document.querySelectorAll('video, audio')).some((media) => !media.paused && media.readyState >= 2 && media.currentTime > 0.25));
  if (look) return look.value === true;
  const tab = tabs.get(tabId);
  return !!(tab && tab.state && tab.state.state === 'playing' && Date.now() - (tab.soundAskedAt || 0) > 3000);
}

/** The page of a tab is there (again): what waited for it goes on. */
function pageReady(tabId) {
  const tab = tabs.get(tabId);
  if (tab) tab.ready = true;
  for (const job of jobs.values()) if (job.tabId === tabId && job.waiting) dispatchJob(job);
  const waiting = waking.get(tabId);
  if (!waiting) return;
  clearTimeout(waiting.timer);
  waking.delete(tabId);
  handOver(tabId, waiting.message, true);
}

/** A page asks for a start of its sound (page/engine.js `askLeave`): given
 *  only for what Ahenk's user asked of the tab a moment ago, so that no
 *  page gets a start of its own this way. */
async function giveLeave(tabId, tab, id) {
  let ok = false;
  if (Date.now() - (tab.soundAskedAt || 0) < 30000) {
    const answer = await inPage(tabId, () => {
      const engine = window.__ahenkEngine;
      return !!(engine && typeof engine.start === 'function' && engine.start());
    });
    ok = !!(answer && answer.value);
  }
  throughRelay(tabs.get(tabId) || tab, { kind: 'left', id, ok });
}

// MARK: Requests that may navigate (search and play, playlists)

const JOB_TIMEOUT = 22000;

function bestTab(site) {
  let best = null;
  for (const [tabId, tab] of tabs) {
    if (tab.site !== site || !tab.port) continue;
    const score = (tab.state && tab.state.state === 'playing' ? 4 : 0) + (tab.active ? 2 : 0);
    if (!best || score > best.score || (score === best.score && (tab.lastActive || 0) > (best.lastActive || 0))) {
      best = { tabId, score, lastActive: tab.lastActive };
    }
  }
  return best ? best.tabId : null;
}

async function startJob(message) {
  const request = { request: message.request, site: message.site, song: message.song, playlistId: message.playlistId, playlistUrl: message.playlistUrl, index: message.index, volume: message.volume, from: message.from, seconds: message.seconds, videoId: message.videoId, expectedSongId: message.expectedSongId };
  const specified = message.tabId != null;
  const tabId = specified ? message.tabId : bestTab(message.site);
  if (specified && (!Number.isInteger(tabId) || tabs.get(tabId)?.site !== message.site)) {
    send(P.result(message.id, false, { outcome: 'failed', error: 'tab-missing' }));
    return;
  }
  const job = { id: message.id, request, tabId, phase: 1, waiting: false, timer: null };
  jobs.set(job.id, job);
  job.timer = setTimeout(() => finishJob(job.id, { ok: false, outcome: 'failed', error: 'timed out' }), JOB_TIMEOUT);

  if (tabId === null) {
    if (request.request !== 'play' && request.request !== 'playPlaylist') {
      finishJob(job.id, { ok: false, outcome: 'noTab', error: 'no tab of the site' });
      return;
    }
    const url = jobURL(request);
    if (!url) {
      finishJob(job.id, { ok: false, outcome: 'noTab' });
      return;
    }
    try {
      job.phase = 2;
      job.waiting = true;
      // A tab of the site that is open without a page that answers (asleep,
      // say) takes the song; else a new tab opens.
      const quiet = await quietTab(request.site);
      if (!jobs.has(job.id)) return;
      if (quiet !== null) {
        job.tabId = quiet;
        await ext.tabs.update(quiet, { url });
        bringForward(quiet);
        return;
      }
      const created = await ext.tabs.create({ url, active: true });
      if (!jobs.has(job.id)) return;
      job.tabId = created.id;
      // Its page may have said it is ready before the job knew its tab.
      const tab = tabs.get(created.id);
      if (tab && tab.port && tab.ready && job.waiting) dispatchJob(job);
    } catch (error) {
      finishJob(job.id, { ok: false, outcome: 'noTab', error: String(error && error.message) });
    }
    return;
  }
  dispatchJob(job);
}

/** Where a tab goes to play a job's song or playlist. */
function jobURL(request) {
  const song = request.song || {};
  if (request.request === 'playPlaylist') return request.playlistUrl || C.siteURL(request.site, 'home');
  if (request.request !== 'play') return null;
  if (request.site === 'spotify' && C.spotifyTrackId(song.trackId || song.url || '')) return C.siteURL('spotify', 'track', C.spotifyTrackId(song.trackId || song.url));
  // A video the site knows by ID opens as that video, not as a search for its title.
  if ((request.site === 'youtube' || request.site === 'youtubeMusic') && C.youtubeVideoId(song.trackId || '')) return C.siteURL(request.site, 'track', C.youtubeVideoId(song.trackId));
  return C.siteURL(request.site, 'search', C.searchQuery(song));
}

/** A tab of `site` the browser holds that no page answers from (`null`:
 *  none): the one looked at last. */
async function quietTab(site) {
  if (!ext.tabs.query) return null;
  const manifest = ext.runtime.getManifest();
  const patterns = Array.from(new Set((manifest.content_scripts || []).flatMap((group) => group.matches || [])));
  let open = [];
  try {
    open = await ext.tabs.query({ url: patterns });
  } catch (_) {
    return null;
  }
  let best = null;
  for (const tab of open) {
    if (!Number.isInteger(tab.id) || C.siteForURL(tab.url || '') !== site) continue;
    const known = tabs.get(tab.id);
    if (known && known.port) continue;
    if (!best || (tab.lastAccessed || 0) > (best.lastAccessed || 0)) best = tab;
  }
  return best ? best.id : null;
}

function dispatchJob(job) {
  const tab = tabs.get(job.tabId);
  if (!tab || tab.site !== job.request.site || !tab.port) {
    finishJob(job.id, { ok: false, outcome: 'failed', error: 'tab-missing' });
    return;
  }
  job.waiting = false;
  handOver(job.tabId, { kind: 'job', id: job.id, job: Object.assign({}, job.request, { phase: job.phase }) });
}

function finishJob(id, answer) {
  const job = jobs.get(id);
  if (!job) return;
  clearTimeout(job.timer);
  jobs.delete(id);
  send(P.result(id, !!answer.ok, Object.assign({}, answer, { tabId: job.tabId === null ? undefined : job.tabId })));
}

// MARK: Tabs

function reportedTabs() {
  const list = [];
  for (const [tabId, tab] of tabs) if (tab.state) list.push(wireState(tabId, tab));
  return list;
}

function wireState(tabId, tab) {
  return Object.assign({}, tab.state, { tabId, active: !!tab.active, lastActive: tab.lastActive || undefined });
}

function removeTab(tabId) {
  for (const job of Array.from(jobs.values())) {
    if (job.tabId === tabId) finishJob(job.id, { ok: false, outcome: 'failed', error: 'tab-missing' });
  }
  const waiting = waking.get(tabId);
  if (waiting) {
    clearTimeout(waiting.timer);
    waking.delete(tabId);
    fromPage({ kind: 'result', id: waiting.message.id, ok: false, error: 'tab-missing' });
  }
  const tab = tabs.get(tabId);
  if (!tab) return;
  clearTimeout(tab.goneTimer);
  tabs.delete(tabId);
  if (tab.state) send(P.tabRemoved(tabId));
}

ext.runtime.onConnect.addListener((port) => {
  if (port.name !== 'ahenk-tab' || !port.sender || !port.sender.tab) return;
  const senderTab = port.sender.tab;
  const tabId = senderTab.id;
  const site = C.siteForURL(port.sender.url || senderTab.url || '');
  if (!site) {
    port.disconnect();
    return;
  }
  const existing = tabs.get(tabId);
  if (existing) clearTimeout(existing.goneTimer);
  const tab = existing || { state: null, lastActive: senderTab.active ? Date.now() : 0 };
  tab.port = port;
  tab.ready = false;
  tab.site = site;
  tab.windowId = senderTab.windowId;
  tab.active = !!senderTab.active;
  tabs.set(tabId, tab);
  connect();

  port.onMessage.addListener((message) => {
    if (tab.port !== port || !message || typeof message.kind !== 'string') return;
    switch (message.kind) {
      case 'ready':
        pageReady(tabId);
        break;
      case 'state': {
        if (tab.resyncAt && !(message.state?.sampledAt >= tab.resyncAt)) return;
        tab.resyncAt = 0;
        const previous = tab.state;
        tab.state = Object.assign({}, message.state, { site });
        if (!previous || C.noticeableChange(previous, tab.state, Date.now()) || tab.state.state === 'playing') {
          send(P.tabUpdate(wireState(tabId, tab)));
        }
        break;
      }
      case 'gone':
        if (tab.state) {
          tab.state = null;
          send(P.tabRemoved(tabId));
        }
        break;
      case 'result':
      case 'navigating':
        fromPage(message);
        break;
      case 'leave':
        giveLeave(tabId, tab, message.id);
        break;
      case 'lyrics':
        if (Array.isArray(message.lines)) send(P.lyrics(tabId, site, message.song, message.lines, message.heard === true));
        break;
      default:
        break;
    }
  });

  port.onDisconnect.addListener(() => {
    void (ext.runtime && ext.runtime.lastError);
    if (tab.port !== port) return;
    tab.port = null;
    tab.ready = false;
    // A job the page was still carrying out goes on in the page that comes
    // next (a click on the site that loaded a new page, not announced).
    for (const job of jobs.values()) {
      if (job.tabId === tabId && !job.waiting) {
        job.waiting = true;
        job.phase += 1;
      }
    }
    // A reload or a navigation brings a new port at once; a closed tab does not.
    tab.goneTimer = setTimeout(() => {
      if (tab.port) return;
      // A tab that is being woken has no page yet: it is given its time.
      if (waking.has(tabId) || Array.from(jobs.values()).some((job) => job.tabId === tabId && job.waiting)) {
        tab.goneTimer = setTimeout(() => {
          if (!tab.port) removeTab(tabId);
        }, 16000);
        return;
      }
      removeTab(tabId);
    }, 4000);
  });
});

ext.tabs.onRemoved.addListener((tabId) => removeTab(tabId));

ext.tabs.onActivated.addListener(({ tabId, windowId }) => {
  for (const [id, tab] of tabs) {
    if (tab.windowId !== windowId) continue;
    const active = id === tabId;
    if (tab.active === active) continue;
    tab.active = active;
    if (active) tab.lastActive = Date.now();
    if (tab.state) send(P.tabUpdate(wireState(id, tab)));
  }
});

// MARK: Waking up

ext.alarms.onAlarm.addListener((alarm) => {
  if (alarm.name === 'ahenk-reconnect') connect();
});

function ensureAlarm() {
  ext.alarms.create('ahenk-reconnect', { periodInMinutes: 0.5 });
}

ext.runtime.onStartup.addListener(() => {
  ensureAlarm();
  connect();
});

let installedNow = false;
ext.runtime.onInstalled.addListener(() => {
  installedNow = true;
  if (ext.storage.session) ext.storage.session.set({ tabsLookedAt: Date.now() }).catch(() => {});
  ensureAlarm();
  connect();
  injectIntoOpenTabs(false);
});

ext.storage.onChanged.addListener((changes, area) => {
  if (area !== 'local' || !changes.basePort) return;
  const value = changes.basePort.newValue;
  settings.basePort = Number.isInteger(value) ? value : P.DEFAULT_PORT;
  reconnectNow();
});

/** Tabs that were open before the extension was installed, updated or
 *  reloaded get its scripts: a page that never had them (it registered its
 *  media handlers already, so commands use its own buttons until it
 *  reloads), and a page that holds the scripts of the extension before,
 *  which step down for these (see page/engine.js and content/relay.js).
 *  With `onlyUnheard`, only tabs no relay has spoken from: the background
 *  woke up and a page's relay did not come back by itself. */
async function injectIntoOpenTabs(onlyUnheard) {
  if (!ext.scripting || !ext.tabs.query) return;
  const manifest = ext.runtime.getManifest();
  const groups = manifest.content_scripts || [];
  const patterns = Array.from(new Set(groups.flatMap((group) => group.matches || [])));
  let open = [];
  try {
    open = await ext.tabs.query({ url: patterns });
  } catch (_) {
    return;
  }
  for (const tab of open) {
    // A tab put to sleep has no page to take them.
    if (tab.discarded) continue;
    if (onlyUnheard && tabs.has(tab.id) && tabs.get(tab.id).port) continue;
    for (const group of groups) {
      try {
        await ext.scripting.executeScript({ target: { tabId: tab.id }, files: group.js, world: group.world === 'MAIN' ? 'MAIN' : 'ISOLATED' });
      } catch (_) {
        // A tab that cannot take scripts (discarded, an error page).
      }
    }
  }
}

// MARK: The popup

ext.runtime.onMessage.addListener((message, _sender, sendResponse) => {
  if (!message || message.kind !== 'popup-status') {
    if (message && message.kind === 'popup-reconnect') reconnectNow();
    return undefined;
  }
  loadSettings().then(() => {
    sendResponse({
      status: bridge.status,
      port: bridge.port,
      basePort: settings.basePort,
      appVersion: bridge.appVersion,
      newerVersion: bridge.newerVersion,
      lastError: bridge.lastError,
      tabs: reportedTabs().map((tab) => ({ site: tab.site, title: tab.title, artist: tab.artist, state: tab.state })),
      notes: notes.slice(),
    });
  });
  return true;
});

ensureAlarm();
connect();
// A browser that does not announce a reload or an update (no onInstalled):
// the pages' old relays cannot reach this background, so nothing is heard
// from their tabs. Looked at once per load of the extension (the session's
// storage is emptied with it, and kept while the background only sleeps);
// relays that live come back within a moment.
setTimeout(async () => {
  if (installedNow || !ext.storage.session) return;
  try {
    const stored = await ext.storage.session.get(['tabsLookedAt']);
    if (stored.tabsLookedAt) return;
    await ext.storage.session.set({ tabsLookedAt: Date.now() });
  } catch (_) {
    return;
  }
  if (!installedNow) injectIntoOpenTabs(true);
}, 5000);
