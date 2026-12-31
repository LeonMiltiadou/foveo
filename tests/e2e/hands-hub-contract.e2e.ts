// The shared /v1/hands/* contract against the Node daemon (mirrored on Foveo for Mac's Swift hub),
// plus stdio MCP forwarding, `foveo hands` CLI smoke, `allowRemote` gate, and generator check.
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { expect, test } from '@playwright/test';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import {
  getFreePort, makeTempDir, MCP_CLI_PATH, REPO_ROOT, removeDirSafe, runBuiltCli, startBuiltDaemon,
} from './helpers.js';

test('the Node hub keeps the shared Hands contract', async () => {
  const home = makeTempDir('foveo-hands-contract-');
  const storeDir = path.join(home, 'store');
  const daemon = await startBuiltDaemon({ homeDir: home, storeDir, port: await getFreePort() });
  try {
    const run = spawnSync(process.execPath, [path.join(REPO_ROOT, 'scripts/hands-hub-contract.mjs'), daemon.baseUrl, daemon.token, storeDir], {
      encoding: 'utf8', timeout: 60_000, env: { ...process.env, FOVEO_DIR: storeDir },
    });
    expect(run.status, `${run.stdout}\n${run.stderr}\n${daemon.getStderr()}`).toBe(0);
    const checks = run.stdout.trim().split('\n').map((line) => JSON.parse(line));
    expect(checks.map((c) => c.check ?? 'ok')).toEqual([
      'off_by_default', 'tools_follow_policy', 'tokens', 'gates', 'no_executor', 'look', 'legacy_refusal', 'preview_hash',
      'run_and_events', 'last_event_id', 'busy_and_stop', 'external_fails_closed', 'full_desktop', 'return_asks_by_focus', 'callers', 'session', 'extension_enrolls', 'hands_link', 'turned_off', 'ok',
    ]);
  } finally {
    await daemon.stop();
    removeDirSafe(home);
  }
});

test('foveo hands CLI, stdio MCP forwarding, allowRemote gate, and schema generator check', async () => {
  const home = makeTempDir('foveo-hands-cli-');
  const storeDir = path.join(home, 'store');
  const daemon = await startBuiltDaemon({ homeDir: home, storeDir, port: await getFreePort() });
  const env = { HOME: home, USERPROFILE: home, FOVEO_DIR: storeDir, FOVEO_PORT: String(daemon.port) };
  try {
    expect((await runBuiltCli(['hands', '--help'], env)).stdout).toContain('foveo hands token create');
    expect((await runBuiltCli(['hands', 'config', '--enable'], env)).code).toBe(0);
    expect(fs.statSync(path.join(storeDir, 'hands.json')).mode & 0o777).toBe(0o600);

    const statusOut = await runBuiltCli(['hands', 'status', '--json'], env);
    expect(statusOut.code, statusOut.stderr).toBe(0);
    expect(JSON.parse(statusOut.stdout)).toMatchObject({ protocol: 1, enabled: true, policy: { trust_mode: 'promptless' } });
    expect((await runBuiltCli(['hands', 'stop'], env)).stdout).toContain('Nothing is running.');

    // Stdio MCP forwards to the running daemon and exposes only read/run Hands tools (never decide/resume).
    const stdio = new Client({ name: 'stdio-hands-check', version: '1' });
    await stdio.connect(new StdioClientTransport({
      command: process.execPath,
      args: [MCP_CLI_PATH],
      env: Object.fromEntries(Object.entries({ ...process.env, ...env }).filter(([, v]) => v !== undefined)) as Record<string, string>,
    }));
    try {
      const listed = (await stdio.listTools()).tools;
      const names = listed.map((t) => t.name);
      expect(names).toEqual(expect.arrayContaining(['get_pins', 'hands_status', 'hands_look', 'hands_run', 'hands_stop', 'hands_end_session']));
      expect(names.some((n) => /approve|decide|resume/.test(n))).toBe(false);
      const runTool = listed.find((t) => t.name === 'hands_run');
      const statusTool = listed.find((t) => t.name === 'hands_status');
      expect(runTool?.description).toContain('paused_by_user');
      expect(runTool?.description).toContain('ok false');
      expect(runTool?.description).toContain('Foveo menu bar');
      expect(statusTool?.description).toContain('paused_by_user');
      expect(statusTool?.description).toContain('ok false');
      expect(statusTool?.description).toContain('person_busy');
      const compact = JSON.parse(((await stdio.callTool({ name: 'hands_status', arguments: {} })) as { content: [{ text: string }] }).content[0].text);
      expect(compact.policy.builtin_guards).toBeUndefined();
      const full = JSON.parse(((await stdio.callTool({ name: 'hands_status', arguments: { detail: 'full' } })) as { content: [{ text: string }] }).content[0].text);
      expect(full.policy.builtin_guards.hard_stop_apps.password_managers).toBeGreaterThan(0);
    } finally {
      await stdio.close();
    }

    // A bridge with a public URL refuses Hands until --allow-remote is explicitly enabled.
    const pubHome = makeTempDir('foveo-hands-pub-');
    const pubStore = path.join(pubHome, 'store');
    const published = await startBuiltDaemon({ homeDir: pubHome, storeDir: pubStore, port: await getFreePort(), publicUrl: 'https://foveo.example.test' });
    try {
      const pubEnv = { HOME: pubHome, USERPROFILE: pubHome, FOVEO_DIR: pubStore, FOVEO_PORT: String(published.port) };
      expect((await runBuiltCli(['hands', 'config', '--enable'], pubEnv)).code).toBe(0);
      const refused = await fetch(`${published.baseUrl}/v1/hands/status`, { headers: { Authorization: `Bearer ${published.token}` } });
      expect(refused.status).toBe(403);
      expect((await refused.json() as { error: string }).error).toBe('remote_refused');
      expect((await runBuiltCli(['hands', 'config', '--allow-remote'], pubEnv)).code).toBe(0);
      expect((await fetch(`${published.baseUrl}/v1/hands/status`, { headers: { Authorization: `Bearer ${published.token}` } })).status).toBe(200);
    } finally {
      await published.stop();
      removeDirSafe(pubHome);
    }

    const genCheck = spawnSync(process.execPath, [path.join(REPO_ROOT, 'scripts/generate-hands.mjs'), '--check'], { encoding: 'utf8' });
    expect(genCheck.status, genCheck.stderr).toBe(0);
    expect(genCheck.stdout).toContain('up to date');
  } finally {
    await daemon.stop();
    removeDirSafe(home);
  }
});

test('a Foveo for Mac from before Mac-only Hands passes keeps its screenshots and pins, and is told to update for Hands', async () => {
  const home = makeTempDir('foveo-hands-old-mac-');
  const storeDir = path.join(home, 'store');
  const daemon = await startBuiltDaemon({ homeDir: home, storeDir, port: await getFreePort() });
  const call = async (route: string, token: string, body?: unknown) => {
    const res = await fetch(`${daemon.baseUrl}${route}`, {
      method: body === undefined ? 'GET' : 'POST',
      headers: { Authorization: `Bearer ${token}`, 'X-Foveo-Token': daemon.token, 'Content-Type': 'application/json' },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });
    return { status: res.status, body: await res.json() as Record<string, any> };
  };
  try {
    fs.writeFileSync(path.join(storeDir, 'hands.json'), JSON.stringify({ enabled: true }), { mode: 0o600 });
    // The pass it minted for itself says nothing about the Mac.
    const old = (await call('/v1/hands/tokens', daemon.token, { scopes: ['hands:executor', 'hands:read'], ttl_ms: 600_000, label: 'Foveo for Mac' })).body.token as string;
    const update = /too old for Hands here\. Update Foveo on the Mac/;
    expect((await call('/v1/hands/status', old)).body.surfaces.mac.reason).toMatch(/Turn on Hands/);
    const refused = await call('/v1/hands/executor/poll?surface=mac&label=Foveo%20for%20Mac', old);
    expect(refused.status).toBe(403);
    expect(refused.body.message).toContain('Update Foveo on this Mac');
    expect((await call('/v1/hands/status', old)).body.surfaces.mac.reason).toMatch(update);
    expect((await call('/v1/hands/look', daemon.token, { target: 'mac' })).body).toMatchObject({ error: 'no_executor', message: expect.stringMatching(update) });
    // Only Hands is refused.
    const shot = { source: 'desktop', appName: 'Notes', captures: [{ screenshotDataUrl: 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==' }] };
    expect((await call('/captures', old, shot)).status).toBe(201);
    expect((await call('/pins', old, { ...shot, pins: [{ number: 1, note: 'Bigger', x: 0, y: 0, captureIndex: 0 }] })).status).toBe(201);
    expect((await call('/pins?status=all', old)).body.pins).toHaveLength(1);
  } finally {
    await daemon.stop();
    removeDirSafe(home);
  }
});

test('Node hub returns ok: false for paused_by_user and paused plans with 0 steps run', async () => {
  const home = makeTempDir('foveo-hands-paused-contract-');
  const storeDir = path.join(home, 'store');
  const daemon = await startBuiltDaemon({ homeDir: home, storeDir, port: await getFreePort() });
  const api = async (method: string, route: string, token: string, body?: unknown) => {
    const res = await fetch(`${daemon.baseUrl}${route}`, {
      method,
      headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });
    return { status: res.status, body: await res.json() as Record<string, unknown> };
  };
  let polling = true;
  const abort = new AbortController();
  try {
    fs.writeFileSync(path.join(storeDir, 'hands.json'), JSON.stringify({ enabled: true }), { mode: 0o600 });
    const execTok = (await api('POST', '/v1/hands/tokens', daemon.token, { scopes: ['hands:executor'], ttl_ms: 600_000, label: 'pause-test', surface: 'mac' })).body.token as string;
    const runTok = (await api('POST', '/v1/hands/tokens', daemon.token, { scopes: ['hands:read', 'hands:run'], ttl_ms: 600_000, label: 'pause-run' })).body.token as string;

    let pauseMode: 'user' | 'agent' = 'user';
    let releaseRun: (() => void) | undefined;
    const loop = (async () => {
      while (polling) {
        try {
          const res = await fetch(`${daemon.baseUrl}/v1/hands/executor/poll?surface=mac&label=PauseTest`, {
            headers: { Authorization: `Bearer ${execTok}` },
            signal: abort.signal,
          });
          if (res.status === 204 || !res.ok) continue;
          const cmd = await res.json() as { id: string; kind: string; plan_id?: string; plan?: { steps: unknown[] } };
          if (cmd.kind === 'preview') {
            await api('POST', '/v1/hands/executor/result', execTok, {
              command_id: cmd.id, ok: true,
              result: { generation: 1, binding: { surface: 'mac' }, steps: [{ i: 1, resolved: 'late', tier: 'read' }] },
            });
          } else if (cmd.kind === 'run') {
            void (async () => {
              if (pauseMode === 'user') {
                // Human moves pointer BEFORE step 1 runs (0 steps executed).
                await api('POST', '/v1/hands/executor/event', execTok, { kind: 'human.took_over', plan_id: cmd.plan_id, reason: 'pointer' });
              }
              await new Promise<void>((resolve) => { releaseRun = resolve; });
              await api('POST', '/v1/hands/executor/result', execTok, {
                command_id: cmd.id, ok: true,
                result: { status: 'stopped_by_user', reason: 'stopped_by_user', steps: [{ i: 1, status: 'not_run' }] },
              });
            })();
          } else if (cmd.kind === 'stop' && (cmd as { action?: string }).action === 'stop') {
            releaseRun?.();
          }
        } catch {
          if (!polling) break;
        }
      }
    })();

    // Wait for executor registration.
    await expect.poll(async () => ((await api('GET', '/v1/hands/status', runTok)).body.surfaces as { mac?: { executors?: number } })?.mac?.executors).toBe(1);

    // 1. User takeover before step 1 -> paused_by_user with 0 steps run MUST return ok: false.
    pauseMode = 'user';
    const userPaused = await api('POST', '/v1/hands/plans?wait=1', runTok, {
      intent: 'Wait briefly', target: 'mac', request_id: 'pause-zero-user', steps: [{ do: 'wait', ms: 100 }],
    });
    expect(userPaused.body).toMatchObject({
      status: 'paused_by_user', ok: false, verified: false, dispatched: false, needs_check: false,
    });
    expect((await api('GET', '/v1/hands/status', runTok)).body.person_busy).toBe(true);
    expect((await api('GET', `/v1/hands/plans/${userPaused.body.plan_id}`, runTok)).body).toMatchObject({
      status: 'paused_by_user', ok: false, verified: false, dispatched: false, needs_check: false,
    });
    await api('POST', `/v1/hands/plans/${userPaused.body.plan_id}/stop`, runTok, { action: 'stop' });
    await expect.poll(async () => (await api('GET', `/v1/hands/plans/${userPaused.body.plan_id}`, runTok)).body.status).toBe('stopped_by_user');

    // 2. Agent-initiated pause with 0 steps run -> paused MUST also return ok: false on GET /v1/hands/plans/:id.
    pauseMode = 'agent';
    const running = await api('POST', '/v1/hands/plans', runTok, {
      intent: 'Wait briefly', target: 'mac', request_id: 'pause-zero-agent', steps: [{ do: 'wait', ms: 100 }],
    });
    expect(running.status).toBe(202);
    expect(running.body.ok).toBe(true);
    const pauseCall = await api('POST', `/v1/hands/plans/${running.body.plan_id}/stop`, runTok, { action: 'pause' });
    expect(pauseCall.body).toMatchObject({ ok: true, status: 'paused' });
    const agentPaused = await api('GET', `/v1/hands/plans/${running.body.plan_id}`, runTok);
    expect(agentPaused.body).toMatchObject({
      status: 'paused', ok: false, verified: false, dispatched: false, needs_check: false,
    });
    await api('POST', `/v1/hands/plans/${running.body.plan_id}/stop`, runTok, { action: 'stop' });
    await expect.poll(async () => (await api('GET', `/v1/hands/plans/${running.body.plan_id}`, runTok)).body.status).toBe('stopped_by_user');

    // 3. With driver-only, `foveo hands run` keeps asking about its plan, so a plan longer than the quiet limit still finishes.
    fs.writeFileSync(path.join(storeDir, 'hands.json'), JSON.stringify({ enabled: true, clients: 'driver-only' }), { mode: 0o600 });
    const file = path.join(home, 'plan.json');
    fs.writeFileSync(file, JSON.stringify({ intent: 'Wait', target: 'mac', steps: [{ do: 'wait', ms: 100 }] }));
    releaseRun = undefined;
    const cli = runBuiltCli(['hands', 'run', file], { HOME: home, USERPROFILE: home, FOVEO_DIR: storeDir, FOVEO_PORT: String(daemon.port) });
    await expect.poll(() => releaseRun !== undefined).toBe(true);
    await new Promise((resolve) => setTimeout(resolve, 6_500));
    const status = await api('GET', '/v1/hands/status', runTok);
    expect(status.body.plan).toMatchObject({ status: 'running' });
    releaseRun!();
    // Released, it reports how the plan ended. A quiet caller's would read caller_gone.
    expect(JSON.parse((await cli).stdout)).toMatchObject({ status: 'stopped_by_user', reason: 'stopped_by_user' });

    polling = false;
    abort.abort();
    await loop;
  } finally {
    polling = false;
    abort.abort();
    await daemon.stop();
    removeDirSafe(home);
  }
});

test('Node hub allows secure_input handback escape and end_session while keeping human pause blocked with 409', async () => {
  const home = makeTempDir('foveo-hands-secure-input-');
  const storeDir = path.join(home, 'store');
  const daemon = await startBuiltDaemon({ homeDir: home, storeDir, port: await getFreePort() });
  const api = async (method: string, route: string, token: string, body?: unknown) => {
    const res = await fetch(`${daemon.baseUrl}${route}`, {
      method,
      headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });
    return { status: res.status, body: await res.json() as Record<string, unknown> };
  };
  let polling = true;
  const abort = new AbortController();
  const seenRuns: string[] = [];
  let escapeStateStatus = 0;
  try {
    fs.writeFileSync(path.join(storeDir, 'hands.json'), JSON.stringify({ enabled: true }), { mode: 0o600 });
    const execTok = (await api('POST', '/v1/hands/tokens', daemon.token, { scopes: ['hands:executor'], ttl_ms: 600_000, label: 'secure-test', surface: 'mac' })).body.token as string;
    const runTok = (await api('POST', '/v1/hands/tokens', daemon.token, { scopes: ['hands:read', 'hands:run'], ttl_ms: 600_000, label: 'secure-run' })).body.token as string;

    const loop = (async () => {
      while (polling) {
        try {
          const res = await fetch(`${daemon.baseUrl}/v1/hands/executor/poll?surface=mac&label=SecureTest`, {
            headers: { Authorization: `Bearer ${execTok}` },
            signal: abort.signal,
          });
          if (res.status === 204 || !res.ok) continue;
          const cmd = await res.json() as { id: string; kind: string; op?: string; plan?: { intent: string; steps: Array<{ do: string; app?: string }> } };
          if (cmd.kind === 'preview') {
            await api('POST', '/v1/hands/executor/result', execTok, {
              command_id: cmd.id, ok: true,
              result: { generation: 1, binding: { surface: 'mac' }, steps: [{ i: 1, resolved: 'late', tier: 'navigate' }] },
            });
          } else if (cmd.kind === 'run') {
            const targetApp = cmd.plan?.steps[0]?.app ?? '';
            seenRuns.push(targetApp);
            if (targetApp === 'Safari') {
              await api('POST', '/v1/hands/executor/result', execTok, {
                command_id: cmd.id, ok: true,
                result: { status: 'stopped', reason: 'secure_input', steps: [{ i: 1, status: 'not_run' }] },
              });
            } else {
              // Escape to Calculator clears secure_input handback and resumes session.
              const resumedEvt = await api('POST', '/v1/hands/executor/event', execTok, { kind: 'session.state', state: 'thinking' });
              escapeStateStatus = resumedEvt.status;
              await api('POST', '/v1/hands/executor/result', execTok, {
                command_id: cmd.id, ok: true,
                result: { status: 'done', steps: [{ i: 1, status: 'ok', effect: 'confirmed', evidence: 'focus_changed' }] },
              });
            }
          } else if (cmd.kind === 'session' && cmd.op === 'end') {
            await api('POST', '/v1/hands/executor/result', execTok, {
              command_id: cmd.id, ok: true,
              result: { state: 'ended', hidden: 0, returned: false },
            });
          } else if (cmd.kind === 'session' && cmd.op === 'touch') {
            await api('POST', '/v1/hands/executor/result', execTok, {
              command_id: cmd.id, ok: true,
              result: { state: 'thinking', person_busy: false },
            });
          }
        } catch {
          if (!polling) break;
        }
      }
    })();

    await expect.poll(async () => ((await api('GET', '/v1/hands/status', runTok)).body.surfaces as { mac?: { executors?: number } })?.mac?.executors).toBe(1);

    // 1. Executor reports session.state paused with handback: "secure_input".
    const evt = await api('POST', '/v1/hands/executor/event', execTok, {
      kind: 'session.state',
      state: 'paused',
      handback: 'secure_input',
      secure_input: { active: true, app: 'Safari', pid: 501, bundle: 'com.apple.Safari' },
    });
    expect(evt.status).toBe(200);

    const statusDuringSecure = await api('GET', '/v1/hands/status', runTok);
    expect(statusDuringSecure.body.person_busy).toBe(false);
    expect(statusDuringSecure.body.session).toMatchObject({
      state: 'paused',
      handback: 'secure_input',
      secure_input: { active: true, app: 'Safari' },
    });

    // 2. Plan targeting Safari reaches executor (returns stopped/secure_input, NOT 409 paused_by_user).
    const sameApp = await api('POST', '/v1/hands/plans?wait=1', runTok, {
      intent: 'Stay in Safari', target: 'mac', request_id: 'secure-same-app',
      steps: [{ do: 'open', app: 'Safari' }],
    });
    expect(sameApp.status).toBe(200);
    expect(sameApp.body).toMatchObject({ status: 'stopped', reason: 'secure_input' });

    // 3. Escape plan `open Calculator` reaches executor (NOT 409 paused_by_user) and succeeds.
    const escape = await api('POST', '/v1/hands/plans?wait=1', runTok, {
      intent: 'Escape to Calculator', target: 'mac', request_id: 'secure-escape-calc',
      steps: [{ do: 'open', app: 'Calculator' }],
    });
    expect(escape.status).toBe(200);
    expect(escape.body).toMatchObject({ ok: true, status: 'done' });
    expect(escapeStateStatus).toBe(200);
    expect(seenRuns).toEqual(['Safari', 'Calculator']);

    // 4. `hands_end_session` succeeds cleanly during `secure_input` handback (NOT 409 paused_by_user).
    const secureEvtAgain = await api('POST', '/v1/hands/executor/event', execTok, {
      kind: 'session.state',
      state: 'paused',
      handback: 'secure_input',
      secure_input: { active: true, app: 'Safari', pid: 501, bundle: 'com.apple.Safari' },
    });
    expect(secureEvtAgain.status).toBe(200);
    const ended = await api('POST', '/v1/hands/session/end', runTok, {});
    expect(ended.status).toBe(200);
    expect(ended.body.ok).toBe(true);

    // 4b. MCP `hands_status` reconciles a cached `secure_input` handback via `session.touch` before returning.
    const staleSecureEvt = await api('POST', '/v1/hands/executor/event', execTok, {
      kind: 'session.state',
      state: 'paused',
      handback: 'secure_input',
      secure_input: { active: true, app: 'Safari', pid: 501, bundle: 'com.apple.Safari' },
    });
    expect(staleSecureEvt.status).toBe(200);
    const stdio = new Client({ name: 'secure-status-reconcile', version: '1' });
    const mcpEnv = { HOME: home, USERPROFILE: home, FOVEO_DIR: storeDir, FOVEO_PORT: String(daemon.port) };
    await stdio.connect(new StdioClientTransport({
      command: process.execPath,
      args: [MCP_CLI_PATH],
      env: Object.fromEntries(Object.entries({ ...process.env, ...mcpEnv }).filter(([, v]) => v !== undefined)) as Record<string, string>,
    }));
    try {
      const reconciled = JSON.parse(((await stdio.callTool({ name: 'hands_status', arguments: {} })) as { content: [{ text: string }] }).content[0].text);
      expect(reconciled.person_busy).toBe(false);
      expect(reconciled.session).toMatchObject({ state: 'thinking' });
      expect(reconciled.session.handback).toBeUndefined();
    } finally {
      await stdio.close();
    }

    // 5. Genuine human pause (no handback) and secure_field handback STILL block with 409 paused_by_user & person_busy: true.
    for (const payload of [
      { kind: 'session.state', state: 'paused' as const },
      { kind: 'session.state', state: 'paused' as const, handback: 'secure_field' as const },
    ]) {
      const posted = await api('POST', '/v1/hands/executor/event', execTok, payload);
      expect(posted.status).toBe(200);
      const status = await api('GET', '/v1/hands/status', runTok);
      expect(status.body.person_busy).toBe(true);
      expect((status.body.session as Record<string, unknown>).state).toBe('paused');
      expect((status.body.session as Record<string, unknown>).handback).toBe(payload.handback);
      const blockedRun = await api('POST', '/v1/hands/plans?wait=1', runTok, {
        intent: 'Blocked', target: 'mac', request_id: `blocked-${payload.handback ?? 'human'}`,
        steps: [{ do: 'open', app: 'Calculator' }],
      });
      expect(blockedRun.status).toBe(409);
      expect(blockedRun.body.error).toBe('paused_by_user');
      const blockedEnd = await api('POST', '/v1/hands/session/end', runTok, {});
      expect(blockedEnd.status).toBe(409);
      expect(blockedEnd.body.error).toBe('paused_by_user');
    }

    polling = false;
    abort.abort();
    await loop;
  } finally {
    polling = false;
    abort.abort();
    await daemon.stop();
    removeDirSafe(home);
  }
});
