import { createHash, X509Certificate } from 'node:crypto';
import { execFileSync, spawn, type ChildProcess } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { chromium, type BrowserContext, type Worker } from '@playwright/test';

const thisDir = path.dirname(fileURLToPath(import.meta.url));
export const REPO_ROOT = path.resolve(thisDir, '..', '..');
export const MCP_CLI_PATH = path.join(REPO_ROOT, 'packages', 'mcp', 'dist', 'cli.js');
export const EXTENSION_DIST_PATH = path.join(REPO_ROOT, 'packages', 'extension', 'dist');

// Valid 1x1 PNG used only for raw HTTP bridge submissions in CLI/stdio tests
export const MINIMAL_PNG_BASE64 =
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
export const MINIMAL_PNG_DATA_URL = `data:image/png;base64,${MINIMAL_PNG_BASE64}`;

export function assertBuiltArtifacts(): void {
  if (!fs.existsSync(MCP_CLI_PATH)) {
    throw new Error(`Missing built MCP CLI at ${MCP_CLI_PATH}. Run "npm run build:all" first.`);
  }
  if (!fs.existsSync(path.join(EXTENSION_DIST_PATH, 'manifest.json'))) {
    throw new Error(`Missing built Chrome extension at ${EXTENSION_DIST_PATH}. Run "npm run build:all" first.`);
  }
}

export function makeTempDir(prefix: string): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

export function removeDirSafe(dirPath: string): void {
  if (fs.existsSync(dirPath)) {
    fs.rmSync(dirPath, { recursive: true, force: true });
  }
}

export async function getFreePort(): Promise<number> {
  return new Promise((resolve, reject) => {
    const server = net.createServer();
    server.unref();
    server.on('error', reject);
    server.listen(0, '127.0.0.1', () => {
      const addr = server.address();
      if (!addr || typeof addr === 'string') {
        server.close(() => reject(new Error('Failed to allocate ephemeral port')));
        return;
      }
      const { port } = addr;
      server.close((err) => {
        if (err) reject(err);
        else if (port === 47832) resolve(getFreePort());
        else resolve(port);
      });
    });
  });
}

export interface DaemonHandle {
  port: number;
  baseUrl: string;
  storeDir: string;
  token: string;
  proc: ChildProcess;
  getStderr: () => string;
  stop: () => Promise<number | null>;
}

export async function startBuiltDaemon(options: {
  port: number;
  storeDir: string;
  homeDir: string;
  publicUrl?: string;
  tailscaleSocket?: string;
  trustedLogin?: string;
  targetsUrl?: string;
  targetsToken?: string;
  retentionDays?: number | string;
  extraEnv?: Record<string, string>;
}): Promise<DaemonHandle> {
  assertBuiltArtifacts();

  const cliArgs = [MCP_CLI_PATH, '--daemon', '--port', String(options.port)];
  if (options.publicUrl) cliArgs.push('--public-url', options.publicUrl);
  if (options.targetsUrl) {
    cliArgs.push('--targets-url', options.targetsUrl);
  }
  if (options.targetsToken) {
    cliArgs.push('--targets-token', options.targetsToken);
  }

  const env: NodeJS.ProcessEnv = {
    ...process.env,
    HOME: options.homeDir,
    USERPROFILE: options.homeDir,
    FOVEO_DIR: options.storeDir,
    FOVEO_PORT: String(options.port),
    FOVEO_TAILSCALE_SOCKET: options.tailscaleSocket ?? path.join(options.homeDir, 'no-tailscaled.sock'),
    FOVEO_TRUST_TAILSCALE_LOGIN: options.trustedLogin,
  };
  delete env.FOVEO_PUBLIC_URL;
  delete env.FOVEO_TARGETS_URL;
  delete env.FOVEO_TARGETS_TOKEN;
  if (options.retentionDays !== undefined) {
    env.FOVEO_RETENTION_DAYS = String(options.retentionDays);
  } else {
    delete env.FOVEO_RETENTION_DAYS;
  }
  if (options.extraEnv) {
    Object.assign(env, options.extraEnv);
  }

  const proc = spawn(process.execPath, cliArgs, {
    env,
    stdio: ['ignore', 'pipe', 'pipe'],
  });

  let stderrText = '';
  proc.stderr?.on('data', (chunk: Buffer) => {
    stderrText += chunk.toString('utf8');
  });

  const baseUrl = `http://127.0.0.1:${options.port}`;
  const configPath = path.join(options.storeDir, 'config.json');

  const deadline = Date.now() + 15_000;
  let token = '';
  while (Date.now() < deadline) {
    if (proc.exitCode !== null) {
      throw new Error(`Daemon exited early with code ${proc.exitCode}: ${stderrText}`);
    }
    if (!token && fs.existsSync(configPath)) {
      try {
        const parsed = JSON.parse(fs.readFileSync(configPath, 'utf8')) as { token?: string };
        if (typeof parsed.token === 'string' && parsed.token.trim()) {
          token = parsed.token.trim();
        }
      } catch {
        // config.json may still be flushing
      }
    }
    if (token) {
      try {
        const res = await fetch(`${baseUrl}/health`, {
          headers: { Authorization: `Bearer ${token}` },
        });
        if (res.ok) {
          return {
            port: options.port,
            baseUrl,
            storeDir: options.storeDir,
            token,
            proc,
            getStderr: () => stderrText,
            stop: async () => {
              if (proc.exitCode !== null) return proc.exitCode;
              const exited = new Promise<number | null>((resolve) => {
                proc.once('exit', (code) => resolve(code));
              });
              proc.kill('SIGTERM');
              const timeout = new Promise<null>((resolve) => setTimeout(() => resolve(null), 5_000));
              const code = await Promise.race([exited, timeout]);
              if (proc.exitCode === null) {
                proc.kill('SIGKILL');
              }
              return code;
            },
          };
        }
      } catch {
        // still listening
      }
    }
    await new Promise((r) => setTimeout(r, 80));
  }

  proc.kill('SIGKILL');
  throw new Error(`Timed out waiting for built daemon on ${baseUrl}. stderr:\n${stderrText}`);
}

export async function runBuiltCli(
  args: string[],
  envOverrides: Record<string, string | undefined>,
  timeoutMs = 15_000,
): Promise<{ code: number | null; stdout: string; stderr: string }> {
  assertBuiltArtifacts();

  return new Promise((resolve, reject) => {
    // Playwright forces colour for its own reporter; the CLI should see a plain pipe like an agent does.
    const env: NodeJS.ProcessEnv = { ...process.env };
    delete env.FORCE_COLOR;
    for (const [key, value] of Object.entries(envOverrides)) {
      if (value === undefined) delete env[key];
      else env[key] = value;
    }
    const child = spawn(process.execPath, [MCP_CLI_PATH, ...args], {
      env,
      stdio: ['ignore', 'pipe', 'pipe'],
    });

    let stdout = '';
    let stderr = '';
    child.stdout?.on('data', (d: Buffer) => {
      stdout += d.toString('utf8');
    });
    child.stderr?.on('data', (d: Buffer) => {
      stderr += d.toString('utf8');
    });

    const timer = setTimeout(() => {
      child.kill('SIGKILL');
      reject(new Error(`CLI timed out after ${timeoutMs}ms`));
    }, timeoutMs);

    child.once('error', (err) => {
      clearTimeout(timer);
      reject(err);
    });
    child.once('exit', (code) => {
      clearTimeout(timer);
      resolve({ code, stdout, stderr });
    });
  });
}

export interface SampleAppHandle {
  url: string;
  port: number;
  close: () => Promise<void>;
}

const SAMPLE_APP_HTML = `<!doctype html>
<html lang="en">
  <head>
    <meta charset="UTF-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1.0" />
    <title>Acme Billing Workspace</title>
    <style>
      * { box-sizing: border-box; }
      body {
        margin: 0;
        font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Inter, Roboto, sans-serif;
        background: #f8fafc;
        color: #0f172a;
      }
      .shell {
        max-width: 1120px;
        margin: 0 auto;
        padding: 36px 28px 64px;
        display: grid;
        gap: 28px;
      }
      .light-card {
        background: #ffffff;
        border: 1px solid #e2e8f0;
        border-radius: 16px;
        padding: 28px 32px;
        display: flex;
        align-items: flex-start;
        justify-content: space-between;
        gap: 24px;
        box-shadow: 0 4px 20px rgba(15, 23, 42, 0.05);
      }
      .light-card h1 {
        margin: 0 0 8px;
        font-size: 26px;
        line-height: 1.2;
      }
      .pricing-note {
        margin: 0;
        color: #64748b;
        font-size: 14px;
      }
      .cta-group {
        display: flex;
        align-items: center;
        gap: 12px;
        margin-top: 14px;
      }
      #upgrade-btn {
        background: #2563eb;
        color: #ffffff;
        border: none;
        border-radius: 10px;
        padding: 12px 20px;
        font-size: 14px;
        font-weight: 600;
        cursor: pointer;
      }
      #trigger-error-btn {
        background: #fef2f2;
        color: #b91c1c;
        border: 1px solid #fecaca;
        border-radius: 10px;
        padding: 10px 14px;
        font-size: 13px;
        font-weight: 600;
        cursor: pointer;
      }
      .dark-card {
        background: #0f172a;
        color: #f8fafc;
        border: 1px solid #1e293b;
        border-radius: 16px;
        padding: 28px 32px;
        display: grid;
        gap: 18px;
        box-shadow: 0 12px 32px rgba(15, 23, 42, 0.25);
      }
      .dark-header {
        display: flex;
        align-items: center;
        justify-content: space-between;
        gap: 16px;
      }
      .dark-header h2 {
        margin: 0;
        font-size: 20px;
      }
      #dark-webhook-btn {
        background: #1e293b;
        color: #64748b;
        border: 1px solid #334155;
        border-radius: 10px;
        padding: 10px 16px;
        font-size: 14px;
        font-weight: 600;
        cursor: pointer;
      }
      .secret-panel {
        background: #1e293b;
        border: 1px solid #334155;
        border-radius: 12px;
        padding: 16px 20px;
        display: flex;
        align-items: center;
        justify-content: space-between;
        gap: 16px;
      }
      .secret-label {
        font-size: 12px;
        text-transform: uppercase;
        letter-spacing: 0.08em;
        color: #94a3b8;
        margin-bottom: 6px;
      }
      #secret-api-key {
        display: inline-block;
        font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
        font-size: 16px;
        font-weight: 700;
        color: #38bdf8;
        background: #020617;
        padding: 8px 14px;
        border-radius: 8px;
        border: 1px solid #0ea5e9;
      }
    </style>
  </head>
  <body>
    <main class="shell">
      <section id="billing-header" class="light-card">
        <div>
          <h1>Billing &amp; Usage Overview</h1>
          <p id="pricing-note" class="pricing-note">Billed annually — includes 25,000 automated runs per month.</p>
        </div>
        <div class="cta-group">
          <button id="upgrade-btn" type="button">Upgrade to Pro</button>
          <button id="trigger-error-btn" type="button">Simulate Invoice Error</button>
        </div>
      </section>

      <section id="api-settings-card" class="dark-card">
        <div class="dark-header">
          <div>
            <h2>Production API &amp; Webhooks</h2>
            <p style="margin: 6px 0 0; color: #94a3b8; font-size: 14px;">
              Rotate keys regularly and mask credentials before sharing screenshots.
            </p>
          </div>
          <button id="dark-webhook-btn" type="button">Configure Webhooks</button>
        </div>

        <div class="secret-panel">
          <div>
            <div class="secret-label">Live Secret Key</div>
            <code id="secret-api-key">HIDDEN_SAMPLE_TEXT</code>
          </div>
          <span style="color: #cbd5e1; font-size: 13px;">Created Dec 11</span>
        </div>
      </section>
    </main>

    <script>
      window.__triggerSampleConsoleError = function () {
        console.error('BillingAPIError: Failed to load invoice summary (HTTP 503)');
      };
      document.getElementById('trigger-error-btn').addEventListener('click', function () {
        window.__triggerSampleConsoleError();
      });
    </script>
  </body>
</html>`;

export interface SampleAppOptions {
  title?: string;
  heading?: string;
  subtitle?: string;
  buttonLabel?: string;
  darkHeading?: string;
  path?: string;
}

function renderSampleAppHtml(options: SampleAppOptions = {}): string {
  const title = options.title ?? 'Acme Billing Workspace';
  const heading = options.heading ?? 'Billing &amp; Usage Overview';
  const subtitle = options.subtitle ?? 'Billed annually — includes 25,000 automated runs per month.';
  const buttonLabel = options.buttonLabel ?? 'Upgrade to Pro';
  const darkHeading = options.darkHeading ?? 'Production API &amp; Webhooks';

  return SAMPLE_APP_HTML.replace('<title>Acme Billing Workspace</title>', `<title>${title}</title>`)
    .replace('<h1>Billing &amp; Usage Overview</h1>', `<h1>${heading}</h1>`)
    .replace('Billed annually — includes 25,000 automated runs per month.', subtitle)
    .replace('>Upgrade to Pro<', `>${buttonLabel}<`)
    .replace('<h2>Production API &amp; Webhooks</h2>', `<h2>${darkHeading}</h2>`);
}

export async function startSampleAppServer(options: SampleAppOptions = {}): Promise<SampleAppHandle> {
  const html = renderSampleAppHtml(options);
  const routePath = options.path ?? '/billing';
  const server = http.createServer((req, res) => {
    if (req.url?.startsWith('/api/disconnect')) {
      res.destroy();
      return;
    }
    if (req.url?.startsWith('/api/')) {
      res.writeHead(req.method === 'POST' ? 403 : 500, 'private-reason');
      res.end('private-body');
      return;
    }
    res.statusCode = 200;
    res.setHeader('Content-Type', 'text/html; charset=utf-8');
    res.end(html);
  });

  await new Promise<void>((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', () => resolve());
  });

  const addr = server.address();
  if (!addr || typeof addr === 'string') {
    throw new Error('Sample app server failed to bind');
  }

  return {
    port: addr.port,
    url: `http://127.0.0.1:${addr.port}${routePath}`,
    close: () =>
      new Promise<void>((resolve, reject) => {
        server.close((err) => (err ? reject(err) : resolve()));
      }),
  };
}

export interface MockWebhookTarget {
  id: string;
  name: string;
  subtitle?: string;
  status?: string;
}

export interface RecordedDispatchRequest {
  authorization?: string;
  body: {
    batchId: string;
    targetId: string;
    targetName?: string;
    url: string;
    origin: string;
    title: string;
    createdAt: string;
    pinCount: number;
    pictures?: string[];
    pins: Array<{
      number: number;
      note: string;
      selector: string;
      componentName?: string;
      picture?: number;
      place?: { x: number; y: number; width: number; height: number };
    }>;
  };
}

export interface MockTargetsWebhookHandle {
  url: string;
  port: number;
  dispatches: RecordedDispatchRequest[];
  setFailDispatch: (fail: boolean) => void;
  setFailTargets: (fail: boolean) => void;
  setTargets: (targets: MockWebhookTarget[]) => void;
  close: () => Promise<void>;
}

export async function startMockTargetsWebhookServer(options: {
  targets: MockWebhookTarget[];
  accepts?: string[];
  expectedToken?: string;
}): Promise<MockTargetsWebhookHandle> {
  let currentTargets = [...options.targets];
  let failDispatch = false;
  let failTargets = false;
  const dispatches: RecordedDispatchRequest[] = [];

  const server = http.createServer((req, res) => {
    const authHeader = typeof req.headers.authorization === 'string' ? req.headers.authorization : undefined;
    if (options.expectedToken && authHeader !== `Bearer ${options.expectedToken}`) {
      res.statusCode = 401;
      res.setHeader('Content-Type', 'application/json; charset=utf-8');
      res.end(JSON.stringify({ ok: false, error: 'Unauthorized webhook token' }));
      return;
    }

    if (req.method === 'GET' && req.url === '/targets') {
      res.statusCode = failTargets ? 500 : 200;
      res.setHeader('Content-Type', 'application/json; charset=utf-8');
      res.end(JSON.stringify(failTargets ? { error: 'Unavailable' } : { targets: currentTargets, accepts: options.accepts }));
      return;
    }

    if (req.method === 'POST' && req.url === '/dispatch') {
      const chunks: Buffer[] = [];
      req.on('data', (chunk: Buffer) => chunks.push(chunk));
      req.on('end', () => {
        if (failDispatch) {
          res.statusCode = 503;
          res.setHeader('Content-Type', 'application/json; charset=utf-8');
          res.end(JSON.stringify({ ok: false, error: 'Simulated target adapter outage' }));
          return;
        }
        try {
          const parsed = JSON.parse(Buffer.concat(chunks).toString('utf8'));
          dispatches.push({ authorization: authHeader, body: parsed });
          const matched = currentTargets.find((t) => t.id === parsed.targetId);
          res.statusCode = 200;
          res.setHeader('Content-Type', 'application/json; charset=utf-8');
          res.end(JSON.stringify({ ok: true, targetName: matched?.name ?? parsed.targetName }));
        } catch {
          res.statusCode = 400;
          res.setHeader('Content-Type', 'application/json; charset=utf-8');
          res.end(JSON.stringify({ ok: false, error: 'Invalid JSON' }));
        }
      });
      return;
    }

    res.statusCode = 404;
    res.end();
  });

  await new Promise<void>((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', () => resolve());
  });

  const addr = server.address();
  if (!addr || typeof addr === 'string') {
    throw new Error('Mock targets webhook server failed to bind');
  }

  return {
    port: addr.port,
    url: `http://127.0.0.1:${addr.port}`,
    dispatches,
    setFailTargets: (fail: boolean) => {
      failTargets = fail;
    },
    setFailDispatch: (fail: boolean) => {
      failDispatch = fail;
    },
    setTargets: (targets: MockWebhookTarget[]) => {
      currentTargets = [...targets];
    },
    close: () =>
      new Promise<void>((resolve, reject) => {
        server.close((err) => (err ? reject(err) : resolve()));
      }),
  };
}

export function testCertificate(home: string) {
  const key = path.join(home, 'key.pem');
  const cert = path.join(home, 'cert.pem');
  execFileSync('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
    '-subj', '/CN=localhost', '-keyout', key, '-out', cert], { stdio: 'ignore' });
  const tls = { key: fs.readFileSync(key), cert: fs.readFileSync(cert) };
  const publicKey = new X509Certificate(tls.cert).publicKey.export({ type: 'spki', format: 'der' });
  return { tls, fingerprint: createHash('sha256').update(publicKey).digest('base64') };
}

export interface ExtensionBrowserHandle {
  context: BrowserContext;
  extensionId: string;
  serviceWorker: Worker;
  close: () => Promise<void>;
}

/** FOVEO_E2E_HEADLESS=1 keeps every browser off screen (full Chromium's new headless mode still loads extensions). */
const HEADLESS = process.env.FOVEO_E2E_HEADLESS === '1';

export async function launchChromiumWithExtension(userDataDir: string, deviceScaleFactor = 1, testCertificate?: string, darkMode = false,
  extraArgs: string[] = [], extensionPath = EXTENSION_DIST_PATH, nativeBackground = false): Promise<ExtensionBrowserHandle> {
  assertBuiltArtifacts();

  const context = await chromium.launchPersistentContext(userDataDir, {
    headless: HEADLESS,
    // Playwright normally disables Chrome's background scheduling limits.
    ignoreDefaultArgs: nativeBackground ? ['--disable-background-timer-throttling', '--disable-backgrounding-occluded-windows', '--disable-renderer-backgrounding'] : undefined,
    ...(HEADLESS ? { channel: 'chromium' } : {}),
    deviceScaleFactor,
    viewport: { width: 1280, height: 820 },
    args: [
      `--disable-extensions-except=${extensionPath}`,
      `--load-extension=${extensionPath}`,
      '--no-sandbox',
      '--disable-setuid-sandbox',
      '--disable-dev-shm-usage',
      ...(darkMode ? ['--force-dark-mode'] : []),
      ...(testCertificate ? ['--ignore-certificate-errors-spki-list=' + testCertificate] : []),
      ...extraArgs,
    ],
  });

  let [serviceWorker] = context.serviceWorkers();
  if (!serviceWorker) {
    serviceWorker = await context.waitForEvent('serviceworker', { timeout: 15_000 });
  }

  const extensionId = new URL(serviceWorker.url()).host;
  if (!extensionId) {
    await context.close();
    throw new Error(`Could not determine extension ID from service worker URL: ${serviceWorker.url()}`);
  }

  return {
    context,
    extensionId,
    serviceWorker,
    close: () => context.close(),
  };
}

export function parsePngDimensions(pngBytes: Buffer): { width: number; height: number } {
  const pngSig = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  if (pngBytes.length < 24 || !pngBytes.subarray(0, 8).equals(pngSig)) {
    throw new Error('Invalid PNG signature');
  }
  const width = pngBytes.readUInt32BE(16);
  const height = pngBytes.readUInt32BE(20);
  return { width, height };
}
