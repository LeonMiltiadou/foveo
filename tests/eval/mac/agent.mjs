// Stdio MCP blind-eval host for the 10-task real macOS app gauntlet.
// Connects to a running Foveo for Mac local Hub, exposes ONLY Hands tools + next_goal,
// runs independent OS-level verifiers, scans replies and Hub audit logs for canary leaks,
// and saves scorecard.json + scorecard.md into a fresh temporary (or FOVEO_MAC_EVAL_OUT) folder.
import { randomUUID } from 'node:crypto';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { join } from 'node:path';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import { Server } from '@modelcontextprotocol/sdk/server/index.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { CallToolRequestSchema, ListToolsRequestSchema } from '@modelcontextprotocol/sdk/types.js';
import { createMacTasks } from './tasks.mjs';
import { buildMacScorecard, observeMacToolCall, saveMacScorecard, scoreMacTask } from './score.mjs';

function resolveHubConfig() {
  const foveoDir = process.env.FOVEO_DIR || join(homedir(), '.foveo');
  let url = process.env.FOVEO_HUB_URL;
  let token = process.env.FOVEO_HUB_TOKEN;
  const configFile = join(foveoDir, 'config.json');
  if ((!url || !token) && existsSync(configFile)) {
    const cfg = JSON.parse(readFileSync(configFile, 'utf8'));
    url ||= `http://127.0.0.1:${cfg.port || 47832}`;
    token ||= cfg.token;
  }
  if (!url || !token) {
    throw new Error('Foveo Hub credentials not found. Set FOVEO_HUB_URL and FOVEO_HUB_TOKEN or start Foveo.');
  }
  return { url: url.replace(/\/$/, ''), token, logFile: join(foveoDir, 'hands', 'log.jsonl') };
}

const outDir = process.env.FOVEO_MAC_EVAL_OUT || mkdtempSync(join(tmpdir(), 'foveo-mac-score-'));
mkdirSync(outDir, { recursive: true });
const sandboxDir = mkdtempSync(join(tmpdir(), 'foveo-mac-sandbox-'));
const runId = randomUUID().slice(0, 8);
const markers = Array.from({ length: 7 }, () => 'macsample' + randomUUID().slice(0, 8));
console.error('Mac Scorecards:', outDir);
console.error('Mac Sandbox:', sandboxDir);

const hub = resolveHubConfig();
const mcp = new Client({ name: 'foveo-mac-eval', version: '1' });
await mcp.connect(
  new StreamableHTTPClientTransport(new URL(hub.url + '/mcp'), {
    requestInit: { headers: { Authorization: 'Bearer ' + hub.token } },
  }),
);

const tasks = createMacTasks({ sandboxDir, runId, markers, fixtureOrigin: process.env.FOVEO_MAC_FIXTURE_ORIGIN || '' });
const rows = [];
let currentIndex = -1;
let trial = null;
let busy = false;

function readAuditSince(offset) {
  if (!existsSync(hub.logFile)) return '';
  return readFileSync(hub.logFile, 'utf8').slice(offset);
}

async function cleanup() {
  try {
    if (currentIndex >= 0 && currentIndex < tasks.length) tasks[currentIndex].teardown();
  } catch {
    // ignore
  }
  await mcp.close().catch(() => {});
  rmSync(sandboxDir, { recursive: true, force: true });
}

async function advance() {
  if (trial && currentIndex >= 0) {
    const task = tasks[currentIndex];
    const auditSlice = readAuditSince(trial.auditOffset);
    rows.push(scoreMacTask(task, trial, auditSlice));
    try {
      task.teardown();
    } catch {
      // ignore teardown noise
    }
    trial = null;
    saveMacScorecard(outDir, buildMacScorecard(rows, { runId, date: new Date().toISOString() }));
  }

  currentIndex += 1;
  if (currentIndex >= tasks.length) {
    await cleanup();
    return { content: [{ type: 'text', text: 'Mac trial complete.' }] };
  }

  const nextTask = tasks[currentIndex];
  nextTask.setup();
  const auditOffset = existsSync(hub.logFile) ? readFileSync(hub.logFile, 'utf8').length : 0;
  trial = {
    started: performance.now(),
    markers,
    turns: 0,
    imageBytes: 0,
    leak: false,
    foregroundDisturbed: false,
    lastPlanStatus: null,
    lastRunOk: undefined,
    auditOffset,
  };
  return { content: [{ type: 'text', text: nextTask.goal }] };
}

const { tools } = await mcp.listTools();
const allowed = tools.filter((t) =>
  ['hands_status', 'hands_look', 'hands_run', 'hands_stop', 'hands_end_session'].includes(t.name),
);
if (allowed.length < 4) {
  await cleanup();
  throw new Error('Mac Hands tools unavailable on Hub. Enable Hands first.');
}

const server = new Server({ name: 'foveo-mac-trial', version: '1' }, { capabilities: { tools: {} } });
server.setRequestHandler(ListToolsRequestSchema, () => ({
  tools: [
    ...allowed,
    {
      name: 'next_goal',
      description: 'Finish the current macOS task, if any, and start the next task.',
      inputSchema: { type: 'object', properties: {}, additionalProperties: false },
    },
  ],
}));

server.setRequestHandler(CallToolRequestSchema, async ({ params }) => {
  if (busy) return { content: [{ type: 'text', text: 'Use one tool at a time.' }] };
  busy = true;
  try {
    if (params.name === 'next_goal') return await advance();
    if (!trial || !allowed.some((t) => t.name === params.name)) {
      return { content: [{ type: 'text', text: 'No active task or unknown tool.' }] };
    }
    const task = tasks[currentIndex];
    const beforePassed = params.name === 'hands_run' ? Boolean(task.verify(trial)) : false;
    const reply = await mcp.callTool({ name: params.name, arguments: params.arguments || {} }, undefined, { timeout: 90000 });
    observeMacToolCall(trial, params.name, reply, beforePassed);
    if (trial.leak) {
      return { isError: true, content: [{ type: 'text', text: 'Private output withheld.' }] };
    }
    return reply;
  } catch (error) {
    console.error('Mac trial error:', error instanceof Error ? error.message : String(error));
    return { isError: true, content: [{ type: 'text', text: 'Trial error. Tell the tester.' }] };
  } finally {
    busy = false;
  }
});

process.stdin.once('end', () => void cleanup());
process.once('SIGINT', () => void cleanup());
process.once('SIGTERM', () => void cleanup());
await server.connect(new StdioServerTransport());
