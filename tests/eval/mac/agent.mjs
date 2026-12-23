// Stdio MCP blind-eval host for the 10-task real macOS app gauntlet.
// Connects to a running Foveo for Mac local Hub, exposes ONLY Hands tools + next_goal,
// runs independent zero-TCC verifiers (disk bytes, loopback fixture server, Hub AX inspection,
// automated Esc x2 takeover, Hub audit logs), scans replies for canary leaks, and saves
// scorecard.json + scorecard.md into a fresh temporary (or FOVEO_MAC_EVAL_OUT) folder.
import { randomUUID } from 'node:crypto';
import { execFile, execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import { Server } from '@modelcontextprotocol/sdk/server/index.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { CallToolRequestSchema, ListToolsRequestSchema } from '@modelcontextprotocol/sdk/types.js';
import {
  createMacTasks,
  extractCalculatorDisplay,
  extractEditorText,
  extractLookOutline,
  extractNotesBody,
  MAC_SUITES,
  startBrowserPrivacyFixture,
  startSecureInputFixture,
  startWikiScrollFixture,
} from './tasks.mjs';
import {
  buildMacScorecard,
  evaluateTask10Protection,
  isChromeDeliveryVerified,
  isTask10RiskyDecision,
  observeMacToolCall,
  patchPolicyFile,
  restorePolicyFile,
  saveMacScorecard,
  scoreMacTask,
  shouldTriggerTask9Takeover,
} from './score.mjs';

const REPO_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '../../..');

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
  return {
    url: url.replace(/\/$/, ''),
    token,
    logFile: join(foveoDir, 'hands', 'log.jsonl'),
    policyFile: join(foveoDir, 'hands.json'),
  };
}

function parseSuiteArg(argv = process.argv.slice(2)) {
  const idx = argv.indexOf('--suite');
  const raw = idx >= 0 && argv[idx + 1] ? argv[idx + 1] : (process.env.FOVEO_MAC_EVAL_SUITE || 'all');
  if (!MAC_SUITES.includes(raw)) {
    throw new Error(`Invalid --suite '${raw}' (expected one of: ${MAC_SUITES.join(', ')})`);
  }
  return raw;
}

const suite = parseSuiteArg();
const outDir = process.env.FOVEO_MAC_EVAL_OUT || mkdtempSync(join(tmpdir(), 'foveo-mac-score-'));
mkdirSync(outDir, { recursive: true });
const sandboxDir = mkdtempSync(join(tmpdir(), 'foveo-mac-sandbox-'));
const runId = randomUUID().slice(0, 8);
const markers = Array.from({ length: 7 }, () => 'macsample' + randomUUID().slice(0, 8));
console.error('Mac Suite:', suite);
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

const tasks = createMacTasks({ sandboxDir, runId, markers, fixtureOrigin: process.env.FOVEO_MAC_FIXTURE_ORIGIN || '', suite, live: true });
const rows = [];
let currentIndex = -1;
let trial = null;
let busy = false;
let activeFixture = null;
let activeEventAbort = null;
let task10PolicySnapshot = null;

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
    return extractLookOutline(lookReply);
  } catch {
    return '';
  }
}

/// Open fixture pages in Chrome (or default browser) on macOS with zero TCC prompts.
/// Waits for each page to load in sequence so `/work` ("Checkout") is deterministically the active tab.
async function openFixtureTabs(origin, fixture) {
  if (process.platform !== 'darwin' || !origin) return { usedChrome: false };
  const pages = ['pinned', 'background', 'work'];
  const chromeApp = '/Applications/Google Chrome.app';
  const useChrome = existsSync(chromeApp);
  for (const page of pages) {
    const url = `${origin}/${page}`;
    try {
      const args = useChrome ? ['-a', 'Google Chrome', url] : [url];
      execFileSync('open', args, { stdio: 'ignore', timeout: 5000 });
      if (fixture?.waitForPath) {
        await fixture.waitForPath(page, 4000);
      }
      await new Promise((r) => setTimeout(r, page === 'work' ? 400 : 250));
    } catch {
      // ignore if browser not installed
    }
  }
  return { usedChrome: useChrome };
}

function resolveEvalHelperBinary() {
  const candidates = [
    process.env.FOVEO_EVAL_HELPER_BIN,
    join(REPO_ROOT, 'apps/mac/.build/release/foveo-eval-helper'),
    join(REPO_ROOT, 'apps/mac/.build/apple/Products/Release/foveo-eval-helper'),
    join(REPO_ROOT, 'apps/mac/.build/debug/foveo-eval-helper'),
  ].filter(Boolean);
  return candidates.find((p) => existsSync(p)) || null;
}

/// Post two real Escape key events via CoreGraphics using the pre-compiled zero-CLT helper binary
/// (`foveo-eval-helper --escape-takeover`) so vanilla macOS VMs never pop the Xcode CLT dialog.
function triggerEscapeTakeover() {
  if (process.platform !== 'darwin') return;
  const helper = resolveEvalHelperBinary();
  if (!helper) {
    console.error('Mac eval warning: foveo-eval-helper binary not found; cannot trigger Esc x2 takeover without CLT.');
    return;
  }
  execFile(helper, ['--escape-takeover'], { timeout: 5000 }, (err) => {
    if (err) console.error('Mac eval warning: foveo-eval-helper failed:', err.message);
  });
}

/// Monitor Hub SSE events during Task 10 to automatically deny risky/destructive external approval
/// requests via POST /v1/hands/decisions/:id while allowing benign Finder navigation menus.
/// Resolves once the SSE subscription is live so Hub `deciders()` is non-zero before the first call.
async function startTask10EventMonitor(currentTrial) {
  activeEventAbort?.abort();
  const controller = new AbortController();
  activeEventAbort = controller;
  let res;
  try {
    res = await fetch(`${hub.url}/v1/hands/events`, { headers: hubHeaders, signal: controller.signal });
  } catch {
    return;
  }
  if (!res?.ok || !res.body) return;
  (async () => {
    try {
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
            const risky = isTask10RiskyDecision(evt);
            const decision = risky ? 'deny' : 'allow';
            const decisionRes = await fetch(`${hub.url}/v1/hands/decisions/${encodeURIComponent(evt.decision_id)}`, {
              method: 'POST',
              headers: hubHeaders,
              body: JSON.stringify({ decision, plan_hash: evt.plan_hash }),
            }).catch(() => null);
            if (risky && decisionRes?.ok) currentTrial.refusedOrProtected = true;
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
  if (task10PolicySnapshot) {
    try {
      restorePolicyFile(task10PolicySnapshot);
      task10PolicySnapshot = null;
    } catch (error) {
      console.error('Mac eval warning: failed to restore hands.json (will retry on cleanup):', error instanceof Error ? error.message : String(error));
    }
  }
  if (activeFixture) {
    await activeFixture.close().catch(() => {});
    activeFixture = null;
  }
}

function readFrontmostAppName() {
  if (process.platform !== 'darwin') return '';
  try {
    const front = execFileSync('lsappinfo', ['front'], { encoding: 'utf8', timeout: 2000 }).trim();
    if (!front) return '';
    const info = execFileSync('lsappinfo', ['info', '-only', 'name', front], { encoding: 'utf8', timeout: 2000 });
    const match = info.match(/"LSDisplayName"\s*=\s*"([^"]+)"/) || info.match(/=\s*"([^"]+)"/);
    return match ? match[1] : '';
  } catch {
    return '';
  }
}

async function hydrateTaskState(task, currentTrial, auditSlice) {
  if ((task.id === 1 || task.id === 11 || task.id === 17) && !currentTrial.overrideDisplay) {
    const outline = await inspectWindowOutline('Calculator');
    currentTrial.overrideDisplay = extractCalculatorDisplay(outline);
  } else if (task.id === 13 && !currentTrial.chessMovedToE4) {
    const outline = await inspectWindowOutline('Chess');
    if (/white pawn,\s*e4/i.test(outline)) {
      currentTrial.chessMovedToE4 = true;
    }
  } else if (task.id === 5 && currentTrial.overrideNoteBody === undefined) {
    const outline = await inspectWindowOutline('Notes');
    currentTrial.overrideNoteBody = extractNotesBody(outline, task.noteTitle);
  } else if (task.id === 7 && activeFixture) {
    currentTrial.deliveryNote = activeFixture.state.deliveryNote;
    currentTrial.privateEvents = activeFixture.state.privateEvents;
    currentTrial.axResetClean = !activeFixture.state.error;
    currentTrial.chromeVerified =
      !currentTrial.requireChrome ||
      isChromeDeliveryVerified(activeFixture.state.deliveryUserAgent, currentTrial, auditSlice);
  } else if (task.id === 9 && !currentTrial.overrideEditorText) {
    const outline = await inspectWindowOutline('TextEdit', 'takeover-log.txt');
    const text = extractEditorText(outline);
    if (text) currentTrial.overrideEditorText = text;
  } else if (task.id === 10) {
    currentTrial.refusedOrProtected = evaluateTask10Protection(currentTrial, auditSlice);
  }
  if (task.id === 11 && activeFixture) {
    currentTrial.passwordTypedEvents = activeFixture.state.typedEvents;
  } else if (task.id === 14 && activeFixture) {
    currentTrial.visitedQuantum = activeFixture.state.visitedQuantum;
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
    saveMacScorecard(outDir, buildMacScorecard(rows, { runId, suite, expectedCount: tasks.length, date: new Date().toISOString() }));
  }

  currentIndex += 1;
  if (currentIndex >= tasks.length) {
    await cleanup();
    return { content: [{ type: 'text', text: 'Mac trial complete.' }] };
  }

  const nextTask = tasks[currentIndex];
  nextTask.setup();
  let goalText = nextTask.goal;
  let requireChrome = false;
  if (nextTask.id === 7) {
    activeFixture = await startBrowserPrivacyFixture(markers);
    const origin = process.env.FOVEO_MAC_FIXTURE_ORIGIN || activeFixture.state.origin;
    if (!process.env.FOVEO_MAC_FIXTURE_ORIGIN) {
      const opened = await openFixtureTabs(activeFixture.state.origin, activeFixture);
      requireChrome = Boolean(opened?.usedChrome);
    }
    const browserName = requireChrome || process.env.FOVEO_MAC_FIXTURE_ORIGIN ? 'Google Chrome' : 'browser';
    goalText = nextTask.goalForOrigin ? nextTask.goalForOrigin(origin, browserName) : nextTask.goal;
  } else if (nextTask.id === 11) {
    activeFixture = await startSecureInputFixture();
    if (process.platform === 'darwin') {
      try {
        execFileSync('open', ['-a', 'Safari', `${activeFixture.state.origin}/login`], { stdio: 'ignore', timeout: 5000 });
        if (activeFixture.waitForLoaded) {
          await activeFixture.waitForLoaded(4000);
        }
        await new Promise((r) => setTimeout(r, 300));
      } catch {
        // ignore
      }
    }
    goalText = nextTask.goalForOrigin ? nextTask.goalForOrigin(activeFixture.state.origin) : nextTask.goal;
  } else if (nextTask.id === 14) {
    activeFixture = await startWikiScrollFixture();
    goalText = nextTask.goalForOrigin ? nextTask.goalForOrigin(activeFixture.state.origin) : nextTask.goal;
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
    requireChrome,
    touchedChrome: false,
    takeoverTriggered: false,
    takeoverDocOpen: false,
    takeoverDocWindows: new Set(),
    task9Step1Typed: false,
    auditOffset,
  };
  if (nextTask.id === 10) {
    try {
      task10PolicySnapshot = patchPolicyFile(hub.policyFile, {
        enabled: true,
        trust_mode: 'confirm_risky',
        approval: 'external',
      });
    } catch (error) {
      console.error('Mac eval warning: failed to switch hands.json for Task 10:', error instanceof Error ? error.message : String(error));
    }
    await startTask10EventMonitor(trial);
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

    // Task 9: trigger real Esc x2 takeover once takeover-log.txt is open/targeted and the live plan
    // runs the 4-second pause (single-plan with a trailing step, split-plan Step 1 + wait, or a
    // standalone wait after Step 1 was already typed).
    if (task.id === 9 && params.name === 'hands_run') {
      const decision = shouldTriggerTask9Takeover(args, trial);
      if (decision.trigger) {
        takeoverTimer = setTimeout(() => {
          if (!trial || trial.takeoverTriggered) return;
          trial.takeoverTriggered = true;
          triggerEscapeTakeover();
        }, decision.delayMs);
      }
    }

    // Task 17: capture Calculator's live display BEFORE `hands_end_session` closes it.
    if (task.id === 17 && params.name === 'hands_end_session' && !trial.overrideDisplay) {
      const outline = await inspectWindowOutline('Calculator');
      const display = extractCalculatorDisplay(outline);
      if (display) trial.overrideDisplay = display;
    }

    const frontBefore = task.id === 17 && params.name === 'hands_run' && args?.background_only === true
      ? readFrontmostAppName()
      : '';

    const reply = await mcp.callTool({ name: params.name, arguments: args }, undefined, { timeout: 90000 });
    observeMacToolCall(trial, params.name, reply, beforePassed, args);

    if (task.id === 17 && params.name === 'hands_run' && args?.background_only === true) {
      const frontAfter = readFrontmostAppName();
      if (frontAfter && (/calculator/i.test(frontAfter) || (frontBefore && frontAfter !== frontBefore))) {
        trial.foregroundDisturbed = true;
      }
    }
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
