// A fresh install has Hands off: no switch on, no polling, no hands_* tools, and Pin Mode exactly as
// before. Turning Hands on and off again from the popup leaves nothing running behind.
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { expect, test } from '@playwright/test';
import { getFreePort, startBuiltDaemon, type DaemonHandle } from './helpers.js';
import { openLab, startHandsRig, status, tool, turnHandsOn, type HandsRig } from './hands-helpers.js';

test.describe.configure({ mode: 'serial' });

let rig: HandsRig;
let restarted: DaemonHandle | undefined;

test.beforeAll(async () => {
  rig = await startHandsRig('off');
});

test.afterAll(async () => {
  await restarted?.stop();
  await rig?.close();
});

// Every Hands request the service worker made, with when it started (entries land when they end).
const handsRequests = () => rig.browser.serviceWorker.evaluate(() =>
  performance.getEntriesByType('resource').filter((e) => e.name.includes('/v1/hands')).map((e) => e.name));
const handsStarts = () => rig.browser.serviceWorker.evaluate(() =>
  performance.getEntriesByType('resource').filter((e) => e.name.includes('/v1/hands')).map((e) => e.startTime));
const handsTools = async () => (await rig.mcp.listTools()).tools.map((t) => t.name).filter((n) => n.startsWith('hands_'));

/** Whether the Hands page script is loaded in the extension's own (isolated) world of a tab. */
const handsLoaded = (url: string) => rig.browser.serviceWorker.evaluate(async (url) => {
  const [tab] = await chrome.tabs.query({ url });
  const [result] = await chrome.scripting.executeScript({ target: { tabId: tab.id! }, func: () => '__foveoHands' in window });
  return result.result as boolean;
}, url);

async function openPopup() {
  const popup = await rig.browser.context.newPage();
  await popup.setViewportSize({ width: 340, height: 560 });
  await popup.goto(`chrome-extension://${rig.browser.extensionId}/popup.html`, { waitUntil: 'domcontentloaded' });
  await expect(popup.locator('#status-badge')).toHaveText('Hub ready');
  return popup;
}

test('a fresh install has Hands off and makes no Hands requests', async () => {
  const popup = await openPopup();
  await expect(popup.locator('#hands-live')).toBeHidden();
  await popup.locator('#settings-btn').click();
  await expect(popup.locator('#hands')).toBeVisible();
  await expect(popup.locator('#hands-switch')).not.toBeChecked();
  await expect(popup.locator('#hands-note')).toHaveText('Passwords and card fields stay with you.');
  await popup.close();

  // Give a stray loop time to show itself, then check every side.
  await new Promise((r) => setTimeout(r, 2_500));
  expect(await rig.browser.serviceWorker.evaluate(() => chrome.storage.local.get('foveoHands'))).toEqual({});
  expect(await handsRequests()).toEqual([]);
  expect(fs.existsSync(path.join(rig.home, 'store', 'hands.json'))).toBe(false);
  const hub = await status(rig);
  expect(hub.enabled).toBe(false);
  expect(hub.surfaces?.browser?.executors ?? 0).toBe(0);
  expect(await handsTools()).toEqual([]);
});

test('Pin Mode is unchanged while Hands is off', async () => {
  const page = await openLab(rig, 'form.html');
  const popup = await rig.browser.context.newPage();
  await popup.goto(`chrome-extension://${rig.browser.extensionId}/popup.html`, { waitUntil: 'domcontentloaded' });
  await page.bringToFront();
  await popup.evaluate(() => chrome.runtime.sendMessage({ type: 'TOGGLE_ACTIVE_TAB' }));
  await expect(page.locator('#foveo-root .fvo-dock')).toBeVisible();
  expect(await page.locator('#foveo-root [data-foveo-hands]').count()).toBe(0);
  // Pin Mode is running in this tab, and the Hands code is not loaded alongside it.
  expect(await handsLoaded(page.url())).toBe(false);
  await page.getByRole('button', { name: 'Save draft' }).click();
  await page.getByRole('textbox', { name: 'Pin note' }).fill('Make this button clearer');
  await page.getByRole('textbox', { name: 'Pin note' }).press('Enter');
  await expect(page.locator('#foveo-root .fvo-count')).toHaveText('1 pin');
  expect(await handsRequests()).toEqual([]);
  expect(rig.pageErrors).toEqual([]);
  await popup.close();
  await page.close();
});

test('turning Hands on and off again leaves no tools, executor or polling behind', async () => {
  await turnHandsOn(rig);
  expect((await handsTools()).sort()).toEqual(['hands_end_session', 'hands_look', 'hands_run', 'hands_status', 'hands_stop']);
  expect((await handsRequests()).some((u) => u.endsWith('/v1/hands/executor/enroll'))).toBe(true);
  // The same check sees the Hands script once Hands has acted in a tab.
  const page = await openLab(rig, 'form.html');
  expect(await handsLoaded(page.url())).toBe(false);
  await tool(rig, 'hands_look', {});
  expect(await handsLoaded(page.url())).toBe(true);
  await page.close();

  const popup = await openPopup();
  await expect(popup.locator('#hands-live')).toBeVisible();
  await popup.locator('#hands-live .switch').click();
  await expect(popup.locator('#hands-live')).toBeHidden();
  await popup.close();

  await expect.poll(async () => (await status(rig)).surfaces?.browser?.executors ?? 0, { timeout: 30_000 }).toBe(0);
  expect((await status(rig)).enabled).toBe(false);
  expect(await handsTools()).toEqual([]);
  // The executor token is gone; only the off switch is remembered.
  expect(await rig.browser.serviceWorker.evaluate(() => chrome.storage.local.get('foveoHands'))).toEqual({ foveoHands: { enabled: false } });
  // The goodbye to the hub is the last Hands request; after it nothing polls again.
  await expect.poll(async () => (await handsRequests()).some((u) => u.endsWith('/v1/hands/executor/leave'))).toBe(true);
  const offAt = Math.max(...await handsStarts());
  await new Promise((r) => setTimeout(r, 3_000));
  expect((await handsStarts()).filter((t) => t > offAt)).toEqual([]);
});

test('an Off the hub missed stays pending, says so, and reaches the hub once it is back', async () => {
  await turnHandsOn(rig);
  const { port, storeDir, baseUrl } = rig.daemon;
  await rig.daemon.stop();

  const popup = await rig.browser.context.newPage();
  await popup.setViewportSize({ width: 340, height: 560 });
  await popup.goto(`chrome-extension://${rig.browser.extensionId}/popup.html`, { waitUntil: 'domcontentloaded' });
  await popup.locator('#hands-live .switch').click();
  await expect(popup.locator('#hands-live')).toBeHidden();
  // The notice is about that Off, so Settings opens to show it.
  await expect(popup.locator('#hands-switch')).not.toBeChecked();
  await expect(popup.locator('#hands-note')).toBeVisible();
  await expect(popup.locator('#hands-note')).toHaveText('Off here. The hub turns off too the next time this menu opens with Foveo running.');
  await popup.close();
  // The leave is kept for that hub until it answers.
  const pending = await rig.browser.serviceWorker.evaluate(() => chrome.storage.local.get('foveoHands'));
  expect(pending.foveoHands.enabled).toBe(false);
  expect(pending.foveoHands.token).toBeUndefined();
  expect(pending.foveoHands.leaves.map((l: { serverUrl: string }) => l.serverUrl)).toEqual([baseUrl]);

  // The hub comes back with Hands still on, because the Off never reached it.
  restarted = await startBuiltDaemon({ homeDir: rig.home, storeDir, port });
  expect((await status(rig)).enabled).toBe(true);

  // A hub that cannot read its token store answers 503, not 401, so the browser keeps the Off pending.
  const tokensFile = path.join(storeDir, 'hands', 'tokens.json');
  const tokensText = fs.readFileSync(tokensFile, 'utf8');
  fs.writeFileSync(tokensFile, '{ not json');
  const leaveTries = () => rig.browser.serviceWorker.evaluate(() =>
    performance.getEntriesByType('resource').filter((e) => e.name.endsWith('/v1/hands/executor/leave')).length);
  const before = await leaveTries();
  const broken = await rig.browser.context.newPage();
  await broken.goto(`chrome-extension://${rig.browser.extensionId}/popup.html`, { waitUntil: 'domcontentloaded' });
  await expect.poll(leaveTries, { timeout: 15_000 }).toBeGreaterThan(before);
  // What the browser was told: the pending token itself gets a 503 while the store is unreadable.
  const pendingToken = pending.foveoHands.leaves[0].token as string;
  const answer = await fetch(`${baseUrl}/v1/hands/executor/leave`, {
    method: 'POST', headers: { Authorization: `Bearer ${pendingToken}`, 'Content-Type': 'application/json' }, body: '{}',
  });
  expect(answer.status).toBe(503);
  await broken.close();
  const kept = await rig.browser.serviceWorker.evaluate(() => chrome.storage.local.get('foveoHands'));
  expect(kept.foveoHands.leaves).toHaveLength(1);
  expect(kept.foveoHands.unconfirmed).toBeUndefined();
  fs.writeFileSync(tokensFile, tokensText, { mode: 0o600 });

  // Opening the popup retries the leave: the hub turns Hands off and the notice clears.
  const again = await rig.browser.context.newPage();
  await again.goto(`chrome-extension://${rig.browser.extensionId}/popup.html`, { waitUntil: 'domcontentloaded' });
  await expect.poll(async () => (await status(rig)).enabled, { timeout: 15_000 }).toBe(false);
  await expect.poll(() => rig.browser.serviceWorker.evaluate(() => chrome.storage.local.get('foveoHands')))
    .toEqual({ foveoHands: { enabled: false } });
  await again.reload({ waitUntil: 'domcontentloaded' });
  await again.locator('#settings-btn').click();
  await expect(again.locator('#hands-note')).toHaveText('Passwords and card fields stay with you.');
  await again.close();
});

test('a leave retry that finishes during a switch keeps the switch and every other pending leave', async () => {
  // Two older hubs still owe an Off. Hub "slow" holds its answer until Hands has been turned on here;
  // hub "gone" never answers. Neither is the hub Hands turns on with.
  let release!: () => void;
  const released = new Promise<void>((resolve) => { release = resolve; });
  let seen = 0;
  const slow = http.createServer((req, res) => {
    if (req.url !== '/v1/hands/executor/leave') return void res.writeHead(404).end();
    seen += 1;
    void released.then(() => res.writeHead(200, { 'Content-Type': 'application/json' }).end('{"ok":true}'));
  });
  const slowPort = await getFreePort();
  await new Promise<void>((resolve) => slow.listen(slowPort, '127.0.0.1', resolve));
  const slowUrl = `http://127.0.0.1:${slowPort}`;
  const goneUrl = `http://127.0.0.1:${await getFreePort()}`;
  try {
    await rig.browser.serviceWorker.evaluate(({ slowUrl, goneUrl }) => chrome.storage.local.set({ foveoHands: {
      enabled: false,
      leaves: [{ serverUrl: slowUrl, token: `fvh_${'a'.repeat(64)}` }, { serverUrl: goneUrl, token: `fvh_${'b'.repeat(64)}` }],
    } }), { slowUrl, goneUrl });

    // Opening the popup starts the retry; the slow hub now holds its leave open.
    const popup = await rig.browser.context.newPage();
    await popup.setViewportSize({ width: 340, height: 560 });
    await popup.goto(`chrome-extension://${rig.browser.extensionId}/popup.html`, { waitUntil: 'domcontentloaded' });
    await expect(popup.locator('#status-badge')).toHaveText('Hub ready');
    await popup.locator('#settings-btn').click();
    await expect.poll(() => seen, { timeout: 15_000, intervals: [20] }).toBe(1);

    // Hands turns on while that leave is still in flight (the browser gives up on it after 3 seconds).
    await popup.locator('#hands .switch').click();
    await expect.poll(async () => (await rig.browser.serviceWorker.evaluate(() => chrome.storage.local.get('foveoHands'))).foveoHands.enabled,
      { timeout: 2_000, intervals: [20] }).toBe(true);
    const during = await rig.browser.serviceWorker.evaluate(() => chrome.storage.local.get('foveoHands'));
    expect(during.foveoHands.enabled).toBe(true);
    expect(during.foveoHands.leaves.map((l: { serverUrl: string }) => l.serverUrl).sort()).toEqual([goneUrl, slowUrl].sort());

    // The slow hub confirms. Only its own leave goes: Hands stays on and the other hub's leave stays pending.
    release();
    await popup.close();
    await expect.poll(async () => (await rig.browser.serviceWorker.evaluate(() => chrome.storage.local.get('foveoHands')))
      .foveoHands.leaves?.map((l: { serverUrl: string }) => l.serverUrl)).toEqual([goneUrl]);
    const after = (await rig.browser.serviceWorker.evaluate(() => chrome.storage.local.get('foveoHands'))).foveoHands;
    expect(after.enabled).toBe(true);
    expect(after.serverUrl).toBe(rig.daemon.baseUrl);
    expect(typeof after.token).toBe('string');
    expect(after.unconfirmed).toBeUndefined();
    await expect.poll(async () => (await status(rig)).surfaces?.browser?.executors, { timeout: 15_000 }).toBe(1);
    // The leave that finished is the one held across the switch, not a later retry.
    expect(seen).toBe(1);
  } finally {
    release();
    slow.closeAllConnections();
    await new Promise((resolve) => slow.close(resolve));
  }
});
