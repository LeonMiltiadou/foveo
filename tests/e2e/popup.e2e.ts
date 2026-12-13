import { once } from 'node:events';
import { inspectPopup } from './toolbar.js';
import { test, expect } from '@playwright/test';
import { join } from 'node:path';
import {
  getFreePort, launchChromiumWithExtension, makeTempDir, removeDirSafe,
  startBuiltDaemon, startSampleAppServer,
} from './helpers.js';

test('Chrome action popup fits before and after setup', async () => {
  const temp = makeTempDir('fvo-popup-');
  const app = await startSampleAppServer();
  const browser = await launchChromiumWithExtension(join(temp, 'profile'));
  let daemon = await startBuiltDaemon({ homeDir: temp, storeDir: join(temp, 'store'), port: await getFreePort() });
  try {
    const { context, serviceWorker, extensionId } = browser;
    const page = await context.newPage();
    await page.goto(app.url);
    const cdp = await context.newCDPSession(page);
    await serviceWorker.evaluate(() => chrome.action.openPopup());
    const popup = await inspectPopup(cdp, extensionId);
    const status = () => popup.evaluate('document.querySelector("#status-badge").textContent');
    await expect.poll(status).toBe('Not paired');
    expect(await popup.evaluate('document.querySelector("#setup").open')).toBe(true);
    await popup.fits('unpaired');
    expect(await popup.evaluate('document.querySelector("#setup a").href')).toBe('https://github.com/LeonMiltiadou/foveo#local-setup');
    expect(await popup.evaluate('document.body.innerText')).toContain('Copy Prompt works without pairing');
    expect(await popup.evaluate('document.body.innerText')).not.toContain('npx');
    await popup.evaluate('document.querySelector("#connection summary").click()');
    await expect.poll(() => popup.evaluate('document.querySelector("#save-btn").offsetHeight')).toBeGreaterThan(0);
    await popup.fits('manual');
    await popup.evaluate('document.querySelector("#switch-method").click()');
    await popup.fits('token');
    await popup.evaluate('document.querySelector("#token-input").value = "sample"');
    await popup.evaluate('document.querySelector("#reveal-btn").click()');
    expect(await popup.evaluate('document.querySelector("#token-input").type')).toBe('text');
    await popup.evaluate('document.querySelector("#reveal-btn").click()');
    expect(await popup.evaluate('document.querySelector("#token-input").type')).toBe('password');
    await popup.evaluate(`document.querySelector('#server-url').value = ${JSON.stringify(daemon.baseUrl)};
      document.querySelector('#token-input').value = ${JSON.stringify(daemon.token)};
      document.querySelector('#save-btn').click();`);
    await expect.poll(status).toBe('Connected');
    await popup.fits('saved');
    await popup.evaluate('document.querySelector("#connection summary").click()');
    await expect.poll(() => popup.evaluate('innerHeight')).toBeLessThan(300);
    await popup.fits('connected');
    await daemon.stop();
    await popup.evaluate('window.close()');
    await expect.poll(async () => (await cdp.send('Target.getTargets')).targetInfos
      .some(t => t.url === `chrome-extension://${extensionId}/popup.html`)).toBe(false);
    await serviceWorker.evaluate(() => chrome.action.openPopup());
    const waiting = await inspectPopup(cdp, extensionId);
    await expect.poll(() => waiting.evaluate('document.querySelector("#status-badge").textContent')).toBe('Paired · Waiting');
    expect(await waiting.evaluate('document.body.innerText')).toContain(
      'Paired. Connects automatically when your agent session opens, or use Copy Prompt anytime.');
    await waiting.fits('waiting');
    daemon = await startBuiltDaemon({ homeDir: temp, storeDir: daemon.storeDir, port: daemon.port });
    await expect.poll(() => waiting.evaluate('document.querySelector("#status-badge").textContent')).toBe('Connected');
    await waiting.fits('reconnected');
  } finally {
    await browser.close();
    await daemon.stop();
    await app.close();
    removeDirSafe(temp);
  }
});

test('Start Pin Mode and copy feedback from the toolbar without pairing', async () => {
  const temp = makeTempDir('fvo-standalone-');
  const app = await startSampleAppServer();
  const browser = await launchChromiumWithExtension(temp);
  try {
    const { context, extensionId, serviceWorker } = browser;
    await context.grantPermissions(['clipboard-write', 'clipboard-read'], { origin: new URL(app.url).origin });
    const page = await context.newPage();
    await page.goto(app.url);
    const cdp = await context.newCDPSession(page);
    await serviceWorker.evaluate(() => chrome.action.openPopup());
    const popup = await inspectPopup(cdp, extensionId);
    await expect.poll(() => popup.evaluate('document.querySelector("#toggle-btn").disabled')).toBe(false);
    await popup.evaluate('document.querySelector("#toggle-btn").click()');
    const hint = page.getByText('Click to pin or drag a box · Esc to exit');
    await expect(hint).toBeVisible();
    await expect(page.getByRole('button', { name: 'Copy Prompt' })).toBeDisabled();
    await page.locator('.fvo-dock').screenshot({ path: test.info().outputPath('first-pin.png') });
    await page.keyboard.press('Escape');
    await expect(page.locator('.fvo-dock')).toBeHidden();
    await serviceWorker.evaluate(() => chrome.action.openPopup());
    const reopened = await inspectPopup(cdp, extensionId);
    await expect.poll(() => reopened.evaluate('document.querySelector("#toggle-btn").disabled')).toBe(false);
    await reopened.evaluate('document.querySelector("#toggle-btn").click()');
    // Check where the button sends visitors without fetching a public page in CI.
    await context.route('https://github.com/**', route => route.abort());
    await cdp.send('Page.enable');
    await page.evaluate(() => navigator.clipboard.writeText('Existing feedback'));
    const opened = once(cdp, 'Page.windowOpen');
    await page.getByRole('button', { name: 'Connect MCP' }).click();
    expect((await opened)[0].url).toBe('https://github.com/LeonMiltiadou/foveo#local-setup');
    await page.bringToFront();
    expect(await page.evaluate(() => navigator.clipboard.readText())).toBe('Existing feedback');
    await expect(page.locator('.fvo-target-picker')).toHaveCount(0);
    for (const [selector, note] of [['#upgrade-btn', 'Align the button'], ['#dark-webhook-btn', 'Increase the contrast']]) {
      await page.locator(selector).click();
      await expect(hint).toBeHidden();
      const input = page.getByRole('textbox', { name: 'Pin note' });
      await input.fill(note);
      await input.press('Enter');
    }
    await page.getByRole('button', { name: 'Copy Prompt' }).click();
    await expect(page.locator('.fvo-toast')).toHaveText('Copied prompt');
    const prompt = await page.evaluate(() => navigator.clipboard.readText());
    for (const text of [app.url, 'Viewport:', 'Align the button', 'Increase the contrast', '#upgrade-btn', '#dark-webhook-btn']) {
      expect(prompt).toContain(text);
    }
    await page.getByRole('button', { name: 'Done' }).click();
    await expect(page.locator('.fvo-dock')).toBeHidden();
  } finally {
    await browser.close();
    await app.close();
    removeDirSafe(temp);
  }
});

test('Chrome toolbar explains why a blank tab cannot be pinned', async () => {
  const temp = makeTempDir('fvo-restricted-');
  const browser = await launchChromiumWithExtension(temp);
  try {
    const page = await browser.context.newPage();
    await page.goto('about:blank');
    const cdp = await browser.context.newCDPSession(page);
    await browser.serviceWorker.evaluate(() => chrome.action.openPopup());
    const popup = await inspectPopup(cdp, browser.extensionId);
    await expect.poll(() => popup.evaluate('document.querySelector("#page-hint").textContent')).toContain('localhost');
    expect(await popup.evaluate('document.querySelector("#toggle-btn").hidden')).toBe(true);
    await popup.fits('restricted');
  } finally {
    await browser.close();
    removeDirSafe(temp);
  }
});
