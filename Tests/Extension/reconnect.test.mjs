import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import { load } from './load.mjs';

const { C, P } = load();
const script = (file) => readFileSync(new URL('../../Extension/' + file, import.meta.url), 'utf8');

function event() {
  return { addListener(fn) { this.fire = fn; } };
}

function tabPort() {
  return {
    name: 'ahenk-tab',
    sender: { tab: { id: 5, windowId: 1, url: 'https://music.youtube.com/' } },
    onMessage: event(),
    onDisconnect: event(),
    messages: [],
    postMessage(message) { this.messages.push(message); },
  };
}

test('the content relay requests a new sample instead of replaying its last playing position', () => {
  const ports = [];
  const posted = [];
  let pageMessage;
  let retry;
  const context = vm.createContext({
    chrome: { runtime: { connect() { const port = tabPort(); ports.push(port); return port; } } },
    location: { origin: 'https://music.youtube.com' },
    setInterval() {},
    setTimeout(fn) { retry = fn; },
    addEventListener(name, fn) { if (name === 'message') pageMessage = fn; },
    postMessage({ message }) { posted.push(message.kind); },
  });
  context.window = context;
  vm.runInContext(script('content/relay.js'), context);
  const source = vm.runInContext('window', context);
  const sample = (position) => pageMessage({ source, data: { __ahenk: 'page', message: { kind: 'state', state: { state: 'playing', position } } } });
  sample(122);
  assert.equal(ports[0].messages.length, 1);
  ports[0].onDisconnect.fire();
  retry();
  assert.deepEqual(posted, ['resync', 'resync']);
  assert.deepEqual(ports[1].messages, []);
  sample(4);
  assert.equal(ports[1].messages[0].state.position, 4);
});

test('a socket welcome waits for live samples, ignores queued old anchors and forwards expectedSongId', async () => {
  const runtime = {
    onConnect: event(), onStartup: event(), onInstalled: event(), onMessage: event(),
    getManifest: () => ({ version: '1.7.8' }), getURL: () => 'chrome-extension://test/',
  };
  const tabs = { onActivated: event(), onRemoved: event() };
  const sent = [];
  let socket;
  const context = vm.createContext({
    chrome: {
      runtime, tabs, alarms: { onAlarm: event(), create() {} },
      storage: { local: { get: async () => ({ profile: 'profile' }) }, onChanged: event() },
    },
    navigator: {},
    AhenkCommon: C, AhenkProtocol: P,
    WebSocket: class {
      constructor() { socket = this; }
      send(text) { sent.push(JSON.parse(text)); }
    },
    setTimeout() {}, clearTimeout() {}, setInterval() {}, clearInterval() {},
  });
  vm.runInContext(script('background.js'), context);
  const port = tabPort();
  runtime.onConnect.fire(port);
  const sample = (position, sampledAt) => port.onMessage.fire({ kind: 'state', state: { title: 'Lake', state: 'playing', position, sampledAt } });
  sample(122, 1000);
  await new Promise((resolve) => setImmediate(resolve));
  const receive = (message) => socket.onmessage({ data: JSON.stringify(message) });
  receive({ type: 'welcome', app: 'Ahenk', protocol: P.VERSION });
  assert.equal(port.messages.at(-1).kind, 'resync');
  tabs.onActivated.fire({ tabId: 5, windowId: 1 });
  sample(123, 2000);
  assert.deepEqual(sent, []);
  sample(4, Date.now());
  assert.equal(sent.length, 1);
  assert.equal(sent[0].tab.position, 4);
  receive({ type: 'request', id: 'r', request: 'clip', site: 'youtubeMusic', tabId: 5, videoId: 'ahenkMock0V', expectedSongId: 'ahenkMock02' });
  assert.equal(port.messages.at(-1).job.expectedSongId, 'ahenkMock02');
  receive({ type: 'ping' });
  assert.equal(sent.at(-1).type, 'pong');
});
