// Hands off-by-default invariants:
// 1. Fresh install has Hands OFF (zero polling, zero hands_* tools, Pin Mode unchanged);
//    turning on and off leaves no tools, executor, or polling behind.
// 2. An Off the hub missed stays pending and revokes once the hub returns.
import fs from 'node:fs';
import path from 'node:path';
import { expect, test } from '@playwright/test';
import { startBuiltDaemon, type DaemonHandle } from './helpers.js';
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

const handsRequests = () => rig.browser.serviceWorker.evaluate(() =>
  performance.getEntriesByType('resource').filter((e) => e.name.includes('/v1/hands')).map((e) => e.name));
const handsStarts = () => rig.browser.serviceWorker.evaluate(() =>
  performance.getEntriesByType('resource').filter((e) => e.name.includes('/v1/hands')).map((e) => e.startTime));
const handsTools = async () => (await rig.mcp.listTools()).tools.map((t) => t.name).filter((n) => n.startsWith('hands_'));

async function openPopup() {
  const popup = await rig.browser.context.newPage();
  await popup.setViewportSize({ width: 340, height: 560 });
  await popup.goto(`chrome-extension://${rig.browser.extensionId}/popup.html`, { waitUntil: 'domcontentloaded' });
  await expect(popup.locator('#status-badge')).toHaveText('Hub ready');
  return popup;
}

test('fresh install has Hands off, Pin Mode untouched, and turning off leaves zero polling or tools', async () => {
  const popup = await openPopup();
  await expect(popup.locator('#hands-live')).toBeHidden();
  await popup.locator('#settings-btn').click();
  await expect(popup.locator('#hands-switch')).not.toBeChecked();
  await popup.close();

  await new Promise((r) => setTimeout(r, 1500));
  expect(await handsRequests()).toEqual([]);
  expect(fs.existsSync(path.join(rig.home, 'store', 'hands.json'))).toBe(false);
  expect((await status(rig)).enabled).toBe(false);
  expect(await handsTools()).toEqual([]);

  // Pin Mode works identically with Hands off.
  const page = await openLab(rig, 'form.html');
  const opener = await openPopup();
  await page.bringToFront();
  await opener.evaluate(() => chrome.runtime.sendMessage({ type: 'TOGGLE_ACTIVE_TAB' }));
  await expect(page.locator('#foveo-root .fvo-dock')).toBeVisible();
  expect(await page.locator('#foveo-root [data-foveo-hands]').count()).toBe(0);
  await opener.close();
  await page.close();

  // Turning Hands on and off again leaves zero tools, executor, token, or polling.
  await turnHandsOn(rig);
  expect((await handsTools()).sort()).toEqual(['hands_end_session', 'hands_look', 'hands_run', 'hands_status', 'hands_stop']);
  const liveTab = await openLab(rig, 'form.html');
  await tool(rig, 'hands_look', {});
  await liveTab.close();

  const offPopup = await openPopup();
  await offPopup.locator('#hands-live .switch').click();
  await expect(offPopup.locator('#hands-live')).toBeHidden();
  await offPopup.close();

  await expect.poll(async () => (await status(rig)).surfaces?.browser?.executors ?? 0, { timeout: 30_000 }).toBe(0);
  expect((await status(rig)).enabled).toBe(false);
  expect(await handsTools()).toEqual([]);
  expect(await rig.browser.serviceWorker.evaluate(() => chrome.storage.local.get('foveoHands'))).toEqual({ foveoHands: { enabled: false } });
  await expect.poll(async () => (await handsRequests()).some((u) => u.endsWith('/v1/hands/executor/leave'))).toBe(true);
  const offAt = Math.max(...await handsStarts());
  await new Promise((r) => setTimeout(r, 2000));
  expect((await handsStarts()).filter((t) => t > offAt)).toEqual([]);
});

test('an Off the hub missed stays pending and completes once the hub returns', async () => {
  await turnHandsOn(rig);
  const { port, storeDir, baseUrl } = rig.daemon;
  await rig.daemon.stop();

  const popup = await rig.browser.context.newPage();
  await popup.setViewportSize({ width: 340, height: 560 });
  await popup.goto(`chrome-extension://${rig.browser.extensionId}/popup.html`, { waitUntil: 'domcontentloaded' });
  await popup.locator('#hands-live .switch').click();
  await expect(popup.locator('#hands-note')).toHaveText('Off here. The hub turns off too the next time this menu opens with Foveo running.');
  await popup.close();

  const pending = await rig.browser.serviceWorker.evaluate(() => chrome.storage.local.get('foveoHands'));
  expect(pending.foveoHands.enabled).toBe(false);
  expect(pending.foveoHands.leaves.map((l: { serverUrl: string }) => l.serverUrl)).toEqual([baseUrl]);

  restarted = await startBuiltDaemon({ homeDir: rig.home, storeDir, port });
  expect((await status(rig)).enabled).toBe(true);

  const retryPopup = await rig.browser.context.newPage();
  await retryPopup.goto(`chrome-extension://${rig.browser.extensionId}/popup.html`, { waitUntil: 'domcontentloaded' });
  await expect.poll(async () => (await status(rig)).enabled, { timeout: 15_000 }).toBe(false);
  await expect.poll(() => rig.browser.serviceWorker.evaluate(() => chrome.storage.local.get('foveoHands')))
    .toEqual({ foveoHands: { enabled: false } });
  await retryPopup.close();
});
