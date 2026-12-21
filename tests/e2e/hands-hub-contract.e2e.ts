// The shared /v1/hands/* contract against the Node daemon. Foveo for Mac's Swift hub runs the very same
// script (apps/mac Tests, HandsTests.swiftHubKeepsTheSharedHandsContract), so both hubs give the same answers.
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { expect, test } from '@playwright/test';
import { getFreePort, makeTempDir, REPO_ROOT, removeDirSafe, startBuiltDaemon } from './helpers.js';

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
