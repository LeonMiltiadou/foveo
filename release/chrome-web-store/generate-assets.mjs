#!/usr/bin/env node
// Generate Chrome Web Store screenshots (1280x800) and small promo tile (440x280)
// from the real built Foveo Chrome extension, live MCP daemon, and built website.
import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { chromium } from '@playwright/test';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import { preview } from 'vite';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '..', '..');
const screenshotsDir = path.join(__dirname, 'screenshots');
const extDist = path.join(repoRoot, 'packages', 'extension', 'dist');
const mcpCli = path.join(repoRoot, 'packages', 'mcp', 'dist', 'cli.js');
const webDist = path.join(repoRoot, 'apps', 'web', 'dist');

// Re-invoke under xvfb-run automatically on headless Linux
if (process.platform === 'linux' && !process.env.DISPLAY) {
  const hasXvfb = spawnSync('which', ['xvfb-run'], { stdio: 'ignore' }).status === 0;
  if (!hasXvfb) {
    process.stderr.write('ERROR: Headless Linux requires xvfb-run to render Chrome extension screenshots.\n');
    process.exit(1);
  }
  const res = spawnSync(
    'xvfb-run',
    ['-a', '--server-args=-screen 0 1440x960x24', process.execPath, fileURLToPath(import.meta.url)],
    { cwd: repoRoot, stdio: 'inherit', env: process.env },
  );
  process.exit(res.status ?? 1);
}

if (!fs.existsSync(path.join(extDist, 'manifest.json')) || !fs.existsSync(mcpCli) || !fs.existsSync(path.join(webDist, 'index.html'))) {
  process.stderr.write('Missing built artifacts. Run `npm run build:all` first.\n');
  process.exit(1);
}

fs.mkdirSync(screenshotsDir, { recursive: true });

function getFreePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.unref();
    srv.on('error', reject);
    srv.listen(0, '127.0.0.1', () => {
      const addr = srv.address();
      const port = typeof addr === 'object' && addr ? addr.port : 0;
      srv.close((err) => (err ? reject(err) : port === 47832 ? resolve(getFreePort()) : resolve(port)));
    });
  });
}

function parsePngInfo(buf) {
  const sig = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  if (buf.length < 26 || !buf.subarray(0, 8).equals(sig)) {
    throw new Error('Invalid PNG signature');
  }
  return {
    width: buf.readUInt32BE(16),
    height: buf.readUInt32BE(20),
    bitDepth: buf.readUInt8(24),
    colorType: buf.readUInt8(25), // 2 = 24-bit RGB
  };
}

async function startDaemon(tempDir, port) {
  const storeDir = path.join(tempDir, 'store');
  const proc = spawn(process.execPath, [mcpCli, '--daemon', '--port', String(port)], {
    env: {
      ...process.env,
      HOME: tempDir,
      USERPROFILE: tempDir,
      FOVEO_DIR: storeDir,
      FOVEO_PORT: String(port),
      FOVEO_TAILSCALE_SOCKET: path.join(tempDir, 'no-tailscaled.sock'),
    },
    stdio: ['ignore', 'pipe', 'pipe'],
  });

  const baseUrl = `http://127.0.0.1:${port}`;
  const configPath = path.join(storeDir, 'config.json');
  const deadline = Date.now() + 15_000;
  let token = '';
  while (Date.now() < deadline) {
    if (!token && fs.existsSync(configPath)) {
      try {
        token = JSON.parse(fs.readFileSync(configPath, 'utf8')).token || '';
      } catch {
        // wait for atomic write
      }
    }
    if (token) {
      try {
        const res = await fetch(`${baseUrl}/health`, { headers: { Authorization: `Bearer ${token}` } });
        if (res.ok) {
          return {
            baseUrl,
            token,
            stop: () =>
              new Promise((resolve) => {
                if (proc.exitCode !== null) return resolve();
                proc.once('exit', () => resolve());
                proc.kill('SIGTERM');
              }),
          };
        }
      } catch {
        // retry
      }
    }
    await new Promise((r) => setTimeout(r, 80));
  }
  proc.kill('SIGKILL');
  throw new Error('Timed out starting Foveo MCP daemon');
}

const CHECKOUT_PAGE_HTML = `<!doctype html>
<html lang="en">
<head>
  <meta charset="UTF-8" />
  <title>Meridian Checkout</title>
  <style>
    * { box-sizing: border-box; }
    body {
      margin: 0;
      font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", system-ui, sans-serif;
      background: #f6f7f9;
      color: #18181b;
      -webkit-font-smoothing: antialiased;
    }
    .topbar {
      height: 60px;
      padding: 0 44px;
      background: #ffffff;
      border-bottom: 1px solid #e4e4e7;
      display: flex;
      align-items: center;
      justify-content: space-between;
    }
    .logo { font-weight: 680; font-size: 17px; letter-spacing: -0.03em; display: flex; align-items: center; gap: 10px; }
    .logo-dot { width: 11px; height: 11px; border-radius: 3px; background: #18181b; }
    .crumbs { font-size: 13px; color: #71717a; display: flex; gap: 10px; align-items: center; }
    .crumbs b { color: #18181b; font-weight: 580; }
    .wrap {
      max-width: 1120px;
      margin: 34px auto;
      padding: 0 36px;
      display: grid;
      grid-template-columns: 1.25fr 0.95fr;
      gap: 28px;
      align-items: start;
    }
    .card {
      background: #ffffff;
      border: 1px solid #e4e4e7;
      border-radius: 18px;
      padding: 28px 30px;
      box-shadow: 0 2px 10px rgba(0, 0, 0, 0.03);
    }
    .card-head {
      display: flex;
      align-items: center;
      justify-content: space-between;
      margin-bottom: 18px;
    }
    h1 { margin: 0; font-size: 22px; font-weight: 640; letter-spacing: -0.03em; }
    #plan-badge {
      font-size: 12px;
      font-weight: 600;
      padding: 3px 8px;
      border-radius: 999px;
      background: #f4f4f5;
      color: #a1a1aa;
      border: 1px solid #e4e4e7;
    }
    .sub { margin: 0 0 22px; color: #71717a; font-size: 14px; line-height: 1.5; }
    .field-grid { display: grid; grid-template-columns: 1fr 1fr; gap: 14px; margin-bottom: 18px; }
    .field label { display: block; font-size: 12px; font-weight: 560; color: #52525b; margin-bottom: 6px; }
    .input {
      height: 40px;
      padding: 0 12px;
      border-radius: 10px;
      border: 1px solid #d4d4d8;
      background: #fafafa;
      display: flex;
      align-items: center;
      font-size: 13.5px;
      color: #18181b;
    }
    .promo-row {
      display: flex;
      align-items: flex-start;
      gap: 12px;
      margin-top: 20px;
      padding-top: 20px;
      border-top: 1px solid #f1f1f4;
    }
    .promo-row .input { flex: 1; height: 42px; color: #71717a; }
    #pay-btn {
      height: 34px;
      padding: 0 18px;
      border-radius: 10px;
      border: 0;
      background: #18181b;
      color: #ffffff;
      font: 600 13.5px/1 inherit;
      cursor: pointer;
    }
    .summary h2 { margin: 0 0 18px; font-size: 17px; font-weight: 630; letter-spacing: -0.02em; }
    .line { display: flex; justify-content: space-between; font-size: 14px; color: #52525b; padding: 9px 0; }
    .line b { color: #18181b; font-weight: 560; }
    .total {
      margin-top: 12px;
      padding-top: 16px;
      border-top: 1px solid #e4e4e7;
      display: flex;
      justify-content: space-between;
      align-items: baseline;
    }
    .total span { font-size: 14px; font-weight: 600; }
    #summary-total { font-size: 24px; font-weight: 680; letter-spacing: -0.03em; transform: translateY(5px); display: inline-block; }
    .seats {
      margin-top: 20px;
      padding: 14px 16px;
      border-radius: 12px;
      background: #f8fafc;
      border: 1px solid #e2e8f0;
      font-size: 13px;
      color: #475569;
      line-height: 1.45;
    }
  </style>
</head>
<body>
  <header class="topbar">
    <div class="logo"><span class="logo-dot"></span> Meridian Studio</div>
    <div class="crumbs">Workspace <span>/</span> <b>Team Plan Checkout</b></div>
  </header>
  <main class="wrap">
    <section class="card">
      <div class="card-head">
        <h1>Billing &amp; Seat Allocation</h1>
        <span id="plan-badge">Annual Studio</span>
      </div>
      <p class="sub">Includes 12 collaborative seats, unlimited local previews, and shared design tokens.</p>
      <div class="field-grid">
        <div class="field">
          <label>Organization</label>
          <div class="input">Northwind Design Co.</div>
        </div>
        <div class="field">
          <label>Billing cycle</label>
          <div class="input">Annual (save 20%)</div>
        </div>
      </div>
      <div class="field">
        <label>Payment method</label>
        <div class="input">Visa ending in 4242 · Expires 09/29</div>
      </div>
      <div class="promo-row">
        <div class="input">Enter credit or partner code</div>
        <button id="pay-btn" type="button">Confirm &amp; Upgrade</button>
      </div>
    </section>

    <aside class="card summary">
      <h2>Order Summary</h2>
      <div class="line"><span>12 Studio seats × $18</span><b>$216.00</b></div>
      <div class="line"><span>Annual team discount</span><b>-$43.20</b></div>
      <div class="line"><span>Estimated tax (VAT)</span><b>$0.00</b></div>
      <div class="total">
        <span>Due today</span>
        <strong id="summary-total">$172.80</strong>
      </div>
      <div class="seats">
        Instant activation. Receipt and invoice PDF are generated locally for your finance team.
      </div>
    </aside>
  </main>
</body>
</html>`;

const CREDENTIALS_PAGE_HTML = `<!doctype html>
<html lang="en">
<head>
  <meta charset="UTF-8" />
  <title>API & Webhooks</title>
  <style>
    * { box-sizing: border-box; }
    body {
      margin: 0;
      font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", system-ui, sans-serif;
      background: #111215;
      color: #f4f4f5;
      -webkit-font-smoothing: antialiased;
    }
    .topbar {
      height: 58px;
      padding: 0 44px;
      background: #17181c;
      border-bottom: 1px solid rgba(255,255,255,0.08);
      display: flex;
      align-items: center;
      justify-content: space-between;
    }
    .logo { font-weight: 660; font-size: 16px; letter-spacing: -0.02em; display: flex; align-items: center; gap: 10px; }
    .dot { width: 9px; height: 9px; border-radius: 50%; background: #2fa85a; }
    .env-pill { font-size: 12px; padding: 4px 10px; border-radius: 999px; background: rgba(255,255,255,0.06); color: #a1a1aa; }
    .wrap { max-width: 980px; margin: 38px auto; padding: 0 32px; display: grid; gap: 22px; }
    .panel {
      background: #191a1f;
      border: 1px solid rgba(255,255,255,0.09);
      border-radius: 18px;
      padding: 26px 30px;
      box-shadow: 0 14px 36px rgba(0,0,0,0.35);
    }
    .panel-head {
      display: flex;
      align-items: flex-start;
      justify-content: space-between;
      gap: 20px;
      margin-bottom: 20px;
    }
    h1 { margin: 0 0 6px; font-size: 21px; font-weight: 640; letter-spacing: -0.025em; }
    .muted { margin: 0; font-size: 13.5px; color: #a1a1aa; }
    #rotate-btn {
      width: 118px;
      padding: 8px 12px;
      border-radius: 10px;
      border: 1px solid rgba(255,255,255,0.16);
      background: #24262d;
      color: #f4f4f5;
      font: 600 13px/1.25 inherit;
      cursor: pointer;
      text-align: center;
    }
    .secret-row {
      display: flex;
      align-items: center;
      justify-content: space-between;
      padding: 15px 18px;
      border-radius: 12px;
      background: #121317;
      border: 1px solid rgba(255,255,255,0.07);
    }
    .secret-row + .secret-row { margin-top: 12px; }
    .label { font-size: 11.5px; text-transform: uppercase; letter-spacing: 0.07em; color: #a1a1aa; margin-bottom: 5px; }
    code {
      display: inline-block;
      font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
      font-size: 14px;
      color: #7dd3fc;
      background: #090a0d;
      padding: 6px 12px;
      border-radius: 7px;
      border: 1px solid rgba(125,211,252,0.2);
    }
    .stamp { font-size: 12.5px; color: #71717a; }
  </style>
</head>
<body>
  <header class="topbar">
    <div class="logo"><span class="dot"></span> Meridian Developer Console</div>
    <span class="env-pill">Production Environment</span>
  </header>
  <main class="wrap">
    <section class="panel">
      <div class="panel-head">
        <div>
          <h1>API Keys &amp; Webhook Secrets</h1>
          <p class="muted">Mask live credentials before sharing screenshots.</p>
        </div>
        <button id="rotate-btn" type="button">Rotate Signing Key</button>
      </div>
      <div class="secret-row">
        <div>
          <div class="label">Live Secret Token</div>
          <code id="secret-one">EXAMPLE_TOKEN_REDACTED_DEMO_01</code>
        </div>
        <span class="stamp">Last used 4m ago</span>
      </div>
      <div class="secret-row">
        <div>
          <div class="label">Webhook Signing Secret</div>
          <code id="secret-two">EXAMPLE_WEBHOOK_REDACTED_DEMO_02</code>
        </div>
        <span class="stamp">Active · TLS 1.3</span>
      </div>
    </section>
  </main>
</body>
</html>`;

async function startSampleServer() {
  const srv = http.createServer((req, res) => {
    res.statusCode = 200;
    res.setHeader('Content-Type', 'text/html; charset=utf-8');
    if (req.url?.startsWith('/credentials')) {
      res.end(CREDENTIALS_PAGE_HTML);
    } else if (req.url?.startsWith('/pricing')) {
      res.end(CHECKOUT_PAGE_HTML.replace('<title>Meridian Checkout</title>', '<title>Pricing Header</title>'));
    } else {
      res.end(CHECKOUT_PAGE_HTML);
    }
  });
  await new Promise((resolve) => srv.listen(0, '127.0.0.1', resolve));
  const port = srv.address().port;
  return {
    baseUrl: `http://127.0.0.1:${port}`,
    close: () => new Promise((resolve) => srv.close(() => resolve())),
  };
}

const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), 'fvo-cws-assets-'));
const daemonPort = await getFreePort();
const daemon = await startDaemon(tempDir, daemonPort);
const sample = await startSampleServer();
const webServer = await preview({
  root: path.join(repoRoot, 'apps', 'web'),
  preview: { host: '127.0.0.1', port: await getFreePort(), strictPort: true },
});
const webUrl = webServer.resolvedUrls.local[0];

const context = await chromium.launchPersistentContext(path.join(tempDir, 'profile'), {
  headless: false,
  deviceScaleFactor: 1,
  viewport: { width: 1280, height: 800 },
  args: [
    `--disable-extensions-except=${extDist}`,
    `--load-extension=${extDist}`,
    '--no-sandbox',
    '--disable-setuid-sandbox',
    '--disable-dev-shm-usage',
    '--hide-scrollbars',
  ],
});

try {
  let [serviceWorker] = context.serviceWorkers();
  if (!serviceWorker) {
    serviceWorker = await context.waitForEvent('serviceworker', { timeout: 15_000 });
  }
  const extensionId = new URL(serviceWorker.url()).host;

  // Pair extension with live built daemon via real 1-click /pair/create flow
  const pairRes = await fetch(`${daemon.baseUrl}/pair/create`, {
    method: 'POST',
    headers: { 'X-Foveo-Token': daemon.token },
  });
  const { pairUrl } = await pairRes.json();
  const pairPage = await context.newPage();
  await pairPage.goto(pairUrl);
  await pairPage.locator('#fvo-pair-root[data-state="paired"]').waitFor({ timeout: 10_000 });
  await pairPage.close();

  const helperPopup = await context.newPage();
  await helperPopup.goto(`chrome-extension://${extensionId}/popup.html`);
  await helperPopup.locator('#status-badge.is-connected').waitFor({ timeout: 10_000 });

  // ---------------------------------------------------------------------------
  // Screenshot 01: Pin Mode live on a page (1280x800)
  // ---------------------------------------------------------------------------
  const page1 = await context.newPage();
  await page1.setViewportSize({ width: 1280, height: 800 });
  await page1.goto(`${sample.baseUrl}/checkout`);
  await page1.bringToFront();
  await helperPopup.evaluate(() => chrome.runtime.sendMessage({ type: 'TOGGLE_ACTIVE_TAB' }));
  await page1.locator('.fvo-dock').waitFor({ state: 'visible' });

  const note1 = page1.getByRole('textbox', { name: 'Pin note' });
  await page1.locator('#pay-btn').click();
  await note1.fill('Match button height with the promo code input');
  await note1.press('Enter');

  await page1.locator('#plan-badge').click();
  await note1.fill('Darken badge text for AA contrast');
  await note1.press('Enter');

  await page1.locator('#summary-total').click();
  await note1.fill('Align total baseline with Due today label');
  await note1.press('Enter');
  // Re-open pin #3 so dock shows "3 pins" + enabled "Send to Agent" AND structured popover is open!
  await page1.getByRole('button', { name: 'Edit pin 3' }).click();
  await page1.evaluate(() => {
    const active = document.querySelector('#foveo-root')?.shadowRoot?.activeElement;
    if (active && 'setSelectionRange' in active) {
      const len = active.value.length;
      active.setSelectionRange(len, len);
    }
  });
  await page1.mouse.move(640, 20);
  await page1.waitForTimeout(150);
  const shot1Path = path.join(screenshotsDir, '01-pin-mode.png');
  await page1.screenshot({ path: shot1Path, animations: 'disabled' });

  // Close popover and send batch #1 to live MCP daemon for Screenshot 03's inbox!
  await note1.press('Enter');
  await page1.locator('.fvo-send-btn').click();
  await page1.locator('.fvo-dock').waitFor({ state: 'hidden', timeout: 10_000 });

  // ---------------------------------------------------------------------------
  // Screenshot 02: Irreversible secret redaction + structured pin note (1280x800)
  // ---------------------------------------------------------------------------
  const page2 = await context.newPage();
  await page2.setViewportSize({ width: 1280, height: 800 });
  await page2.emulateMedia({ colorScheme: 'dark' });
  await page2.goto(`${sample.baseUrl}/credentials`);
  await page2.bringToFront();
  await helperPopup.evaluate(() => chrome.runtime.sendMessage({ type: 'TOGGLE_ACTIVE_TAB' }));
  await page2.locator('.fvo-dock').waitFor({ state: 'visible' });

  // Drag opaque redaction blocks completely over both secret code boxes
  await page2.getByRole('button', { name: 'Redact', exact: true }).click();
  for (const sel of ['#secret-one', '#secret-two']) {
    const box = await page2.locator(sel).boundingBox();
    await page2.mouse.move(box.x - 6, box.y - 5);
    await page2.mouse.down();
    await page2.mouse.move(box.x + box.width + 8, box.y + box.height + 5, { steps: 6 });
    await page2.mouse.up();
  }

  // Switch back to Pin tool, save pin #1 so dock shows "1 pin" + enabled "Send to Agent", then reopen pin #1
  await page2.getByRole('button', { name: 'Pin', exact: true }).click();
  const note2 = page2.getByRole('textbox', { name: 'Pin note' });
  await page2.locator('#rotate-btn').click();
  await note2.fill('Keep Rotate Signing Key on a single line');
  await note2.press('Enter');
  await page2.getByRole('button', { name: 'Edit pin 1' }).click();
  await page2.evaluate(() => {
    const active = document.querySelector('#foveo-root')?.shadowRoot?.activeElement;
    if (active && 'setSelectionRange' in active) {
      const len = active.value.length;
      active.setSelectionRange(len, len);
    }
  });
  await page2.mouse.move(120, 20);
  await page2.waitForTimeout(150);
  const shot2Path = path.join(screenshotsDir, '02-redaction.png');
  await page2.screenshot({ path: shot2Path, animations: 'disabled' });

  // Save and send batch #2 to live daemon
  await note2.press('Enter');
  await page2.locator('.fvo-send-btn').click();
  await page2.locator('.fvo-dock').waitFor({ state: 'hidden', timeout: 10_000 });
  await page2.close();

  // Send batch #3 so Recent AI Inbox has all 3 real lifecycle states: Queued, Read, Resolved!
  const page3 = await context.newPage();
  await page3.setViewportSize({ width: 1280, height: 800 });
  await page3.goto(`${sample.baseUrl}/pricing`);
  await page3.bringToFront();
  await helperPopup.evaluate(() => chrome.runtime.sendMessage({ type: 'TOGGLE_ACTIVE_TAB' }));
  await page3.locator('.fvo-dock').waitFor({ state: 'visible' });
  await page3.locator('h1').click();
  const note3 = page3.getByRole('textbox', { name: 'Pin note' });
  await note3.fill('Check heading weight against design spec');
  await note3.press('Enter');
  await page3.locator('.fvo-send-btn').click();
  await page3.locator('.fvo-dock').waitFor({ state: 'hidden', timeout: 10_000 });
  await page3.close();

  // Connect real MCP client ("Claude Code") to resolve Batch #1 and read Batch #2!
  const mcpClient = new Client({ name: 'Claude Code', version: '1.0.0' });
  await mcpClient.connect(
    new StreamableHTTPClientTransport(new URL(`${daemon.baseUrl}/mcp`), {
      requestInit: { headers: { Authorization: `Bearer ${daemon.token}` } },
    }),
  );
  await mcpClient.callTool({ name: 'get_pins', arguments: { batchId: '#1', includeScreenshot: false } });
  await mcpClient.callTool({
    name: 'resolve_pins',
    arguments: { batchId: '#1', resolution: 'Aligned button height, contrast, and summary total baseline' },
  });
  await mcpClient.callTool({ name: 'get_pins', arguments: { batchId: '#2', includeScreenshot: false } });
  await mcpClient.close();

  // ---------------------------------------------------------------------------
  // Screenshot 03: Connected popup + Recent AI Inbox over live workspace (1280x800)
  // ---------------------------------------------------------------------------
  await page1.bringToFront();
  await page1.mouse.move(20, 20);
  await page1.waitForTimeout(150);
  const bgWorkspacePng = (await page1.screenshot({ animations: 'disabled' })).toString('base64');

  // Capture the real connected popup.html rendered in Chromium at 2x crispness
  const hiDpiBrowser = await chromium.launch();
  let popupPngBase64 = '';
  let popupW = 360;
  let popupH = 310;
  try {
    // Capture real popup from the paired extension tab itself with integer pixel clip (zero resampling blur)
    await helperPopup.setViewportSize({ width: 360, height: 520 });
    await helperPopup.reload();
    await helperPopup.locator('#status-badge.is-connected').waitFor({ timeout: 10_000 });
    await helperPopup.locator('#receipts > div').nth(2).waitFor({ timeout: 10_000 });
    await helperPopup.waitForTimeout(150);
    const appBox = await helperPopup.locator('main.app').boundingBox();
    popupW = Math.round(appBox.width);
    popupH = Math.ceil(appBox.height);
    const popupBuf = await helperPopup.screenshot({
      animations: 'disabled',
      clip: { x: 0, y: 0, width: popupW, height: popupH },
    });
    popupPngBase64 = popupBuf.toString('base64');

    const foveoSvg = fs.readFileSync(path.join(repoRoot, 'packages', 'extension', 'public', 'icons', 'foveo.svg'), 'utf8');
    const composePage = await hiDpiBrowser.newPage({ viewport: { width: 1280, height: 800 }, deviceScaleFactor: 1 });
    await composePage.setContent(`<!doctype html>
      <html>
      <head>
        <style>
          * { box-sizing: border-box; }
          body {
            margin: 0;
            width: 1280px;
            height: 800px;
            overflow: hidden;
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif;
            background: #e5e7eb;
          }
          .chrome-bar {
            height: 52px;
            padding: 0 18px;
            background: #f3f3f6;
            border-bottom: 1px solid rgba(0,0,0,0.1);
            display: flex;
            align-items: center;
            gap: 14px;
          }
          .lights { display: flex; gap: 8px; margin-right: 6px; }
          .lights i { width: 12px; height: 12px; border-radius: 50%; display: block; }
          .lights i:nth-child(1) { background: #ff5f57; }
          .lights i:nth-child(2) { background: #febc2e; }
          .lights i:nth-child(3) { background: #28c840; }
          .omnibox {
            flex: 1;
            height: 32px;
            padding: 0 14px;
            border-radius: 999px;
            background: #ffffff;
            border: 1px solid rgba(0,0,0,0.09);
            display: flex;
            align-items: center;
            font-size: 13px;
            color: #52525b;
          }
          .ext-pill {
            height: 32px;
            padding: 0 10px;
            border-radius: 9px;
            background: #e4e4e9;
            border: 1px solid rgba(0,0,0,0.1);
            display: flex;
            align-items: center;
            gap: 7px;
            font-size: 12.5px;
            font-weight: 600;
            color: #1d1d1f;
          }
          .ext-pill svg { width: 18px; height: 18px; }
          .viewport {
            position: relative;
            width: 1280px;
            height: 748px;
            overflow: hidden;
          }
          .bg-shot {
            width: 1280px;
            height: 800px;
            object-fit: cover;
            object-position: top left;
            display: block;
          }
          .scrim {
            position: absolute;
            inset: 0;
            background: rgba(15, 23, 42, 0.08);
          }
          .popup-shell {
            position: absolute;
            top: 12px;
            right: 18px;
            width: ${popupW}px;
            height: ${popupH}px;
            border-radius: 14px;
            overflow: hidden;
            box-shadow: 0 0 0 1px rgba(0, 0, 0, 0.14), 0 24px 60px rgba(0, 0, 0, 0.22), 0 4px 14px rgba(0, 0, 0, 0.08);
            background: #fbfbfd;
          }
          .popup-shell img {
            display: block;
            width: ${popupW}px;
            height: ${popupH}px;
          }
        </style>
      </head>
      <body>
        <div class="chrome-bar">
          <div class="lights"><i></i><i></i><i></i></div>
          <div class="omnibox">meridian.example/checkout</div>
          <div class="ext-pill">${foveoSvg}<span>Foveo</span></div>
        </div>
        <div class="viewport">
          <img class="bg-shot" src="data:image/png;base64,${bgWorkspacePng}" alt="" />
          <div class="scrim"></div>
          <div class="popup-shell">
            <img src="data:image/png;base64,${popupPngBase64}" alt="Foveo popup" />
          </div>
        </div>
      </body>
      </html>`);
    await composePage.screenshot({
      path: path.join(screenshotsDir, '03-popup-inbox.png'),
      animations: 'disabled',
    });
    await composePage.close();

    // -------------------------------------------------------------------------
    // Screenshot 04: Foveo tactile landing page & playable demo (1280x800)
    // -------------------------------------------------------------------------
    const webPage = await hiDpiBrowser.newPage({ viewport: { width: 1280, height: 800 }, deviceScaleFactor: 1 });
    await webPage.goto(webUrl);
    await webPage.evaluate(() => document.fonts.ready);
    const demo = webPage.getByRole('region', { name: 'Interactive demo' });
    await demo.locator('#price').click();
    await demo.getByRole('textbox', { name: 'Pin note' }).press('Enter');
    await demo.locator('#checkout').click();
    await demo.getByRole('textbox', { name: 'Pin note' }).press('Enter');
    await demo.getByRole('button', { name: 'Redact' }).click();
    await webPage.evaluate(() => (document.activeElement instanceof HTMLElement ? document.activeElement.blur() : undefined));
    await webPage.mouse.move(10, 10);
    await webPage.waitForTimeout(150);
    await webPage.screenshot({
      path: path.join(screenshotsDir, '04-website-demo.png'),
      animations: 'disabled',
    });
    await webPage.close();

    // -------------------------------------------------------------------------
    // Small Promo Tile: promo-small-440x280.png (440x280)
    // -------------------------------------------------------------------------
    const dmFont = fs
      .readFileSync(path.join(repoRoot, 'node_modules/@fontsource-variable/dm-sans/files/dm-sans-latin-wght-normal.woff2'))
      .toString('base64');
    const promoPage = await hiDpiBrowser.newPage({ viewport: { width: 440, height: 280 }, deviceScaleFactor: 1 });
    await promoPage.setContent(`<!doctype html>
      <html>
      <head>
        <style>
          @font-face {
            font-family: DM;
            src: url(data:font/woff2;base64,${dmFont});
            font-weight: 100 1000;
          }
          * { box-sizing: border-box; }
          body {
            margin: 0;
            width: 440px;
            height: 280px;
            background: #fbfbfd;
            color: #1d1d1f;
            font-family: DM, -apple-system, BlinkMacSystemFont, system-ui, sans-serif;
            -webkit-font-smoothing: antialiased;
            padding: 30px 32px;
            display: flex;
            flex-direction: column;
            justify-content: space-between;
          }
          .top {
            display: flex;
            align-items: center;
            justify-content: space-between;
          }
          .lockup {
            display: flex;
            align-items: center;
            gap: 11px;
          }
          .lockup svg {
            width: 40px;
            height: 40px;
            flex: none;
            filter: drop-shadow(0 2px 5px rgba(0, 0, 0, 0.1));
          }
          .wordmark {
            font-size: 24px;
            font-weight: 680;
            letter-spacing: -1.1px;
          }
          .pill {
            display: inline-flex;
            align-items: center;
            gap: 6px;
            padding: 5px 10px;
            border-radius: 999px;
            background: #ffffff;
            border: 1px solid rgba(0, 0, 0, 0.09);
            font-size: 11.5px;
            font-weight: 580;
            color: #636366;
            box-shadow: 0 1px 2px rgba(0, 0, 0, 0.04);
          }
          .pill i {
            width: 7px;
            height: 7px;
            border-radius: 50%;
            background: #e0523c;
            display: block;
          }
          h1 {
            margin: 0;
            font-size: 30px;
            line-height: 1.09;
            font-weight: 660;
            letter-spacing: -1.35px;
          }
          p {
            margin: 0;
            font-size: 14px;
            font-weight: 500;
            letter-spacing: -0.2px;
            color: #636366;
          }
        </style>
      </head>
      <body>
        <div class="top">
          <div class="lockup">${foveoSvg}<span class="wordmark">Foveo</span></div>
          <span class="pill"><i></i>MCP + Chrome</span>
        </div>
        <h1>Point at the screen.<br>Let your AI fix it.</h1>
        <p>Visual pins &amp; redaction for AI coding agents.</p>
      </body>
      </html>`);
    await promoPage.evaluate(() => document.fonts.ready);
    await promoPage.screenshot({
      path: path.join(__dirname, 'promo-small-440x280.png'),
      animations: 'disabled',
    });
    await promoPage.close();
  } finally {
    await hiDpiBrowser.close();
  }

  // Verify exact Chrome Web Store dimensions and 24-bit RGB PNG format
  const expected = [
    [path.join(screenshotsDir, '01-pin-mode.png'), 1280, 800],
    [path.join(screenshotsDir, '02-redaction.png'), 1280, 800],
    [path.join(screenshotsDir, '03-popup-inbox.png'), 1280, 800],
    [path.join(screenshotsDir, '04-website-demo.png'), 1280, 800],
    [path.join(__dirname, 'promo-small-440x280.png'), 440, 280],
  ];
  for (const [filePath, w, h] of expected) {
    const info = parsePngInfo(fs.readFileSync(filePath));
    if (info.width !== w || info.height !== h || info.colorType !== 2) {
      throw new Error(
        `${path.relative(repoRoot, filePath)} expected ${w}x${h} RGB(2), got ${info.width}x${info.height} colorType=${info.colorType}`,
      );
    }
    process.stdout.write(`[cws-assets] OK ${path.relative(repoRoot, filePath)} (${info.width}x${info.height}, 24-bit RGB)\n`);
  }
} finally {
  await context.close();
  webServer.httpServer.close();
  await sample.close();
  await daemon.stop();
  fs.rmSync(tempDir, { recursive: true, force: true });
}
