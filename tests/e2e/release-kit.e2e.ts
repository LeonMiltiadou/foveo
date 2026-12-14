import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { expect, test } from '@playwright/test';
import { preview } from 'vite';
import { getFreePort, makeTempDir, parsePngDimensions, removeDirSafe, REPO_ROOT } from './helpers.js';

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
    await expect(macPage.locator('#install .mac-setup summary')).toContainText('Want pins on web pages too?');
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
    expect(fs.existsSync(cwsZip)).toBe(true);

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
    const mcpDir = path.join(REPO_ROOT, 'packages', 'mcp');
    const npmArgs = ['pack', '--pack-destination', temp];
    const packStdout = process.env.npm_execpath
      ? execFileSync(process.execPath, [process.env.npm_execpath, ...npmArgs], { cwd: mcpDir, encoding: 'utf8' })
      : execFileSync(process.platform === 'win32' ? 'npm.cmd' : 'npm', npmArgs, { cwd: mcpDir, encoding: 'utf8' });
    const tgzName = packStdout.trim().split(/\r?\n/).pop()!;
    const tgzPath = path.join(temp, tgzName);
    expect(fs.existsSync(tgzPath)).toBe(true);

    const consumer = path.join(temp, 'consumer');
    fs.mkdirSync(path.join(consumer, '.cursor'), { recursive: true });
    fs.writeFileSync(path.join(consumer, 'package.json'), '{"name":"smoke","private":true}\n');

    const installArgs = ['install', tgzPath, '--no-audit', '--no-fund'];
    if (process.env.npm_execpath) {
      execFileSync(process.execPath, [process.env.npm_execpath, ...installArgs], { cwd: consumer, stdio: 'ignore' });
    } else {
      execFileSync(process.platform === 'win32' ? 'npm.cmd' : 'npm', installArgs, { cwd: consumer, stdio: 'ignore' });
    }

    const installedPkgDir = path.join(consumer, 'node_modules', 'foveo');
    for (const requiredFile of ['package.json', 'README.md', 'LICENSE', 'SKILL.md', 'dist/cli.js', 'dist/index.js']) {
      expect(fs.existsSync(path.join(installedPkgDir, requiredFile))).toBe(true);
    }
    expect(fs.existsSync(path.join(installedPkgDir, 'src'))).toBe(false);

    const binCli = path.join(installedPkgDir, 'dist', 'cli.js');
    // A consumer's plain pipe: no colour forced by the test runner.
    const cleanEnv = {
      ...process.env,
      FORCE_COLOR: undefined,
      HOME: consumer,
      USERPROFILE: consumer,
      FOVEO_DIR: path.join(consumer, '.foveo'),
    };
    const helpOut = execFileSync(process.execPath, [binCli, '--help'], { cwd: consumer, env: cleanEnv, encoding: 'utf8' });
    expect(helpOut).toContain('foveo - Local MCP inbox for desktop and Chrome captures');

    const dryInitOut = execFileSync(process.execPath, [binCli, 'init', '--dry-run', '--only', 'cursor'], {
      cwd: consumer,
      env: cleanEnv,
      encoding: 'utf8',
    });
    expect(dryInitOut).toContain('Server command: npx -y foveo');
  } finally {
    removeDirSafe(temp);
  }
});
