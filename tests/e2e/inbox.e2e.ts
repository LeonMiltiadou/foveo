import { once } from 'node:events';
import { request as forward } from 'node:http';
import { createServer } from 'node:https';
import { readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { expect, test } from '@playwright/test';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import { preview } from 'vite';
import {
  type DaemonHandle, getFreePort, launchChromiumWithExtension, makeTempDir, removeDirSafe,
  runBuiltCli, startBuiltDaemon, MINIMAL_PNG_DATA_URL, testCertificate,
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
    expect((await request('/pair/create', {})).status).toBe(401);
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
    expect((await request('/pair/redeem', { code })).status).toBe(401);
    expect((await (await request('/devices')).json()).devices).toHaveLength(1);
    const siteUrl = site.resolvedUrls!.local[0];
    await browser.context.grantPermissions(['clipboard-read'], { origin: siteUrl });
    await page.goto(siteUrl);
    await page.locator('#install').screenshot({ path: test.info().outputPath('install.png') });
    const cdp = await browser.context.newCDPSession(page);
    await browser.serviceWorker.evaluate(() => chrome.action.openPopup());
    const popup = await inspectPopup(cdp, browser.extensionId);
    const states = () => popup.evaluate('Array.from(document.querySelectorAll(".receipt-status"), el => el.textContent)');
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
    await expect.poll(states).toEqual(['Read by Cursor']);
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
    await expect.poll(states).toEqual(['Queued', 'Read by Cursor', 'Resolved']);
    expect(await popup.evaluate('document.querySelector("#config").hidden')).toBe(true);
    expect(await popup.evaluate('document.querySelector("#settings-btn").hidden')).toBe(false);
    expect(await popup.evaluate('Array.from(document.querySelectorAll("#receipts > div"), row => row.querySelectorAll("button").length)'))
      .toEqual([1, 1, 0]);
    await popup.fits('inbox');
    expect(await popup.evaluate('getComputedStyle(document.querySelector("#toggle-btn")).backgroundColor'))
      .toBe('rgb(29, 29, 31)');
    await popup.evaluate('document.querySelector("#settings-btn").click()');
    expect(await popup.evaluate('document.querySelector("#main-view").hidden')).toBe(true);
    expect(await popup.evaluate('document.querySelector("#setup").open')).toBe(true);
    await popup.fits('editors');
    const [cursorLink, vscode] = await popup.evaluate('Array.from(document.querySelectorAll(".editors a"), a => a.href)');
    expect(await page.locator('.mac-setup a[href^="cursor:"]').getAttribute('href')).toBe(cursorLink);
    expect(await page.locator('.mac-setup a[href^="vscode:"]').getAttribute('href')).toBe(vscode);
    const relay = { command: '/Applications/Foveo.app/Contents/MacOS/Foveo', args: ['--mcp-stdio'] };
    expect(JSON.parse(atob(new URL(cursorLink).searchParams.get('config')!))).toEqual(relay);
    expect(JSON.parse(decodeURIComponent(vscode.split('?')[1]))).toEqual({ name: 'Foveo', type: 'stdio', ...relay });
    await popup.evaluate('document.querySelector("#back-btn").click()');
    expect(await popup.evaluate('document.querySelector("#main-view").hidden')).toBe(false);
    await popup.evaluate('document.querySelectorAll("#receipts button")[0].click()');
    await expect.poll(() => popup.evaluate('document.querySelectorAll("#receipts button")[0].textContent')).toBe('Copied');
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
      expect(await view.evaluate('getComputedStyle(document.documentElement).backgroundColor')).toBe('rgb(22, 22, 24)');
      expect(await view.evaluate('getComputedStyle(document.querySelector("#toggle-btn")).backgroundColor'))
        .toBe('rgb(245, 245, 247)');
      expect(await view.evaluate('Array.from(document.querySelectorAll("#receipts > div"), row => row.querySelectorAll("button").length)'))
        .toEqual([1, 1, 0]);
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

test('Chrome asks before pairing through a real HTTPS reverse proxy and keeps its URL prefix', async () => {
  const home = makeTempDir('foveo-proxy-');
  const { tls, fingerprint } = testCertificate(home);
  const browser = await launchChromiumWithExtension(join(home, 'profile'), 1, fingerprint);
  const daemon = await startBuiltDaemon({ homeDir: home, storeDir: join(home, 'store'), port: await getFreePort(),
    publicUrl: 'https://default.example.test' });
  const agent = await connect(daemon, 'Editor');
  const proxy = createServer(tls, (req, res) => {
    if (!req.url?.startsWith('/team/')) return res.writeHead(404).end();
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
    const target = 'https://127.0.0.1:' + port + '/team';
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
  } finally {
    await browser.close();
    proxy.close();
    await agent.close();
    await daemon.stop();
    removeDirSafe(home);
  }
});
