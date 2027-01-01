import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { test, expect } from '@playwright/test';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import {
  MCP_CLI_PATH,
  MINIMAL_PNG_DATA_URL,
  getFreePort,
  launchChromiumWithExtension,
  makeTempDir,
  removeDirSafe,
  runBuiltCli,
  startBuiltDaemon,
  startSampleAppServer,
} from './helpers.js';
import { inspectPopup } from './toolbar.js';

interface WebhookFixture {
  url: string;
  setDispatchStatus: (status: number, body?: unknown) => void;
  close: () => Promise<void>;
}

async function startTargetsWebhook(): Promise<WebhookFixture> {
  const port = await getFreePort();
  let dispatchStatus = 200;
  let dispatchBody: unknown = { ok: true, targetName: 'Workspace Agent' };

  const server = http.createServer((req, res) => {
    const pathname = new URL(req.url || '/', `http://127.0.0.1:${port}`).pathname;
    if (req.method === 'GET' && pathname === '/targets') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ targets: [{ id: 'target-1', name: 'Workspace Agent' }] }));
      return;
    }
    if (req.method === 'POST' && pathname === '/dispatch') {
      const chunks: Buffer[] = [];
      req.on('data', (c: Buffer) => chunks.push(c));
      req.on('end', () => {
        res.writeHead(dispatchStatus, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify(dispatchBody));
      });
      return;
    }
    res.writeHead(404);
    res.end();
  });

  await new Promise<void>((resolve, reject) => {
    server.once('error', reject);
    server.listen(port, '127.0.0.1', () => resolve());
  });

  return {
    url: `http://127.0.0.1:${port}`,
    setDispatchStatus(status: number, body?: unknown) {
      dispatchStatus = status;
      dispatchBody = body ?? { error: 'Temporary outage' };
    },
    close: () => new Promise<void>((resolve) => server.close(() => resolve())),
  };
}

test('bridge diagnostic logging records structured secret-safe events, rotates, survives unwritable logs, and works with foveo logs', async () => {
  const temp = makeTempDir('fvo-diag-bridge-');
  const storeDir = path.join(temp, 'store');
  const emptyStoreDir = path.join(temp, 'empty-store');
  const unwritableStoreDir = path.join(temp, 'unwritable-store');
  const rotateStoreDir = path.join(temp, 'rotate-store');
  const webhook = await startTargetsWebhook();
  const webhookToken = 'whsec-9f8e7d6c5b4a3210fedcba9876543210';
  const badToken = 'deadbeef0123456789abcdef01234567';

  let daemon: Awaited<ReturnType<typeof startBuiltDaemon>> | undefined;
  let unwritableDaemon: Awaited<ReturnType<typeof startBuiltDaemon>> | undefined;
  let rotateDaemon: Awaited<ReturnType<typeof startBuiltDaemon>> | undefined;

  try {
    // 1. foveo logs on empty store reports cleanly without failing
    const emptyPath = await runBuiltCli(['logs', '--path'], { HOME: temp, FOVEO_DIR: emptyStoreDir });
    expect(emptyPath.code).toBe(0);
    expect(emptyPath.stdout.trim()).toBe(path.join(emptyStoreDir, 'logs', 'bridge.log'));

    const emptyLogs = await runBuiltCli(['logs'], { HOME: temp, FOVEO_DIR: emptyStoreDir });
    expect(emptyLogs.code).toBe(0);
    expect(emptyLogs.stdout).toContain('No Foveo logs yet');

    // 2. Real daemon with webhook + auth/pairing/dispatch/hands traffic
    daemon = await startBuiltDaemon({
      homeDir: temp,
      storeDir,
      port: await getFreePort(),
      targetsUrl: webhook.url,
      targetsToken: webhookToken,
    });

    // Unauthorized request with query secret + bad bearer token
    const unauth = await fetch(`${daemon.baseUrl}/health?secret=QUERY_SENTINEL_111#FRAG_SENTINEL_222`, {
      headers: { Authorization: `Bearer ${badToken}` },
    });
    expect(unauth.status).toBe(401);

    // Disallowed origin
    const badOrigin = await fetch(`${daemon.baseUrl}/health`, {
      headers: { Origin: 'https://untrusted.example', 'X-Foveo-Token': daemon.token },
    });
    expect(badOrigin.status).toBe(403);

    // Pairing code create + bad redeem + good redeem
    const codeRes = await fetch(`${daemon.baseUrl}/pair/code`, {
      method: 'POST',
      headers: { 'X-Foveo-Token': daemon.token, 'Content-Type': 'application/json' },
      body: '{}',
    });
    expect(codeRes.status).toBe(200);
    const { code: pairCode } = (await codeRes.json()) as { code: string };

    const badCodeRes = await fetch(`${daemon.baseUrl}/pair/redeem`, {
      method: 'POST',
      headers: { Origin: daemon.baseUrl, 'Content-Type': 'application/json' },
      body: JSON.stringify({ code: 'AAA-BBB' }),
    });
    expect(badCodeRes.status).toBe(401);

    const goodCodeRes = await fetch(`${daemon.baseUrl}/pair/redeem`, {
      method: 'POST',
      headers: { Origin: daemon.baseUrl, 'Content-Type': 'application/json' },
      body: JSON.stringify({ code: pairCode }),
    });
    expect(goodCodeRes.status).toBe(200);
    const { token: redeemedToken } = (await goodCodeRes.json()) as { token: string };

    // Pairing nonce create + redeem
    const nonceRes = await fetch(`${daemon.baseUrl}/pair/create`, {
      method: 'POST',
      headers: { 'X-Foveo-Token': daemon.token, 'Content-Type': 'application/json' },
      body: '{}',
    });
    expect(nonceRes.status).toBe(201);
    const { nonce } = (await nonceRes.json()) as { nonce: string };

    const redeemNonceRes = await fetch(`${daemon.baseUrl}/pair/redeem`, {
      method: 'POST',
      headers: { Origin: daemon.baseUrl, 'Content-Type': 'application/json' },
      body: JSON.stringify({ nonce }),
    });
    expect(redeemNonceRes.status).toBe(200);

    // Targets fetch
    const targetsRes = await fetch(`${daemon.baseUrl}/targets`, {
      headers: { 'X-Foveo-Token': daemon.token },
    });
    expect(targetsRes.status).toBe(200);

    // Pin submission + successful dispatch, containing sensitive user content that MUST NEVER be logged
    const pinBody = (note: string) => ({
      source: 'browser',
      url: 'https://shop.example/checkout?token=URL_SECRET_QUERY_333#URL_SECRET_FRAG_444',
      title: 'PRIVATE_PAGE_TITLE_555',
      viewport: { width: 1280, height: 800, dpr: 1 },
      screenshotDataUrl: MINIMAL_PNG_DATA_URL,
      targetId: 'target-1',
      pins: [
        {
          number: 1,
          note,
          element: {
            selector: '#secret-input-field',
            tag: 'input',
            classes: [],
            text: 'PRIVATE_DOM_TEXT_666',
            outerHtml: '<input value="PRIVATE_PASSWORD_777">',
            boundingBox: { x: 10, y: 10, width: 100, height: 30 },
            computedStyles: {},
          },
        },
      ],
    });

    const sendOk = await fetch(`${daemon.baseUrl}/pins`, {
      method: 'POST',
      headers: { 'X-Foveo-Token': daemon.token, 'Content-Type': 'application/json' },
      body: JSON.stringify(pinBody('PRIVATE_PIN_NOTE_888')),
    });
    expect(sendOk.status).toBe(201);

    // Failed dispatch
    webhook.setDispatchStatus(503, { error: 'PRIVATE_WEBHOOK_BODY_999' });
    const sendFail = await fetch(`${daemon.baseUrl}/pins`, {
      method: 'POST',
      headers: { 'X-Foveo-Token': daemon.token, 'Content-Type': 'application/json' },
      body: JSON.stringify(pinBody('PRIVATE_PIN_NOTE_SECOND')),
    });
    expect(sendFail.status).toBe(201);

    // Hands unauthorized error
    const handsErr = await fetch(`${daemon.baseUrl}/v1/hands/status`);
    expect(handsErr.status).toBe(401);

    // Verify permissions on logs dir and bridge.log
    const logsDir = path.join(storeDir, 'logs');
    const logPath = path.join(logsDir, 'bridge.log');
    expect(fs.existsSync(logPath)).toBe(true);
    if (process.platform !== 'win32') {
      expect(fs.statSync(logsDir).mode & 0o777).toBe(0o700);
      expect(fs.statSync(logPath).mode & 0o777).toBe(0o600);
    }

    const rawLog = fs.readFileSync(logPath, 'utf8');
    const entries = rawLog
      .trim()
      .split('\n')
      .map((line) => JSON.parse(line) as Record<string, unknown>);
    expect(entries.length).toBeGreaterThanOrEqual(12);

    const hasEvent = (subsystem: string, event: string, pred?: (e: Record<string, unknown>) => boolean) =>
      entries.some((e) => e.subsystem === subsystem && e.event === event && (!pred || pred(e)));

    expect(hasEvent('bridge', 'start.owner')).toBe(true);
    expect(hasEvent('lifecycle', 'daemon.start', (e) => typeof e.version === 'string' && /^[a-f0-9]{7}$/.test(String(e.commit)))).toBe(true);
    expect(hasEvent('http', 'request', (e) => e.path === '/health' && e.status === 401)).toBe(true);
    expect(hasEvent('auth', 'unauthorized', (e) => e.path === '/health' && e.supplied === true)).toBe(true);
    expect(hasEvent('auth', 'origin_refused', (e) => e.path === '/health')).toBe(true);
    expect(hasEvent('pairing', 'code.created')).toBe(true);
    expect(hasEvent('pairing', 'code.redeemed', (e) => e.ok === true)).toBe(true);
    expect(hasEvent('pairing', 'nonce.created')).toBe(true);
    expect(hasEvent('pairing', 'nonce.redeemed', (e) => e.ok === true)).toBe(true);
    expect(hasEvent('targets', 'fetch.ok', (e) => e.targetCount === 1)).toBe(true);
    expect(hasEvent('dispatch', 'post.ok', (e) => e.status === 200 && e.batchId === '#1')).toBe(true);
    expect(hasEvent('dispatch', 'post.error', (e) => e.status === 503 && e.batchId === '#2' && e.hasWebhookReason === true)).toBe(true);
    expect(hasEvent('hands', 'route.error', (e) => e.status === 401 && e.reason === 'unauthorized')).toBe(true);

    // Strict secret & private content redaction assertions
    const forbidden = [
      daemon.token,
      redeemedToken,
      webhookToken,
      badToken,
      pairCode,
      nonce,
      'QUERY_SENTINEL_111',
      'FRAG_SENTINEL_222',
      'URL_SECRET_QUERY_333',
      'URL_SECRET_FRAG_444',
      'PRIVATE_PAGE_TITLE_555',
      'PRIVATE_DOM_TEXT_666',
      'PRIVATE_PASSWORD_777',
      'PRIVATE_PIN_NOTE_888',
      'PRIVATE_PIN_NOTE_SECOND',
      'PRIVATE_WEBHOOK_BODY_999',
    ];
    for (const secret of forbidden) {
      expect(rawLog).not.toContain(secret);
    }

    // foveo logs --lines 5 returns last 5 JSON lines; non-integer operands are rejected
    const tailRes = await runBuiltCli(['logs', '--lines', '5'], { HOME: temp, FOVEO_DIR: storeDir });
    expect(tailRes.code).toBe(0);
    const tailLines = tailRes.stdout.trim().split('\n');
    expect(tailLines.length).toBe(5);
    for (const line of tailLines) {
      expect(() => JSON.parse(line)).not.toThrow();
    }
    const badLines = await runBuiltCli(['logs', '--lines', '1.9'], { HOME: temp, FOVEO_DIR: storeDir });
    expect(badLines.code).not.toBe(0);

    // 3. Unwritable log location must NEVER crash or break bridge operation
    fs.mkdirSync(unwritableStoreDir, { recursive: true, mode: 0o700 });
    fs.writeFileSync(path.join(unwritableStoreDir, 'logs'), 'blocking-file', { mode: 0o600 });
    unwritableDaemon = await startBuiltDaemon({
      homeDir: temp,
      storeDir: unwritableStoreDir,
      port: await getFreePort(),
    });
    const unwritableHealth = await fetch(`${unwritableDaemon.baseUrl}/health`, {
      headers: { 'X-Foveo-Token': unwritableDaemon.token },
    });
    expect(unwritableHealth.status).toBe(200);

    // 4. Size-bounded rotation (max 3 files: bridge.log, .1, .2)
    rotateDaemon = await startBuiltDaemon({
      homeDir: temp,
      storeDir: rotateStoreDir,
      port: await getFreePort(),
      extraEnv: { FOVEO_LOG_MAX_BYTES: '1024' },
    });
    for (let i = 0; i < 35; i += 1) {
      const res = await fetch(`${rotateDaemon.baseUrl}/targets`, {
        headers: { 'X-Foveo-Token': rotateDaemon.token },
      });
      expect(res.status).toBe(200);
    }
    const rotBase = path.join(rotateStoreDir, 'logs', 'bridge.log');
    expect(fs.existsSync(rotBase)).toBe(true);
    expect(fs.existsSync(`${rotBase}.1`)).toBe(true);
    expect(fs.existsSync(`${rotBase}.2`)).toBe(true);
    expect(fs.existsSync(`${rotBase}.3`)).toBe(false);
    if (process.platform !== 'win32') {
      expect(fs.statSync(rotBase).mode & 0o777).toBe(0o600);
    }
    const rotRead = await runBuiltCli(['logs', '--lines', '50'], { HOME: temp, FOVEO_DIR: rotateStoreDir });
    expect(rotRead.code).toBe(0);
    expect(rotRead.stdout.trim().split('\n').length).toBeGreaterThan(10);
  } finally {
    await daemon?.stop();
    await unwritableDaemon?.stop();
    await rotateDaemon?.stop();
    await webhook.close();
    removeDirSafe(temp);
  }
});

test('bridge.log suppresses routine probes by default, keeps failures and real events, and restores probes with FOVEO_LOG_LEVEL=debug', async () => {
  const temp = makeTempDir('fvo-diag-level-');
  const defaultStoreDir = path.join(temp, 'default-store');
  const debugStoreDir = path.join(temp, 'debug-store');
  const stdioStoreDir = path.join(temp, 'stdio-store');
  const webhook = await startTargetsWebhook();
  const extOrigin = 'chrome-extension://abcdefghijklmnopabcdefghijklmnop';

  let defaultDaemon: Awaited<ReturnType<typeof startBuiltDaemon>> | undefined;
  let debugDaemon: Awaited<ReturnType<typeof startBuiltDaemon>> | undefined;
  let stdioClient: Client | undefined;

  try {
    // Enable Hands on both stores so we can exercise 204 /v1/hands/executor/poll cleanly
    for (const dir of [defaultStoreDir, debugStoreDir]) {
      fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
      fs.writeFileSync(path.join(dir, 'hands.json'), JSON.stringify({ enabled: true }), { mode: 0o600 });
    }

    defaultDaemon = await startBuiltDaemon({
      homeDir: temp,
      storeDir: defaultStoreDir,
      port: await getFreePort(),
      targetsUrl: webhook.url,
      // Isolate from any parent FOVEO_LOG_LEVEL so we exercise the real default ('info') fallback.
      extraEnv: { FOVEO_LOG_LEVEL: '' },
    });

    // Mint an executor token so we can trigger real 204 /v1/hands/executor/poll (long-poll closed cleanly by switching Hands off/on or waiting? Better: use a fast AbortSignal or check with short poll?)
    const tokenRes = await fetch(`${defaultDaemon.baseUrl}/v1/hands/tokens`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${defaultDaemon.token}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ scopes: ['hands:executor'], surface: 'mac', label: 'probe-test' }),
    });
    expect(tokenRes.status).toBe(201);
    const { token: execToken } = (await tokenRes.json()) as { token: string };

    // Fire repeated routine probes that previously flooded bridge.log
    for (let i = 0; i < 10; i += 1) {
      const idRes = await fetch(`${defaultDaemon.baseUrl}/identify?challenge=0123456789abcdef0123456789abcdef&probe=1`);
      expect(idRes.status).toBe(200);
      const idPlainRes = await fetch(`${defaultDaemon.baseUrl}/identify?challenge=fedcba9876543210fedcba9876543210`);
      expect(idPlainRes.status).toBe(200);
      const healthRes = await fetch(`${defaultDaemon.baseUrl}/health`, {
        headers: { 'X-Foveo-Token': defaultDaemon.token },
      });
      expect(healthRes.status).toBe(200);
      const optRes = await fetch(`${defaultDaemon.baseUrl}/pins`, {
        method: 'OPTIONS',
        headers: { Origin: extOrigin },
      });
      expect(optRes.status).toBe(204);
    }

    // Trigger a real 204 /v1/hands/executor/poll by opening a second poll for the same surface (which displaces the first with 204)
    const firstPoll = fetch(`${defaultDaemon.baseUrl}/v1/hands/executor/poll?surface=mac&label=probe-test`, {
      headers: { Authorization: `Bearer ${execToken}` },
    });
    await new Promise((r) => setTimeout(r, 150));
    const secondPollController = new AbortController();
    const secondPoll = fetch(`${defaultDaemon.baseUrl}/v1/hands/executor/poll?surface=mac&label=probe-test`, {
      headers: { Authorization: `Bearer ${execToken}` },
      signal: secondPollController.signal,
    }).catch(() => undefined);
    const displaced = await firstPoll;
    expect(displaced.status).toBe(204);
    secondPollController.abort();
    await secondPoll;

    // Trigger failed /identify probes (400 invalid challenge, 403 bad origin) and real /targets, /pair/code, /pins+dispatch
    const badChallenge = await fetch(`${defaultDaemon.baseUrl}/identify?challenge=short`);
    expect(badChallenge.status).toBe(400);
    const badOriginIdentify = await fetch(`${defaultDaemon.baseUrl}/identify?challenge=0123456789abcdef0123456789abcdef`, {
      headers: { Origin: 'https://evil.example' },
    });
    expect(badOriginIdentify.status).toBe(403);

    const targetsRes = await fetch(`${defaultDaemon.baseUrl}/targets`, {
      headers: { 'X-Foveo-Token': defaultDaemon.token },
    });
    expect(targetsRes.status).toBe(200);

    const pairRes = await fetch(`${defaultDaemon.baseUrl}/pair/code`, {
      method: 'POST',
      headers: { 'X-Foveo-Token': defaultDaemon.token, 'Content-Type': 'application/json' },
      body: '{}',
    });
    expect(pairRes.status).toBe(200);

    const pinRes = await fetch(`${defaultDaemon.baseUrl}/pins`, {
      method: 'POST',
      headers: { 'X-Foveo-Token': defaultDaemon.token, 'Content-Type': 'application/json' },
      body: JSON.stringify({
        source: 'browser',
        url: 'https://example.test/app',
        title: 'Test Page',
        viewport: { width: 1280, height: 800, dpr: 1 },
        screenshotDataUrl: MINIMAL_PNG_DATA_URL,
        targetId: 'target-1',
        pins: [
          {
            number: 1,
            note: 'Check spacing',
            element: {
              selector: '#cta-btn',
              tag: 'button',
              classes: [],
              text: 'Save',
              outerHtml: '<button id="cta-btn">Save</button>',
              boundingBox: { x: 10, y: 10, width: 100, height: 30 },
              computedStyles: {},
            },
          },
        ],
      }),
    });
    expect(pinRes.status).toBe(201);

    const defaultEntries = fs
      .readFileSync(path.join(defaultStoreDir, 'logs', 'bridge.log'), 'utf8')
      .trim()
      .split('\n')
      .map((line) => JSON.parse(line) as Record<string, unknown>);

    // No debug entries and no successful probe http.request lines under default FOVEO_LOG_LEVEL=info
    expect(defaultEntries.some((e) => e.level === 'debug')).toBe(false);
    expect(defaultEntries.some((e) => e.subsystem === 'http' && e.path === '/identify' && e.status === 200)).toBe(false);
    expect(defaultEntries.some((e) => e.subsystem === 'http' && e.path === '/health' && e.status === 200)).toBe(false);
    expect(defaultEntries.some((e) => e.subsystem === 'http' && e.method === 'OPTIONS' && e.status === 204)).toBe(false);
    expect(defaultEntries.some((e) => e.subsystem === 'http' && e.path === '/v1/hands/executor/poll' && e.status === 204)).toBe(false);

    // Failed /identify probes and real /targets, /pair, /dispatch events MUST still be logged
    expect(defaultEntries.some((e) => e.subsystem === 'http' && e.path === '/identify' && e.status === 400 && e.level === 'warn')).toBe(true);
    expect(defaultEntries.some((e) => e.subsystem === 'http' && e.path === '/identify' && e.status === 403 && e.level === 'warn')).toBe(true);
    expect(defaultEntries.some((e) => e.subsystem === 'targets' && e.event === 'fetch.ok')).toBe(true);
    expect(defaultEntries.some((e) => e.subsystem === 'dispatch' && e.event === 'post.ok')).toBe(true);
    expect(defaultEntries.some((e) => e.subsystem === 'pairing' && e.event === 'code.created')).toBe(true);

    // Now verify FOVEO_LOG_LEVEL=debug restores debug probe logging when explicitly requested
    debugDaemon = await startBuiltDaemon({
      homeDir: temp,
      storeDir: debugStoreDir,
      port: await getFreePort(),
      extraEnv: { FOVEO_LOG_LEVEL: 'debug' },
    });
    const dbgTokenRes = await fetch(`${debugDaemon.baseUrl}/v1/hands/tokens`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${debugDaemon.token}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ scopes: ['hands:executor'], surface: 'mac', label: 'debug-probe' }),
    });
    expect(dbgTokenRes.status).toBe(201);
    const { token: dbgExecToken } = (await dbgTokenRes.json()) as { token: string };

    expect((await fetch(`${debugDaemon.baseUrl}/identify?challenge=0123456789abcdef0123456789abcdef&probe=1`)).status).toBe(200);
    expect((await fetch(`${debugDaemon.baseUrl}/health`, { headers: { 'X-Foveo-Token': debugDaemon.token } })).status).toBe(200);
    expect((await fetch(`${debugDaemon.baseUrl}/pins`, { method: 'OPTIONS', headers: { Origin: extOrigin } })).status).toBe(204);

    const dbgFirst = fetch(`${debugDaemon.baseUrl}/v1/hands/executor/poll?surface=mac&label=debug-probe`, {
      headers: { Authorization: `Bearer ${dbgExecToken}` },
    });
    await new Promise((r) => setTimeout(r, 150));
    const dbgSecondCtrl = new AbortController();
    const dbgSecond = fetch(`${debugDaemon.baseUrl}/v1/hands/executor/poll?surface=mac&label=debug-probe`, {
      headers: { Authorization: `Bearer ${dbgExecToken}` },
      signal: dbgSecondCtrl.signal,
    }).catch(() => undefined);
    expect((await dbgFirst).status).toBe(204);
    dbgSecondCtrl.abort();
    await dbgSecond;

    const debugEntries = fs
      .readFileSync(path.join(debugStoreDir, 'logs', 'bridge.log'), 'utf8')
      .trim()
      .split('\n')
      .map((line) => JSON.parse(line) as Record<string, unknown>);

    expect(debugEntries.some((e) => e.level === 'debug' && e.path === '/identify' && e.status === 200)).toBe(true);
    expect(debugEntries.some((e) => e.level === 'debug' && e.path === '/health' && e.status === 200)).toBe(true);
    expect(debugEntries.some((e) => e.level === 'debug' && e.method === 'OPTIONS' && e.status === 204)).toBe(true);
    expect(debugEntries.some((e) => e.level === 'debug' && e.path === '/v1/hands/executor/poll' && e.status === 204)).toBe(true);

    // Also verify stdio.start logs version and short git commit
    const stdioPort = await getFreePort();
    stdioClient = new Client({ name: 'diag-stdio-test', version: '1.0.0' });
    await stdioClient.connect(
      new StdioClientTransport({
        command: process.execPath,
        args: [MCP_CLI_PATH, '--port', String(stdioPort)],
        env: { ...process.env, HOME: temp, FOVEO_DIR: stdioStoreDir, FOVEO_PORT: String(stdioPort) },
        stderr: 'pipe',
      }),
    );
    await expect.poll(() => fs.existsSync(path.join(stdioStoreDir, 'logs', 'bridge.log'))).toBe(true);
    const stdioEntries = fs
      .readFileSync(path.join(stdioStoreDir, 'logs', 'bridge.log'), 'utf8')
      .trim()
      .split('\n')
      .map((line) => JSON.parse(line) as Record<string, unknown>);
    expect(
      stdioEntries.some(
        (e) =>
          e.subsystem === 'lifecycle' &&
          e.event === 'stdio.start' &&
          typeof e.version === 'string' &&
          /^[a-f0-9]{7}$/.test(String(e.commit)),
      ),
    ).toBe(true);
  } finally {
    await stdioClient?.close().catch(() => {});
    await defaultDaemon?.stop();
    await debugDaemon?.stop();
    await webhook.close();
    removeDirSafe(temp);
  }
});

test('extension records bounded secret-safe diagnostics and Copy diagnostics works from the popup', async () => {
  const temp = makeTempDir('fvo-diag-ext-');
  let app: Awaited<ReturnType<typeof startSampleAppServer>> | undefined;
  let webhook: WebhookFixture | undefined;
  let browser: Awaited<ReturnType<typeof launchChromiumWithExtension>> | undefined;
  let daemon: Awaited<ReturnType<typeof startBuiltDaemon>> | undefined;

  try {
    app = await startSampleAppServer();
    webhook = await startTargetsWebhook();
    browser = await launchChromiumWithExtension(path.join(temp, 'profile'));
    daemon = await startBuiltDaemon({
      homeDir: temp,
      storeDir: path.join(temp, 'store'),
      port: await getFreePort(),
      targetsUrl: webhook.url,
    });
    const { context, serviceWorker, extensionId } = browser;
    await context.grantPermissions(['clipboard-read', 'clipboard-write'], {
      origin: new URL(app.url).origin,
    });

    const page = await context.newPage();
    await page.goto(`${app.url}?token=PAGE_QUERY_SECRET_123#PAGE_FRAG_SECRET_456`);
    const cdp = await context.newCDPSession(page);

    // Pair via SAVE_SETTINGS, fetch targets, send a pin with private data, and verify diagnostics
    const saveResult = await serviceWorker.evaluate(async ({ url, token }) => {
      await chrome.storage.local.set({ foveoSettings: { serverUrl: url, token } });
      return true;
    }, { url: daemon.baseUrl, token: daemon.token });
    expect(saveResult).toBe(true);

    await serviceWorker.evaluate(() => chrome.action.openPopup());
    const popup = await inspectPopup(cdp, extensionId);
    await expect.poll(() => popup.evaluate('document.querySelector("#status-badge").textContent')).toBe('Hub ready');

    // Trigger targets fetch and a pin send via runtime messaging from the popup context
    await popup.evaluate(`(async () => {
      await chrome.runtime.sendMessage({ type: 'GET_TARGETS' });
      await chrome.runtime.sendMessage({
        type: 'SEND_PINS',
        payload: {
          url: 'https://private.example/account?api_key=EXT_QUERY_SECRET#EXT_FRAG_SECRET',
          title: 'EXT_PRIVATE_TITLE_SECRET',
          viewport: { width: 1280, height: 800, dpr: 1 },
          consoleErrors: [],
          networkErrors: [],
          captures: [],
          redactions: [],
          targetId: 'target-1',
          pins: [
            {
              id: 'pin-1',
              number: 1,
              note: 'EXT_PRIVATE_PIN_NOTE_SECRET',
              kind: 'element',
              x: 20,
              y: 20,
              scrollX: 0,
              scrollY: 0,
              viewport: { width: 1280, height: 800, dpr: 1 },
              element: {
                selector: '#secret-field',
                tag: 'input',
                classes: [],
                text: 'EXT_PRIVATE_DOM_SECRET',
                outerHtml: '<input value="EXT_PRIVATE_PASSWORD">',
                boundingBox: { x: 10, y: 10, width: 100, height: 30 },
                computedStyles: {},
              },
            },
          ],
        },
      });
    })()`);

    // Open Settings and verify the Copy diagnostics control fits cleanly and copies the report
    await popup.evaluate('document.querySelector("#settings-btn").click()');
    await expect.poll(() => popup.evaluate('document.querySelector("#config").hidden')).toBe(false);
    expect(await popup.accessible('button', 'Copy diagnostics')).toBe(true);
    await popup.fits('settings-diagnostics');

    await popup.evaluate('document.querySelector("#copy-diagnostics").click()');
    await expect.poll(() => popup.evaluate('document.querySelector("#diag-status").textContent')).toBe('Copied');

    await page.bringToFront();
    const copied = await page.evaluate(() => navigator.clipboard.readText());
    expect(copied).toContain('Foveo Extension Diagnostics');
    expect(copied).toContain('Eyes: connected');
    expect(copied).toContain('health check.ok');
    expect(copied).toContain('targets fetch.ok');
    expect(copied).toContain('pins send.ok');
    expect(copied).toContain('batchId="#1"');

    // Verify zero secret or page-content leakage in both copied report and raw storage
    const storedDiag = await serviceWorker.evaluate(async () => {
      const res = await chrome.storage.local.get('foveoDiagnostics');
      return res.foveoDiagnostics;
    });
    const combined = copied + '\n' + JSON.stringify(storedDiag);
    for (const secret of [
      daemon.token,
      'PAGE_QUERY_SECRET_123',
      'PAGE_FRAG_SECRET_456',
      'EXT_QUERY_SECRET',
      'EXT_FRAG_SECRET',
      'EXT_PRIVATE_TITLE_SECRET',
      'EXT_PRIVATE_PIN_NOTE_SECRET',
      'EXT_PRIVATE_DOM_SECRET',
      'EXT_PRIVATE_PASSWORD',
    ]) {
      expect(combined).not.toContain(secret);
    }

    // Verify ring buffer stays bounded to 200 entries even after bursts
    await serviceWorker.evaluate(async () => {
      const existing = ((await chrome.storage.local.get('foveoDiagnostics')).foveoDiagnostics as unknown[]) ?? [];
      const seeded = Array.from({ length: 200 }, (_, i) => ({
        ts: new Date(Date.now() - (200 - i) * 1000).toISOString(),
        level: 'info',
        area: 'health',
        event: 'seed.entry',
        detail: { idx: i },
      }));
      await chrome.storage.local.set({ foveoDiagnostics: [...existing.slice(-5), ...seeded] });
    });
    await serviceWorker.evaluate(() => chrome.action.openPopup());
    const popupAfter = await inspectPopup(cdp, extensionId);
    await popupAfter.evaluate(`chrome.runtime.sendMessage({ type: 'GET_TARGETS' })`);
    await expect.poll(async () => {
      return await serviceWorker.evaluate(async () => {
        const res = await chrome.storage.local.get('foveoDiagnostics');
        return Array.isArray(res.foveoDiagnostics) ? res.foveoDiagnostics.length : -1;
      });
    }).toBe(200);
  } finally {
    await browser?.close();
    await daemon?.stop();
    await webhook?.close();
    await app?.close();
    removeDirSafe(temp);
  }
});
