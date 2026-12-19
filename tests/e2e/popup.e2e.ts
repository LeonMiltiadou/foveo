import { inspectPopup, pauseWorker } from './toolbar.js';
import { test, expect, type BrowserContext } from '@playwright/test';
import { join } from 'node:path';
import {
  getFreePort, launchChromiumWithExtension, makeTempDir, removeDirSafe,
  startBuiltDaemon, startSampleAppServer,
} from './helpers.js';

type Popup = Awaited<ReturnType<typeof inspectPopup>>;

async function reachShortcuts(popup: Popup) {
  const gear = 'Settings and shortcuts';
  expect(await popup.accessible('button', gear)).toBe(true);
  expect(await popup.evaluate('document.querySelector("#settings-btn").title')).toBe(gear);
  if (!await popup.accessible('button', gear, true)) await popup.press('Tab');
  expect(await popup.accessible('button', gear, true)).toBe(true);
  await popup.press('Enter');
  expect(await popup.accessible('heading', 'Settings')).toBe(true);
  expect(await popup.accessible('button', 'Back', true)).toBe(true);
  await popup.press('Tab');
  expect(await popup.accessible('button', 'Keyboard shortcuts', true)).toBe(true);
  expect(await popup.evaluate('document.querySelector("#setup details[open]") === null')).toBe(true);
}

async function openChromeShortcuts(context: BrowserContext, popup: Popup) {
  await reachShortcuts(popup);
  const [settings] = await Promise.all([context.waitForEvent('page'), popup.press('Enter', true)]);
  await expect(settings).toHaveURL('chrome://extensions/shortcuts');
  return settings;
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
    await expect.poll(status).toBe('Not connected');
    // Unpaired is not a gate: Pin Mode and Copy come first, connecting is one link away.
    expect(await popup.evaluate('document.querySelector("#config").hidden')).toBe(true);
    expect(await popup.evaluate('document.querySelector("#toggle-btn").hidden')).toBe(false);
    expect(await popup.evaluate('getComputedStyle(document.querySelector("#toggle-btn")).backgroundColor')).toBe('rgb(224, 82, 60)');
    const isMac = process.platform === 'darwin';
    const key = await serviceWorker.evaluate(async () =>
      (await chrome.commands.getAll()).find(command => command.name === 'toggle-pin-mode')?.shortcut);
    await expect.poll(() => popup.evaluate('document.querySelector("#shortcut").textContent')).toBe(key || '');
    expect(await popup.evaluate('document.body.innerText')).toContain('Works now with Copy.');
    expect(await popup.evaluate('document.body.innerText')).toContain('No account, no upload.');
    await popup.fits('unpaired');
    await reachShortcuts(popup);
    expect(await popup.evaluate('document.body.innerText')).toContain('Copy works without an agent.');
    await popup.fits('standalone-settings');
    await popup.press('Escape');
    expect(await popup.accessible('button', 'Settings and shortcuts', true)).toBe(true);
    await popup.press('Tab');
    await popup.press('Tab');
    expect(await popup.accessible('button', 'Connect an agent to send directly →', true)).toBe(true);
    await popup.press('Enter');
    expect(await popup.evaluate('document.querySelector("#config").hidden')).toBe(false);
    expect(await popup.accessible('heading', 'Settings')).toBe(true);
    // Three plain choices. The Mac app option only shows on a Mac.
    expect(await popup.evaluate('document.querySelector("#opt-mac").hidden')).toBe(!isMac);
    expect(await popup.evaluate(isMac ? 'document.querySelector("#opt-mac").open' : 'document.querySelector("#opt-cli").open')).toBe(true);
    if (isMac) {
      await popup.evaluate('document.querySelector("#opt-cli summary").click()');
      expect(await popup.evaluate('document.querySelector("#opt-cli").open')).toBe(true);
    }
    expect(await popup.evaluate('document.querySelector(".settings-links a").href')).toBe('https://usefoveo.com/#install');
    expect(await popup.evaluate('document.body.innerText')).toContain('npx foveo init');
    expect(await popup.evaluate('document.querySelector("#cursor").href')).toContain('cursor://anysphere.cursor-deeplink/mcp/install?name=foveo');
    await popup.fits('connect');
    expect(await popup.accessible('button', 'Back', true)).toBe(true);
    await popup.press('Enter');
    expect(await popup.accessible('button', 'Connect an agent to send directly →', true)).toBe(true);
    await popup.press('Enter');
    await popup.evaluate('document.querySelector("#opt-cursor summary").click()');
    expect(await popup.evaluate('document.querySelector("#opt-cli").open')).toBe(false);
    await popup.fits('cursor');
    // Bridge URL, code and token sit under Advanced.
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
    await expect.poll(status).toBe('Hub ready');
    // Paired: straight back to the main view, where Start Pin Mode is the next step.
    expect(await popup.evaluate('document.querySelector("#back-btn").hidden')).toBe(true);
    expect(await popup.evaluate('document.querySelector("#config").hidden')).toBe(true);
    await expect.poll(() => popup.evaluate('innerHeight')).toBeLessThan(240);
    expect(await popup.evaluate('document.body.innerText')).toContain('Pins go straight to your agent.');
    // Green means resolved and nothing else: a ready hub is a neutral ink dot.
    const dot = await popup.evaluate('getComputedStyle(document.querySelector("#status-dot")).backgroundColor');
    expect(['rgb(24, 163, 102)', 'rgb(50, 213, 131)', 'rgb(47, 168, 90)']).not.toContain(dot);
    expect(dot).toBe(await popup.evaluate('getComputedStyle(document.documentElement).color'));
    await popup.fits('connected');
    await reachShortcuts(popup);
    expect(await popup.evaluate('document.querySelector("#main-view").hidden')).toBe(true);
    expect(await popup.evaluate('document.querySelector("#current").hidden')).toBe(false);
    await popup.fits('settings');
    // Disconnect is two-step: neutral first, red to confirm.
    await popup.evaluate('document.querySelector("#disconnect-btn").click()');
    expect(await popup.evaluate('document.querySelector("#disconnect-btn").textContent')).toBe('Disconnect?');
    await expect.poll(() => popup.evaluate('getComputedStyle(document.querySelector("#disconnect-btn")).backgroundColor')).toBe('rgb(220, 38, 38)');
    await popup.evaluate('document.querySelector("#back-btn").click()');
    await popup.evaluate('document.querySelector("#settings-btn").click()');
    expect(await popup.evaluate('document.querySelector("#disconnect-btn").textContent')).toBe('Disconnect');
    await popup.press('Escape');
    expect(await popup.evaluate('document.querySelector("#back-btn").hidden')).toBe(true);
    expect(await popup.evaluate('document.querySelector("#config").hidden')).toBe(true);
    const shortcuts = await openChromeShortcuts(context, popup);
    await shortcuts.close();
    await page.bringToFront();
    await daemon.stop();
    await expect.poll(async () => (await cdp.send('Target.getTargets')).targetInfos
      .some(t => t.url === `chrome-extension://${extensionId}/popup.html`)).toBe(false);
    await serviceWorker.evaluate(() => chrome.action.openPopup());
    const waiting = await inspectPopup(cdp, extensionId);
    await expect.poll(() => waiting.evaluate('document.querySelector("#status-badge").textContent')).toBe('Hub offline');
    expect(await waiting.evaluate('document.querySelector("#config").hidden')).toBe(true);
    expect(await waiting.evaluate('document.querySelector("#offline-row").hidden')).toBe(false);
    expect(await waiting.evaluate('document.body.innerText')).toContain('Hub offline. Copy still works.');
    await waiting.evaluate('document.querySelector("#retry-btn").click()');
    await expect.poll(() => waiting.evaluate('document.querySelector("#retry-btn").textContent')).toBe('Retry');
    await waiting.fits('waiting');
    const resume = await pauseWorker(cdp, extensionId);
    try {
      await waiting.evaluate('document.querySelector("#retry-btn").click()');
      await expect.poll(() => waiting.evaluate('document.querySelector("#status-badge").textContent'),
        { timeout: 6500 }).toBe('Check failed');
      expect(await waiting.evaluate('document.querySelector("#retry-btn").disabled')).toBe(false);
      expect(await waiting.evaluate('document.querySelector("#config").hidden')).toBe(true);
      expect(await waiting.evaluate('document.body.innerText')).toContain('Foveo didn’t respond.');
      await waiting.fits('check-failed');
    } finally {
      await resume();
    }
    daemon = await startBuiltDaemon({ homeDir: temp, storeDir: daemon.storeDir, port: daemon.port });
    await expect.poll(() => waiting.evaluate('document.querySelector("#status-badge").textContent')).toBe('Hub ready');
    expect(await waiting.evaluate('document.querySelector("#offline-row").hidden')).toBe(true);
    expect(await waiting.evaluate('document.querySelector("#config").hidden')).toBe(true);
    await waiting.fits('reconnected');
  } finally {
    await browser.close();
    await daemon.stop();
    await app.close();
    removeDirSafe(temp);
  }
});

test('the popup follows shortcut changes made in Chrome and still starts without a shortcut', async () => {
  const temp = makeTempDir('fvo-shortcuts-');
  const app = await startSampleAppServer();
  const browser = await launchChromiumWithExtension(temp);
  try {
    const { context, extensionId, serviceWorker } = browser;
    const page = await context.newPage();
    await page.goto(app.url);
    const cdp = await context.newCDPSession(page);
    const open = async () => {
      await page.bringToFront();
      await serviceWorker.evaluate(() => chrome.action.openPopup());
      const popup = await inspectPopup(cdp, extensionId);
      await expect.poll(() => popup.evaluate('document.querySelector("#toggle-btn").disabled')).toBe(false);
      return popup;
    };
    const shortcut = () => serviceWorker.evaluate(async () =>
      (await chrome.commands.getAll()).find(command => command.name === 'toggle-pin-mode')?.shortcut);
    const settings = await openChromeShortcuts(context, await open());
    const row = settings.locator('.command-entry').filter({ hasText: 'Toggle Foveo overlay' });
    await row.getByRole('button', { name: /edit shortcut/i }).click();
    await settings.keyboard.press(process.platform === 'darwin' ? 'Meta+Shift+Y' : 'Control+Shift+Y');
    await expect.poll(shortcut).toMatch(/Y$/);
    const assigned = await open();
    await expect.poll(() => assigned.evaluate('document.querySelector("#shortcut").innerText')).toBe(await shortcut());
    expect(await assigned.evaluate('document.querySelector("#shortcut").checkVisibility()')).toBe(true);
    await assigned.fits('assigned');
    await settings.bringToFront();
    await row.locator('#clear').click();
    await expect.poll(shortcut).toBe('');
    const cleared = await open();
    expect(await serviceWorker.evaluate(() => chrome.action.getTitle({}))).toBe('Foveo');
    expect(await cleared.evaluate('document.querySelector("#shortcut").checkVisibility()')).toBe(false);
    await cleared.fits('unassigned');
    await cleared.evaluate('document.querySelector("#toggle-btn").click()');
    await expect(page.locator('.fvo-dock')).toBeVisible();
  } finally {
    await browser.close();
    await app.close();
    removeDirSafe(temp);
  }
});

test('Start Pin Mode and copy a redacted screenshot plus scrubbed prompt without pairing', async () => {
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
    const hint = page.locator('.fvo-start-hint');
    await expect(hint).toHaveText('Click to pin · drag for a region · Esc to exit');
    await expect(page.getByRole('button', { name: 'Copy', exact: true })).toBeDisabled();
    await expect(page.locator('.fvo-count')).toHaveText('No pins');
    // No separate Region tool: Pin covers click and drag.
    await expect(page.locator('[data-tool]')).toHaveCount(2);
    await page.locator('.fvo-dock').screenshot({ path: test.info().outputPath('first-pin.png') });
    await page.keyboard.press('Escape');
    await expect(page.locator('.fvo-dock')).toBeHidden();
    await serviceWorker.evaluate(() => chrome.action.openPopup());
    const reopened = await inspectPopup(cdp, extensionId);
    await expect.poll(() => reopened.evaluate('document.querySelector("#toggle-btn").disabled')).toBe(false);
    await reopened.evaluate('document.querySelector("#toggle-btn").click()');
    // Unpaired, Send becomes "Connect agent" and opens the popup on its connect choices.
    await page.evaluate(() => navigator.clipboard.writeText('Existing feedback'));
    await page.getByRole('button', { name: 'Connect agent' }).click();
    await expect.poll(async () => (await cdp.send('Target.getTargets')).targetInfos
      .map(t => t.url).filter(url => url.includes(extensionId) && url.includes('popup'))).toEqual([`chrome-extension://${extensionId}/popup.html`]);
    const connect = await inspectPopup(cdp, extensionId);
    const isMac = process.platform === 'darwin';
    await expect.poll(() => connect.evaluate('document.querySelector("#config").hidden')).toBe(false);
    expect(await connect.evaluate(isMac ? 'document.querySelector("#opt-mac").open' : 'document.querySelector("#opt-cli").open')).toBe(true);
    await connect.evaluate('window.close()');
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
    await page.getByRole('button', { name: 'Copy', exact: true }).click();
    await expect(page.locator('.fvo-toast')).toHaveText('Copied prompt + screenshot');
    const prompt = await page.evaluate(() => navigator.clipboard.readText());
    for (const text of [app.url, 'Viewport:', 'Align the button', 'Increase the contrast', '#upgrade-btn', '#dark-webhook-btn',
      'Upgrade to Pro', 'Screenshot: attached']) {
      expect(prompt).toContain(text);
    }
    // Redacting the button hides its words from the prompt too, not only its pixels.
    const button = (await page.locator('#upgrade-btn').boundingBox())!;
    await page.keyboard.press('r');
    await expect(page.locator('[data-tool="redact"]')).toHaveAttribute('aria-pressed', 'true');
    await page.mouse.move(button.x - 4, button.y - 4);
    await page.mouse.down();
    await page.mouse.move(button.x + button.width + 4, button.y + button.height + 4, { steps: 3 });
    await page.mouse.up();
    await expect(page.locator('.fvo-redact-box')).toHaveCount(1);
    await page.keyboard.press('p');
    await page.getByRole('button', { name: 'Copy', exact: true }).click();
    await expect(page.locator('.fvo-toast')).toHaveText('Copied prompt + screenshot');
    const items = await page.evaluate(async () => {
      const [item] = await navigator.clipboard.read();
      const text = await (await item.getType('text/plain')).text();
      const png = await item.getType('image/png');
      const bitmap = await createImageBitmap(png);
      return { types: [...item.types].sort(), text, width: bitmap.width };
    });
    expect(items.types).toEqual(['image/png', 'text/plain']);
    expect(items.width).toBeGreaterThan(600);
    expect(items.text).not.toContain('Upgrade to Pro');
    expect(items.text).toContain('[REDACTED]');
    expect(items.text).toContain('Redacted: 1 area');
    // The person's own notes are never scrubbed.
    expect(items.text).toContain('Align the button');
    expect(items.text).not.toContain('redactions apply to screenshots only');

    // Short covered values (<4 chars) and redacted text later removed from the DOM stay scrubbed.
    await page.evaluate(() => {
      const btn = document.createElement('button');
      btn.id = 'short-code-btn';
      btn.textContent = '123';
      btn.style.cssText = 'position:fixed;left:24px;top:24px;padding:8px 14px;z-index:10;';
      document.body.appendChild(btn);
    });
    await page.locator('#short-code-btn').click();
    const shortInput = page.getByRole('textbox', { name: 'Pin note' });
    await shortInput.fill('Check code');
    await shortInput.press('Enter');
    const shortRect = (await page.locator('#short-code-btn').boundingBox())!;
    await page.locator('[data-tool="redact"]').click();
    await expect(page.locator('[data-tool="redact"]')).toHaveAttribute('aria-pressed', 'true');
    await page.mouse.move(shortRect.x - 4, shortRect.y - 4);
    await page.mouse.down();
    await page.mouse.move(shortRect.x + shortRect.width + 4, shortRect.y + shortRect.height + 4, { steps: 3 });
    await page.mouse.up();
    await expect(page.locator('.fvo-redact-box')).toHaveCount(2);
    await page.evaluate(() => {
      document.querySelector('#upgrade-btn')?.remove();
      document.querySelector('#short-code-btn')?.remove();
    });
    await page.locator('[data-tool="pin"]').click();
    await page.getByRole('button', { name: 'Copy', exact: true }).click();
    await expect.poll(() => page.evaluate(() => navigator.clipboard.readText())).toContain('Check code');
    const afterRemove = await page.evaluate(() => navigator.clipboard.readText());
    expect(afterRemove).toContain('Redacted: 2 areas');
    expect(afterRemove).not.toContain('Upgrade to Pro');
    expect(afterRemove).not.toContain('"123"');
    expect(afterRemove).toContain('#short-code-btn');

    await page.getByRole('button', { name: 'Exit Pin Mode' }).click();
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

test('Pin Mode keeps note popovers on-screen across viewport edges, light and dark pages', async () => {
  const temp = makeTempDir('fvo-pin-edges-');
  const app = await startSampleAppServer();
  const browser = await launchChromiumWithExtension(temp);
  try {
    const { context, extensionId, serviceWorker } = browser;
    const page = await context.newPage();
    await page.setViewportSize({ width: 1280, height: 820 });
    await page.goto(app.url);
    await page.setContent(`<!doctype html><html><head><style>
      * { box-sizing: border-box }
      body { margin: 0; font-family: system-ui, sans-serif; min-height: 100vh; background: #fbfbfd; color: #1d1d1f }
      .corner { position: fixed; padding: 10px 16px; border-radius: 8px; border: 1px solid #d1d1d6; background: #fff; color: inherit; cursor: pointer }
      #tl { top: 8px; left: 8px }
      #tr { top: 8px; right: 8px }
      #bl { bottom: 8px; left: 8px }
      #br { bottom: 8px; right: 8px }
      #wide-bar { position: fixed; left: 24px; right: 24px; bottom: 180px; padding: 14px 20px; border-radius: 10px; border: 1px solid #d1d1d6; background: #fff }
      .card { margin: 96px auto 0; max-width: 640px; padding: 24px; border-radius: 14px; border: 1px solid #e5e5ea; background: #fff }
      .secret { display: inline-block; margin-top: 12px; padding: 6px 10px; border-radius: 6px; font-family: monospace; background: rgba(128,128,128,.12) }
      @media (prefers-color-scheme: dark) {
        body { background: #141416; color: #f5f5f7 }
        .card, #wide-bar { background: #1f1f23; border-color: rgba(255,255,255,.12) }
        .corner { background: #26262b; border-color: rgba(255,255,255,.16) }
      }
    </style></head><body>
      <button id="tl" class="corner">Top Left</button>
      <button id="tr" class="corner">Top Right</button>
      <main class="card">
        <h1>Pin Mode Edge Audit</h1>
        <p>Verify popovers, region boxes, redactions, and dock positioning across viewport edges.</p>
        <div id="secret-line" class="secret">sk_live_example_123456789</div>
      </main>
      <div id="wide-bar">Full-width status bar above the dock</div>
      <button id="bl" class="corner">Bottom Left</button>
      <button id="br" class="corner">Bottom Right</button>
    </body></html>`);

    const cdp = await context.newCDPSession(page);
    await serviceWorker.evaluate(() => chrome.action.openPopup());
    const popup = await inspectPopup(cdp, extensionId);
    await expect.poll(() => popup.evaluate('document.querySelector("#toggle-btn").disabled')).toBe(false);
    await popup.evaluate('document.querySelector("#toggle-btn").click()');
    await expect(page.locator('.fvo-dock')).toBeVisible();
    await expect(page.locator('.fvo-start-hint')).toBeVisible();
    await page.screenshot({ path: test.info().outputPath('pin-empty-light.png'), animations: 'disabled' });

    const assertPopoverOnScreen = async () => {
      const box = (await page.locator('.fvo-popover').boundingBox())!;
      expect(box).toBeTruthy();
      expect(box.x).toBeGreaterThanOrEqual(4);
      expect(box.y).toBeGreaterThanOrEqual(4);
      expect(box.x + box.width).toBeLessThanOrEqual(1276);
      expect(box.y + box.height).toBeLessThanOrEqual(816);
      return box;
    };

    const note = page.getByRole('textbox', { name: 'Pin note' });
    for (const id of ['#tl', '#tr', '#bl', '#br']) {
      await page.locator(id).click();
      await expect(note).toBeVisible();
      await assertPopoverOnScreen();
      await note.fill(`Check ${id} edge alignment`);
      await assertPopoverOnScreen();
      await note.press('Enter');
    }

    // Wide bar above the dock: popover must stay on-screen and not collide with the dock when room exists above
    await page.locator('#wide-bar').click();
    await expect(note).toBeVisible();
    const wideBox = await assertPopoverOnScreen();
    const dockBox = (await page.locator('.fvo-dock').boundingBox())!;
    expect(wideBox.y + wideBox.height).toBeLessThanOrEqual(dockBox.y);
    await note.press('Escape');

    // Region box + Redaction box
    // Dragging with the Pin tool marks a region.
    await page.mouse.move(340, 120);
    await page.mouse.down();
    await page.mouse.move(620, 190, { steps: 5 });
    await page.mouse.up();
    await expect(note).toBeVisible();
    await note.fill('Tighten card header spacing');
    await note.press('Enter');

    const secret = (await page.locator('#secret-line').boundingBox())!;
    await page.getByRole('button', { name: 'Redact', exact: true }).click();
    await page.mouse.move(secret.x - 4, secret.y - 4);
    await page.mouse.down();
    await page.mouse.move(secret.x + secret.width + 4, secret.y + secret.height + 4, { steps: 5 });
    await page.mouse.up();
    await page.keyboard.press('Escape');

    // Open a corner popover to photograph populated Light and Dark Pin Mode states
    await page.getByRole('button', { name: 'Edit pin 2' }).click();
    await assertPopoverOnScreen();
    await page.screenshot({ path: test.info().outputPath('pin-edges-light.png'), animations: 'disabled' });
    await page.emulateMedia({ colorScheme: 'dark' });
    await expect(page.locator('.fvo-popover')).toHaveCSS('background-color', 'rgb(21, 21, 24)');
    await page.screenshot({ path: test.info().outputPath('pin-edges-dark.png'), animations: 'disabled' });
  } finally {
    await browser.close();
    await app.close();
    removeDirSafe(temp);
  }
});
