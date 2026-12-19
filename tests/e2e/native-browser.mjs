import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { launchChromiumWithExtension, makeTempDir, removeDirSafe, startSampleAppServer } from './helpers.ts';
import { sendBrowserNote } from './browser-inbox.ts';

// Only the one-time link goes through stdin. Keep it out of process arguments and logs.
const link = new URL(readFileSync(0, 'utf8'));
if (link.protocol !== 'http:' || link.hostname !== '127.0.0.1' || link.pathname !== '/pair') process.exit(1);
const home = makeTempDir('browser-inbox-');
const app = await startSampleAppServer();
try {
  const browser = await launchChromiumWithExtension(join(home, 'profile'));
  try {
    await sendBrowserNote(browser, app.url, link.origin, 'Move the plan button beside its heading', link.href);
  } finally { await browser.close(); }
} finally {
  await app.close();
  removeDirSafe(home);
}
