import { writeFileSync } from 'node:fs';
import { test, expect, type CDPSession } from '@playwright/test';
import { join } from 'node:path';
import {
  getFreePort, launchChromiumWithExtension, makeTempDir, removeDirSafe,
  startBuiltDaemon, startSampleAppServer,
} from './helpers.js';

// Chrome hosts the toolbar popup outside the tab list. Inspect that actual view
// so a tall test tab cannot hide a scrollbar or a clipped final button.
async function inspectPopup(cdp: CDPSession, extensionId: string) {
  const { targetInfos } = await cdp.send('Target.getTargets');
  const target = targetInfos.find(t => t.url === `chrome-extension://${extensionId}/popup.html`)!;
  const { sessionId } = await cdp.send('Target.attachToTarget', { targetId: target.targetId });
  let id = 0;
  async function send(method: string, params = {}) {
    const requestId = ++id;
    const message = JSON.stringify({ id: requestId, method, params });
    const reply = new Promise<any>((resolve, reject) => {
      function receive(event: { sessionId: string; message: string }) {
        if (event.sessionId !== sessionId) return;
        const response = JSON.parse(event.message);
        if (response.id !== requestId) return;
        cdp.off('Target.receivedMessageFromTarget', receive);
        if (response.error) reject(new Error(response.error.message));
        else resolve(response.result);
      }
      cdp.on('Target.receivedMessageFromTarget', receive);
    });
    await cdp.send('Target.sendMessageToTarget', { sessionId, message });
    return reply;
  }
  async function evaluate(expression: string) {
    const response = await send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
    if (response.exceptionDetails) throw new Error('Popup interaction failed');
    return response.result.value;
  }
  return {
    evaluate,
    async fits(name: string) {
      await expect.poll(() => evaluate(`(() => {
        const root = document.documentElement;
        const fits = [...document.querySelectorAll('button, summary, input, code')].every(el => {
          const r = el.getBoundingClientRect();
          return !el.checkVisibility() || !r.width || (r.left >= 0 && r.right <= innerWidth && r.top >= 0 && r.bottom <= innerHeight);
        });
        return fits && innerWidth >= 340 && innerWidth <= 360 && innerHeight < 460 &&
          root.scrollWidth === root.clientWidth && root.scrollHeight === root.clientHeight;
      })()`)).toBe(true);
      await evaluate('Promise.all(document.getAnimations().map(a => a.finished)).then(() => true)');
      const [width, height] = await evaluate('[innerWidth, innerHeight]');
      const { data } = await send('Page.captureScreenshot', {
        format: 'png', clip: { x: 0, y: 0, width, height, scale: 1 },
      });
      writeFileSync(test.info().outputPath(name + '.png'), Buffer.from(data, 'base64'));
    },
  };
}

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
    await popup.evaluate('document.querySelector("#copy-cmd-btn").click()');
    await expect.poll(() => popup.evaluate('document.querySelector("#copy-cmd-btn").textContent')).toBe('Copied');
    await popup.fits('copied');
    await popup.evaluate('document.querySelector("#connection summary").click()');
    await expect.poll(() => popup.evaluate('document.querySelector("#save-btn").offsetHeight')).toBeGreaterThan(0);
    await popup.fits('manual');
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
    await page.getByRole('button', { name: 'Connect MCP' }).click();
    await expect.poll(() => page.evaluate(() => navigator.clipboard.readText())).toBe('npx -y foveo init');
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
