// Unified Connect journey E2E:
// - One Connect entry with independent Eyes (sending captures) and Hands (allowing control) grants
// - Partial failure preserves the working grant and retries only the failed leg
// - Independent revocation of Eyes vs Hands
// - Remote Eyes + Local Hands preservation and loopback-only enforcement (never silently pairs another machine)
// - Non-destructive version & address mismatch diagnostics
// - Instant harmless local /sample verification + truthful 4-state readiness (Configured, Agent, Browser, Sample)
import { spawnSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import { once } from 'node:events';
import path from 'node:path';
import { expect, test, type Page } from '@playwright/test';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import {
  EXTENSION_DIST_PATH, REPO_ROOT, getFreePort, launchChromiumWithExtension, makeTempDir, removeDirSafe, runBuiltCli, startBuiltDaemon,
  testCertificate, type DaemonHandle, type ExtensionBrowserHandle,
} from './helpers.js';
import { toolText } from './hands-helpers.js';

test.describe.configure({ mode: 'serial' });

const REMOTE_HOST = 'remote-eyes.example.test';

let home: string;
let localHub: DaemonHandle;
let remoteEyesHub: DaemonHandle;
let proxy: https.Server;
let remoteEyesUrl: string;
let browser: ExtensionBrowserHandle;
let mcp: Client;

const worker = () => browser.context.serviceWorkers()[0] ?? browser.serviceWorker;
const storage = async (key: string) => (await worker().evaluate((k) => chrome.storage.local.get(k), key))[key];
const pinsOn = async (hub: DaemonHandle) =>
  ((await (await fetch(`${hub.baseUrl}/pins?status=all`, { headers: { 'X-Foveo-Token': hub.token } })).json()) as { pins: unknown[] }).pins;
const browserExecutors = async (hub: DaemonHandle) => {
  const res = await fetch(`${hub.baseUrl}/v1/hands/status`, { headers: { Authorization: `Bearer ${hub.token}` } });
  return ((await res.json()) as { surfaces?: { browser?: { executors?: number } } }).surfaces?.browser?.executors ?? 0;
};

async function openPopup(): Promise<Page> {
  const popup = await browser.context.newPage();
  await popup.setViewportSize({ width: 340, height: 520 });
  await popup.goto(`chrome-extension://${browser.extensionId}/popup.html`, { waitUntil: 'domcontentloaded' });
  return popup;
}

function forwardTo(hub: DaemonHandle) {
  return (req: http.IncomingMessage, res: http.ServerResponse) => {
    const upstream = http.request(hub.baseUrl + req.url, {
      method: req.method,
      headers: { ...req.headers, host: `127.0.0.1:${hub.port}` },
    }, (reply) => {
      res.writeHead(reply.statusCode!, reply.headers);
      reply.pipe(res);
    });
    upstream.on('error', () => res.destroy());
    req.pipe(upstream);
  };
}

test.beforeAll(async () => {
  home = makeTempDir('foveo-unified-connect-');
  localHub = await startBuiltDaemon({ homeDir: home, storeDir: path.join(home, 'local'), port: await getFreePort() });
  remoteEyesHub = await startBuiltDaemon({ homeDir: home, storeDir: path.join(home, 'remote'), port: await getFreePort() });

  const { tls, fingerprint } = testCertificate(home);
  const proxyPort = await getFreePort();
  proxy = https.createServer(tls, forwardTo(remoteEyesHub));
  proxy.listen(proxyPort, '127.0.0.1');
  await once(proxy, 'listening');
  remoteEyesUrl = `https://${REMOTE_HOST}:${proxyPort}`;

  browser = await launchChromiumWithExtension(
    path.join(home, 'chrome'),
    1,
    fingerprint,
    false,
    [`--host-resolver-rules=MAP ${REMOTE_HOST} 127.0.0.1`],
  );
  mcp = new Client({ name: 'claude-code', version: '1.0' });
});

test.afterAll(async () => {
  await mcp?.close().catch(() => undefined);
  await browser?.close();
  proxy?.closeAllConnections();
  await new Promise((resolve) => (proxy ? proxy.close(resolve) : resolve(undefined)));
  for (const hub of [localHub, remoteEyesHub]) await hub?.stop();
  if (home) removeDirSafe(home);
});

test('fresh unified Connect pairs Eyes and Hands independently, verifies on /sample, and reports truthful 4-state readiness', async () => {
  // Mint unified local Connect link via CLI and via HTTP API.
  const cliLink = await runBuiltCli(['pair', '--connect', '--no-open', '--port', String(localHub.port)], {
    HOME: home, USERPROFILE: home, FOVEO_DIR: localHub.storeDir,
  });
  expect(cliLink.code, cliLink.stderr).toBe(0);
  const pairUrl = cliLink.stdout.match(/http:\/\/127\.0\.0\.1:\d+\/pair\?mode=connect#eyes=[a-f0-9]{32}&hands=[a-f0-9]{32}/)?.[0];
  expect(pairUrl).toBeTruthy();

  // Open unified Connect link in Chromium.
  const connectPage = await browser.context.newPage();
  await connectPage.setViewportSize({ width: 520, height: 640 });
  await connectPage.goto(pairUrl!);
  await expect(connectPage.locator('#fvo-pair-root')).toHaveAttribute('data-mode', 'connect');
  await expect(connectPage.locator('#fvo-pair-root')).toHaveAttribute('data-state', 'paired', { timeout: 15_000 });
  await expect(connectPage.locator('#fvo-pair-title')).toHaveText('Connected.');
  await expect(connectPage.locator('#fvo-leg-eyes')).toHaveAttribute('data-leg', 'ok');
  await expect(connectPage.locator('#fvo-leg-hands')).toHaveAttribute('data-leg', 'ok');
  await expect(connectPage.locator('#fvo-pair-sample')).toBeVisible();
  // Both one-use nonces stripped from the URL bar immediately.
  expect(connectPage.url()).toBe(`${localHub.baseUrl}/pair`);
  await connectPage.screenshot({ path: test.info().outputPath('connect-both-paired.png'), animations: 'disabled' });

  // Verify two distinct, non-universal credentials were saved.
  const eyes = await storage('foveoSettings');
  const hands = await storage('foveoHands');
  expect(eyes.serverUrl).toBe(localHub.baseUrl);
  expect(eyes.token).toMatch(/^[a-f0-9]{64}$/);
  expect(hands.enabled).toBe(true);
  expect(hands.serverUrl).toBe(localHub.baseUrl);
  expect(hands.token).toMatch(/^fvh_[a-f0-9]{64}$/);
  expect(eyes.token).not.toBe(hands.token);
  await expect.poll(() => browserExecutors(localHub), { timeout: 15_000 }).toBe(1);

  // Check truthful 4-state readiness BEFORE an agent connects: Configured + Browser are ok, Agent + Sample are NOT yet ok!
  const popup = await openPopup();
  await expect(popup.locator('#status-badge')).toHaveText('Hub ready');
  await popup.locator('#settings-btn').click();
  await expect(popup.locator('#state-configured')).toHaveClass(/is-ok/);
  await expect(popup.locator('#state-browser')).toHaveClass(/is-ok/);
  await expect(popup.locator('#state-agent')).not.toHaveClass(/is-ok/);
  await expect(popup.locator('#state-sample')).not.toHaveClass(/is-passed/);
  await popup.screenshot({ path: test.info().outputPath('popup-connect-before-agent.png') });

  // Now connect a real MCP agent (claude-code): Agent readiness flips true truthfully!
  await mcp.connect(new StreamableHTTPClientTransport(new URL(`${localHub.baseUrl}/mcp`), {
    requestInit: { headers: { Authorization: `Bearer ${localHub.token}` } },
  }));
  await expect.poll(async () => {
    await popup.evaluate(() => chrome.runtime.sendMessage({ type: 'BRIDGE_HEALTH' }));
    return popup.locator('#state-agent').getAttribute('class');
  }, { timeout: 10_000 }).toContain('is-ok');

  // Click "Test sample" in the popup: opens harmless /sample page and marks Sample passed!
  const [sampleTab] = await Promise.all([
    browser.context.waitForEvent('page'),
    popup.locator('#sample-btn').click(),
  ]);
  await sampleTab.waitForLoadState('load');
  expect(sampleTab.url()).toBe(`${localHub.baseUrl}/sample`);
  await expect(sampleTab.locator('h1')).toHaveText('Foveo Sample Form');
  await expect(popup.locator('#state-sample')).toHaveClass(/is-passed/, { timeout: 10_000 });
  // Verify the 4 readiness pills and Test button do not overlap in the 340px popup.
  const noOverlap = await popup.evaluate(() => {
    const samplePill = document.getElementById('state-sample')!.getBoundingClientRect();
    const testBtn = document.getElementById('sample-btn')!.getBoundingClientRect();
    return samplePill.right <= testBtn.left + 0.5 && testBtn.right <= window.innerWidth;
  });
  expect(noOverlap).toBe(true);
  await popup.screenshot({ path: test.info().outputPath('popup-connect-all-ready.png'), animations: 'disabled' });

  // Prove Hands works live on the harmless /sample form without touching real tabs.
  await sampleTab.bringToFront();
  const lookOut = toolText(await mcp.callTool({ name: 'hands_look', arguments: {} }, undefined, { timeout: 30_000 }) as never);
  expect(lookOut).toContain('textbox "Full name"');
  expect(lookOut).toContain('button "Save sample"');

  // Verify `foveo status --json` truthfully reflects Hub, connected agent, and browser executor.
  const statusRes = await runBuiltCli(['status', '--json', '--port', String(localHub.port)], {
    HOME: home, USERPROFILE: home, FOVEO_DIR: localHub.storeDir,
  });
  expect(statusRes.code, statusRes.stderr).toBe(0);
  const statusJson = JSON.parse(statusRes.stdout);
  expect(statusJson.hub.running).toBe(true);
  expect(statusJson.hub.version).toBeTruthy();
  expect(statusJson.connectedAgents).toContain('claude-code');
  expect(statusJson.hands.enabled).toBe(true);
  expect(statusJson.hands.browserConnected).toBe(true);
  expect(statusJson.readiness.agentConnected).toBe(true);
  expect(statusJson.readiness.browserConnected).toBe(true);

  await sampleTab.close();
  await connectPage.close();
  await popup.close();
});

test('partial Connect failure keeps the working grant and allows retrying only the failed leg', async () => {
  // 1. Valid Eyes nonce + expired/invalid Hands nonce -> Eyes succeeds and stays saved, Hands fails cleanly.
  const eyesCreated = await (await fetch(`${localHub.baseUrl}/pair/create`, {
    method: 'POST',
    headers: { 'X-Foveo-Token': localHub.token, 'Content-Type': 'application/json' },
    body: JSON.stringify({ browser: true }),
  })).json() as { nonce: string };
  const badHandsNonce = randomBytes(16).toString('hex');

  const partial1 = await browser.context.newPage();
  await partial1.setViewportSize({ width: 520, height: 640 });
  await partial1.goto(`${localHub.baseUrl}/pair?mode=connect#eyes=${eyesCreated.nonce}&hands=${badHandsNonce}`);
  await expect(partial1.locator('#fvo-pair-root')).toHaveAttribute('data-state', 'partial', { timeout: 15_000 });
  await expect(partial1.locator('#fvo-pair-title')).toHaveText('Eyes paired; Hands needs retry');
  await expect(partial1.locator('#fvo-leg-eyes')).toHaveAttribute('data-leg', 'ok');
  await expect(partial1.locator('#fvo-leg-hands')).toHaveAttribute('data-leg', 'error');
  // Retry command points ONLY at the failed Hands leg so the working Eyes grant is never overwritten.
  await expect(partial1.locator('.retry code')).toContainText('pair --hands --no-open');
  await partial1.screenshot({ path: test.info().outputPath('connect-partial-hands-failed.png'), animations: 'disabled' });
  const savedEyes = await storage('foveoSettings');
  expect(savedEyes.serverUrl).toBe(localHub.baseUrl);
  expect(savedEyes.token).toMatch(/^[a-f0-9]{64}$/);
  await partial1.close();

  // Retry ONLY the failed Hands leg -> Eyes token stays byte-for-byte identical!
  const retryHands = await (await fetch(`${localHub.baseUrl}/pair/create`, {
    method: 'POST',
    headers: { 'X-Foveo-Token': localHub.token, 'Content-Type': 'application/json' },
    body: JSON.stringify({ mode: 'hands' }),
  })).json() as { pairUrl: string };
  const handsPage = await browser.context.newPage();
  await handsPage.goto(retryHands.pairUrl);
  await expect(handsPage.locator('#fvo-pair-title')).toHaveText('Chrome Hands connected.');
  await handsPage.close();
  expect((await storage('foveoSettings')).token).toBe(savedEyes.token);

  // 2. Expired/invalid Eyes nonce + valid Hands nonce -> Hands succeeds and stays saved, Eyes fails cleanly.
  const badEyesNonce = randomBytes(16).toString('hex');
  const handsCreated = await (await fetch(`${localHub.baseUrl}/pair/create`, {
    method: 'POST',
    headers: { 'X-Foveo-Token': localHub.token, 'Content-Type': 'application/json' },
    body: JSON.stringify({ mode: 'hands' }),
  })).json() as { nonce: string };

  const partial2 = await browser.context.newPage();
  await partial2.goto(`${localHub.baseUrl}/pair?mode=connect#eyes=${badEyesNonce}&hands=${handsCreated.nonce}`);
  await expect(partial2.locator('#fvo-pair-root')).toHaveAttribute('data-state', 'partial', { timeout: 15_000 });
  await expect(partial2.locator('#fvo-pair-title')).toHaveText('Hands connected; Eyes needs retry');
  await expect(partial2.locator('#fvo-leg-eyes')).toHaveAttribute('data-leg', 'error');
  await expect(partial2.locator('#fvo-leg-hands')).toHaveAttribute('data-leg', 'ok');
  await expect(partial2.locator('.retry code')).not.toContainText('--hands');
  await expect(partial2.locator('.retry code')).toContainText('pair --no-open');
  const savedHands = await storage('foveoHands');
  expect(savedHands.enabled).toBe(true);
  expect(savedHands.token).toMatch(/^fvh_[a-f0-9]{64}$/);
  // Previous working Eyes token was NOT wiped by the failed Eyes attempt!
  expect((await storage('foveoSettings')).token).toBe(savedEyes.token);
  await partial2.close();
});

test('independent revocation: disconnecting Eyes keeps Hands alive, and disabling Hands keeps Eyes alive', async () => {
  // Disconnect Eyes in popup -> Hands stays connected and still answers hands_look.
  const popup = await openPopup();
  await popup.locator('#settings-btn').click();
  await popup.locator('#disconnect-btn').click();
  await expect(popup.locator('#disconnect-btn')).toHaveText('Disconnect?');
  await popup.locator('#disconnect-btn').click();
  await expect(popup.locator('#status-badge')).toHaveText('Not connected');
  expect((await storage('foveoSettings')).token).toBe('');
  expect((await storage('foveoHands')).enabled).toBe(true);
  expect(await browserExecutors(localHub)).toBe(1);

  // Hands-only grant (Eyes disconnected) can still pass sample verification cleanly!
  await worker().evaluate(() => chrome.storage.local.remove('foveoSamplePassed'));
  await popup.evaluate(() => chrome.runtime.sendMessage({ type: 'BRIDGE_HEALTH' }));
  await expect(popup.locator('#state-sample')).not.toHaveClass(/is-passed/);
  const [handsOnlySample] = await Promise.all([
    browser.context.waitForEvent('page'),
    popup.locator('#sample-btn').click(),
  ]);
  await handsOnlySample.waitForLoadState('load');
  expect(handsOnlySample.url()).toBe(`${localHub.baseUrl}/sample`);
  await expect(popup.locator('#state-sample')).toHaveClass(/is-passed/, { timeout: 10_000 });
  await handsOnlySample.close();

  // Pair Eyes to the REMOTE HTTPS Hub while Hands stays on localHub!
  const remotePair = await (await fetch(`${remoteEyesHub.baseUrl}/pair/create`, {
    method: 'POST',
    headers: { 'X-Foveo-Token': remoteEyesHub.token, 'Content-Type': 'application/json' },
    body: JSON.stringify({ browser: true }),
  })).json() as { nonce: string };
  const remoteTab = await browser.context.newPage();
  remoteTab.on('dialog', (dialog) => void dialog.accept());
  await remoteTab.goto(`${remoteEyesUrl}/pair#${remotePair.nonce}`);
  await expect(remoteTab.locator('#fvo-pair-title')).toHaveText('Paired.');
  await remoteTab.close();

  // Remote mode=connect MUST be refused and NEVER pair or touch either credential!
  const beforeEyes = await storage('foveoSettings');
  const beforeHands = await storage('foveoHands');
  const bogusRemoteConnect = await browser.context.newPage();
  await bogusRemoteConnect.goto(
    `${remoteEyesUrl}/pair?mode=connect#eyes=${randomBytes(16).toString('hex')}&hands=${randomBytes(16).toString('hex')}`,
  );
  await expect(bogusRemoteConnect.locator('#fvo-pair-root')).toHaveAttribute('data-state', 'error');
  await expect(bogusRemoteConnect.locator('#fvo-pair-message')).toContainText('only on this computer');
  await bogusRemoteConnect.close();
  expect(await storage('foveoSettings')).toEqual(beforeEyes);
  expect(await storage('foveoHands')).toEqual(beforeHands);

  // Turn OFF Hands -> remote Eyes stays connected and still delivers pins to remoteEyesHub!
  await popup.bringToFront();
  await expect(popup.locator('#status-badge')).toHaveText('Hub ready');
  await popup.locator('#hands .switch').click();
  await expect(popup.locator('#hands-switch')).not.toBeChecked();
  await expect.poll(() => browserExecutors(localHub), { timeout: 10_000 }).toBe(0);
  expect((await storage('foveoSettings')).serverUrl).toBe(remoteEyesUrl);
  expect((await storage('foveoSettings')).token).toBe(beforeEyes.token);

  // Send a pin on the harmless sample page -> lands ONLY on remoteEyesHub!
  const samplePage = await browser.context.newPage();
  await samplePage.goto(`${localHub.baseUrl}/sample`, { waitUntil: 'load' });
  await samplePage.bringToFront();
  await popup.evaluate(() => chrome.runtime.sendMessage({ type: 'TOGGLE_ACTIVE_TAB' }));
  await expect(samplePage.locator('#foveo-root .fvo-dock')).toBeVisible();
  await samplePage.locator('#sample-save').click();
  await samplePage.getByRole('textbox', { name: 'Pin note' }).fill('Check remote Eyes after revoking Hands');
  await samplePage.getByRole('textbox', { name: 'Pin note' }).press('Enter');
  await samplePage.locator('#foveo-root .fvo-send-btn').click();
  await expect(samplePage.locator('#foveo-root .fvo-send-btn')).toHaveText('Sent');
  expect(await pinsOn(remoteEyesHub)).toHaveLength(1);
  expect(await pinsOn(localHub)).toHaveLength(0);

  await samplePage.close();
  await popup.close();
});

test('version mismatch and unauthorized diagnostics are non-destructive and explain exact Hub address', async () => {
  // Stand up a local proxy that reports a mismatched major.minor version on /health while forwarding everything else.
  let healthMode: 'mismatch' | 'unauthorized' = 'mismatch';
  const diagServer = http.createServer((req, res) => {
    if (req.url === '/health') {
      if (healthMode === 'unauthorized') {
        res.writeHead(401, { 'Content-Type': 'application/json' }).end(JSON.stringify({ ok: false, error: 'Unauthorized' }));
        return;
      }
      res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({
        ok: true,
        service: 'foveo',
        version: '9.9.0',
        connectedClients: [],
        openCount: 0,
        resolvedCount: 0,
      }));
      return;
    }
    forwardTo(localHub)(req, res);
  });
  const diagPort = await getFreePort();
  diagServer.listen(diagPort, '127.0.0.1');
  await once(diagServer, 'listening');
  const diagUrl = `http://127.0.0.1:${diagPort}`;

  try {
    const created = await (await fetch(`${localHub.baseUrl}/pair/create`, {
      method: 'POST',
      headers: { 'X-Foveo-Token': localHub.token, 'Content-Type': 'application/json' },
      body: JSON.stringify({ browser: true }),
    })).json() as { nonce: string };
    const pairTab = await browser.context.newPage();
    await pairTab.goto(`${diagUrl}/pair#${created.nonce}`);
    await expect(pairTab.locator('#fvo-pair-title')).toHaveText('Paired.');
    await pairTab.close();

    const popup = await openPopup();
    await expect(popup.locator('#status-badge')).toHaveText('Hub ready');
    await popup.locator('#settings-btn').click();
    // Version mismatch surfaces clearly WITHOUT wiping working Eyes pairing!
    await expect(popup.locator('#connect-diag')).toBeVisible();
    await expect(popup.locator('#connect-diag')).toContainText('Version mismatch');
    await expect(popup.locator('#connect-diag')).toContainText('v9.9.0');
    await expect(popup.locator('#current-sub')).toContainText(`127.0.0.1:${diagPort}`);
    await popup.screenshot({ path: test.info().outputPath('popup-version-mismatch.png') });
    expect((await storage('foveoSettings')).token).toMatch(/^[a-f0-9]{64}$/);

    // On 401 unauthorized, the popup keeps the configured Hub address visible and gives clear recovery guidance.
    healthMode = 'unauthorized';
    await popup.evaluate(() => chrome.runtime.sendMessage({ type: 'BRIDGE_HEALTH' }));
    await expect(popup.locator('#status-badge')).toHaveText('Pair again', { timeout: 8000 });
    await expect(popup.locator('#current')).toBeVisible();
    await expect(popup.locator('#current-sub')).toContainText(`127.0.0.1:${diagPort}`);
    await expect(popup.locator('#connect-diag')).toContainText('Hands stays separate');
    await popup.screenshot({ path: test.info().outputPath('popup-unauthorized-recovery.png') });

    await popup.close();
  } finally {
    diagServer.closeAllConnections();
    await new Promise((resolve) => diagServer.close(resolve));
  }
});

test('service worker restart auto-resumes Hands and in-place extension rebuild keeps dist/ intact', async () => {
  test.setTimeout(90_000);
  // Re-connect Hands cleanly via mode=hands link.
  const minted = await (await fetch(`${localHub.baseUrl}/pair/create`, {
    method: 'POST',
    headers: { 'X-Foveo-Token': localHub.token, 'Content-Type': 'application/json' },
    body: '{"mode":"hands"}',
  })).json() as { pairUrl: string };
  const page = await browser.context.newPage();
  await page.goto(minted.pairUrl);
  await expect(page.locator('#fvo-pair-title')).toHaveText('Chrome Hands connected.');
  await expect.poll(() => browserExecutors(localHub), { timeout: 15_000 }).toBe(1);

  // Terminate the extension service worker and verify a fresh worker auto-resumes Hands.
  const old = worker();
  const cdp = await browser.context.newCDPSession(page);
  const workers = async () => (await cdp.send('Target.getTargets')).targetInfos
    .filter((t) => t.type === 'service_worker' && t.url.startsWith(`chrome-extension://${browser.extensionId}/`));
  const [target] = await workers();
  await cdp.send('Target.closeTarget', { targetId: target.targetId });
  await expect.poll(() => old.evaluate(() => 1).catch(() => 0), { timeout: 15_000 }).toBe(0);

  const other = await browser.context.newPage();
  await other.goto(`${localHub.baseUrl}/sample`, { waitUntil: 'load' });
  await page.bringToFront();
  await expect.poll(async () => (await workers()).length, { timeout: 15_000 }).toBe(1);
  await expect.poll(() => browserExecutors(localHub), { timeout: 20_000 }).toBe(1);
  await other.close();

  // Rebuilding extension dist/ updates in place (same inode) and removes stale files.
  const beforeInode = fs.statSync(EXTENSION_DIST_PATH).ino;
  fs.writeFileSync(path.join(EXTENSION_DIST_PATH, 'stale-from-old-build.js'), '// stale');
  const build = spawnSync('npm', ['run', 'build', '--workspace', 'packages/extension'], { cwd: REPO_ROOT, encoding: 'utf8', timeout: 120_000 });
  expect(build.status, `${build.stdout}\n${build.stderr}`).toBe(0);
  expect(fs.statSync(EXTENSION_DIST_PATH).ino).toBe(beforeInode);
  expect(fs.existsSync(path.join(EXTENSION_DIST_PATH, 'stale-from-old-build.js'))).toBe(false);
  await page.close();
});
