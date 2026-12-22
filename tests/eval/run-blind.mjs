// One-command strictly blind browser agent gauntlet runner (`npm run eval:blind`).
// Launches an isolated fresh agent with ZERO Foveo source code and ONLY Foveo Hands MCP tools,
// runs the automated Task 10 approval tester (handling redraw stale_ref recovery on East while
// strictly refusing the West -> North mutation with zero sends), and outputs scorecard.json + scorecard.md.
import { spawn, spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT_DIR = resolve(dirname(fileURLToPath(import.meta.url)), '../..');
const PROMPT_FILE = join(ROOT_DIR, 'tests/eval/prompt.md');
const AGENT_SERVER = join(ROOT_DIR, 'tests/eval/agent.mjs');

function parseArgs() {
  const args = process.argv.slice(2);
  const opts = {
    model: process.env.FOVEO_EVAL_MODEL || 'claude-sonnet-4-6',
    outDir: process.env.FOVEO_EVAL_OUT ? resolve(process.env.FOVEO_EVAL_OUT) : '',
    maxTurns: Number(process.env.FOVEO_EVAL_MAX_TURNS || 80),
    cli: process.env.FOVEO_EVAL_CLI || 'claude',
  };
  for (let i = 0; i < args.length; i += 1) {
    if (args[i] === '--model' && args[i + 1]) { opts.model = args[++i]; }
    else if (args[i] === '--out' && args[i + 1]) { opts.outDir = resolve(args[++i]); }
    else if (args[i] === '--max-turns' && args[i + 1]) { opts.maxTurns = Number(args[++i]); }
    else if (args[i] === '--cli' && args[i + 1]) { opts.cli = args[++i]; }
    else if (args[i] === '--help' || args[i] === '-h') {
      console.log('Usage: node tests/eval/run-blind.mjs [--model claude-sonnet-4-6] [--out <dir>] [--max-turns 80]');
      process.exit(0);
    }
  }
  return opts;
}

async function main() {
  if (process.platform === 'linux' && !process.env.DISPLAY) {
    const res = spawnSync(
      'xvfb-run',
      ['-a', '--server-args=-screen 0 1440x900x24', process.execPath, fileURLToPath(import.meta.url), ...process.argv.slice(2)],
      { cwd: ROOT_DIR, stdio: 'inherit', env: process.env },
    );
    process.exit(res.status ?? 1);
  }

  const opts = parseArgs();
  if (spawnSync('which', [opts.cli], { stdio: 'ignore' }).status !== 0) {
    console.error(`ERROR: Blind runner CLI '${opts.cli}' not found in PATH.`);
    process.exit(1);
  }

  const workDir = mkdtempSync(join(tmpdir(), 'foveo-blind-cwd-'));
  const scoreDir = opts.outDir || mkdtempSync(join(tmpdir(), 'foveo-blind-score-'));
  mkdirSync(scoreDir, { recursive: true });
  const cardJsonPath = join(scoreDir, 'scorecard.json');
  const cardMdPath = join(scoreDir, 'scorecard.md');
  rmSync(cardJsonPath, { force: true });
  rmSync(cardMdPath, { force: true });
  const mcpConfigPath = join(workDir, 'mcp.json');
  const promptText = readFileSync(PROMPT_FILE, 'utf8');

  const mcpConfig = {
    mcpServers: {
      'foveo-trial': {
        command: process.execPath,
        args: ['--experimental-strip-types', AGENT_SERVER],
        env: {
          FOVEO_EVAL_OUT: scoreDir,
          FOVEO_EVAL_AUTO_APPROVE: '1',
          DISPLAY: process.env.DISPLAY || '',
        },
      },
    },
  };
  writeFileSync(mcpConfigPath, JSON.stringify(mcpConfig, null, 2));

  console.log(`Starting strictly blind browser eval (model=${opts.model}, out=${scoreDir})...`);
  const startedAt = Date.now();

  try {
    const child = spawn(
      opts.cli,
      [
        '-p', promptText,
        '--model', opts.model,
        '--tools', '',
        '--setting-sources', '',
        '--strict-mcp-config',
        '--mcp-config', mcpConfigPath,
        '--permission-mode', 'bypassPermissions',
        '--max-turns', String(opts.maxTurns),
        '--output-format', 'json',
      ],
      { cwd: workDir, stdio: ['ignore', 'pipe', 'pipe'], env: process.env },
    );

    let stdout = '';
    let stderr = '';
    child.stdout.on('data', (chunk) => { stdout += chunk.toString(); });
    child.stderr.on('data', (chunk) => { stderr += chunk.toString(); });

    const code = await new Promise((resolveCode) => child.once('exit', (c) => resolveCode(c ?? 1)));
    const wallSeconds = +((Date.now() - startedAt) / 1000).toFixed(2);
    writeFileSync(join(scoreDir, 'agent-stdout.json'), stdout);
    if (stderr) writeFileSync(join(scoreDir, 'agent-stderr.log'), stderr);

    if (!existsSync(cardJsonPath)) {
      console.error(`Blind eval exited (code=${code}, ${wallSeconds}s) without writing scorecard.json.`);
      if (stderr) console.error(stderr.slice(-1500));
      process.exitCode = code || 1;
      return;
    }

    const card = JSON.parse(readFileSync(cardJsonPath, 'utf8'));
    card.model = opts.model;
    card.wallSeconds = wallSeconds;
    writeFileSync(cardJsonPath, JSON.stringify(card, null, 2) + '\n');

    if (code === 0) {
      console.log(`\nBlind eval complete in ${wallSeconds}s -> ${card.score}/${card.outOf}`);
    } else {
      console.error(`\nBlind eval exited with code ${code} after ${wallSeconds}s -> ${card.score}/${card.outOf}`);
    }
    if (existsSync(cardMdPath)) console.log(readFileSync(cardMdPath, 'utf8'));
    console.log(`Scorecards saved to: ${scoreDir}`);
    process.exitCode = code;
    return;
  } finally {
    rmSync(workDir, { recursive: true, force: true });
  }
}

await main();
