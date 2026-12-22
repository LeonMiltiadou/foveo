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
      'run_and_events', 'last_event_id', 'busy_and_stop', 'external_fails_closed', 'full_desktop', 'return_asks_by_focus', 'session', 'extension_enrolls', 'hands_link', 'turned_off', 'ok',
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
      const names = (await stdio.listTools()).tools.map((t) => t.name);
      expect(names).toEqual(expect.arrayContaining(['get_pins', 'hands_status', 'hands_look', 'hands_run', 'hands_stop', 'hands_end_session']));
      expect(names.some((n) => /approve|decide|resume/.test(n))).toBe(false);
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
