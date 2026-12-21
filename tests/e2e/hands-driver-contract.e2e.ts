// The Hands driver contract, end to end: the real built daemon, a real loopback executor speaking
// the HTTP long-poll channel, real SSE, real MCP clients (Streamable HTTP and stdio) and the real
// CLI. The executor here stands in for the browser executor, which ships separately.
import { spawnSync } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { expect, test } from '@playwright/test';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import {
  getFreePort,
  makeTempDir,
  MCP_CLI_PATH,
  REPO_ROOT,
  removeDirSafe,
  runBuiltCli,
  startBuiltDaemon,
  type DaemonHandle,
} from './helpers.js';

test.describe.configure({ mode: 'serial' });

const EXTENSION_ID = 'abcdefghijklmnopabcdefghijklmnop';
const CANARY = `canary-${randomBytes(8).toString('hex')}`;

type Json = Record<string, any>;

// RFC 8785, written independently of the hub so the test checks the hash rather than echoing it.
function jcs(value: unknown): string {
  if (Array.isArray(value)) return `[${value.map(jcs).join(',')}]`;
  if (value && typeof value === 'object') {
    const entries = Object.entries(value).filter(([, v]) => v !== undefined)
      .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
    return `{${entries.map(([k, v]) => `${JSON.stringify(k)}:${jcs(v)}`).join(',')}}`;
  }
  return JSON.stringify(value);
}

function deferred() {
  let resolve!: () => void;
  const promise = new Promise<void>((r) => { resolve = r; });
  return { promise, resolve };
}

/** Shared page state for every loopback executor in this file. */
const page = {
  origin: 'https://shop.example.test',
  generation: 4,
  version: 'v1',
  runs: 0,
  pace: undefined as string | undefined,
  previews: 0,
  stops: [] as Json[],
  decides: [] as Json[],
  hold: null as ReturnType<typeof deferred> | null,
  /** A hung page: the executor never answers a stop. */
  ignoreStop: false,
  receipt: 'confirmed' as 'confirmed' | 'legacy' | 'unconfirmed',
};

class LoopbackExecutor {
  private controller = new AbortController();
  private stopped = new Set<string>();
  private running = false;

  constructor(private base: string, private token: string, private origin?: string, private label = 'Loopback executor', private tab = 7) {}

  private headers(): Record<string, string> {
    return {
      Authorization: `Bearer ${this.token}`, 'Content-Type': 'application/json',
      ...(this.origin ? { Origin: this.origin } : {}),
    };
  }

  private post(route: string, body: unknown) {
    return fetch(`${this.base}/v1/hands/executor/${route}`, { method: 'POST', headers: this.headers(), body: JSON.stringify(body) });
  }

  start(afterCommandLabel?: string): void {
    this.running = true;
    void (async () => {
      while (this.running) {
        try {
          const res = await fetch(`${this.base}/v1/hands/executor/poll?surface=browser&label=${encodeURIComponent(this.label)}`, {
            headers: this.headers(), signal: this.controller.signal,
          });
          if (res.status === 204) continue;
          if (!res.ok) throw new Error(`poll ${res.status}`);
          void this.handle(await res.json() as Json);
          if (afterCommandLabel) this.label = afterCommandLabel;
        } catch {
          if (!this.running) return;
          await new Promise((r) => setTimeout(r, 100));
        }
      }
    })();
  }

  stop(): void {
    this.running = false;
    this.controller.abort();
  }

  async targets(): Promise<void> {
    await this.post('event', { kind: 'targets', targets: [{ id: `tab:${this.tab}`, surface: 'browser', title: 'Shop', origin: page.origin, active: true }] });
  }

  private async handle(cmd: Json): Promise<void> {
    const binding = { surface: 'browser', origin: page.origin, tab: this.tab };
    if (cmd.kind === 'look') {
      await this.post('result', {
        command_id: cmd.id, ok: true, result: {
          generation: page.generation, binding,
          outline: `textbox "Message" [g${page.generation}:e2]\nbutton "Send" [g${page.generation}:e3]`,
        },
      });
    } else if (cmd.kind === 'preview') {
      page.previews += 1;
      const steps = (cmd.plan.steps as Json[]).map((step, index) => {
        const ref = step.target?.ref as string | undefined;
        return ref
          ? { i: index + 1, resolved: 'now', tier: 'write', ref, fingerprint: `${page.version}:${ref}` }
          : { i: index + 1, resolved: 'late', tier: 'unknown' };
      });
      await this.post('result', { command_id: cmd.id, ok: true, result: { generation: page.generation, binding, steps } });
    } else if (cmd.kind === 'run') {
      page.runs += 1;
      page.pace = cmd.plan.pace;
      const steps = cmd.plan.steps as Json[];
      const results: Json[] = steps.map((_, index) => ({ i: index + 1, status: 'not_run' }));
      for (const [index, step] of steps.entries()) {
        await this.post('event', { kind: 'step.started', plan_id: cmd.plan_id, step: index + 1, do: step.do });
        if (page.hold) await page.hold.promise;
        if (this.stopped.has(cmd.plan_id)) {
          results[index] = { i: index + 1, status: 'unknown' };
          await this.post('result', { command_id: cmd.id, ok: true, result: { status: 'stopped', reason: 'stopped', steps: results } });
          return;
        }
        const effect = page.receipt !== 'confirmed' && index === 1 ? 'sent' : 'confirmed';
        results[index] = { i: index + 1, status: 'ok', effect, ms: 3 };
        await this.post('event', { kind: 'step.finished', plan_id: cmd.plan_id, step: index + 1, do: step.do, status: 'ok', effect, ms: 3 });
      }
      await this.post('result', { command_id: cmd.id, ok: true, result: { status: page.receipt === 'unconfirmed' ? 'unconfirmed' : 'done', steps: results } });
    } else if (cmd.kind === 'stop') {
      page.stops.push(cmd);
      if (page.ignoreStop) return;
      this.stopped.add(cmd.plan_id);
      page.hold?.resolve();
    } else if (cmd.kind === 'decide') {
      page.decides.push(cmd);
    }
  }
}

/** A Server-Sent Events reader that keeps the raw text, so redaction can be checked byte for byte. */
function openEvents(base: string, token: string, lastEventId?: string) {
  const events: Json[] = [];
  let raw = '';
  let buffer = '';
  const req = http.get(`${base}/v1/hands/events`, {
    headers: { Authorization: `Bearer ${token}`, ...(lastEventId ? { 'Last-Event-ID': lastEventId } : {}) },
  });
  const ready = new Promise<number>((resolve, reject) => {
    req.on('response', (res) => {
      resolve(res.statusCode ?? 0);
      res.setEncoding('utf8');
      res.on('data', (chunk: string) => {
        raw += chunk;
        buffer += chunk;
        let split: number;
        while ((split = buffer.indexOf('\n\n')) >= 0) {
          const frame = buffer.slice(0, split);
          buffer = buffer.slice(split + 2);
          const id = /^id: (\d+)$/m.exec(frame)?.[1];
          const kind = /^event: (.+)$/m.exec(frame)?.[1];
          const data = /^data: (.+)$/m.exec(frame)?.[1];
          if (kind && data) events.push({ id: Number(id), kind, ...JSON.parse(data) });
        }
      });
    });
    req.on('error', reject);
  });
  return {
    events,
    ready,
    raw: () => raw,
    close: () => req.destroy(),
    async waitFor(match: (e: Json) => boolean, timeoutMs = 10_000): Promise<Json> {
      const deadline = Date.now() + timeoutMs;
      while (Date.now() < deadline) {
        const found = events.find(match);
        if (found) return found;
        await new Promise((r) => setTimeout(r, 25));
      }
      throw new Error(`No matching event. Saw: ${events.map((e) => e.kind).join(', ')}`);
    },
  };
}

/** A raw request, so Origin and forwarding headers reach the hub exactly as sent. */
function rawRequest(base: string, route: string, options: { method?: string; headers?: Record<string, string>; body?: unknown; timeoutMs?: number }) {
  return new Promise<{ status: number; body: Json; headers: http.IncomingHttpHeaders }>((resolve, reject) => {
    const req = http.request(`${base}${route}`, { method: options.method ?? 'GET', headers: options.headers }, (res) => {
      let text = '';
      res.setEncoding('utf8');
      res.on('data', (chunk) => { text += chunk; });
      res.on('end', () => resolve({ status: res.statusCode ?? 0, headers: res.headers, body: text ? JSON.parse(text) : {} }));
    });
    req.on('error', reject);
    req.setTimeout(options.timeoutMs ?? 5_000, () => req.destroy(new Error('timeout')));
    if (options.body !== undefined) req.write(JSON.stringify(options.body));
    req.end();
  });
}

let home = '';
let storeDir = '';
let daemon: DaemonHandle;
let executor: LoopbackExecutor;
const tokens: Record<'executor' | 'run' | 'read' | 'decide' | 'executor2', string> = { executor: '', run: '', read: '', decide: '', executor2: '' };

const env = () => ({ HOME: home, USERPROFILE: home, FOVEO_DIR: storeDir, FOVEO_HOME: undefined, FOVEO_PORT: String(daemon.port) });
const cli = (args: string[]) => runBuiltCli(args, env());

async function api(method: string, route: string, token: string, body?: unknown) {
  const res = await fetch(`${daemon.baseUrl}${route}`, {
    method, headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
  return { status: res.status, body: await res.json().catch(() => ({})) as Json };
}

async function mcpClient(name: string) {
  const client = new Client({ name, version: '1' });
  await client.connect(new StreamableHTTPClientTransport(new URL(`${daemon.baseUrl}/mcp`), {
    requestInit: { headers: { Authorization: `Bearer ${daemon.token}` } },
  }));
  return client;
}

async function toolNames(name: string): Promise<string[]> {
  const client = await mcpClient(name);
  try {
    return (await client.listTools()).tools.map((t) => t.name);
  } finally {
    await client.close();
  }
}

async function config(...args: string[]): Promise<Json> {
  const result = await cli(['hands', 'config', ...args]);
  expect(result.code, result.stderr).toBe(0);
  return JSON.parse(result.stdout) as Json;
}

async function mint(scopes: string): Promise<string> {
  const result = await cli(['hands', 'token', 'create', '--scopes', scopes, '--ttl', '1h', '--label', 'contract test', '--json']);
  expect(result.code, result.stderr).toBe(0);
  const created = JSON.parse(result.stdout) as Json;
  expect(created.token).toMatch(/^fvh_[a-f0-9]{64}$/);
  expect(created.scopes).toEqual(scopes.split(','));
  return created.token as string;
}

async function waitForPlan(planId: string, done: (status: string) => boolean = (s) => !['running', 'paused', 'waiting'].includes(s)) {
  const deadline = Date.now() + 10_000;
  let last: Json = {};
  while (Date.now() < deadline) {
    last = (await api('GET', `/v1/hands/plans/${planId}`, tokens.read)).body;
    if (done(last.status)) return last;
    await new Promise((r) => setTimeout(r, 25));
  }
  throw new Error(`Plan ${planId} did not settle: ${JSON.stringify({ status: last.status, reason: last.reason })}`);
}

const notePlan = (requestId: string, extra: Json = {}) => ({
  intent: 'Write a note and save it',
  request_id: requestId,
  steps: [
    { do: 'fill', target: { ref: 'g4:e2' }, text: `hello ${CANARY}` },
    { do: 'press', target: { role: 'button', name: 'Save' } },
  ],
  ...extra,
});

test.beforeAll(async () => {
  home = makeTempDir('foveo-hands-');
  storeDir = path.join(home, 'store');
  daemon = await startBuiltDaemon({ homeDir: home, storeDir, port: await getFreePort() });
});

test.afterAll(async () => {
  executor?.stop();
  await daemon?.stop();
  removeDirSafe(home);
});

test('fresh install: Hands is off, MCP lists only the Eyes tools and the driver routes refuse', async () => {
  const names = await toolNames('fresh-agent');
  expect(names).toEqual(expect.arrayContaining(['get_pins', 'resolve_pins', 'clear_pins']));
  expect(names.filter((n) => n.startsWith('hands_'))).toEqual([]);
  expect(fs.existsSync(path.join(storeDir, 'hands.json'))).toBe(false);

  const status = await api('GET', '/v1/hands/status', daemon.token);
  expect(status.status).toBe(200);
  expect(status.body).toMatchObject({ ok: true, protocol: 1, enabled: false, plan: null });
  expect(status.body.capabilities).toEqual(expect.arrayContaining(['preview', 'plan_hash', 'events', 'decisions']));
  expect((await api('POST', '/v1/hands/plans', daemon.token, notePlan('r-off'))).body).toMatchObject({ error: 'hands_off' });
  expect((await api('GET', '/v1/hands/executor/poll', daemon.token)).status).toBe(403);
  // Eyes is untouched.
  expect((await api('GET', '/health', daemon.token)).body).toMatchObject({ ok: true, service: 'foveo' });
});

test('driver-only mode hides hands_* from MCP while the HTTP driver API works', async () => {
  // A legacy preference must not invalidate the policy or drop its restrictions.
  const file = path.join(storeDir, 'hands.json');
  fs.writeFileSync(file, JSON.stringify({ pace: 'calm', clients: 'driver-only' }), { mode: 0o600 });
  const policy = await config('--enable', '--extension-id', EXTENSION_ID);
  expect(JSON.parse(fs.readFileSync(file, 'utf8'))).not.toHaveProperty('pace');
  expect(policy).toMatchObject({
    enabled: true, clients: 'driver-only', approval: 'builtin', trust_mode: 'promptless', decide_on: 'sensitive', decision_timeout_ms: 120000,
    deny_apps: [], deny_origins: [], ask_apps: [], ask_origins: [], pinnedExtensionId: EXTENSION_ID, allowRemote: false,
  });
  expect((await config('--trust-mode', 'confirm_risky')).trust_mode).toBe('confirm_risky');
  expect((await config('--trust-mode', 'strict')).trust_mode).toBe('strict');
  expect((await config('--trust-mode', 'promptless')).trust_mode).toBe('promptless');
  expect(fs.statSync(path.join(storeDir, 'hands.json')).mode & 0o777).toBe(0o600);
  tokens.executor = await mint('hands:executor');
  tokens.executor2 = await mint('hands:executor');
  tokens.run = await mint('hands:read,hands:run');
  tokens.read = await mint('hands:read');
  tokens.decide = await mint('hands:decide');

  executor = new LoopbackExecutor(daemon.baseUrl, tokens.executor);
  executor.start();
  await expect.poll(async () => (await api('GET', '/v1/hands/status', tokens.read)).body.surfaces?.browser?.executors).toBe(1);
  await executor.targets();

  expect((await toolNames('driver-only-agent')).filter((n) => n.startsWith('hands_'))).toEqual([]);
  const status = await api('GET', '/v1/hands/status', tokens.run);
  expect(status.body).toMatchObject({ enabled: true, policy: { clients: 'driver-only', extension_pinned: true } });
  expect(status.body.targets).toEqual([expect.objectContaining({ id: 'tab:7', origin: page.origin })]);
  const look = await api('POST', '/v1/hands/look', tokens.run, { find: 'Send' });
  expect(look.status).toBe(200);
  expect(look.body).toMatchObject({ generation: 4, binding: { surface: 'browser', origin: page.origin } });
  expect(look.body.outline).toContain('button "Send" [g4:e3]');
  expect(look.body.note).toMatch(/untrusted/i);
  // Unknown fields are rejected, so a client cannot smuggle a selector or script.
  expect((await api('POST', '/v1/hands/look', tokens.run, { selector: '#send' })).status).toBe(400);
  expect((await api('POST', '/v1/hands/plans', tokens.run, notePlan('r-css', {
    steps: [{ do: 'press', target: { css: 'button.send' } }],
  }))).status).toBe(400);
});

test('MCP sees exactly the generated tools and can read and run, never decide', async () => {
  await config('--clients', 'mcp');
  const client = await mcpClient('hands-agent');
  try {
    const { tools } = await client.listTools();
    const hands = tools.filter((t) => t.name.startsWith('hands_'));
    expect(hands.map((t) => t.name).sort()).toEqual(['hands_end_session', 'hands_look', 'hands_run', 'hands_status', 'hands_stop']);
    expect(tools.map((t) => t.name)).not.toEqual(expect.arrayContaining(['hands_resume']));
    expect(tools.some((t) => /approve|decide|resume/.test(t.name))).toBe(false);

    // Tool descriptors match the generated ones from the single schema.
    const generated = await import(pathToFileURL(path.join(REPO_ROOT, 'packages/mcp/dist/hands/generated.js')).href);
    for (const descriptor of generated.HANDS_TOOL_DESCRIPTORS as Json[]) {
      const listed = hands.find((t) => t.name === descriptor.name)!;
      expect(listed.description).toBe(descriptor.description);
      expect(Object.keys(listed.inputSchema.properties ?? {}).sort()).toEqual(Object.keys(descriptor.inputSchema.properties).sort());
    }

    const status = JSON.parse((await client.callTool({ name: 'hands_status', arguments: {} }) as Json).content[0].text);
    expect(status).toMatchObject({ enabled: true, protocol: 1 });
    expect(status.scopes.sort()).toEqual(['hands:read', 'hands:run']);

    const look = await client.callTool({ name: 'hands_look', arguments: {} }) as Json;
    expect(look.content[0].text).toContain('button "Send" [g4:e3]');

    const run = await client.callTool({ name: 'hands_run', arguments: notePlan('r-mcp') }) as Json;
    expect(run.isError).toBeFalsy();
    expect(JSON.parse(run.content[0].text)).toMatchObject({ status: 'done', steps: [{ i: 1, status: 'ok' }, { i: 2, status: 'ok' }] });
  } finally {
    await client.close();
  }

  // A second agent window over stdio forwards to the hub that owns the port.
  const stdio = new Client({ name: 'stdio-hands', version: '1' });
  await stdio.connect(new StdioClientTransport({
    command: process.execPath, args: [MCP_CLI_PATH],
    env: Object.fromEntries(Object.entries({ ...process.env, ...env() }).filter(([, v]) => v !== undefined)) as Record<string, string>,
  }));
  try {
    const names = (await stdio.listTools()).tools.map((t) => t.name);
    expect(names).toEqual(expect.arrayContaining(['get_pins', 'hands_status', 'hands_look', 'hands_run', 'hands_stop']));
    const status = JSON.parse((await stdio.callTool({ name: 'hands_status', arguments: {} }) as Json).content[0].text);
    expect(status.executors).toEqual([expect.objectContaining({ connected: true, label: 'Loopback executor' })]);
    expect(status.plan.status).toBe('done');
    expect(status.plan.steps).toBeUndefined();
    expect(status.policy.builtin_guards).toBeUndefined();
    const full = JSON.parse((await stdio.callTool({ name: 'hands_status', arguments: { detail: 'full' } }) as Json).content[0].text);
    expect(full.plan.plan_id).toBe(status.plan.plan_id);
    expect(full.plan.steps).toHaveLength(2);
    expect(full.policy.builtin_guards.hard_stop_apps.password_managers).toBeGreaterThan(0);
  } finally {
    await stdio.close();
  }
});

test('a sent action stays unconfirmed across MCP, status and retries with old and current executors', async () => {
  const client = await mcpClient('receipt-agent');
  try {
    for (const receipt of ['legacy', 'unconfirmed'] as const) {
      page.receipt = receipt;
      const before = page.runs;
      const plan = notePlan('receipt-' + receipt);
      const run = await client.callTool({ name: 'hands_run', arguments: plan }) as Json;
      const result = JSON.parse(run.content[0].text);
      expect(result).toMatchObject({ ok: false, status: 'unconfirmed', reason: 'effect_unconfirmed' });
      const status = await client.callTool({ name: 'hands_status', arguments: {} }) as Json;
      expect(JSON.parse(status.content[0].text).plan).toMatchObject({ plan_id: result.plan_id, status: 'unconfirmed' });
      const replay = await api('POST', '/v1/hands/plans?wait=1', tokens.run, plan);
      expect(replay.body).toMatchObject({ plan_id: result.plan_id, ok: false, status: 'unconfirmed' });
      expect(page.runs).toBe(before + 1);
    }
  } finally {
    page.receipt = 'confirmed';
    await client.close();
  }
});

test('preview changes nothing and its plan_hash is RFC 8785 canonical; drift returns 409', async () => {
  const before = page.runs;
  const body = notePlan('r-preview', { mode: 'preview' });
  const first = await api('POST', '/v1/hands/plans', tokens.run, body);
  expect(first.status).toBe(200);
  expect(first.body).toMatchObject({
    expires_in_ms: 30000, verdict: 'runnable', binding: { surface: 'browser', origin: page.origin, tab: 7 },
    steps: [{ i: 1, do: 'fill', resolved: 'now', tier: 'write' }, { i: 2, do: 'press', resolved: 'late', tier: 'write' }],
  });
  expect(first.body.plan_hash).toMatch(/^sha256:[a-f0-9]{64}$/);

  // Same plan with its keys in another order: same hash.
  const shuffled = { steps: body.steps.map((s: Json) => Object.fromEntries(Object.entries(s).reverse())), mode: 'preview', intent: body.intent, request_id: 'r-preview' };
  const second = await api('POST', '/v1/hands/plans', tokens.run, shuffled);
  expect(second.body.plan_hash).toBe(first.body.plan_hash);
  expect(page.runs).toBe(before);

  const expected = 'sha256:' + createHash('sha256').update(jcs({
    protocol: 1,
    binding: { surface: 'browser', origin: page.origin, tab: 7 },
    generation: 4,
    steps: body.steps,
    fingerprints: [
      { i: 1, resolved: 'now', fingerprint: 'v1:g4:e2', ref: 'g4:e2' },
      { i: 2, resolved: 'late', fingerprint: null, ref: null },
    ],
  })).digest('hex');
  expect(first.body.plan_hash).toBe(expected);

  const run = await api('POST', '/v1/hands/plans?wait=1', tokens.run, notePlan('r-bound', { expected_plan_hash: expected }));
  expect(run.status).toBe(200);
  expect(run.body).toMatchObject({ status: 'done', plan_hash: expected });
  expect(page.runs).toBe(before + 1);

  page.version = 'v2';
  const drift = await api('POST', '/v1/hands/plans?wait=1', tokens.run, notePlan('r-drift', { expected_plan_hash: expected }));
  expect(drift.status).toBe(409);
  expect(drift.body).toMatchObject({ error: 'plan_hash_mismatch', expected_plan_hash: expected, status: 'error' });
  expect(drift.body.plan_hash).not.toBe(expected);
  expect(page.runs).toBe(before + 1);
});

test('request_id never repeats an action, a different body conflicts, and one plan runs at a time', async () => {
  const before = page.runs;
  page.hold = deferred();
  const first = await api('POST', '/v1/hands/plans', tokens.run, notePlan('r-once'));
  expect(first.status).toBe(202);
  const planId = first.body.plan_id as string;
  await expect.poll(() => page.runs).toBe(before + 1);

  const busy = await api('POST', '/v1/hands/plans', tokens.run, notePlan('r-other'));
  expect(busy.status).toBe(409);
  expect(busy.body).toMatchObject({ error: 'busy', plan_id: planId });

  expect(page.pace).toBe('fast');
  const retry = await api('POST', '/v1/hands/plans', tokens.run, notePlan('r-once', { pace: 'calm' }));
  expect(retry.body.plan_id).toBe(planId);
  const conflict = await api('POST', '/v1/hands/plans', tokens.run, notePlan('r-once', { intent: 'Something else' }));
  expect(conflict.status).toBe(409);
  expect(conflict.body).toMatchObject({ error: 'conflict' });

  page.hold.resolve();
  page.hold = null;
  expect(await waitForPlan(planId)).toMatchObject({ status: 'done' });
  const replay = await api('POST', '/v1/hands/plans?wait=1', tokens.run, notePlan('r-once'));
  expect(replay.status).toBe(200);
  expect(replay.body).toMatchObject({ plan_id: planId, status: 'done' });
  expect(page.runs).toBe(before + 1);
  expect((await api('POST', '/v1/hands/plans', tokens.run, notePlan(''))).status).toBe(400);
  expect((await api('POST', '/v1/hands/plans', tokens.run, { intent: 'No id', steps: notePlan('x').steps })).body).toMatchObject({ error: 'request_id_required' });
});

test('stop jumps the queue, is idempotent and reports the in-flight step as unknown', async () => {
  page.hold = deferred();
  const started = await api('POST', '/v1/hands/plans', tokens.run, notePlan('r-stop'));
  const planId = started.body.plan_id as string;
  await expect.poll(async () => (await api('GET', `/v1/hands/plans/${planId}`, tokens.read)).body.steps?.[0]?.status).toBe('unknown');

  const stopAt = Date.now();
  const stop = await api('POST', `/v1/hands/plans/${planId}/stop`, tokens.run, { action: 'stop' });
  expect(stop.status).toBe(200);
  expect(['stopping', 'stopped']).toContain(stop.body.status);
  await expect.poll(() => page.stops.some((s) => s.plan_id === planId)).toBe(true);
  expect(Date.now() - stopAt).toBeLessThan(2_000);
  expect(['stopping', 'stopped']).toContain((await api('POST', `/v1/hands/plans/${planId}/stop`, tokens.run, { action: 'stop' })).body.status);
  expect((await api('POST', `/v1/hands/plans/${planId}/stop`, tokens.read, { action: 'stop' })).status).toBe(403);

  const settled = await waitForPlan(planId, (status) => status === 'stopped');
  expect(settled.status).toBe('stopped');
  await expect.poll(async () => (await api('GET', '/v1/hands/status', tokens.read)).body.plan?.steps?.[1]?.status).toBe('not_run');
  page.hold = null;
  await expect.poll(async () => (await api('POST', '/v1/hands/plans?wait=1', tokens.run, notePlan(`r-after-stop-${Date.now()}`))).body.status).toBe('done');

  // A hung page never confirms the stop: the slot is still freed and its late answer is ignored.
  page.hold = deferred();
  page.ignoreStop = true;
  const hung = await api('POST', '/v1/hands/plans', tokens.run, notePlan('r-hung'));
  await expect.poll(() => page.runs).toBeGreaterThan(0);
  // Until the executor confirms, the plan says stopping and the slot stays held.
  expect((await api('POST', `/v1/hands/plans/${hung.body.plan_id}/stop`, tokens.run, {})).body).toMatchObject({ status: 'stopping' });
  expect((await api('POST', '/v1/hands/plans', tokens.run, notePlan('r-while-hung'))).body).toMatchObject({ error: 'busy' });
  await expect.poll(async () => (await api('GET', '/v1/hands/status', tokens.read)).body.plan?.reason, { timeout: 10_000 }).toBe('stop_unconfirmed');
  expect((await api('GET', `/v1/hands/plans/${hung.body.plan_id}`, tokens.read)).body.status).toBe('stopped');
  page.ignoreStop = false;
  page.hold.resolve();
  page.hold = null;
  expect((await api('POST', '/v1/hands/plans?wait=1', tokens.run, notePlan('r-after-hung'))).body.status).toBe('done');

  // Turning Hands off stops a running plan, and its executor can still collect that stop.
  page.hold = deferred();
  const running = await api('POST', '/v1/hands/plans', tokens.run, notePlan('r-turned-off'));
  await expect.poll(async () => (await api('GET', `/v1/hands/plans/${running.body.plan_id}`, tokens.read)).body.steps?.[0]?.status).toBe('unknown');
  await config('--disable');
  expect((await api('POST', '/v1/hands/plans', tokens.run, notePlan('r-while-off'))).body).toMatchObject({ error: 'hands_off' });
  await expect.poll(() => page.stops.some((s) => s.plan_id === running.body.plan_id), { timeout: 10_000 }).toBe(true);
  expect((await waitForPlan(running.body.plan_id, (status) => status === 'stopped')).status).toBe('stopped');
  page.hold = null;
  await config('--enable');
  await expect.poll(async () => (await api('GET', '/v1/hands/status', tokens.read)).body.surfaces?.browser?.executors).toBeGreaterThan(0);
});

test('external approval fails closed, only hands:decide can decide, and plan_hash binds the decision', async () => {
  await config('--approval', 'external');
  const sendPlan = (id: string) => ({
    intent: 'Send the message', request_id: id,
    steps: [{ do: 'type', target: { ref: 'g4:e2' }, text: CANARY }, { do: 'press', target: { role: 'button', name: 'Send' } }],
  });
  const before = page.runs;

  const lonely = await api('POST', '/v1/hands/plans?wait=1', tokens.run, sendPlan('r-no-decider'));
  expect(lonely.status).toBe(200);
  expect(lonely.body).toMatchObject({ status: 'denied', reason: 'no_decider' });
  expect(page.runs).toBe(before);

  const decider = openEvents(daemon.baseUrl, tokens.decide);
  expect(await decider.ready).toBe(200);
  try {
    await expect.poll(async () => (await api('GET', '/v1/hands/status', tokens.read)).body.deciders).toBe(1);
    const waiting = await api('POST', '/v1/hands/plans?wait=1', tokens.run, sendPlan('r-decided'));
    expect(waiting.body).toMatchObject({ status: 'waiting' });
    const needed = await decider.waitFor((e) => e.kind === 'decision.needed' && e.plan_id === waiting.body.plan_id);
    expect(needed.decision_id).toBe(waiting.body.decision_id);
    expect(needed.tiers).toEqual([{ i: 1, tier: 'write' }, { i: 2, tier: 'submit' }]);
    const route = `/v1/hands/decisions/${needed.decision_id}`;

    expect((await api('POST', route, tokens.run, { decision: 'allow', plan_hash: needed.plan_hash })).status).toBe(403);
    expect((await api('POST', route, tokens.read, { decision: 'allow', plan_hash: needed.plan_hash })).status).toBe(403);
    const wrongHash = await api('POST', route, tokens.decide, { decision: 'allow', plan_hash: `sha256:${'0'.repeat(64)}` });
    expect(wrongHash.status).toBe(409);
    expect(wrongHash.body).toMatchObject({ error: 'plan_hash_mismatch' });
    expect(page.runs).toBe(before);

    const allow = await api('POST', route, tokens.decide, { decision: 'allow', plan_hash: needed.plan_hash, reason: 'Looks right' });
    expect(allow).toMatchObject({ status: 200, body: { ok: true, decision: 'allow' } });
    expect(await waitForPlan(waiting.body.plan_id)).toMatchObject({ status: 'done' });
    expect(page.runs).toBe(before + 1);
    expect((await api('POST', route, tokens.decide, { decision: 'deny', plan_hash: needed.plan_hash })).status).toBe(409);

    await config('--decision-timeout-ms', '1000');
    const timedOut = await api('POST', '/v1/hands/plans', tokens.run, sendPlan('r-timeout'));
    const expired = await decider.waitFor((e) => e.kind === 'decision.needed' && e.plan_id === timedOut.body.plan_id);
    expect(await waitForPlan(timedOut.body.plan_id)).toMatchObject({ status: 'denied', reason: 'timeout' });
    const late = await api('POST', `/v1/hands/decisions/${expired.decision_id}`, tokens.decide, { decision: 'allow', plan_hash: expired.plan_hash });
    expect(late.status).toBe(409);
    expect(await decider.waitFor((e) => e.kind === 'decision.made' && e.decision_id === expired.decision_id))
      .toMatchObject({ source: 'external', decision: 'deny', reason: 'timeout' });
    expect(page.runs).toBe(before + 1);
  } finally {
    decider.close();
    await config('--approval', 'builtin', '--decision-timeout-ms', '120000');
  }
});

test('Origin, loopback and scope gates', async () => {
  const origin = (value: string, route = '/v1/hands/status', token = tokens.read) =>
    rawRequest(daemon.baseUrl, route, { headers: { Authorization: `Bearer ${token}`, Origin: value } });

  expect(await origin('https://evil.example')).toMatchObject({ status: 403, body: { error: 'origin_refused' } });
  // Even the pinned extension cannot reach the driver routes; it may only be an executor.
  expect(await origin(`chrome-extension://${EXTENSION_ID}`)).toMatchObject({ status: 403, body: { error: 'origin_refused' } });
  expect(await origin('chrome-extension://ponmlkjihgfedcbaponmlkjihgfedcba', '/v1/hands/executor/poll', tokens.executor2))
    .toMatchObject({ status: 403, body: { error: 'origin_refused' } });
  const preflight = await rawRequest(daemon.baseUrl, '/v1/hands/executor/poll', {
    method: 'OPTIONS', headers: { Origin: `chrome-extension://${EXTENSION_ID}`, 'Access-Control-Request-Method': 'GET' },
  });
  expect(preflight.status).toBe(204);
  expect(preflight.headers['access-control-allow-origin']).toBe(`chrome-extension://${EXTENSION_ID}`);

  // The pinned extension id is accepted as an executor and does real work.
  const pinned = new LoopbackExecutor(daemon.baseUrl, tokens.executor2, `chrome-extension://${EXTENSION_ID}`, 'Pinned extension', 8);
  const connectedLabels = async () => {
    const { body } = await api('GET', '/v1/hands/status', tokens.read);
    return body.executors.filter((e: Json) => e.connected).map((e: Json) => e.label);
  };
  const listening = 'Pinned extension after look';
  pinned.start(listening);
  try {
    await expect.poll(async () => (await api('GET', '/v1/hands/status', tokens.read)).body.surfaces.browser.executors).toBe(2);
    await pinned.targets();
    const look = await api('POST', '/v1/hands/look', tokens.read, { target: 'tab:8' });
    expect(look.status).toBe(200);
    expect(look.body.binding.tab).toBe(8);

    // Only aborting a parked poll signals a disconnect. The look result can arrive before
    // the next poll, so wait for the hub to see its new label before stopping this executor.
    await expect.poll(connectedLabels).toContain(listening);
  } finally {
    pinned.stop();
  }
  await expect.poll(connectedLabels).toEqual(['Loopback executor']);

  expect(await rawRequest(daemon.baseUrl, '/v1/hands/status', { headers: { Authorization: `Bearer ${tokens.read}`, 'X-Forwarded-For': '100.64.0.9' } }))
    .toMatchObject({ status: 403, body: { error: 'remote_refused' } });
  expect((await api('GET', '/v1/hands/status', 'fvh_' + '0'.repeat(64))).status).toBe(401);
  expect((await api('POST', '/v1/hands/plans', tokens.read, notePlan('r-scope'))).status).toBe(403);
  expect((await api('GET', '/v1/hands/executor/poll', tokens.run)).status).toBe(403);
  expect((await api('POST', '/v1/hands/tokens', tokens.run, { scopes: ['hands:decide'] })).status).toBe(403);
  const minted = await api('POST', '/v1/hands/tokens', daemon.token, { scopes: ['hands:read'], ttl_ms: 60000, label: 'admin minted' });
  expect(minted.status).toBe(201);
  expect((await api('GET', '/v1/hands/status', minted.body.token)).status).toBe(200);

  // A bridge published beyond this machine refuses Hands until the user allows paired devices.
  const publicHome = makeTempDir('foveo-hands-public-');
  const publicStore = path.join(publicHome, 'store');
  const published = await startBuiltDaemon({ homeDir: publicHome, storeDir: publicStore, port: await getFreePort(), publicUrl: 'https://foveo.example.test' });
  try {
    const publicEnv = { HOME: publicHome, USERPROFILE: publicHome, FOVEO_DIR: publicStore, FOVEO_PORT: String(published.port) };
    expect((await runBuiltCli(['hands', 'config', '--enable'], publicEnv)).code).toBe(0);
    const refused = await fetch(`${published.baseUrl}/v1/hands/status`, { headers: { Authorization: `Bearer ${published.token}` } });
    expect(refused.status).toBe(403);
    expect((await refused.json() as Json).error).toBe('remote_refused');
    expect((await runBuiltCli(['hands', 'config', '--allow-remote'], publicEnv)).code).toBe(0);
    expect((await fetch(`${published.baseUrl}/v1/hands/status`, { headers: { Authorization: `Bearer ${published.token}` } })).status).toBe(200);
  } finally {
    await published.stop();
    removeDirSafe(publicHome);
  }
});

test('events stream with monotonic seq, resume with Last-Event-ID, and typed text only ever as a length', async () => {
  const stream = openEvents(daemon.baseUrl, tokens.read);
  expect(await stream.ready).toBe(200);
  const run = await api('POST', '/v1/hands/plans?wait=1', tokens.run, notePlan('r-events'));
  expect(run.status, run.body.error).toBe(200);
  expect(run.body.status).toBe('done');
  const finished = await stream.waitFor((e) => e.kind === 'plan.finished' && e.plan_id === run.body.plan_id);
  stream.close();

  const seqs = stream.events.map((e) => e.seq);
  expect(seqs).toEqual(stream.events.map((e) => e.id));
  for (let i = 1; i < seqs.length; i += 1) expect(seqs[i]).toBe(seqs[i - 1] + 1);
  const received = stream.events.find((e) => e.kind === 'plan.received' && e.plan_id === run.body.plan_id)!;
  expect(received.steps[0]).toEqual({ do: 'fill', target: { ref: 'g4:e2' }, text_length: `hello ${CANARY}`.length });
  expect(stream.events.map((e) => e.kind)).toEqual(expect.arrayContaining(['plan.received', 'plan.started', 'step.started', 'step.finished', 'plan.finished']));
  expect(stream.raw()).not.toContain(CANARY);
  expect(stream.raw()).not.toMatch(/base64|image\/png/);

  // An executor cannot slip typed text into an event either.
  expect((await api('POST', '/v1/hands/executor/event', tokens.executor, { kind: 'step.finished', plan_id: run.body.plan_id, text: CANARY })).status).toBe(400);

  const resumed = openEvents(daemon.baseUrl, tokens.read, String(received.seq));
  await resumed.waitFor((e) => e.seq === finished.seq);
  resumed.close();
  expect(resumed.events[0].seq).toBe(received.seq + 1);

  // Push the buffer past 256 events, then resume from before it: the gap is reported, not hidden.
  for (let i = 0; i < 300; i += 1) await api('POST', '/v1/hands/plans', tokens.run, notePlan('r-fill', { mode: 'preview' }));
  const expired = openEvents(daemon.baseUrl, tokens.read, '1');
  const gap = await expired.waitFor((e) => e.kind === 'expired');
  expired.close();
  expect(gap.last_event_id).toBe(1);
  expect(gap.oldest_seq).toBeGreaterThan(2);

  const logFile = path.join(storeDir, 'hands', 'log.jsonl');
  expect(fs.statSync(logFile).mode & 0o777).toBe(0o600);
  const log = fs.readFileSync(logFile, 'utf8');
  expect(log).not.toContain(CANARY);
  expect(log).toContain(`"text_length":${`hello ${CANARY}`.length}`);
  expect(fs.readFileSync(path.join(storeDir, 'hands', 'tokens.json'), 'utf8')).not.toContain(tokens.run);
});

test('foveo hands CLI smoke and the generator check', async () => {
  const help = await cli(['hands', '--help']);
  expect(help.stdout).toContain('foveo hands token create');
  const status = await cli(['hands', 'status', '--json']);
  expect(status.code, status.stderr).toBe(0);
  expect(JSON.parse(status.stdout)).toMatchObject({ protocol: 1, enabled: true, policy: { clients: 'mcp', approval: 'builtin' } });
  expect((await cli(['hands', 'status'])).stdout).toMatch(/Hands\s+on/);
  expect((await cli(['hands', 'look', '--find', 'Send'])).stdout).toContain('button "Send" [g4:e3]');

  const planFile = path.join(home, 'plan.json');
  fs.writeFileSync(planFile, JSON.stringify({ intent: 'Save from the CLI', steps: [{ do: 'press', target: { role: 'button', name: 'Save' } }] }));
  const fallback = await cli(['hands', 'look', '--json', '--visual', 'labels', '--since-revision', 'missing']);
  expect(JSON.parse(fallback.stdout)).toMatchObject({ view: 'full', omissions: ['visual_unavailable', 'base_unavailable'] });
  const strict = await cli(['hands', 'run', planFile, '--preview', '--background-only']);
  expect(JSON.parse(strict.stdout).verdict).toBe('blocked');
  const preview = await cli(['hands', 'run', planFile, '--preview']);
  expect(JSON.parse(preview.stdout).plan_hash).toMatch(/^sha256:/);
  const run = await cli(['hands', 'run', planFile]);
  expect(run.code, run.stdout).toBe(0);
  expect(JSON.parse(run.stdout)).toMatchObject({ status: 'done' });
  expect((await cli(['hands', 'stop'])).stdout).toContain('Nothing is running.');
  const events = await cli(['hands', 'events', '--last-event-id', '1', '--limit', '1']);
  expect(JSON.parse(events.stdout.trim().split('\n')[0])).toMatchObject({ kind: 'expired' });
  expect((await cli(['hands', 'token', 'list'])).stdout).toContain('contract test');

  const check = spawnSync(process.execPath, [path.join(REPO_ROOT, 'scripts/generate-hands.mjs'), '--check'], { encoding: 'utf8' });
  expect(check.status, check.stderr).toBe(0);
  expect(check.stdout).toContain('up to date');

  expect((await config('--disable')).enabled).toBe(false);
  expect((await toolNames('after-off')).filter((n) => n.startsWith('hands_'))).toEqual([]);
});
