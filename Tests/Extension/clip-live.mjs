// One-off live check: ask the real YouTube Music tab for its pairing of a
// music video with the song. Stands in for Ahenk on a spare port.
//
//   VIDEO=dQw4w9WgXcQ PORT=42618 node clip-live.mjs
import { ahenkStandIn, until, sleep } from './standin.mjs';

const port = Number(process.env.PORT) || 42_618;
const video = process.env.VIDEO || 'dQw4w9WgXcQ';
const tabs = new Map();
let hello = null;

const ahenk = await ahenkStandIn(port, (message) => {
  if (message.type === 'hello') {
    hello = message.extensionVersion;
    console.log(`hello: extension ${message.extensionVersion}`);
  } else if (message.type === 'tab') {
    tabs.set(message.tab.tabId, message.tab);
    console.log(`tab: ${message.tab.site} #${message.tab.tabId} “${message.tab.title}” ${message.tab.state} id=${message.tab.trackId}`);
  } else if (message.type === 'tabs') {
    tabs.clear();
    for (const tab of message.tabs) tabs.set(tab.tabId, tab);
    console.log(`tabs: ${message.tabs.map((tab) => `${tab.site} #${tab.tabId} “${tab.title}” ${tab.state} id=${tab.trackId}`).join(' | ')}`);
  } else if (message.type === 'result') {
    console.log(`result: ${JSON.stringify(message).slice(0, 8000)}`);
  }
});
console.log(`listening on ${port}; Ahenk must be quit`);

const wait = Number(process.env.WAIT_MS) || 600_000;
const tab = await until(() => Array.from(tabs.values()).find((item) => item.site === 'youtubeMusic'), wait);
if (!tab) {
  console.log('NO youtubeMusic TAB');
  ahenk.close();
  process.exit(1);
}
console.log(`youtubeMusic tab: “${tab.title}” ${tab.state} id=${tab.trackId}`);
await sleep(2000);

const ids = [video, tab.trackId].filter((id, index, all) => id && all.indexOf(id) === index);
for (const id of ids) {
  console.log(`asking clip for ${id}`);
  const answers = await ahenk.ask({ type: 'request', request: 'clip', site: 'youtubeMusic', videoId: id }, 25_000, 1500);
  console.log(`CLIP ${id}: ${JSON.stringify(answers)}`);
}

ahenk.close();
