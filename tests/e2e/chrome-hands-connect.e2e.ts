// Foveo for Chrome keeps two connections apart: Eyes (where screenshots and pins go, often a hub on another
// machine) and Hands (always the hub on this computer). Foveo for Mac's Connect link turns Hands on without
// touching Eyes, re-pairing Eyes never drops Hands, a fresh service worker resumes Hands by itself,
// and rebuilding the extension updates dist/ in place so a browser holding it unpacked keeps it.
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
import { startHandsLab, type HandsLab } from '../fixtures/hands-lab/server.js';
import {
  EXTENSION_DIST_PATH, REPO_ROOT, getFreePort, launchChromiumWithExtension, makeTempDir, removeDirSafe, runBuiltCli, startBuiltDaemon,
  testCertificate, type DaemonHandle, type ExtensionBrowserHandle,
} from './helpers.js';
import { toolText } from './hands-helpers.js';

test.describe.configure({ mode: 'serial' });

// "devbox" stands in for a hub on another machine: HTTPS under a name that is not loopback.
const REMOTE_HOST = 'eyes.devbox.test';

let home: string;
let eyesHub: DaemonHandle;
let otherEyesHub: DaemonHandle;
let handsHub: DaemonHandle;
let proxy: https.Server;
let eyesUrl: string;
let browser: ExtensionBrowserHandle;
let lab: HandsLab;
let canary: string;
let handsMcp: Client;

const storage = async (key: string) => (await worker().evaluate((k) => chrome.storage.local.get(k), key))[key];
const worker = () => browser.context.serviceWorkers()[0] ?? browser.serviceWorker;
const pinsOn = async (hub: DaemonHandle) =>
  ((await (await fetch(`${hub.baseUrl}/pins?status=all`, { headers: { 'X-Foveo-Token': hub.token } })).json()) as { pins: unknown[] }).pins;
const browserExecutors = async (hub: DaemonHandle) => {
  const res = await fetch(`${hub.baseUrl}/v1/hands/status`, { headers: { Authorization: `Bearer ${hub.token}` } });
  return ((await res.json()) as { surfaces?: { browser?: { executors?: number } } }).surfaces?.browser?.executors ?? 0;
};
const look = async () => toolText(await handsMcp.callTool({ name: 'hands_look', arguments: {} }, undefined, { timeout: 60_000 }) as never);

async function openPopup(): Promise<Page> {
  const popup = await browser.context.newPage();
  await popup.setViewportSize({ width: 340, height: 560 });
  await popup.goto(`chrome-extension://${browser.extensionId}/popup.html`, { waitUntil: 'domcontentloaded' });
  return popup;
}

/** A hub's own pairing link, opened the way a person opens it. HTTPS asks before it replaces the pairing. */
async function pairEyes(hub: DaemonHandle, origin = hub.baseUrl, tracked = false): Promise<void> {
  const created = await (await fetch(`${hub.baseUrl}/pair/create`, {
    method: 'POST', headers: { 'X-Foveo-Token': hub.token, 'Content-Type': 'application/json' }, body: JSON.stringify({ browser: tracked }),
  })).json() as { nonce: string };
  const page = await browser.context.newPage();
  page.on('dialog', (dialog) => void dialog.accept());
  await page.goto(`${origin}/pair#${created.nonce}`);
  await expect(page.locator('#fvo-pair-title')).toHaveText('Paired.');
  await page.close();
}

function forwardEyes(req: http.IncomingMessage, res: http.ServerResponse) {
  const upstream = http.request(eyesHub.baseUrl + req.url, {
    method: req.method, headers: { ...req.headers, host: `127.0.0.1:${eyesHub.port}` },
  }, (reply) => {
    res.writeHead(reply.statusCode!, reply.headers);
    reply.pipe(res);
  });
  upstream.on('error', () => res.destroy());
  req.pipe(upstream);
}

test.beforeAll(async () => {
  home = makeTempDir('foveo-chrome-hands-');
  eyesHub = await startBuiltDaemon({ homeDir: home, storeDir: path.join(home, 'eyes'), port: await getFreePort() });
  otherEyesHub = await startBuiltDaemon({ homeDir: home, storeDir: path.join(home, 'eyes-2'), port: await getFreePort() });
  handsHub = await startBuiltDaemon({ homeDir: home, storeDir: path.join(home, 'local'), port: await getFreePort() });

  const { tls, fingerprint } = testCertificate(home);
  const proxyPort = await getFreePort();
  proxy = https.createServer(tls, forwardEyes);
  proxy.listen(proxyPort, '127.0.0.1');
  await once(proxy, 'listening');
  eyesUrl = `https://${REMOTE_HOST}:${proxyPort}`;

  canary = `canary${randomBytes(6).toString('hex')}`;
  lab = await startHandsLab(canary);
  browser = await launchChromiumWithExtension(path.join(home, 'chrome'), 1, fingerprint, false,
    [`--host-resolver-rules=MAP ${REMOTE_HOST} 127.0.0.1`]);
  handsMcp = new Client({ name: 'chrome-hands-connect', version: '1' });
  await handsMcp.connect(new StreamableHTTPClientTransport(new URL(`${handsHub.baseUrl}/mcp`), {
    requestInit: { headers: { Authorization: `Bearer ${handsHub.token}` } },
  }));
});

test.afterAll(async () => {
  await handsMcp?.close().catch(() => undefined);
  await browser?.close();
  await lab?.close();
  proxy?.closeAllConnections();
  await new Promise((resolve) => (proxy ? proxy.close(resolve) : resolve(undefined)));
  for (const hub of [eyesHub, otherEyesHub, handsHub]) await hub?.stop();
  if (home) removeDirSafe(home);
});

const connectHint = 'Click Connect next to Foveo for Chrome in Foveo for Mac → Hands.';
const disabledHint = 'Hands is off in Foveo. Open Studio → Hands and turn it on. ' + connectHint;

async function expectRefusal(popup: Page, hint: string, shot?: string) {
  await popup.locator('#hands .switch').click();
  await expect(popup.locator('#hands-switch')).toBeEnabled();
  await expect(popup.locator('#hands-switch')).not.toBeChecked();
  const note = popup.locator('#hands-note');
  await expect(note).toBeInViewport({ ratio: 1 });
  if (shot) await popup.screenshot({ path: test.info().outputPath(shot) });
  await expect(note).toHaveText(hint, { timeout: 3000 });
}

test('a local screenshot-only pairing needs Connect and survives a used or broken link', async () => {
  await pairEyes(handsHub, handsHub.baseUrl, true);
  const eyes = await storage('foveoSettings');
  expect(eyes.serverUrl).toBe(handsHub.baseUrl);
  expect(eyes.token !== handsHub.token).toBe(true);
  const popup = await openPopup();
  await expect(popup.locator('#status-badge')).toHaveText('Hub ready');
  await popup.locator('#settings-btn').click();
  await expectRefusal(popup, connectHint, 'eyes-only.png');
  expect(await browserExecutors(handsHub)).toBe(0);
  const { pairUrl } = await (await fetch(handsHub.baseUrl + '/pair/create', {
    method: 'POST', headers: { 'X-Foveo-Token': handsHub.token, 'Content-Type': 'application/json' }, body: '{"mode":"hands"}',
  })).json() as { pairUrl: string };
  const page = await browser.context.newPage();
  await page.goto(pairUrl);
  await expect(page.locator('#fvo-pair-title')).toHaveText('Chrome Hands connected.');
  await page.close();
  await expect(popup.locator('#hands-sub')).toHaveText('On · your agent can use this browser');
  const before = await storage('foveoHands');
  for (const url of [pairUrl, pairUrl.split('#')[0] + '#bad']) {
    const retry = await browser.context.newPage();
    await retry.goto(url);
    await expect(retry.locator('#fvo-pair-message')).toContainText(connectHint);
    expect(retry.url()).toBe(handsHub.baseUrl + '/pair');
    await retry.close();
  }
  expect((await storage('foveoSettings')).token === eyes.token).toBe(true);
  expect((await storage('foveoSettings')).serverUrl).toBe(eyes.serverUrl);
  expect((await storage('foveoHands')).token === before.token).toBe(true);
  expect(await browserExecutors(handsHub)).toBe(1);
  await popup.locator('#hands .switch').click();
  await expect(popup.locator('#hands-switch')).not.toBeChecked();
  await expect(popup.locator('#hands-switch')).toBeEnabled();
  await popup.close();
});

test('the switch distinguishes broken hub settings from an unavailable token store', async () => {
  await pairEyes(otherEyesHub);
  const popup = await openPopup();
  await expect(popup.locator('#status-badge')).toHaveText('Hub ready');
  await popup.locator('#settings-btn').click();
  const policy = path.join(home, 'eyes-2', 'hands.json');
  const store = path.join(home, 'eyes-2', 'hands', 'tokens.json');
  fs.mkdirSync(path.dirname(store), { recursive: true });
  try {
    fs.writeFileSync(policy, '{');
    await expectRefusal(popup, 'Foveo can’t read its Hands settings. Fix hands.json on this computer, then try again.', 'policy.png');
    fs.rmSync(policy);
    fs.writeFileSync(store, '{');
    await expectRefusal(popup, 'Hands is unavailable. Restart Foveo on this computer, then try again.');
    expect(fs.readFileSync(store, 'utf8')).toBe('{');
    expect(fs.existsSync(policy)).toBe(false);
  } finally {
    fs.rmSync(policy, { force: true });
    fs.rmSync(store, { force: true });
    await popup.close();
  }
});

test('the switch explains disabled and older hubs without exposing their response bodies', async () => {
  // Current hubs enable Hands on valid enrollment. Exercise other versions' refusals over HTTP,
  // forwarding the actual pairing, health checks and inbox to the running daemon.
  let status = 409;
  let body: unknown = { error: 'hands_disabled', message: canary };
  const local = http.createServer((req, res) => {
    if (req.url !== '/v1/hands/executor/enroll') return forwardEyes(req, res);
    req.resume();
    res.writeHead(status, { 'Content-Type': 'application/json' }).end(JSON.stringify(body));
  });
  const port = await getFreePort();
  local.listen(port, '127.0.0.1');
  await once(local, 'listening');
  try {
    await pairEyes(eyesHub, `http://127.0.0.1:${port}`);
    const popup = await openPopup();
    await expect(popup.locator('#status-badge')).toHaveText('Hub ready');
    await popup.locator('#settings-btn').click();
    await expectRefusal(popup, disabledHint, 'disabled.png');
    status = 403;
    body = { error: 'origin_refused' };
    const reload = 'Reload Foveo in your browser’s extensions, then try again. ' + connectHint;
    await expectRefusal(popup, 'Foveo didn’t recognize this extension. ' + reload);
    body = { message: 'hands_off' };
    await expectRefusal(popup, disabledHint);
    status = 401;
    body = { error: 'unauthorized' };
    await expectRefusal(popup, 'Foveo didn’t accept this pairing for Hands. ' + connectHint);
    status = 429;
    body = { error: canary };
    await expectRefusal(popup, 'Too many attempts. Wait a minute and try again.');
    status = 400;
    await expectRefusal(popup, 'Foveo couldn’t read the request. ' + reload);
    status = 200;
    body = null;
    await expectRefusal(popup, reload);
    local.closeAllConnections();
    await new Promise(resolve => local.close(resolve));
    await expectRefusal(popup, 'Can’t reach Foveo on this computer. Open Foveo and try again.');
    await popup.close();
  } finally {
    local.closeAllConnections();
    if (local.listening) await new Promise(resolve => local.close(resolve));
  }
});

test('Eyes on a remote hub and Hands on this computer work at the same time', async () => {
  await pairEyes(eyesHub, eyesUrl);
  expect((await storage('foveoSettings')).serverUrl).toBe(eyesUrl);

  // With Eyes on another machine, the popup's switch points to Foveo for Mac instead of asking to re-pair.
  const popup = await openPopup();
  await expect(popup.locator('#status-badge')).toHaveText('Hub ready');
  await popup.locator('#settings-btn').click();
  await expect(popup.locator('#hands')).toBeVisible();
  await popup.locator('#hands .switch').click();
  await expect(popup.locator('#hands-note')).toHaveText(
    'Screenshots go to another machine, and Hands runs on this one. Click Connect next to Foveo for Chrome in Foveo for Mac → Hands.');
  await expect(popup.locator('#hands-switch')).not.toBeChecked();
  await popup.close();
  expect((await storage('foveoSettings')).serverUrl).toBe(eyesUrl);

  // Foveo for Mac's Connect: a one-time link minted by the hub on this computer.
  const minted = await (await fetch(`${handsHub.baseUrl}/pair/create`, {
    method: 'POST', headers: { 'X-Foveo-Token': handsHub.token, 'Content-Type': 'application/json' }, body: '{"mode":"hands"}',
  })).json() as { pairUrl: string };
  expect(minted.pairUrl).toMatch(new RegExp(`^${handsHub.baseUrl}/pair\\?mode=hands#[a-f0-9]{32}$`));
  const connect = await browser.context.newPage();
  await connect.goto(minted.pairUrl);
  await expect(connect.locator('#fvo-pair-title')).toHaveText('Chrome Hands connected.');
  await expect(connect.locator('#fvo-pair-chip')).toHaveText('Connected');
  await connect.screenshot({ path: test.info().outputPath('hands-connected.png') });
  // The code is gone from the address bar, and the page is reused by nothing.
  expect(connect.url()).toBe(`${handsHub.baseUrl}/pair`);

  // Two separate records: Eyes still names the remote hub, Hands names this computer's.
  const hands = await storage('foveoHands');
  expect(hands.enabled).toBe(true);
  expect(hands.serverUrl).toBe(handsHub.baseUrl);
  expect(hands.token).toMatch(/^fvh_[a-f0-9]{64}$/);
  expect((await storage('foveoSettings')).serverUrl).toBe(eyesUrl);
  await expect.poll(() => browserExecutors(handsHub), { timeout: 15_000 }).toBe(1);
  expect(await browserExecutors(eyesHub)).toBe(0);

  // Hands acts in this browser through the local hub.
  const tab = await browser.context.newPage();
  await tab.goto(lab.url('form.html'), { waitUntil: 'load' });
  await tab.bringToFront();
  expect(await look()).toContain('textbox "Full name"');

  // Eyes sends a pin to the remote hub, and only there.
  const opener = await browser.context.newPage();
  await opener.goto(`chrome-extension://${browser.extensionId}/popup.html`, { waitUntil: 'domcontentloaded' });
  await tab.bringToFront();
  await opener.evaluate(() => chrome.runtime.sendMessage({ type: 'TOGGLE_ACTIVE_TAB' }));
  await expect(tab.locator('#foveo-root .fvo-dock')).toBeVisible();
  await tab.getByRole('button', { name: 'Save draft' }).click();
  await tab.getByRole('textbox', { name: 'Pin note' }).fill('Make this button clearer');
  await tab.getByRole('textbox', { name: 'Pin note' }).press('Enter');
  await tab.locator('#foveo-root .fvo-send-btn').click();
  await expect(tab.locator('#foveo-root .fvo-send-btn')).toHaveText('Sent');
  expect(await pinsOn(eyesHub)).toHaveLength(1);
  expect(await pinsOn(handsHub)).toHaveLength(0);
  await opener.close();
  await connect.close();

  // The popup shows Hands on while Eyes stays on the remote hub.
  const after = await openPopup();
  await expect(after.locator('#hands-live')).toBeVisible();
  await expect(after.locator('#hands-live-text')).toHaveText('Hands is on');
  await after.close();
});

test('re-pairing or disconnecting Eyes leaves Hands on this computer connected', async () => {
  const before = await storage('foveoHands');
  await pairEyes(otherEyesHub);
  expect((await storage('foveoSettings')).serverUrl).toBe(otherEyesHub.baseUrl);
  expect(await storage('foveoHands')).toEqual(before);

  const popup = await openPopup();
  await expect(popup.locator('#status-badge')).toHaveText('Hub ready');
  expect(await popup.evaluate(() => chrome.runtime.sendMessage({ type: 'DISCONNECT' }))).toMatchObject({ ok: true });
  await popup.close();
  expect((await storage('foveoSettings')).token).toBe('');
  expect(await storage('foveoHands')).toEqual(before);
  expect(await browserExecutors(handsHub)).toBe(1);
  expect(await look()).toContain('textbox "Full name"');
});

test('a fresh service worker picks Hands up again on its own', async () => {
  test.setTimeout(120_000);
  const page = browser.context.pages().find((p) => p.url().startsWith(lab.url(''))) ?? await browser.context.newPage();
  const old = worker();
  const cdp = await browser.context.newCDPSession(page);
  const workers = async () => (await cdp.send('Target.getTargets')).targetInfos
    .filter((t) => t.type === 'service_worker' && t.url.startsWith(`chrome-extension://${browser.extensionId}/`));
  const [target] = await workers();
  await cdp.send('Target.closeTarget', { targetId: target.targetId });
  await expect.poll(() => old.evaluate(() => 1).catch(() => 0), { timeout: 15_000 }).toBe(0);
  expect(await workers()).toEqual([]);
  // The hub notices the browser is gone.
  await expect.poll(() => browserExecutors(handsHub), { timeout: 45_000 }).toBe(0);
  // A real hub disabled between sessions refuses the next poll, even with a valid browser token.
  const configure = async (option: '--enable' | '--disable') => {
    const run = await runBuiltCli(['hands', 'config', option], {
      HOME: home, FOVEO_DIR: handsHub.storeDir, FOVEO_PORT: String(handsHub.port),
    });
    expect(run.code, run.stderr).toBe(0);
  };
  await configure('--disable');
  // Any event starts a fresh worker (in the wild: a browser restart, a tab switch after sleep); it reads the
  // Hands record and starts listening again without the popup or a new link.
  const other = await browser.context.newPage();
  await other.goto(lab.url('form.html'), { waitUntil: 'load' });
  await page.bringToFront();
  await expect.poll(async () => (await workers()).length, { timeout: 15_000 }).toBe(1);
  const popup = await openPopup();
  await expect(popup.locator('#hands-live-text')).toHaveText('Hands is off in the hub');
  await popup.locator('#settings-btn').click();
  await expect(popup.locator('#hands-note')).toHaveText('Hands is off in Foveo. Open Studio → Hands and turn it on.');
  await popup.close();
  await page.bringToFront();
  await configure('--enable');
  // The fresh worker starts listening on its own: the hub sees the browser again and Hands acts in it.
  await expect.poll(() => browserExecutors(handsHub), { timeout: 15_000 }).toBe(1);
  expect(await look()).toContain('textbox "Full name"');
  await other.close();
});

test('a plan still reporting when Connect moves Hands keeps reporting to the hub that sent it', async () => {
  test.setTimeout(120_000);
  // Hub "slow" sits behind a proxy that can hold each plan report for longer than a Connect waits for it.
  const slowHub = await startBuiltDaemon({ homeDir: home, storeDir: path.join(home, 'slow'), port: await getFreePort() });
  let hold = false;
  const connected = Promise.withResolvers<void>();
  const inventory = Promise.withResolvers<void>();
  const resultAccepted = Promise.withResolvers<void>();
  // Every report and leave the slow hub receives, with when it arrived and what the hub answered.
  const reports: Array<{ route: string; at: number; kind?: string; status?: number; answeredAt?: number }> = [];
  const proxy = http.createServer((req, res) => {
    const report = req.method === 'POST' && /\/v1\/hands\/executor\/(event|result)$/.test(req.url ?? '');
    const record = req.method === 'POST' && /\/v1\/hands\/executor\/(event|result|leave)$/.test(req.url ?? '')
      ? { route: req.url!, at: Date.now() } as (typeof reports)[number] : undefined;
    if (record) reports.push(record);
    const forward = (body?: Buffer) => {
      const upstream = http.request(slowHub.baseUrl + req.url, {
        method: req.method, headers: { ...req.headers, host: `127.0.0.1:${slowHub.port}` },
      }, (reply) => {
        if (record) Object.assign(record, { status: reply.statusCode, answeredAt: Date.now() });
        res.writeHead(reply.statusCode!, reply.headers);
        reply.pipe(res);
      });
      upstream.on('error', () => res.destroy());
      if (body) upstream.end(body);
      else req.pipe(upstream);
    };
    if (record?.route.endsWith('/event')) {
      const chunks: Buffer[] = [];
      req.on('data', (chunk: Buffer) => chunks.push(chunk));
      req.on('end', () => {
        const body = Buffer.concat(chunks);
        const event = JSON.parse(body.toString());
        record.kind = event.kind;
        if (hold && event.kind === 'targets' && event.targets.some((t: { title: string }) => t.title === 'Updated form')) {
          inventory.resolve();
          void resultAccepted.promise.then(() => forward(body));
        } else forward(body);
      });
    } else if (report && hold) void connected.promise.then(() => forward());
    else forward();
  });
  const proxyPort = await getFreePort();
  proxy.listen(proxyPort, '127.0.0.1');
  await once(proxy, 'listening');
  const slowUrl = `http://127.0.0.1:${proxyPort}`;
  const connectTo = async (hub: DaemonHandle, origin: string) => {
    const { nonce } = await (await fetch(`${hub.baseUrl}/pair/create`, {
      method: 'POST', headers: { 'X-Foveo-Token': hub.token, 'Content-Type': 'application/json' }, body: '{"mode":"hands"}',
    })).json() as { nonce: string };
    const page = await browser.context.newPage();
    await page.goto(`${origin}/pair?mode=hands#${nonce}`);
    await expect(page.locator('#fvo-pair-title')).toHaveText('Chrome Hands connected.', { timeout: 20_000 });
    await page.close();
  };
  try {
    await connectTo(slowHub, slowUrl);
    expect((await storage('foveoHands')).serverUrl).toBe(slowUrl);
    await expect.poll(() => browserExecutors(slowHub), { timeout: 15_000 }).toBe(1);

    // A long plan starts on the slow hub, in a lab tab.
    const tab = browser.context.pages().find((p) => p.url().startsWith(lab.url(''))) ?? await browser.context.newPage();
    if (!tab.url().startsWith(lab.url(''))) await tab.goto(lab.url('form.html'), { waitUntil: 'load' });
    await tab.bringToFront();
    const admin = { Authorization: `Bearer ${slowHub.token}`, 'Content-Type': 'application/json' };
    const started = await (await fetch(`${slowHub.baseUrl}/v1/hands/plans`, {
      method: 'POST', headers: admin,
      body: JSON.stringify({ intent: 'Wait a while', request_id: 'slow-report', pace: 'fast', steps: [{ do: 'wait', ms: 10_000 }] }),
    })).json() as { plan_id: string; status: string };
    expect(started.plan_id).toBeTruthy();
    await expect.poll(async () => (await (await fetch(`${slowHub.baseUrl}/v1/hands/plans/${started.plan_id}`, { headers: admin })).json()).status,
      { timeout: 15_000 }).toBe('running');

    await expect.poll(() => reports.some((r) => r.kind === 'step.started' && r.status === 200)).toBe(true);
    // Wait for the debounced inventory POST itself. A switch before that POST
    // can legitimately discard the old snapshot. Hold it beyond the plan result.
    hold = true;
    await tab.evaluate(() => { document.title = 'Updated form'; });
    await inventory.promise;
    const switchedAt = Date.now();
    await connectTo(handsHub, handsHub.baseUrl);
    expect((await storage('foveoHands')).serverUrl).toBe(handsHub.baseUrl);
    connected.resolve();
    // The stopped plan's final result still went to the hub that sent the plan, after the switch, and that hub
    // accepted it: the old token is handed back only once the result has landed.
    await expect.poll(() => reports.find((r) => r.route.endsWith('/result') && r.at > switchedAt)?.status, { timeout: 60_000 }).toBe(200);
    expect(reports.some((r) => r.route.endsWith('/leave'))).toBe(false);
    resultAccepted.resolve();
    await expect.poll(() => reports.find((r) => r.route.endsWith('/leave'))?.status, { timeout: 60_000 }).toBe(200);
    const result = reports.find((r) => r.route.endsWith('/result') && r.at > switchedAt)!;
    const leave = reports.find((r) => r.route.endsWith('/leave'))!;
    expect(leave.at).toBeGreaterThanOrEqual(result.answeredAt!);
    const sent = reports.filter((r) => r.route.endsWith('/event') || r.route.endsWith('/result'));
    expect(sent.filter((r) => r.status !== 200 || r.answeredAt! > leave.at)).toEqual([]);
    expect(sent.some((r) => r.kind === 'targets' && r.at <= switchedAt && r.answeredAt! >= result.answeredAt!)).toBe(true);
    const finished = await (await fetch(`${slowHub.baseUrl}/v1/hands/plans/${started.plan_id}`, { headers: admin })).json() as { status: string };
    expect(finished.status).not.toBe('running');
    await expect.poll(() => browserExecutors(handsHub), { timeout: 15_000 }).toBe(1);
    expect(await look()).toContain('textbox "Full name"');
  } finally {
    connected.resolve();
    resultAccepted.resolve();
    proxy.closeAllConnections();
    await new Promise((resolve) => proxy.close(resolve));
    await slowHub.stop();
  }
});

test('rebuilding the extension updates dist/ in place and removes only stale files', async () => {
  const before = fs.statSync(EXTENSION_DIST_PATH).ino;
  fs.writeFileSync(path.join(EXTENSION_DIST_PATH, 'stale-from-an-old-build.js'), '// old');
  fs.mkdirSync(path.join(EXTENSION_DIST_PATH, 'old-folder'), { recursive: true });
  fs.writeFileSync(path.join(EXTENSION_DIST_PATH, 'old-folder', 'gone.js'), '// old');
  // A file left where the build now needs a folder.
  fs.rmSync(path.join(EXTENSION_DIST_PATH, 'icons'), { recursive: true });
  fs.writeFileSync(path.join(EXTENSION_DIST_PATH, 'icons'), 'not a folder');
  const run = spawnSync('npm', ['run', 'build', '--workspace', 'packages/extension'], { cwd: REPO_ROOT, encoding: 'utf8', timeout: 120_000 });
  expect(run.status, `${run.stdout}\n${run.stderr}`).toBe(0);
  expect(fs.statSync(EXTENSION_DIST_PATH).ino).toBe(before);
  expect(fs.existsSync(path.join(EXTENSION_DIST_PATH, 'stale-from-an-old-build.js'))).toBe(false);
  expect(fs.existsSync(path.join(EXTENSION_DIST_PATH, 'old-folder'))).toBe(false);
  for (const file of ['manifest.json', 'background.js', 'content.js', 'pair-bridge.js', 'hands.js', 'popup.html', 'popup.js', 'icons/icon-128.png']) {
    expect(fs.existsSync(path.join(EXTENSION_DIST_PATH, file)), file).toBe(true);
  }
  // The running browser still has the extension, and Hands is still on.
  const popup = await openPopup();
  await expect(popup.locator('#hands-live')).toBeVisible();
  await popup.close();
  expect(await look()).toContain('textbox "Full name"');
});
