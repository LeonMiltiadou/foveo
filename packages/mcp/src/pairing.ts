import crypto from 'node:crypto';
import type { BrowserLink } from './devices.js';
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
  browser?: BrowserLink;
  label: string;
  url: string;
  codeKey?: string;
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
  /** Connect links for Foveo for Chrome's Hands: a pool of their own, so they never pair Eyes and Eyes links never enroll Hands. */
  private readonly handsNonces = new Map<string, number>();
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
    for (const [key, expiresAt] of this.handsNonces) {
      if (currentTime >= expiresAt) this.handsNonces.delete(key);
    }
  }

  /** A single-use Connect link nonce for Foveo for Chrome's Hands on this machine. */
  public createHandsNonce(): { nonce: string; expiresAt: number; expiresInMs: number } {
    const currentTime = this.now();
    this.pruneExpired(currentTime);
    while (this.handsNonces.size >= MAX_PENDING_PER_KIND) {
      const oldest = this.handsNonces.keys().next().value;
      if (!oldest) break;
      this.handsNonces.delete(oldest);
    }
    const nonce = crypto.randomBytes(16).toString('hex');
    const expiresAt = currentTime + this.ttlMs;
    this.handsNonces.set(nonce, expiresAt);
    return { nonce, expiresAt, expiresInMs: this.ttlMs };
  }

  /** Spends a Connect link nonce: the first attempt uses it up, whatever the outcome. */
  public redeemHandsNonce(nonce: unknown): { ok: true } | { ok: false; reason: 'invalid' | 'expired' } {
    if (typeof nonce !== 'string' || !NONCE_PATTERN.test(nonce.trim())) return { ok: false, reason: 'invalid' };
    const key = nonce.trim();
    const expiresAt = this.handsNonces.get(key);
    if (expiresAt === undefined) return { ok: false, reason: 'invalid' };
    this.handsNonces.delete(key);
    return this.now() < expiresAt ? { ok: true } : { ok: false, reason: 'expired' };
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

  public createBrowserInvite(label: string, url: string, owner?: string) {
    const created = this.createNonce();
    const browser = owner ? { owner, receipt: crypto.randomUUID() } : undefined;
    this.nonces.get(created.nonce)!.invite = { label, url, nonce: created.nonce, browser };
    return { ...created, browserReceipt: browser?.receipt };
  }

  pendingBrowser(owner: string, receipt: string): boolean {
    this.pruneExpired(this.now());
    for (const { invite } of this.nonces.values()) {
      if (invite?.browser?.owner === owner && invite.browser.receipt === receipt) return true;
    }
    return false;
  }

  private consume(invite?: DeviceInvite) {
    // The Mac code and Chrome link are two ways to redeem one invitation.
    if (invite) {
      this.nonces.delete(invite.nonce);
      if (invite.codeKey && this.codes.get(invite.codeKey)?.invite === invite) {
        this.codes.delete(invite.codeKey);
      }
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
    return this.nonces.size + this.codes.size + this.handsNonces.size;
  }
}

export function pairCommand(port: number, source = isSourceCheckout()): string {
  const portArg = port === DEFAULT_PORT ? '' : ` --port ${port}`;
  return source
    ? `node packages/mcp/dist/cli.js pair --no-open${portArg}`
    : `npx foveo pair --no-open${portArg}`;
}

export function renderPairingPageHtml(
  bridgeUrl: string,
  source = isSourceCheckout(),
  port = Number(new URL(bridgeUrl).port) || DEFAULT_PORT,
): string {
  // The Mac app extracts the literal HTML template below and replaces the source-folder
  // retry snippet with its menu action. Keep that literal snippet intact in the template.
  const retryCommand = pairCommand(port, source);
  const escapedUrl = bridgeUrl.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
  // No other interpolation, backslash or backtick may appear in this template: the Mac app
  // serves the raw text, so anything TypeScript would rewrite would ship broken on Mac.
  const html = `<!doctype html>
<html lang="en" data-foveo-pair="1">
  <head>
    <meta charset="UTF-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1.0" />
    <meta name="referrer" content="no-referrer" />
    <title>Pair Foveo</title>
    <link rel="icon" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 64 64'%3E%3Crect width='64' height='64' rx='14.5' fill='%23141416'/%3E%3Cg transform='translate(11 11) scale(.66)'%3E%3Cpath d='M6 21V13Q6 6 13 6H21M43 6H51Q58 6 58 13V21M58 43V51Q58 58 51 58H43M21 58H13Q6 58 6 51V43' fill='none' stroke='%23F5F5F7' stroke-width='5.5' stroke-linecap='round' stroke-linejoin='round'/%3E%3Ccircle cx='32' cy='32' r='13' fill='%23fff'/%3E%3Ccircle cx='32' cy='32' r='10.5' fill='%23E0523C'/%3E%3C/g%3E%3C/svg%3E" />
    <style>
      /* tokens:start */
      :root {
        --coral: #E0523C;
        --coral-hover: #CC4430;
        --coral-soft: rgba(224,82,60,0.11);
        --emerald: #2FA85A;
        --emerald-soft: rgba(47,168,90,0.14);
        --danger: #DC2626;
        --on-accent: #FFFFFF;
        --pin-size: 24px;
        --pin-ring: #FFFFFF;
        --pin-ring-width: 2px;
        --pin-hairline: rgba(0,0,0,0.22);
        --pin-shadow: 0 4px 10px rgba(20,20,22,0.22), 0 1px 2px rgba(20,20,22,0.2);
        --font-sans: "DM Sans", -apple-system, BlinkMacSystemFont, "Segoe UI", system-ui, sans-serif;
        --font-serif: "Instrument Serif", Georgia, serif;
        --mono: ui-monospace, "SF Mono", SFMono-Regular, Menlo, Consolas, "Liberation Mono", monospace;
        --r-sm: 8px;
        --r-md: 12px;
        --r-lg: 18px;
        --ease: cubic-bezier(.2,.7,.2,1);
        --spring: cubic-bezier(.34,1.56,.64,1);
        --bg: #FAF9F7;
        --surface: #FFFFFF;
        --subtle: #F2F0EC;
        --hover: #EBE8E3;
        --ink: #141416;
        --secondary: #5C5C66;
        --tertiary: #8E8E96;
        --border: rgba(20,20,22,0.09);
        --border-strong: rgba(20,20,22,0.16);
        --on-ink: #FAF9F7;
        --glass: rgba(255,255,255,0.78);
        --shadow: 0 1px 2px rgba(20,20,22,0.04), 0 10px 30px rgba(20,20,22,0.08);
        --shadow-lg: 0 2px 4px rgba(20,20,22,0.04), 0 24px 60px rgba(20,20,22,0.12);
      }
      @media (prefers-color-scheme: dark) {
        :root {
          --bg: #0D0D0F;
          --surface: #151518;
          --subtle: #1D1D22;
          --hover: #26262C;
          --ink: #F5F5F7;
          --secondary: #9898A3;
          --tertiary: #6E6E78;
          --border: rgba(255,255,255,0.09);
          --border-strong: rgba(255,255,255,0.16);
          --on-ink: #141416;
          --glass: rgba(29,29,34,0.78);
          --shadow: 0 1px 2px rgba(0,0,0,0.4), 0 10px 30px rgba(0,0,0,0.4);
          --shadow-lg: 0 2px 4px rgba(0,0,0,0.4), 0 24px 60px rgba(0,0,0,0.55);
        }
      }
      /* tokens:end */
      * { box-sizing: border-box }
      html { color-scheme: light dark }
      body {
        margin: 0;
        min-height: 100vh;
        display: grid;
        place-items: center;
        padding: 24px;
        background: var(--bg);
        color: var(--ink);
        font: 15px/1.55 var(--font-sans);
        -webkit-font-smoothing: antialiased;
      }
      body::before {
        content: '';
        position: fixed;
        inset: 0;
        background-image: radial-gradient(var(--border) 1px, transparent 1px);
        background-size: 22px 22px;
        -webkit-mask-image: radial-gradient(ellipse at center, #000 10%, transparent 70%);
        mask-image: radial-gradient(ellipse at center, #000 10%, transparent 70%);
        pointer-events: none;
      }
      button, a.btn { font: inherit; color: inherit; cursor: pointer }
      .pc {
        position: relative;
        width: min(460px, 100%);
        background: var(--surface);
        border: 1px solid var(--border);
        border-radius: 22px;
        box-shadow: var(--shadow-lg);
        overflow: hidden;
        text-align: center;
      }
      .pc-h { display: flex; align-items: center; justify-content: space-between; padding: 18px 20px 0 }
      .brand { display: flex; align-items: center; gap: 8px; font-size: 15px; font-weight: 620; letter-spacing: -.01em }
      .mk { display: block; flex: none }
      .chip {
        display: inline-flex;
        align-items: center;
        gap: 7px;
        font: 500 11.5px/1 var(--mono);
        padding: 6px 10px 6px 9px;
        border-radius: 999px;
        border: 1px solid var(--border);
        color: var(--secondary);
        background: var(--bg);
        transition: color .3s, background-color .3s, border-color .3s;
      }
      .chip i { width: 7px; height: 7px; border-radius: 50%; background: var(--tertiary) }
      :is([data-state="waiting"], [data-state="connecting"]) .chip i { background: var(--coral); animation: breathe 1.4s ease-in-out infinite }
      [data-state="paired"] .chip { color: var(--emerald); border-color: color-mix(in srgb, var(--emerald) 30%, transparent); background: var(--emerald-soft) }
      [data-state="paired"] .chip i { background: var(--emerald) }
      [data-state="partial"] .chip { color: var(--coral-hover); border-color: color-mix(in srgb, var(--coral) 35%, transparent); background: var(--coral-soft) }
      [data-state="partial"] .chip i { background: var(--coral) }
      [data-state="error"] .chip i { background: var(--danger) }
      @keyframes breathe { 0%, 100% { box-shadow: 0 0 0 0 var(--coral-soft) } 50% { box-shadow: 0 0 0 5px transparent } }
      .route { display: flex; align-items: flex-start; justify-content: center; padding: 36px 28px 26px }
      .node { display: flex; flex-direction: column; align-items: center; gap: 10px; flex: none; width: 76px }
      .node > span { font-size: 12px; color: var(--secondary); font-weight: 520; white-space: nowrap }
      .tile {
        position: relative;
        width: 58px;
        height: 58px;
        border-radius: 16px;
        display: grid;
        place-items: center;
        background: var(--surface);
        border: 1px solid var(--border-strong);
        box-shadow: 0 1px 2px rgba(20,20,22,.05);
        color: var(--ink);
        transition: border-color .3s, opacity .3s;
      }
      .tile .glyph { width: 26px; height: 26px; fill: none; stroke: currentColor; stroke-width: 1.6; stroke-linecap: round; stroke-linejoin: round }
      .hub .tile { background: var(--subtle) }
      .track { position: relative; flex: 1; min-width: 24px; max-width: 96px; height: 1px; margin-top: 29px; background: var(--border-strong) }
      .dot {
        position: absolute;
        top: 50%;
        left: 0;
        width: 8px;
        height: 8px;
        margin: -4px 0 0 -4px;
        border-radius: 50%;
        background: var(--coral);
        box-shadow: 0 0 0 4px var(--coral-soft);
        opacity: 0;
      }
      :is([data-state="waiting"], [data-state="connecting"]) .dot { animation: travel 1.6s cubic-bezier(.45,0,.25,1) infinite }
      :is([data-state="waiting"], [data-state="connecting"]) .t2 .dot { animation-delay: .8s }
      @keyframes travel { 0% { left: 0; opacity: 0 } 14% { opacity: 1 } 50% { left: 100%; opacity: 1 } 60%, 100% { left: 100%; opacity: 0 } }
      .badge {
        position: absolute;
        right: -9px;
        top: -9px;
        width: 24px;
        height: 24px;
        border-radius: 50%;
        display: grid;
        place-items: center;
        background: var(--coral);
        color: #fff;
        font: 600 12px/1 var(--mono);
        box-shadow: 0 0 0 2px #fff, 0 0 0 3px rgba(0,0,0,.22), 0 4px 10px rgba(20,20,22,.22);
        transform: scale(0);
        opacity: 0;
        transition: background-color .26s var(--ease);
      }
      .badge svg { width: 66%; height: 66%; fill: none; stroke: #fff; stroke-width: 2.8; stroke-linecap: round; stroke-linejoin: round; stroke-dasharray: 15; stroke-dashoffset: 15 }
      [data-state="paired"] .badge { background: var(--emerald); animation: drop .56s var(--spring) forwards }
      [data-state="paired"] .badge svg { transition: stroke-dashoffset .3s .3s var(--ease); stroke-dashoffset: 0 }
      [data-state="paired"] .hub .tile, [data-state="paired"] .track { border-color: color-mix(in srgb, var(--emerald) 40%, transparent) }
      [data-state="missing"] .chrome .tile { border-style: dashed; background: transparent; box-shadow: none }
      [data-state="missing"] .chrome .glyph { opacity: .4 }
      @keyframes drop { 0% { transform: translateY(-16px) scale(.5); opacity: 0 } 55% { opacity: 1 } 100% { transform: none; opacity: 1 } }
      h1 { margin: 0 28px 6px; font-size: 25px; line-height: 1.15; letter-spacing: -.03em; font-weight: 620; text-wrap: balance }
      .msg { margin: 0 32px; color: var(--secondary); text-wrap: pretty; overflow-wrap: anywhere }
      kbd {
        display: inline-block;
        min-width: 22px;
        margin: 0 1px;
        padding: 1px 6px;
        border-radius: 6px;
        border: 1px solid var(--border-strong);
        border-bottom-width: 2px;
        background: var(--bg);
        color: var(--ink);
        font: 500 13px/1.5 var(--mono);
      }
      .act { margin: 22px 24px 0 }
      .act > div, .retry { display: none }
      [data-state="paired"] .a-paired, [data-state="missing"] .a-missing { display: block; animation: rise .4s var(--ease) }
      :is([data-state="missing"], [data-state="error"], [data-state="partial"]) .retry { display: flex; animation: rise .4s var(--ease) }
      .legs { display: none; margin: 18px 24px 0; border: 1px solid var(--border); border-radius: 14px; background: var(--bg); overflow: hidden; text-align: left }
      [data-mode="connect"] .legs { display: block }
      .leg { display: flex; align-items: flex-start; justify-content: space-between; gap: 10px; padding: 11px 14px }
      .leg + .leg { border-top: 1px solid var(--border) }
      .leg-main { flex: 1; min-width: 0 }
      .leg-title { display: block; font-size: 13px; font-weight: 600; color: var(--ink) }
      .leg-detail { display: block; margin-top: 2px; font-size: 12px; line-height: 1.4; color: var(--secondary) }
      .leg-pill { flex: none; font: 600 11px/1 var(--mono); padding: 5px 8px; border-radius: 999px; border: 1px solid var(--border); color: var(--secondary); background: var(--surface) }
      .leg[data-leg="ok"] .leg-pill { color: var(--emerald); border-color: color-mix(in srgb, var(--emerald) 35%, transparent); background: var(--emerald-soft) }
      .leg[data-leg="error"] .leg-pill { color: var(--danger); border-color: color-mix(in srgb, var(--danger) 35%, transparent) }
      .sample-row { margin-top: 12px }
      @keyframes rise { from { opacity: 0; transform: translateY(4px) } }
      .cd { display: inline-flex; align-items: center; gap: 10px; font-size: 13px; color: var(--secondary); padding: 8px 14px 8px 10px; border: 1px solid var(--border); border-radius: 999px; background: var(--bg) }
      .cd svg { width: 22px; height: 22px; transform: rotate(-90deg) }
      .cd circle { fill: none; stroke-width: 2.2 }
      .cd .trk { stroke: var(--border-strong) }
      .cd .prog { stroke: var(--emerald); stroke-linecap: round; stroke-dasharray: 50.27; stroke-dashoffset: 0 }
      [data-state="paired"] .cd .prog { animation: drain 3s linear forwards }
      .kept .cd .prog { animation: none !important }
      @keyframes drain { to { stroke-dashoffset: 50.27 } }
      .linkbtn { margin-top: 12px; border: 0; background: none; padding: 0; color: var(--ink); font-weight: 600; font-size: 13px; text-decoration: underline; text-decoration-color: var(--border-strong); text-underline-offset: 3px }
      .linkbtn:hover { text-decoration-color: var(--coral) }
      .btnrow { display: flex; gap: 10px; justify-content: center; flex-wrap: wrap }
      .btn { display: inline-flex; align-items: center; gap: 7px; padding: 10px 18px; border-radius: 10px; border: 1px solid var(--border-strong); background: var(--surface); font-size: 14px; font-weight: 600; text-decoration: none }
      .btn:hover { background: var(--hover) }
      .btn.primary { border-color: transparent; background: var(--coral); color: var(--on-accent) }
      .btn.primary:hover { background: var(--coral-hover) }
      .btn:disabled { opacity: .55; cursor: default }
      .retry { margin: 18px 24px 0; align-items: center; gap: 8px; text-align: left; border: 1px solid var(--border); border-radius: 12px; background: var(--bg); padding: 10px 10px 10px 14px; font-size: 13px; color: var(--secondary) }
      .retry p { flex: 1; min-width: 0; margin: 0 }
      .retry code { display: block; margin-top: 4px; font: 13px/1.4 var(--mono); color: var(--ink); overflow-wrap: anywhere; user-select: all }
      .retry code::before { content: '$ '; color: var(--tertiary) }
      .iconbtn { border: 1px solid var(--border); background: var(--surface); border-radius: 8px; width: 32px; height: 32px; display: grid; place-items: center; flex: none; color: var(--secondary) }
      .iconbtn:hover { color: var(--ink); border-color: var(--border-strong) }
      .iconbtn svg { width: 15px; height: 15px; fill: none; stroke: currentColor; stroke-width: 1.7; stroke-linecap: round; stroke-linejoin: round }
      .iconbtn .ok, .iconbtn.done .copy { display: none }
      .iconbtn.done .ok { display: block; color: var(--emerald) }
      .pc-f { margin-top: 26px; display: flex; align-items: center; justify-content: center; gap: 8px; padding: 13px 16px; border-top: 1px solid var(--border); background: var(--bg); font: 11.5px/1.3 var(--mono); color: var(--secondary); overflow-wrap: anywhere }
      .pc-f i { flex: none; width: 6px; height: 6px; border-radius: 50%; background: var(--coral) }
      [data-state="paired"] .pc-f i { background: var(--emerald) }
      :is([data-state="missing"], [data-state="error"]) .pc-f i { background: var(--tertiary) }
      [hidden] { display: none !important }
      @media (prefers-reduced-motion: reduce) { *, *::before { animation: none !important; transition: none !important } [data-state="paired"] .badge { transform: none; opacity: 1 } }
    </style>
  </head>
  <body>
    <main id="fvo-pair-root" class="pc" data-foveo-pair="1" data-state="waiting" aria-live="polite">
      <div class="pc-h">
        <div class="brand"><svg class="mk" viewBox="0 0 64 64" width="20" height="20" aria-hidden="true"><path d="M6 21V13Q6 6 13 6H21M43 6H51Q58 6 58 13V21M58 43V51Q58 58 51 58H43M21 58H13Q6 58 6 51V43" fill="none" stroke="currentColor" stroke-width="5.5" stroke-linecap="round" stroke-linejoin="round"/><circle cx="32" cy="32" r="13" fill="#fff"/><circle cx="32" cy="32" r="10.5" fill="#E0523C"/></svg>Foveo</div>
        <span class="chip"><i></i><span id="fvo-pair-chip">Live</span></span>
      </div>
      <div class="route" aria-hidden="true">
        <div class="node"><div class="tile"><svg class="glyph" viewBox="0 0 24 24"><rect x="2.5" y="4" width="19" height="16" rx="3.5"/><path d="m6.5 9.5 2.6 2.5-2.6 2.5M12 14.5h5"/></svg></div><span>Mac · CLI</span></div>
        <div class="track"><i class="dot"></i></div>
        <div class="node hub"><div class="tile"><svg class="mk" viewBox="0 0 64 64" width="28" height="28"><path d="M6 21V13Q6 6 13 6H21M43 6H51Q58 6 58 13V21M58 43V51Q58 58 51 58H43M21 58H13Q6 58 6 51V43" fill="none" stroke="currentColor" stroke-width="5" stroke-linecap="round" stroke-linejoin="round"/><circle cx="32" cy="32" r="13" fill="#fff"/><circle cx="32" cy="32" r="10.5" fill="#E0523C"/></svg></div><span>Foveo hub</span></div>
        <div class="track t2"><i class="dot"></i></div>
        <div class="node chrome"><div class="tile"><svg class="glyph" viewBox="0 0 24 24"><rect x="2.5" y="3.5" width="19" height="17" rx="3.5"/><path d="M2.5 8.5h19"/><circle cx="5.6" cy="6" r=".4"/><circle cx="7.6" cy="6" r=".4"/></svg><span class="badge" id="fvo-pair-icon"><svg viewBox="0 0 24 24"><path d="M7 12.5l3.2 3.2L17 9"/></svg></span></div><span>Chrome</span></div>
      </div>
      <h1 id="fvo-pair-title">Pairing with Chrome…</h1>
      <p id="fvo-pair-message" class="msg">Keep this tab open. It only takes a second.</p>
      <div class="legs" id="fvo-pair-legs" aria-live="polite">
        <div class="leg" id="fvo-leg-eyes" data-leg="pending">
          <div class="leg-main">
            <span class="leg-title">Sending captures (Eyes)</span>
            <span class="leg-detail" id="fvo-leg-eyes-detail">Waiting to connect…</span>
          </div>
          <span class="leg-pill" id="fvo-leg-eyes-status">Pending</span>
        </div>
        <div class="leg" id="fvo-leg-hands" data-leg="pending">
          <div class="leg-main">
            <span class="leg-title">Allowing control (Hands)</span>
            <span class="leg-detail" id="fvo-leg-hands-detail">Waiting to connect…</span>
          </div>
          <span class="leg-pill" id="fvo-leg-hands-status">Pending</span>
        </div>
      </div>
      <div class="act">
        <div class="a-paired">
          <span class="cd"><svg viewBox="0 0 22 22" aria-hidden="true"><circle class="trk" cx="11" cy="11" r="8"/><circle class="prog" cx="11" cy="11" r="8"/></svg><span id="fvo-pair-countdown">Closing tab in 3s…</span></span>
          <div class="sample-row" id="fvo-pair-sample-row" hidden><a class="btn" id="fvo-pair-sample" href="/sample">Test on sample</a></div>
          <div><button type="button" class="linkbtn" id="fvo-pair-keep">Keep open</button></div>
        </div>
        <div class="a-missing" id="fvo-pair-help">
          <div class="btnrow">
            <a class="btn primary" href="https://usefoveo.com/#install" target="_blank" rel="noopener noreferrer">Add Foveo to Chrome</a>
            <button type="button" class="btn" id="retry">Retry pairing</button>
          </div>
        </div>
      </div>
      <div class="retry">
        <p>Or ask your agent for a new link, or run this in the source folder<br><code>${retryCommand}</code></p>
        <button type="button" class="iconbtn" id="fvo-pair-copy" title="Copy command" aria-label="Copy command"><svg class="copy" viewBox="0 0 16 16"><rect x="5" y="5" width="8.5" height="8.5" rx="2"/><path d="M10.5 5V3.8A1.3 1.3 0 0 0 9.2 2.5H3.8a1.3 1.3 0 0 0-1.3 1.3v5.4a1.3 1.3 0 0 0 1.3 1.3H5"/></svg><svg class="ok" viewBox="0 0 16 16"><path d="m3.5 8.5 3 3 6-7"/></svg></button>
      </div>
      <footer class="pc-f"><i></i><span id="fvo-pair-meta">${escapedUrl}</span></footer>
    </main>
    <script>
      (function () {
        var root = document.getElementById('fvo-pair-root');
        var title = document.getElementById('fvo-pair-title');
        var message = document.getElementById('fvo-pair-message');
        var chip = document.getElementById('fvo-pair-chip');
        var copy = document.getElementById('fvo-pair-copy');
        var command = document.querySelector('.retry code');

        // The Mac app swaps the command for its own menu action, leaving nothing to copy.
        if (!command) copy.hidden = true;
        copy.onclick = function () {
          navigator.clipboard.writeText(command.textContent).then(function () {
            copy.classList.add('done');
            setTimeout(function () { copy.classList.remove('done'); }, 1400);
          }, function () {});
        };

        function fail(heading, text) {
          root.setAttribute('data-state', 'error');
          chip.textContent = 'Failed';
          title.textContent = heading;
          message.textContent = text;
        }

        // Reload so Chrome injects the newly installed content script. The
        // fragment stays in this tab and the original link is still single use.
        document.getElementById('retry').onclick = async function () {
          this.disabled = true;
          try {
            const response = await fetch(location.pathname, { cache: 'no-store' });
            if (response.ok) return location.reload();
          } catch {}
          fail('Pairing link expired', 'Ask your agent for a new Foveo pairing link.');
        };
        setTimeout(function () {
          if (root.getAttribute('data-state') !== 'waiting') return;
          if (!window.location.hash || window.location.hash.length < 17) {
            fail('Missing pairing code', 'Ask your agent for a new Foveo pairing link.');
          } else {
            root.setAttribute('data-state', 'missing');
            chip.textContent = 'Not found';
            title.textContent = 'Foveo isn’t in this Chrome yet';
            message.textContent = 'Add the extension in this browser profile, come back to this tab, then retry. The link stays valid a few more minutes.';
          }
        }, 1500);
      })();
    </script>
  </body>
</html>
`;
  return source ? html : html.replaceAll('run this in the source folder<br>', 'run<br>');
}

export function renderSamplePageHtml(bridgeUrl: string): string {
  const escapedUrl = bridgeUrl.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
  return `<!doctype html>
<html lang="en" data-foveo-sample="1">
  <head>
    <meta charset="UTF-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1.0" />
    <meta name="referrer" content="no-referrer" />
    <title>Foveo Sample</title>
    <style>
      :root {
        --coral: #E0523C;
        --coral-hover: #CC4430;
        --emerald: #2FA85A;
        --emerald-soft: rgba(47,168,90,0.14);
        --bg: #FAF9F7;
        --surface: #FFFFFF;
        --subtle: #F2F0EC;
        --ink: #141416;
        --secondary: #5C5C66;
        --border: rgba(20,20,22,0.1);
        --border-strong: rgba(20,20,22,0.18);
        --font-sans: "DM Sans", -apple-system, BlinkMacSystemFont, "Segoe UI", system-ui, sans-serif;
        --mono: ui-monospace, "SF Mono", SFMono-Regular, Menlo, Consolas, monospace;
      }
      @media (prefers-color-scheme: dark) {
        :root {
          --bg: #0D0D0F;
          --surface: #151518;
          --subtle: #1D1D22;
          --ink: #F5F5F7;
          --secondary: #9898A3;
          --border: rgba(255,255,255,0.1);
          --border-strong: rgba(255,255,255,0.18);
        }
      }
      * { box-sizing: border-box }
      html { color-scheme: light dark }
      body { margin: 0; min-height: 100vh; display: grid; place-items: center; padding: 24px; background: var(--bg); color: var(--ink); font: 14px/1.5 var(--font-sans) }
      .card { width: min(460px, 100%); background: var(--surface); border: 1px solid var(--border); border-radius: 18px; padding: 24px; box-shadow: 0 12px 32px rgba(20,20,22,0.1) }
      .top { display: flex; align-items: center; justify-content: space-between; gap: 12px; margin-bottom: 10px }
      h1 { margin: 0; font-size: 20px; font-weight: 620; letter-spacing: -.02em }
      .pill { font: 600 11px/1 var(--mono); padding: 5px 9px; border-radius: 999px; background: var(--subtle); color: var(--secondary); border: 1px solid var(--border) }
      .pill.ok { background: var(--emerald-soft); color: var(--emerald); border-color: color-mix(in srgb, var(--emerald) 35%, transparent) }
      .sub { margin: 0 0 18px; color: var(--secondary); font-size: 13px }
      .field { margin-bottom: 12px }
      label.lbl { display: block; font-size: 12px; font-weight: 500; color: var(--secondary); margin-bottom: 4px }
      input[type="text"], input[type="email"], input[type="password"], select {
        width: 100%; height: 36px; padding: 0 10px; border-radius: 8px; border: 1px solid var(--border-strong); background: var(--surface); color: var(--ink); font: inherit;
      }
      .check { display: flex; align-items: center; gap: 8px; margin: 14px 0 16px; font-size: 13px }
      .row { display: flex; align-items: center; justify-content: space-between; gap: 12px }
      button { height: 36px; padding: 0 16px; border: 0; border-radius: 9px; background: var(--coral); color: #fff; font: 600 13.5px var(--font-sans); cursor: pointer }
      button:hover { background: var(--coral-hover) }
      #sample-status { font-size: 13px; color: var(--secondary) }
      #sample-status.saved { color: var(--emerald); font-weight: 600 }
      .meta { margin-top: 18px; padding-top: 12px; border-top: 1px solid var(--border); font: 11.5px var(--mono); color: var(--secondary) }
    </style>
  </head>
  <body>
    <main class="card" id="fvo-sample-root">
      <div class="top">
        <h1>Foveo Sample Form</h1>
        <span class="pill" id="sample-pill">Harmless local sample</span>
      </div>
      <p class="sub">Try Pin Mode (Eyes) or let your agent fill and save this harmless form (Hands). Nothing leaves this computer.</p>
      <form id="sample-form">
        <div class="field">
          <label class="lbl" for="sample-name">Full name</label>
          <input id="sample-name" name="name" type="text" placeholder="Ada Lovelace" />
        </div>
        <div class="field">
          <label class="lbl" for="sample-email">Email</label>
          <input id="sample-email" name="email" type="email" placeholder="ada@example.com" />
        </div>
        <div class="field">
          <label class="lbl" for="sample-plan">Plan</label>
          <select id="sample-plan" name="plan">
            <option value="Basic">Basic</option>
            <option value="Pro">Pro</option>
            <option value="Team">Team</option>
          </select>
        </div>
        <div class="field">
          <label class="lbl" for="sample-secret">Password (always masked)</label>
          <input id="sample-secret" name="password" type="password" value="sample-masked-value" />
        </div>
        <label class="check">
          <input id="sample-subscribe" type="checkbox" />
          <span>Subscribe to updates</span>
        </label>
        <div class="row">
          <span id="sample-status" role="status">Not saved yet</span>
          <button id="sample-save" type="submit">Save sample</button>
        </div>
      </form>
      <div class="meta">Local Hub: ${escapedUrl}</div>
    </main>
    <script>
      (function () {
        var form = document.getElementById('sample-form');
        var nameInput = document.getElementById('sample-name');
        var planSelect = document.getElementById('sample-plan');
        var statusEl = document.getElementById('sample-status');
        var pillEl = document.getElementById('sample-pill');
        var saves = 0;
        form.addEventListener('submit', function (event) {
          event.preventDefault();
          saves += 1;
          var who = (nameInput.value || '').trim();
          statusEl.textContent = who ? 'Saved for ' + who + ' (' + planSelect.value + ')' : 'Sample saved (' + planSelect.value + ')';
          statusEl.classList.add('saved');
          pillEl.textContent = 'Sample passed';
          pillEl.classList.add('ok');
          document.documentElement.dataset.foveoSampleSaved = String(saves);
        });
      })();
    </script>
  </body>
</html>
`;
}
