import { execFileSync, spawn } from 'node:child_process';
import { cpSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { once } from 'node:events';
import { basename, dirname, join } from 'node:path';
import { chromium, expect, test, type Page } from '@playwright/test';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import { preview } from 'vite';
import { inspectPopup } from './toolbar.js';
import { getFreePort, makeTempDir, removeDirSafe, runBuiltCli, startBuiltDaemon, EXTENSION_DIST_PATH } from './helpers.js';

test('install the site ZIP, copy a pin, then build and pair from the visible commands and resolve it', async () => {
  test.setTimeout(180_000);
  const temp = makeTempDir('fvo-visitor-');
  const server = await preview({ root: 'apps/web', preview: { host: '127.0.0.1', port: await getFreePort(), strictPort: true } });
  const url = server.resolvedUrls!.local[0];
  const port = await getFreePort();
  const storeDir = join(temp, 'store');
  const env = {
    HOME: temp, USERPROFILE: temp, APPDATA: temp, XDG_CONFIG_HOME: temp,
    FOVEO_DIR: storeDir, FOVEO_PORT: String(port),
  };
  const source = join(temp, 'Foveo source');
  const cli = 'packages/mcp/dist/cli.js';
  const client = new Client({ name: 'first-run', version: '1' });
  let init: ReturnType<typeof spawn> | undefined;
  const context = await chromium.launchPersistentContext(join(temp, 'profile'), {
    headless: false, viewport: { width: 1440, height: 900 },
    ignoreDefaultArgs: ['--disable-extensions'], args: ['--enable-unsafe-extension-debugging', '--hide-scrollbars'],
  });
  try {
    await context.grantPermissions(['clipboard-write', 'clipboard-read'], { origin: url });
    const page = await context.newPage();
    const errors: string[] = [];
    page.on('pageerror', err => errors.push(err.message));
    page.on('console', msg => { if (msg.type() === 'error') errors.push(msg.text()); });
    await page.goto(url);
    page.setDefaultTimeout(7500);
    await expect(page.locator('link[rel="canonical"]')).toHaveAttribute('href', 'https://usefoveo.com/');
    await expect(page.locator('meta[property="og:url"]')).toHaveAttribute('content', 'https://usefoveo.com/');
    await expect(page.locator('meta[property="og:image"]')).toHaveAttribute('content', 'https://usefoveo.com/og-image.png');
    await expect(page.locator('meta[property="og:image:width"]')).toHaveAttribute('content', '1200');
    await expect(page.locator('meta[property="og:image:height"]')).toHaveAttribute('content', '630');
    await expect(page.locator('meta[property="og:image:alt"]')).toHaveAttribute('content', /Foveo/);
    await expect(page.locator('meta[name="twitter:image"]')).toHaveAttribute('content', 'https://usefoveo.com/og-image.png');
    await expect(page.locator('link[rel="apple-touch-icon"]')).toHaveAttribute('href', /^\.?\/apple-touch-icon\.png$/);
    await expect(page.locator('link[rel="icon"][href$="favicon.ico"]')).toHaveCount(1);
    const macDmgUrl = 'https://github.com/LeonMiltiadou/foveo/releases/download/v0.1.1/Foveo-0.1.1.dmg';
    if (process.platform === 'darwin') {
      await expect(page.locator('.intro').getByRole('link', { name: 'Download for Mac' })).toHaveAttribute('href', macDmgUrl);
    } else {
      await expect(page.locator('.intro').getByRole('link', { name: 'Get Chrome & CLI' })).toHaveAttribute('href', '#install');
    }
    await tryDemo(page);
    const download = page.waitForEvent('download');
    await page.getByRole('link', { name: 'Get the Chrome extension' }).click();
    const zip = join(temp, 'download.zip');
    const extension = await download;
    expect(new URL(extension.url()).pathname).toBe('/foveo-extension.zip');
    expect(extension.suggestedFilename()).toBe('foveo-extension.zip');
    await extension.saveAs(zip);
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

    const cdp = await context.browser()!.newBrowserCDPSession();
    const { id } = await cdp.send('Extensions.loadUnpacked', { path: unpacked });
    const worker = context.serviceWorkers().find(w => w.url().startsWith(`chrome-extension://${id}/`))
      ?? await context.waitForEvent('serviceworker');
    const tab = await context.newCDPSession(page);
    const toggle = async () => {
      await worker.evaluate(() => chrome.action.openPopup());
      const popup = await inspectPopup(tab, id);
      await expect.poll(() => popup.evaluate('document.querySelector("#toggle-btn").disabled')).toBe(false);
      await popup.evaluate('document.querySelector("#toggle-btn").click()');
    };
    await page.bringToFront();
    await page.setViewportSize({ width: 1280, height: 820 });
    await page.evaluate(() => window.scrollTo(0, 0));
    await toggle();
    const copyPrompt = page.getByRole('button', { name: 'Copy Prompt' });
    await expect(copyPrompt).toBeVisible();
    const region = page.getByRole('button', { name: 'Region', exact: true });
    await region.click();
    await expect(region).toHaveAttribute('aria-pressed', 'true');
    await page.mouse.click(100, 160);
    await expect(page.locator('.fvo-pin')).toHaveCount(0);
    await page.mouse.move(80, 220);
    await page.mouse.down();
    await page.mouse.move(535, 380, { steps: 4 });
    await page.mouse.up();
    await expect(page.locator('.fvo-popover-tag')).toContainText('Region');
    await page.keyboard.press('Escape');
    await page.keyboard.press('Escape');
    await expect(page.locator('[data-tool="pin"]')).toHaveAttribute('aria-pressed', 'true');
    await page.locator('#checkout').click({ position: { x: 4, y: 4 } });
    const input = page.getByRole('textbox', { name: 'Pin note' });
    await input.fill('Make the full Checkout label visible.');
    await input.press('Enter');
    await page.locator('h1').click({ position: { x: 10, y: 5 } });
    await input.fill('What would you say in the headline?');
    const heading = (await page.locator('h1').boundingBox())!;
    const editor = (await page.locator('.fvo-popover').boundingBox())!;
    expect(editor.x).toBeGreaterThan(heading.x + heading.width);
    await expect(page.locator('.fvo-pin')).toHaveCount(2);
    await expect(page.locator('#foveo-root')).not.toHaveAttribute('data-capture', '');
    for (const scheme of ['light', 'dark'] as const) {
      await page.emulateMedia({ colorScheme: scheme });
      await expect(page.locator('.fvo-popover')).toHaveCSS('background-color',
        scheme === 'light' ? 'rgb(255, 255, 255)' : 'rgb(34, 34, 38)');
      await page.screenshot({ path: test.info().outputPath('pin-mode-' + scheme + '.png'), animations: 'disabled' });
    }
    await page.emulateMedia({ colorScheme: 'light' });
    await input.press('Escape');
    await copyPrompt.click();
    const clipboard = () => page.evaluate(() => navigator.clipboard.readText());
    await expect.poll(clipboard).toContain('#checkout');
    expect(await clipboard()).toContain('Make the full Checkout label visible.');
    await expect(page.locator('.fvo-toast')).toHaveText('Copied prompt');
    await expect(page.locator('#foveo-root')).toHaveCSS('opacity', '1');
    await page.screenshot({ path: test.info().outputPath('standalone.png'), animations: 'disabled' });
    await page.locator('.fvo-done-btn').click();

    const install = page.locator('#install');
    await expect(install).toContainText('Mac app = desktop capture + built-in MCP hub');
    await expect(install).toContainText('Copy Prompt works without pairing');
    await expect(install).toContainText('Chrome Web Store review in progress');
    await expect(install.locator('details')).not.toHaveAttribute('open', '');
    if (process.platform === 'darwin') {
      await expect(install.getByRole('link', { name: 'Download for Mac' })).toHaveAttribute('href', macDmgUrl);
      await expect(install).toContainText('macOS 14+ · Universal · Signed & Notarized');
      await install.locator('summary').click();
    } else {
      await expect(install).toContainText('Node.js 20');
      await expect(install.locator('.cli-setup a[href^="cursor:"]')).toHaveAttribute('href', /name=foveo/);
      await expect(install.locator('.cli-setup a[href^="cursor:"]')).not.toHaveAttribute('href', /Foveo\.app/);
      await install.locator('summary').click();
      await expect(install.getByRole('link', { name: 'Download for Mac' })).toHaveAttribute('href', macDmgUrl);
    }
    await expect(install).toContainText('Node.js 20');
    await expect(install.getByRole('link', { name: 'foveo', exact: true })).toHaveAttribute('href',
      'https://www.npmjs.com/package/foveo');
    const copySetup = install.getByRole('button', { name: 'Copy setup command' });
    await copySetup.click();
    await copySetup.click();
    await expect(install.getByRole('status')).toHaveText('Copied');
    const copied = await clipboard();
    expect(copied).toBe('npx foveo init');
    expect(await install.locator('pre').textContent()).toBe(copied);
    const initArgs = [cli, 'init', '--local', '--no-open'];
    await install.screenshot({ path: test.info().outputPath('install.png') });
    await page.setViewportSize({ width: 390, height: 844 });
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
    await install.screenshot({ path: test.info().outputPath('install-mobile.png') });
    await install.locator('summary').click();

    // Test the branch's sources, not a second download of the older main branch.
    // No prebuilt CLI, node_modules or Git checkout in the visitor's folder.
    for (const path of ['package.json', 'package-lock.json', 'packages', 'apps/web']) {
      cpSync(path, join(source, path), { recursive: true,
        filter: file => !['node_modules', 'dist', 'foveo-extension.zip'].includes(basename(file)) });
    }
    // Vite preview sets NODE_ENV=production, which would omit build dependencies.
    const build = { cwd: source, env: { ...env, PATH: process.env.PATH, SystemRoot: process.env.SystemRoot }, stdio: 'inherit' as const };
    for (const args of [['ci'], ['run', 'build:mcp']]) {
      if (process.env.npm_execpath) execFileSync(process.execPath, [process.env.npm_execpath, ...args], build);
      else execFileSync('npm', args, build);
    }
    mkdirSync(join(temp, '.cursor'));
    const agentEnv = { ...env, PATH: dirname(process.execPath) };
    init = spawn(process.execPath, initArgs, { cwd: source, env: agentEnv });
    const exited = once(init, 'exit');
    let output = '';
    init.stdout!.on('data', chunk => { output += chunk; });
    const link = () => output.match(/http:\/\/127\.0\.0\.1:\d+\/pair#[a-f0-9]{32}/)?.[0];
    await expect.poll(() => Boolean(link())).toBe(true);
    const pair = await context.newPage();
    await pair.setViewportSize({ width: 510, height: 560 });
    await pair.goto(link()!);
    await expect(pair.getByText('Extension paired')).toBeVisible();
    expect(await pair.evaluate(() => !location.hash)).toBe(true);
    await pair.screenshot({ path: test.info().outputPath('paired.png') });
    await pair.close();
    expect((await exited)[0]).toBe(0);
    expect(output.includes('open or reload Cursor')).toBe(true);
    expect(output.includes(process.platform === 'darwin' ? 'Option+Shift+P' : 'Alt+Shift+P')).toBe(true);

    // The configuration written by init must point to the source build.
    const entry = JSON.parse(readFileSync(join(temp, '.cursor', 'mcp.json'), 'utf8')).mcpServers.foveo;
    expect(entry).toEqual({ command: 'node', args: [join(source, cli), '--port', String(port)] });
    await page.bringToFront();
    await page.setViewportSize({ width: 1200, height: 900 });
    await page.evaluate(() => window.scrollTo(0, 0));
    await toggle();
    const fallback = page.getByRole('button', { name: 'Copy instead' });
    await expect(fallback).toBeVisible();
    const handle = page.locator('.fvo-drag-handle');
    await handle.hover();
    await page.mouse.down();
    await page.mouse.move(20, 20, { steps: 6 });
    await page.mouse.up();
    await page.locator('.fvo-send-btn').click();
    await expect(page.locator('.fvo-toast')).toContainText('Open or reload');
    await fallback.click();
    await expect.poll(() => page.evaluate(() => navigator.clipboard.readText())).toContain('#checkout');
    const status = () => execFileSync(process.execPath, [cli, 'status'], {
      cwd: source, env: agentEnv, encoding: 'utf8',
    });
    await client.connect(new StdioClientTransport({ ...entry, env: agentEnv, stderr: 'pipe' }));
    try {
      const { tools } = await client.listTools();
      expect(tools.find(t => t.name === 'get_pins')?.inputSchema.properties).toMatchObject({
        batchId: { type: 'string' }, includeScreenshot: { type: 'boolean' },
      });
      expect(tools.find(t => t.name === 'resolve_pins')?.inputSchema.properties).toMatchObject({
        pinIds: { type: 'array', items: { type: 'string' } },
      });
      await expect(page.locator('.fvo-dot.is-connected')).toBeVisible();
      // Send while the copied confirmation is visible. It must not appear in the PNG.
      await page.locator('.fvo-dock').getByRole('button', { name: 'Copy', exact: true }).click();
      await expect(page.locator('.fvo-toast')).toBeVisible();
      const toast = (await page.locator('.fvo-toast').boundingBox())!;
      const toastColor = await page.locator('.fvo-toast').evaluate(el => getComputedStyle(el).backgroundColor);
      await page.locator('.fvo-send-btn').click();
      await expect(page.locator('.fvo-toast')).toContainText('Check Foveo batch #1 (get_pins).');
      expect(await clipboard()).toBe('Check Foveo batch #1 (get_pins).');
      await page.screenshot({ path: test.info().outputPath('sent.png') });
      await expect(page.locator('.fvo-dock')).toBeHidden();
      expect(status()).toContain('Open batches: 1');
      const result = await client.callTool({ name: 'get_pins', arguments: { batchId: '#1', includeScreenshot: true } });
      const [report, image] = result.content as [{ text: string }, { mimeType: string; data: string }];
      expect(report.text).toContain('#checkout');
      expect(report.text).toContain('CheckoutButton');
      expect(report.text).toContain('Make the full Checkout label visible.');
      expect(image.mimeType).toBe('image/png');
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
      const { token } = JSON.parse(readFileSync(join(storeDir, 'config.json'), 'utf8'));
      const desktop = await fetch(`http://127.0.0.1:${port}/captures`, {
        method: 'POST', headers: { 'X-Foveo-Token': token, 'Content-Type': 'application/json' },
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
      await client.callTool({ name: 'resolve_pins', arguments: { batchId: '#1', resolution: 'Widened Checkout' } });
      await expect(page.locator('.fvo-dock')).toBeHidden();
      await worker.evaluate(() => chrome.action.openPopup());
      const resolvedPopup = await inspectPopup(tab, id);
      await expect.poll(() => resolvedPopup.evaluate('document.querySelector(".receipt-status")?.textContent')).toBe('Resolved');
      await resolvedPopup.evaluate('window.close()');
      await page.screenshot({ path: test.info().outputPath('handoff.png') });
    } finally {
      await client.close();
    }
    const offline = status();
    expect(offline).toContain('Bridge: not running');
    expect(offline).toContain('Pairing token initialized: yes');
    expect(offline).toContain('Configured agents: Cursor');
    expect(offline).toContain('Open batches: 0');
  } finally {
    await context.close();
    if (init?.exitCode === null) init.kill('SIGTERM');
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
  const prompt = 'Check Foveo batch #1 (get_pins).';
  await fits();
  await page.setViewportSize({ width: 1280, height: 900 });
  await fits();
  await screenshot('landing');
  await page.screenshot({ path: test.info().outputPath('hero.png') });
  await page.getByRole('button', { name: 'Try the demo' }).click();
  await expect(note).toBeFocused();
  await expect(note).toHaveValue('Widen this button.');
  await note.press('Escape');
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
  await note.press('Enter');
  await demo.getByRole('button', { name: /Darken the price.*Edit/ }).click();
  await note.fill('Darken this price.');
  await note.press('Enter');
  await expect(demo.locator('.notes button')).toHaveCount(1);
  await checkout.click();
  await note.press('Enter');
  await expect(demo.locator('.price .pin')).toHaveText('1');
  await expect(demo.locator('.checkout .pin')).toHaveText('2');
  await expect(demo.locator('.checkout .pin')).toHaveCSS('background-color', 'rgb(224, 82, 60)');
  await redact.click();
  await expect(demo.getByRole('img', { name: 'Redacted' })).toBeVisible();
  await expect(demo).not.toContainText('SAMPLE ONLY');
  await badge.click();
  await expect(note).toBeFocused();
  await fits();
  await screenshot('editing');
  await demo.screenshot({ path: test.info().outputPath('demo-note.png'), animations: 'disabled' });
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
  await expect(demo.locator('.pin').first()).toHaveCSS('background-color', 'rgb(47, 168, 90)');
  await expect(price).toHaveCSS('color', 'rgb(29, 29, 31)');
  await expect.poll(clipped).toBe(false);
  await expect.poll(overlap).toBe(false);
  await screenshot('resolved');
  await demo.getByText('MCP payload').click();
  await demo.screenshot({ path: test.info().outputPath('demo-result.png'), animations: 'disabled' });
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
}

test('install after opening a pairing link and retry in the original tab', async () => {
  const temp = makeTempDir('fvo-retry-');
  const port = await getFreePort();
  const storeDir = join(temp, 'store');
  const daemon = await startBuiltDaemon({ port, storeDir, homeDir: temp });
  const context = await chromium.launchPersistentContext(join(temp, 'profile'), {
    headless: false, viewport: { width: 510, height: 560 },
    ignoreDefaultArgs: ['--disable-extensions'], args: ['--enable-unsafe-extension-debugging'],
  });
  try {
    const env = { HOME: temp, USERPROFILE: temp, FOVEO_DIR: storeDir };
    const args = ['pair', '--no-open', '--port', String(port)];
    const freshLink = async () => {
      const result = await runBuiltCli(args, env);
      expect(result.code).toBe(0);
      return result.stdout.match(/http:\/\/127\.0\.0\.1:\d+\/pair#[a-f0-9]{32}/)![0];
    };
    const pair = await context.newPage();
    await pair.goto(await freshLink());
    await expect(pair.getByText('Extension not detected yet')).toBeVisible();
    await expect(pair.locator('#fvo-pair-help code')).toHaveText(['node packages/mcp/dist/cli.js', ...args].join(' '));
    await pair.screenshot({ path: test.info().outputPath('missing.png') });
    const cdp = await context.browser()!.newBrowserCDPSession();
    await cdp.send('Extensions.loadUnpacked', { path: EXTENSION_DIST_PATH });
    await pair.getByRole('button', { name: 'Retry pairing' }).click();
    await expect(pair.getByText('Extension paired')).toBeVisible();
    const fresh = await context.newPage();
    await fresh.goto(await freshLink());
    await expect(fresh.getByText('Extension paired')).toBeVisible();
  } finally {
    await context.close();
    await daemon.stop();
    removeDirSafe(temp);
  }
});
