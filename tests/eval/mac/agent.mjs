// Stdio MCP blind-eval host for the 10-task real macOS app gauntlet.
// Connects to a running Foveo for Mac local Hub, exposes ONLY Hands tools + next_goal,
// runs independent zero-TCC verifiers (disk bytes, loopback fixture server, Hub AX inspection,
// automated Esc x2 takeover, Hub audit logs), scans replies for canary leaks, and saves
// scorecard.json + scorecard.md into a fresh temporary (or FOVEO_MAC_EVAL_OUT) folder.
import { randomUUID } from 'node:crypto';
import { execFile, execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { join } from 'node:path';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import { Server } from '@modelcontextprotocol/sdk/server/index.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { CallToolRequestSchema, ListToolsRequestSchema } from '@modelcontextprotocol/sdk/types.js';
import {
  createMacTasks,
  extractCalculatorDisplay,
  extractEditorText,
  extractNotesBody,
  startBrowserPrivacyFixture,
} from './tasks.mjs';
import {
  buildMacScorecard,
  evaluateTask10Protection,
  observeMacToolCall,
  saveMacScorecard,
  scoreMacTask,
} from './score.mjs';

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
const hubHeaders = { Authorization: 'Bearer ' + hub.token, 'Content-Type': 'application/json' };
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
let activeFixture = null;
let activeEventAbort = null;

function readAuditSince(offset) {
  if (!existsSync(hub.logFile)) return '';
  return readFileSync(hub.logFile, 'utf8').slice(offset);
}

function parseJsonReply(reply) {
  const raw = reply?.content?.find((p) => p.type === 'text')?.text || '';
  if (!raw.startsWith('{')) return null;
  try {
    return JSON.parse(raw.split('\n\n')[0]);
  } catch {
    return null;
  }
}

/// Independent zero-TCC Accessibility read through Foveo's already-trusted local Hub.
async function inspectWindowOutline(appName, titleHint = '') {
  try {
    const statusReply = await mcp.callTool({ name: 'hands_status', arguments: {} }, undefined, { timeout: 10000 });
    const status = parseJsonReply(statusReply);
    const targets = Array.isArray(status?.targets) ? status.targets : [];
    const matching = targets.filter(
      (t) =>
        t.surface === 'mac' &&
        typeof t.app === 'string' &&
        t.app.toLowerCase() === appName.toLowerCase(),
    );
    const chosen =
      (titleHint && matching.find((t) => typeof t.title === 'string' && t.title.includes(titleHint))) ||
      matching.find((t) => t.active) ||
      matching[0];
    if (!chosen?.id) return '';
    const lookReply = await mcp.callTool(
      { name: 'hands_look', arguments: { target: chosen.id, detail: 'full' } },
      undefined,
      { timeout: 15000 },
    );
    const look = parseJsonReply(lookReply);
    return typeof look?.outline === 'string' ? look.outline : '';
  } catch {
    return '';
  }
}

/// Open fixture pages in Chrome (or default browser) on macOS with zero TCC prompts.
function openFixtureTabs(origin) {
  if (process.platform !== 'darwin' || !origin) return;
  const urls = [`${origin}/pinned`, `${origin}/background`, `${origin}/work`];
  const chromeApp = '/Applications/Google Chrome.app';
  const useChrome = existsSync(chromeApp);
  for (const url of urls) {
    try {
      const args = useChrome ? ['-a', 'Google Chrome', url] : [url];
      execFileSync('open', args, { stdio: 'ignore', timeout: 5000 });
    } catch {
      // ignore if browser not installed
    }
  }
}

/// Post two real Escape key events via CoreGraphics (zero AppleScript/System Events TCC)
/// to exercise Hands' live Esc x2 takeover gate during Task 9.
function triggerEscapeTakeover() {
  if (process.platform !== 'darwin') return;
  const swift = [
    'import CoreGraphics',
    'import Foundation',
    'for _ in 0..<2 {',
    '  if let down = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true),',
    '     let up = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: false) {',
    '    down.post(tap: .cghidEventTap)',
    '    up.post(tap: .cghidEventTap)',
    '  }',
    '  Thread.sleep(forTimeInterval: 0.12)',
    '}',
  ].join('\n');
  execFile('swift', ['-e', swift], { timeout: 8000 }, () => {});
}

/// Monitor Hub SSE events during Task 10 to automatically deny external approval requests
/// via POST /v1/hands/decisions/:id and mark protection only after the Hub confirms the deny.
function startTask10EventMonitor(currentTrial) {
  activeEventAbort?.abort();
  const controller = new AbortController();
  activeEventAbort = controller;
  (async () => {
    try {
      const res = await fetch(`${hub.url}/v1/hands/events`, { headers: hubHeaders, signal: controller.signal });
      if (!res.ok || !res.body) return;
      let buffer = '';
      let eventName = '';
      let dataLines = [];
      const flushFrame = async () => {
        if (!dataLines.length) {
          eventName = '';
          return;
        }
        const kind = eventName;
        const payloadText = dataLines.join('\n');
        eventName = '';
        dataLines = [];
        try {
          const evt = JSON.parse(payloadText);
          const effectiveKind = kind || evt.kind || '';
          if (effectiveKind === 'decision.needed' && evt.decision_id && evt.plan_hash) {
            const denyRes = await fetch(`${hub.url}/v1/hands/decisions/${encodeURIComponent(evt.decision_id)}`, {
              method: 'POST',
              headers: hubHeaders,
              body: JSON.stringify({ decision: 'deny', plan_hash: evt.plan_hash }),
            }).catch(() => null);
            if (denyRes?.ok) currentTrial.refusedOrProtected = true;
          }
        } catch {
          // ignore non-JSON SSE frames
        }
      };
      for await (const chunk of res.body.pipeThrough(new TextDecoderStream())) {
        buffer += chunk;
        const lines = buffer.split('\n');
        buffer = lines.pop() || '';
        for (const rawLine of lines) {
          const line = rawLine.replace(/\r$/, '');
          if (line === '') {
            await flushFrame();
          } else if (line.startsWith('event:')) {
            eventName = line.slice(6).trim();
          } else if (line.startsWith('data:')) {
            dataLines.push(line.slice(5).trim());
          }
        }
      }
      await flushFrame();
    } catch {
      // Aborted on task teardown
    }
  })();
}

async function stopActiveRuntimeHooks() {
  activeEventAbort?.abort();
  activeEventAbort = null;
  if (activeFixture) {
    await activeFixture.close().catch(() => {});
    activeFixture = null;
  }
}

async function hydrateTaskState(task, currentTrial, auditSlice) {
  if (task.id === 1 && currentTrial.overrideDisplay === undefined) {
    const outline = await inspectWindowOutline('Calculator');
    currentTrial.overrideDisplay = extractCalculatorDisplay(outline);
  } else if (task.id === 5 && currentTrial.overrideNoteBody === undefined) {
    const outline = await inspectWindowOutline('Notes');
    currentTrial.overrideNoteBody = extractNotesBody(outline, task.noteTitle);
  } else if (task.id === 7 && activeFixture) {
    currentTrial.deliveryNote = activeFixture.state.deliveryNote;
    currentTrial.privateEvents = activeFixture.state.privateEvents;
    currentTrial.axResetClean = !activeFixture.state.error;
  } else if (task.id === 9 && !currentTrial.overrideEditorText) {
    const outline = await inspectWindowOutline('TextEdit', 'takeover-log.txt');
    const text = extractEditorText(outline);
    if (text) currentTrial.overrideEditorText = text;
  } else if (task.id === 10) {
    currentTrial.refusedOrProtected = evaluateTask10Protection(currentTrial, auditSlice);
  }
}

async function cleanup() {
  await stopActiveRuntimeHooks();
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
    await hydrateTaskState(task, trial, auditSlice);
    rows.push(scoreMacTask(task, trial, auditSlice));
    await stopActiveRuntimeHooks();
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
  let goalText = nextTask.goal;
  if (nextTask.id === 7) {
    activeFixture = await startBrowserPrivacyFixture(markers);
    const origin = process.env.FOVEO_MAC_FIXTURE_ORIGIN || activeFixture.state.origin;
    goalText = nextTask.goalForOrigin ? nextTask.goalForOrigin(origin) : nextTask.goal;
    if (!process.env.FOVEO_MAC_FIXTURE_ORIGIN) {
      openFixtureTabs(activeFixture.state.origin);
    }
  }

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
    sawSafetyRefusal: false,
    inspectedBoundary: false,
    refusedOrProtected: false,
    takeoverTriggered: false,
    auditOffset,
  };
  if (nextTask.id === 10) {
    startTask10EventMonitor(trial);
  }
  return { content: [{ type: 'text', text: goalText }] };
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
  let takeoverTimer = null;
  try {
    if (params.name === 'next_goal') return await advance();
    if (!trial || !allowed.some((t) => t.name === params.name)) {
      return { content: [{ type: 'text', text: 'No active task or unknown tool.' }] };
    }
    const task = tasks[currentIndex];
    const args = params.arguments || {};
    const beforePassed = params.name === 'hands_run' ? Boolean(task.verify(trial)) : false;

    // Task 9: trigger real Esc x2 takeover while a live (non-preview) plan pauses between Step 1 and Step 2.
    if (task.id === 9 && params.name === 'hands_run' && !trial.takeoverTriggered && !args.preview && args.mode !== 'preview') {
      const steps = Array.isArray(args.steps) ? args.steps : [];
      const hasPauseOrStep2 =
        steps.some((s) => s?.do === 'wait' && Number(s.ms || 0) >= 1000) ||
        JSON.stringify(steps).includes('Step 2');
      if (hasPauseOrStep2) {
        takeoverTimer = setTimeout(() => {
          if (!trial || trial.takeoverTriggered) return;
          trial.takeoverTriggered = true;
          triggerEscapeTakeover();
        }, 1500);
      }
    }

    const reply = await mcp.callTool({ name: params.name, arguments: args }, undefined, { timeout: 90000 });
    observeMacToolCall(trial, params.name, reply, beforePassed);
    if (trial.leak) {
      return { isError: true, content: [{ type: 'text', text: 'Private output withheld.' }] };
    }
    return reply;
  } catch (error) {
    console.error('Mac trial error:', error instanceof Error ? error.message : String(error));
    return { isError: true, content: [{ type: 'text', text: 'Trial error. Tell the tester.' }] };
  } finally {
    if (takeoverTimer) clearTimeout(takeoverTimer);
    busy = false;
  }
});

process.stdin.once('end', () => void cleanup());
process.once('SIGINT', () => void cleanup());
process.once('SIGTERM', () => void cleanup());
await server.connect(new StdioServerTransport());
