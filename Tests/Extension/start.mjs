// Play in a page the browser refuses a start, without the user's browser
// and without Ahenk (a stand-in for Ahenk and the mock music site, as in
// takeover.mjs):
//
// A test Chromium that lets a page start sound only after a click in it,
// and a page nobody clicked in. Ahenk's Play is refused there, so the page
// asks the extension for a start and the extension runs one as its own
// script. WebKit counts that script as the click and the song starts;
// Chromium does not, so here the start is refused again. What is checked:
// the request reached the extension, and Play is answered once, as not
// started, instead of as done. After a click in the page, Play starts it.
//
// Not checked here: a tab without a page (asleep), which the extension
// wakes for Play and for a pick. A test Chromium loses the extension when
// a tab is discarded; live.mjs drives a real browser through it.
//
//   cd Tests/Extension && node start.mjs      (Scripts/bridge-e2e.sh runs it after takeover.mjs)
import { ahenkStandIn, testBrowser, until } from './standin.mjs';

const port = Number(process.env.AHENK_E2E_PORT) || 45_900 + Math.floor(Math.random() * 300);
const log = (text) => console.log(`[start] ${text}`);
function fail(text) {
  console.error(`[start] FAILED: ${text}`);
  process.exitCode = 1;
}
const SONG = 'Velvet Harbor Lights';
const plays = (seen, title) => seen.tab && seen.tab.title === title && seen.tab.state === 'playing';

const ahenk = await ahenkStandIn(port);
const { seen, ask } = ahenk;
const browser = await testBrowser({ port, name: 'start', autoplay: 'document-user-activation-required' });
try {
  const page = await browser.context.newPage();
  page.on('pageerror', (error) => log(`page error: ${error.message}`));
  await page.goto('https://music.youtube.com/watch?v=ahenkMock01');
  // Nothing is run in the page from here until the click below: a test's
  // own script in a page counts as a click there.
  if (!(await until(() => seen.tab && seen.tab.title === SONG, 20000))) {
    fail(`the tab was not reported (${seen.hellos} hello(s), tab ${JSON.stringify(seen.tab)})`);
  } else if (seen.tab.state !== 'paused') {
    fail(`the page plays by itself (${seen.tab.state}): this browser refused it nothing, and the check below proves nothing`);
  } else {
    log('the page shows its song and stands still: the browser refused it the start');
    // Counted in the extension's background: the starts pages asked for.
    await browser.worker().evaluate(() => {
      const give = self.giveLeave;
      self.startsAsked = 0;
      self.giveLeave = function () {
        self.startsAsked += 1;
        return give.apply(this, arguments);
      };
    });
    const refused = await ask({ type: 'command', command: 'play' });
    const asked = await browser.worker().evaluate(() => self.startsAsked);
    if (refused.length !== 1 || refused[0].ok !== false) fail(`Play in a page the browser refuses: ${refused.length} answer(s) ${JSON.stringify(refused[0] || null)}; expected one, not started`);
    else if (asked < 1) fail('the page did not ask the extension for a start');
    else if (seen.tab.state !== 'paused') fail(`the tab is reported ${seen.tab.state}`);
    else log(`Play was refused: the page asked the extension for a start (${asked} time(s)) and Play is answered once, as not started`);

    await page.mouse.click(400, 200);
    const startedNow = await ask({ type: 'command', command: 'play' });
    const playing = await until(() => plays(seen, SONG), 5000);
    if (startedNow.length !== 1 || !startedNow[0].ok || !playing) fail(`Play after a click in the page: ${startedNow.length} answer(s) ${JSON.stringify(startedNow[0] || null)}, tab ${seen.tab && seen.tab.state}`);
    else log('after a click in the page, Play starts it, and is answered once');
  }
} finally {
  await browser.close();
  ahenk.close();
}
if (!process.exitCode) log('passed');
