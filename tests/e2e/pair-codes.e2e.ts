import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { expect, test } from '@playwright/test';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import {
  type DaemonHandle, MCP_CLI_PATH, MINIMAL_PNG_DATA_URL, getFreePort, launchChromiumWithExtension, makeTempDir, removeDirSafe,
  runBuiltCli, startBuiltDaemon, startSampleAppServer,
} from './helpers.js';
import { inspectPopup } from './toolbar.js';

async function pair(home: string, daemon: DaemonHandle, target: string) {
  const result = await runBuiltCli(['pair', '--port', String(daemon.port), '--url', target, '--no-open'], {
    HOME: home, USERPROFILE: home, FOVEO_DIR: daemon.storeDir,
  });
  expect(result.code).toBe(0);
  expect((result.stdout + result.stderr).includes(daemon.token)).toBe(false);
  const code = result.stdout.match(/Code +([A-HJ-NP-Z2-9]{3}-[A-HJ-NP-Z2-9]{3}) +valid 5 min\n/)?.[1];
  expect(Boolean(code)).toBe(true);
  expect(result.stdout.includes(`foveo://pair?url=${encodeURIComponent(target)}&code=${code}\n`)).toBe(true);
  const nonce = result.stdout.match(/\/pair#([a-f0-9]{32})/)?.[1];
  expect(Boolean(nonce)).toBe(true);
  return { code: code!, nonce: nonce! };
}

test('pair validates the target and serves a local Mac link without a daemon', async () => {
  const home = makeTempDir('fvo-temporary-');
  const port = String(await getFreePort());
  const env = { HOME: home, USERPROFILE: home, FOVEO_DIR: join(home, 'store'), FOVEO_PORT: port };
  const args = ['pair', '--no-open'];
  try {
    for (const url of [
      'http://bridge.example.test', 'https://bridge.example.test/?secret=private',
      'http://localhost:0', 'http://[::1]:8080',
    ]) {
      const invalid = await runBuiltCli([...args, '--url', url], env);
      expect(invalid.code).toBe(1);
      expect(invalid.stdout).toBe('');
    }
    const cli = spawn(process.execPath, [MCP_CLI_PATH, ...args], { env });
    const exited = once(cli, 'exit');
    try {
      let output = '';
      cli.stdout.on('data', chunk => { output += chunk; });
      const link = () => output.match(/foveo:\/\/pair\?[^\s]+/)?.[0];
      await expect.poll(() => Boolean(link())).toBe(true);
      const params = new URL(link()!).searchParams;
      const base = `http://127.0.0.1:${port}`;
      expect(params.get('url')).toBe(base);
      const res = await fetch(base + '/pair/redeem', {
        method: 'POST', body: JSON.stringify({ code: params.get('code') }),
      });
      expect(res.status).toBe(200);
      expect((await exited)[0]).toBe(0);
    } finally {
      if (cli.exitCode === null) {
        cli.kill('SIGTERM');
        await exited;
      }
    }
  } finally {
    removeDirSafe(home);
  }
});

test('live daemon issues private Mac links, accepts native codes once and limits failures', async () => {
  const home = makeTempDir('fvo-code-');
  const daemon = await startBuiltDaemon({ homeDir: home, storeDir: join(home, 'store'), port: await getFreePort() });
  const post = (path: string, body: object, headers: Record<string, string> = {}) =>
    fetch(daemon.baseUrl + path, { method: 'POST', headers, body: JSON.stringify(body) });
  const auth = { Authorization: `Bearer ${daemon.token}` };
  try {
    expect((await post('/pair/code', {})).status).toBe(401);
    const mint = await post('/pair/code', { ttlMs: 1 }, auth);
    expect(mint.status).toBe(200);
    const short = await mint.json();
    expect(short.expiresInMs).toBe(30_000);
    expect(short.expiresAt).toBeGreaterThan(Date.now());
    const long = await (await post('/pair/code', { ttlMs: 700_000 }, auth)).json();
    expect(long.expiresInMs).toBe(600_000);
    expect((await post('/pair/redeem', { code: short.code }, { Origin: 'moz-extension://example' })).status).toBe(200);
    expect((await post('/pair/redeem', { code: long.code }, { Origin: daemon.baseUrl })).status).toBe(200);

    const { code, nonce } = await pair(home, daemon, 'https://bridge.example.test/team');
    expect((await post('/pair/redeem', { nonce })).status).toBe(403);
    expect((await post('/pair/redeem', { code }, { Origin: 'https://example.test' })).status).toBe(403);
    const native = await post('/pair/redeem', { code: code.toLowerCase().replace('-', ' ') });
    expect(native.status).toBe(200);
    expect((await native.json()).token === daemon.token).toBe(true);
    expect((await post('/pair/redeem', { code })).status).toBe(401);
    // The replay counts as the first failure. Both bridges report the limit on the fifth.
    for (let i = 0; i < 3; i++) {
      expect((await post('/pair/redeem', { code: 'AAAAAA' })).status).toBe(401);
    }
    const limited = await post('/pair/redeem', { code: 'BBBBBB' });
    expect(limited.status).toBe(429);
    expect((await limited.json()).error).toBe('rate_limited');
    const fresh = await (await post('/pair/code', {}, auth)).json();
    expect(fresh.expiresInMs).toBe(300_000);
    expect((await post('/pair/redeem', { code: fresh.code })).status).toBe(429);
    expect((await post('/pair/redeem', { nonce }, { Origin: daemon.baseUrl })).status).toBe(200);
  } finally {
    await daemon.stop();
    removeDirSafe(home);
  }
});

test('pair in the Chrome toolbar with a short code, reconnect and resolve a real batch', async () => {
  const home = makeTempDir('fvo-code-popup-');
  const options = { homeDir: home, storeDir: join(home, 'store'), port: await getFreePort() };
  const app = await startSampleAppServer();
  const browser = await launchChromiumWithExtension(join(home, 'profile'));
  let daemon = await startBuiltDaemon(options);
  const reader = new Client({ name: 'reader', version: '1' });
  const resolver = new Client({ name: 'resolver', version: '1' });
  try {
    // The URL the user enters can differ from the bridge's internal address.
    const target = `http://localhost:${daemon.port}`;
    const { code } = await pair(home, daemon, target);
    const { context, extensionId, serviceWorker } = browser;
    await context.grantPermissions(['clipboard-write'], { origin: new URL(app.url).origin });
    const page = await context.newPage();
    await page.goto(app.url);
    const cdp = await context.newCDPSession(page);
    await serviceWorker.evaluate(() => chrome.action.openPopup());
    const popup = await inspectPopup(cdp, extensionId);
    const status = () => popup.evaluate('document.querySelector("#status-badge").textContent');
    await expect.poll(status).toBe('Not connected');
    await popup.evaluate(`document.querySelector('#connect-link').click();
      document.querySelector('#connection summary').click();
      document.querySelector('#server-url').value = ${JSON.stringify(target)};`);
    expect(await popup.evaluate('document.querySelector("#token-input").offsetHeight')).toBe(0);
    expect(await popup.evaluate('document.querySelector("#save-btn").textContent')).toBe('Pair & connect');
    await popup.fits('enter-code');
    expect(await popup.evaluate('document.querySelector(".code-help").href')).toContain('#pair-another-device');
    const submit = (value: string) => popup.evaluate(`document.querySelector('#code-input').value = ${JSON.stringify(value)};
      document.querySelector('#save-btn').click();`);
    await submit(code === 'AAA-AAA' ? 'BBBBBB' : 'AAAAAA');
    await expect.poll(() => popup.evaluate('document.querySelector("#save-feedback").textContent')).toContain('Invalid');
    expect(await status()).toBe('Not connected');
    await submit(code.toLowerCase().replace('-', ''));
    await expect.poll(status).toBe('Hub ready');
    expect(await popup.evaluate('document.querySelector("#server-url").value')).toBe(target);
    expect(await popup.evaluate('!document.querySelector("#code-input").value')).toBe(true);
    await popup.fits('code-connected');
    await popup.evaluate('document.querySelector("#back-btn").click()');
    expect(await daemon.stop()).toBe(0);
    await expect.poll(status).toBe('Hub offline');
    await popup.fits('code-waiting');
    daemon = await startBuiltDaemon(options);
    await expect.poll(status).toBe('Hub ready');
    await popup.evaluate('document.querySelector("#toggle-btn").click()');
    await expect(page.locator('.fvo-dock[data-bridge="connected"]')).toBeVisible();
    await page.locator('#upgrade-btn').click();
    const note = page.getByRole('textbox', { name: 'Pin note' });
    await note.fill('Align the upgrade button');
    await note.press('Enter');
    await page.locator('.fvo-send-btn').click();
    await expect(page.locator('.fvo-toast')).toContainText('Sent #1');
    await expect(page.locator('.fvo-dock')).toBeHidden();

    const mcp = new URL(daemon.baseUrl + '/mcp');
    await reader.connect(new StreamableHTTPClientTransport(mcp, {
      requestInit: { headers: { Authorization: `Bearer ${daemon.token}` } },
    }));
    await resolver.connect(new StreamableHTTPClientTransport(mcp, {
      requestInit: { headers: { 'X-Foveo-Token': daemon.token } },
    }));
    const pins = await reader.callTool({ name: 'get_pins', arguments: { batchId: '#1', includeScreenshot: true } });
    const [report, image] = pins.content as [{ text: string }, { mimeType: string; data: string }];
    expect(report.text).toContain('#upgrade-btn');
    expect(report.text).toContain('Align the upgrade button');
    expect(image.mimeType).toBe('image/png');
    writeFileSync(test.info().outputPath('code-batch.png'), Buffer.from(image.data, 'base64'));
    await resolver.callTool({ name: 'resolve_pins', arguments: { batchId: '#1', resolution: 'Aligned' } });
    await serviceWorker.evaluate(() => chrome.action.openPopup());
    const resolvedPopup = await inspectPopup(cdp, extensionId);
    await expect.poll(() => resolvedPopup.evaluate('document.querySelector(".receipt-status")?.textContent')).toMatch(/^Resolved/);
    const health = await fetch(daemon.baseUrl + '/health', { headers: { 'X-Foveo-Token': daemon.token } });
    expect((await health.json()).resolvedCount).toBe(1);
  } finally {
    await Promise.all([reader.close(), resolver.close()]);
    await browser.close();
    await daemon.stop();
    await app.close();
    removeDirSafe(home);
  }
});

test('paired remote device mints a 5-minute scoped browser invite pointing at publicUrl', async () => {
  const home = makeTempDir('fvo-remote-pair-');
  const publicUrl = 'https://example-hub.ts.net:8448';
  const daemon = await startBuiltDaemon({
    homeDir: home,
    storeDir: join(home, 'store'),
    port: await getFreePort(),
    publicUrl,
  });
  const admin = new Client({ name: 'admin', version: '1' });
  try {
    await admin.connect(new StreamableHTTPClientTransport(new URL(daemon.baseUrl + '/mcp'), {
      requestInit: { headers: { 'X-Foveo-Token': daemon.token } },
    }));
    const invite = await admin.callTool({ name: 'pair_device', arguments: { label: 'Remote Mac' } });
    const text = (invite.content as Array<{ text?: string }>)[0]?.text ?? '';
    const code = text.match(/([A-HJ-NP-Z2-9]{3}-[A-HJ-NP-Z2-9]{3})/)?.[1];
    expect(Boolean(code)).toBe(true);

    const macRedeem = await fetch(daemon.baseUrl + '/pair/redeem', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ code }),
    });
    expect(macRedeem.status).toBe(200);
    const { token: macToken } = (await macRedeem.json()) as { ok: boolean; token: string };
    expect(macToken).toBeTruthy();
    expect(macToken).not.toBe(daemon.token);

    // Paired remote device calls POST /pair/create with ONLY its scoped device token
    const createRes = await fetch(daemon.baseUrl + '/pair/create', {
      method: 'POST',
      headers: { 'X-Foveo-Token': macToken, 'Content-Type': 'application/json' },
      body: '{}',
    });
    expect(createRes.status).toBe(201);
    const created = (await createRes.json()) as {
      ok: boolean;
      nonce: string;
      pairUrl: string;
      expiresInMs: number;
    };
    expect(created.ok).toBe(true);
    expect(created.nonce).toMatch(/^[a-f0-9]{32}$/);
    expect(created.pairUrl).toBe(`${publicUrl}/pair#${created.nonce}`);
    expect(created.expiresInMs).toBe(300_000);

    // GET /pair renders publicUrl in #fvo-pair-meta while keeping the retry command on the local listener port
    const pairPageRes = await fetch(daemon.baseUrl + '/pair');
    expect(pairPageRes.status).toBe(200);
    const pairHtml = await pairPageRes.text();
    expect(pairHtml).toContain(`<span id="fvo-pair-meta">${publicUrl}</span>`);
    expect(pairHtml).toContain(`--port ${daemon.port}`);
    expect(pairHtml).not.toContain('--port 8448');

    // Redeeming the browser invite returns publicUrl and a scoped device token (never admin token)
    const redeemRes = await fetch(daemon.baseUrl + '/pair/redeem', {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        Origin: 'chrome-extension://example',
      },
      body: JSON.stringify({ nonce: created.nonce }),
    });
    expect(redeemRes.status).toBe(200);
    const redeemed = (await redeemRes.json()) as { ok: boolean; token: string; bridgeUrl: string };
    expect(redeemed.ok).toBe(true);
    expect(redeemed.bridgeUrl).toBe(publicUrl);
    expect(redeemed.token).toBeTruthy();
    expect(redeemed.token).not.toBe(daemon.token);
    expect(redeemed.token).not.toBe(macToken);

    // Nonce is single-use
    const replayRes = await fetch(daemon.baseUrl + '/pair/redeem', {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        Origin: 'chrome-extension://example',
      },
      body: JSON.stringify({ nonce: created.nonce }),
    });
    expect(replayRes.status).toBe(401);

    // Returned browser token works on device routes (/health, /captures) and is rejected on admin-only routes
    const browserHeaders = { 'X-Foveo-Token': redeemed.token, 'Content-Type': 'application/json' };
    expect((await fetch(daemon.baseUrl + '/health', { headers: browserHeaders })).status).toBe(200);
    const captureRes = await fetch(daemon.baseUrl + '/captures', {
      method: 'POST',
      headers: browserHeaders,
      body: JSON.stringify({
        source: 'desktop',
        appName: 'Browser',
        windowTitle: 'Test',
        captures: [{ screenshotDataUrl: MINIMAL_PNG_DATA_URL }],
        pins: [],
      }),
    });
    expect(captureRes.status).toBe(201);
    expect((await fetch(daemon.baseUrl + '/devices', { headers: browserHeaders })).status).toBe(401);
    expect((await fetch(daemon.baseUrl + '/pair/code', {
      method: 'POST',
      headers: browserHeaders,
      body: '{}',
    })).status).toBe(401);
  } finally {
    await admin.close();
    await daemon.stop();
    removeDirSafe(home);
  }
});
