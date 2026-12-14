import crypto from 'node:crypto';
import { existsSync } from 'node:fs';
import { DEFAULT_PORT } from './config.js';

export const DEFAULT_PAIR_TTL_MS = 300_000;
export const DEFAULT_CODE_TTL_MS = 300_000;
const INVITE_TTL_MS = 60_000;

export function isSourceCheckout(): boolean {
  return existsSync(new URL('../src/cli.ts', import.meta.url));
}
const CODE_ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
const MAX_PENDING_PER_KIND = 32;
const MAX_FAILURES = 5;
const FAILURE_WINDOW_MS = 300_000;
const NONCE_PATTERN = /^[a-f0-9]{16,128}$/i;

export function pairingTarget(raw: string): string {
  const parsed = URL.canParse(raw) ? new URL(raw) : null;
  if (!/^https?:\/\//i.test(raw) || !parsed || parsed.port === '0' || parsed.username || parsed.password || parsed.search || parsed.hash ||
      !(parsed.protocol === 'https:' || (parsed.protocol === 'http:' &&
        ['127.0.0.1', 'localhost'].includes(parsed.hostname)))) {
    throw new Error('Use HTTPS or local HTTP (127.0.0.1 or localhost) with a valid port and no credentials, query or fragment.');
  }
  return parsed.origin + parsed.pathname.replace(/\/+$/, '');
}

interface DeviceInvite {
  label: string;
  url: string;
  codeKey: string;
  nonce: string;
}

export interface PairingNonceRecord {
  invite?: DeviceInvite;
  nonce: string;
  createdAt: number;
  expiresAt: number;
}

export interface PairingManagerOptions {
  ttlMs?: number;
  now?: () => number;
  onRedeemed?: (credential: string) => void;
}

export class PairingManager {
  private readonly ttlMs: number;
  private readonly now: () => number;
  private readonly onRedeemed?: (credential: string) => void;
  private readonly nonces = new Map<string, PairingNonceRecord>();
  private readonly codes = new Map<string, { expiresAt: number; invite?: DeviceInvite }>();
  private failures: number[] = [];

  constructor(options: PairingManagerOptions = {}) {
    this.ttlMs = options.ttlMs ?? DEFAULT_PAIR_TTL_MS;
    this.now = options.now ?? (() => Date.now());
    this.onRedeemed = options.onRedeemed;
  }

  private pruneExpired(currentTime: number): void {
    for (const [code, expiry] of this.codes) {
      if (currentTime >= expiry.expiresAt) this.codes.delete(code);
    }
    for (const [key, record] of this.nonces.entries()) {
      if (currentTime >= record.expiresAt) {
        this.nonces.delete(key);
      }
    }
  }

  public inviteDevice(label: string, url: string) {
    const { code, expiresAt } = this.createCode(INVITE_TTL_MS);
    const { nonce } = this.createNonce();
    const codeKey = code.replace('-', '');
    const invite = { label, url, codeKey, nonce };
    this.codes.get(codeKey)!.invite = invite;
    const link = this.nonces.get(nonce)!;
    link.invite = invite;
    link.expiresAt = expiresAt;
    return { code, nonce };
  }

  private consume(invite?: DeviceInvite) {
    // The Mac code and Chrome link are two ways to redeem one invitation.
    if (invite) {
      this.nonces.delete(invite.nonce);
      if (this.codes.get(invite.codeKey)?.invite === invite) this.codes.delete(invite.codeKey);
    }
    return { ok: true as const, invite };
  }

  public createCode(ttlMs = DEFAULT_CODE_TTL_MS) {
    const now = this.now();
    this.pruneExpired(now);
    const expiresInMs = Math.max(30_000, Math.min(600_000, Math.trunc(ttlMs)));
    const expiresAt = now + expiresInMs;
    let key: string;
    do {
      key = Array.from({ length: 6 }, () => CODE_ALPHABET[crypto.randomInt(CODE_ALPHABET.length)]).join('');
    } while (this.codes.has(key));
    if (this.codes.size >= MAX_PENDING_PER_KIND) {
      this.codes.delete(this.codes.keys().next().value!);
    }
    this.codes.set(key, { expiresAt });
    return { code: key.slice(0, 3) + '-' + key.slice(3), expiresAt, expiresInMs };
  }

  public redeemCode(input: unknown): { ok: true; invite?: DeviceInvite } | { ok: false; reason: 'invalid' | 'rate_limited' } {
    const now = this.now();
    // One rolling budget across all clients and codes, including newly minted ones.
    this.failures = this.failures.filter(time => now - time < FAILURE_WINDOW_MS);
    if (this.failures.length >= MAX_FAILURES) return { ok: false, reason: 'rate_limited' };

    this.pruneExpired(now);
    const key = typeof input === 'string' && input.length <= 64 ? input.replace(/[-\s]/g, '').toUpperCase() : '';
    const record = this.codes.get(key);
    if (!record) {
      this.failures.push(now);
      return { ok: false, reason: this.failures.length >= MAX_FAILURES ? 'rate_limited' : 'invalid' };
    }
    this.codes.delete(key);
    this.onRedeemed?.(key);
    return this.consume(record.invite);
  }

  public createNonce(): { nonce: string; expiresAt: number; expiresInMs: number } {
    const currentTime = this.now();
    this.pruneExpired(currentTime);

    while (this.nonces.size >= MAX_PENDING_PER_KIND) {
      const oldestKey = this.nonces.keys().next().value;
      if (!oldestKey) break;
      this.nonces.delete(oldestKey);
    }

    const nonce = crypto.randomBytes(16).toString('hex');
    const expiresAt = currentTime + this.ttlMs;
    this.nonces.set(nonce, {
      nonce,
      createdAt: currentTime,
      expiresAt,
    });

    return {
      nonce,
      expiresAt,
      expiresInMs: this.ttlMs,
    };
  }

  public redeemNonce(nonce: string | undefined, requireInvite = false): { ok: true; invite?: DeviceInvite } | { ok: false; reason: 'invalid' | 'expired' | 'origin' } {
    if (typeof nonce !== 'string') {
      return { ok: false, reason: 'invalid' };
    }
    const trimmed = nonce.trim();
    if (!NONCE_PATTERN.test(trimmed)) {
      return { ok: false, reason: 'invalid' };
    }

    const currentTime = this.now();
    const record = this.nonces.get(trimmed);
    if (!record) {
      this.pruneExpired(currentTime);
      return { ok: false, reason: 'invalid' };
    }

    if (requireInvite && !record.invite) {
      return { ok: false, reason: 'origin' };
    }
    // Single-use: always invalidate immediately on first redemption attempt
    this.nonces.delete(trimmed);
    this.pruneExpired(currentTime);

    if (currentTime >= record.expiresAt) {
      return { ok: false, reason: 'expired' };
    }

    this.onRedeemed?.(trimmed);
    return this.consume(record.invite);
  }

  public get pendingCount(): number {
    this.pruneExpired(this.now());
    return this.nonces.size + this.codes.size;
  }
}

export function pairCommand(port: number, source = isSourceCheckout()): string {
  const portArg = port === DEFAULT_PORT ? '' : ` --port ${port}`;
  return source
    ? `node packages/mcp/dist/cli.js pair --no-open${portArg}`
    : `npx foveo pair --no-open${portArg}`;
}

export function renderPairingPageHtml(bridgeUrl: string, source = isSourceCheckout()): string {
  // The Mac app extracts the literal HTML template below and replaces the source-folder
  // retry snippet with its menu action. Keep that literal snippet intact in the template.
  const parsedPort = Number(new URL(bridgeUrl).port) || DEFAULT_PORT;
  const retryCommand = pairCommand(parsedPort, source);
  const escapedUrl = bridgeUrl.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
  const html = `<!doctype html>
<html lang="en" data-foveo-pair="1">
  <head>
    <meta charset="UTF-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1.0" />
    <meta name="referrer" content="no-referrer" />
    <title>Pair Foveo</title>
    <style>
      :root { color-scheme: dark; font: 14px/1.55 -apple-system, BlinkMacSystemFont, "Segoe UI", Arial, sans-serif }
      * { box-sizing: border-box }
      body {
        margin: 0;
        min-height: 100vh;
        display: grid;
        place-items: center;
        padding: 20px;
        background: radial-gradient(ellipse at 50% 40%, #1e293b, transparent 62%), #0f172a;
        color: #f8fafc;
        -webkit-font-smoothing: antialiased;
      }
      main {
        --signal: #38bdf8;
        width: min(440px, 100%);
        background: #1e293b;
        border: 1px solid #ffffff20;
        border-radius: 22px;
        text-align: center;
        box-shadow: 0 24px 70px #0005, inset 0 1px #ffffff08;
        overflow: hidden;
      }
      [data-state="paired"] { --signal: #67dfaf }
      [data-state="error"] { --signal: #ffca75 }
      header, .route, .icon, footer { display: flex; justify-content: center; align-items: center }
      header { gap: 7px; margin: 28px 0; font-size: 16px; font-weight: 650; letter-spacing: -.5px }
      .route { margin: 32px 0 22px }
      .route svg {
        border: 1px solid #ffffff24;
        padding: 13px;
        border-radius: 15px;
        background: linear-gradient(#343439, #26262c);
        box-shadow: inset 0 1px #ffffff0f, 0 3px 8px #0003;
      }
      .wire { border-top: 2px dotted #ffffff40; width: 42px; margin: 0 6px }
      .icon {
        width: 32px;
        height: 32px;
        border-radius: 50%;
        color: #0f172a;
        background: var(--signal);
        font: 700 18px system-ui;
        box-shadow: 0 0 0 5px color-mix(in srgb, var(--signal) 10%, transparent);
      }
      :is([data-state="waiting"], [data-state="connecting"]) .icon {
        background: none;
        border: 3px solid #ffffff22;
        border-top-color: var(--signal);
        animation: spin .9s linear infinite;
      }
      @keyframes spin { to { transform: rotate(360deg) } }
      @media (prefers-reduced-motion: reduce) { .icon { animation: none !important } }
      h1 { margin: 0 24px 8px; font-size: 23px; letter-spacing: -.7px }
      p, .help { margin: 0 32px; color: #c1c1cc; text-wrap: pretty; overflow-wrap: anywhere }
      .help { margin-top: 16px; font-size: 13px }
      code, kbd { color: #f8fafc; padding: 4px 7px; border-radius: 6px; background: #ffffff0c; border: 1px solid #ffffff1a }
      code { display: inline-block; max-width: 100%; margin-top: 8px; user-select: all }
      .next { margin-top: 18px; color: #dbdbe3; font-size: 13px }
      main:not([data-state="paired"]) .next, main:not([data-state="error"]) .retry { display: none }
      a { color: #7dd3fc }
      button { font: inherit; font-weight: 650; color: #0f172a; background: var(--signal); border: none; border-radius: 9px; padding: 9px 18px; cursor: pointer }
      button:hover { background: #7dd3fc }
      footer { margin-top: 30px; gap: 8px; padding: 14px; background: #0f172a; border-top: 1px solid #ffffff14; font: 12px ui-monospace, monospace; color: #b0b0ba; overflow-wrap: anywhere }
      footer::before { content: ''; width: 7px; height: 7px; border-radius: 50%; background: var(--signal) }
    </style>
  </head>
  <body>
    <main id="fvo-pair-root" data-foveo-pair="1" data-state="waiting" aria-live="polite">
      <header>
        <svg width="22" height="22" viewBox="0 0 24 24" fill="#38bdf8" aria-hidden="true"><circle cx="12" cy="12" r="10" stroke="#38bdf8" fill="none" stroke-width="2"/><circle cx="12" cy="12" r="6" stroke="#38bdf8" fill="none" stroke-width="2"/><circle cx="12" cy="12" r="2.5" fill="#f8fafc"/></svg>
        Foveo
      </header>
      <div class="route" aria-hidden="true">
        <svg width="54" height="54" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"><rect x="2" y="4" width="20" height="16" rx="4"/><path d="m6 9 3 3-3 3m6 0h5"/></svg>
        <span class="wire"></span>
        <div id="fvo-pair-icon" class="icon"></div>
        <span class="wire"></span>
        <svg width="54" height="54" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"><rect x="2" y="3" width="20" height="18" rx="4"/><path d="M2 9h20M6 6h.1M9 6h.1"/></svg>
      </div>
      <h1 id="fvo-pair-title">Pairing extension…</h1>
      <p id="fvo-pair-message">Connecting Chrome to your bridge.</p>
      <div class="next">Open or reload your coding agent, then press<br><kbd id="shortcut">Alt+Shift+P</kbd> on a web page.</div>
      <div class="help retry">Ask your agent for a new link, or run this in the source folder<br><code>${retryCommand}</code></div>
      <div id="fvo-pair-help" class="help" hidden>
        <button type="button" id="retry">Retry pairing</button>
        <p class="help">Ask your agent for a new link, or run this in the source folder<br><code>${retryCommand}</code></p>
      </div>
      <footer id="fvo-pair-meta">${escapedUrl}</footer>
    </main>
    <script>
      (function () {
        var root = document.getElementById('fvo-pair-root');
        var help = document.getElementById('fvo-pair-help');
        var title = document.getElementById('fvo-pair-title');
        var message = document.getElementById('fvo-pair-message');
        var icon = document.getElementById('fvo-pair-icon');

        if (/Mac/.test(navigator.platform)) document.getElementById('shortcut').textContent = 'Option+Shift+P';

        // Reload so Chrome injects the newly installed content script. The
        // fragment stays in this tab and the original link is still single use.
        document.getElementById('retry').onclick = async function () {
          this.disabled = true;
          try {
            const response = await fetch(location.pathname, { cache: 'no-store' });
            if (response.ok) return location.reload();
          } catch {}
          root.dataset.state = 'error';
          help.hidden = true;
          icon.textContent = '!';
          title.textContent = 'Pairing link expired';
          message.textContent = 'Ask your agent for a new Foveo pairing link.';
        };
        setTimeout(function () {
          if (!root || root.getAttribute('data-state') !== 'waiting') return;
          if (!window.location.hash || window.location.hash.length < 17) {
            root.setAttribute('data-state', 'error');
            if (icon) icon.textContent = '!';
            if (title) title.textContent = 'Missing pairing code';
            if (message) message.textContent = 'Ask your agent for a new Foveo pairing link.';
          } else if (help) {
            root.dataset.state = 'missing';
            icon.textContent = '?';
            title.textContent = 'Extension not detected yet';
            message.innerHTML = '<a href="https://usefoveo.com/#install" target="_blank" rel="noopener noreferrer">Install Foveo in Chrome</a>, then return here and retry pairing.';
            help.hidden = false;
          }
        }, 1500);
      })();
    </script>
  </body>
</html>
`;
  return source ? html : html.replaceAll('run this in the source folder<br>', 'run<br>');
}
