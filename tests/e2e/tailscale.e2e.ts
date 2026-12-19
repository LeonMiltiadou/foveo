import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import { sendBrowserNote } from './browser-inbox.js';
import { once } from 'node:events';
import http from 'node:http';
import https from 'node:https';
import { join } from 'node:path';
import { expect, test } from '@playwright/test';
import {
  getFreePort, launchChromiumWithExtension, makeTempDir, MINIMAL_PNG_DATA_URL,
  removeDirSafe, runBuiltCli, startBuiltDaemon, startSampleAppServer, testCertificate,
} from './helpers.js';
import { inspectPopup } from './toolbar.js';

test.skip(process.platform !== 'linux', 'Serve pairing verifies the Linux loopback socket owner');

async function startTailnet(trustedLogin?: string) {
  const home = makeTempDir('fvo-ts-');
  const socket = join(home, 'tailscaled.sock');
  const port = await getFreePort();
  let externalPort = await getFreePort();
  while (externalPort === port) externalPort = await getFreePort();
  const host = 'studio.tail.localhost';
  const authority = host + ':' + externalPort;
  const url = 'https://' + authority;
  const headers = {
    'x-forwarded-host': authority, 'x-forwarded-proto': 'https',
    'x-forwarded-for': '100.70.1.9', 'tailscale-user-login': 'Ada@example.test',
  };
  const handler = { Proxy: 'http://127.0.0.1:' + port };
  const config = {
    TCP: { [externalPort]: { HTTPS: true } },
    Web: { [authority]: { Handlers: { '/': handler } } },
    AllowFunnel: { [authority]: false },
  };
  const peer = {
    Name: 'laptop.tail.localhost.', ShareeNode: false, ComputedName: 'Laptop',
    Hostinfo: { ShareeNode: false },
  };
  const profile = { LoginName: 'ada@example.test' };
  const local = http.createServer((req, res) => {
    const target = new URL(req.url!, 'http://localhost');
    if (target.pathname === '/localapi/v0/serve-config') return res.end(JSON.stringify(config));
    if (target.pathname === '/localapi/v0/status') {
      return res.end(JSON.stringify({ BackendState: 'Running', Self: { DNSName: host + '.', UserID: 1 } }));
    }
    if (target.pathname === '/localapi/v0/whois' &&
        ['100.70.1.9:0', '[fd7a:115c:a1e0::3]:0'].includes(target.searchParams.get('addr')!)) {
      return res.end(JSON.stringify({ Node: peer, UserProfile: profile }));
    }
    res.writeHead(404).end();
  });
  local.listen(socket);
  await once(local, 'listening');
  const storeDir = join(home, 'store');
  const start = () => startBuiltDaemon({ homeDir: home, storeDir, port, tailscaleSocket: socket, trustedLogin });
  const daemon = await start();
  const restart = async () => {
    await daemon.stop();
    Object.assign(daemon, await start());
  };
  const env = { HOME: home, USERPROFILE: home, FOVEO_DIR: storeDir, FOVEO_PORT: String(port) };
  const pair = (extra: Record<string, string> = {}, label?: string) =>
    fetch(daemon.baseUrl + '/pair/tailscale', {
      method: 'POST', headers: { ...headers, ...extra }, body: label && JSON.stringify({ label }),
    });
  const identify = async (forwardedHost?: string) => {
    const result = await fetch(daemon.baseUrl + '/identify?challenge=0123456789abcdef', {
      headers: forwardedHost ? { ...headers, 'x-forwarded-host': forwardedHost } : {},
    });
    return (await result.json()).tailscalePair;
  };
  const close = async () => {
    await daemon.stop();
    local.close();
    removeDirSafe(home);
  };
  return { home, daemon, restart, local, env, url, headers, pair, identify, peer, profile, handler, config, authority, externalPort, close };
}

test('Serve issues a scoped device, accepts a capture and honors CLI revocation immediately', async () => {
  const { daemon, identify, pair, url, env, profile, config, authority, close } = await startTailnet('ADA@example.test');
  try {
    expect(await identify()).toBe(true);
    const response = await pair();
    expect(response.status).toBe(200);
    const { token, deviceId, label, ok, url: advertised } = await response.json();
    expect(ok && Boolean(token) && token !== daemon.token).toBe(true);
    expect(advertised).toBe(url);
    expect(label).toBe('Laptop');
    const headers = { 'X-Foveo-Token': token };
    const get = (path: string) => fetch(daemon.baseUrl + path, { headers });
    expect((await get('/health')).status).toBe(200);
    expect((await get('/devices')).status).toBe(401);
    const capture = await fetch(daemon.baseUrl + '/captures', {
      method: 'POST', headers, body: JSON.stringify({
        source: 'desktop', appName: 'Preview', windowTitle: 'Draft',
        captures: [{ screenshotDataUrl: MINIMAL_PNG_DATA_URL }], pins: [],
      }),
    });
    expect(capture.status).toBe(201);
    expect((await runBuiltCli(['devices'], env)).stdout).toContain(deviceId + '\tLaptop\t');
    expect((await runBuiltCli(['revoke', deviceId], env)).code).toBe(0);
    expect((await get('/health')).status).toBe(401);
    // Mac discovery omits :443. A public port on the same host must stay separate.
    const host = new URL(url).hostname;
    config.TCP[443] = { HTTPS: true };
    config.Web[host + ':443'] = config.Web[authority];
    config.AllowFunnel[authority] = true;
    expect(await identify(authority)).toBe(false);
    expect((await pair()).status).toBe(403);
    expect(await identify(host)).toBe(true);
    const second = await pair({
      'x-forwarded-host': host, 'x-forwarded-for': 'fd7a:115c:a1e0::3', 'content-type': 'application/json',
    }, '  Studio\nMac  ');
    expect(second.status).toBe(200);
    const mac = await second.json();
    expect(mac.label).toBe('Studio Mac');
    expect(mac.url).toBe('https://' + host);
    expect(mac.ok && Boolean(mac.token) && mac.token !== token && mac.token !== daemon.token).toBe(true);
    profile.LoginName = 'different@example.test';
    expect((await pair({ 'x-forwarded-host': host, 'tailscale-user-login': profile.LoginName })).status).toBe(403);
  } finally {
    await close();
  }
});

test('Serve fails closed on identity, route, origin and LocalAPI errors', async () => {
  const { daemon, pair, identify, peer, local, config, authority, externalPort, handler, close } = await startTailnet();
  try {
    const origin = 'chrome-extension://example';
    const preflight = await fetch(daemon.baseUrl + '/pair/tailscale', { method: 'OPTIONS', headers: { origin } });
    expect(preflight.status).toBe(204);
    expect(preflight.headers.get('access-control-allow-origin')).toBe(origin);
    for (const extra of [
      { origin: 'https://unrelated.example.test' }, { 'tailscale-user-login': 'other@example.test' },
      { 'x-forwarded-for': '203.0.113.1' }, { 'x-forwarded-for': '100.70.1.8' },
      { 'x-forwarded-for': '100.70.1.9, 203.0.113.1' }, { 'x-forwarded-host': 'elsewhere.test' },
      { 'x-forwarded-proto': 'http' }, { 'tailscale-funnel-request': '?1' },
    ]) {
      const result = await pair(extra);
      expect(result.status).toBe(403);
      expect((await result.json()).ok).toBe(false);
    }
    peer.ShareeNode = true;
    expect((await pair()).status).toBe(403);
    peer.ShareeNode = false;
    peer.Hostinfo.ShareeNode = true;
    expect((await pair()).status).toBe(403);
    peer.Hostinfo.ShareeNode = false;
    peer.Name = 'laptop.other.tail.localhost.';
    expect((await pair()).status).toBe(403);
    peer.Name = 'laptop.tail.localhost.';
    config.AllowFunnel[authority] = true;
    expect(await identify()).toBe(false);
    expect((await pair()).status).toBe(403);
    config.AllowFunnel[authority] = false;
    config.TCP[externalPort].HTTPS = false;
    expect(await identify()).toBe(false);
    expect((await pair()).status).toBe(403);
    config.TCP[externalPort].HTTPS = true;
    handler.Proxy += '0';
    expect(await identify()).toBe(false);
    expect((await pair()).status).toBe(403);
    handler.Proxy = 'http://localhost:' + daemon.port;
    expect(await identify()).toBe(true);
    local.close();
    local.closeAllConnections();
    expect(await identify()).toBe(false);
    expect((await pair()).status).toBe(403);
    const devices = await fetch(daemon.baseUrl + '/devices', { headers: { 'X-Foveo-Token': daemon.token } });
    expect((await devices.json()).devices).toHaveLength(0);
  } finally {
    await close();
  }
});

test('Repeated Tailscale attempts are bounded without locking out the owner', async () => {
  const { daemon, pair, close } = await startTailnet();
  try {
    for (let i = 0; i < 20; i++) {
      expect((await pair({ 'tailscale-user-login': '' })).status).toBe(403);
    }
    const limited = await pair();
    expect(limited.status).toBe(429);
    expect(Number(limited.headers.get('retry-after'))).toBeGreaterThan(0);
    const health = await fetch(daemon.baseUrl + '/health', { headers: { 'X-Foveo-Token': daemon.token } });
    expect(health.status).toBe(200);
  } finally {
    await close();
  }
});

test('Chrome connects in one click through HTTPS and falls back when Serve denies pairing', async () => {
  const { home, daemon, headers, url, peer, externalPort, close, env } = await startTailnet();
  const { tls, fingerprint } = testCertificate(home);
  let attempts = 0;
  const proxy = https.createServer(tls, (req, res) => {
    if (req.url === '/pair/tailscale') attempts++;
    const upstream = http.request(daemon.baseUrl + req.url, {
      method: req.method, headers: { ...req.headers, ...headers },
    }, reply => {
      res.writeHead(reply.statusCode!, reply.headers);
      reply.pipe(res);
    });
    upstream.on('error', () => res.destroy());
    req.pipe(upstream);
  });
  proxy.listen(externalPort, '127.0.0.1');
  await once(proxy, 'listening');
  const app = await startSampleAppServer();
  const browser = await launchChromiumWithExtension(join(home, 'profile'), 1, fingerprint);
  try {
    const page = await browser.context.newPage();
    await page.goto(app.url);
    const cdp = await browser.context.newCDPSession(page);
    await browser.serviceWorker.evaluate(() => chrome.action.openPopup());
    let popup = await inspectPopup(cdp, browser.extensionId);
    const status = () => popup.evaluate('document.querySelector("#status-badge").textContent');
    const enter = () => popup.evaluate(`(() => {
      const field = document.querySelector('#server-url');
      field.value = ${JSON.stringify(url)};
      field.dispatchEvent(new Event('input', { bubbles: true }));
    })()`);
    const connect = () => popup.evaluate('document.querySelector("#save-btn").click()');
    const ready = () => expect.poll(() => popup.evaluate('document.querySelector("#save-btn").innerText')).toBe('Connect');
    await expect.poll(status).toBe('Not connected');
    await popup.evaluate('document.querySelector("#settings-btn").click()');
    await popup.evaluate('document.querySelector("#connection summary").click()');
    await enter();
    await ready();
    expect(attempts).toBe(0);
    expect(await popup.evaluate('document.querySelectorAll("input:required").length')).toBe(1);
    await popup.fits('tailscale-connect');
    await connect();
    await expect.poll(status).toBe('Hub ready');
    expect(attempts).toBe(1);
    expect(await popup.evaluate('document.querySelector("#server-url").value')).toBe(url);
    await popup.fits('tailscale-connected');
    const listed = await runBuiltCli(['devices'], env);
    const id = listed.stdout.split('\n')[1].split('\t')[0];
    expect((await runBuiltCli(['revoke', id], env)).code).toBe(0);
    await popup.evaluate('window.close()');
    await expect.poll(async () => (await cdp.send('Target.getTargets')).targetInfos
      .some(t => t.url === `chrome-extension://${browser.extensionId}/popup.html`)).toBe(false);
    await browser.serviceWorker.evaluate(() => chrome.action.openPopup());
    popup = await inspectPopup(cdp, browser.extensionId);
    await expect.poll(status).toBe('Pair again');
    await popup.evaluate('document.querySelector("#settings-btn").click()');
    await popup.evaluate('document.querySelector("#connection summary").click()');
    expect(await popup.evaluate('document.querySelector("#server-url").value')).toBe(url);
    await ready();
    peer.ShareeNode = true;
    await connect();
    await expect.poll(() => popup.evaluate('document.querySelector("#code-input").offsetHeight')).toBeGreaterThan(0);
    expect(attempts).toBe(2);
    expect(await popup.evaluate('document.querySelector("#save-feedback").textContent')).toContain('Try a code');
    await popup.fits('tailscale-fallback');
    await popup.evaluate('document.querySelector("#switch-method").click()');
    expect(await popup.evaluate('document.querySelector("#token-input").offsetHeight')).toBeGreaterThan(0);
  } finally {
    await browser.close();
    proxy.close();
    await app.close();
    await close();
  }
});

test('a remote Inbox distinguishes a copied link from browser delivery after restart', async () => {
  test.setTimeout(90_000);
  const { home, daemon, headers, url, pair, restart, externalPort, close } = await startTailnet();
  const { tls, fingerprint } = testCertificate(home);
  let redemptions = 0;
  let offline = false;
  const proxy = https.createServer(tls, (req, res) => {
    if (req.url === '/pair/redeem') redemptions++;
    if (offline) return res.destroy();
    const upstream = http.request(daemon.baseUrl + req.url, {
      method: req.method, headers: { ...req.headers, ...headers },
    }, reply => {
      res.writeHead(reply.statusCode!, reply.headers);
      reply.pipe(res);
    });
    upstream.on('error', () => res.destroy());
    req.pipe(upstream);
  });
  proxy.listen(externalPort, '127.0.0.1');
  await once(proxy, 'listening');
  const app = await startSampleAppServer();
  const profile = join(home, 'disposable');
  let browser = await launchChromiumWithExtension(profile, 1, fingerprint);
  const agent = new Client({ name: 'Inbox reader', version: '1' });
  try {
    const token = (await (await pair()).json()).token;
    expect(Boolean(token && token !== daemon.token)).toBe(true);
    const post = async (path: string, body: unknown, auth = token) => {
      const response = await fetch(daemon.baseUrl + path, { method: 'POST',
        headers: { 'X-Foveo-Token': auth, 'Content-Type': 'application/json' }, body: JSON.stringify(body) });
      return response.json();
    };
    const create = () => post('/pair/create', { browser: true });
    const copied = await create();
    const opened = await create();
    await agent.connect(new StreamableHTTPClientTransport(new URL(daemon.baseUrl + '/mcp'), {
      requestInit: { headers: { Authorization: 'Bearer ' + token } },
    }));
    const first = 'Align this invoice with the blue heading';
    const second = 'Leave a margin for the printed copy';
    await sendBrowserNote(browser, app.url, url, first, url + '/pair#' + opened.nonce);
    await browser.close();
    browser = await launchChromiumWithExtension(profile, 1, fingerprint);
    await sendBrowserNote(browser, app.url, url, second);
    expect(redemptions).toBe(1);
    for (const [index, note] of [first, second].entries()) {
      const reply = await agent.callTool({ name: 'get_pins', arguments: { batchId: '#' + (index + 1), includeScreenshot: true } });
      const parts = reply.content as Array<{ type: string; text?: string; data?: string }>;
      expect(parts.some(p => p.type === 'text' && p.text?.includes(note))).toBe(true);
      expect(parts.some(p => p.type === 'image' && (p.data?.length ?? 0) > 5000)).toBe(true);
    }
    const status = (link: { browserReceipt: string }, auth = token) =>
      post('/pair/status', { browserReceipt: link.browserReceipt }, auth);
    const delivered = await status(opened);
    expect(delivered).toMatchObject({ state: 'sent', batchId: '#2' });
    expect(Math.abs(delivered.receivedAtMs - Date.now())).toBeLessThan(90_000);
    expect((await status(copied)).state).toBe('pending');
    await sendBrowserNote(browser, app.url, url, 'This must stay offline', undefined, () => { offline = true; });
    const check = await browser.context.newPage();
    await check.goto('chrome-extension://' + browser.extensionId + '/popup.html');
    await expect(check.locator('#status-badge')).toHaveText('Hub offline');
    offline = false;
    await agent.close();
    await restart();
    await check.reload();
    await expect(check.locator('#status-badge')).toHaveText('Hub ready');
    await check.close();
    expect(await status(opened)).toEqual(delivered);
    expect((await status(copied)).state).toBe('missing');
    const wrong = await startBuiltDaemon({ homeDir: home, storeDir: join(home, 'elsewhere'), port: await getFreePort() });
    try {
      const wrongHeaders = { 'X-Foveo-Token': wrong.token };
      const reply = await fetch(wrong.baseUrl + '/pair/status', { method: 'POST', headers: wrongHeaders,
        body: JSON.stringify({ browserReceipt: opened.browserReceipt }) });
      expect((await reply.json()).state).toBe('missing');
      const pins = await fetch(wrong.baseUrl + '/pins', { headers: wrongHeaders });
      expect(pins.ok).toBe(true);
      expect(await pins.text()).not.toContain(first);
    } finally { await wrong.stop(); }
    expect((await status(opened, (await (await pair()).json()).token)).state).toBe('missing');
    const admin = { 'X-Foveo-Token': daemon.token };
    const list = await (await fetch(daemon.baseUrl + '/devices', { headers: admin })).json();
    const devices = list.devices.filter((d: { label: string }) => d.label === 'Browser');
    expect(devices.length).toBe(1);
    expect((await fetch(daemon.baseUrl + '/devices/' + devices[0].id, { method: 'DELETE', headers: admin })).ok).toBe(true);
    expect((await status(opened)).state).toBe('missing');
    const popup = await browser.context.newPage();
    await popup.goto('chrome-extension://' + browser.extensionId + '/popup.html');
    await expect(popup.locator('#status-badge')).toHaveText('Pair again');
    expect(redemptions).toBe(1);
  } finally {
    await agent.close();
    await browser.close();
    await app.close();
    proxy.close();
    await close();
  }
});
