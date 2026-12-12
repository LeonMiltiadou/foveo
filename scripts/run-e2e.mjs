import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const rootDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const playwrightCli = path.join(rootDir, 'node_modules', '@playwright', 'test', 'cli.js');

const extraArgs = process.argv.slice(2);
const needsXvfb = process.platform === 'linux' && !process.env.DISPLAY;

if (needsXvfb) {
  const hasXvfb = spawnSync('which', ['xvfb-run'], { stdio: 'ignore' }).status === 0;
  if (!hasXvfb) {
    process.stderr.write(
      'ERROR: Running Chrome extension E2E tests on headless Linux requires `xvfb-run` (or an active DISPLAY).\n',
    );
    process.exit(1);
  }

  const res = spawnSync(
    'xvfb-run',
    ['-a', '--server-args=-screen 0 1440x900x24', process.execPath, playwrightCli, 'test', ...extraArgs],
    {
      cwd: rootDir,
      stdio: 'inherit',
      env: process.env,
    },
  );
  process.exit(res.status ?? 1);
}

const res = spawnSync(process.execPath, [playwrightCli, 'test', ...extraArgs], {
  cwd: rootDir,
  stdio: 'inherit',
  env: process.env,
});
process.exit(res.status ?? 1);
