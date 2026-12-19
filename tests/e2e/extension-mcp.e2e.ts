import { writeFileSync } from 'node:fs';
import { expect, test } from '@playwright/test';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import {
  getFreePort,
  launchChromiumWithExtension,
  makeTempDir,
  parsePngDimensions,
  removeDirSafe,
  runBuiltCli,
  startBuiltDaemon,
  startSampleAppServer,
  type DaemonHandle,
  type ExtensionBrowserHandle,
  type SampleAppHandle,
} from './helpers.js';

test.describe('Real Chromium + Unpacked MV3 Extension + Live MCP Daemon E2E', () => {
  let tempRoot: string;
  let daemon: DaemonHandle | null = null;
  let sampleApp: SampleAppHandle | null = null;
  let browser: ExtensionBrowserHandle | null = null;

  test.beforeEach(() => {
    tempRoot = makeTempDir('fvo-e2e-ext-');
  });

  test.afterEach(async () => {
    if (browser) {
      await browser.close().catch(() => {});
      browser = null;
    }
    if (daemon) {
      await daemon.stop().catch(() => {});
      daemon = null;
    }
    if (sampleApp) {
      await sampleApp.close().catch(() => {});
      sampleApp = null;
    }
    removeDirSafe(tempRoot);
  });

  async function pairedTallPage() {
    sampleApp = await startSampleAppServer();
    daemon = await startBuiltDaemon({ port: await getFreePort(), storeDir: tempRoot + '/store', homeDir: tempRoot });
    browser = await launchChromiumWithExtension(tempRoot + '/profile');
    const { context, extensionId } = browser;
    const popup = await context.newPage();
    await popup.goto(`chrome-extension://${extensionId}/popup.html`);
    await expect(popup.locator('#status-badge')).toHaveText('Not connected');
    const pair = await fetch(daemon.baseUrl + '/pair/create', {
      method: 'POST', headers: { 'X-Foveo-Token': daemon.token },
    });
    const pairing = await context.newPage();
    await pairing.goto((await pair.json()).pairUrl);
    await expect(pairing.locator('#fvo-pair-root')).toHaveAttribute('data-state', 'paired');
    await pairing.close();
    await popup.reload();
    await expect(popup.locator('#status-badge')).toHaveText('Hub ready');

    const page = await context.newPage();
    await page.setViewportSize({ width: 940, height: 370 });
    await page.goto(sampleApp.url);
    await page.addStyleTag({ content: `
      .shell { height: 2400px; grid-template-rows: auto 1fr auto; padding: 48px 28px }
      .dark-card { grid-row: 3 }
      .light-card { padding: 44px 32px }
      .cta-group { flex-direction: column; margin-top: 0 }
      #trigger-error-btn { display: none }
    ` });
    await popup.evaluate(() => chrome.runtime.sendMessage({ type: 'TOGGLE_ACTIVE_TAB' }));
    await expect(page.locator('.fvo-dock[data-bridge="connected"]')).toBeVisible();
    return { page, daemon, sampleApp };
  }

  test('Keep four views, reuse nearby pins and retain the fifth view as text', async () => {
    const { page, daemon } = await pairedTallPage();
    const note = page.getByRole('textbox', { name: 'Pin note' });
    for (const [index, y] of [0, 30, 430, 860, 1290, 1720].entries()) {
      await page.evaluate(y => window.scrollTo(0, y), y);
      await expect.poll(() => page.evaluate(() => window.scrollY)).toBe(y);
      if (index >= 2) await expect(page.locator('.fvo-pin')).toHaveCount(0);
      await page.mouse.click(index === 1 ? 300 : 180, 118);
      await note.fill(`Review section ${index + 1}`);
      await note.press('Enter');
      await expect(page.locator('.fvo-count')).toHaveText(index ? `${index + 1} pins` : '1 pin');
      await expect(page.locator('.fvo-count')).not.toHaveAttribute('aria-busy', 'true');
    }
    await expect(page.locator('.fvo-toast')).toContainText('notes only');
    await page.locator('.fvo-send-btn').click();
    await expect(page.locator('.fvo-toast')).toContainText('Sent #1');
    const client = new Client({ name: 'capture-limit', version: '1' });
    await client.connect(new StreamableHTTPClientTransport(new URL(daemon.baseUrl + '/mcp'), {
      requestInit: { headers: { Authorization: 'Bearer ' + daemon.token } },
    }));
    try {
      const result = await client.callTool({ name: 'get_pins', arguments: { batchId: '#1' } });
      const [report, ...images] = result.content as Array<{ text: string; type: string }>;
      expect(images.map(image => image.type)).toEqual(['image', 'image', 'image', 'image']);
      expect(report.text).toContain('Screenshot 1 (Batch #1): Pin #1, Pin #2');
      expect(report.text).toContain('Screenshot 4 (Batch #1): Pin #5');
      expect(report.text).toContain('Review section 6');
      expect(report.text).not.toContain('Failed network requests:');
    } finally {
      await client.close();
    }
  });

  test('Drag a region, scroll to the footer and send two redacted views with private request diagnostics', async () => {
    const { page, sampleApp, daemon } = await pairedTallPage();
    const results = await page.evaluate(async () => {
      for (let i = 0; i < 4; i++) await fetch('/api/old-' + i);
      const response = await fetch('/api/broken?token=super-secret-value#private-fragment', {
        headers: { 'X-Test': 'private-header' },
      });
      const xhr = new XMLHttpRequest();
      const status = await new Promise<number>(resolve => {
        xhr.open('POST', '/api/denied?key=private-query');
        xhr.onload = () => resolve(xhr.status);
        xhr.send('private-payload');
      });
      const rejection = await fetch('/api/disconnect?private-query').catch(error => error.name);
      return [response.status, await response.text(), status, rejection];
    });
    expect(results).toEqual([500, 'private-body', 403, 'TypeError']);

    const { mouse } = page;
    const note = page.getByRole('textbox', { name: 'Pin note' });
    await mouse.move(44, 75);
    await mouse.down();
    await mouse.move(470, 167, { steps: 6 });
    await expect(page.locator('.fvo-region')).toBeVisible();
    await page.keyboard.press('Escape');
    await mouse.up();
    await expect(note).toBeHidden();
    await mouse.move(470, 167);
    await mouse.down();
    await mouse.move(44, 75, { steps: 6 });
    await mouse.up();
    await note.fill('Give the heading and billing note more breathing room.');
    await expect(page.locator('.fvo-popover-tag')).toContainText('Region');
    await expect(page.locator('#foveo-root')).not.toHaveAttribute('data-capture', '');
    await page.screenshot({ path: test.info().outputPath('region.png'), animations: 'disabled',
      clip: { x: 8, y: 12, width: 920, height: 242 } });
    await note.press('Enter');
    await page.getByRole('button', { name: 'Edit pin 1' }).click();
    await expect(note).toHaveValue(/breathing room/);
    await note.press('Escape');
    await page.evaluate(() => window.scrollTo(0, document.body.scrollHeight));
    await expect(page.locator('.fvo-pin')).toHaveCount(0);
    await page.locator('#dark-webhook-btn').click();
    await note.fill('Increase contrast on this footer action.');
    await note.press('Enter');
    const secret = (await page.locator('#secret-api-key').boundingBox())!;
    await page.locator('.fvo-blur-btn').click();
    await mouse.move(secret.x - 4, secret.y - 4);
    await mouse.down();
    await mouse.move(secret.x + secret.width + 4, secret.y + secret.height + 4, { steps: 5 });
    await mouse.up();
    await page.keyboard.press('Escape');
    await expect(page.locator('.fvo-redact-box')).toHaveCount(1);
    await page.getByRole('button', { name: 'Send to agent' }).click();
    await expect(page.locator('.fvo-toast')).toContainText('Sent #1');

    const client = new Client({ name: 'region-journey', version: '1' });
    await client.connect(new StreamableHTTPClientTransport(new URL(daemon.baseUrl + '/mcp'), {
      requestInit: { headers: { Authorization: 'Bearer ' + daemon.token } },
    }));
    try {
      const result = await client.callTool({ name: 'get_pins', arguments: {} });
      const [report, ...images] = result.content as Array<{ text: string; type: string; mimeType: string; data: string }>;
      expect(report.text).toContain('**Region:** 426 × 92 px at viewport (44, 75), page (44, 75)');
      expect(report.text).toContain('Billing & Usage Overview');
      expect(report.text).toContain('#pricing-note');
      expect(report.text).toContain('Screenshot 1 (Batch #1): Pin #1');
      expect(report.text).toContain('Screenshot 2 (Batch #1): Pin #2');
      expect(report.text).toContain('Failed network requests:');
      const origin = new URL(sampleApp.url).origin;
      expect(report.text).toContain(`GET ${origin}/api/broken (500)`);
      expect(report.text).toContain(`POST ${origin}/api/denied (403)`);
      expect(report.text).toContain(`GET ${origin}/api/disconnect (network failure)`);
      expect(report.text).not.toContain('old-0');
      expect(report.text.match(/\/api\//g)).toHaveLength(5);
      expect(JSON.stringify(result)).not.toContain('super-secret-value');
      expect(JSON.stringify(result)).not.toContain('private-');
      expect(images).toHaveLength(2);
      expect(images[0].data !== images[1].data).toBe(true);
      for (const [index, image] of images.entries()) {
        expect(image.type).toBe('image');
        expect(image.mimeType).toBe('image/png');
        const png = Buffer.from(image.data, 'base64');
        expect(png.length).toBeGreaterThan(5000);
        writeFileSync(test.info().outputPath(index ? 'bottom.png' : 'top.png'), png);
        const pixels = await page.evaluate(async data => {
          const img = new Image();
          img.src = 'data:image/png;base64,' + data;
          await img.decode();
          const ctx = new OffscreenCanvas(img.width, img.height).getContext('2d')!;
          ctx.drawImage(img, 0, 0);
          // Coral pins and outlines, and the solid ink block a redaction becomes.
          const count = (x: number, y: number, w: number, h: number, color: 'coral' | 'ink') => {
            const rgba = ctx.getImageData(x, y, w, h).data;
            const [r, g, b] = color === 'coral' ? [224, 82, 60] : [20, 20, 22];
            let n = 0;
            for (let i = 0; i < rgba.length; i += 4) {
              if (rgba[i] === r && rgba[i+1] === g && rgba[i+2] === b) n++;
            }
            return n;
          };
          return {
            badge: count(31, 62, 26, 26, 'coral'),
            line: count(65, 74, 390, 2, 'coral'),
            footer: count(600, 0, 300, 240, 'coral'),
            redaction: count(0, 160, 500, 165, 'ink'),
          };
        }, image.data);
        if (!index) {
          expect(pixels.badge).toBeGreaterThan(250);
          // A solid 2px outline along the region's top edge, like the page shows.
          expect(pixels.line).toBeGreaterThan(700);
          expect(pixels.footer + pixels.redaction).toBe(0);
        } else {
          expect(pixels.badge + pixels.line).toBe(0);
          expect(pixels.footer).toBeGreaterThan(250);
          expect(pixels.redaction).toBeGreaterThan(100);
        }
      }
      const clear = await client.callTool({ name: 'clear_pins', arguments: { batchId: '#1' } });
      expect(JSON.stringify(clear)).toContain('2 screenshot captures');
    } finally {
      await client.close();
    }
  });

  test('1-click /pair#<nonce>, Pin Mode + Esc cancel + redaction + Send to agent -> Streamable HTTP MCP get_pins/resolve_pins/clear_pins + standalone Copy', async () => {
    const port = await getFreePort();
    const homeDir = `${tempRoot}/home`;
    const storeDir = `${tempRoot}/store`;
    const userDataDir = `${tempRoot}/chrome-profile`;

    sampleApp = await startSampleAppServer();
    daemon = await startBuiltDaemon({ port, storeDir, homeDir });
    browser = await launchChromiumWithExtension(userDataDir, 2);

    const { context, extensionId } = browser;
    await context.grantPermissions(['clipboard-read', 'clipboard-write'], {
      origin: new URL(sampleApp.url).origin,
    });

    // 1. Obtain a real single-use /pair#<nonce> link from the built CLI reusing our running daemon
    const pairCli = await runBuiltCli(['pair', '--no-open', '--port', String(port)], {
      HOME: homeDir,
      USERPROFILE: homeDir,
      FOVEO_DIR: storeDir,
    });
    expect(pairCli.code).toBe(0);
    expect(pairCli.stdout).toContain('Hub already running');
    const pairMatch = new RegExp(`(http://127\\.0\\.0\\.1:${port}/pair#([a-f0-9]{32}))`).exec(pairCli.stdout);
    expect(pairMatch).toBeTruthy();
    const pairUrl = pairMatch![1];

    // 2. Open /pair#<nonce> in Chromium -> extension auto-pairs in 1 click and strips nonce from URL hash
    const pairPage = await context.newPage();
    await pairPage.setViewportSize({ width: 720, height: 510 });
    await pairPage.goto(pairUrl, { waitUntil: 'domcontentloaded' });
    await expect(pairPage.locator('#fvo-pair-root')).toHaveAttribute('data-state', 'paired');
    await expect(pairPage.locator('#fvo-pair-title')).toHaveText('Paired.');
    await expect(pairPage.locator('#fvo-pair-message')).toContainText('Start Pin Mode');
    await pairPage.screenshot({ path: test.info().outputPath('paired.png') });
    const strippedHash = await pairPage.evaluate(() => window.location.hash);
    expect(strippedHash).toBe('');
    // The pair tab counts down and closes itself; nothing is left for the person to tidy.
    await expect(pairPage.locator('#fvo-pair-countdown')).toHaveText(/Closing tab in \ds…/);
    await pairPage.waitForEvent('close', { timeout: 8_000 });

    // 3. Reusing the exact same single-use nonce must be rejected cleanly
    const reusePage = await context.newPage();
    await reusePage.setViewportSize({ width: 720, height: 510 });
    await reusePage.goto(pairUrl, { waitUntil: 'domcontentloaded' });
    await expect(reusePage.locator('#fvo-pair-root')).toHaveAttribute('data-state', 'error');
    await expect(reusePage.locator('#fvo-pair-title')).toContainText('Pairing failed');
    await expect(reusePage.locator('.retry code')).toHaveText(`node packages/mcp/dist/cli.js pair --no-open --port ${port}`);
    await reusePage.screenshot({ path: test.info().outputPath('retry.png') });
    await reusePage.close();

    // 4. Open extension popup and confirm green "Connected" badge + configured Bridge URL
    const popupPage = await context.newPage();
    await popupPage.goto(`chrome-extension://${extensionId}/popup.html`, { waitUntil: 'domcontentloaded' });
    await expect(popupPage.locator('#status-badge')).toHaveText('Hub ready');
    await expect(popupPage.locator('#server-url')).toHaveValue(daemon.baseUrl);
    await expect(popupPage.locator('#inbox')).toBeHidden();

    await expect(popupPage.locator('#config')).toBeHidden();
    await popupPage.locator('#settings-btn').click();
    await expect(popupPage.locator('#current')).toBeVisible();
    await popupPage.locator('#connection summary').click();
    await expect(popupPage.locator('#code-input')).toBeEmpty();
    await popupPage.getByRole('button', { name: 'Use token instead' }).click();
    await popupPage.getByRole('button', { name: 'Show', exact: true }).click();
    // Assert a boolean so a regression cannot print a credential in the failure report.
    expect(await popupPage.locator('#token-input').evaluate((input: HTMLInputElement) => !input.value)).toBe(true);
    await expect(popupPage.locator('#status-badge')).toHaveText('Hub ready');
    await popupPage.locator('#back-btn').click();
    await expect(popupPage.locator('#config')).toBeHidden();

    // 5. Open the real sample app (light + dark sections + fake secret + console error)
    const appPage = await context.newPage();
    await appPage.setViewportSize({ width: 1100, height: 600 });
    const capture = (name: string) => appPage.screenshot({
      path: test.info().outputPath(name + '.png'), animations: 'disabled',
    });
    await appPage.goto(sampleApp.url, { waitUntil: 'load' });
    await appPage.bringToFront();

    // Activate Pin Mode through the extension's real TOGGLE_ACTIVE_TAB message flow
    const toggleRes = await popupPage.evaluate(async () => {
      return (await chrome.runtime.sendMessage({ type: 'TOGGLE_ACTIVE_TAB' })) as {
        ok?: boolean;
        active?: boolean;
      };
    });
    expect(toggleRes.ok).toBe(true);
    expect(toggleRes.active).toBe(true);

    // Wait for floating dock to mount and report green bridge connection
    const dock = appPage.locator('#foveo-root .fvo-dock');
    await expect(dock).toBeVisible();
    await expect(appPage.locator('#foveo-root .fvo-dock[data-bridge="connected"]')).toBeVisible();

    // Trigger a real console.error inside the live page so main-bridge.js captures it
    await appPage.evaluate(() => {
      (window as unknown as { __triggerSampleConsoleError: () => void }).__triggerSampleConsoleError();
    });

    // A site may target the extension host, even with important rules.
    await appPage.addStyleTag({ content: `
      #foveo-root { display: none !important; color: red !important; font-size: 80px !important }
      #billing-header { background: white }
      #api-settings-card { background: black }
    ` });
    for (const [section, selector] of [['light', '#upgrade-btn'], ['dark', '#dark-webhook-btn']]) {
      await appPage.locator(selector).hover();
      const pill = appPage.locator('.fvo-hover-pill');
      await expect(pill).toContainText(selector);
      await expect(pill).toHaveText(/\d+ × \d+/);
      await expect(pill).toBeInViewport({ ratio: 1 });
      await capture(section);
    }

    // Attach production and development React fiber shapes to the two live DOM targets.
    await appPage.evaluate(() => {
      Object.assign(document.querySelector('#upgrade-btn')!, {
        __reactFiber$test: { type: 'button', return: { type: function dd() {} } },
      });
      Object.assign(document.querySelector('#dark-webhook-btn')!, {
        __reactFiber$test: { type: 'button', return: { type: function CheckoutButton() {} } },
      });
    });

    // 6. Drop Pin #1 on the light section CTA button and save with Enter
    await appPage.locator('#upgrade-btn').click({ position: { x: 5, y: 5 } });
    const noteInput = appPage.locator('#foveo-root .fvo-note-input');
    await expect(noteInput).toBeVisible();
    await noteInput.fill('Align CTA button vertically with billing heading');
    await noteInput.press('Enter');
    await expect(appPage.locator('#foveo-root .fvo-count')).toHaveText('1 pin');

    // 7. Click an accidental element and cancel with Esc -> zero stray pin left behind
    await appPage.locator('#pricing-note').click();
    await expect(noteInput).toBeVisible();
    await noteInput.press('Escape');
    await expect(noteInput).toBeHidden();
    await expect(appPage.locator('#foveo-root .fvo-count')).toHaveText('1 pin');
    await expect(appPage.locator('#foveo-root .fvo-pin')).toHaveCount(1);

    // 8. Drop Pin #2 on the dark section button and click Save
    await appPage.locator('#dark-webhook-btn').click({ position: { x: 5, y: 5 } });
    await expect(noteInput).toBeVisible();
    await noteInput.fill('Increase text contrast on the dark webhook button');
    await appPage.locator('#foveo-root .fvo-save-btn').click();
    await expect(appPage.locator('#foveo-root .fvo-count')).toHaveText('2 pins');
    await expect(appPage.locator('#foveo-root .fvo-pin')).toHaveCount(2);

    // 9. Enable Blur mode and drag across the fake API key region to pixelate it
    const blurBtn = appPage.locator('#foveo-root .fvo-blur-btn');
    await blurBtn.click();
    await expect(blurBtn).toHaveClass(/is-active/);

    const secretBox = await appPage.locator('#secret-api-key').boundingBox();
    expect(secretBox).toBeTruthy();
    const dragStartX = secretBox!.x - 6;
    const dragStartY = secretBox!.y - 6;
    const dragEndX = secretBox!.x + secretBox!.width + 6;
    const dragEndY = secretBox!.y + secretBox!.height + 6;

    await appPage.mouse.move(dragStartX, dragStartY);
    await appPage.mouse.down();
    await appPage.mouse.move(dragEndX, dragEndY, { steps: 6 });
    await appPage.mouse.up();

    await expect(appPage.locator('#foveo-root .fvo-redact-box')).toHaveCount(1);
    // Exit blur mode -> stale blur instruction toast clears immediately
    await blurBtn.click();
    await expect(blurBtn).not.toHaveClass(/is-active/);
    await expect(appPage.locator('#foveo-root .fvo-toast')).toBeHidden();

    // Editing a marker never drops a second pin. Esc restores the saved note.
    await appPage.getByRole('button', { name: 'Edit pin 2' }).click();
    await expect(noteInput).toBeFocused();
    await expect(noteInput).toHaveValue('Increase text contrast on the dark webhook button');
    await capture('note');
    await noteInput.press('Shift+Enter');
    await noteInput.pressSequentially('Keep the same size.');
    await expect(noteInput).toHaveValue(/\nKeep the same size/);
    await noteInput.press('Escape');
    await expect(appPage.locator('.fvo-pin')).toHaveCount(2);
    await capture('dock');

    // 10. Click Send to agent (real captureVisibleTab + OffscreenCanvas compositing + POST /pins)
    await expect(appPage.locator('#foveo-root .fvo-target-picker')).toHaveCount(0);
    const sendBtn = appPage.locator('#foveo-root .fvo-send-btn');
    await expect(sendBtn).toBeEnabled();
    await sendBtn.click();
    await expect(sendBtn).toHaveAttribute('aria-label', 'Sent');
    await expect(sendBtn).toHaveText('Sent');
    await expect(appPage.locator('#foveo-root .fvo-toast')).toContainText('Sent #1 · Prompt copied');
    const autoCopiedPointer = await appPage.evaluate(() => navigator.clipboard.readText());
    expect(autoCopiedPointer).toBe('Check Foveo batch #1 (get_pins).');

    await capture('sent');
    await appPage.locator('.fvo-toast').screenshot({ path: test.info().outputPath('toast.png'), animations: 'disabled' });
    await expect(dock).toBeHidden();
    await expect(appPage.locator('#foveo-root .fvo-pin')).toHaveCount(0);
    // 11. Verify /mcp enforces auth (401 without valid auth) and rejects evil cross-origin (403)
    const unauthMcp = await fetch(`${daemon.baseUrl}/mcp`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Accept: 'application/json, text/event-stream' },
      body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'tools/list', params: {} }),
    });
    expect(unauthMcp.status).toBe(401);

    const badTokenMcp = await fetch(`${daemon.baseUrl}/mcp`, {
      method: 'POST',
      headers: {
        Authorization: 'Bearer invalid-token',
        'Content-Type': 'application/json',
        Accept: 'application/json, text/event-stream',
      },
      body: JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'tools/list', params: {} }),
    });
    expect(badTokenMcp.status).toBe(401);

    const evilOriginMcp = await fetch(`${daemon.baseUrl}/mcp`, {
      method: 'POST',
      headers: {
        Origin: 'https://evil.example',
        Authorization: `Bearer ${daemon.token}`,
        'Content-Type': 'application/json',
        Accept: 'application/json, text/event-stream',
      },
      body: JSON.stringify({ jsonrpc: '2.0', id: 3, method: 'tools/list', params: {} }),
    });
    expect(evilOriginMcp.status).toBe(403);

    // 12. Connect real Streamable HTTP MCP client and verify get_pins output + annotated PNG
    const client = new Client({ name: 'e2e-streamable-client', version: '1.0.0' });
    const transport = new StreamableHTTPClientTransport(new URL(`${daemon.baseUrl}/mcp`), {
      requestInit: {
        headers: { Authorization: `Bearer ${daemon.token}` },
      },
    });
    await client.connect(transport);

    try {
      const listed = await client.listTools();
      expect(listed.tools.map((t) => t.name).sort()).toEqual(['clear_pins', 'get_pins', 'pair_device', 'resolve_pins']);

      const getRes = await client.callTool({
        name: 'get_pins',
        arguments: { status: 'open', includeScreenshot: true },
      });

      const content = getRes.content as Array<{ type: string; text?: string; data?: string; mimeType?: string }>;
      expect(content).toHaveLength(2);
      expect(content[0].type).toBe('text');

      const reportText = content[0].text || '';
      expect(reportText).toContain('Align CTA button vertically with billing heading');
      expect(reportText).toContain('Increase text contrast on the dark webhook button');
      expect(reportText.match(/\*\*Component:\*\* .+/g)).toEqual(['**Component:** `CheckoutButton`']);
      expect(reportText).toContain('#upgrade-btn');
      expect(reportText).toContain('#dark-webhook-btn');
      expect(reportText).toContain('Upgrade to Pro');
      expect(reportText).toContain('Configure Webhooks');
      expect(reportText).toContain('rgb(37, 99, 235)');
      expect(reportText).toContain('BillingAPIError: Failed to load invoice summary (HTTP 503)');

      expect(content[1].type).toBe('image');
      expect(content[1].mimeType).toBe('image/png');
      expect(content[1].data).toBeTruthy();

      const pngBytes = Buffer.from(content[1].data!, 'base64');
      writeFileSync(test.info().outputPath('annotated.png'), pngBytes);
      expect(pngBytes.length).toBeGreaterThan(5_000);
      const dims = parsePngDimensions(pngBytes);
      expect(dims.width).toBeGreaterThanOrEqual(800);
      expect(dims.height).toBeGreaterThanOrEqual(500);

      // Verify the redacted secret became one solid ink block in the composited screenshot
      const redaction = await appPage.evaluate(
        async ({ dataUrl, box }) => {
          const img = new Image();
          img.src = dataUrl;
          await img.decode();
          const canvas = document.createElement('canvas');
          canvas.width = img.width;
          canvas.height = img.height;
          const ctx = canvas.getContext('2d')!;
          ctx.drawImage(img, 0, 0);
          const scaleX = img.width / window.innerWidth;
          const scaleY = img.height / window.innerHeight;
          const rx = Math.max(0, Math.round((box.x - 10) * scaleX));
          const ry = Math.max(0, Math.round((box.y - 10) * scaleY));
          const rw = Math.min(img.width - rx, Math.round((box.width + 20) * scaleX));
          const rh = Math.min(img.height - ry, Math.round((box.height + 20) * scaleY));
          const pixels = ctx.getImageData(rx, ry, rw, rh).data;
          let inkPixels = 0;
          for (let i = 0; i < pixels.length; i += 4) {
            if (pixels[i] === 20 && pixels[i + 1] === 20 && pixels[i + 2] === 22) inkPixels += 1;
          }
          const center = ctx.getImageData(Math.ceil(box.x * scaleX), Math.ceil(box.y * scaleY),
            Math.floor(box.width * scaleX), Math.floor(box.height * scaleY)).data;
          const solid = center.every((value, i) => value === [20, 20, 22, 255][i % 4]);
          return { inkPixels, solid };
        },
        { dataUrl: `data:image/png;base64,${content[1].data!}`, box: secretBox! },
      );
      expect(redaction.inkPixels).toBeGreaterThan(50);
      expect(redaction.solid).toBe(true);

      // 13. Call resolve_pins via MCP and verify popup reflects resolved state while page stays clean out of Pin Mode
      const resolveRes = await client.callTool({
        name: 'resolve_pins',
        arguments: { all: true, resolution: 'Centered CTA and bumped dark webhook button contrast' },
      });
      const resolveText = (resolveRes.content as Array<{ text?: string }>)[0]?.text || '';
      expect(resolveText).toContain('Resolved 2 pins');

      await expect(dock).toBeHidden();
      // Confirm popup reflects the resolved batch in Recent AI Inbox
      await popupPage.reload({ waitUntil: 'domcontentloaded' });
      await expect(popupPage.locator('#inbox')).toBeVisible();
      // Rows read as the page and its pins, never a raw batch id.
      await expect(popupPage.locator('#receipts .receipt-title').first()).toContainText('Acme Billing Workspace · 2 pins');
      await expect(popupPage.locator('#receipts .receipt-title').first()).not.toContainText('#1');
      await expect(popupPage.locator('#receipts .receipt-status').first()).toHaveText(/^Resolved/);

      // 14. Call clear_pins via MCP and confirm daemon store is empty
      const clearRes = await client.callTool({ name: 'clear_pins', arguments: {} });
      const clearText = (clearRes.content as Array<{ text?: string }>)[0]?.text || '';
      expect(clearText).toContain('Cleared 2 pins');

      const healthAfterClear = await fetch(`${daemon.baseUrl}/health`, {
        headers: { 'X-Foveo-Token': daemon.token },
      });
      const healthJson = (await healthAfterClear.json()) as { openCount: number; resolvedCount: number };
      expect(healthJson.openCount).toBe(0);
      expect(healthJson.resolvedCount).toBe(0);
    } finally {
      await client.close();
    }

    // 15. Re-open Pin Mode cleanly without stale sent pins and exercise standalone 1-click Copy fallback without MCP
    await appPage.bringToFront();
    const reopenRes = await popupPage.evaluate(async () => {
      return (await chrome.runtime.sendMessage({ type: 'TOGGLE_ACTIVE_TAB' })) as {
        ok?: boolean;
        active?: boolean;
        pinCount?: number;
      };
    });
    expect(reopenRes).toMatchObject({ ok: true, active: true, pinCount: 0 });
    await expect(dock).toBeVisible();
    await expect(appPage.locator('#foveo-root .fvo-count')).toHaveText('No pins');
    await expect(appPage.locator('#foveo-root .fvo-pin')).toHaveCount(0);
    await expect(appPage.locator('#foveo-root .fvo-redact-box')).toHaveCount(0);

    await appPage.locator('#upgrade-btn').click({ position: { x: 5, y: 5 } });
    await expect(noteInput).toBeVisible();
    await noteInput.fill('What does this button say?');
    await noteInput.press('Enter');

    const copyBtn = appPage.locator('#foveo-root .fvo-copy-btn');
    await daemon.stop();
    await expect(sendBtn).toBeEnabled();
    await sendBtn.click();
    const recovery = appPage.locator('.fvo-toast');
    await expect(recovery).toHaveText('Hub offline · Copy still works');
    await expect(sendBtn).toHaveText('Connect agent');
    await expect(copyBtn).toHaveText('Copy');
    await expect(appPage.locator('.fvo-count')).toHaveText('1 pin');
    const rect = (await recovery.boundingBox())!;
    await appPage.screenshot({
      path: test.info().outputPath('offline.png'), animations: 'disabled',
      clip: { x: 220, y: rect.y - 20, width: 660, height: 620 - rect.y },
    });
    await expect(copyBtn).toBeEnabled();
    await appPage.bringToFront();
    await copyBtn.click();
    await expect(appPage.locator('.fvo-toast')).toHaveText('Copied prompt + screenshot');

    const copiedPrompt = await appPage.evaluate(() => navigator.clipboard.readText());
    expect(copiedPrompt).toContain('# Foveo Pins');
    expect(copiedPrompt).toContain('## Pin Notes');
    expect(copiedPrompt).toContain('What does this button say?');
    expect(copiedPrompt).toContain('#upgrade-btn');
    expect(copiedPrompt).toContain('Upgrade to Pro');
    expect(copiedPrompt).toContain(sampleApp.url);

    // Resize around a long note, then drop and cancel pins at all four edges.
    // Clear all lives in the pins menu and needs a second, red confirm.
    await appPage.locator('.fvo-pins-btn').click();
    await appPage.locator('.fvo-clear-btn').click();
    await expect(appPage.locator('.fvo-clear-btn')).toHaveText('Clear 1 mark');
    await expect(appPage.locator('.fvo-clear-btn')).toHaveCSS('background-color', 'rgb(220, 38, 38)');
    await expect(appPage.locator('.fvo-pin')).toHaveCount(1);
    await appPage.locator('.fvo-clear-btn').click();
    await expect(appPage.locator('.fvo-pin')).toHaveCount(0);
    await expect(appPage.locator('.fvo-toast')).toHaveText('Cleared 1 mark');
    await appPage.setViewportSize({ width: 375, height: 420 });
    await appPage.addStyleTag({ content: '.shell { position:fixed; inset:0; background:white }' });
    const editor = appPage.locator('.fvo-popover');
    for (const [x, y] of [[4, 4], [370, 4], [370, 415], [4, 415]]) {
      await appPage.mouse.click(x, y);
      await expect(noteInput).toBeFocused();
      const before = await noteInput.evaluate(el => el.clientHeight);
      await noteInput.fill('A longer note that wraps to another line. '.repeat(16));
      await expect.poll(() => noteInput.evaluate(el => el.clientHeight)).toBeGreaterThan(before);
      await expect(editor).toBeInViewport({ ratio: 1 });
      await noteInput.press('Escape');
      await expect(appPage.locator('.fvo-pin')).toHaveCount(0);
    }

    daemon = await startBuiltDaemon({ port, storeDir, homeDir });
    // 16. Verify manual Bridge URL + Save & Test in popup rejects wrong token and reconnects with valid token
    await popupPage.bringToFront();
    await popupPage.reload({ waitUntil: 'domcontentloaded' });
    await expect(popupPage.locator('#status-badge')).toHaveText('Hub ready');
    await popupPage.locator('#settings-btn').click();
    await popupPage.locator('#connection summary').click();
    await popupPage.getByRole('button', { name: 'Use token instead' }).click();
    await popupPage.locator('#token-input').fill('wrong-token-value');
    await popupPage.locator('#save-btn').click();
    await expect(popupPage.locator('#status-badge')).toHaveText('Pair again');

    await popupPage.locator('#server-url').fill(daemon.baseUrl);
    await popupPage.locator('#token-input').fill(daemon.token);
    await popupPage.locator('#save-btn').click();
    await expect(popupPage.locator('#status-badge')).toHaveText('Hub ready');
  });

  test('auto-exits Pin Mode after Send, starts clean on re-entry, and cancels auto-exit when adding a pin during the confirmation delay', async () => {
    const port = await getFreePort();
    const homeDir = `${tempRoot}/home`;
    const storeDir = `${tempRoot}/store`;
    const userDataDir = `${tempRoot}/chrome-profile`;

    sampleApp = await startSampleAppServer();
    daemon = await startBuiltDaemon({ port, storeDir, homeDir });
    browser = await launchChromiumWithExtension(userDataDir, 2);

    const { context, extensionId } = browser;
    await context.grantPermissions(['clipboard-read', 'clipboard-write'], {
      origin: new URL(sampleApp.url).origin,
    });

    const pairRes = await fetch(`${daemon.baseUrl}/pair/create`, {
      method: 'POST',
      headers: { 'X-Foveo-Token': daemon.token },
    });
    const { pairUrl } = (await pairRes.json()) as { pairUrl: string };
    const pairPage = await context.newPage();
    await pairPage.goto(pairUrl, { waitUntil: 'domcontentloaded' });
    await expect(pairPage.locator('#fvo-pair-root')).toHaveAttribute('data-state', 'paired');
    await pairPage.close();

    const popupPage = await context.newPage();
    await popupPage.goto(`chrome-extension://${extensionId}/popup.html`, { waitUntil: 'domcontentloaded' });
    await expect(popupPage.locator('#status-badge')).toHaveText('Hub ready');

    const appPage = await context.newPage();
    await appPage.setViewportSize({ width: 1100, height: 620 });
    await appPage.goto(sampleApp.url, { waitUntil: 'load' });

    const togglePinMode = async () => {
      await appPage.bringToFront();
      return (await popupPage.evaluate(async () => {
        return await chrome.runtime.sendMessage({ type: 'TOGGLE_ACTIVE_TAB' });
      })) as { ok?: boolean; active?: boolean; pinCount?: number };
    };
    const getTabState = async () => {
      await appPage.bringToFront();
      return (await popupPage.evaluate(async () => {
        return await chrome.runtime.sendMessage({ type: 'GET_ACTIVE_TAB_STATE' });
      })) as { active: boolean; pinCount: number; supported: boolean };
    };

    // 1. Drop a pin + redaction and click Send -> shows Sent confirmation, then automatically exits Pin Mode
    expect(await togglePinMode()).toMatchObject({ ok: true, active: true, pinCount: 0 });
    const dock = appPage.locator('#foveo-root .fvo-dock');
    const sendBtn = appPage.locator('#foveo-root .fvo-send-btn');
    const noteInput = appPage.locator('#foveo-root .fvo-note-input');
    const toast = appPage.locator('#foveo-root .fvo-toast');

    await expect(dock).toBeVisible();
    await expect(appPage.locator('#foveo-root .fvo-dock[data-bridge="connected"]')).toBeVisible();

    await appPage.locator('#upgrade-btn').click({ position: { x: 5, y: 5 } });
    await expect(noteInput).toBeVisible();
    await noteInput.fill('Tighten primary button padding');
    await noteInput.press('Enter');
    await expect(appPage.locator('#foveo-root .fvo-count')).toHaveText('1 pin');

    const secretBox = (await appPage.locator('#secret-api-key').boundingBox())!;
    await appPage.locator('#foveo-root .fvo-blur-btn').click();
    await appPage.mouse.move(secretBox.x - 4, secretBox.y - 4);
    await appPage.mouse.down();
    await appPage.mouse.move(secretBox.x + secretBox.width + 4, secretBox.y + secretBox.height + 4, { steps: 4 });
    await appPage.mouse.up();
    await appPage.locator('#foveo-root .fvo-blur-btn').click();
    await expect(appPage.locator('#foveo-root .fvo-redact-box')).toHaveCount(1);

    await sendBtn.click();
    await expect(sendBtn).toHaveAttribute('aria-label', 'Sent');
    await expect(sendBtn).toHaveText('Sent');
    await expect(toast).toContainText('Sent #1 · Prompt copied');
    await appPage.screenshot({ path: test.info().outputPath('auto-exit-confirm.png'), animations: 'disabled' });

    await expect(dock).toBeHidden({ timeout: 4_000 });
    await expect(appPage.locator('#foveo-root .fvo-pin')).toHaveCount(0);
    await expect(appPage.locator('#foveo-root .fvo-redact-box')).toHaveCount(0);
    expect(await getTabState()).toEqual({ active: false, pinCount: 0, supported: true });
    // Only a small receipt stays, following the batch until the agent resolves it.
    const receipt = appPage.locator('#foveo-root .fvo-receipt');
    await expect(receipt).toBeVisible();
    await expect(receipt).toContainText('#1 sent · Waiting for agent');
    await appPage.screenshot({ path: test.info().outputPath('auto-exit-clean.png'), animations: 'disabled' });
    await fetch(`${daemon!.baseUrl}/batches/resolve`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-Foveo-Token': daemon!.token },
      body: JSON.stringify({ batchId: '#1' }),
    });
    await expect(receipt).toContainText('#1 resolved', { timeout: 10_000 });
    await expect(receipt.locator('.fvo-dot')).toHaveClass(/is-done/);
    // View reopens Pin Mode on the sent pins so the resolved check can be reviewed in place.
    await receipt.getByRole('button', { name: 'View' }).click();
    await expect(dock).toBeVisible();
    await expect(receipt).toBeHidden();
    await expect(appPage.locator('#foveo-root .fvo-pin.is-resolved')).toHaveCount(1);
    await expect(appPage.locator('#foveo-root .fvo-count')).toHaveText('1 resolved');
    await appPage.screenshot({ path: test.info().outputPath('receipt-review.png'), animations: 'disabled' });
    await appPage.locator('#foveo-root .fvo-pins-btn').click();
    await appPage.locator('#foveo-root .fvo-clear-btn').click();
    await appPage.locator('#foveo-root .fvo-clear-btn').click();
    await appPage.getByRole('button', { name: 'Exit Pin Mode' }).click();
    await receipt.getByRole('button', { name: 'Dismiss' }).click();
    await expect(appPage.locator('#foveo-root')).toHaveAttribute('hidden', '');

    // 2. Re-opening Pin Mode starts fresh without stale sent pins or redactions
    expect(await togglePinMode()).toMatchObject({ ok: true, active: true, pinCount: 0 });
    await expect(dock).toBeVisible();
    await expect(appPage.locator('#foveo-root .fvo-count')).toHaveText('No pins');
    await expect(appPage.locator('#foveo-root .fvo-start-hint')).toBeVisible();
    await expect(appPage.locator('#foveo-root .fvo-pin')).toHaveCount(0);
    await expect(appPage.locator('#foveo-root .fvo-redact-box')).toHaveCount(0);
    await expect(sendBtn).toBeDisabled();

    // 3. Adding a pin during the brief confirmation delay cancels auto-exit so pins are never lost
    await appPage.locator('#upgrade-btn').click({ position: { x: 5, y: 5 } });
    await expect(noteInput).toBeVisible();
    await noteInput.fill('First batch note');
    await noteInput.press('Enter');

    await sendBtn.click();
    await expect(sendBtn).toHaveText('Sent');
    await expect(toast).toContainText('Sent #2');

    // Start placing a second pin while the confirmation window is still active
    await appPage.locator('#dark-webhook-btn').click({ position: { x: 5, y: 5 } });
    await expect(noteInput).toBeVisible();
    await noteInput.fill('Added during confirmation delay');
    await noteInput.press('Enter');

    // Wait past the 2.6s auto-exit delay: Pin Mode must stay open with both pins intact
    await appPage.waitForTimeout(3_000);
    await expect(dock).toBeVisible();
    await expect(appPage.locator('#foveo-root .fvo-pin')).toHaveCount(2);
    await expect(appPage.locator('#foveo-root .fvo-count')).toHaveText('2 pins');
    await expect(sendBtn).toBeEnabled();
    await expect(sendBtn).toHaveText('Send to agent');

    // Sending again dispatches Batch #3, keeps confirmation readable past 1.5s, then auto-exits cleanly
    await sendBtn.click();
    await expect(toast).toContainText('Sent #3');
    await appPage.waitForTimeout(1_400);
    await expect(dock).toBeVisible();
    await expect(dock).toBeHidden({ timeout: 5_000 });
    expect(await getTabState()).toEqual({ active: false, pinCount: 0, supported: true });

    // 4. Manual Esc exit during the confirmation window also clears sent pins for next entry
    expect(await togglePinMode()).toMatchObject({ ok: true, active: true, pinCount: 0 });
    await expect(appPage.locator('#foveo-root .fvo-count')).toHaveText('No pins');
    await appPage.locator('#upgrade-btn').click({ position: { x: 5, y: 5 } });
    await noteInput.fill('Manual fast exit after send');
    await noteInput.press('Enter');
    await sendBtn.click();
    await expect(toast).toContainText('Sent #4');
    await appPage.keyboard.press('Escape');
    await expect(dock).toBeHidden();

    expect(await togglePinMode()).toMatchObject({ ok: true, active: true, pinCount: 0 });
    await expect(appPage.locator('#foveo-root .fvo-count')).toHaveText('No pins');
    await expect(appPage.locator('#foveo-root .fvo-pin')).toHaveCount(0);
  });
});
