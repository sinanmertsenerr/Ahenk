// What the browser-side checks share (takeover.mjs, start.mjs): a stand-in
// for Ahenk, and a headless test Chromium with a copy of the unpacked
// extension and the mock music site. Nothing here reaches the user's
// browser, a real site or an Ahenk that runs.
import { chromium } from 'playwright';
import { createServer } from 'node:http';
import { createHash } from 'node:crypto';
import { cpSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

export const repository = fileURLToPath(new URL('../../', import.meta.url));
const mock = fileURLToPath(new URL('./mock/', import.meta.url));
/** The version of the extension in this repository. */
export const own = JSON.parse(readFileSync(join(repository, 'Extension/manifest.json'), 'utf8')).version;

export const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
export async function until(read, timeout, step = 100) {
  const end = Date.now() + timeout;
  for (;;) {
    const value = await read();
    if (value || Date.now() >= end) return value;
    await sleep(step);
  }
}

// MARK: A stand-in for Ahenk (the newest connection, text frames)

function frame(text) {
  const payload = Buffer.from(text);
  if (payload.length < 126) return Buffer.concat([Buffer.from([0x81, payload.length]), payload]);
  return Buffer.concat([Buffer.from([0x81, 126, payload.length >> 8, payload.length & 0xff]), payload]);
}

/**
 * Listens on `port` as Ahenk does and welcomes the extension. `seen`: how
 * many hellos came, the tab reported last and the answers by message id;
 * `seen.shipped` is the extension version the welcome names. `heard` is
 * given every message of the extension as it comes.
 */
export async function ahenkStandIn(port, heard) {
  const seen = { hellos: 0, tab: null, results: new Map(), shipped: own };
  let socket = null;
  const send = (message) => socket && !socket.destroyed && socket.write(frame(JSON.stringify(message)));

  function received(message) {
    if (heard) heard(message);
    if (message.type === 'hello') {
      seen.hellos += 1;
      seen.tab = null;
      send({ type: 'welcome', protocol: 1, app: 'Ahenk', appVersion: 'stand-in', extensionVersion: seen.shipped, heartbeat: 20 });
    } else if (message.type === 'ping') send({ type: 'pong' });
    else if (message.type === 'tab') seen.tab = message.tab;
    else if (message.type === 'tabs' && message.tabs.length) seen.tab = message.tabs[0];
    else if (message.type === 'tabRemoved' && seen.tab && seen.tab.tabId === message.tabId) seen.tab = null;
    else if (message.type === 'result') seen.results.set(message.id, (seen.results.get(message.id) || []).concat(message));
  }

  const server = createServer();
  server.on('upgrade', (request, connection) => {
    const accept = createHash('sha1').update(request.headers['sec-websocket-key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
    connection.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
    socket = connection;
    let buffered = Buffer.alloc(0);
    let fragments = [];
    connection.on('error', () => {});
    connection.on('data', (chunk) => {
      buffered = Buffer.concat([buffered, chunk]);
      while (buffered.length >= 2) {
        const fin = (buffered[0] & 0x80) !== 0;
        const opcode = buffered[0] & 0x0f;
        const masked = (buffered[1] & 0x80) !== 0;
        let length = buffered[1] & 0x7f;
        let at = 2;
        if (length === 126) {
          if (buffered.length < 4) return;
          length = buffered.readUInt16BE(2);
          at = 4;
        } else if (length === 127) {
          if (buffered.length < 10) return;
          length = Number(buffered.readBigUInt64BE(2));
          at = 10;
        }
        const need = at + (masked ? 4 : 0) + length;
        if (buffered.length < need) return;
        const payload = Buffer.from(buffered.subarray(at + (masked ? 4 : 0), need));
        if (masked) {
          const mask = buffered.subarray(at, at + 4);
          for (let i = 0; i < payload.length; i += 1) payload[i] ^= mask[i % 4];
        }
        buffered = buffered.subarray(need);
        if (opcode === 8) return;
        if (opcode === 9 || opcode === 10) continue;
        fragments.push(payload);
        if (!fin) continue;
        const text = Buffer.concat(fragments).toString('utf8');
        fragments = [];
        try {
          received(JSON.parse(text));
        } catch {
          // Not a message of the bridge.
        }
      }
    });
  });
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(port, '127.0.0.1', resolve);
  });

  // Ahenk counts its messages from one; a stand-in that comes again within
  // a session of the browser says which run a message is of.
  const run = Date.now().toString(36);
  let nextID = 1;
  return {
    seen,
    send,
    /** Sends a command or a request (to the reported tab, when one is);
     *  the answers that came within `quiet` ms after the first. */
    async ask(body, timeout = 20000, quiet = 1200) {
      const id = `t${run}-${nextID++}`;
      const tabId = seen.tab ? seen.tab.tabId : undefined;
      send({ id, ...(tabId === undefined ? {} : { tabId }), ...body });
      if (!(await until(() => seen.results.get(id), timeout))) return [];
      await sleep(quiet);
      return seen.results.get(id);
    },
    /** Drops the connection, as an Ahenk that quits does. */
    drop() {
      if (socket) socket.destroy();
    },
    close() {
      server.close();
      if (socket) socket.destroy();
    },
  };
}

// MARK: The test browser with the extension and the mock site

/**
 * A headless test Chromium (Playwright's own build, a throwaway profile,
 * muted) with a copy of the unpacked extension whose default port is
 * `port`, and the mock music site of Tests/Extension/mock in place of
 * music.youtube.com (every other host is refused). `autoplay`: Chromium's
 * autoplay policy; by default a page may start sound by itself.
 */
export async function testBrowser({ port, name, autoplay = 'no-user-gesture-required' }) {
  const scratch = mkdtempSync(join(tmpdir(), `ahenk-${name}-`));
  const extension = join(scratch, 'extension');
  cpSync(join(repository, 'Extension'), extension, { recursive: true, filter: (path) => !path.includes('/firefox') });
  const protocolFile = join(extension, 'lib/protocol.js');
  const protocol = readFileSync(protocolFile, 'utf8');
  const patched = protocol.replace(/const DEFAULT_PORT = \d+;/, `const DEFAULT_PORT = ${port};`);
  if (patched === protocol) throw new Error('lib/protocol.js has no DEFAULT_PORT to change');
  writeFileSync(protocolFile, patched);

  const context = await chromium.launchPersistentContext(join(scratch, 'profile'), {
    channel: 'chromium', // the full browser in its new headless mode, which loads extensions
    headless: true,
    args: [`--disable-extensions-except=${extension}`, `--load-extension=${extension}`, `--autoplay-policy=${autoplay}`, '--mute-audio', '--no-first-run'],
  });
  await context.route('**/*', async (route) => {
    const url = new URL(route.request().url());
    if (url.protocol !== 'http:' && url.protocol !== 'https:') return route.continue();
    if (url.hostname !== 'music.youtube.com') return route.abort('blockedbyclient');
    if (url.pathname === '/youtubei/v1/browse') return route.fulfill({ status: 200, contentType: 'application/json', body: '{}' });
    if (url.pathname === '/mock-site.js') return route.fulfill({ status: 200, contentType: 'text/javascript', path: join(mock, 'mock-site.js') });
    if (url.pathname.startsWith('/mock-cover/') || url.pathname === '/favicon.ico') return route.fulfill({ status: 404, body: '' });
    return route.fulfill({ status: 200, contentType: 'text/html; charset=utf-8', path: join(mock, 'index.html') });
  });
  return {
    context,
    /** The extension's background. */
    worker: () => context.serviceWorkers()[0],
    async close() {
      await context.close().catch(() => {});
      rmSync(scratch, { recursive: true, force: true });
    },
  };
}
