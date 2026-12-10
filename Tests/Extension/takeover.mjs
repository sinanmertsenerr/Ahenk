// An extension that is reloaded or updated while a music tab plays, without
// the user's browser and without Ahenk:
//
// 1. A stand-in for Ahenk listens on a spare port (one WebSocket, the
//    bridge's own messages) and welcomes the extension.
// 2. A headless test Chromium (Playwright's own build, a throwaway profile,
//    muted) loads a copy of the unpacked extension and opens the mock music
//    site of e2e.mjs (Tests/Extension/mock); nothing reaches a real site.
// 3. The extension puts its scripts into the open page again, as it does
//    after a reload or an update. The page is not loaded: the scripts that
//    came take over from the ones the page held, the tab is reported
//    again, and a command and a pick are carried out once each.
// 4. The stand-in then says it carries a newer extension: the extension
//    takes itself up again.
//
//   cd Tests/Extension && node takeover.mjs      (Scripts/bridge-e2e.sh runs it after e2e.mjs)
import { ahenkStandIn, testBrowser, own, until } from './standin.mjs';

const port = Number(process.env.AHENK_E2E_PORT) || 45_600 + Math.floor(Math.random() * 300);
const log = (text) => console.log(`[takeover] ${text}`);
function fail(text) {
  console.error(`[takeover] FAILED: ${text}`);
  process.exitCode = 1;
}

const ahenk = await ahenkStandIn(port);
const { seen, ask } = ahenk;
const browser = await testBrowser({ port, name: 'takeover' });
const { context, worker } = browser;

try {
  const page = await context.newPage();
  page.on('pageerror', (error) => log(`page error: ${error.message}`));
  let loads = 0;
  page.on('load', () => { loads += 1; });
  page.on('dialog', (dialog) => dialog.dismiss().catch(() => {}));
  await page.goto('https://music.youtube.com/watch?v=ahenkMock01');
  await page.mouse.click(400, 200);

  if (!(await until(() => seen.tab && seen.tab.title === 'Velvet Harbor Lights' && seen.tab.state === 'playing', 20000))) {
    fail(`the tab was not reported playing (${seen.hellos} hello(s), tab ${JSON.stringify(seen.tab)}, engine ${await page.evaluate(() => typeof window.__ahenkEngine)})`);
  } else {
    log(`extension ${own} reports the tab: “${seen.tab.title}”, ${seen.tab.state}`);

    // 3. The extension's scripts come into the page again, as after a
    //    reload or an update.
    const engineBefore = await page.evaluate(() => window.__ahenkEngine);
    seen.tab = null;
    await worker().evaluate(() => injectIntoOpenTabs(false));
    const back = await until(() => seen.tab && seen.tab.title === 'Velvet Harbor Lights', 10000);
    const replaced = await page.evaluate((before) => window.__ahenkEngine !== before && typeof window.__ahenkEngine.retire === 'function', engineBefore);
    if (!back || !replaced) {
      fail(`the scripts that came again did not take the page over (reported again: ${!!back}, engine replaced: ${replaced})`);
    } else {
      log('the scripts came into the open page again and took it over; the tab is reported by them');
      const paused = await ask({ type: 'command', command: 'pause' });
      const isPaused = await until(() => seen.tab && seen.tab.state === 'paused', 5000);
      if (paused.length !== 1 || !paused[0].ok || !isPaused) fail(`pause after the takeover: ${paused.length} answer(s) ${JSON.stringify(paused[0] || null)}, tab ${seen.tab && seen.tab.state}`);
      else log('a command is carried out, and answered once');

      const picked = await ask({ type: 'request', request: 'play', site: 'youtubeMusic', song: { title: 'Saffron Static', artist: 'Kestrel & Vale', trackId: 'ahenkMock03' } });
      const plays = await until(() => seen.tab && seen.tab.title === 'Saffron Static' && seen.tab.state === 'playing', 8000);
      if (picked.length !== 1 || picked[0].outcome !== 'started' || !plays) fail(`a pick after the takeover: ${picked.length} answer(s) ${JSON.stringify(picked[0] || null)}, tab ${JSON.stringify(seen.tab && [seen.tab.title, seen.tab.state])}`);
      else log('a pick starts, and is answered once');
      if (loads !== 1) fail(`the page was loaded ${loads - 1} more time(s)`);
      else log('all of it in the page that was open');
    }

    // 4. Ahenk carries a newer extension: this one takes itself up again
    //    (a test browser does not bring back an extension named on its
    //    command line, so the reload is seen as the extension going away;
    //    "once per version" is `C.takesUpNewer`, tested in common.test.mjs).
    seen.shipped = '99.0.0';
    const hellosThen = seen.hellos;
    ahenk.drop();
    const told = await until(() => seen.hellos > hellosThen, 15000);
    const gone = told && (await until(() => !worker(), 10000));
    if (!told) fail('the extension did not come back to hear of the newer version');
    else if (!gone) fail('told that Ahenk carries a newer extension, this one did not take itself up again');
    else log('told that Ahenk carries a newer extension, it took itself up again');
  }
} finally {
  await browser.close();
  ahenk.close();
}
if (!process.exitCode) log('passed');
