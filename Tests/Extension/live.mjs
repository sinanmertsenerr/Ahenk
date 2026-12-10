// Drives the extension in a real browser (the user's, or a test run of it)
// from a stand-in for Ahenk, and prints what the extension says. For what
// only a real browser shows: WebKit's rule that a page starts sound only
// from a click, a tab the browser has put to sleep.
//
// The extension talks to one Ahenk: quit Ahenk first, or give the
// extension another port in its popup and this script the same (PORT).
// Songs play in the browser for as long as the steps say.
//
//   node live.mjs '[{"wait":"tab"},{"cmd":"toggle"},{"state":"playing"},{"sleep":3000},{"cmd":"pause"}]'
//   PORT=42717 SITE=youtubeMusic node live.mjs '[…]'
//
// Steps, in order:
//   {"wait":"tab","ms":90000}          until a tab of the site is reported
//   {"cmd":"play"}                     a command for that tab: play, pause, toggle, next, previous
//   {"request":"play","song":{…}}      a pick (title, artist, trackId); "noTab": true leaves the tab to the extension
//   {"state":"playing","ms":8000}      until the tab is reported so (says FAILED otherwise)
//   {"sleep":2000}                     wait
//   {"exec":"…"}                       a shell command meanwhile (the browser's own tools: put a tab to sleep)
//
// What the extension did to reach the tab is in its popup's status
// (`notes`): taken by the page, woken, put in front until its sound ran.
import { execSync } from 'node:child_process';
import { ahenkStandIn, until, sleep } from './standin.mjs';

const port = Number(process.env.PORT) || 42_617;
const site = process.env.SITE || 'youtubeMusic';
const steps = JSON.parse(process.argv[2] || '[]');
const started = Date.now();
const log = (text) => console.log(`[${((Date.now() - started) / 1000).toFixed(2).padStart(6)}] ${text}`);
const brief = (tab) => `${tab.site} #${tab.tabId} “${tab.title}” ${tab.state} @${tab.position === undefined ? '?' : Number(tab.position).toFixed(1)} id=${tab.trackId}`;

const tabs = new Map();
const ahenk = await ahenkStandIn(port, (message) => {
  if (message.type === 'hello') {
    tabs.clear();
    log(`hello: extension ${message.extensionVersion}`);
  } else if (message.type === 'tab') {
    const before = tabs.get(message.tab.tabId);
    tabs.set(message.tab.tabId, message.tab);
    if (!before || before.state !== message.tab.state || before.title !== message.tab.title) log(`tab: ${brief(message.tab)}`);
  } else if (message.type === 'tabs') {
    tabs.clear();
    for (const tab of message.tabs) tabs.set(tab.tabId, tab);
    log(`tabs: ${message.tabs.map(brief).join(' | ') || 'none'}`);
  } else if (message.type === 'tabRemoved') {
    tabs.delete(message.tabId);
    log(`tab removed: #${message.tabId}`);
  } else if (message.type === 'result') log(`answer: ${JSON.stringify(message).slice(0, 220)}`);
});
log(`standing in for Ahenk on ${port}`);
const music = () => Array.from(tabs.values()).find((tab) => tab.site === site);

try {
  for (const step of steps) {
    if (step.wait === 'tab') {
      const tab = await until(music, step.ms || 90000);
      log(tab ? `the tab is there: ${brief(tab)}` : `NO tab of ${site}`);
      if (!tab) break;
    } else if (step.sleep) await sleep(step.sleep);
    else if (step.exec) {
      let out = '';
      try {
        out = execSync(step.exec, { encoding: 'utf8', timeout: 30000 });
      } catch (error) {
        out = 'ERR ' + String(error.stdout || error.message);
      }
      log(`$ ${step.exec.slice(0, 90)} → ${out.replace(/\s+/g, ' ').trim().slice(0, 300)}`);
    } else if (step.state) {
      const ok = await until(() => music() && music().state === step.state, step.ms || 8000);
      log(ok ? `OK: the tab is ${step.state} (“${music().title}”)` : `FAILED: the tab is not ${step.state}: ${music() ? brief(music()) : 'gone'}`);
    } else if (step.cmd || step.request) {
      const tab = music();
      const body = step.cmd ? { type: 'command', command: step.cmd } : { type: 'request', request: step.request, site, song: step.song };
      // `tabId: undefined` leaves the tab to the extension, as Ahenk does without one.
      const target = tab && !step.noTab ? { tabId: tab.tabId } : { tabId: undefined };
      log(`→ ${JSON.stringify({ ...target, ...body }).slice(0, 200)}`);
      const answers = await ahenk.ask({ ...body, ...target }, step.ms || 25000, step.after === undefined ? 800 : step.after);
      log(`${answers.length} answer(s)`);
    }
  }
} finally {
  ahenk.close();
}
log('done');
