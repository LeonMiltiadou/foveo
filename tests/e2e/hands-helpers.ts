// Shared set-up for the browser Hands suites: the real built daemon, real Chromium with the
// unpacked extension, the hands-lab fixture site and a real MCP client. Nothing is mocked.
import { randomBytes } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { expect, type Page } from '@playwright/test';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import { startHandsLab, type HandsLab } from '../fixtures/hands-lab/server.js';
import {
  getFreePort,
  launchChromiumWithExtension,
  makeTempDir,
  removeDirSafe,
  startBuiltDaemon,
  type DaemonHandle,
  type ExtensionBrowserHandle,
} from './helpers.js';

export type Json = Record<string, any>;

export interface HandsRig {
  home: string;
  daemon: DaemonHandle;
  browser: ExtensionBrowserHandle;
  lab: HandsLab;
  canary: string;
  mcp: Client;
  /** Console errors and page errors seen on lab pages. */
  pageErrors: string[];
  close: () => Promise<void>;
}

export async function startHandsRig(name: string, nativeBackground = false): Promise<HandsRig> {
  const canary = `canary${randomBytes(6).toString('hex')}`;
  const home = makeTempDir(`foveo-${name}-`);
  // Undo whatever started if a later step fails, newest first, so a failed set-up leaks nothing.
  const cleanup: Array<() => Promise<unknown> | void> = [() => removeDirSafe(home)];
  const close = async () => {
    for (const undo of cleanup.reverse()) await Promise.resolve(undo()).catch(() => undefined);
  };
  try {
    const storeDir = path.join(home, 'store');
    const daemon = await startBuiltDaemon({ homeDir: home, storeDir, port: await getFreePort() });
    cleanup.push(() => daemon.stop());
    const lab = await startHandsLab(canary);
    cleanup.push(() => lab.close());
    const browser = await launchChromiumWithExtension(path.join(home, 'chrome'), 1, undefined, false, [], undefined, nativeBackground);
    cleanup.push(() => browser.close());
    // Pair this browser with the hub the way the pairing tab would.
    await browser.serviceWorker.evaluate(async ({ serverUrl, token }) => {
      await chrome.storage.local.set({ foveoSettings: { serverUrl, token } });
    }, { serverUrl: daemon.baseUrl, token: daemon.token });
    const mcp = new Client({ name: `hands-${name}`, version: '1' });
    await mcp.connect(new StreamableHTTPClientTransport(new URL(`${daemon.baseUrl}/mcp`), {
      requestInit: { headers: { Authorization: `Bearer ${daemon.token}` } },
    }));
    cleanup.push(() => mcp.close());
    return { home, daemon, browser, lab, canary, mcp, pageErrors: [], close };
  } catch (error) {
    await close();
    throw error;
  }
}

/** Opens the popup like a person, turns Hands on in Settings, and waits until the browser is listening. */
export async function turnHandsOn(rig: HandsRig, shot?: string): Promise<void> {
  const popup = await rig.browser.context.newPage();
  await popup.setViewportSize({ width: 340, height: 560 });
  await popup.goto(`chrome-extension://${rig.browser.extensionId}/popup.html`, { waitUntil: 'domcontentloaded' });
  await expect(popup.locator('#status-badge')).toHaveText('Hub ready');
  await popup.locator('#settings-btn').click();
  await expect(popup.locator('#hands')).toBeVisible();
  await expect(popup.locator('#hands-switch')).not.toBeChecked();
  await popup.locator('#hands .switch').click();
  await expect(popup.locator('#hands-sub')).toHaveText('On · your agent can use this browser', { timeout: 15_000 });
  if (shot) await popup.screenshot({ path: shot });
  await popup.close();
  await expect.poll(async () => (await status(rig)).surfaces?.browser?.executors, { timeout: 15_000 }).toBe(1);
}

export async function openLab(rig: HandsRig, page: string): Promise<Page> {
  const tab = await rig.browser.context.newPage();
  await tab.setViewportSize({ width: 1180, height: 820 });
  tab.on('pageerror', (error) => rig.pageErrors.push(`pageerror: ${error.message}`));
  tab.on('console', (message) => {
    if (message.type() === 'error') rig.pageErrors.push(`console: ${message.text()}`);
  });
  await tab.goto(rig.lab.url(page), { waitUntil: 'load' });
  await tab.bringToFront();
  return tab;
}

export function toolText(result: Json): string {
  return (result.content as Array<{ type: string; text?: string }>).filter((c) => c.type === 'text').map((c) => c.text).join('\n');
}

export async function tool(rig: HandsRig, name: string, args: Json = {}): Promise<{ raw: Json; text: string; json: Json }> {
  const raw = await rig.mcp.callTool({ name, arguments: args }, undefined, { timeout: 60_000 }) as Json;
  const text = toolText(raw);
  let json: Json = {};
  try {
    json = JSON.parse(text.split('\n\n')[0]);
  } catch {
    // look returns meta, outline and a note
  }
  return { raw, text, json };
}

export async function status(rig: HandsRig, includeHidden = false): Promise<Json> {
  const query = includeHidden ? '?include_hidden=1' : '';
  const res = await fetch(`${rig.daemon.baseUrl}/v1/hands/status${query}`, { headers: { Authorization: `Bearer ${rig.daemon.token}` } });
  return await res.json() as Json;
}

export async function planState(rig: HandsRig, planId: string): Promise<Json> {
  const res = await fetch(`${rig.daemon.baseUrl}/v1/hands/plans/${planId}`, { headers: { Authorization: `Bearer ${rig.daemon.token}` } });
  return await res.json() as Json;
}

export async function waitPlan(rig: HandsRig, planId: string, done: (s: string) => boolean = (s) => !['running', 'paused', 'paused_by_user', 'waiting', 'stopping'].includes(s), timeoutMs = 30_000): Promise<Json> {
  const deadline = Date.now() + timeoutMs;
  let last: Json = {};
  while (Date.now() < deadline) {
    last = await planState(rig, planId);
    if (done(last.status)) return last;
    await new Promise((r) => setTimeout(r, 50));
  }
  throw new Error(`Plan ${planId} did not settle: ${JSON.stringify({ status: last.status, reason: last.reason })}`);
}

export const refFor = (outline: string, line: RegExp): string => {
  const found = outline.split('\n').find((l) => line.test(l));
  const ref = found ? /\[(g\d+:(?:f\d+:)?e\d+)\]/.exec(found)?.[1] : undefined;
  if (!ref) throw new Error(`No ref for ${line} in:\n${outline}`);
  return ref;
};

export function handsLog(rig: HandsRig): string {
  const file = path.join(rig.home, 'store', 'hands', 'log.jsonl');
  return fs.existsSync(file) ? fs.readFileSync(file, 'utf8') : '';
}

/** Raw SSE text from the hub, to check redaction byte for byte. */
export function openEvents(rig: HandsRig) {
  const controller = new AbortController();
  let raw = '';
  const ready = (async () => {
    const res = await fetch(`${rig.daemon.baseUrl}/v1/hands/events`, {
      headers: { Authorization: `Bearer ${rig.daemon.token}` }, signal: controller.signal,
    });
    const reader = res.body!.getReader();
    const decoder = new TextDecoder();
    void (async () => {
      try {
        for (;;) {
          const { value, done } = await reader.read();
          if (done) return;
          raw += decoder.decode(value, { stream: true });
        }
      } catch {
        // closed
      }
    })();
  })();
  return { ready, raw: () => raw, close: () => controller.abort() };
}

/** The pill inside #foveo-root's shadow root. */
export const pill = (page: Page) => page.locator('#foveo-root .fvh-pill');
