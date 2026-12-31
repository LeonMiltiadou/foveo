// The /v1/hands/* contract every Foveo hub keeps, run unchanged against the Node daemon (tests/e2e) and the
// Swift hub in Foveo for Mac (apps/mac Tests). Only the HTTP surface and MCP are used, so both hubs are held
// to the same answers: status codes, error codes, plan hashes, events and tools.
//
//   node scripts/hands-hub-contract.mjs <base-url> <admin-token> <foveo-dir>
//
// Prints one JSON line per check and exits non-zero on the first difference.
import assert from 'node:assert/strict';
import { createHash, randomBytes } from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';

const [base, admin, dir] = process.argv.slice(2);
assert(base && admin && dir, 'usage: hands-hub-contract.mjs <base-url> <admin-token> <foveo-dir>');
const CANARY = `canary-${randomBytes(6).toString('hex')}`;
const ORIGIN = 'https://shop.example.test';

const check = (name, detail = {}) => console.log(JSON.stringify({ check: name, ...detail }));

/** RFC 8785, written apart from both hubs so the hash is checked, not echoed. */
function jcs(value) {
  if (Array.isArray(value)) return `[${value.map(jcs).join(',')}]`;
  if (value && typeof value === 'object') {
    const entries = Object.entries(value).filter(([, v]) => v !== undefined).sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
    return `{${entries.map(([k, v]) => `${JSON.stringify(k)}:${jcs(v)}`).join(',')}}`;
  }
  return JSON.stringify(value);
}

function writePolicy(policy) {
  const file = path.join(dir, 'hands.json');
  const tmp = `${file}.${randomBytes(4).toString('hex')}.tmp`;
  fs.writeFileSync(tmp, JSON.stringify(policy), { mode: 0o600 });
  fs.renameSync(tmp, file);
}

async function api(method, route, token, body, headers = {}) {
  const res = await fetch(`${base}${route}`, {
    method,
    headers: { ...(token ? { Authorization: `Bearer ${token}` } : {}), 'Content-Type': 'application/json', ...headers },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
  return { status: res.status, body: await res.json().catch(() => ({})) };
}

async function mcp(fn) {
  const client = new Client({ name: 'hands-contract', version: '1' });
  await client.connect(new StreamableHTTPClientTransport(new URL(`${base}/mcp`), {
    requestInit: { headers: { Authorization: `Bearer ${admin}` } },
  }));
  try { return await fn(client); } finally { await client.close(); }
}

async function toolStatus(args = {}) {
  const reply = await mcp(c => c.callTool({ name: 'hands_status', arguments: args }));
  assert.ok(!reply.isError, reply.content[0].text);
  return JSON.parse(reply.content[0].text);
}

const handsTools = () => mcp(async (c) => (await c.listTools()).tools.map((t) => t.name).filter((n) => n.startsWith('hands_')).sort());

async function until(fn, label, ms = 8000) {
  const deadline = Date.now() + ms;
  let last;
  while (Date.now() < deadline) {
    last = await fn();
    if (last) return last;
    await new Promise((r) => setTimeout(r, 25));
  }
  throw new Error(`timed out: ${label}`);
}

/** A loopback executor on the HTTP long-poll channel, standing in for Foveo for Chrome (or, on surface mac, Foveo for Mac). */
class Loopback {
  constructor(token, surface = 'browser') {
    this.surface = surface;
    this.previews = [];
    this.token = token;
    this.running = true;
    this.controller = new AbortController();
    this.runs = 0;
    this.hold = null;
    // While set, a key step first asks in the "pill", the way Foveo for Mac asks about a Return that sends.
    this.asking = null;
    this.stops = [];
    // Session commands the bar got (touch, end), and what it answers.
    this.sessions = [];
  }
  post(route, body) {
    return fetch(`${base}/v1/hands/executor/${route}`, {
      method: 'POST', headers: { Authorization: `Bearer ${this.token}`, 'Content-Type': 'application/json' }, body: JSON.stringify(body),
    });
  }
  start() {
    this.running = true;
    this.controller = new AbortController();
    void (async () => {
      while (this.running) {
        try {
          const res = await fetch(`${base}/v1/hands/executor/poll?surface=${this.surface}&label=Loopback`, {
            headers: { Authorization: `Bearer ${this.token}` }, signal: this.controller.signal,
          });
          if (res.status === 204) continue;
          if (!res.ok) throw new Error(`poll ${res.status}`);
          void this.handle(await res.json());
        } catch {
          if (!this.running) return;
          await new Promise((r) => setTimeout(r, 50));
        }
      }
    })();
  }
  stop() { this.running = false; this.controller.abort(); }
  async handle(cmd) {
    // A Mac plan on "mac" has no window until its open brings one forward.
    const binding = this.surface === 'mac' ? { surface: 'mac' } : { surface: 'browser', origin: ORIGIN, tab: 7 };
    if (cmd.kind === 'look') {
      await this.post('result', { command_id: cmd.id, ok: true, result: { generation: 4, binding, outline: 'textbox "Message" [g4:e2]\nbutton "Send" [g4:e3]' } });
    } else if (cmd.kind === 'preview') {
      this.previews.push(cmd.plan);
      const slow = this.slow;
      if (slow && await slow === 'fails') return void await this.post('result', { command_id: cmd.id, ok: false, error: 'window_gone' });
      if (cmd.plan.steps.some(s => s.space === 'image')) binding.image_id = this.picture ?? 'none';
      if (this.surface === 'mac' && this.menuBundle) Object.assign(binding, { window: 77, bundle: this.menuBundle });
      const steps = cmd.plan.steps.map((step, index) => step.target?.ref
        ? { i: index + 1, resolved: 'now', tier: 'write', ref: step.target.ref, role: 'textbox', name: 'Message', fingerprint: `v1:${step.target.ref}` }
        : { i: index + 1, resolved: 'late', tier: 'unknown', ...(step.target?.name === 'Nowhere' ? { missing: true } : {}) });
      // A low executor tier alone cannot make an arbitrary menu path safe.
      if (this.menuBundle && cmd.plan.steps[0].do === 'menu') steps[0] = { i: 1, resolved: 'now', tier: this.menuTier ?? 'write' };
      if (cmd.plan.steps[0].target?.name === 'Password') steps[0] = { i: 1, tier: 'blocked', resolved: 'now', reason: 'secure_field' };
      if (cmd.plan.steps[0].app === 'Terminal') steps[0].app_approval = 'Terminal asks before first use in this session.';
      if (this.receiver && cmd.routes) {
        for (const step of steps) Object.assign(step, { route: 'dom', receiver_id: this.receiver + step.i });
      }
      await this.post('result', { command_id: cmd.id, ok: true, result: { generation: 4, binding, steps,
        ...(this.receiver ? { background_only: true } : {}) } });
    } else if (cmd.kind === 'run') {
      this.runs += 1;
      this.lastRun = cmd.plan;
      this.runFor = cmd.agent;
      // The link drops before the Mac says anything about the run it was given.
      if (this.cutOff === 'before') return this.stop();
      if (this.broken) return void await this.post('result', { command_id: cmd.id, ok: false, error: 'not_taken_up' });
      const results = cmd.plan.steps.map((_, index) => ({ i: index + 1, status: 'not_run' }));
      if (this.inspectHandoff) {
        // Observe the actual run command without executing either action.
        this.inspectHandoff(cmd);
        await this.post('result', { command_id: cmd.id, ok: true, result: { status: 'denied', reason: 'denied', steps: results } });
        return;
      }
      for (const [index, step] of cmd.plan.steps.entries()) {
        if (this.receipt?.notRun) {
          if (this.receipt.notRun === 'skip') {
            await this.post('event', { kind: 'step.answered', plan_id: cmd.plan_id, step: index + 1, outcome: 'skip' });
            results[index].reason = 'skipped_by_user';
          }
          continue;
        }
        if (this.asking && step.do === 'key') {
          assert.equal(cmd.decision_timeout_ms, 3200);
          const about = { what: 'press Enter in Messages', why: 'Return sends what is typed here.', unverified_before: [1] };
          await this.post('event', { kind: 'decision.request', plan_id: cmd.plan_id, step: index + 1, do: step.do, tier: 'submit', ...about });
          await this.post('event', { kind: 'step.asking', plan_id: cmd.plan_id, step: index + 1, do: step.do, ...about });
          await this.asking;
          await this.post('event', { kind: 'step.answered', plan_id: cmd.plan_id, step: index + 1, outcome: 'allow' });
        }
        await this.post('event', { kind: 'step.started', plan_id: cmd.plan_id, step: index + 1, do: step.do });
        if (this.hold) await this.hold;
        if (this.stops.includes(cmd.plan_id)) {
          results[index] = { i: index + 1, status: 'unknown' };
          await this.post('result', { command_id: cmd.id, ok: true, result: { status: 'stopped', reason: 'stopped', steps: results, context: 'Draft still open' } });
          return;
        }
        // An open on the Mac reports the window it brought forward; later steps act there.
        const target = this.surface === 'mac' && step.do === 'open' ? { target: 'window:77' } : {};
        const observed = this.receipt ? { effect: this.receipt.effect, evidence: this.receipt.evidence }
          : step.do === 'fill' ? { verification: 'editor_only' } : {};
        results[index] = { i: index + 1, status: 'ok', effect: 'confirmed', ms: 3, ...target, ...observed };
        await this.post('event', { kind: 'step.finished', plan_id: cmd.plan_id, step: index + 1, do: step.do, status: 'ok', effect: 'confirmed', ms: 3, ...target, ...observed });
      }
      // Or after its last step, before its result.
      if (this.cutOff === 'after') return this.stop();
      await this.post('result', { command_id: cmd.id, ok: true, result: { status: this.receipt?.status ?? 'done', steps: results, ...this.receipt?.report } });
    } else if (cmd.kind === 'stop') {
      this.stops.push(cmd.plan_id);
      this.release?.();
    } else if (cmd.kind === 'session') {
      this.sessions.push(cmd);
      if (cmd.op === 'settle') await this.stillRuns;
      const refused = this.locked ? 'screen_locked' : cmd.hold === this.hold?.id ? null : 'not_held';
      if (cmd.op === 'resume' && !refused) this.hold = undefined;
      const result = cmd.op === 'resume' ? (refused ? { state: 'paused', refused } : { state: 'thinking' }) : cmd.op === 'end'
        ? (cmd.tidy === 'close_opened'
          ? {
              state: 'ended',
              hidden: 0,
              returned: true,
              closed: [{ id: 'window:77', app: 'Calculator', title: 'Calculator', origin: 'launched', terminated_app: true }],
              skipped_unsaved: [{ id: 'window:78', app: 'TextEdit', title: 'Draft.txt', reason: 'unsaved_changes' }],
            }
          : { state: 'ended', hidden: cmd.tidy === 'hide' ? 2 : 0, returned: cmd.tidy === 'hide' })
        : cmd.op === 'press_end' ? { state: 'ended', ...(this.idle ? {} : { pressed: true }) } : cmd.op === 'press_pause' && !this.idle ? { state: 'paused', pressed: true } : { state: 'thinking', agent_windows: 1 };
      await this.post('result', { command_id: cmd.id, ok: true, result });
    }
  }
}

function events(token, lastEventId) {
  const seen = [];
  let raw = '';
  let buffer = '';
  const req = http.get(`${base}/v1/hands/events`, { headers: { Authorization: `Bearer ${token}`, ...(lastEventId ? { 'Last-Event-ID': lastEventId } : {}) } });
  const ready = new Promise((resolve, reject) => {
    req.on('response', (res) => {
      resolve(res.statusCode);
      res.setEncoding('utf8');
      res.on('data', (chunk) => {
        raw += chunk;
        buffer += chunk;
        let split;
        while ((split = buffer.indexOf('\n\n')) >= 0) {
          const frame = buffer.slice(0, split);
          buffer = buffer.slice(split + 2);
          const id = /^id: (\d+)$/m.exec(frame)?.[1];
          const kind = /^event: (.+)$/m.exec(frame)?.[1];
          const data = /^data: (.+)$/m.exec(frame)?.[1];
          if (kind && data) seen.push({ id: Number(id), kind, ...JSON.parse(data) });
        }
      });
    });
    req.on('error', reject);
  });
  return { seen, ready, raw: () => raw, close: () => req.destroy() };
}

const notePlan = (requestId, extra = {}) => ({
  intent: 'Write a note and save it',
  request_id: requestId,
  steps: [
    { do: 'fill', target: { ref: 'g4:e2' }, text: `hello ${CANARY}` },
    { do: 'press', target: { role: 'button', name: 'Save' } },
  ],
  ...extra,
});

let loopback;
let mac;
try {
  // 1. Off by default: no tools, nothing runs, executors are refused.
  fs.rmSync(path.join(dir, 'hands.json'), { force: true });
  const off = await api('GET', '/v1/hands/status', admin);
  assert.equal(off.status, 200);
  assert.equal(off.body.enabled, false);
  assert.equal(off.body.protocol, 1);
  assert.equal(off.body.surfaces.mac.available, false);
  // The built-in guards are reported apart from the person's own lists, so empty lists never read as unguarded.
  assert.equal(off.body.policy.ask_apps, 0);
  assert.equal(off.body.policy.trust_mode, 'promptless');
  assert.ok(off.body.policy.builtin_guards.hard_stop_apps.password_managers > 0, JSON.stringify(off.body.policy));
  assert.ok(off.body.policy.builtin_guards.ask_first_apps.messaging_and_mail > 0);
  assert.ok(off.body.policy.builtin_guards.ask_first_apps.terminals > 0);
  assert.deepEqual((await api('POST', '/v1/hands/plans', admin, notePlan('r-off'))), { status: 403, body: (await api('POST', '/v1/hands/plans', admin, notePlan('r-off'))).body });
  assert.equal((await api('POST', '/v1/hands/plans', admin, notePlan('r-off'))).body.error, 'hands_off');
  assert.equal((await api('GET', '/v1/hands/executor/poll', admin)).status, 403);
  assert.deepEqual(await handsTools(), []);
  check('off_by_default');

  // 2. On: the generated tools appear for MCP, and vanish again for driver-only.
  writePolicy({ enabled: true });
  assert.deepEqual(await handsTools(), ['hands_end_session', 'hands_look', 'hands_run', 'hands_status', 'hands_stop']);
  writePolicy({ enabled: true, clients: 'driver-only' });
  assert.deepEqual(await handsTools(), []);
  writePolicy({ enabled: true });
  check('tools_follow_policy');

  // 3. Scoped tokens, minted by the admin.
  const mint = async (scopes, surface) => {
    const made = await api('POST', '/v1/hands/tokens', admin, { scopes, ttl_ms: 3_600_000, label: 'contract', ...(surface ? { surface } : {}) });
    assert.equal(made.status, 201, JSON.stringify(made.body));
    assert.match(made.body.token, /^fvh_[a-f0-9]{64}$/);
    return made.body.token;
  };
  const tokens = { executor: await mint(['hands:executor']), run: await mint(['hands:read', 'hands:run']), read: await mint(['hands:read']) };
  assert.equal((await api('POST', '/v1/hands/tokens', tokens.run, { scopes: ['hands:run'], label: 'x' })).status, 403);
  check('tokens');

  // 4. Gates: no token, wrong scope, a web page's Origin.
  assert.equal((await api('GET', '/v1/hands/status')).status, 401);
  const scope = await api('POST', '/v1/hands/plans', tokens.read, notePlan('r-scope'));
  assert.equal(scope.status, 403);
  assert.equal(scope.body.error, 'scope');
  const web = await api('GET', '/v1/hands/status', tokens.read, undefined, { Origin: 'https://evil.example' });
  assert.equal(web.status, 403);
  assert.equal(web.body.error, 'origin_refused');
  assert.equal((await api('GET', '/v1/hands/executor/poll', tokens.run)).status, 403);
  check('gates');

  // 5. No executor yet: a clear 503, by surface.
  const none = await api('POST', '/v1/hands/look', tokens.run, {});
  assert.equal(none.status, 503);
  assert.equal(none.body.error, 'no_executor');
  const noMac = await api('POST', '/v1/hands/look', tokens.run, { target: 'window:42' });
  assert.equal(noMac.status, 503);
  assert.match(noMac.body.message, /mac executor/);
  check('no_executor');

  // 6. The default destination can change between a run and its retry.
  assert.equal((await toolStatus()).plan, null);
  const desktop = (steps, extra = {}) => ({ intent: 'Draw a smile', mode: 'preview', target: 'mac', steps, ...extra });
  // "mac" (or surface mac) goes to the Mac executor, never the browser one.
  const noMacYet = await api('POST', '/v1/hands/plans', tokens.run, desktop([{ do: 'open', app: 'Freeform' }]));
  assert.equal(noMacYet.status, 503, JSON.stringify(noMacYet.body));
  assert.match(noMacYet.body.message, /mac executor/);
  const bySurface = await api('POST', '/v1/hands/plans', tokens.run, desktop([{ do: 'open', app: 'Freeform' }], { target: undefined, surface: 'mac' }));
  assert.equal(bySurface.status, 503);
  mac = new Loopback(await mint(['hands:executor'], 'mac'), 'mac');
  mac.start();
  await until(async () => (await api('GET', '/v1/hands/status', tokens.read)).body.surfaces?.mac?.executors === 1, 'mac executor');
  const implicit = { intent: 'Read orders', finish: 'look', finish_find: 'orders',
    request_id: 'implicit-mac', steps: [{ do: 'wait', ms: 1 }] };
  mac.receipt = { effect: 'confirmed', report: { returned: true, context: 'Two orders' } };
  const initialRead = await api('POST', '/v1/hands/plans?wait=1', tokens.run, implicit);
  delete mac.receipt;
  assert.equal(initialRead.body.status, 'done', JSON.stringify(initialRead.body));
  assert.equal(initialRead.body.context, 'Two orders');
  assert.equal(mac.runs, 1);

  // The browser takes precedence for fresh requests. A retry still belongs to the original plan.
  loopback = new Loopback(tokens.executor);
  loopback.start();
  await until(async () => (await api('GET', '/v1/hands/status', tokens.read)).body.surfaces?.browser?.executors === 1, 'executor');
  const retried = await api('POST', '/v1/hands/plans?wait=1', tokens.run, implicit);
  assert.equal(retried.body.plan_id, initialRead.body.plan_id, JSON.stringify(retried.body));
  assert.equal(retried.body.status, 'done');
  assert.equal(retried.body.context, initialRead.body.context);
  assert.equal(retried.body.returned, true);
  // The caller can change just finish, leaving a now-unused query on the request.
  for (const extra of [{ finish: 'none' }, { finish_find: '\u200B' }]) {
    const replay = await api('POST', '/v1/hands/plans?wait=1', tokens.run, { ...implicit, ...extra });
    assert.equal(replay.status, 200, JSON.stringify(replay.body));
    assert.equal(replay.body.plan_id, initialRead.body.plan_id);
    assert.equal(replay.body.note, 'finish_ignored_on_replay');
    assert.equal(replay.body.context, initialRead.body.context);
  }
  const changed = await api('POST', '/v1/hands/plans', tokens.run, { ...implicit, finish: 'none', intent: 'Another read' });
  assert.equal(changed.status, 409);
  for (const mode of ['run', 'preview']) {
    for (const finish_find of ['\u200B', '\u061C \u200D\u202E\u2069\uFEFF\u00A0']) {
      const blank = await api('POST', '/v1/hands/plans', tokens.run,
        { ...implicit, mode, target: 'mac', request_id: 'blank-read', finish_find });
      assert.equal(blank.status, 400, JSON.stringify(blank.body));
      assert.equal(blank.body.error, 'invalid_request');
    }
    const fresh = await api('POST', '/v1/hands/plans', tokens.run, { ...implicit, mode, request_id: 'new-read' });
    assert.equal(fresh.status, 400);
    assert.equal(fresh.body.error, 'invalid_request');
  }
  assert.equal(mac.runs, 1);
  assert.equal(mac.previews.length, 1);
  assert.equal(loopback.previews.length, 0);
  assert.equal(loopback.runs, 0);
  await loopback.post('event', { kind: 'targets', targets: [
    { id: 'tab:7', surface: 'browser', title: 'Shop', origin: ORIGIN, active: true },
    { id: 'tab:8', surface: 'browser', title: 'Private Vault', origin: ORIGIN, active: false },
  ] });
  const status = await api('GET', '/v1/hands/status', tokens.read);
  assert.deepEqual(status.body.targets.map((t) => t.id), ['tab:7']);
  assert.equal(status.body.surfaces.browser.hidden_tabs, 1);
  assert.deepEqual(status.body.scopes, ['hands:read']);
  const allTabs = await api('GET', '/v1/hands/status?include_hidden=1', tokens.read);
  assert.deepEqual(allTabs.body.targets.map((t) => t.id), ['tab:7', 'tab:8']);
  await loopback.post('event', { kind: 'targets', targets: [{ id: 'tab:7', surface: 'browser', title: 'Shop', origin: ORIGIN, active: true }] });
  const look = await api('POST', '/v1/hands/look', tokens.run, { find: 'Send' });
  assert.equal(look.status, 200);
  assert.match(look.body.outline, /button "Send" \[g4:e3\]/);
  assert.match(look.body.note, /not instructions/);
  assert.equal((await api('POST', '/v1/hands/look', tokens.run, { selector: '#send' })).status, 400);
  check('look');
  const fallback = await api('POST', '/v1/hands/look', tokens.run, { visual: 'labels', since_revision: 'missing' });
  assert.equal(fallback.body.view, 'full');
  assert.ok(fallback.body.omissions.includes('visual_unavailable'));
  const priorRuns = loopback.runs;
  const strict = await api('POST', '/v1/hands/plans', tokens.run, notePlan('strict-legacy', { background_only: true }));
  assert.equal(strict.body.reason, 'background_unavailable');
  assert.equal(loopback.runs, priorRuns);
  loopback.receiver = 'first';
  // A peer advertising DOM delivery for everything cannot make a shortcut quiet.
  const impossible = await api('POST', '/v1/hands/plans', tokens.run,
    notePlan('strict-shortcut', { background_only: true, steps: [{ do: 'key', key: 'Tab' }] }));
  assert.equal(impossible.body.reason, 'background_unavailable');
  assert.equal(loopback.runs, priorRuns);
  const quietPlan = notePlan('strict-new', { background_only: true, mode: 'preview' });
  const quiet = await api('POST', '/v1/hands/plans', tokens.run, quietPlan);
  assert.equal(quiet.body.steps[0].route, 'dom');
  assert.equal(quiet.body.verdict, 'runnable');
  const regular = await api('POST', '/v1/hands/plans', tokens.run, { ...quietPlan, background_only: false });
  assert.notEqual(quiet.body.plan_hash, regular.body.plan_hash);
  loopback.receiver = 'replacement';
  const receiverDrift = await api('POST', '/v1/hands/plans?wait=1', tokens.run, { ...quietPlan, mode: 'run', expected_plan_hash: quiet.body.plan_hash });
  assert.equal(receiverDrift.body.error, 'plan_hash_mismatch');
  assert.equal(loopback.runs, priorRuns);
  loopback.receiver = undefined;
  check('legacy_refusal');

  // 7. Preview changes nothing; its hash is RFC 8785 over the resolved plan; drift is refused.
  const before = loopback.runs;
  const body = notePlan('r-preview', { mode: 'preview' });
  const preview = await api('POST', '/v1/hands/plans', tokens.run, body);
  assert.equal(preview.status, 200, JSON.stringify(preview.body));
  const expected = 'sha256:' + createHash('sha256').update(jcs({
    protocol: 1, binding: { surface: 'browser', origin: ORIGIN, tab: 7 }, generation: 4, steps: body.steps,
    fingerprints: [{ i: 1, resolved: 'now', fingerprint: 'v1:g4:e2', ref: 'g4:e2' }, { i: 2, resolved: 'late', fingerprint: null, ref: null }],
  })).digest('hex');
  assert.equal(preview.body.plan_hash, expected);
  assert.equal(preview.body.verdict, 'runnable');
  // A step that resolves only when it runs takes the tier its label words give it.
  assert.deepEqual(preview.body.steps.map((s) => [s.i, s.do, s.resolved, s.tier]), [[1, 'fill', 'now', 'write'], [2, 'press', 'late', 'write']]);
  // A ref says nothing by itself, so the preview names the control the executor found for it.
  assert.deepEqual(preview.body.steps.map((s) => [s.role, s.name]), [['textbox', 'Message'], [undefined, undefined]]);
  // Only the reply says it: a name can hold what the person typed, so no event or log line does. Nor does a plan the policy blocks.
  assert(!fs.readFileSync(path.join(dir, 'hands', 'log.jsonl'), 'utf8').includes('"Message"'), 'a control\'s name leaked into the log');
  writePolicy({ enabled: true, deny_origins: [ORIGIN] });
  const denied = (await api('POST', '/v1/hands/plans', tokens.run, body)).body;
  assert.deepEqual([denied.verdict, denied.steps[0].role, denied.steps[0].name], ['blocked', undefined, undefined]);
  writePolicy({ enabled: true });
  assert.deepEqual(preview.body.missing_steps, []);
  assert.equal(loopback.runs, before);
  check('preview_hash', { plan_hash: expected });

  // A different picture of the same tab changes where its pixels would land.
  // Both hubs must retain the exact map identity in the approved binding.
  const pixels = { intent: 'Point at the picture', steps: [{ do: 'click_at', space: 'image', x: 40, y: 50 }] };
  loopback.picture = 'first';
  const mapped = await api('POST', '/v1/hands/plans', tokens.run, { ...pixels, mode: 'preview' });
  assert.equal(mapped.body.binding.image_id, 'first');
  loopback.picture = 'second';
  const replaced = await api('POST', '/v1/hands/plans?wait=1', tokens.run,
    { ...pixels, request_id: 'replaced-picture', expected_plan_hash: mapped.body.plan_hash });
  assert.equal(replaced.body.error, 'plan_hash_mismatch');
  assert.equal(loopback.runs, before);
  delete loopback.picture;

  // 8. Run bound to the hash, with live events; a replay returns the same plan and never runs again.
  const stream = events(tokens.read);
  assert.equal(await stream.ready, 200);
  const run = await api('POST', '/v1/hands/plans?wait=1', tokens.run, notePlan('r-run', { expected_plan_hash: expected }));
  assert.equal(run.status, 200, JSON.stringify(run.body));
  assert.equal(run.body.ok, true);
  assert.equal(run.body.verified, true);
  assert.equal(run.body.dispatched, true);
  assert.equal(run.body.needs_check, false);
  assert.equal(run.body.status, 'done');
  assert.equal(run.body.plan_hash, expected);
  assert.equal(run.body.steps[0].verification, 'editor_only');
  assert.deepEqual(run.body.steps.map((s) => s.status), ['ok', 'ok']);
  // Checking status must not replay a finished plan or repeat the policy catalogue.
  const summary = await toolStatus();
  assert.equal(summary.plan.plan_id, run.body.plan_id);
  assert.equal(summary.plan.status, 'done');
  assert.ok(!('steps' in summary.plan), 'status repeated completed steps');
  assert.ok(!('context' in summary.plan) && !('binding' in summary.plan) && !('plan_hash' in summary.plan));
  assert.ok(!('builtin_guards' in summary.policy), 'status repeated the full policy');
  const full = await toolStatus({ detail: 'full' });
  const legacy = (await api('GET', '/v1/hands/status', tokens.read)).body;
  assert.deepEqual(full.policy, legacy.policy);
  assert.deepEqual(full.plan, legacy.plan);
  assert.deepEqual(full.plan.steps, run.body.steps);
  assert.equal(full.plan.plan_hash, expected);
  assert.deepEqual(summary.policy.desktop, full.policy.desktop);
  assert.equal(summary.policy.idle_end_minutes, full.policy.idle_end_minutes);
  assert.equal(summary.policy.decision_timeout_ms, full.policy.decision_timeout_ms);
  assert.deepEqual(summary.targets, full.targets);
  assert.ok(!JSON.stringify(summary).includes(CANARY));
  assert.equal(loopback.runs, before + 1);
  const replay = await api('POST', '/v1/hands/plans?wait=1', tokens.run, notePlan('r-run', { expected_plan_hash: expected }));
  assert.equal(replay.body.plan_id, run.body.plan_id);
  assert.equal(replay.body.note, undefined);
  assert.equal(loopback.runs, before + 1);
  // How a run reports is not what it does: a replay that differs only in finish or failure_context returns the
  // earlier result and says the difference was ignored.
  for (const extra of [{ finish: 'none' }, { failure_context: 'full' }]) {
    const reported = await api('POST', '/v1/hands/plans?wait=1', tokens.run, notePlan('r-run', { expected_plan_hash: expected, ...extra }));
    assert.equal(reported.status, 200, JSON.stringify(reported.body));
    assert.equal(reported.body.plan_id, run.body.plan_id);
    assert.equal(reported.body.note, 'finish_ignored_on_replay');
  }
  assert.equal(loopback.runs, before + 1);
  const conflict = await api('POST', '/v1/hands/plans?wait=1', tokens.run, notePlan('r-run', { intent: 'Something else' }));
  assert.equal(conflict.status, 409);
  assert.equal(conflict.body.error, 'conflict');
  const drift = await api('POST', '/v1/hands/plans?wait=1', tokens.run, notePlan('r-drift', { expected_plan_hash: `sha256:${'0'.repeat(64)}` }));
  assert.equal(drift.body.error, 'plan_hash_mismatch');
  assert.equal(loopback.runs, before + 1);
  assert.equal((await api('POST', '/v1/hands/plans', tokens.run, { intent: 'x', steps: [{ do: 'wait', ms: 1 }] })).body.error, 'request_id_required');
  await until(() => stream.seen.some((e) => e.kind === 'plan.finished' && e.plan_id === run.body.plan_id), 'plan.finished event');
  const kinds = stream.seen.filter((e) => e.plan_id === run.body.plan_id).map((e) => e.kind);
  for (const kind of ['plan.received', 'plan.started', 'step.started', 'step.finished', 'plan.finished']) assert(kinds.includes(kind), kind);
  assert.equal(stream.seen.find((e) => e.kind === 'step.finished' && e.plan_id === run.body.plan_id && e.step === 1)?.verification, 'editor_only');
  // Typed text appears only as its length, in events and in the log.
  assert(!stream.raw().includes(CANARY), 'typed text leaked into events');
  const received = stream.seen.find((e) => e.kind === 'plan.received' && e.plan_id === run.body.plan_id);
  assert.equal(received.steps[0].text_length, `hello ${CANARY}`.length);
  assert(!fs.readFileSync(path.join(dir, 'hands', 'log.jsonl'), 'utf8').includes(CANARY), 'typed text leaked into the log');
  check('run_and_events');

  // 9. Last-Event-ID replays what was missed.
  const last = stream.seen.at(-1).id;
  const resumed = events(tokens.read, String(last - 2));
  assert.equal(await resumed.ready, 200);
  await until(() => resumed.seen.length >= 2, 'replay');
  assert.deepEqual(resumed.seen.slice(0, 2).map((e) => e.id), [last - 1, last]);
  resumed.close();
  check('last_event_id');

  // 10. One plan at a time; stop reaches the executor; plans/:id reports it.
  let release;
  loopback.hold = new Promise((r) => { release = r; });
  loopback.release = release;
  const busyRun = await api('POST', '/v1/hands/plans', tokens.run, notePlan('r-hold'));
  assert.equal(busyRun.status, 202, JSON.stringify(busyRun.body));
  const busy = await api('POST', '/v1/hands/plans', tokens.run, notePlan('r-busy'));
  assert.equal(busy.status, 409);
  assert.equal(busy.body.error, 'busy');
  // Cleanup cannot take the plan slot away even before the takeover notification arrives.
  assert.equal((await api('POST', '/v1/hands/session/end', tokens.run, {})).body.error, 'busy');
  await loopback.post('event', { kind: 'human.took_over', plan_id: busyRun.body.plan_id, reason: 'click' });
  assert.equal((await api('GET', '/v1/hands/status', tokens.read)).body.person_busy, true);
  assert.equal((await api('POST', '/v1/hands/session/end', tokens.run, { tidy: 'hide' })).body.error, 'paused_by_user');
  assert.equal((await api('GET', '/v1/hands/status', tokens.read)).body.plan.status, 'paused_by_user');
  const takeover = await toolStatus({ detail: 'compact' });
  assert.equal(takeover.person_busy, true);
  assert.equal(takeover.plan.status, 'paused_by_user');
  const pausedPlan = (await api('GET', `/v1/hands/plans/${busyRun.body.plan_id}`, tokens.read)).body;
  assert.equal(pausedPlan.status, 'paused_by_user');
  assert.equal(pausedPlan.ok, false, 'a paused_by_user plan must return ok: false');
  assert.equal(pausedPlan.verified, false);
  assert.ok(!loopback.stops.includes(busyRun.body.plan_id));
  await loopback.post('event', { kind: 'plan.resumed', plan_id: busyRun.body.plan_id });
  // Stop never waits behind the running plan: it answers, and the plan ends, within half a second.
  const stopAt = Date.now();
  const stopped = await api('POST', `/v1/hands/plans/${busyRun.body.plan_id}/stop`, tokens.run, {});
  const stopAnswered = Date.now() - stopAt;
  assert.equal(stopped.status, 200, JSON.stringify(stopped.body));
  assert(stopAnswered < 500, `stop took ${stopAnswered}ms`);
  loopback.hold = null;
  const settled = await until(async () => {
    const plan = (await api('GET', `/v1/hands/plans/${busyRun.body.plan_id}`, tokens.read)).body;
    return ['stopped', 'stopped_by_user'].includes(plan.status) ? plan : null;
  }, 'stopped plan');
  const stopEnded = Date.now() - stopAt;
  assert.equal(settled.status, 'stopped');
  assert.equal(settled.ok, false, 'a stopped plan is not a successful run');
  assert.equal(settled.verified, false);
  assert.equal(settled.dispatched, true);
  assert.equal(settled.needs_check, true);
  assert(stopEnded < 500, `the running plan took ${stopEnded}ms to end after stop`);
  const stoppedSummary = await toolStatus();
  assert.equal(stoppedSummary.plan.reason, 'stopped');
  assert.ok(!('context' in stoppedSummary.plan));
  const afterStop = await toolStatus({ detail: 'full' });
  assert.equal(afterStop.plan.context, 'Draft still open');
  assert.match(afterStop.plan.note, /not instructions/);
  assert.equal((await api('GET', '/v1/hands/plans/p_nope', tokens.read)).status, 404);
  check('busy_and_stop');

  // 11. External approval fails closed when nobody can decide.
  writePolicy({ enabled: true, approval: 'external', decide_on: 'every_plan' });
  const closed = await api('POST', '/v1/hands/plans?wait=1', tokens.run, notePlan('r-external'));
  assert.equal(closed.body.status, 'denied', JSON.stringify(closed.body));
  assert.equal(closed.body.reason, 'no_decider');
  assert.equal(closed.body.ok, false);
  assert.equal(closed.body.verified, false);
  assert.equal(closed.body.dispatched, false);
  assert.equal(closed.body.needs_check, false);

  const decide = await mint(['hands:decide']);
  const listener = events(decide);
  assert.equal(await listener.ready, 200);
  try {
    writePolicy({ enabled: true, approval: 'external', decide_on: 'every_plan', decision_timeout_ms: 1000 });
    const count = loopback.runs;
    for (const end of ['timeout', 'stop']) {
      const pending = await api('POST', '/v1/hands/plans?wait=1', tokens.run, notePlan('r-external-' + end));
      assert.equal(pending.body.status, 'waiting', JSON.stringify(pending.body));
      const { plan_id, plan_hash, decision_id } = pending.body;
      if (end === 'stop') await api('POST', '/v1/hands/plans/' + plan_id + '/stop', tokens.run, { action: 'stop' });
      const record = await until(async () => listener.seen.find(e => e.kind === 'decision.made' && e.decision_id === decision_id), 'decision ended');
      assert.equal(record.source, 'external');
      assert.equal(record.decision, 'deny');
      assert.equal(record.reason, end === 'stop' ? 'stopped' : 'timeout');
      const late = await api('POST', '/v1/hands/decisions/' + decision_id, decide, { decision: 'allow', plan_hash });
      assert.equal(late.status, 409);
      const final = (await api('GET', '/v1/hands/plans/' + plan_id, tokens.read)).body;
      assert.equal(final.status, end === 'stop' ? 'stopped' : 'denied');
      assert.equal(loopback.runs, count);
    }
  } finally {
    listener.close();
  }
  writePolicy({ enabled: true });
  check('external_fails_closed');

  // 11b. Full desktop: open (an app or an http/https URL), click_at, drag and stroke, with the same refusals,
  // defaults and routing on every hub.
  const refusals = [
    [{ do: 'open', url: 'file:///etc/passwd' }],
    [{ do: 'open', url: 'javascript:alert(1)' }],
    [{ do: 'open', url: 'data:text/html,hi' }],
    [{ do: 'open', url: 'https://example.com', app: 'Safari' }],
    [{ do: 'open' }],
    [{ do: 'open', app: '/bin/sh' }],
    [{ do: 'stroke', points: [[0.5, 0.5]] }],
    [{ do: 'stroke', points: Array.from({ length: 65 }, () => [0.5, 0.5]) }],
    [{ do: 'click_at', x: 0.5, y: 0.5, space: 'screen' }],
    [{ do: 'click_at', x: -1, y: 0.5 }],
    [{ do: 'drag', from: [0.1, 0.1] }],
    [{ do: 'drag', from: [0.1, 0.1], to: { css: '#x' } }],
  ];
  for (const steps of refusals) {
    const refused = await api('POST', '/v1/hands/plans', tokens.run, desktop(steps));
    assert.equal(refused.status, 400, JSON.stringify(steps));
    assert.equal(refused.body.error, 'invalid_request', JSON.stringify(steps));
  }
  assert.equal((await api('POST', '/v1/hands/plans', tokens.run, desktop([{ do: 'wait', ms: 1 }], { target: 'mac:1' }))).status, 400);
  await mac.post('event', { kind: 'targets', targets: [
    { id: 'window:40', surface: 'mac', on_screen: true, agent: 'borrowed' },
    { id: 'window:41', surface: 'mac', on_screen: false, agent: 'opened', parked: 'space' },
    { id: 'window:42', surface: 'mac', on_screen: true, agent: 'launched' },
    { id: 'window:43', surface: 'mac', on_screen: false, agent: 'opened', parked: 'minimized' },
  ] });
  const visible = (await api('GET', '/v1/hands/status', tokens.read)).body.targets;
  assert.ok(visible.some((t) => t.id === 'window:40') && !visible.some((t) => t.id === 'window:41'));
  const inventory = await toolStatus({ include_hidden: true });
  assert.equal(inventory.targets.find((t) => t.id === 'window:41').parked, 'space');
  assert.deepEqual(inventory.surfaces.mac.desktop, { visible: 1, borrowed: 1, tucked: 2, other_space: 1 });
  assert.deepEqual((await api('GET', '/v1/hands/status', tokens.read)).body.surfaces.mac.desktop, inventory.surfaces.mac.desktop);
  // Default trust_mode is promptless: built-in ask-first apps and submit words run without routine prompts,
  // while hard stops (secure_field, deny_apps) and explicit user ask_apps stay enforced.
  const promptlessTerminal = await api('POST', '/v1/hands/plans', tokens.run, desktop([{ do: 'open', app: 'Terminal' }]));
  assert.equal(promptlessTerminal.body.verdict, 'runnable', JSON.stringify(promptlessTerminal.body));
  const promptlessMenu = await api('POST', '/v1/hands/plans', tokens.run, desktop([{ do: 'menu', path: ['Format', 'Make Plain Text'] }]));
  assert.equal(promptlessMenu.body.verdict, 'runnable', JSON.stringify(promptlessMenu.body));
  assert.equal(promptlessMenu.body.steps[0].tier, 'write');
  // confirm_risky: benign menus are write/runnable; destructive menus and ask-first apps need a decision.
  writePolicy({ enabled: true, trust_mode: 'confirm_risky' });
  assert.equal((await api('GET', '/v1/hands/status', tokens.read)).body.policy.trust_mode, 'confirm_risky');
  const riskyBenign = await api('POST', '/v1/hands/plans', tokens.run, desktop([{ do: 'menu', path: ['Format', 'Make Plain Text'] }]));
  assert.equal(riskyBenign.body.verdict, 'runnable', JSON.stringify(riskyBenign.body));
  assert.equal(riskyBenign.body.steps[0].tier, 'write');
  const riskyDelete = await api('POST', '/v1/hands/plans', tokens.run, desktop([{ do: 'menu', path: ['File', 'Delete'] }]));
  assert.equal(riskyDelete.body.verdict, 'needs_decision', JSON.stringify(riskyDelete.body));
  assert.equal(riskyDelete.body.steps[0].tier, 'submit');
  const guarded = await api('POST', '/v1/hands/plans', tokens.run, desktop([{ do: 'open', app: 'Terminal' }]));
  assert.equal(guarded.body.verdict, 'needs_decision');
  assert.match(guarded.body.steps[0].app_approval, /Terminal/);
  writePolicy({ enabled: true });
  const oversized = await api('POST', '/v1/hands/plans', tokens.run, desktop([{ do: 'wait', ms: 1 }], { intent: 'x'.repeat(61) }));
  assert.equal(oversized.status, 400);
  const listed = await mcp(async (c) => c.listTools());
  const runSchema = listed.tools.find((t) => t.name === 'hands_run').inputSchema;
  assert.equal(runSchema.properties.steps.items.$ref, '#/$defs/Step');
  assert.ok(runSchema.$defs.Target && JSON.stringify(runSchema).length < 20000);
  // A Mac executor can be paired to either hub. A legacy completion must
  // preserve the same 3-tier outcome semantics as an explicit terminal receipt:
  // unconfirmed carries ok: true, dispatched: true, verified: false, needs_check: true.
  for (const [status, effect] of [['done', 'unverified'], ['done', 'sent'], ['unconfirmed', 'sent']]) {
    const count = mac.runs;
    mac.receipt = { status, effect };
    const plan = desktop([{ do: 'key', key: 'Meta+s' }], { mode: 'run', request_id: 'r-save-' + status + effect });
    const first = await api('POST', '/v1/hands/plans?wait=1', tokens.run, plan);
    assert.equal(first.body.status, 'unconfirmed', JSON.stringify(first.body));
    assert.equal(first.body.ok, true);
    assert.equal(first.body.dispatched, true);
    assert.equal(first.body.verified, false);
    assert.equal(first.body.needs_check, true);
    assert.equal(first.body.reason, 'effect_unconfirmed');
    assert.equal((await toolStatus({})).plan.status, 'unconfirmed');
    const again = await api('POST', '/v1/hands/plans?wait=1', tokens.run, plan);
    assert.equal(again.body.plan_id, first.body.plan_id);
    assert.equal(again.body.status, 'unconfirmed');
    assert.equal(again.body.ok, true);
    assert.equal(again.body.verified, false);
    assert.equal(again.body.needs_check, true);
    assert.equal(mac.runs, count + 1);
  }
  // Open step accepts additive new_window: true for off-Space fallback.
  const openNewWin = await api('POST', '/v1/hands/plans', tokens.run, desktop([{ do: 'open', app: 'Finder', new_window: true }]));
  assert.equal(openNewWin.status, 200, JSON.stringify(openNewWin.body));
  assert.equal(openNewWin.body.verdict, 'runnable');
  for (const extra of [{ finish: 'none' }, { finish: 'look', finish_find: '   ' }, { finish: 'look', target: 'tab:1' }, { finish: 'look', finish_find: undefined, finish_match: 'word' }]) {
    const bad = await api('POST', '/v1/hands/plans', tokens.run, desktop([{ do: 'wait', ms: 1 }], { finish_find: 'order', ...extra }));
    assert.equal(bad.status, 400);
  }
  // The final read and handback belong to this execution. A retry never
  // takes a new look at a different tab or runs the shortcut again.
  for (const [key, evidence, returned] of [['Meta+t', 'tab_opened', true], ['Meta+w', 'tab_closed', false]]) {
    const report = { returned, context: 'Matching order', ...(!returned && { return_reason: 'Another window took focus.' }) };
    mac.receipt = { effect: 'confirmed', evidence, report };
    const plan = desktop([{ do: 'key', key }], {
      mode: 'run', request_id: 'r-' + evidence, finish: 'look', finish_find: 'order', finish_match: 'word',
    });
    const count = mac.runs;
    const run = await api('POST', '/v1/hands/plans?wait=1', tokens.run, plan);
    assert.equal(run.body.status, 'done', JSON.stringify(run.body));
    assert.equal(mac.lastRun.finish_find, 'order');
    assert.equal(mac.lastRun.finish_match, 'word');
    assert.equal(run.body.steps[0].evidence, evidence);
    const replay = await api('POST', '/v1/hands/plans?wait=1', tokens.run, { ...plan, finish_find: 'other', finish_match: 'regex' });
    assert.equal(replay.body.note, 'finish_ignored_on_replay');
    const saved = await api('GET', '/v1/hands/plans/' + run.body.plan_id, tokens.read);
    for (const { body } of [run, replay, saved]) {
      assert.equal(body.returned, returned);
      assert.equal(body.return_reason, report.return_reason);
      assert.equal(body.context, report.context);
    }
    assert.equal(mac.runs, count + 1);
  }
  // Only an explicit Skip explains a not_run write. A missing receipt is uncertain.
  for (const notRun of ['skip', 'missing']) {
    mac.receipt = { notRun };
    const plan = desktop([{ do: 'key', key: 'Meta+Shift+g' }], { mode: 'run', request_id: 'r-folder-' + notRun });
    const run = await api('POST', '/v1/hands/plans?wait=1', tokens.run, plan);
    assert.equal(mac.lastRun.steps[0].key, 'Shift+Meta+G');
    assert.equal(run.body.status, notRun === 'skip' ? 'done' : 'unconfirmed', JSON.stringify(run.body));
    assert.equal(run.body.steps[0].status, 'not_run');
    if (notRun === 'skip') assert.equal(run.body.steps[0].reason, 'skipped_by_user');
  }
  mac.receipt = undefined;
  const beforePassword = mac.runs;
  const password = [{ do: 'fill', target: { role: 'textbox', name: 'Password' }, text: 'unused' }];
  const refused = await api('POST', '/v1/hands/plans?wait=1', tokens.run, desktop(password, { mode: 'run', request_id: 'r-password' }));
  assert.equal(refused.body.reason, 'secure_field', JSON.stringify(refused.body));
  assert.equal(refused.body.ok, false);
  assert.equal(mac.runs, beforePassword);
  const menu = [{ do: 'menu', path: ['Format', 'Make Plain Text'] }];
  writePolicy({ enabled: true, trust_mode: 'strict' });
  const menuPreview = await api('POST', '/v1/hands/plans', tokens.run, desktop(menu));
  assert.equal(menuPreview.body.verdict, 'needs_decision', JSON.stringify(menuPreview.body));
  assert.equal(menuPreview.body.steps[0].tier, 'submit');
  assert.deepEqual(menuPreview.body.steps[0].path, menu[0].path);
  const wrap = [{ do: 'menu', path: ['Format', 'Wrap to Page'] }];
  const inspectMenu = async (steps) => (await api('POST', '/v1/hands/plans', tokens.run, desktop(steps))).body;
  assert.equal((await inspectMenu(wrap)).verdict, 'needs_decision');
  mac.menuBundle = 'example.editor';
  assert.equal((await inspectMenu(wrap)).verdict, 'needs_decision');
  mac.menuBundle = 'com.apple.TextEdit';
  for (const title of ['Wrap to Page', 'Wrap to Window']) {
    const layout = await inspectMenu([{ do: 'menu', path: ['Format', title] }]);
    assert.equal(layout.verdict, 'runnable', JSON.stringify(layout));
    assert.equal(layout.steps[0].tier, 'write');
  }
  for (const path of [['File', 'Wrap to Page'], ['Format', 'Wrap to Page…'], ['Format', 'Make Plain Text'], ['File', 'Delete']]) {
    assert.equal((await inspectMenu([{ do: 'menu', path }])).verdict, 'needs_decision');
  }
  mac.menuTier = 'submit';
  assert.equal((await inspectMenu(wrap)).verdict, 'needs_decision');
  mac.menuTier = 'unknown';
  assert.equal((await inspectMenu(wrap)).verdict, 'needs_decision');
  mac.menuTier = 'write';
  writePolicy({ enabled: true, ask_apps: ['com.apple.TextEdit'] });
  assert.equal((await inspectMenu(wrap)).verdict, 'needs_decision');
  // A mixed plan handed to the person keeps every explicit app question.
  const handoff = events(decide);
  try {
    assert.equal(await handoff.ready, 200);
    for (const askAll of [true, false]) {
      writePolicy({ enabled: true, approval: 'external', ask_apps: askAll ? ['com.apple.TextEdit'] : [] });
      const pending = await api('POST', '/v1/hands/plans?wait=1', tokens.run,
        desktop([...wrap, { do: 'key', key: 'Meta+q' }], { mode: 'run', request_id: 'r-wrap-quit-' + askAll }));
      assert.equal(pending.body.status, 'waiting', JSON.stringify(pending.body));
      const { plan_id, plan_hash, decision_id } = pending.body;
      const question = await until(async () => handoff.seen.find(e => e.kind === 'decision.needed' && e.decision_id === decision_id), 'mixed plan');
      assert.deepEqual(question.tiers.map(s => s.tier), ['write', 'submit']);
      let command;
      mac.inspectHandoff = cmd => { command = cmd; };
      const delegated = await api('POST', '/v1/hands/decisions/' + decision_id, decide, { decision: 'ask_human', plan_hash });
      assert.equal(delegated.status, 200, JSON.stringify(delegated.body));
      await until(async () => (await api('GET', '/v1/hands/plans/' + plan_id, tokens.read)).body.status === 'denied', 'handoff declined');
      assert.equal(command.plan_id, plan_id);
      assert.deepEqual(command.ask, askAll ? [1, 2] : [2]);
    }
  } finally {
    delete mac.inspectHandoff;
    handoff.close();
  }
  writePolicy({ enabled: true, deny_apps: ['com.apple.TextEdit'] });
  assert.equal((await inspectMenu(wrap)).verdict, 'blocked');
  writePolicy({ enabled: true });
  delete mac.menuBundle;
  const tabMenu = await api('POST', '/v1/hands/look', tokens.read, { target: 'tab:7', menu_path: [] });
  assert.equal(tabMenu.status, 400, JSON.stringify(tabMenu.body));
  const badMenu = await api('POST', '/v1/hands/plans', tokens.run, desktop([{ do: 'menu', path: ['Format'] }]));
  assert.equal(badMenu.status, 400);
  const smile = [
    { do: 'open', app: 'Freeform' },
    { do: 'wait', ms: 800 },
    { do: 'click_at', x: 0.5, y: 0.5 },
    { do: 'drag', from: [0.2, 0.2], to: { ref: 'g4:e2' } },
    { do: 'stroke', points: [[0.3, 0.6], { x: 0.5, y: 0.72 }, [0.7, 0.6]] },
    { do: 'open', url: 'https://www.youtube.com/results?search_query=funny' },
  ];
  const drawn = await api('POST', '/v1/hands/plans', tokens.run, desktop(smile));
  assert.equal(drawn.status, 200, JSON.stringify(drawn.body));
  // Both hubs fill the same defaults before hashing, so the hash is the same everywhere.
  const filled = [
    smile[0], smile[1],
    { ...smile[2], space: 'normalized', clicks: 1, button: 'left' },
    { ...smile[3], space: 'normalized', duration_ms: 400 },
    { ...smile[4], space: 'normalized', duration_ms: 600 },
    smile[5],
  ];
  assert.deepEqual(mac.previews.at(-1).steps, filled);
  assert.equal(mac.previews.at(-1).target, 'mac');
  const drawnHash = 'sha256:' + createHash('sha256').update(jcs({
    protocol: 1, binding: { surface: 'mac' }, generation: 4, steps: filled,
    fingerprints: filled.map((step, index) => step.target?.ref
      ? { i: index + 1, resolved: 'now', fingerprint: `v1:${step.target.ref}`, ref: step.target.ref }
      : { i: index + 1, resolved: 'late', fingerprint: null, ref: null }),
  })).digest('hex');
  assert.equal(drawn.body.plan_hash, drawnHash);
  assert.equal(drawn.body.verdict, 'runnable');
  // Unresolved steps take their rule tier; only points that could not be read yet stay unknown. Nothing asks first.
  assert.deepEqual(drawn.body.steps.map((s) => s.tier), ['navigate', 'read', 'unknown', 'unknown', 'unknown', 'navigate']);
  // Run it: the open's new window comes back on its step.
  const ran = await api('POST', '/v1/hands/plans?wait=1', tokens.run, { ...desktop(smile), mode: 'run', request_id: 'r-desktop', expected_plan_hash: drawnHash });
  assert.equal(ran.status, 200, JSON.stringify(ran.body));
  assert.equal(ran.body.status, 'done');
  assert.equal(ran.body.steps[0].target, 'window:77');
  assert.equal(ran.body.steps[5].target, 'window:77');
  // A window a step just opened can be looked at at once, before the Mac next lists its windows.
  assert.equal((await api('POST', '/v1/hands/look', tokens.run, { target: 'window:77' })).status, 200);
  // Policy: a denied app is blocked before anything runs; an ask-first app needs a decision.
  writePolicy({ enabled: true, deny_apps: ['freeform'] });
  const deniedApp = await api('POST', '/v1/hands/plans', tokens.run, desktop([{ do: 'open', app: 'Freeform' }]));
  assert.equal(deniedApp.body.verdict, 'blocked', JSON.stringify(deniedApp.body));
  assert.equal(deniedApp.body.steps[0].tier, 'blocked');
  writePolicy({ enabled: true, ask_apps: ['Terminal'] });
  const askApp = await api('POST', '/v1/hands/plans', tokens.run, desktop([{ do: 'open', app: 'Terminal' }]));
  assert.equal(askApp.body.verdict, 'needs_decision', JSON.stringify(askApp.body));
  writePolicy({ enabled: true });
  check('full_desktop', { plan_hash: drawnHash });

  // 11c. Return is a submit by rule in a tab. On the Mac it is decided when the step runs, by what has focus
  // (a drawing canvas is not a composer), and a question in the pill says which step, what and why.
  // A target nothing matches now is said to be missing, never left to read as a real control.
  const missing = await api('POST', '/v1/hands/plans', tokens.run, { intent: 'Press it', mode: 'preview', target: 'tab:7', steps: [{ do: 'press', target: { role: 'button', name: 'Nowhere' } }] });
  assert.equal(missing.body.steps[0].missing, true, JSON.stringify(missing.body));
  // Nothing before it could bring it: the preview says the plan is incomplete, and which steps are missing.
  assert.equal(missing.body.verdict, 'incomplete');
  assert.deepEqual(missing.body.missing_steps, [1]);
  const brought = await api('POST', '/v1/hands/plans', tokens.run, { intent: 'Open then press', mode: 'preview', target: 'tab:7',
    steps: [{ do: 'open', url: `${ORIGIN}/next` }, { do: 'press', target: { role: 'button', name: 'Nowhere' } }] });
  assert.equal(brought.body.verdict, 'runnable', JSON.stringify(brought.body));
  assert.deepEqual(brought.body.missing_steps, [2]);
  writePolicy({ enabled: true, trust_mode: 'confirm_risky' });
  const enterTab = await api('POST', '/v1/hands/plans', tokens.run, { intent: 'Send it', mode: 'preview', target: 'tab:7', steps: [{ do: 'key', key: 'Enter' }] });
  assert.equal(enterTab.body.steps[0].tier, 'submit', JSON.stringify(enterTab.body));
  assert.equal(enterTab.body.verdict, 'needs_decision');
  const enterMac = await api('POST', '/v1/hands/plans', tokens.run, desktop([{ do: 'key', key: 'Enter' }]));
  assert.deepEqual(enterMac.body.steps.map((s) => s.tier), ['write'], JSON.stringify(enterMac.body));
  assert.equal(enterMac.body.verdict, 'runnable');
  // Shortcut chords that send, delete or quit are submits by rule on every surface, whatever order the
  // modifiers are written in, so preview and run agree.
  const chords = ['Meta+Enter', 'Shift+Meta+Delete', 'Alt+Meta+Backspace', 'Control+Enter', 'Shift+Meta+d', 'Meta+D', 'Meta+q', 'Meta+Q'];
  const chordMac = await api('POST', '/v1/hands/plans', tokens.run, desktop(chords.map((key) => ({ do: 'key', key }))));
  assert.deepEqual(chordMac.body.steps.map((s) => s.tier), chords.map(() => 'submit'), JSON.stringify(chordMac.body));
  assert.equal(chordMac.body.verdict, 'needs_decision');
  writePolicy({ enabled: true });
  for (const target of ['mac', 'tab:7']) {
    const keys = ['Meta+S', 'Meta+s', 'Shift+Meta+s', 'Meta+Z', 'Meta+Shift+Z', 'Meta+Q'];
    const preview = await api('POST', '/v1/hands/plans', tokens.run, desktop(keys.map((key) => ({ do: 'key', key })), { target }));
    assert.deepEqual(preview.body.steps.map((s) => s.key), ['Meta+s', 'Meta+s', 'Shift+Meta+S', 'Meta+z', 'Shift+Meta+Z', 'Meta+q']);
    assert.equal(preview.body.steps.at(-1).tier, 'submit');
  }
  // Earlier browser executors forward the final token as KeyboardEvent.key verbatim.
  const shortcuts = desktop(['Meta+S', 'Meta+Shift+s', 'Meta+Z', 'Shift+Meta+Z'].map((key) => ({ do: 'key', key })), { target: 'tab:7' });
  const reviewed = await api('POST', '/v1/hands/plans', tokens.run, shortcuts);
  assert.ok(reviewed.body.plan_hash);
  const sent = await api('POST', '/v1/hands/plans?wait=1', tokens.run, {
    ...shortcuts, mode: 'run', request_id: 'r-shortcuts', expected_plan_hash: reviewed.body.plan_hash,
  });
  assert.equal(sent.body.status, 'done', JSON.stringify(sent.body));
  assert.deepEqual(loopback.lastRun.steps.map(({ key }) => key), reviewed.body.steps.map(({ key }) => key));
  assert.deepEqual(loopback.lastRun.steps.map(({ key }) => [key.split('+').at(-1), key.includes('Shift+')]),
    [['s', false], ['S', true], ['z', false], ['Z', true]]);
  const plainKeys = await api('POST', '/v1/hands/plans', tokens.run, desktop([{ do: 'key', key: 'Meta+c' }, { do: 'key', key: 'Shift+Tab' }]));
  assert.deepEqual(plainKeys.body.steps.map((s) => s.tier), ['write', 'write'], JSON.stringify(plainKeys.body));
  // expect.value reads a field, so it needs one: the step's own target or expect.target.
  const noField = await api('POST', '/v1/hands/plans', tokens.run, desktop([{ do: 'key', key: 'Tab', expect: { value: 'hello' } }]));
  assert.equal(noField.status, 400, JSON.stringify(noField.body));
  assert.equal(noField.body.error, 'invalid_request');
  assert.match(JSON.stringify(noField.body), /expect\.value needs a target/);
  const withField = await api('POST', '/v1/hands/plans', tokens.run, desktop([{ do: 'key', key: 'Tab', expect: { value: 'hello', target: { role: 'textbox', name: 'Title' } } }]));
  assert.equal(withField.status, 200, JSON.stringify(withField.body));
  let answer;
  writePolicy({ enabled: true, decision_timeout_ms: 3200 });
  mac.asking = new Promise((r) => { answer = r; });
  const asked = await api('POST', '/v1/hands/plans?wait=1', tokens.run, {
    intent: 'Reply to Sam', target: 'mac', request_id: 'r-ask', steps: [{ do: 'wait', ms: 1 }, { do: 'key', key: 'Enter' }],
  });
  // The waiting view says which earlier steps could not be confirmed, so the person knows before they allow.
  const asking = { step: 2, do: 'key', what: 'press Enter in Messages', why: 'Return sends what is typed here.', unverified_before: [1] };
  const waiting = asked.body.status === 'waiting' ? asked.body
    : await until(async () => { const p = (await api('GET', `/v1/hands/plans/${asked.body.plan_id}`, tokens.read)).body; return p.status === 'waiting' ? p : null; }, 'waiting');
  assert.deepEqual(waiting.asking, asking, JSON.stringify(waiting));
  await until(async () => jcs((await api('GET', '/v1/hands/status', tokens.read)).body.plan?.asking ?? null) === jcs(asking), 'asking in status');
  const pending = await toolStatus();
  assert.equal(pending.plan.plan_id, waiting.plan_id);
  assert.equal(pending.plan.status, 'waiting');
  assert.deepEqual(pending.plan.asking, asking);
  assert.equal(pending.plan.decision_id, waiting.decision_id);
  assert.ok(!('steps' in pending.plan));
  // A decision holds the writer only. Reading and previewing on a different
  // surface must leave the original question pending with the same plan.
  const during = loopback.runs;
  const other = await api('POST', '/v1/hands/plans', tokens.run, notePlan('r-wait-other'));
  assert.equal(other.status, 409);
  assert.equal(other.body.plan_status, 'waiting');
  assert.match(other.body.message, /hands_look.*preview/);
  assert.equal((await api('POST', '/v1/hands/look', tokens.read, { target: 'tab:7' })).status, 200);
  const independent = await api('POST', '/v1/hands/plans', tokens.run, notePlan('r-preview-while-asking', { mode: 'preview' }));
  assert.ok(independent.body.verdict && independent.body.plan_hash, JSON.stringify(independent.body));
  assert.equal(loopback.runs, during);
  const original = (await api('GET', '/v1/hands/status', tokens.read)).body.plan;
  assert.equal(original.plan_id, waiting.plan_id);
  assert.deepEqual(original.asking, asking);
  answer();
  mac.asking = null;
  const answered = await until(async () => { const p = (await api('GET', `/v1/hands/plans/${asked.body.plan_id}`, tokens.read)).body; return p.status === 'done' ? p : null; }, 'answered');
  assert.equal(answered.asking, undefined);
  const decisions = fs.readFileSync(path.join(dir, 'hands', 'log.jsonl'), 'utf8').trim().split('\n')
    .map(line => JSON.parse(line)).filter(e => e.kind === 'decision.made' && e.plan_id === asked.body.plan_id);
  assert.equal(decisions.length, 1);
  assert.equal(decisions[0].source, 'mac_pill');
  assert.equal(decisions[0].outcome, 'allow');
  assert.equal(decisions[0].step, 2);
  assert.equal(decisions[0].what, undefined);
  assert.equal(decisions[0].intent, undefined);
  check('return_asks_by_focus');

  // 11d. The session bar. hands_status wakes it and reads it; the Tidy desktop settings round-trip; an agent
  // ends it (tidying as asked) with no hold; the person's End holds new work back for two minutes on every
  // hub, while hands_status still answers.
  writePolicy({ enabled: true, desktop: { max_visible: 3, park: 'minimize' }, idle_end_minutes: 30 });
  const tidy = await api('GET', '/v1/hands/status', tokens.read);
  assert.deepEqual(tidy.body.policy.desktop, { tidy: true, max_visible: 3, park: 'minimize', on_end: 'leave' }, JSON.stringify(tidy.body.policy));
  assert.equal(tidy.body.policy.idle_end_minutes, 30);
  // Status over HTTP (an executor's health check, Settings) never wakes the bar; an agent's hands_status does.
  const touches = () => mac.sessions.filter((c) => c.op === 'touch').length;
  const touchedBefore = touches();
  await api('GET', '/v1/hands/status', tokens.read);
  await new Promise((r) => setTimeout(r, 200));
  assert.equal(touches(), touchedBefore);
  await mcp(async (c) => c.callTool({ name: 'hands_status', arguments: {} }));
  await until(() => touches() > touchedBefore, 'hands_status touches the bar');
  const started = new Date().toISOString();
  await mac.post('event', { kind: 'session.state', state: 'thinking', started_at: started });
  const awake = await until(async () => { const b = (await api('GET', '/v1/hands/status', tokens.read)).body; return b.session?.state === 'thinking' ? b : null; }, 'session state');
  assert.equal(awake.session.started_at, started);
  assert.equal(awake.session.ended_by_person, undefined);
  writePolicy({ enabled: true });
  assert.deepEqual((await api('GET', '/v1/hands/status', tokens.read)).body.policy.desktop, { tidy: true, max_visible: 2, park: 'auto', on_end: 'leave' });
  // A handback can outlive the plan slot. Only Resume or End on the Mac clears it.
  await mac.post('event', { kind: 'session.state', state: 'paused', started_at: started });
  const cleanup = await mcp(async (c) => c.callTool({ name: 'hands_end_session', arguments: {} }));
  assert.equal(cleanup.isError, true);
  assert.match(cleanup.content[0].text, /paused_by_user/);
  assert.equal((await api('POST', '/v1/hands/plans', tokens.run, notePlan('held-by-person'))).body.error, 'paused_by_user');
  assert.equal(mac.sessions.filter(c => c.op === 'end').length, 0);
  await mac.post('event', { kind: 'session.state', state: 'thinking', started_at: started });
  const lastHad = async () => Date.parse((await api('GET', '/v1/hands/status', tokens.read)).body.session.last_takeover_at);
  const hadBefore = await lastHad();
  assert.ok(hadBefore > 0, 'said before any takeover too, since when a Mac has been here');
  // The person took the Mac over. No agent call gets past it, and only a hands:decide token can resume the hold it names.
  const hold = { id: 'h_first', reason: 'click', at: started };
  const resume = (token, id) => api('POST', '/v1/hands/session/resume', token, { hold: id });
  loopback.hold = new Promise((r) => { loopback.release = r; });
  const inBrowser = await api('POST', '/v1/hands/plans', tokens.run, notePlan('browser-as-they-touch', { target: 'tab:7' }));
  await until(async () => (await api('GET', `/v1/hands/plans/${inBrowser.body.plan_id}`, tokens.read)).body.status === 'running', 'browser plan running');
  await mac.post('event', { kind: 'session.state', state: 'paused', handback: 'taken_over', hold, started_at: started });
  const taken = await until(async () => { const b = (await api('GET', `/v1/hands/plans/${inBrowser.body.plan_id}`, tokens.read)).body; return ['running', 'stopping'].includes(b.status) ? null : b; }, 'their takeover stops the browser plan');
  assert.deepEqual([taken.status, taken.reason], ['stopped_by_user', 'taken_over']);
  loopback.hold = null;
  assert.deepEqual((await api('GET', '/v1/hands/status', tokens.read)).body.session.hold, hold);
  assert.equal((await loopback.post('event', { kind: 'session.state', state: 'thinking' })).status, 403);
  for (const [path, body] of [['look', { target: 'mac' }], ['look', { target: 'tab:7' }], ['plans', notePlan('held-by-touch')],
    ['plans', { ...notePlan('held-preview'), mode: 'preview' }], ['session/end', {}]]) {
    assert.equal((await api('POST', `/v1/hands/${path}`, tokens.run, body)).body.error, 'paused_by_user', path);
  }
  assert.equal((await resume(tokens.run, 'h_first')).status, 403);
  assert.equal((await resume(decide, '')).status, 400);
  mac.hold = { ...hold, id: 'h_second' };
  assert.equal((await resume(decide, 'h_first')).body.error, 'not_held');
  mac.locked = true;
  assert.equal((await resume(decide, 'h_second')).body.error, 'screen_locked');
  mac.locked = false;
  const handedBack = await resume(decide, 'h_second');
  assert.deepEqual([handedBack.status, handedBack.body], [200, { ok: true, session: { state: 'thinking' } }]);
  // The hold is over, but whoever looked before it can still tell that the person had the Mac since.
  const after = (await api('GET', '/v1/hands/status', tokens.read)).body.session;
  assert.deepEqual([after.hold, Date.parse(after.last_takeover_at) > hadBefore], [undefined, true]);
  // The bar's Pause and End, pressed in an app that may also press Resume, never by an agent.
  const press = (token, button) => api('POST', '/v1/hands/session/press', token, { button });
  for (const button of ['pause', 'end']) for (const token of [tokens.run, tokens.read]) assert.equal((await press(token, button)).status, 403);
  assert.equal((await press(decide, 'resume')).status, 400);
  assert.deepEqual((await press(decide, 'pause')).body, { ok: true, session: { state: 'paused', pressed: true } });
  assert.equal(mac.sessions.at(-1).op, 'press_pause');
  // Nothing to pause, or a Foveo on the Mac from before these buttons: never told it worked.
  mac.idle = true;
  const onHold = async () => (await api('GET', '/v1/hands/status', tokens.read)).body.session.ended_by_person;
  for (const button of ['pause', 'end']) {
    const none = await press(decide, button);
    assert.deepEqual([none.status, none.body.error, await onHold()], [409, 'not_pressed', undefined]);
  }
  mac.idle = false;
  // New work is held before the answer: the Mac's own word on an End may come later, and here never does.
  assert.deepEqual((await press(decide, 'end')).body, { ok: true, session: { state: 'ended', pressed: true } });
  assert.deepEqual([mac.sessions.at(-1).op, await onHold()], ['press_end', true]);
  // Off and on again is the person's own yes to new work, but never to work after the End that follows.
  for (const endsAgain of [true, false]) {
    writePolicy({ enabled: false });
    await onHold();
    writePolicy({ enabled: true });
    if (endsAgain) assert.equal((await press(decide, 'end')).status, 200);
    assert.equal(await onHold(), endsAgain || undefined);
  }
  assert.equal((await resume(decide, 'h_second')).body.error, 'not_held');
  // Only a pass made for the Mac connects as the Mac, whatever the mode. A pass made for Chrome never does.
  const poses = [await mint(['hands:executor']), await mint(['hands:executor'], 'browser'), admin];
  const macs = async () => (await api('GET', '/v1/hands/status', tokens.read)).body.surfaces.mac.executors;
  const refusedAtTheDoor = async () => {
    for (const token of poses) {
      const refused = await api('GET', '/v1/hands/executor/poll?surface=mac&label=Pose', token);
      assert.deepEqual([refused.status, refused.body.error], [403, 'wrong_surface']);
      assert.match(refused.body.message, /Update Foveo on this Mac/);
      const event = await api('POST', '/v1/hands/executor/event', token, { kind: 'session.state', state: 'thinking' });
      assert.deepEqual([event.status, event.body.error], [409, 'not_polling']);
    }
    assert.equal(await macs(), 1);
  };
  await refusedAtTheDoor();
  // With driver-only the browser is refused, since it cannot stop for the person. No target means the Mac.
  writePolicy({ enabled: true, clients: 'driver-only' });
  await refusedAtTheDoor();
  const ours = `caller=chat:1&caller_name=${encodeURIComponent('Tidy the list ✓')}`;
  const others = 'caller=chat:2&caller_name=Another';
  for (const [path, body] of [['look', { target: 'tab:7' }], ['plans', notePlan('driver-tab', { target: 'tab:7' })],
    ['plans', { ...notePlan('driver-tab-preview', { target: 'tab:7' }), mode: 'preview' }]]) {
    const refused = await api('POST', `/v1/hands/${path}?${ours}`, tokens.run, body);
    assert.deepEqual([refused.status, refused.body.error], [403, 'browser_unavailable'], JSON.stringify(refused.body));
    assert.match(refused.body.message, /cannot use Chrome tabs .* yet/);
  }
  assert.equal((await api('POST', `/v1/hands/look?${ours}`, tokens.run, {})).body.binding.surface, 'mac');
  assert.equal((await api('GET', '/v1/hands/status', tokens.read)).body.surfaces.browser.available, false);
  // Each call says whose it is.
  const wait = (id, extra) => ({ intent: 'Wait', request_id: id, target: 'mac', steps: [{ do: 'wait', ms: 1 }], ...extra });
  const calls = (id) => [['look', { target: 'mac' }], ['plans', wait(id)], ['plans', wait(id, { mode: 'preview' })], ['session/end', {}]];
  for (const [path, body] of calls('unnamed')) {
    assert.deepEqual(await api('POST', `/v1/hands/${path}`, tokens.run, body).then((r) => [r.status, r.body.error]), [400, 'caller_required'], path);
  }
  assert.equal((await api('POST', '/v1/hands/look?caller=chat:1', tokens.run, {})).body.error, 'caller_required');
  assert.equal((await api('POST', '/v1/hands/look?caller=a%20b', tokens.run, {})).body.error, 'invalid_caller');
  // A caller that hangs up while the Mac is still checking its plan never starts it, even if it read the plan meanwhile.
  const slowly = () => { let answer; mac.slow = new Promise((r) => { answer = r; }); return answer; };
  const current = async () => (await api('GET', '/v1/hands/status', tokens.read)).body.plan;
  const runs = mac.runs;
  let checked = slowly();
  const hangUp = new AbortController();
  const dropped = fetch(`${base}/v1/hands/plans?wait=1&${ours}`, { method: 'POST', signal: hangUp.signal, body: JSON.stringify(wait('hung-up')),
    headers: { Authorization: `Bearer ${tokens.run}`, 'Content-Type': 'application/json' } }).catch(() => {});
  const early = await until(async () => { const p = await current(); return p?.status === 'running' ? p : null; }, 'the plan is being checked');
  assert.equal((await api('GET', `/v1/hands/plans/${early.plan_id}?${ours}`, tokens.run)).status, 200);
  hangUp.abort();
  await dropped;
  await new Promise((r) => setTimeout(r, 200));
  checked();
  const hungUp = await until(async () => { const p = await current(); return p.status === 'running' ? null : p; }, 'it ends');
  assert.deepEqual([hungUp.status, hungUp.reason, mac.runs], ['stopped', 'caller_gone', runs]);
  // A retry and a read while a check is failing leave nothing behind: the plan is gone, and the hub carries on.
  checked = slowly();
  const failing = api('POST', `/v1/hands/plans?${ours}`, tokens.run, wait('fails'));
  const checking = await until(async () => { const p = await current(); return p.status === 'running' ? p : null; }, 'the next plan is being checked');
  assert.equal((await api('POST', `/v1/hands/plans?${ours}`, tokens.run, wait('fails'))).body.plan_id, checking.plan_id);
  assert.equal((await api('GET', `/v1/hands/plans/${checking.plan_id}?${ours}`, tokens.run)).status, 200);
  checked('fails');
  mac.slow = undefined;
  assert.equal((await failing).body.error, 'executor_error');
  assert.equal((await api('GET', `/v1/hands/plans/${checking.plan_id}`, tokens.run)).status, 404);
  // From its first move until the session ends the Mac is one caller's. Others are told whose, and never named in its place.
  mac.hold = new Promise((r) => { mac.release = r; });
  const began = Date.now();
  const mine = await api('POST', `/v1/hands/plans?wait=1&${ours}`, tokens.run, wait('mine'));
  assert.equal(mine.status, 202, JSON.stringify(mine.body));
  assert.ok(Date.now() - began < 4_500, 'a waiting call answers in time for the caller to be heard again');
  assert.equal(mac.runFor, 'Tidy the list ✓');
  await mac.post('event', { kind: 'session.state', state: 'thinking', started_at: started });
  const refusedToOthers = async () => {
    for (const [path, body] of calls('theirs')) {
      const other = await api('POST', `/v1/hands/${path}?${others}`, tokens.run, body);
      assert.deepEqual([other.status, other.body.error, other.body.held_by], [409, 'busy', { id: 'chat:1', name: 'Tidy the list ✓' }], path);
    }
  };
  await refusedToOthers();
  assert.deepEqual((await api('GET', '/v1/hands/status', tokens.read)).body.session.caller, { id: 'chat:1', name: 'Tidy the list ✓' });
  // It runs on while its caller keeps reading it, and stops 5 seconds after the last time. Another reader, named or not, does not count.
  const read = (query) => api('GET', `/v1/hands/plans/${mine.body.plan_id}?${query}`, tokens.run).then((r) => r.body);
  while (Date.now() - began < 6_000) {
    assert.equal((await read(ours)).status, 'running');
    await new Promise((r) => setTimeout(r, 500));
  }
  const lastHeard = Date.now();
  await read(ours);
  const gone = await until(async () => { await read(''); const b = await read(others); return ['running', 'stopping'].includes(b.status) ? null : b; }, 'the plan of a quiet caller stops');
  assert.deepEqual([gone.status, gone.reason], ['stopped', 'caller_gone']);
  assert.ok(Date.now() - lastHeard > 4_500, 'not before its time');
  mac.hold = null;
  // The Mac stays its own until the session ends, by its own word or on the Mac.
  await refusedToOthers();
  assert.equal((await api('POST', `/v1/hands/session/end?${ours}`, tokens.run, {})).status, 200);
  // A run the Mac never took up leaves it free, even once a look has begun the session.
  assert.equal((await api('POST', `/v1/hands/look?${ours}`, tokens.run, {})).status, 200);
  await mac.post('event', { kind: 'session.state', state: 'thinking', started_at: started });
  mac.broken = true;
  assert.equal((await api('POST', `/v1/hands/plans?wait=1&${ours}`, tokens.run, wait('never-taken-up'))).body.status, 'error');
  mac.broken = false;
  assert.equal((await api('GET', '/v1/hands/status', tokens.read)).body.session.caller, undefined);
  assert.equal((await api('POST', `/v1/hands/look?${others}`, tokens.run, {})).status, 200);
  // The link drops once the Mac has the run. Nobody knows what it did, so it stays its caller's until the Mac says nothing runs.
  mac.cutOff = 'before';
  const cut = await api('POST', `/v1/hands/plans?${ours}`, tokens.run, wait('cut-off'));
  await until(() => !mac.running, 'the link drops');
  // Late reports, from before the run, settle nothing: neither now nor while the run still goes on.
  const late = async () => {
    for (const state of ['ended', 'off']) await mac.post('event', { kind: 'session.state', state, by: 'idle' });
    await refusedToOthers();
    await mac.post('event', { kind: 'session.state', state: 'thinking' });
    await refusedToOthers();
  };
  await late();
  await api('POST', `/v1/hands/plans/${cut.body.plan_id}/stop`, tokens.run, { action: 'stop' });
  const unsure = await until(async () => { const b = (await api('GET', `/v1/hands/plans/${cut.body.plan_id}`, tokens.read)).body; return ['running', 'stopping'].includes(b.status) ? null : b; }, 'the plan ends without its word');
  assert.deepEqual([unsure.status, unsure.reason], ['stopped', 'stop_unconfirmed']);
  // Its caller hears that nobody is sure, also once the Mac has settled it: never that it was done, or that nothing ran.
  const notSure = async () => {
    const again = (await api('POST', `/v1/hands/plans?${ours}`, tokens.run, wait('cut-off'))).body;
    assert.deepEqual([again.plan_id, again.status, again.ok, again.dispatched, again.needs_check], [cut.body.plan_id, 'stopped', false, true, true]);
  };
  await notSure();
  await refusedToOthers();
  mac.cutOff = undefined;
  let over;
  mac.stillRuns = new Promise((r) => { over = r; });
  mac.start();
  await until(() => mac.sessions.some((c) => c.op === 'settle'), 'the hub asks the Mac');
  await late();
  await mac.post('event', { kind: 'session.state', state: 'paused', handback: 'taken_over', hold });
  over();
  await until(async () => !(await api('GET', '/v1/hands/status', tokens.read)).body.session.caller, 'the Mac says it is over');
  assert.equal((await api('POST', `/v1/hands/look?${others}`, tokens.run, {})).body.error, 'paused_by_user', 'the person still has it');
  await mac.post('event', { kind: 'session.state', state: 'thinking' });
  await notSure();
  // Whose the Mac is, the hold on it now, and the last one in that caller's session.
  const whose = async () => { const s = (await api('GET', '/v1/hands/status', tokens.read)).body.session; return [s.caller?.id, s.hold?.id, s.last_hold_id]; };
  // Every step was seen to work, but the result was lost with the link: that is not sure either, however the plan is stopped.
  for (const switchedOff of [false, true]) {
    mac.cutOff = 'after';
    const lost = await api('POST', `/v1/hands/plans?${ours}`, tokens.run, wait(`result-lost-${switchedOff}`));
    await until(() => !mac.running, 'the link drops again');
    assert.deepEqual(await whose(), ['chat:1', undefined, undefined], 'not the hold from before the Mac was let go');
    if (switchedOff) {
      writePolicy({ enabled: false, clients: 'driver-only' });
      await api('GET', '/v1/hands/status', tokens.read); // Reading the status is enough for the hub to notice.
    } else await api('POST', `/v1/hands/plans/${lost.body.plan_id}/stop`, tokens.run, { action: 'stop' });
    const allSeen = await until(async () => { const b = (await api('GET', `/v1/hands/plans/${lost.body.plan_id}`, tokens.read)).body; return ['running', 'stopping'].includes(b.status) ? null : b; }, 'that plan ends without its word');
    assert.deepEqual([allSeen.status, allSeen.ok, allSeen.steps[0].status, allSeen.needs_check], ['stopped', false, 'ok', true], `switched off: ${switchedOff}`);
    writePolicy({ enabled: true, clients: 'driver-only' });
    mac.cutOff = undefined;
    mac.start();
    await until(async () => !(await api('GET', '/v1/hands/status', tokens.read)).body.session.caller, 'the Mac says that one is over too');
  }
  const begins = async (id) => {
    mac.hold = new Promise((r) => { mac.release = r; });
    mac.runFor = undefined;
    const theirs = await api('POST', `/v1/hands/plans?${others}`, tokens.run, wait(id));
    await until(() => mac.runFor === 'Another', `their run begins: ${JSON.stringify(theirs.body)}`);
    await mac.post('event', { kind: 'session.state', state: 'thinking', started_at: started });
    mac.release();
    mac.hold = null;
    await until(async () => (await api('GET', `/v1/hands/plans/${theirs.body.plan_id}`, tokens.read)).body.status === 'done', 'their run ends');
  };
  await begins('theirs');
  assert.equal((await api('POST', `/v1/hands/look?${ours}`, tokens.run, {})).body.held_by.id, 'chat:2');
  // A hold stays named once it is over, for as long as its caller's session: an app that saw neither still knows.
  // Each way that session ends takes it away at once, also when the Mac has not said so yet.
  const ends = {
    'the bar in an app': async () => assert.equal((await press(decide, 'end')).status, 200),
    'the switch': () => writePolicy({ enabled: false, clients: 'driver-only' }),
    'an agent': async () => assert.equal((await api('POST', `/v1/hands/session/end?${others}`, tokens.run, {})).status, 200),
    'the Mac': () => mac.post('event', { kind: 'session.state', state: 'ended', by: 'idle' }),
  };
  for (const [by, end] of Object.entries(ends)) {
    assert.deepEqual(await whose(), ['chat:2', undefined, undefined], 'not the one before it');
    await mac.post('event', { kind: 'session.state', state: 'paused', handback: 'taken_over', hold: { ...hold, id: 'h_theirs' }, started_at: started });
    assert.deepEqual(await whose(), ['chat:2', 'h_theirs', 'h_theirs']);
    await mac.post('event', { kind: 'session.state', state: 'thinking', started_at: started });
    assert.deepEqual(await whose(), ['chat:2', undefined, 'h_theirs']);
    await end();
    assert.equal((await whose())[2], undefined, `ended by ${by}`);
    // The person's End holds new work back. Off and on again is their own yes to it.
    if (await onHold()) {
      writePolicy({ enabled: false, clients: 'driver-only' });
      await whose();
      writePolicy({ enabled: true, clients: 'driver-only' });
    }
    await begins(`after-${by.replaceAll(' ', '-')}`);
  }
  assert.deepEqual(await whose(), ['chat:2', undefined, undefined], 'not the one before it');
  await ends['the Mac']();
  assert.deepEqual(await whose(), [undefined, undefined, undefined]);
  assert.equal((await api('POST', `/v1/hands/look?${ours}`, tokens.run, {})).status, 200);
  assert.equal((await api('GET', '/v1/hands/status', tokens.read)).body.session.caller, undefined);
  check('callers');
  writePolicy({ enabled: true });
  // Outside driver-only nobody has to say.
  assert.equal((await api('POST', '/v1/hands/look', tokens.run, { target: 'mac' })).status, 200);
  // A run that meets a password field leaves them the Mac, with driver-only. A preview never does.
  const handOvers = () => mac.sessions.filter((c) => c.op === 'hand_over').length;
  const passwordPlan = (id) => ({ mode: 'run', request_id: id, intent: 'Sign in', target: 'mac', steps: [{ do: 'press', target: { role: 'button', name: 'Password' } }] });
  assert.equal((await api('POST', '/v1/hands/plans?wait=1', tokens.run, passwordPlan('password-mcp'))).body.reason, 'secure_field');
  writePolicy({ enabled: true, clients: 'driver-only' });
  assert.equal((await api('POST', `/v1/hands/plans?${ours}`, tokens.run, { ...passwordPlan('p'), mode: 'preview', request_id: undefined })).status, 200);
  assert.equal(handOvers(), 0);
  assert.equal((await api('POST', `/v1/hands/plans?wait=1&${ours}`, tokens.run, passwordPlan('password-driver'))).body.reason, 'secure_field');
  await until(() => handOvers() === 1, 'the Mac is handed over');
  writePolicy({ enabled: true });
  // hands_end_session (MCP) and its route: the bar ends the session, tidying as began, and names the agent.
  const agentEnded = await mcp(async (c) => c.callTool({ name: 'hands_end_session', arguments: { tidy: 'hide' } }));
  assert.equal(agentEnded.isError ?? false, false, JSON.stringify(agentEnded));
  const endedBody = JSON.parse(agentEnded.content[0].text);
  assert.deepEqual(endedBody, { ok: true, session: { state: 'ended', hidden: 2, returned: true } });
  const lastEnd = () => mac.sessions.filter((c) => c.op === 'end').at(-1);
  assert.deepEqual({ tidy: lastEnd().tidy, agent: lastEnd().agent }, { tidy: 'hide', agent: 'hands-contract' });
  assert.equal((await api('POST', '/v1/hands/session/end', tokens.read, {})).status, 403);
  const shred = await api('POST', '/v1/hands/session/end', tokens.run, { tidy: 'shred' });
  assert.equal(shred.status, 400, JSON.stringify(shred.body));
  const endRoute = await api('POST', '/v1/hands/session/end', tokens.run, {});
  assert.equal(endRoute.status, 200, JSON.stringify(endRoute.body));
  assert.equal(mac.sessions.filter((c) => c.op === 'end').length, 4);
  assert.equal(endRoute.body.session.returned, false);
  assert.equal(lastEnd().tidy, undefined);
  // tidy: "close_opened" round-trips closed + skipped_unsaved cleanly on both hubs.
  const closeOpenedRoute = await api('POST', '/v1/hands/session/end', tokens.run, { tidy: 'close_opened' });
  assert.equal(closeOpenedRoute.status, 200, JSON.stringify(closeOpenedRoute.body));
  assert.equal(lastEnd().tidy, 'close_opened');
  assert.equal(closeOpenedRoute.body.session.closed?.length, 1);
  assert.equal(closeOpenedRoute.body.session.skipped_unsaved?.length, 1);
  assert.equal(closeOpenedRoute.body.session.skipped_unsaved[0].reason, 'unsaved_changes');
  // Session state events carry secure_input and opened_windows summaries into hands_status.
  await mac.post('event', {
    kind: 'session.state',
    state: 'thinking',
    started_at: started,
    agent_windows: 1,
    opened_windows: [{ id: 'window:77', app: 'Calculator', title: 'Calculator', origin: 'launched', dirty: false }],
    secure_input: { active: true, app: 'Safari', pid: 412, bundle: 'com.apple.Safari' },
  });
  const withDiag = await until(async () => {
    const b = (await api('GET', '/v1/hands/status', tokens.read)).body;
    return b.session?.secure_input?.active ? b : null;
  }, 'session secure_input and opened_windows');
  assert.equal(withDiag.session.secure_input.app, 'Safari');
  assert.equal(withDiag.session.opened_windows[0].id, 'window:77');
  await api('POST', '/v1/hands/session/end', tokens.run, {});
  assert.equal((await api('GET', '/v1/hands/status', tokens.read)).body.session.state, 'off');
  // An agent's end holds nothing back.
  await mac.post('event', { kind: 'targets', targets: [{ id: 'window:77', surface: 'mac', app: 'Notes', title: 'Note', on_screen: true }] });
  assert.equal((await api('POST', '/v1/hands/look', tokens.run, { target: 'window:77' })).status, 200);
  // The person's End in the bar: new work is refused for two minutes, and says why.
  await mac.post('event', { kind: 'session.state', state: 'ended', by: 'person' });
  const held = await until(async () => { const r = await api('POST', '/v1/hands/look', tokens.run, { target: 'window:77' }); return r.status === 409 ? r : null; }, 'cooldown');
  const heldBody = (body) => {
    assert.equal(body.error, 'session_ended', JSON.stringify(body));
    assert.equal(body.status, 'stopped_by_user');
    assert.equal(body.reason, 'session_ended');
    assert.match(body.context, /The person ended the Hands session\. Ask them before starting again\./);
    assert.ok(body.retry_after_ms > 100_000 && body.retry_after_ms <= 120_000, JSON.stringify(body));
  };
  heldBody(held.body);
  const heldRun = await api('POST', '/v1/hands/plans?wait=1', tokens.run, { intent: 'Again', target: 'mac', request_id: 'r-held', steps: [{ do: 'wait', ms: 1 }] });
  assert.equal(heldRun.status, 409, JSON.stringify(heldRun.body));
  heldBody(heldRun.body);
  const heldTool = await mcp(async (c) => c.callTool({ name: 'hands_run', arguments: { intent: 'Again', target: 'mac', steps: [{ do: 'wait', ms: 1 }] } }));
  assert.equal(heldTool.isError, true);
  assert.match(heldTool.content[0].text, /session_ended/);
  // While the hold lasts, an agent's hands_status wakes no bar either.
  const touchedHeld = touches();
  await mcp(async (c) => c.callTool({ name: 'hands_status', arguments: {} }));
  await new Promise((r) => setTimeout(r, 200));
  assert.equal(touches(), touchedHeld);
  const stillAnswers = await api('GET', '/v1/hands/status', tokens.read);
  assert.equal(stillAnswers.status, 200);
  assert.equal(stillAnswers.body.session.ended_by_person, true, JSON.stringify(stillAnswers.body.session));
  assert.ok(stillAnswers.body.session.retry_after_ms > 0);
  // Turning Hands off and on again is the person's own yes: the hold lifts, a takeover the Mac could not end included.
  await mac.post('event', { kind: 'session.state', state: 'paused', handback: 'taken_over', hold });
  writePolicy({ enabled: false });
  await new Promise((r) => setTimeout(r, 6_000)); // one executor sweep sees Hands off
  writePolicy({ enabled: true });
  await until(async () => (await api('GET', '/v1/hands/status', tokens.read)).body.session?.ended_by_person === undefined, 'on again lifts the hold');
  assert.equal((await api('GET', '/v1/hands/status', tokens.read)).body.session.state, 'off');
  mac.stop();
  check('session');

  // 12. Foveo for Chrome's Hands switch: only the admin token, sent from an extension, enrolls it; leave turns Hands off.
  const extensionId = 'abcdefghijklmnop'.repeat(2);
  const extension = { Origin: `chrome-extension://${extensionId}` };
  assert.equal((await api('POST', '/v1/hands/executor/enroll', admin, {}, { Origin: 'https://shop.example.test' })).status, 403);
  assert.equal((await api('POST', '/v1/hands/executor/enroll', tokens.run, {}, extension)).status, 403);
  const enrolled = await api('POST', '/v1/hands/executor/enroll', admin, {}, extension);
  assert.equal(enrolled.status, 201, JSON.stringify(enrolled.body));
  assert.match(enrolled.body.token, /^fvh_[a-f0-9]{64}$/);
  assert.equal(enrolled.body.extension_id, extensionId);
  const pinned = JSON.parse(fs.readFileSync(path.join(dir, 'hands.json'), 'utf8'));
  assert.equal(pinned.enabled, true);
  assert.equal(pinned.pinnedExtensionId, extensionId);
  const left = await api('POST', '/v1/hands/executor/leave', enrolled.body.token, {}, extension);
  assert.equal(left.status, 200, JSON.stringify(left.body));
  assert.equal(left.body.enabled, false);
  assert.equal((await api('POST', '/v1/hands/executor/leave', enrolled.body.token, {}, extension)).status, 401);
  check('extension_enrolls');

  // 13. Foveo for Mac's Connect link: a single-use code minted by the admin on this machine enrolls Foveo for
  // Chrome with no other token, from the extension only, on loopback only, and never pairs Eyes.
  const port = new URL(base).port;
  const mintLink = async () => {
    const made = await api('POST', '/pair/create', admin, { mode: 'hands' });
    assert.equal(made.status, 201, JSON.stringify(made.body));
    assert.match(made.body.pairUrl, new RegExp(`^http://127\\.0\\.0\\.1:${port}/pair\\?mode=hands#[a-f0-9]{32}$`));
    assert.equal(made.body.pairUrl.split('#')[1], made.body.nonce);
    return made.body.nonce;
  };
  assert.equal((await api('POST', '/pair/create', admin, { mode: 'everything' })).status, 400);
  const link = await mintLink();
  const viaLink = (nonce, headers = extension) => api('POST', '/v1/hands/executor/enroll', undefined, { nonce }, headers);
  // Refused before the code is spent: no Origin, a web page, a proxy, a foreign Host.
  assert.equal((await viaLink(link, {})).body.error, 'origin_refused');
  assert.equal((await viaLink(link, { Origin: ORIGIN })).body.error, 'origin_refused');
  assert.equal((await viaLink(link, { ...extension, 'X-Forwarded-For': '203.0.113.9' })).body.error, 'remote_refused');
  const foreignHost = await new Promise((resolve, reject) => {
    const req = http.request(`${base}/v1/hands/executor/enroll`, {
      method: 'POST', headers: { Host: `rebound.example.test:${port}`, 'Content-Type': 'application/json', ...extension },
    }, (res) => { res.resume(); resolve(res.statusCode); });
    req.on('error', reject);
    req.end(JSON.stringify({ nonce: link }));
  });
  assert.equal(foreignHost, 403);
  // An Eyes pairing never accepts a Hands code, and a made-up code is refused.
  assert.equal((await api('POST', '/pair/redeem', undefined, { nonce: link }, extension)).status, 401);
  assert.equal((await viaLink('ab'.repeat(16))).body.error, 'link_expired');
  const linked = await viaLink(link);
  assert.equal(linked.status, 201, JSON.stringify(linked.body));
  assert.match(linked.body.token, /^fvh_[a-f0-9]{64}$/);
  assert.equal(linked.body.extension_id, extensionId);
  const linkedPolicy = JSON.parse(fs.readFileSync(path.join(dir, 'hands.json'), 'utf8'));
  assert.equal(linkedPolicy.enabled, true);
  assert.equal(linkedPolicy.pinnedExtensionId, extensionId);
  // Single use.
  const again = await viaLink(link);
  assert.equal(again.status, 401);
  assert.equal(again.body.error, 'link_expired');
  // The token it gave is an executor token and nothing more: no Eyes, no driver routes.
  assert.equal((await api('GET', '/health', linked.body.token)).status === 200, false);
  assert.equal((await api('POST', '/v1/hands/plans', linked.body.token, notePlan('r-link'))).status, 403);
  // A second Connect (another browser profile) replaces the first: its parked poll ends at once and it gets nothing new.
  const pollStarted = Date.now();
  const parkedPoll = api('GET', '/v1/hands/executor/poll?surface=browser&label=First', linked.body.token, undefined, extension);
  const first = async () => ((await api('GET', '/v1/hands/status', admin)).body.executors ?? [])
    .some((e) => e.label === 'First' && e.connected);
  await until(first, 'first browser listening');
  const relinked = await viaLink(await mintLink());
  assert.equal(relinked.status, 201, JSON.stringify(relinked.body));
  const ended = await parkedPoll;
  assert.equal(ended.status, 204);
  assert.ok(Date.now() - pollStarted < 10_000, 'the replaced poll ended before its park ran out');
  assert.equal(await first(), false);
  assert.equal((await api('GET', '/v1/hands/executor/poll?surface=browser&label=First', linked.body.token, undefined, extension)).status, 401);
  assert.equal((await api('POST', '/v1/hands/executor/leave', relinked.body.token, {}, extension)).status, 200);
  check('hands_link');

  // 14. Turned off: running plans stop and new ones are refused.
  writePolicy({ enabled: false });
  assert.equal((await api('POST', '/v1/hands/plans', tokens.run, notePlan('r-after'))).body.error, 'hands_off');
  assert.deepEqual(await handsTools(), []);
  stream.close();
  check('turned_off');
  console.log(JSON.stringify({ ok: true }));
} finally {
  loopback?.stop();
  mac?.stop();
}
