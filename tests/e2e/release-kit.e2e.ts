import { execFile, execFileSync, spawn } from 'node:child_process';
import { once } from 'node:events';
import { createServer } from 'node:net';
import { promisify } from 'node:util';
import fs from 'node:fs';
import path from 'node:path';
import { expect, test } from '@playwright/test';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import { preview } from 'vite';
import { getFreePort, launchChromiumWithExtension, makeTempDir, parsePngDimensions, removeDirSafe, REPO_ROOT } from './helpers.js';
import { inspectPopup } from './toolbar.js';

function npm(args: string[], cwd: string, home: string) {
  const npmCli = process.env.npm_execpath;
  return execFileSync(
    npmCli ? process.execPath : process.platform === 'win32' ? 'npm.cmd' : 'npm',
    npmCli ? [npmCli, ...args] : args,
    { cwd, encoding: 'utf8', env: { HOME: home, USERPROFILE: home, APPDATA: home, XDG_CONFIG_HOME: home,
      PATH: process.env.PATH, SystemRoot: process.env.SystemRoot } },
  );
}

function packBridge(temp: string) {
  const [pack] = JSON.parse(npm(['pack', '--json', '--pack-destination', temp], path.join(REPO_ROOT, 'packages/mcp'), temp));
  return path.join(temp, pack.filename);
}

test('public /privacy page renders cleanly in light and dark modes with zero errors', async ({ browser }) => {
  const server = await preview({
    root: path.join(REPO_ROOT, 'apps', 'web'),
    preview: { host: '127.0.0.1', port: await getFreePort(), strictPort: true },
  });
  const baseUrl = server.resolvedUrls!.local[0].replace(/\/$/, '');
  const context = await browser.newContext({ viewport: { width: 1280, height: 800 } });

  try {
    const page = await context.newPage();
    const errors: string[] = [];
    page.on('pageerror', (err) => errors.push(`pageerror: ${err.message}`));
    page.on('console', (msg) => {
      if (msg.type() === 'error') errors.push(`console: ${msg.text()}`);
    });
    page.on('response', (res) => {
      if (res.status() >= 400) errors.push(`http ${res.status()}: ${res.url()}`);
    });

    await page.goto(baseUrl + '/');
    const footerPrivacy = page.locator('footer').getByRole('link', { name: 'Privacy' });
    await expect(footerPrivacy).toBeVisible();
    await expect(footerPrivacy).toHaveAttribute('href', '/privacy');

    // Verify zero horizontal overflow on narrow mobile landing footer
    await page.setViewportSize({ width: 360, height: 740 });
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);

    await page.setViewportSize({ width: 1280, height: 800 });
    await footerPrivacy.click();
    await expect(page).toHaveURL(/\/privacy$/);
    await expect(page).toHaveTitle('Privacy Policy | Foveo');
    await expect(page.locator('link[rel="canonical"]')).toHaveAttribute('href', 'https://usefoveo.com/privacy');
    await expect(page.locator('meta[property="og:url"]')).toHaveAttribute('content', 'https://usefoveo.com/privacy');
    await expect(page.locator('meta[property="og:image"]')).toHaveAttribute('content', 'https://usefoveo.com/og-image.png');
    await expect(page.locator('meta[name="twitter:title"]')).toHaveAttribute('content', 'Privacy Policy | Foveo');
    await expect(page.locator('meta[name="twitter:description"]')).toHaveAttribute('content', /local-first/);
    await expect(page.locator('link[rel="apple-touch-icon"]')).toHaveAttribute('href', /^\.?\/apple-touch-icon\.png$/);
    await expect(page.locator('link[rel="icon"][href$="favicon.ico"]')).toHaveCount(1);
    await expect(page.getByRole('heading', { level: 1, name: 'Privacy Policy' })).toBeVisible();
    await expect(page.locator('#retention-and-open-source')).toContainText('Foveo for Mac captures');
    await expect(page.locator('#retention-and-open-source')).not.toContainText('Mac Studio captures');
    await expect(page.locator('#where-data-goes')).toContainText('Copy (standalone)');
    await expect(page.locator('#where-data-goes')).toContainText('Send to agent (paired MCP bridge)');
    await expect(page.locator('#redaction')).toContainText('[REDACTED]');
    // The shared site header and footer, and a neutral marker: emerald is only for resolved pins.
    await expect(page.locator('header.nav .brand')).toHaveText('Foveo');
    await expect(page.locator('footer.site-foot').getByRole('link', { name: 'Privacy' })).toHaveAttribute('aria-current', 'page');
    await expect(page.locator('.eyebrow i')).not.toHaveCSS('background-color', 'rgb(47, 168, 90)');

    // Verify SEO and favicon assets exist in apps/web/dist and are served with HTTP 200
    for (const asset of ['apple-touch-icon.png', 'favicon.ico', 'robots.txt', 'sitemap.xml']) {
      expect(fs.existsSync(path.join(REPO_ROOT, 'apps', 'web', 'dist', asset))).toBe(true);
      const assetRes = await fetch(`${baseUrl}/${asset}`);
      expect(assetRes.status).toBe(200);
    }
    const robots = await (await fetch(`${baseUrl}/robots.txt`)).text();
    expect(robots).toContain('https://usefoveo.com/sitemap.xml');
    const sitemap = await (await fetch(`${baseUrl}/sitemap.xml`)).text();
    expect(sitemap).toContain('https://usefoveo.com/');
    expect(sitemap).toContain('https://usefoveo.com/privacy');

    // Verify OS-aware macOS hero & install layout via platform override
    const macPage = await context.newPage();
    await macPage.addInitScript(() => {
      Object.defineProperty(navigator, 'platform', { get: () => 'MacIntel' });
    });
    await macPage.goto(baseUrl + '/');
    await expect(macPage.locator('.hero').getByRole('link', { name: 'Download for Mac' })).toBeVisible();
    await expect(macPage.locator('.hero')).toContainText('7 MB');
    await expect(macPage.locator('#install .mac-setup')).toBeVisible();
    await expect(macPage.locator('#install .cli-setup')).toBeHidden();
    await expect(macPage.locator('#install .mac-setup')).toContainText('Built-in local MCP hub - no Node or CLI required');
    await expect(macPage.locator('#install .mac-setup .keys')).toHaveText('⌃⇧A');
    await expect(macPage.locator('#install .chrome-setup a[download]')).toBeVisible();
    const feed = await (await fetch(baseUrl + '/appcast.xml')).text();
    const enclosure = await macPage.evaluate(xml => {
      const item = new DOMParser().parseFromString(xml, 'application/xml').querySelector('item enclosure')!;
      return { url: item.getAttribute('url'), length: Number(item.getAttribute('length')),
        signed: !!item.getAttribute('sparkle:edSignature') };
    }, feed);
    expect(enclosure.signed).toBe(true);
    expect(enclosure.length).toBeGreaterThan(0);
    await expect(macPage.locator('.mac-setup a[href$=".dmg"]')).toHaveAttribute('href', enclosure.url!);
    const macCursor = await macPage.locator('#install .mac-setup a[href^="cursor:"]').getAttribute('href');
    expect(macCursor).toContain('name=foveo');
    expect(JSON.parse(atob(new URL(macCursor!).searchParams.get('config')!))).toEqual({
      command: '/Applications/Foveo.app/Contents/MacOS/foveo-mcp',
      args: [],
    });
    await macPage.close();

    for (const perm of ['activeTab', 'scripting', 'storage', 'tabs', '<all_urls>']) {
      await expect(page.locator('#chrome-permissions')).toContainText(perm);
    }

    // The shared design tokens: warm paper light and near-black dark.
    await page.emulateMedia({ colorScheme: 'light' });
    await expect(page.locator('html')).toHaveCSS('background-color', 'rgb(250, 249, 247)');
    await page.screenshot({ path: test.info().outputPath('privacy-light.png'), fullPage: true });

    await page.emulateMedia({ colorScheme: 'dark' });
    await expect(page.locator('html')).toHaveCSS('background-color', 'rgb(13, 13, 15)');
    await page.screenshot({ path: test.info().outputPath('privacy-dark.png'), fullPage: true });

    // The header toggle overrides the system and is remembered; choosing the system's theme again forgets it.
    const toggle = page.getByRole('button', { name: 'Switch light or dark' });
    await toggle.click();
    await expect(page.locator('html')).toHaveAttribute('data-theme', 'light');
    await expect(page.locator('html')).toHaveCSS('background-color', 'rgb(250, 249, 247)');
    await page.reload();
    await expect(page.locator('html')).toHaveCSS('background-color', 'rgb(250, 249, 247)');
    await page.getByRole('button', { name: 'Switch light or dark' }).click();
    await expect(page.locator('html')).not.toHaveAttribute('data-theme', /./);
    await expect(page.locator('html')).toHaveCSS('background-color', 'rgb(13, 13, 15)');

    // Mobile responsive check on /privacy
    await page.setViewportSize({ width: 360, height: 740 });
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);

    expect(errors).toEqual([]);
  } finally {
    await context.close();
    server.httpServer.close();
  }
});

test('Chrome Web Store release kit and npm tarball pass packaging and CLI smoke checks', async () => {
  const temp = makeTempDir('fvo-release-kit-');
  try {
    // 0. Every surface reads the same design tokens: the generated files must match tokens.json.
    const tokensOut = execFileSync(process.execPath, [path.join(REPO_ROOT, 'scripts', 'generate-tokens.mjs'), '--check'], {
      cwd: REPO_ROOT,
      encoding: 'utf8',
    });
    expect(tokensOut).toContain('Design tokens are up to date.');

    // 1. Run build:cws and verify output archive + store asset dimensions
    const cwsOut = execFileSync(process.execPath, [path.join(REPO_ROOT, 'release', 'chrome-web-store', 'build-cws.mjs')], {
      cwd: REPO_ROOT,
      encoding: 'utf8',
    });
    expect(cwsOut).toContain('Ready for Chrome Web Store upload');

    const cwsZip = path.join(REPO_ROOT, 'release', 'chrome-web-store', 'foveo-chrome-web-store.zip');
    expect(fs.readFileSync(cwsZip).equals(fs.readFileSync(path.join(REPO_ROOT, 'apps', 'web', 'dist', 'foveo-extension.zip')))).toBe(true);

    const screenshotsDir = path.join(REPO_ROOT, 'release', 'chrome-web-store', 'screenshots');
    for (const shot of ['01-pin-mode.png', '02-redaction.png', '03-popup-inbox.png', '04-website-demo.png']) {
      const dims = parsePngDimensions(fs.readFileSync(path.join(screenshotsDir, shot)));
      expect(dims).toEqual({ width: 1280, height: 800 });
    }
    const promoDims = parsePngDimensions(
      fs.readFileSync(path.join(REPO_ROOT, 'release', 'chrome-web-store', 'promo-small-440x280.png')),
    );
    expect(promoDims).toEqual({ width: 440, height: 280 });

    // 2. Pack packages/mcp and install into isolated temp consumer dir
    const tgzPath = packBridge(temp);
    const consumer = path.join(temp, 'consumer');
    fs.mkdirSync(path.join(consumer, '.cursor'), { recursive: true });
    fs.writeFileSync(path.join(consumer, 'package.json'), '{"name":"smoke","private":true}\n');
    npm(['install', tgzPath, '--ignore-scripts', '--no-audit', '--no-fund'], consumer, temp);

    const installedPkgDir = path.join(consumer, 'node_modules', 'foveo');
    for (const requiredFile of ['package.json', 'README.md', 'LICENSE', 'SKILL.md', 'hands/hands.schema.json', 'dist/cli.js', 'dist/index.js', 'dist/build-info.json']) {
      expect(fs.existsSync(path.join(installedPkgDir, requiredFile))).toBe(true);
    }
    expect(fs.existsSync(path.join(installedPkgDir, 'src'))).toBe(false);
    const stampedCommit = (JSON.parse(fs.readFileSync(path.join(installedPkgDir, 'dist', 'build-info.json'), 'utf8')) as { commit?: string }).commit;
    expect(stampedCommit).toMatch(/^[a-f0-9]{7}$/);

    // Place a decoy .git in the consuming project so we prove the published package reports Foveo's stamped commit, not the consumer's.
    fs.mkdirSync(path.join(consumer, '.git'), { recursive: true });
    fs.writeFileSync(path.join(consumer, '.git', 'HEAD'), '000000000000000000000000000000000000dead\n');

    const binCli = path.join(installedPkgDir, 'dist', 'cli.js');
    // A consumer's plain pipe: no colour forced by the test runner.
    const port = await getFreePort();
    const env = {
      PATH: path.dirname(process.execPath),
      APPDATA: consumer,
      XDG_CONFIG_HOME: consumer,
      HOME: consumer,
      USERPROFILE: consumer,
      FOVEO_DIR: path.join(consumer, '.foveo'),
      FOVEO_PORT: String(port),
    };
    const { version } = JSON.parse(fs.readFileSync(path.join(installedPkgDir, 'package.json'), 'utf8'));
    // Keep stdin open so falling through to MCP cannot look like a normal exit on EOF.
    const run = (...args: string[]) => promisify(execFile)(process.execPath, [binCli, ...args],
      { cwd: consumer, env, timeout: 5000, killSignal: 'SIGKILL' });
    expect(await run('--version')).toEqual({ stdout: version + '\n', stderr: '' });
    expect(fs.existsSync(env.FOVEO_DIR)).toBe(false);

    let contacts = 0;
    const occupied = createServer(socket => { contacts++; socket.destroy(); });
    occupied.listen(port, '127.0.0.1');
    await once(occupied, 'listening');
    try {
      expect(await run('-V')).toEqual({ stdout: version + '\n', stderr: '' });
      expect(await run('--port=' + port, '--version')).toEqual({ stdout: version + '\n', stderr: '' });
      const { stdout } = await run('--help');
      expect(stdout).toContain('foveo - Local MCP inbox for desktop and Chrome captures');
      expect(stdout).toContain('--version');
      expect(stdout).toContain('-V');
      for (const args of [['--versoin'], ['version'], ['--daemon', '--dry-run'], ['--port', String(port), '--unknown']]) {
        await expect(run(...args)).rejects.toMatchObject({ code: 1, stdout: '', stderr: expect.stringContaining('--help') });
      }
      expect(contacts).toBe(0);
      expect(fs.existsSync(env.FOVEO_DIR)).toBe(false);
    } finally {
      await new Promise<void>(resolve => occupied.close(() => resolve()));
    }

    const { stdout: dryInitOut } = await run('init', '--dry-run', '--only', 'cursor');
    expect(dryInitOut).toContain('Server command: npx -y foveo');

    // With no options the same installed executable must still serve MCP and own the port.
    const client = new Client({ name: 'package-check', version: '1' });
    try {
      await client.connect(new StdioClientTransport({ command: process.execPath, args: [binCli], cwd: consumer, env, stderr: 'pipe' }));
      expect(client.getServerVersion()?.version).toBe(version);
      expect((await client.listTools()).tools.map(tool => tool.name)).toContain('get_pins');
      const { token } = JSON.parse(fs.readFileSync(path.join(env.FOVEO_DIR, 'config.json'), 'utf8'));
      const health = await fetch(`http://127.0.0.1:${port}/health`, { headers: { 'X-Foveo-Token': token } });
      expect(await health.json()).toMatchObject({ ok: true, service: 'foveo', version, port });

      const stdioLogPath = path.join(env.FOVEO_DIR, 'logs', 'bridge.log');
      const stdioEntries = fs.readFileSync(stdioLogPath, 'utf8').trim().split('\n').map(line => JSON.parse(line) as Record<string, unknown>);
      expect(stdioEntries.some(e => e.subsystem === 'lifecycle' && e.event === 'stdio.start' && e.version === version && e.commit === stampedCommit)).toBe(true);
    } finally {
      await client.close();
    }

    // Also verify the published daemon path logs Foveo's stamped commit (not the consumer project's .git).
    const daemonPort = await getFreePort();
    const daemonDir = path.join(consumer, '.foveo-daemon');
    const daemonEnv = { ...env, FOVEO_DIR: daemonDir, FOVEO_PORT: String(daemonPort) };
    const daemonProc = spawn(process.execPath, [binCli, '--daemon', '--port', String(daemonPort)], {
      cwd: consumer,
      env: daemonEnv,
      stdio: ['ignore', 'ignore', 'pipe'],
    });
    const daemonExit = once(daemonProc, 'exit').catch(() => {});
    let daemonStderr = '';
    daemonProc.stderr!.on('data', (chunk: Buffer) => { daemonStderr += chunk.toString(); });
    try {
      await expect.poll(() => daemonStderr, { timeout: 10_000 }).toContain('Daemon listening');
      const daemonLogPath = path.join(daemonDir, 'logs', 'bridge.log');
      const daemonEntries = fs.readFileSync(daemonLogPath, 'utf8').trim().split('\n').map(line => JSON.parse(line) as Record<string, unknown>);
      expect(daemonEntries.some(e => e.subsystem === 'lifecycle' && e.event === 'daemon.start' && e.version === version && e.commit === stampedCommit)).toBe(true);
    } finally {
      if (daemonProc.exitCode === null && daemonProc.signalCode === null) {
        daemonProc.kill('SIGTERM');
      }
      await daemonExit;
    }
  } finally {
    removeDirSafe(temp);
  }
});

// A package can be older than the ZIP. Keep the same profile, port and inbox
// across both processes. Only the first gets a chance to pair.
test('a visitor with no client can copy, pair the released CLI and upgrade without pairing again', async () => {
  test.setTimeout(150_000);
  const temp = makeTempDir('fvo-upgrade-');
  const port = await getFreePort();
  const env = {
    HOME: temp, USERPROFILE: temp, APPDATA: temp, XDG_CONFIG_HOME: temp, PATH: path.dirname(process.execPath),
    FOVEO_PORT: String(port), FOVEO_DIR: path.join(temp, 'inbox'),
  };
  const server = await preview({ root: 'apps/web', preview: { host: '127.0.0.1', port: await getFreePort(), strictPort: true } });
  const url = server.resolvedUrls!.local[0];
  const unpacked = path.join(temp, 'extension');
  let init: ReturnType<typeof spawn> | undefined;
  try {
    const candidate = packBridge(temp);
    const zip = path.join(temp, 'site.zip');
    const response = await fetch(url + 'foveo-extension.zip');
    expect(response.ok).toBe(true);
    fs.writeFileSync(zip, Buffer.from(await response.arrayBuffer()));
    // A release rehearsal can start with the actual previous unpacked download.
    // CI uses the built site ZIP for both phases and needs no live website.
    const previous = process.env.FOVEO_E2E_PREVIOUS_EXTENSION_DIR;

    for (const [phase, pkg] of [['released', 'foveo@0.1.2'], ['candidate', candidate]]) {
      if (phase === 'released' && previous) {
        fs.cpSync(previous, unpacked, { recursive: true });
      } else if (phase === 'released' || previous) {
        // Preserve the unpacked path and profile so Chrome keeps the extension ID and pairing.
        fs.rmSync(unpacked, { recursive: true, force: true });
        fs.mkdirSync(unpacked);
        if (process.platform === 'win32') execFileSync('tar.exe', ['-xf', zip, '-C', unpacked]);
        else execFileSync('unzip', ['-q', zip, '-d', unpacked]);
      }
      const cwd = path.join(temp, phase);
      fs.mkdirSync(cwd);
      fs.writeFileSync(path.join(cwd, 'package.json'), '{"private":true}');
      npm(['install', '--no-audit', '--no-fund', '--ignore-scripts', pkg], cwd, temp);
      const cli = path.join(cwd, 'node_modules/foveo/dist/cli.js');
      const run = (...args: string[]) => execFileSync(process.execPath, [cli, ...args], { cwd, env, encoding: 'utf8' });
      expect(run('--help').includes('foveo hands')).toBe(phase === 'candidate');
      const summary = run('init', '--no-pair');
      expect(summary).toContain('No coding agents found');
      const entry = JSON.parse(summary.slice(summary.indexOf('{'))).mcpServers.foveo;
      expect(entry).toEqual({ command: 'npx', args: ['-y', 'foveo', '--port', String(port)] });

      const browser = await launchChromiumWithExtension(path.join(temp, 'profile'), 1, undefined, false, [], unpacked);
      const { context, extensionId, serviceWorker } = browser;
      const client = new Client({ name: 'visitor', version: '1' });
      try {
        await context.grantPermissions(['clipboard-write', 'clipboard-read'], { origin: url });
        const page = await context.newPage();
        await page.goto(url);
        const tab = await context.newCDPSession(page);
        const pin = async (note: string) => {
          await page.bringToFront();
          await serviceWorker.evaluate(() => chrome.action.openPopup());
          const popup = await inspectPopup(tab, extensionId);
          await expect.poll(() => popup.evaluate('document.querySelector("#toggle-btn").disabled')).toBe(false);
          await popup.evaluate('document.querySelector("#toggle-btn").click()');
          await expect(page.locator('.fvo-dock')).toBeVisible();
          await page.locator('h1').click();
          const input = page.locator('#foveo-root').getByRole('textbox', { name: 'Pin note' });
          await input.fill(note);
          await input.press('Enter');
        };
        if (phase === 'released') {
          await pin('Before setup');
          await page.locator('.fvo-copy-btn').click();
          await expect.poll(() => page.evaluate(() => navigator.clipboard.readText())).toContain('Before setup');
          const png = await page.evaluate(async () => {
            const item = (await navigator.clipboard.read())[0];
            return Array.from(new Uint8Array(await (await item.getType('image/png')).arrayBuffer()));
          });
          expect(parsePngDimensions(Buffer.from(png))).toEqual(page.viewportSize());
          fs.writeFileSync(test.info().outputPath('clipboard.png'), Buffer.from(png));
          await page.locator('.fvo-done-btn').click();
          init = spawn(process.execPath, [cli, 'init', '--no-open'], { cwd, env });
          const exited = once(init, 'exit');
          let output = '';
          init.stdout!.on('data', chunk => { output += chunk; });
          const link = () => output.match(/http:\/\/127\.0\.0\.1:\d+\/pair#[a-f0-9]{32}/)?.[0];
          await expect.poll(() => Boolean(link())).toBe(true);
          const pairing = await context.newPage();
          await pairing.goto(link()!);
          await expect(pairing.locator('#fvo-pair-title')).toHaveText('Paired.');
          expect((await exited)[0]).toBe(0);
          await pairing.close();
          await page.reload();
        }

        // Use the installed package, never a global executable or a cached npx version.
        await client.connect(new StdioClientTransport({ command: process.execPath, args: [cli, ...entry.args.slice(2)], cwd, env, stderr: 'pipe' }));
        if (phase === 'candidate') expect(run('hands', 'status')).toMatch(/Hands +off/);
        const note = 'Real pin from ' + phase;
        await pin(note);
        const send = page.locator('.fvo-send-btn');
        await expect(send).toHaveText('Send to agent');
        await send.click();
        const batchId = phase === 'released' ? '#1' : '#2';
        await expect(page.locator('.fvo-toast')).toContainText('Sent ' + batchId);
        const result = await client.callTool({ name: 'get_pins', arguments: { batchId, includeScreenshot: true } });
        const [report, image] = result.content as [{ text: string }, { mimeType: string; data: string }];
        expect(report.text).toContain(note);
        expect(image.mimeType).toBe('image/png');
        expect(parsePngDimensions(Buffer.from(image.data, 'base64'))).toEqual(page.viewportSize());
        if (phase === 'candidate') {
          await expect(page.locator('.fvo-dock')).toBeHidden();
          await serviceWorker.evaluate(() => chrome.action.openPopup());
          const popup = await inspectPopup(tab, extensionId);
          const status = () => popup.evaluate('document.querySelector("#status-badge").textContent');
          await expect.poll(status, { timeout: 5000 }).toBe('Hub ready');
          await expect.poll(() => popup.evaluate('document.querySelectorAll(".receipt-title").length')).toBe(2);
          expect(await serviceWorker.evaluate(() => chrome.action.getTitle({}))).toBe('Foveo');
          const shortcut = await serviceWorker.evaluate(async () =>
            (await chrome.commands.getAll()).find(command => command.name === 'toggle-pin-mode')?.shortcut);
          expect(await popup.evaluate('document.querySelector("#shortcut").textContent')).toBe(shortcut || '');
          await popup.fits('upgraded');
          await client.close();
          await expect.poll(status).toBe('Hub offline');
          expect(await popup.evaluate('document.querySelector("#config").hidden')).toBe(true);
          await popup.fits('offline');
        }
      } finally {
        await client.close();
        await browser.close();
      }
    }
  } finally {
    if (init?.exitCode === null) init.kill('SIGTERM');
    server.httpServer.close();
    removeDirSafe(temp);
  }
});
