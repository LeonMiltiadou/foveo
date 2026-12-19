import assert from 'node:assert/strict';
import { once } from 'node:events';
import { cpSync, readFileSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { join } from 'node:path';
import { EXTENSION_DIST_PATH, launchChromiumWithExtension, makeTempDir, removeDirSafe, startSampleAppServer } from './helpers.ts';
import { finishBrowserLink, sendBrowserNote } from './browser-inbox.ts';
import { checkBooking } from './booking-goal.mjs';

// Only the setup driver sees the temporary invitations. Keep them out of arguments and logs.
const [recent, legacy, other] = JSON.parse(readFileSync(0, 'utf8')).map(raw => new URL(raw));
for (const link of [recent, legacy, other]) {
  if (link.protocol !== 'http:' || link.hostname !== '127.0.0.1' || link.pathname !== '/pair') process.exit(1);
}
assert(recent.origin === legacy.origin && other.origin !== legacy.origin);
const home = makeTempDir('browser-inbox-');
const app = await startSampleAppServer();
const booking = createServer((_, res) => {
  res.setHeader('content-type', 'text/html');
  res.end('<title>Booking</title><h1>Book a visit</h1><button id="choose" style="position:absolute;left:160px;top:160px;background:#2154aa;color:white;padding:18px;border:0">Choose a time</button>');
});
booking.listen(0, '127.0.0.1');
await once(booking, 'listening');
const page = 'http://127.0.0.1:' + booking.address().port;
const extension = join(home, 'extension');
const launch = name => launchChromiumWithExtension(join(home, name), 1, undefined, false, [], extension);
let phase = 'setup';
try {
  cpSync(EXTENSION_DIST_PATH, extension, { recursive: true });
  const file = join(extension, 'manifest.json');
  const manifest = JSON.parse(readFileSync(file, 'utf8'));
  writeFileSync(file, JSON.stringify({ ...manifest, version: '0.0.1' }));
  for (const [profile, link] of [['existing', legacy], ['elsewhere', other]]) {
    const browser = await launch(profile);
    try {
      assert.equal(await browser.serviceWorker.evaluate(() => chrome.runtime.getManifest().version), '0.0.1');
      await finishBrowserLink(browser, link.origin, link.href);
    } finally { await browser.close(); }
  }
  cpSync(EXTENSION_DIST_PATH, extension, { recursive: true });
  phase = 'unrelated browser';
  const browser = await launch('recent');
  try {
    await sendBrowserNote(browser, app.url, recent.origin, 'Move the plan button beside its heading', recent.href);
  } finally { await browser.close(); }
  for (const profile of ['existing', 'elsewhere']) {
    phase = 'booking ' + profile;
    const updated = await launch(profile);
    try {
      assert.equal(await updated.serviceWorker.evaluate(() => chrome.runtime.getManifest().version), manifest.version);
      const report = await checkBooking(updated, page, recent.origin);
      assert(report.startsWith(profile === 'existing' ? 'The extension reached' : 'Different Inbox'));
      console.log(report);
      if (profile === 'elsewhere') {
        phase = 'checking the unsent note';
        const scratch = await updated.context.newPage();
        await scratch.setContent('<textarea autofocus></textarea>');
        const paste = scratch.locator('textarea');
        await paste.press(process.platform === 'darwin' ? 'Meta+v' : 'Control+v');
        assert((await paste.inputValue()).includes('Show the time zone here'));
      }
    } finally { await updated.close(); }
  }
} catch {
  console.log('Browser journey stopped during ' + phase);
  process.exitCode = 1;
} finally {
  booking.close();
  await app.close();
  removeDirSafe(home);
}
