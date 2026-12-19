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
  test.setTimeout(240_000);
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
    const macDmgUrl = 'https://github.com/LeonMiltiadou/foveo/releases/download/v0.1.2/Foveo-0.1.2.dmg';
    const hero = page.locator('.hero');
    if (process.platform === 'darwin') {
      await expect(hero.getByRole('link', { name: 'Download for Mac' })).toHaveAttribute('href', macDmgUrl);
      await expect(hero).toContainText('7 MB');
    } else {
      await expect(hero.getByRole('link', { name: 'Get Foveo for Chrome' })).toHaveAttribute('href', '#install');
    }
    await tryDemo(page);

    // The install track follows the visitor's platform; the switch shows the others.
    const install = page.locator('#install');
    const osSwitch = install.locator('.os-switch');
    await osSwitch.getByRole('button', { name: 'macOS' }).click();
    await expect(page.locator('html')).toHaveAttribute('data-os', 'macos');
    await expect(hero.getByRole('link', { name: 'Download for Mac' })).toHaveAttribute('href', macDmgUrl);
    const macTrack = install.locator('.mac-setup');
    await expect(macTrack.getByRole('link', { name: 'Download for Mac' })).toHaveAttribute('href', macDmgUrl);
    await expect(macTrack).toContainText('Foveo-0.1.2.dmg · 7 MB · Universal · Notarized');
    await expect(macTrack).toContainText('Built-in local MCP hub - no Node or CLI required');
    await expect(macTrack.locator('.keys')).toHaveText('⌃⇧A');
    const zipLink = install.getByRole('link', { name: 'Get the Chrome extension' });
    await expect(zipLink).toBeVisible();
    await expect(install.locator('.chrome-setup')).toContainText('⌥⇧P');
    await expect(macTrack).toContainText('Pair Browser');
    const macCursor = await macTrack.locator('a[href^="cursor:"]').getAttribute('href');
    expect(JSON.parse(atob(new URL(macCursor!).searchParams.get('config')!)).command).toContain('Foveo.app');
    await install.screenshot({ path: test.info().outputPath('install-mac.png'), animations: 'disabled' });
    await osSwitch.getByRole('button', { name: 'Linux / Windows' }).click();
    await expect(page.locator('html')).toHaveAttribute('data-os', 'linux');
    await expect(hero.getByRole('link', { name: 'Get Foveo for Chrome' })).toBeVisible();
    await expect(install).toContainText('No account, Node.js or agent needed for Copy');
    await expect(install).not.toContainText('review pending');
    await expect(install.getByText('Load unpacked', { exact: true })).toBeVisible();
    await expect(install.getByText('Copied prompt + screenshot', { exact: true })).toBeVisible();
    await expect(install.getByText(/Hands needs matching source builds/)).toBeVisible();
    await expect(install.locator('.cmd')).toBeHidden();
    await expect(install.locator('.cli-setup a[href^="cursor:"]')).toHaveAttribute('href', /name=foveo/);
    await expect(install.locator('.cli-setup a[href^="cursor:"]')).not.toHaveAttribute('href', /Foveo\.app/);
    const pairStatus = install.locator('.chrome-setup .status');
    await expect(pairStatus).toHaveText('Press Alt+Shift+P on this page to check');
    await install.screenshot({ path: test.info().outputPath('first-copy.png'), animations: 'disabled' });
    const download = page.waitForEvent('download');
    await zipLink.click();
    await expect(install.locator('.step.ok')).toHaveCount(0);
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
    const dock = page.locator('.fvo-dock');
    const copyPrompt = dock.getByRole('button', { name: 'Copy', exact: true });
    await expect(copyPrompt).toBeVisible();
    // The page notices the real extension's toolbar and ticks off step 1.
    await expect(pairStatus).toHaveText('Extension detected · Copy is ready');
    await expect(page.locator('[data-tool="pin"]')).toHaveAttribute('aria-pressed', 'true');
    // Dragging in Pin draws a region; Esc on the fresh region drops it.
    await page.mouse.move(80, 220);
    await page.mouse.down();
    await page.mouse.move(535, 380, { steps: 4 });
    await page.mouse.up();
    await expect(page.locator('.fvo-popover-tag')).toContainText('Region');
    await page.keyboard.press('Escape');
    await expect(page.locator('.fvo-pin')).toHaveCount(0);
    await expect(dock).toBeVisible();
    await page.locator('#checkout').click({ position: { x: 4, y: 4 } });
    const input = page.locator('#foveo-root').getByRole('textbox', { name: 'Pin note' });
    await input.fill('Make the full Checkout label visible.');
    await input.press('Enter');
    // Copy before scrolling off the captured page. Switching views during
    // Chrome's capture can legitimately yield a text-only clipboard.
    await copyPrompt.click();
    await expect(page.locator('.fvo-toast')).toHaveText('Copied prompt + screenshot');
    await expect.poll(() => page.evaluate(async () => (await navigator.clipboard.read())[0].types)).toContain('image/png');
    // A pin's screenshot is taken from the view it was dropped in; remember it for the send later.
    const checkoutView = await page.evaluate(() => scrollY);
    await page.locator('h1').click({ position: { x: 10, y: 5 } });
    await input.fill('What would you say in the headline?');
    // The note sits beside, above or below the headline, never on top of it.
    const heading = (await page.locator('h1').boundingBox())!;
    const editor = (await page.locator('.fvo-popover').boundingBox())!;
    const overlaps = editor.x < heading.x + heading.width && heading.x < editor.x + editor.width
      && editor.y < heading.y + heading.height && heading.y < editor.y + editor.height;
    expect(overlaps).toBe(false);
    // The saved Checkout pin is further down the page; the headline's draft pin is the one on screen.
    await expect(page.locator('#foveo-root .fvo-count')).toHaveText('1 pin');
    await expect(page.locator('.fvo-pin')).toHaveCount(1);
    await expect(page.locator('#foveo-root')).not.toHaveAttribute('data-capture', '');
    for (const scheme of ['light', 'dark'] as const) {
      await page.emulateMedia({ colorScheme: scheme });
      await expect(page.locator('.fvo-popover')).toHaveCSS('background-color',
        scheme === 'light' ? 'rgb(255, 255, 255)' : 'rgb(21, 21, 24)');
      await page.screenshot({ path: test.info().outputPath('pin-mode-' + scheme + '.png'), animations: 'disabled' });
    }
    await page.emulateMedia({ colorScheme: 'light' });
    await input.press('Escape');
    await copyPrompt.click();
    const clipboard = () => page.evaluate(() => navigator.clipboard.readText());
    await expect.poll(clipboard).toContain('#checkout');
    expect(await clipboard()).toContain('Make the full Checkout label visible.');
    await expect(page.locator('.fvo-toast')).toHaveText('Copied prompt + screenshot');
    await expect(page.locator('#foveo-root')).toHaveCSS('opacity', '1');
    await page.screenshot({ path: test.info().outputPath('standalone.png'), animations: 'disabled' });
    await page.locator('.fvo-done-btn').click();

    await install.getByText('Optional · Send directly to a coding agent').click();
    await expect(install.getByText(/No agent detected/)).toBeVisible();
    await expect(install).toContainText('Node.js 20');
    await expect(install.getByRole('link', { name: 'foveo', exact: true })).toHaveAttribute('href',
      'https://www.npmjs.com/package/foveo');
    const copySetup = install.getByRole('button', { name: 'Copy setup command' });
    await copySetup.click();
    await copySetup.click();
    await expect(install.locator('.cmd [role="status"]')).toHaveText('Copied');
    const copied = await clipboard();
    expect(copied).toBe('npx foveo init');
    expect(await install.locator('.cmd pre').textContent()).toBe(copied);
    const initArgs = [cli, 'init', '--local', '--no-open'];
    await install.screenshot({ path: test.info().outputPath('install.png'), animations: 'disabled' });
    await page.setViewportSize({ width: 390, height: 844 });
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
    await install.screenshot({ path: test.info().outputPath('install-mobile.png'), animations: 'disabled' });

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
    const pairClosed = pair.waitForEvent('close', { timeout: 20_000 });
    await pair.setViewportSize({ width: 510, height: 560 });
    await pair.goto(link()!);
    await expect(pair.locator('#fvo-pair-title')).toHaveText('Paired.');
    expect(await pair.evaluate(() => !location.hash)).toBe(true);
    await pair.screenshot({ path: test.info().outputPath('paired.png') });
    // The pair tab closes itself after its countdown.
    await pairClosed;
    expect((await exited)[0]).toBe(0);
    expect(output).toMatch(/reload Cursor/i);
    expect(output.includes(process.platform === 'darwin' ? 'Option+Shift+P' : 'Alt+Shift+P')).toBe(true);

    // The configuration written by init must point to the source build.
    const entry = JSON.parse(readFileSync(join(temp, '.cursor', 'mcp.json'), 'utf8')).mcpServers.foveo;
    expect(entry).toEqual({ command: 'node', args: [join(source, cli), '--port', String(port)] });
    await page.bringToFront();
    await page.setViewportSize({ width: 1280, height: 820 });
    await page.evaluate(y => window.scrollTo(0, y), checkoutView);
    await toggle();
    // Paired, but the hub only runs while an agent has it open: Send becomes Connect agent, Copy still works.
    const sendBtn = page.locator('.fvo-send-btn');
    await expect(sendBtn).toHaveText('Connect agent');
    await expect(pairStatus).toHaveText('Hub offline · Copy still works');
    const fallback = dock.getByRole('button', { name: 'Copy', exact: true });
    await expect(fallback).toBeVisible();
    await sendBtn.click();
    await expect(page.locator('.fvo-toast')).toContainText('Hub offline · Copy still works');
    await page.bringToFront();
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
      await expect(page.locator('.fvo-dock[data-bridge="connected"]')).toBeVisible();
      await expect(sendBtn).toHaveText('Send to agent');
      // The install step sees the live, paired extension too.
      await expect(pairStatus).toHaveText('Extension detected · paired');
      // Send while the copied confirmation is visible. It must not appear in the PNG.
      await dock.getByRole('button', { name: 'Copy', exact: true }).click();
      await expect(page.locator('.fvo-toast')).toBeVisible();
      const toast = (await page.locator('.fvo-toast').boundingBox())!;
      const toastColor = await page.locator('.fvo-toast').evaluate(el => getComputedStyle(el).backgroundColor);
      await sendBtn.click();
      await expect(page.locator('.fvo-toast')).toContainText('Sent #1 · Prompt copied');
      expect(await clipboard()).toBe('Check Foveo batch #1 (get_pins).');
      await page.screenshot({ path: test.info().outputPath('sent.png') });
      await expect(page.locator('.fvo-dock')).toBeHidden();
      expect(status()).toContain('1 batch waiting for your agent');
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
      await expect.poll(() => resolvedPopup.evaluate('document.querySelector(".receipt-status")?.textContent')).toMatch(/^Resolved/);
      await resolvedPopup.evaluate('window.close()');
      await page.screenshot({ path: test.info().outputPath('handoff.png') });
    } finally {
      await client.close();
    }
    const offline = status();
    expect(offline).toMatch(/Hub\s+not running/);
    expect(offline).toMatch(/Pairing\s+ready/);
    expect(offline).toMatch(/Agents\s+1 ready\s+Cursor/);
    expect(offline).toMatch(/Pins\s+all clear\s+nothing waiting/);
  } finally {
    await context.close();
    if (init?.exitCode === null) init.kill('SIGTERM');
    server.httpServer.close();
    removeDirSafe(temp);
  }
});

async function tryDemo(page: Page) {
  await expect(page.getByRole('heading', { level: 1 })).toContainText('Point at it.');
  await expect(page.getByRole('heading', { level: 1 })).toContainText('Your agent gets the code.');
  await page.evaluate(async () => { await document.fonts.ready; });
  const demo = page.getByRole('region', { name: 'Interactive demo' });
  const state = demo.locator('.wrap');
  const toolbar = demo.getByRole('toolbar', { name: 'Foveo toolbar' });
  const checkout = demo.locator('#checkout');
  const price = demo.locator('#price');
  const badge = demo.locator('#edition');
  // The live page only: the terminal's screenshot thumbnail is a copy of it.
  const live = demo.locator('.bw');
  const pins = live.locator('.ovl .pin');
  const note = demo.getByRole('textbox', { name: 'Pin note' });
  const terminal = demo.getByRole('log', { name: 'Agent terminal' });
  const reset = demo.getByRole('button', { name: 'Reset' });
  const redact = toolbar.getByRole('button', { name: 'Redact' });
  const pinTool = toolbar.getByRole('button', { name: 'Pin', exact: true });
  const copy = toolbar.locator('.tb-copy');
  const send = toolbar.locator('.send');
  const clipboard = () => page.evaluate(() => navigator.clipboard.readText());
  const clipped = () => checkout.evaluate(el => el.scrollWidth > el.clientWidth);
  const overlap = () => badge.evaluate(el => {
    const a = el.getBoundingClientRect(), b = document.querySelector('#plan-name')!.getBoundingClientRect();
    return a.left < b.right && b.left < a.right && a.top < b.bottom && b.top < a.bottom;
  });
  const fits = async () => {
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
    expect(await demo.locator('button:visible, textarea:visible, .tb').evaluateAll(elements =>
      elements.every(el => {
        const box = el.getBoundingClientRect();
        return box.width > 0 && box.left >= 0 && box.right <= innerWidth;
      }))).toBe(true);
  };
  const screenshot = async (name: string) => {
    await page.mouse.move(0, 0);
    await page.screenshot({ path: test.info().outputPath(name + '.png'), animations: 'disabled', fullPage: true });
  };
  const broken = async () => {
    await expect.poll(clipped).toBe(true);
    await expect.poll(overlap).toBe(true);
    await expect(price).toHaveCSS('color', 'rgb(207, 207, 207)');
  };

  await fits();
  await page.setViewportSize({ width: 1280, height: 900 });
  await fits();
  await screenshot('landing');
  await page.screenshot({ path: test.info().outputPath('hero.png') });

  // 1. Scrolled into view, the demo plays itself once: three pins, a redaction, send, resolve.
  await demo.locator('.stage').scrollIntoViewIfNeeded();
  await expect(state).toHaveAttribute('data-state', 'autoplay');
  await expect(state).toHaveAttribute('data-state', 'resolved', { timeout: 30_000 });
  await expect(pins).toHaveCount(3);
  await expect(live.locator('.ovl .pin.done')).toHaveCount(3);
  await expect(pins.first()).toHaveCSS('background-color', 'rgb(47, 168, 90)');
  await expect(live.locator('.red-blk')).toHaveCount(1);
  await expect(terminal).toContainText('get_pins({ batchId: "#1" })');
  await expect(terminal).toContainText('resolve_pins({ batchId: "#1" })');
  await expect(terminal).toContainText('Text under it sent as [REDACTED].');
  await expect(price).toHaveCSS('color', 'rgb(20, 20, 22)');
  await expect.poll(clipped).toBe(false);
  await expect.poll(overlap).toBe(false);
  await expect(toolbar.locator('.tb-count')).toHaveText(/3\s*resolved/);
  await demo.screenshot({ path: test.info().outputPath('demo-autoplay.png'), animations: 'disabled' });

  // 2. Reset brings the bugs back; then it is the visitor's turn.
  await reset.click();
  await expect(pins).toHaveCount(0);
  await expect(live.locator('.red-blk')).toHaveCount(0);
  await broken();
  await expect(demo.locator('.hint-chip')).toContainText('Your turn.');

  // 3. Pin the faint price, check the hover label on Checkout, then pin it too.
  await price.click();
  await expect(note).toBeFocused();
  await note.fill('Darken this price.');
  await note.press('Enter');
  await expect(note).toBeHidden();
  await expect(pins).toHaveCount(1);
  await expect(pins.first()).toHaveText('1');
  await expect(pins.first()).toHaveCSS('background-color', 'rgb(224, 82, 60)');
  await checkout.hover();
  await expect(demo.locator('.hov')).toHaveText('<CheckoutButton />');
  await checkout.click();
  await expect(demo.locator('.pop code')).toHaveText('<CheckoutButton />');
  await note.fill('Label is clipped');
  await note.press('Enter');
  await pins.first().click();
  await expect(note).toHaveValue('Darken this price.');
  await note.press('Escape');
  await expect(pins).toHaveCount(2);
  await expect(toolbar.locator('.tb-count')).toHaveText(/2\s*pins/);

  // 4. Copy writes the real Foveo prompt with element context.
  await copy.click();
  await expect.poll(clipboard).toContain('# Foveo Pins');
  let prompt = await clipboard();
  expect(prompt).toContain('Darken this price.');
  expect(prompt).toContain('`#price`');
  expect(prompt).toContain('`CheckoutButton`');
  await expect(copy).toHaveText('Copied');

  // 5. Send with the live key on screen: the guard offers to black it out first.
  await send.click();
  const guard = demo.getByRole('alertdialog', { name: 'Live secret on screen' });
  await expect(guard).toBeVisible();
  await page.keyboard.press('Escape');
  await expect(guard).toBeHidden();
  // Redact by dragging across the key, then pin the key's row: its text leaves as [REDACTED].
  await redact.click();
  await expect(redact).toHaveAttribute('aria-pressed', 'true');
  const key = (await live.locator('[data-secret]').boundingBox())!;
  await page.mouse.move(key.x - 4, key.y - 3);
  await page.mouse.down();
  await page.mouse.move(key.x + key.width + 4, key.y + key.height + 3, { steps: 5 });
  await page.mouse.up();
  await expect(live.locator('.red-blk')).toHaveCount(1);
  await pinTool.click();
  await demo.locator('#api-key label').click();
  await note.fill('Mask all but the last 4');
  await note.press('Enter');
  await copy.click();
  await expect.poll(clipboard).toContain('Mask all but the last 4');
  prompt = await clipboard();
  expect(prompt).toContain('[REDACTED]');
  expect(prompt).not.toContain('sk_live_94f8a2c1e0b7d3');
  expect(prompt).toContain('Redacted: 1 area');
  await fits();
  await screenshot('editing');

  // 6. Send: the batch prompt is copied and the agent fixes, then resolves, every pin.
  await send.click();
  await expect(guard).toBeHidden();
  await expect.poll(clipboard).toBe('Check Foveo batch #1 (get_pins).');
  await expect(page.locator('.toast')).toContainText('Sent #1 · Prompt copied');
  await expect(state).toHaveAttribute('data-state', 'resolved', { timeout: 20_000 });
  await expect(live.locator('.ovl .pin.done')).toHaveCount(3);
  await expect(terminal).toContainText('<CheckoutButton />');
  await expect(terminal).toContainText('#checkout');
  await expect(terminal).toContainText('"Darken this price."');
  await expect(price).toHaveCSS('color', 'rgb(20, 20, 22)');
  await expect.poll(clipped).toBe(false);
  // The badge was not pinned, so it stays broken.
  expect(await overlap()).toBe(true);
  await fits();
  await screenshot('resolved');
  await demo.screenshot({ path: test.info().outputPath('demo-result.png'), animations: 'disabled' });

  // 7. Close the toolbar, reopen it from the launcher, then Reset with the keyboard.
  await toolbar.getByRole('button', { name: 'Close Foveo' }).click();
  const launcher = demo.getByRole('button', { name: 'Open Foveo' });
  await expect(launcher).toBeFocused();
  await launcher.press('Enter');
  await expect(pinTool).toBeFocused();
  await reset.press('Enter');
  await expect(pins).toHaveCount(0);
  await broken();

  // 8. On a phone: pin Checkout from the keyboard, then Redact & send from the guard.
  await page.setViewportSize({ width: 390, height: 844 });
  await fits();
  await screenshot('mobile');
  await checkout.focus();
  await checkout.press('Enter');
  await expect(note).toBeFocused();
  await fits();
  await note.fill('Widen this button.');
  await screenshot('mobile-note');
  await note.press('Enter');
  await send.click();
  await expect(guard).toBeVisible();
  await guard.getByRole('button', { name: 'Redact & send' }).click();
  await expect(state).toHaveAttribute('data-state', 'resolved', { timeout: 20_000 });
  await expect(live.locator('.ovl .pin.done')).toHaveCount(1);
  await expect(live.locator('.red-blk')).toHaveCount(1);
  await expect.poll(clipped).toBe(false);
  expect(await overlap()).toBe(true);
  await expect(price).toHaveCSS('color', 'rgb(207, 207, 207)');
  await fits();
  await reset.click();
  await expect(pins).toHaveCount(0);
  await page.setViewportSize({ width: 1280, height: 900 });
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
    await expect(pair.locator('#fvo-pair-root')).toHaveAttribute('data-state', 'missing');
    await expect(pair.locator('#fvo-pair-title')).toHaveText('Foveo isn’t in this Chrome yet');
    await expect(pair.locator('.retry code')).toHaveText(['node packages/mcp/dist/cli.js', ...args].join(' '));
    await pair.screenshot({ path: test.info().outputPath('missing.png') });
    const cdp = await context.browser()!.newBrowserCDPSession();
    await cdp.send('Extensions.loadUnpacked', { path: EXTENSION_DIST_PATH });
    await pair.getByRole('button', { name: 'Retry pairing' }).click();
    await expect(pair.locator('#fvo-pair-title')).toHaveText('Paired.');
    const fresh = await context.newPage();
    await fresh.goto(await freshLink());
    await expect(fresh.locator('#fvo-pair-title')).toHaveText('Paired.');
  } finally {
    await context.close();
    await daemon.stop();
    removeDirSafe(temp);
  }
});
