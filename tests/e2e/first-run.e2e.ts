import { execFileSync, spawn } from 'node:child_process';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { once } from 'node:events';
import { join } from 'node:path';
import { chromium, expect, test, type Page } from '@playwright/test';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import { preview } from 'vite';
import { MCP_CLI_PATH, getFreePort, makeTempDir, removeDirSafe, runBuiltCli, startBuiltDaemon } from './helpers.js';

test('try the built site, install its ZIP after init and retry the same pairing link', async () => {
  const temp = makeTempDir('fvo-visitor-');
  const server = await preview({ root: 'apps/web', preview: { host: '127.0.0.1', port: await getFreePort(), strictPort: true } });
  const url = server.resolvedUrls!.local[0];
  const port = await getFreePort();
  const storeDir = join(temp, 'store');
  const env = {
    HOME: temp, USERPROFILE: temp, APPDATA: temp, XDG_CONFIG_HOME: temp,
    FOVEO_DIR: storeDir, FOVEO_PORT: String(port),
  };
  let daemon: Awaited<ReturnType<typeof startBuiltDaemon>> | undefined;
  let init: ReturnType<typeof spawn> | undefined;
  const context = await chromium.launchPersistentContext(join(temp, 'profile'), {
    headless: false, viewport: { width: 1440, height: 900 },
    ignoreDefaultArgs: ['--disable-extensions'], args: ['--enable-unsafe-extension-debugging'],
  });
  try {
    await context.grantPermissions(['clipboard-write', 'clipboard-read'], { origin: url });
    const page = await context.newPage();
    const errors: string[] = [];
    page.on('pageerror', err => errors.push(err.message));
    page.on('console', msg => { if (msg.type() === 'error') errors.push(msg.text()); });
    await page.goto(url);
    page.setDefaultTimeout(7500);
    await tryDemo(page);
    const download = page.waitForEvent('download');
    await page.getByRole('link', { name: 'Get the Chrome extension' }).click();
    const zip = join(temp, 'download.zip');
    await (await download).saveAs(zip);
    const unpacked = join(temp, 'unpacked');
    if (process.platform === 'win32') {
      // Use Windows' built-in BSD tar so extraction doesn't depend on the runner's PowerShell modules.
      mkdirSync(unpacked);
      execFileSync(join(process.env.SystemRoot!, 'System32', 'tar.exe'), ['-xf', zip, '-C', unpacked]);
    } else {
      execFileSync('unzip', ['-q', zip, '-d', unpacked]);
    }
    const manifest = JSON.parse(readFileSync(join(unpacked, 'manifest.json'), 'utf8'));
    expect(manifest.name).toBe('Foveo');
    expect(errors).toEqual([]);

    init = spawn(process.execPath, [MCP_CLI_PATH, 'init', '--no-open', '--only', 'cursor', '--local'], {
      env: { ...process.env, ...env },
    });
    const exited = once(init, 'exit');
    let output = '';
    init.stdout!.on('data', chunk => { output += chunk; });
    const link = () => output.match(/http:\/\/127\.0\.0\.1:\d+\/pair#[a-f0-9]{32}/)?.[0];
    await expect.poll(() => Boolean(link())).toBe(true);
    const pair = await context.newPage();
    await pair.setViewportSize({ width: 510, height: 560 });
    await pair.goto(link()!);
    await expect(pair.getByText('Extension not detected yet')).toBeVisible({ timeout: 3500 });
    await pair.screenshot({ path: test.info().outputPath('missing.png') });
    const cdp = await context.browser()!.newBrowserCDPSession();
    const { id } = await cdp.send('Extensions.loadUnpacked', { path: unpacked });
    await pair.getByRole('button', { name: 'Retry pairing' }).click();
    await expect(pair.getByText('Extension paired')).toBeVisible();
    expect(await pair.evaluate(() => !location.hash)).toBe(true);
    await pair.close();
    expect((await exited)[0]).toBe(0);
    expect(output.includes('open or reload Cursor')).toBe(true);
    expect(output.includes(process.platform === 'darwin' ? 'Option+Shift+P' : 'Alt+Shift+P')).toBe(true);

    // Pin the very same button through the downloaded extension. Check the
    // example against a real MCP response, including the annotated image.
    const popup = await context.newPage();
    await popup.goto('chrome-extension://' + id + '/popup.html');
    await page.bringToFront();
    await page.setViewportSize({ width: 1200, height: 900 });
    await page.evaluate(() => window.scrollTo(0, 0));
    await popup.evaluate(() => chrome.runtime.sendMessage({ type: 'TOGGLE_ACTIVE_TAB' }));
    const fallback = page.getByRole('button', { name: 'Copy instead' });
    await expect(fallback).toBeVisible();
    const handle = page.locator('.fvo-drag-handle');
    await handle.hover();
    await page.mouse.down();
    await page.mouse.move(20, 20, { steps: 6 });
    await page.mouse.up();
    await page.locator('#checkout').click({ position: { x: 54, y: 8 } });
    const input = page.getByRole('textbox', { name: 'Pin note' });
    await input.fill('Make the full Checkout label visible.');
    await input.press('Enter');
    await page.locator('.fvo-send-btn').click();
    await expect(page.locator('.fvo-toast')).toContainText('Open or reload');
    await fallback.click();
    await expect.poll(() => page.evaluate(() => navigator.clipboard.readText())).toContain('#checkout');
    daemon = await startBuiltDaemon({ homeDir: temp, port, storeDir });
    await expect(page.locator('.fvo-dot.is-connected')).toBeVisible();
    // Send while the copied confirmation is visible. It must not appear in the PNG.
    await page.getByRole('button', { name: 'Copy', exact: true }).click();
    await expect(page.locator('.fvo-toast')).toBeVisible();
    const toast = (await page.locator('.fvo-toast').boundingBox())!;
    await page.locator('.fvo-send-btn').click();
    await expect(page.locator('.fvo-toast')).toContainText('Check Foveo batch #1 (get_pins) and fix the items.');
    const status = await runBuiltCli(['status'], env);
    expect(status.stdout).toContain('Open batches: 1');
    const client = new Client({ name: 'first-run', version: '1' });
    await client.connect(new StreamableHTTPClientTransport(new URL(daemon.baseUrl + '/mcp'), {
      requestInit: { headers: { Authorization: 'Bearer ' + daemon.token } },
    }));
    try {
      const result = await client.callTool({ name: 'get_pins', arguments: { batchId: '#1', includeScreenshot: true } });
      const [report, image] = result.content as [{ text: string }, { mimeType: string; data: string }];
      expect(report.text).toContain('#checkout');
      expect(report.text).toContain('CheckoutButton');
      expect(report.text).toContain('Make the full Checkout label visible.');
      expect(image.mimeType).toBe('image/png');
      const toastColor = await page.locator('.fvo-toast').evaluate(el => getComputedStyle(el).backgroundColor);
      const covered = await page.evaluate(async ({ data, toast, toastColor }) => {
        const png = new Image();
        png.src = 'data:image/png;base64,' + data;
        await png.decode();
        const canvas = new OffscreenCanvas(png.width, png.height).getContext('2d')!;
        canvas.drawImage(png, 0, 0);
        const { data: pixels } = canvas.getImageData(toast.x, toast.y, toast.width, toast.height);
        const [r, g, b] = toastColor.match(/\d+/g)!.map(Number);
        let matches = 0;
        for (let i = 0; i < pixels.length; i += 4) {
          if (pixels[i] === r && pixels[i + 1] === g && pixels[i + 2] === b) matches++;
        }
        return matches > pixels.length / 8;
      }, { data: image.data, toast, toastColor });
      expect(covered).toBe(false);
      writeFileSync(test.info().outputPath('checkout.png'), Buffer.from(image.data, 'base64'));
      writeFileSync(test.info().outputPath('report.txt'), report.text);

      // Send another frame from a desktop client to this same live inbox.
      const desktop = await fetch(daemon.baseUrl + '/captures', {
        method: 'POST', headers: { 'X-Foveo-Token': daemon.token, 'Content-Type': 'application/json' },
        body: JSON.stringify({
          source: 'desktop', appName: 'Preview', batchNote: 'Compare the artwork',
          captures: [{ screenshotDataUrl: (await page.screenshot()).toString('base64') }],
        }),
      });
      expect(await desktop.json()).toMatchObject({ batchId: '#2', count: 0 });
      const directory = await client.callTool({ name: 'get_pins', arguments: {} });
      expect(directory.content).toHaveLength(1);
      expect(JSON.stringify(directory.content)).toContain('desktop://Preview');
      await client.callTool({ name: 'resolve_pins', arguments: { batchId: '#2' } });
      const remaining = await client.callTool({ name: 'get_pins', arguments: {} });
      expect(remaining.structuredContent).toMatchObject({ batches: [{ id: '#1', source: 'browser' }] });
      expect((remaining.content as { data?: string }[])[1].data === image.data).toBe(true);
    } finally {
      await client.close();
    }
    await daemon.stop();
    const offline = await runBuiltCli(['status'], env);
    expect(offline.stdout).toContain('Bridge: not running');
    expect(offline.stdout).toContain('Pairing token initialized: yes');
    expect(offline.stdout).toContain('Configured agents: Cursor');
    expect(offline.stdout).toContain('Open batches: 1');
  } finally {
    await context.close();
    if (init?.exitCode === null) init.kill('SIGTERM');
    await daemon?.stop();
    server.httpServer.close();
    removeDirSafe(temp);
  }
});

async function tryDemo(page: Page) {
  await expect(page.getByRole('heading', { level: 1 })).toContainText('Show exactly');
  await page.evaluate(async () => { await document.fonts.ready; });
  const demo = page.getByRole('region', { name: 'Interactive demo' });
  const checkout = demo.locator('#checkout');
  const price = demo.locator('#price');
  const badge = demo.locator('#edition');
  const note = demo.getByRole('textbox', { name: 'Pin note' });
  const reset = demo.getByRole('button', { name: 'Reset' });
  const redact = demo.getByRole('button', { name: 'Redact' });
  const send = demo.getByRole('button', { name: 'Send to Agent' });
  const clipped = () => checkout.evaluate(el => el.scrollWidth > el.clientWidth);
  const overlap = () => badge.evaluate(el =>
    el.getBoundingClientRect().bottom > document.querySelector('.info strong')!.getBoundingClientRect().top);
  const fits = async () => {
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
    expect(await demo.locator('button:visible, input:visible, .pin, .pill, pre:visible').evaluateAll(elements =>
      elements.every(el => {
        const box = el.getBoundingClientRect();
        return box.width > 0 && box.left >= 0 && box.right <= innerWidth;
      }))).toBe(true);
  };
  const screenshot = async (name: string) => {
    await page.mouse.move(0, 0);
    await page.screenshot({ path: test.info().outputPath(name + '.png'), animations: 'disabled', fullPage: true });
  };
  const prompt = 'Check Foveo batch #1 (get_pins) and fix the items.';
  await fits();
  await screenshot('landing');
  expect(await clipped()).toBe(true);
  expect(await overlap()).toBe(true);
  await expect(send).toBeDisabled();
  await checkout.hover();
  await expect(demo.locator('.pill')).toHaveText(/<CheckoutButton \/> \d+ × \d+/);
  await checkout.click();
  await expect(demo.locator('.cue')).toBeHidden();
  await note.press('Escape');
  await expect(demo.locator('.pin')).toHaveCount(0);
  await price.hover();
  await expect(demo.locator('.pill')).toContainText('<Price />');
  await price.click();
  await note.fill('Darken this price.');
  await note.press('Enter');
  await checkout.click();
  await note.press('Enter');
  await expect(demo.locator('.price .pin')).toHaveText('1');
  await expect(demo.locator('.checkout .pin')).toHaveText('2');
  await redact.click();
  await expect(demo.getByRole('img', { name: 'Redacted' })).toBeVisible();
  await expect(demo).not.toContainText('SAMPLE ONLY');
  await badge.click();
  await expect(note).toBeFocused();
  await fits();
  await screenshot('editing');
  await demo.getByRole('button', { name: 'Save pin' }).click();
  await expect(demo.locator('.edition .pin')).toHaveText('3');
  await send.click();
  await expect(demo.getByText(prompt)).toBeVisible();
  await expect.poll(() => page.evaluate(() => navigator.clipboard.readText())).toBe(prompt);
  await demo.getByText('MCP payload').click();
  const payload = demo.locator('pre');
  await expect(payload).toBeVisible();
  expect(JSON.parse((await payload.textContent())!)).toMatchObject({
    redacted: true,
    pins: [
      { number: 1, note: 'Darken this price.', element: { selector: '#price', componentName: 'Price',
        computedStyles: { color: 'rgb(207, 207, 207)' } } },
      { number: 2, element: { selector: '#checkout', componentName: 'CheckoutButton',
        outerHtml: '<button id="checkout">Checkout</button>' } },
      { number: 3, element: { selector: '#edition', componentName: 'EditionBadge' } },
    ],
  });
  await fits();
  await screenshot('payload');
  await demo.getByText('MCP payload').click();
  await expect(demo.locator('.pin[aria-label="Resolved"]')).toHaveCount(3);
  await expect(demo.locator('.pin').first()).toHaveCSS('background-color', 'rgb(21, 112, 78)');
  await expect(price).toHaveCSS('color', 'rgb(15, 23, 42)');
  await expect.poll(clipped).toBe(false);
  await expect.poll(overlap).toBe(false);
  await screenshot('resolved');
  await reset.press('Enter');
  await expect(checkout).toBeFocused();
  await expect(checkout).toHaveCSS('outline-style', 'solid');
  await expect(demo.locator('.pin')).toHaveCount(0);
  await expect(demo.getByText(prompt)).toBeHidden();
  await expect(redact).toHaveAttribute('aria-pressed', 'false');
  await expect.poll(clipped).toBe(true);
  await expect.poll(overlap).toBe(true);
  await checkout.blur();
  await page.setViewportSize({ width: 390, height: 844 });
  await fits();
  await screenshot('mobile');
  await badge.click();
  await fits();
  await note.press('Escape');
  await price.click();
  await fits();
  await note.press('Escape');
  await checkout.press('Enter');
  await fits();
  await screenshot('mobile-note');
  await note.press('Enter');
  await redact.click();
  await redact.click();
  await expect(demo).toContainText('SAMPLE ONLY');
  await send.click();
  await expect(demo.locator('.pin[aria-label="Resolved"]')).toHaveCount(1);
  await expect.poll(clipped).toBe(false);
  expect(await overlap()).toBe(true);
  await expect(price).toHaveCSS('color', 'rgb(207, 207, 207)');
  await demo.getByText('MCP payload').click();
  await fits();
  expect(JSON.parse((await payload.textContent())!).redacted).toBe(false);
  await reset.click();
  await expect(demo.locator('.pin')).toHaveCount(0);
  const copy = page.getByRole('button', { name: 'Copy setup command' });
  await page.clock.install();
  await copy.click();
  await expect(page.getByText('Copied', { exact: true })).toBeVisible();
  expect(await page.evaluate(() => navigator.clipboard.readText())).toBe('npx -y foveo init');
  await page.clock.fastForward(1800);
  await copy.click();
  await page.clock.fastForward(1000);
  await expect(copy).toHaveText(/Copied/);
  await page.clock.fastForward(1800);
  await expect(copy).toHaveText(/Copy$/);
}
