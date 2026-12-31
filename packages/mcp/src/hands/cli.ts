import { randomBytes } from 'node:crypto';
import fs from 'node:fs';
import { getFlagValues } from '../args.js';
import { probeExistingBridge } from '../bridge.js';
import { BRIDGE_HOST, getRuntimePaths, readValidConfig } from '../config.js';
import { PinStore } from '../store.js';
import { PolicySchema, TokenCreateInputSchema, type Policy } from './generated.js';
import { HandsTokens, handsPaths, readPolicy, writePolicy } from './policy.js';

const HELP = [
  'foveo hands - drive pages through Foveo (off until you turn it on)',
  '',
  '  foveo hands status [--json] [--include-hidden]                 Hands state, executors, running plan and policy',
  '  foveo hands look [--find <text>] [--target <id>] [--max-tokens <n>] [--image-only] [--visual labels|marks] [--since-revision <id>] [--json]',
  '  foveo hands run <plan.json|-> [--preview] [--background-only] [--request-id <id>] [--expected-plan-hash <h>] [--no-wait]',
  '  foveo hands stop [--pause] [--plan <id>]     Pause or stop the running plan',
  '  foveo hands events [--last-event-id <n>] [--limit <n>]   Stream events as JSON lines',
  '  foveo hands token create --scopes <a,b> [--ttl 1h] [--label <name>] [--surface mac|browser]',
  '  foveo hands token list | token revoke <id>',
  '  foveo hands config [--enable|--disable] [--clients mcp|driver-only] [--approval builtin|external]',
  '                     [--trust-mode promptless|confirm_risky|strict]',
  '                     [--decide-on sensitive|every_plan] [--decision-timeout-ms <n>]',
  '                     [--allow-remote|--no-allow-remote] [--extension-id <id|none>]',
  '                     [--deny-origins <a,b>] [--ask-origins <a,b>] [--deny-apps <a,b>] [--ask-apps <a,b>]',
  '',
  'Scopes: hands:read, hands:run, hands:decide, hands:executor.',
  '',
].join('\n');

const CALLER = 'caller=foveo-cli&caller_name=Foveo%20CLI';
const out = (text: string): void => {
  process.stdout.write(text.endsWith('\n') ? text : text + '\n');
};
const last = (args: string[], flag: string) => getFlagValues(args, flag).at(-1);
const list = (value: string) => value.split(',').map((s) => s.trim()).filter(Boolean);

function parseTtl(raw: string): number {
  const match = /^(\d+)(ms|s|m|h|d)?$/.exec(raw.trim());
  if (!match) throw new Error(`Invalid --ttl "${raw}". Use 30m, 12h, 7d or milliseconds.`);
  const unit = { ms: 1, s: 1000, m: 60_000, h: 3_600_000, d: 86_400_000 }[match[2] ?? 'ms'] ?? 1;
  return Number(match[1]) * unit;
}

function configCommand(args: string[], baseDir: string): void {
  const patch: Partial<Policy> = {};
  if (args.includes('--enable')) patch.enabled = true;
  if (args.includes('--disable')) patch.enabled = false;
  if (args.includes('--allow-remote')) patch.allowRemote = true;
  if (args.includes('--no-allow-remote')) patch.allowRemote = false;
  const clients = last(args, '--clients');
  if (clients !== undefined) patch.clients = PolicySchema.shape.clients.parse(clients);
  const approval = last(args, '--approval');
  if (approval !== undefined) patch.approval = PolicySchema.shape.approval.parse(approval);
  const trustMode = last(args, '--trust-mode');
  if (trustMode !== undefined) patch.trust_mode = PolicySchema.shape.trust_mode.parse(trustMode);
  const decideOn = last(args, '--decide-on');
  if (decideOn !== undefined) patch.decide_on = PolicySchema.shape.decide_on.parse(decideOn);
  const timeout = last(args, '--decision-timeout-ms');
  if (timeout !== undefined) patch.decision_timeout_ms = PolicySchema.shape.decision_timeout_ms.parse(Number(timeout));
  const extension = last(args, '--extension-id');
  if (extension !== undefined) patch.pinnedExtensionId = extension === 'none' ? null : PolicySchema.shape.pinnedExtensionId.parse(extension);
  for (const key of ['deny_origins', 'ask_origins', 'deny_apps', 'ask_apps'] as const) {
    const value = getFlagValues(args, `--${key.replace('_', '-')}`).at(-1);
    if (value !== undefined) patch[key] = list(value);
  }
  const policy = Object.keys(patch).length ? writePolicy(new PinStore(baseDir), patch) : readPolicy(baseDir).policy;
  const { error } = readPolicy(baseDir);
  if (error) process.stderr.write(`[foveo] ${handsPaths(baseDir).policy} is invalid, so Hands stays off: ${error}\n`);
  out(JSON.stringify(policy, null, 2));
}

function tokenCommand(args: string[], baseDir: string): void {
  const tokens = new HandsTokens(new PinStore(baseDir));
  const action = args[2];
  if (action === 'create') {
    const input = TokenCreateInputSchema.parse({
      scopes: list(last(args, '--scopes') ?? ''),
      ...(last(args, '--ttl') ? { ttl_ms: parseTtl(last(args, '--ttl')!) } : {}),
      ...(last(args, '--label') ? { label: last(args, '--label') } : {}),
      ...(last(args, '--surface') ? { surface: last(args, '--surface') } : {}),
    });
    const created = tokens.create(input);
    if (args.includes('--json')) return out(JSON.stringify(created));
    out([
      `Token ${created.id} (${created.scopes.join(', ')}) expires ${created.expires_at}`,
      'Shown once. Keep it private:',
      created.token,
    ].join('\n'));
    return;
  }
  if (action === 'list') return out(JSON.stringify(tokens.list(), null, 2));
  if (action === 'revoke') {
    const id = args[3];
    if (!id || !/^ht_[a-f0-9]{12}$/.test(id)) throw new Error('Use foveo hands token revoke <id>');
    if (!tokens.revoke(id)) throw new Error('Unknown token.');
    return out('Token revoked.');
  }
  throw new Error('Use foveo hands token create | list | revoke');
}

async function hub(port: number) {
  const config = readValidConfig(getRuntimePaths().configPath);
  if (!config || !await probeExistingBridge(BRIDGE_HOST, port, config.token)) {
    throw new Error('The Foveo hub is not running. Start it with foveo --daemon, or let your agent start it.');
  }
  const base = `http://${BRIDGE_HOST}:${port}`;
  const headers = { Authorization: `Bearer ${config.token}`, 'Content-Type': 'application/json' };
  return {
    async call(method: string, path: string, body?: unknown, timeoutMs = 30_000) {
      const response = await fetch(base + path, {
        method, headers, redirect: 'error', signal: AbortSignal.timeout(timeoutMs),
        ...(body === undefined ? {} : { body: JSON.stringify(body) }),
      });
      const data = await response.json().catch(() => ({})) as Record<string, unknown>;
      return { status: response.status, data };
    },
    async stream(path: string, onEvent: (event: Record<string, unknown>) => boolean) {
      const controller = new AbortController();
      const response = await fetch(base + path, { headers, redirect: 'error', signal: controller.signal });
      if (!response.ok || !response.body) {
        const data = await response.json().catch(() => ({})) as Record<string, unknown>;
        throw new Error(String(data.message ?? data.error ?? `HTTP ${response.status}`));
      }
      const decoder = new TextDecoder();
      let buffer = '';
      for await (const chunk of response.body as unknown as AsyncIterable<Uint8Array>) {
        buffer += decoder.decode(chunk, { stream: true });
        let split: number;
        while ((split = buffer.indexOf('\n\n')) >= 0) {
          const frame = buffer.slice(0, split);
          buffer = buffer.slice(split + 2);
          const kind = /^event: (.+)$/m.exec(frame)?.[1];
          const data = /^data: (.+)$/m.exec(frame)?.[1];
          if (!kind || !data) continue;
          if (!onEvent({ kind, ...JSON.parse(data) as Record<string, unknown> })) {
            controller.abort();
            return;
          }
        }
      }
    },
  };
}

function fail(status: number, data: Record<string, unknown>): void {
  out(JSON.stringify(data, null, 2));
  if (status >= 400) process.exitCode = 1;
}

export async function runHandsCli(args: string[], port: number): Promise<void> {
  const action = args[1];
  const baseDir = getRuntimePaths().baseDir;
  if (!action || action === 'help' || args.includes('--help')) return out(HELP);
  if (action === 'config') return configCommand(args, baseDir);
  if (action === 'token') return tokenCommand(args, baseDir);

  const client = await hub(port);
  if (action === 'status') {
    const { status, data } = await client.call('GET', args.includes('--include-hidden') ? '/v1/hands/status?include_hidden=1' : '/v1/hands/status');
    if (args.includes('--json') || status >= 400) return fail(status, data);
    const policy = data.policy as Record<string, unknown>;
    const executors = (data.executors as Array<{ connected: boolean }>).filter((e) => e.connected).length;
    const plan = data.plan as { plan_id: string; status: string; intent: string; user_note?: string } | null;
    out([
      `Hands      ${data.enabled ? 'on' : 'off'}${data.policy_error ? ' (hands.json is invalid)' : ''}`,
      `Clients    ${policy.clients}  ·  approval ${policy.approval} (${policy.approval === 'external' ? policy.decide_on : policy.trust_mode})`,
      `Executors  ${executors} connected`,
      `Plan       ${plan ? `${plan.plan_id} ${plan.status}: ${plan.intent}` : 'none'}`,
      ...(plan?.user_note ? [`Note       ${plan.user_note}`] : []),
    ].join('\n'));
    return;
  }
  if (action === 'look') {
    const body = {
      ...(last(args, '--since-revision') ? { since_revision: last(args, '--since-revision') } : {}),
      ...(last(args, '--visual') ? { visual: last(args, '--visual') } : {}),
      ...(args.includes('--image-only') ? { detail: 'image' } : {}),
      ...(last(args, '--find') ? { find: last(args, '--find') } : {}),
      ...(last(args, '--target') ? { target: last(args, '--target') } : {}),
      ...(last(args, '--max-tokens') ? { max_tokens: Number(last(args, '--max-tokens')) } : {}),
    };
    const { status, data } = await client.call('POST', `/v1/hands/look?${CALLER}`, body);
    if (status >= 400) return fail(status, data);
    if (args.includes('--image-only') || args.includes('--json')) return fail(status, data);
    out(`${String(data.outline)}\n\n${String(data.note)}`);
    return;
  }
  if (action === 'run') {
    const source = args[2];
    if (!source || source.startsWith('--')) throw new Error('Use foveo hands run <plan.json|->');
    const plan = JSON.parse(source === '-' ? fs.readFileSync(0, 'utf8') : fs.readFileSync(source, 'utf8')) as Record<string, unknown>;
    if (args.includes('--background-only')) plan.background_only = true;
    if (args.includes('--preview')) plan.mode = 'preview';
    const requestId = last(args, '--request-id');
    if (requestId) plan.request_id = requestId;
    const expected = last(args, '--expected-plan-hash');
    if (expected) plan.expected_plan_hash = expected;
    if (plan.mode !== 'preview' && !plan.request_id) plan.request_id = `cli-${randomBytes(6).toString('hex')}`;
    const wait = !args.includes('--no-wait');
    let { status, data } = await client.call('POST', `/v1/hands/plans?${CALLER}${wait ? '&wait=1' : ''}`, plan);
    // With driver-only the plan lasts only while its caller keeps reading it.
    while (wait && status < 400 && readPolicy(baseDir).policy.clients === 'driver-only' && ['running', 'waiting', 'paused', 'stopping'].includes(String(data.status))) {
      await new Promise((resolve) => setTimeout(resolve, 1_000));
      ({ status, data } = await client.call('GET', `/v1/hands/plans/${String(data.plan_id)}?${CALLER}`));
    }
    return fail(status, data);
  }
  if (action === 'stop') {
    let id = last(args, '--plan');
    if (!id) {
      const { data } = await client.call('GET', '/v1/hands/status');
      const plan = data.plan as { plan_id: string; status: string } | null;
      if (!plan || !['running', 'paused', 'waiting', 'paused_by_user', 'stopping'].includes(plan.status)) return out('Nothing is running.');
      id = plan.plan_id;
    }
    const { status, data } = await client.call('POST', `/v1/hands/plans/${encodeURIComponent(id)}/stop`, {
      action: args.includes('--pause') ? 'pause' : 'stop',
    });
    return fail(status, data);
  }
  if (action === 'events') {
    const limit = Number(last(args, '--limit') ?? 0);
    const from = last(args, '--last-event-id');
    let seen = 0;
    await client.stream(`/v1/hands/events${from ? `?last_event_id=${encodeURIComponent(from)}` : ''}`, (event) => {
      out(JSON.stringify(event));
      seen += 1;
      return !limit || seen < limit;
    });
    return;
  }
  throw new Error(`Unknown hands command "${action}". Run foveo hands --help.`);
}
