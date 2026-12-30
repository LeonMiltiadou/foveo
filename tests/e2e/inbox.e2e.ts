import { once } from 'node:events';
import { request as forward } from 'node:http';
import { createServer } from 'node:https';
import { cpSync, existsSync, readdirSync, readFileSync, statSync, symlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { expect, test } from '@playwright/test';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import { preview } from 'vite';
import {
  type DaemonHandle, EXTENSION_DIST_PATH, getFreePort, launchChromiumWithExtension, makeTempDir, parsePngDimensions,
  removeDirSafe, runBuiltCli, startBuiltDaemon, startMockTargetsWebhookServer, startSampleAppServer,
  MINIMAL_PNG_DATA_URL, testCertificate,
} from './helpers.js';
import { inspectPopup } from './toolbar.js';

async function connect(daemon: DaemonHandle, name: string, token = daemon.token) {
  const client = new Client({ name, version: '1.0' });
  await client.connect(new StreamableHTTPClientTransport(new URL(daemon.baseUrl + '/mcp'), {
    requestInit: { headers: { Authorization: 'Bearer ' + token } },
  }));
  return client;
}

async function call(client: Client, name: string, args: Record<string, unknown> = {}) {
  const result = await client.callTool({ name, arguments: args });
  expect(result.isError).toBeFalsy();
  return (result.content as [{ text: string }])[0].text;
}

async function invite(client: Client, daemon: DaemonHandle, url: string, publicUrl?: string) {
  const text = await call(client, 'pair_device', { label: 'Studio Mac', publicUrl });
  expect(text.includes(daemon.token)).toBe(false);
  expect(text.includes('60 seconds') && text.includes('once')).toBe(true);
  const mac = new URL(text.match(/foveo:\/\/pair\?\S+/)![0]);
  const code = mac.searchParams.get('code');
  expect(mac.searchParams.get('url')).toBe(url);
  expect(Boolean(code?.match(/^[A-HJ-NP-Z2-9]{3}-[A-HJ-NP-Z2-9]{3}$/))).toBe(true);
  const nonce = text.match(/\/pair#([a-f0-9]{32})/)![1];
  expect(text.includes(url + '/pair#' + nonce)).toBe(true);
  return { code, nonce };
}

function api(daemon: DaemonHandle, token: string) {
  const request = (path: string, body?: object, method?: string) => fetch(daemon.baseUrl + path, {
    method: method ?? (body ? 'POST' : 'GET'), headers: { 'X-Foveo-Token': token },
    body: body && JSON.stringify(body),
  });
  return {
    request,
    async capture(windowTitle: string, pins: object[] = []) {
      const response = await request('/captures', {
        source: 'desktop', appName: 'Preview', windowTitle, captures: [{ screenshotDataUrl: MINIMAL_PNG_DATA_URL }], pins,
      });
      expect(response.status).toBe(201);
      return response.json();
    },
    async batches() {
      const response = await request('/batches?limit=20');
      expect(response.status).toBe(200);
      return (await response.json()).batches;
    },
  };
}

test('chat invitation pairs once, survives restart and can be individually revoked', async () => {
  const home = makeTempDir('foveo-invite-');
  const publicUrl = 'https://bridge.example.test/team';
  const options = { homeDir: home, storeDir: join(home, 'store'), port: await getFreePort(), publicUrl };
  let daemon = await startBuiltDaemon(options);
  const env = { HOME: home, USERPROFILE: home, FOVEO_DIR: daemon.storeDir, FOVEO_PORT: String(daemon.port) };
  const admin = await connect(daemon, 'Studio');
  const redeem = (body: object, origin?: string) => fetch(daemon.baseUrl + '/pair/redeem', {
    method: 'POST', headers: origin ? { Origin: origin } : {}, body: JSON.stringify(body),
  });
  try {
    const bad = await admin.callTool({ name: 'pair_device', arguments: { publicUrl: 'http://example.test' } });
    expect(bad.isError).toBe(true);
    const { code, nonce } = await invite(admin, daemon, publicUrl);
    expect((await redeem({ code }, 'https://unrelated.example.test')).status).toBe(403);
    const native = await redeem({ code });
    expect(native.status).toBe(200);
    const { token } = await native.json();
    expect(Boolean(token) && token !== daemon.token).toBe(true);
    expect((await redeem({ nonce }, daemon.baseUrl)).status).toBe(401);
    expect((await redeem({ code })).status).toBe(401);
    const { request, capture, batches } = api(daemon, token);
    expect((await request('/pair/code', {})).status).toBe(401);
    expect((await request('/devices')).status).toBe(401);
    expect((await request('/targets')).status).toBe(200);
    expect((await fetch(daemon.baseUrl + '/batches')).status).toBe(401);
    await capture('Checkout', [{ number: 1, note: 'What window is this?' }, { number: 2, note: 'Increase contrast' }]);
    const pins = (await (await request('/pins')).json()).pins;
    expect((await batches())[0]).toMatchObject({ status: 'queued', pinCount: 2 });
    const paired = await connect(daemon, 'Cursor', token);
    try {
      expect((await paired.listTools()).tools.some(t => t.name === 'pair_device')).toBe(false);
      const mixed = await call(paired, 'get_pins');
      expect(mixed).toContain('What window is this?');
      expect(mixed).toContain('only the completed pinIds');
      const question = pins.find((pin: { number: number }) => pin.number === 1);
      await call(paired, 'resolve_pins', { pinIds: [question.id], resolution: 'Checkout' });
      const remaining = await call(paired, 'get_pins');
      expect(remaining).toContain('Increase contrast');
      expect(remaining).not.toContain('What window is this?');
      expect((await batches())[0]).toMatchObject({ status: 'read', readBy: 'Cursor' });
      expect((await request('/pins/resolve', { batchId: '#1' })).status).toBe(200);
      expect((await batches())[0].status).toBe('resolved');
    } finally {
      await paired.close();
    }
    const path = join(daemon.storeDir, 'devices.json');
    if (process.platform !== 'win32') expect(statSync(path).mode & 0o777).toBe(0o600);
    const saved = readFileSync(path, 'utf8');
    expect(saved.includes(token) || saved.includes(daemon.token)).toBe(false);
    const [device] = JSON.parse(saved);
    expect(Boolean(device.tokenHash?.match(/^[a-f0-9]{64}$/))).toBe(true);
    expect(device.lastUsedAt).toBeTruthy();
    await daemon.stop();
    daemon = await startBuiltDaemon(options);
    expect((await request('/health')).status).toBe(200);
    const listed = await runBuiltCli(['devices'], env);
    expect(listed.code).toBe(0);
    expect([token, daemon.token, device.tokenHash].some(secret => listed.stdout.includes(secret))).toBe(false);
    expect(listed.stdout).toContain(device.id + '\tStudio Mac\t' + device.createdAt);
    expect((await request('/devices/' + device.id, undefined, 'DELETE')).status).toBe(401);
    expect((await runBuiltCli(['revoke', device.id], env)).code).toBe(0);
    expect((await request('/batches')).status).toBe(401);
    expect((await request('/mcp', {})).status).toBe(401);
    expect((await runBuiltCli(['devices'], env)).stdout).not.toContain(device.id);
  } finally {
    await admin.close();
    await daemon.stop();
    removeDirSafe(home);
  }
});

test('toolbar follows the first real reader, copies the prompt and offers Mac editor links', async () => {
  const home = makeTempDir('foveo-receipts-');
  const daemon = await startBuiltDaemon({ homeDir: home, storeDir: join(home, 'store'), port: await getFreePort() });
  const site = await preview({ root: 'apps/web', preview: { host: '127.0.0.1', port: await getFreePort(), strictPort: true } });
  const browser = await launchChromiumWithExtension(join(home, 'profile'));
  const cursor = await connect(daemon, 'Cursor');
  const other = await connect(daemon, 'Other editor');
  const { request, capture, batches } = api(daemon, daemon.token);
  try {
    const { nonce, code } = await invite(cursor, daemon, daemon.baseUrl);
    const page = await browser.context.newPage();
    await page.goto(daemon.baseUrl + '/pair#' + nonce);
    await expect(page.locator('#fvo-pair-root')).toHaveAttribute('data-state', 'paired');
    expect(new URL(page.url()).hash).toBe('');
    // Keep open stops the auto-close countdown, so this tab stays for the rest of the journey.
    await page.locator('#fvo-pair-keep').click();
    await expect(page.locator('#fvo-pair-countdown')).toHaveText('Tab kept open');
    await expect(page.locator('#fvo-pair-keep')).toBeHidden();
    await page.waitForTimeout(3_500);
    expect(page.isClosed()).toBe(false);
    expect((await request('/pair/redeem', { code })).status).toBe(401);
    expect((await (await request('/devices')).json()).devices).toHaveLength(1);
    const siteUrl = site.resolvedUrls!.local[0];
    await browser.context.grantPermissions(['clipboard-read'], { origin: siteUrl });
    await page.goto(siteUrl);
    await page.locator('#install').screenshot({ path: test.info().outputPath('install.png') });
    const cdp = await browser.context.newCDPSession(page);
    await browser.serviceWorker.evaluate(() => chrome.action.openPopup());
    const popup = await inspectPopup(cdp, browser.extensionId);
    // Status lines read "Queued", "Cursor is reading" or "Resolved · just now".
    const states = () => popup.evaluate('Array.from(document.querySelectorAll(".receipt-status"), el => el.textContent.split(" · ")[0])');
    const first = await capture('Checkout');
    expect(await batches()).toMatchObject([{
      batchId: '#1', status: 'queued', pinCount: 0, prompt: first.prompt,
      source: 'desktop', createdAt: expect.any(String), title: 'Checkout',
    }]);
    await expect.poll(states).toEqual(['Queued']);
    await call(cursor, 'get_pins');
    const health = await (await request('/health')).json();
    expect(health.connectedClients).toContainEqual({ name: 'Cursor', version: '1.0', lastSeenAt: expect.any(String) });
    expect((await batches())[0]).toMatchObject({ status: 'read', readBy: 'Cursor', readAt: expect.any(String) });
    await expect.poll(states).toEqual(['Cursor is reading']);
    await call(cursor, 'resolve_pins', { batchId: '#1' });
    expect((await batches())[0].status).toBe('resolved');
    await expect.poll(states).toEqual(['Resolved']);
    await capture('Pricing');
    const latest = await capture('Navigation');
    const limited = await (await request('/batches?limit=1')).json();
    expect(limited.batches.map((b: { batchId: string }) => b.batchId)).toEqual(['#3']);
    await call(other, 'get_pins');
    expect((await batches()).map((b: {status: string}) => b.status)).toEqual(['queued', 'queued', 'resolved']);
    await call(cursor, 'get_pins', { batchId: '#2' });
    await call(other, 'get_pins', { batchId: '#2' });
    await expect.poll(states).toEqual(['Queued', 'Cursor is reading', 'Resolved']);
    expect(await popup.evaluate('document.querySelector("#config").hidden')).toBe(true);
    expect(await popup.evaluate('document.querySelector("#settings-btn").hidden')).toBe(false);
    // Each row is the page, its pins and a status dot: hollow, half coral, emerald.
    expect(await popup.evaluate('Array.from(document.querySelectorAll("#receipts > .row .sd"), dot => dot.className)'))
      .toEqual(['sd queued', 'sd read', 'sd resolved']);
    expect(await popup.evaluate('document.querySelector("#receipts").textContent')).not.toMatch(/#\d/);
    await popup.fits('inbox');
    expect(await popup.evaluate('getComputedStyle(document.querySelector("#toggle-btn")).backgroundColor'))
      .toBe('rgb(224, 82, 60)');
    await popup.evaluate('document.querySelector("#settings-btn").click()');
    expect(await popup.evaluate('document.querySelector("#main-view").hidden')).toBe(true);
    await popup.fits('editors');
    const setupCopy = await popup.evaluate('document.querySelector("#config").textContent');
    expect(setupCopy).toContain('Pair Browser');
    expect(setupCopy).toContain('npx foveo init');
    expect(setupCopy).not.toContain('pair from source');
    // The Cursor and VS Code choices start the cross-platform relay, the same links the website offers.
    const [cursorLink, vscode] = await popup.evaluate('[document.querySelector("#cursor").href, document.querySelector("#vscode").href]');
    expect(await page.locator('.cli-setup a[href^="cursor:"]').getAttribute('href')).toBe(cursorLink);
    expect(await page.locator('.cli-setup a[href^="vscode:"]').getAttribute('href')).toBe(vscode);
    const expectedRelay = { command: 'npx', args: ['-y', 'foveo'] };
    const parsedCursor = new URL(cursorLink);
    expect(parsedCursor.searchParams.get('name')).toBe('foveo');
    expect(JSON.parse(atob(parsedCursor.searchParams.get('config')!))).toEqual(expectedRelay);
    expect(JSON.parse(decodeURIComponent(vscode.split('?')[1]))).toEqual({ name: 'foveo', type: 'stdio', ...expectedRelay });
    await popup.evaluate('document.querySelector("#back-btn").click()');
    expect(await popup.evaluate('document.querySelector("#main-view").hidden')).toBe(false);
    await popup.evaluate('document.querySelector("#receipts .row").click()');
    await expect.poll(() => popup.evaluate('document.querySelector("#receipts .receipt-status").textContent')).toBe('Copied prompt');
    await popup.evaluate('window.close()');
    await page.bringToFront();
    expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(latest.prompt);

    // Check the actual toolbar under Chromium's dark appearance, including
    // the same live receipts, Settings sub-view and the inverted primary action.
    const dark = await launchChromiumWithExtension(join(home, 'dark-profile'), 1, undefined, true);
    try {
      const tab = await dark.context.newPage();
      const invitation = await invite(cursor, daemon, daemon.baseUrl);
      await tab.goto(daemon.baseUrl + '/pair#' + invitation.nonce);
      await expect(tab.locator('#fvo-pair-root')).toHaveAttribute('data-state', 'paired');
      await tab.goto(siteUrl);
      const session = await dark.context.newCDPSession(tab);
      await dark.serviceWorker.evaluate(() => chrome.action.openPopup());
      const view = await inspectPopup(session, dark.extensionId);
      await expect.poll(() => view.evaluate('document.querySelectorAll(".receipt-status").length')).toBe(3);
      expect(await view.evaluate('getComputedStyle(document.documentElement).backgroundColor')).toBe('rgb(21, 21, 24)');
      expect(await view.evaluate('getComputedStyle(document.querySelector("#toggle-btn")).backgroundColor'))
        .toBe('rgb(224, 82, 60)');
      expect(await view.evaluate('document.querySelectorAll("#receipts > .row").length')).toBe(3);
      // 1px desktop shots get the page sketch, and the ready dot is white ink, not green.
      expect(await view.evaluate('Array.from(document.querySelectorAll("#receipts > .row .th"), th => th.querySelector("svg rect") ? "sketch" : "empty")'))
        .toEqual(['sketch', 'sketch', 'sketch']);
      expect(await view.evaluate('getComputedStyle(document.querySelector("#status-dot")).backgroundColor')).toBe('rgb(245, 245, 247)');
      await view.fits('inbox-dark');
      await view.evaluate('document.querySelector("#settings-btn").click()');
      await view.fits('settings-dark');
    } finally {
      await dark.close();
    }
  } finally {
    await Promise.all([cursor.close(), other.close(), browser.close(), daemon.stop()]);
    site.httpServer.close();
    removeDirSafe(home);
  }
});

test('Chrome asks once for HTTPS pairing, then keeps the device and URL prefix through an update', async () => {
  const home = makeTempDir('foveo-proxy-');
  const { tls, fingerprint } = testCertificate(home);
  const profile = join(home, 'profile');
  const extension = join(home, 'extension');
  cpSync(EXTENSION_DIST_PATH, extension, { recursive: true });
  const manifestPath = join(extension, 'manifest.json');
  const manifest = JSON.parse(readFileSync(manifestPath, 'utf8'));
  // Exercise a real unpacked version change without shipping a second build in the repo.
  writeFileSync(manifestPath, JSON.stringify({ ...manifest, version: '0.0.1' }));
  const launch = () => launchChromiumWithExtension(profile, 1, fingerprint, false,
    ['--host-resolver-rules=MAP studio.example.test 127.0.0.1'], extension);
  const options = { homeDir: home, storeDir: join(home, 'store'), port: await getFreePort(),
    publicUrl: 'https://default.example.test' };
  let daemon = await startBuiltDaemon(options);
  let browser = await launch();
  const site = await startSampleAppServer();
  let agent = await connect(daemon, 'Editor');
  let redemptions = 0;
  const proxy = createServer(tls, (req, res) => {
    if (!req.url?.startsWith('/team/')) return res.writeHead(404).end();
    if (req.url === '/team/pair/redeem') redemptions++;
    const upstream = forward(daemon.baseUrl + req.url.slice('/team'.length), {
      method: req.method, headers: req.headers,
    }, reply => {
      res.writeHead(reply.statusCode!, reply.headers);
      reply.pipe(res);
    });
    upstream.on('error', () => res.destroy());
    req.pipe(upstream);
  });
  const port = await getFreePort();
  proxy.listen(port, '127.0.0.1');
  try {
    await once(proxy, 'listening');
    const id = browser.extensionId;
    expect(await browser.serviceWorker.evaluate(() => chrome.runtime.getManifest().version)).toBe('0.0.1');
    const popupUrl = `chrome-extension://${id}/popup.html`;
    const popup = await browser.context.newPage();
    await popup.goto(popupUrl);
    await expect(popup.locator('#status-badge')).toHaveText('Not connected');
    const target = 'https://studio.example.test:' + port + '/team';
    const { nonce } = await invite(agent, daemon, target, target);
    const page = await browser.context.newPage();
    const root = page.locator('#fvo-pair-root');
    page.once('dialog', dialog => dialog.dismiss());
    await page.goto(target + '/pair#' + nonce);
    await expect(root).toHaveAttribute('data-state', 'error');
    expect((await (await api(daemon, daemon.token).request('/devices')).json()).devices).toHaveLength(0);
    page.once('dialog', dialog => dialog.accept());
    await page.goto('about:blank');
    await page.goto(target + '/pair#' + nonce);
    await expect(root).toHaveAttribute('data-state', 'paired');
    await expect(page.locator('#fvo-pair-meta')).toHaveText(target);
    expect(new URL(page.url()).hash).toBe('');
    await root.screenshot({ path: test.info().outputPath('https.png') });
    await page.close();
    await popup.reload();
    await expect(popup.locator('#status-badge')).toHaveText('Hub ready');
    const devices = async () => (await (await api(daemon, daemon.token).request('/devices')).json()).devices;
    const before = await devices();
    expect(before).toHaveLength(1);
    expect(redemptions).toBe(1);

    await agent.close();
    await browser.close();
    await daemon.stop();
    cpSync(EXTENSION_DIST_PATH, extension, { recursive: true });
    browser = await launch();
    expect(browser.extensionId).toBe(id);
    expect(await browser.serviceWorker.evaluate(() => chrome.runtime.getManifest().version)).toBe(manifest.version);
    const reopened = await browser.context.newPage();
    await reopened.goto(popupUrl);
    const badge = reopened.locator('#status-badge');
    await expect(badge).toHaveText('Hub offline');
    await expect(reopened.locator('#offline-row')).toContainText('Copy still works');

    daemon = await startBuiltDaemon(options);
    agent = await connect(daemon, 'Editor');
    await expect(badge).toHaveText('Hub ready');
    const tab = await browser.context.newPage();
    await tab.goto(site.url);
    await reopened.evaluate(() => chrome.runtime.sendMessage({ type: 'TOGGLE_ACTIVE_TAB' }));
    await expect(tab.locator('.fvo-dock[data-bridge="connected"]')).toBeVisible();
    await tab.locator('#upgrade-btn').click();
    const note = tab.getByRole('textbox', { name: 'Pin note' });
    await note.fill('Review the upgrade button after restart');
    await note.press('Enter');
    await tab.locator('.fvo-send-btn').click();
    await expect(tab.locator('.fvo-toast')).toContainText('Sent #1');
    expect(await call(agent, 'get_pins', { batchId: '#1' })).toContain('Review the upgrade button after restart');
    expect((await devices()).map((d: { id: string }) => d.id)).toEqual([before[0].id]);
    expect(redemptions).toBe(1);

    const revoked = await runBuiltCli(['revoke', before[0].id], {
      HOME: home, USERPROFILE: home, FOVEO_DIR: options.storeDir, FOVEO_PORT: String(options.port),
    });
    expect(revoked.code).toBe(0);
    await reopened.reload();
    await expect(badge).toHaveText('Pair again');
    expect(redemptions).toBe(1);
  } finally {
    await browser.close();
    await site.close();
    proxy.close();
    await agent.close();
    await daemon.stop();
    removeDirSafe(home);
  }
});

test('pictures go to a webhook on this machine that asks, and never over plain HTTP to another', async () => {
  const home = makeTempDir('foveo-webhook-pictures-');
  const webhook = await startMockTargetsWebhookServer({ targets: [{ id: 'web', name: 'Web' }], accepts: ['pictures'] });
  const batch = {
    source: 'desktop', appName: 'Preview', windowTitle: 'Design Spec', targetId: 'web',
    captures: [{ screenshotDataUrl: MINIMAL_PNG_DATA_URL }], pins: [{ number: 1, note: 'Too low', x: 0.5, y: 0.5 }],
  };
  try {
    // 0.0.0.0 reaches the same webhook, but nothing in the address says it is this machine.
    for (const url of [webhook.url, webhook.url.replace('127.0.0.1', '0.0.0.0')]) {
      const daemon = await startBuiltDaemon({
        homeDir: home, storeDir: join(home, String(webhook.dispatches.length)), port: await getFreePort(), targetsUrl: url,
      });
      try {
        expect((await api(daemon, daemon.token).request('/captures', batch)).status).toBe(201);
      } finally {
        await daemon.stop();
      }
    }
    expect(webhook.dispatches.map(({ body }) => body.pictures?.length)).toEqual([1, undefined]);
  } finally {
    await webhook.close();
    removeDirSafe(home);
  }
});

test('enriched GET /batches, authenticated thumbnails, and resolve / reopen / clear-resolved work end-to-end across real Chrome extension and paired device tokens', async () => {
  const home = makeTempDir('foveo-split-inbox-');
  const storeDir = join(home, 'store');
  const port = await getFreePort();
  const webhook = await startMockTargetsWebhookServer({
    targets: [
      { id: 'target-billing', name: 'Billing Frontend', subtitle: 'acme/web', status: 'active' },
    ],
  });
  const site = await startSampleAppServer({
    title: 'Acme Billing Workspace',
    heading: 'Billing & Usage Overview',
    buttonLabel: 'Upgrade to Pro',
    path: '/billing',
  });
  const daemon = await startBuiltDaemon({
    homeDir: home,
    storeDir,
    port,
    targetsUrl: webhook.url,
  });
  const browser = await launchChromiumWithExtension(join(home, 'chrome-profile'));
  const admin = await connect(daemon, 'Studio');

  try {
    // 1. Issue a paired device token (like Mac app / remote Chrome pairing) AND pair the unpacked Chrome extension
    const macInvite = await invite(admin, daemon, daemon.baseUrl);
    const redeemRes = await fetch(daemon.baseUrl + '/pair/redeem', {
      method: 'POST',
      body: JSON.stringify({ code: macInvite.code }),
    });
    expect(redeemRes.status).toBe(200);
    const { token: deviceToken } = (await redeemRes.json()) as { token: string };
    expect(Boolean(deviceToken) && deviceToken !== daemon.token).toBe(true);

    const extInvite = await invite(admin, daemon, daemon.baseUrl);
    const pairTab = await browser.context.newPage();
    await pairTab.goto(daemon.baseUrl + '/pair#' + extInvite.nonce, { waitUntil: 'domcontentloaded' });
    await expect(pairTab.locator('#fvo-pair-root')).toHaveAttribute('data-state', 'paired');
    await pairTab.close();

    // 2. Capture Batch #1 from the real unpacked Chrome extension with targetName "Billing Frontend" and 2 pins
    await browser.context.grantPermissions(['clipboard-read', 'clipboard-write'], {
      origin: new URL(site.url).origin,
    });
    const popupPage = await browser.context.newPage();
    await popupPage.goto(`chrome-extension://${browser.extensionId}/popup.html`, { waitUntil: 'domcontentloaded' });
    await expect(popupPage.locator('#status-badge')).toHaveText('Hub ready');

    const appPage = await browser.context.newPage();
    await appPage.setViewportSize({ width: 1100, height: 640 });
    await appPage.goto(site.url, { waitUntil: 'load' });
    await appPage.bringToFront();
    const toggleRes = await popupPage.evaluate(async () => {
      return (await chrome.runtime.sendMessage({ type: 'TOGGLE_ACTIVE_TAB' })) as { ok?: boolean; active?: boolean };
    });
    expect(toggleRes.ok).toBe(true);
    await expect(appPage.locator('#foveo-root .fvo-dock')).toBeVisible();

    await appPage.locator('#foveo-root .fvo-target-trigger').click();
    await appPage.locator('#foveo-root .fvo-target-option[data-target-id="target-billing"]').click();

    const noteInput = appPage.locator('#foveo-root .fvo-note-input');
    await appPage.locator('#upgrade-btn').click();
    await expect(noteInput).toBeVisible();
    await noteInput.fill('Tighten horizontal padding on Upgrade CTA');
    await noteInput.press('Enter');

    await appPage.locator('#dark-webhook-btn').click();
    await expect(noteInput).toBeVisible();
    await noteInput.fill('Increase contrast on Configure Webhooks button');
    await noteInput.press('Enter');

    await appPage.locator('#foveo-root .fvo-send-btn').click();
    await expect(appPage.locator('#foveo-root .fvo-toast')).toContainText('Sent #1 → Billing Frontend');
    // This target never asked for pictures, so none leave the inbox.
    expect(webhook.dispatches).toHaveLength(1);
    expect(webhook.dispatches[0].body).not.toHaveProperty('pictures');
    expect(webhook.dispatches[0].body.pins[0]).not.toHaveProperty('place');

    // 3. Submit Batch #2 (desktop with batchNote, targetName, and out-of-order pin numbers) and Batch #3 (pinless desktop shot) using paired device token
    const deviceClient = api(daemon, deviceToken);
    const adminClient = api(daemon, daemon.token);

    const desktopRes = await deviceClient.request('/captures', {
      source: 'desktop',
      appName: 'Preview',
      windowTitle: 'Design Spec v2',
      batchNote: 'Compare spacing against mobile mockups',
      targetName: 'Mac Review',
      captures: [{ screenshotDataUrl: MINIMAL_PNG_DATA_URL }],
      pins: [
        { number: 2, note: 'Footer baseline feels 4px low', x: 120, y: 300 },
        { number: 1, note: 'Centre the hero headline', x: 80, y: 40 },
      ],
    });
    expect(desktopRes.status).toBe(201);

    const shotRes = await deviceClient.request('/captures', {
      source: 'desktop',
      captures: [{ screenshotDataUrl: MINIMAL_PNG_DATA_URL }],
      pins: [],
    });
    expect(shotRes.status).toBe(201);

    // 4. Verify enriched GET /batches contract for both master token and paired device token
    const masterBatches = await adminClient.batches();
    const pairedBatches = await deviceClient.batches();
    expect(pairedBatches).toEqual(masterBatches);
    expect(pairedBatches).toHaveLength(3);

    const [batch3, batch2, batch1] = pairedBatches;

    expect(batch1).toMatchObject({
      batchId: '#1',
      status: 'queued',
      prompt: 'Check Foveo batch #1 (get_pins).',
      pinCount: 2,
      title: 'Acme Billing Workspace',
      source: 'browser',
      sourceLabel: `127.0.0.1:${site.port}/billing`,
      pageUrl: site.url,
      targetName: 'Billing Frontend',
      hasThumbnail: true,
      pins: [
        {
          id: expect.any(String),
          number: 1,
          note: 'Tighten horizontal padding on Upgrade CTA',
          status: 'open',
        },
        {
          id: expect.any(String),
          number: 2,
          note: 'Increase contrast on Configure Webhooks button',
          status: 'open',
        },
      ],
    });
    expect(batch1.note).toBeUndefined();
    expect(batch1.resolvedAt).toBeUndefined();

    expect(batch2).toMatchObject({
      batchId: '#2',
      status: 'queued',
      prompt: 'Check Foveo batch #2 (get_pins).',
      pinCount: 2,
      title: 'Design Spec v2',
      source: 'desktop',
      sourceLabel: 'Preview',
      note: 'Compare spacing against mobile mockups',
      targetName: 'Mac Review',
      hasThumbnail: true,
      pins: [
        { id: expect.any(String), number: 1, note: 'Centre the hero headline', status: 'open' },
        { id: expect.any(String), number: 2, note: 'Footer baseline feels 4px low', status: 'open' },
      ],
    });
    expect(batch2.pageUrl).toBeUndefined();

    // The popup shows the real screenshot of the Chrome batch, fetched with the pairing
    // token, and a page sketch with pin spots for the 1px desktop shots. Never an empty box.
    const thumbs = () => popupPage.evaluate(() => Array.from(document.querySelectorAll('#receipts > .row .th'), th => {
      const img = th.querySelector('img');
      if (img) return img.complete && img.naturalWidth > 0 ? 'photo' : 'loading';
      return th.querySelector('svg rect') ? `sketch:${th.querySelectorAll('circle.pd').length}` : 'empty';
    }));
    await expect.poll(thumbs).toEqual(['sketch:0', 'sketch:2', 'photo']);
    expect(await popupPage.evaluate(() => document.querySelector<HTMLImageElement>('#receipts > .row:last-child .th img')!.src))
      .toMatch(/^data:image\/png;base64,/);
    expect(await popupPage.evaluate(() => getComputedStyle(document.querySelector('#receipts > .row:nth-child(2) circle.pd')!).fill))
      .toBe('none');
    await popupPage.setViewportSize({ width: 340, height: 420 });
    await popupPage.screenshot({ path: test.info().outputPath('popup-thumbnails.png') });

    expect(batch3).toMatchObject({
      batchId: '#3',
      status: 'queued',
      pinCount: 0,
      title: 'Mac',
      source: 'desktop',
      sourceLabel: 'Mac',
      hasThumbnail: true,
      pins: [],
    });

    // 5. Verify GET /batches/thumbnail authentication, PNG payload, headers, and strict path containment
    expect((await fetch(`${daemon.baseUrl}/batches/thumbnail?batchId=%231`)).status).toBe(401);
    expect(
      (await fetch(`${daemon.baseUrl}/batches/thumbnail?batchId=%231`, { headers: { 'X-Foveo-Token': 'wrong-token' } }))
        .status,
    ).toBe(401);
    expect((await deviceClient.request('/batches/thumbnail')).status).toBe(400);
    const missingThumb = await deviceClient.request('/batches/thumbnail?batchId=%23999');
    expect(missingThumb.status).toBe(404);
    expect(await missingThumb.json()).toEqual({ ok: false, error: 'Thumbnail not found' });

    const masterThumbRes = await adminClient.request('/batches/thumbnail?batchId=%231');
    expect(masterThumbRes.status).toBe(200);
    expect(masterThumbRes.headers.get('content-type')).toBe('image/png');
    expect(masterThumbRes.headers.get('cache-control')).toBe('private, max-age=300');
    const masterThumbBuf = Buffer.from(await masterThumbRes.arrayBuffer());
    const dims = parsePngDimensions(masterThumbBuf);
    expect(dims.width).toBeGreaterThan(200);
    expect(dims.height).toBeGreaterThan(200);

    const deviceThumbRes = await deviceClient.request('/batches/thumbnail?batchId=%231');
    expect(deviceThumbRes.status).toBe(200);
    expect(deviceThumbRes.headers.get('content-type')).toBe('image/png');
    const deviceThumbBuf = Buffer.from(await deviceThumbRes.arrayBuffer());
    expect(deviceThumbBuf.equals(masterThumbBuf)).toBe(true);

    // Unprefixed batchId=1 also resolves cleanly
    const plainIdThumbRes = await deviceClient.request('/batches/thumbnail?batchId=1');
    expect(plainIdThumbRes.status).toBe(200);
    expect(Buffer.from(await plainIdThumbRes.arrayBuffer()).equals(masterThumbBuf)).toBe(true);

    // Path traversal & symlink escape attempt inside store.json must never be served
    const storePath = join(storeDir, 'store.json');
    const capturesDir = join(storeDir, 'captures');
    const outsidePng = join(home, 'outside-secret.png');
    writeFileSync(outsidePng, masterThumbBuf);
    const symlinkInCaptures = join(capturesDir, 'escape_link.png');
    symlinkSync(outsidePng, symlinkInCaptures);

    const originalStoreRaw = readFileSync(storePath, 'utf8');
    const tampered = JSON.parse(originalStoreRaw) as {
      batches: Record<string, { captureId?: string }>;
      captures: Record<string, { fileName: string }>;
    };
    const batch3CapId = tampered.batches['#3'].captureId!;
    const realBatch3FileName = tampered.captures[batch3CapId].fileName;

    tampered.captures[batch3CapId].fileName = '../config.json';
    writeFileSync(storePath, JSON.stringify(tampered, null, 2));
    expect((await deviceClient.request('/batches/thumbnail?batchId=%233')).status).toBe(404);
    expect((await deviceClient.batches()).find((b: { batchId: string }) => b.batchId === '#3').hasThumbnail).toBe(
      false,
    );

    tampered.captures[batch3CapId].fileName = 'escape_link.png';
    writeFileSync(storePath, JSON.stringify(tampered, null, 2));
    expect((await deviceClient.request('/batches/thumbnail?batchId=%233')).status).toBe(404);

    // Restore valid store & remove test symlink
    tampered.captures[batch3CapId].fileName = realBatch3FileName;
    writeFileSync(storePath, JSON.stringify(tampered, null, 2));
    writeFileSync(storePath, originalStoreRaw);

    // 6. Verify unauthenticated POST /batches/{resolve,reopen,clear-resolved} all return 401
    for (const endpoint of ['/batches/resolve', '/batches/reopen', '/batches/clear-resolved']) {
      const unauth = await fetch(daemon.baseUrl + endpoint, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ batchId: '#1' }),
      });
      expect(unauth.status).toBe(401);
    }

    // Validate 400 and 404 error responses on /batches/resolve and /batches/reopen
    expect((await deviceClient.request('/batches/resolve', {})).status).toBe(400);
    expect((await deviceClient.request('/batches/resolve', { batchId: '#999' })).status).toBe(404);
    expect((await deviceClient.request('/batches/reopen', {})).status).toBe(400);
    expect((await deviceClient.request('/batches/reopen', { batchId: '#999' })).status).toBe(404);

    // 7. Full lifecycle: resolve -> GET /batches shows resolved -> reopen -> shows open -> resolve -> clear-resolved removes resolved batches & PNGs on disk
    const storeBeforeLifecycle = JSON.parse(readFileSync(storePath, 'utf8')) as {
      batches: Record<string, { captureId?: string; captureIds?: string[] }>;
      captures: Record<string, { fileName: string; batchId?: string }>;
    };
    const filesForBatch = (id: string) =>
      Object.values(storeBeforeLifecycle.captures)
        .filter((c) => c.batchId === id)
        .map((c) => join(capturesDir, c.fileName));

    const batch1Files = filesForBatch('#1');
    const batch2Files = filesForBatch('#2');
    const batch3Files = filesForBatch('#3');
    expect(batch1Files.length).toBeGreaterThan(0);
    expect(batch2Files).toHaveLength(1);
    expect(batch3Files).toHaveLength(1);
    for (const f of [...batch1Files, ...batch2Files, ...batch3Files]) {
      expect(existsSync(f)).toBe(true);
    }

    // Resolve #1 via paired device token
    const resolve1 = await deviceClient.request('/batches/resolve', { batchId: '#1' });
    expect(resolve1.status).toBe(200);
    expect(await resolve1.json()).toEqual({ ok: true, batchId: '#1', status: 'resolved' });

    let current = await deviceClient.batches();
    let b1 = current.find((b: { batchId: string }) => b.batchId === '#1');
    expect(b1.status).toBe('resolved');
    expect(typeof b1.resolvedAt).toBe('string');
    expect(b1.pins.every((p: { status: string }) => p.status === 'resolved')).toBe(true);

    // Reopen #1 via paired device token
    const reopen1 = await deviceClient.request('/batches/reopen', { batchId: '#1' });
    expect(reopen1.status).toBe(200);
    expect(await reopen1.json()).toEqual({ ok: true, batchId: '#1', status: 'open' });

    current = await deviceClient.batches();
    b1 = current.find((b: { batchId: string }) => b.batchId === '#1');
    expect(b1.status).toBe('queued');
    expect(b1.resolvedAt).toBeUndefined();
    expect(b1.pins.every((p: { status: string }) => p.status === 'open')).toBe(true);

    // Resolve and reopen pinless desktop batch #3 too, then resolve both #1 and #3
    expect((await deviceClient.request('/batches/resolve', { batchId: '#3' })).status).toBe(200);
    expect((await deviceClient.batches()).find((b: { batchId: string }) => b.batchId === '#3').status).toBe('resolved');
    expect((await deviceClient.request('/batches/reopen', { batchId: '#3' })).status).toBe(200);
    expect((await deviceClient.batches()).find((b: { batchId: string }) => b.batchId === '#3').status).toBe('queued');

    expect((await deviceClient.request('/batches/resolve', { batchId: '1' })).status).toBe(200);
    expect((await deviceClient.request('/batches/resolve', { batchId: '#3' })).status).toBe(200);

    // Partially resolve 1 of 2 pins on #2 so #2 stays open - clear-resolved must NOT touch #2 or its shared PNG
    const firstPinOfBatch2 = batch2.pins[0].id;
    expect((await deviceClient.request('/pins/resolve', { pinIds: [firstPinOfBatch2] })).status).toBe(200);

    // Clear all resolved batches (#1 with 2 pins + #3 with 0 pins)
    const clearRes = await deviceClient.request('/batches/clear-resolved', {});
    expect(clearRes.status).toBe(200);
    expect(await clearRes.json()).toEqual({ ok: true, clearedBatches: 2, clearedPins: 2 });

    const remainingBatches = await deviceClient.batches();
    expect(remainingBatches.map((b: { batchId: string }) => b.batchId)).toEqual(['#2']);
    expect(remainingBatches[0].status).toBe('queued');
    expect(remainingBatches[0].hasThumbnail).toBe(true);
    expect(remainingBatches[0].pins.map((p: { status: string }) => p.status)).toEqual(['resolved', 'open']);

    for (const f of [...batch1Files, ...batch3Files]) {
      expect(existsSync(f)).toBe(false);
    }
    for (const f of batch2Files) {
      expect(existsSync(f)).toBe(true);
    }
    expect((await deviceClient.request('/batches/thumbnail?batchId=%231')).status).toBe(404);
    expect((await deviceClient.request('/batches/thumbnail?batchId=%232')).status).toBe(200);
  } finally {
    await admin.close();
    await browser.close();
    await daemon.stop();
    await site.close();
    await webhook.close();
    removeDirSafe(home);
  }
});

test('7-day automatic retention deletes expired resolved batches + PNGs, auto-archives >7-day stale open batches, respects FOVEO_RETENTION_DAYS=0, and avoids rewriting disk on idle polls', async () => {
  const home = makeTempDir('foveo-retention-');
  const storeDir = join(home, 'store');
  const port = await getFreePort();
  let daemon = await startBuiltDaemon({ homeDir: home, storeDir, port });
  const client = api(daemon, daemon.token);

  try {
    // Create 4 batches with real PNG files on disk:
    // #1: resolved 8 days ago -> should be deleted + PNG pruned
    // #2: created 10 days ago, resolved 2 days ago -> should stay resolved (uses resolvedAt ?? createdAt)
    // #3: open, created 9 days ago, never read -> should auto-archive to resolved with fresh resolvedAt (keeps PNG until next window)
    // #4: open, created 10 days ago, read 2 days ago -> should stay open 'read' (uses readAt ?? createdAt)
    await client.capture('Old Resolved Window', [{ number: 1, note: 'Expired resolved pin' }]);
    await client.capture('Recently Resolved Window', [{ number: 1, note: 'Freshly resolved pin' }]);
    await client.capture('Forgotten Open Window', [{ number: 1, note: 'Abandoned open pin' }]);
    await client.capture('Recently Read Open Window', [{ number: 1, note: 'Active open pin' }]);

    expect((await client.request('/batches/resolve', { batchId: '#1' })).status).toBe(200);
    expect((await client.request('/batches/resolve', { batchId: '#2' })).status).toBe(200);

    await daemon.stop();

    const DAY = 24 * 60 * 60 * 1000;
    const baseNow = Date.now();
    const tenDaysAgo = new Date(baseNow - 10 * DAY).toISOString();
    const nineDaysAgo = new Date(baseNow - 9 * DAY).toISOString();
    const eightDaysAgo = new Date(baseNow - 8 * DAY).toISOString();
    const twoDaysAgo = new Date(baseNow - 2 * DAY).toISOString();

    const storePath = join(storeDir, 'store.json');
    const capturesDir = join(storeDir, 'captures');
    const storeData = JSON.parse(readFileSync(storePath, 'utf8')) as {
      batches: Record<string, { createdAt: string; resolvedAt?: string; readAt?: string; readBy?: string }>;
      pins: Array<{ batchId?: string; createdAt: string; resolvedAt?: string }>;
      captures: Record<string, { batchId?: string; fileName: string }>;
    };

    const fileByBatch = (id: string) => {
      const rec = Object.values(storeData.captures).find((c) => c.batchId === id)!;
      return join(capturesDir, rec.fileName);
    };
    const file1 = fileByBatch('#1');
    const file2 = fileByBatch('#2');
    const file3 = fileByBatch('#3');
    const file4 = fileByBatch('#4');
    expect(readdirSync(capturesDir).filter((f) => f.endsWith('.png'))).toHaveLength(4);

    storeData.batches['#1'].createdAt = tenDaysAgo;
    storeData.batches['#1'].resolvedAt = eightDaysAgo;
    storeData.batches['#2'].createdAt = tenDaysAgo;
    storeData.batches['#2'].resolvedAt = twoDaysAgo;
    storeData.batches['#3'].createdAt = nineDaysAgo;
    storeData.batches['#4'].createdAt = tenDaysAgo;
    storeData.batches['#4'].readAt = twoDaysAgo;
    storeData.batches['#4'].readBy = 'Cursor';

    for (const pin of storeData.pins) {
      if (pin.batchId === '#1') {
        pin.createdAt = tenDaysAgo;
        pin.resolvedAt = eightDaysAgo;
      } else if (pin.batchId === '#2') {
        pin.createdAt = tenDaysAgo;
        pin.resolvedAt = twoDaysAgo;
      } else if (pin.batchId === '#3') {
        pin.createdAt = nineDaysAgo;
      } else if (pin.batchId === '#4') {
        pin.createdAt = tenDaysAgo;
      }
    }
    writeFileSync(storePath, JSON.stringify(storeData, null, 2));

    // Reading the version must not run retention, rewrite config or touch captures.
    const snapshot = () => [storeDir, storePath, join(storeDir, 'config.json'), capturesDir, file1, file2, file3, file4]
      .map(file => statSync(file, { bigint: true }).ctimeNs);
    const beforeVersion = snapshot();
    const env = { HOME: home, USERPROFILE: home, APPDATA: home, XDG_CONFIG_HOME: home,
      FOVEO_DIR: storeDir, FOVEO_PORT: String(port), FOVEO_RETENTION_DAYS: '7' };
    for (const flag of ['--version', '-V']) {
      const result = await runBuiltCli([flag], env, 5000);
      expect(result.code).toBe(0);
      expect(result.stderr).toBe('');
      expect(snapshot()).toEqual(beforeVersion);
    }

    // 1. With FOVEO_RETENTION_DAYS=0, auto-pruning is disabled
    daemon = await startBuiltDaemon({ homeDir: home, storeDir, port, retentionDays: 0 });
    const disabledBatches = await api(daemon, daemon.token).batches();
    expect(disabledBatches.map((b: { batchId: string }) => b.batchId)).toEqual(['#4', '#3', '#2', '#1']);
    expect(disabledBatches.find((b: { batchId: string }) => b.batchId === '#3').status).toBe('queued');
    expect(existsSync(file1)).toBe(true);
    await daemon.stop();

    // 2. Restart with default 7-day retention: #1 is deleted + PNG removed, #3 auto-archives to resolved, #2 and #4 remain as expected
    daemon = await startBuiltDaemon({ homeDir: home, storeDir, port });
    const liveClient = api(daemon, daemon.token);
    const afterPrune = await liveClient.batches();
    expect(afterPrune.map((b: { batchId: string }) => b.batchId)).toEqual(['#4', '#3', '#2']);

    const b4 = afterPrune.find((b: { batchId: string }) => b.batchId === '#4');
    const b3 = afterPrune.find((b: { batchId: string }) => b.batchId === '#3');
    const b2 = afterPrune.find((b: { batchId: string }) => b.batchId === '#2');

    expect(b4).toMatchObject({ batchId: '#4', status: 'read', readBy: 'Cursor', hasThumbnail: true });
    expect(b2).toMatchObject({ batchId: '#2', status: 'resolved', resolvedAt: twoDaysAgo, hasThumbnail: true });
    expect(b3).toMatchObject({
      batchId: '#3',
      status: 'resolved',
      hasThumbnail: true,
      pins: [{ id: expect.any(String), number: 1, note: 'Abandoned open pin', status: 'resolved' }],
    });
    expect(Date.parse(b3.resolvedAt)).toBeGreaterThanOrEqual(baseNow - 5_000);

    expect(existsSync(file1)).toBe(false);
    expect(existsSync(file2)).toBe(true);
    expect(existsSync(file3)).toBe(true);
    expect(existsSync(file4)).toBe(true);

    const health = await (await liveClient.request('/health')).json();
    expect(health.openBatchCount).toBe(1);
    expect(health.resolvedBatchCount).toBe(2);

    // 3. Repeated polling must not rewrite store.json when nothing changed
    const mtimeAfterPrune = statSync(storePath).mtimeMs;
    await new Promise((r) => setTimeout(r, 50));
    await liveClient.batches();
    await liveClient.request('/health');
    expect(statSync(storePath).mtimeMs).toBe(mtimeAfterPrune);

    // 4. After the next 7-day retention window elapses, auto-archived batch #3 ages out and its PNG is deleted too
    await daemon.stop();
    const { PinStore } = await import('../../packages/mcp/dist/index.js');
    const directStore = new PinStore(storeDir);
    const secondWindow = directStore.pruneExpiredBatches(7, Date.now() + 8 * DAY);
    expect(secondWindow.deletedBatches).toBe(2); // #2 and #3 both >7d post-resolvedAt
    expect(secondWindow.archivedBatches).toBe(1); // #4 now >7d post-readAt -> auto-archived
    expect(existsSync(file2)).toBe(false);
    expect(existsSync(file3)).toBe(false);
    expect(existsSync(file4)).toBe(true);
  } finally {
    await daemon.stop().catch(() => {});
    removeDirSafe(home);
  }
});
