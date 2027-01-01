#!/usr/bin/env node
import fs from 'node:fs';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import type { CallToolResult } from '@modelcontextprotocol/sdk/types.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { askToStepAside, probeExistingBridge, requestConnectLinkFromRunningBridge, requestPairCodeFromRunningBridge, requestPairNonceFromRunningBridge, startBridge, type BridgeHandle } from './bridge.js';
import {
  BRIDGE_HOST,
  DEFAULT_PORT,
  SERVER_VERSION,
  getRuntimePaths,
  readValidConfig,
  loadOrCreateConfig,
  resolveBuildCommit,
  resolveFailoverPollMs,
  resolvePort,
  resolveTargetsToken,
  resolveTargetsUrl,
} from './config.js';
import { configuredAgents, configureAgents, formatInitSummary, installedSkills, nextAgentLabel, openUrlInBrowser, serverEntry, upsertCodexTomlText } from './init.js';
import { box, header, pad, paint, SYMBOL } from './terminal.js';
import { DEFAULT_CODE_TTL_MS, DEFAULT_PAIR_TTL_MS, isSourceCheckout, pairCommand, pairingTarget, PairingManager } from './pairing.js';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import { Clients } from './clients.js';
import { Devices } from './devices.js';
import { createPinMcpServer, devicePairing, type PairDevice } from './server.js';
import { PinStore } from './store.js';
import { getFlagValues } from './args.js';
import { runHandsCli } from './hands/cli.js';
import { handsPaths, readPolicy } from './hands/policy.js';
import { handsToolsVisible, registerHandsTools } from './hands/tools.js';
import { createDiagnosticLogger, getLogPaths, readRecentLogs } from './logger.js';

function printHelp(): void {
  const source = isSourceCheckout();
  process.stdout.write(
    [
      'foveo - Local MCP inbox for desktop and Chrome captures',
      '',
      source
        ? 'Usage (from the source root, replace foveo with node packages/mcp/dist/cli.js):'
        : 'Usage (via npx foveo or installed foveo):',
      '  foveo                 Start the stdio MCP server and localhost bridge',
      '  foveo init [flags]    Auto-configure installed coding agents and pair Chrome extension',
      '  foveo status [--json] Check the hub, pairing, agents and open pins',
      '  foveo pair [flags]    Get a short pairing code, Mac link and local Chrome link',
      '  foveo devices         List paired devices on the running bridge',
      '  foveo revoke <id>     Remove one paired device immediately',
      '  foveo logs [flags]    Print recent diagnostic logs (--lines N, --path)',
      '  foveo hands <command> Drive pages through Foveo Hands (off by default; foveo hands --help)',
      '  foveo --daemon        Run persistent HTTP bridge + Streamable HTTP /mcp endpoint (no stdio)',
      '  foveo --setup         Print pairing token and manual MCP config snippets',
      '  foveo --print-token   Print only the local pairing token',
      '  foveo --version, -V   Print the CLI package version and exit',
      '  foveo --help, -h      Show this help message',
      '',
      'Init / Pair flags:',
      '  --dry-run                         Show detected agents and planned edits without writing files',
      '  --only <agents>                   Comma-separated list: claude-code,codex,gemini,antigravity,cursor,vscode,windsurf,claude-desktop,pi',
      '  --local                           Register this build (default in a source checkout)',
      '  --url <url>                       Bridge address for the Mac link (pair only, HTTPS or loopback)',
      '  --hands                           Mint a local one-use Chrome Hands Connect link (pair only)',
      '  --connect                         Mint a local unified Connect link with separate Eyes + Hands grants (pair only)',
      '  --no-open                         Print the pairing link without opening the browser',
      '  --no-skill                        Skip installing the foveo skill',
      '  --no-pair                         Configure agents only (skip browser pairing step)',
      '  --verbose                         Show config paths, skills and the server command',
      '  --port <port>                     Override localhost bridge port (default: 47832)',
      '',
      'Server / Daemon flags:',
      '  --port <port>                     Override localhost bridge port (default: 47832)',
      '  --public-url <url>                HTTPS or loopback URL for chat pairing links',
      '  --targets-url <url>               Optional orchestrator/IDE targets webhook base URL',
      '  --targets-token <token>           Optional Bearer token sent to the targets webhook',
      '',
      'Environment variables:',
      '  FOVEO_PORT                Localhost bridge port (default: 47832)',
      '  FOVEO_DIR or FOVEO_HOME    Store directory (default: ~/.foveo)',
      '  FOVEO_PUBLIC_URL          Public address for pair_device',
      '  FOVEO_TARGETS_URL         Optional orchestrator/IDE targets webhook base URL',
      '  FOVEO_TARGETS_TOKEN       Optional Bearer token sent to the targets webhook',
      '  FOVEO_RETENTION_DAYS      Days to retain batches before auto-archive/prune (default: 7, 0 disables)',
      '  FOVEO_LOG_LEVEL           Diagnostic log level: debug, info, warn, error (default: info)',
      '  FOVEO_FAILOVER_POLL_MS    Idle owner-probe interval in ms for shared stdio clients (default: 10000)',
      '',
    ].join('\n'),
  );
}

function printSetup(token: string, port: number, configPath: string): void {
  const source = isSourceCheckout();
  const spec = serverEntry({ local: source, port });
  const mcpJson = JSON.stringify({ mcpServers: { foveo: spec } }, null, 2);
  const portArg = port === DEFAULT_PORT ? '' : ` --port ${port}`;
  const initCmd = source
    ? `node packages/mcp/dist/cli.js init --local --no-open${portArg}`
    : `npx foveo init${portArg}`;
  const claudeCmd = source
    ? `claude mcp add foveo -- node ${JSON.stringify(spec.args[0])}${portArg}`
    : `claude mcp add foveo -- npx -y foveo${portArg}`;

  process.stdout.write(
    [
      'Foveo MCP Setup',
      '=======================',
      '',
      source
        ? 'From the Foveo source folder, configure detected agents and pair Chrome:'
        : 'Configure detected agents and pair Chrome:',
      `  ${initCmd}`,
      '',
      `Bridge URL:     http://${BRIDGE_HOST}:${port}`,
      `MCP endpoint:   http://${BRIDGE_HOST}:${port}/mcp`,
      `Pairing token:  ${token}`,
      `Config file:    ${configPath} (0600)`,
      '',
      'Manual agent config snippets:',
      '',
      '1. Claude Code:',
      `   ${claudeCmd}`,
      '',
      '2. Cursor / Windsurf / Gemini / Claude Desktop / Pi (mcp.json):',
      mcpJson,
      '',
      '3. Codex CLI (~/.codex/config.toml):',
      upsertCodexTomlText('', spec).text.trim(),
      '',
      '4. Chrome extension:',
      source
        ? `   From the source folder run ${pairCommand(port, true)}`
        : `   Run ${pairCommand(port, false)}`,
      '',
    ].join('\n'),
  );
}

function parsePortOverride(args: string[]): number | undefined {
  const raw = getFlagValues(args, '--port');
  if (raw.length === 0) return undefined;
  const parsed = Number.parseInt(raw[raw.length - 1], 10);
  if (!Number.isInteger(parsed) || parsed <= 0 || parsed > 65535) {
    throw new Error(`Invalid port value "${raw[raw.length - 1]}"`);
  }
  return parsed;
}

type PairOutcome = 'paired' | 'shown' | false;

function minutes(ms: number): string {
  const total = Math.max(1, Math.round(ms / 60_000));
  return `${total} min`;
}

async function runPairFlow(options: {
  token: string;
  baseDir: string;
  port: number;
  noOpen: boolean;
  codeTarget?: string;
}): Promise<PairOutcome> {
  const host = BRIDGE_HOST;
  const timeoutMs = options.codeTarget ? DEFAULT_CODE_TTL_MS : DEFAULT_PAIR_TTL_MS;
  const p = paint();
  const out = (text: string) => process.stdout.write(text + '\n');

  function showLinks(pairUrl: string, expiresInMs: number, code?: string): void {
    if (options.codeTarget && code) {
      const macLink = `foveo://pair?url=${encodeURIComponent(options.codeTarget)}&code=${code}`;
      out(['', p.dim('Pair another device'),
        `  ${pad(p.dim('Code'), 10)}${p.bold(code)}  ${p.dim('valid 5 min')}`,
        `  ${pad(p.dim('Mac link'), 10)}${macLink}`].join('\n'));
    }
    out(['', p.dim(options.codeTarget ? 'Or pair Chrome on this computer' : 'Pair Chrome'), box([
      pairUrl,
      p.dim(options.noOpen
        ? `Open it in Chrome on this computer · expires in ${minutes(expiresInMs)}`
        : `Opening in Chrome… · link expires in ${minutes(expiresInMs)}`),
    ])].join('\n'));
    if (!options.noOpen) openUrlInBrowser(pairUrl);
  }

  async function reuseBridge(): Promise<PairOutcome | undefined> {
    const existing = await requestPairNonceFromRunningBridge(host, options.port, options.token);
    if (!existing.ok) return undefined;
    out(p.dim(`Hub already running at http://${host}:${options.port}`));
    const code = options.codeTarget ? await requestPairCodeFromRunningBridge(host, options.port, options.token) : undefined;
    if (code === null) {
      process.stderr.write('Could not create a code. Update and restart the running hub to enable short codes.\n');
    }
    showLinks(existing.pairUrl, existing.expiresInMs, code ?? undefined);
    return code === null ? false : 'shown';
  }

  const reused = await reuseBridge();
  if (reused !== undefined) return reused;

  // Keep the temporary bridge alive for the longest advertised lifetime.
  let markPaired: (() => void) | null = null;
  const pairedPromise = new Promise<'paired'>((resolve) => {
    markPaired = () => resolve('paired');
  });

  const pairing = new PairingManager({
    onRedeemed: () => {
      markPaired?.();
    },
  });

  const store = new PinStore(options.baseDir);
  const bridge = await startBridge({
    store,
    token: options.token,
    port: options.port,
    host,
    pairing,
  });

  if (bridge.mode === 'shared') {
    return (await reuseBridge()) ?? false;
  }

  if (bridge.mode !== 'owner') {
    process.stderr.write(
      `[foveo] Port ${options.port} is in use by another process. Set FOVEO_PORT to choose another port, or paste your token manually in the extension popup.\n`,
    );
    return false;
  }

  const created = pairing.createNonce();
  const pairUrl = `http://${bridge.host}:${bridge.port}/pair#${created.nonce}`;
  if (options.codeTarget) out(p.dim('Use one of these. The temporary hub stops after pairing.'));
  showLinks(pairUrl, created.expiresInMs, options.codeTarget ? pairing.createCode().code : undefined);
  out(p.dim('Waiting for Chrome to say hello…'));

  let timer: ReturnType<typeof setTimeout> | undefined;
  let cancelWait: ((reason: 'cancelled') => void) | null = null;

  const cancelledPromise = new Promise<'cancelled'>((resolve) => {
    cancelWait = resolve;
  });
  const timeoutPromise = new Promise<'timeout'>((resolve) => {
    timer = setTimeout(() => resolve('timeout'), timeoutMs);
  });

  const onSignal = () => cancelWait?.('cancelled');
  process.once('SIGINT', onSignal);
  process.once('SIGTERM', onSignal);

  try {
    const outcome = await Promise.race([pairedPromise, timeoutPromise, cancelledPromise]);
    if (outcome === 'paired') {
      // Allow the extension's immediate /health verification request to complete cleanly
      await new Promise((r) => setTimeout(r, 1200));
      if (options.codeTarget) out(`${p.emerald(SYMBOL.ok)} Paired`);
      return 'paired';
    }
    if (outcome === 'timeout') {
      const source = isSourceCheckout();
      out(`${p.danger(SYMBOL.fail)} Pairing timed out. ${source ? 'From the source folder run' : 'Run'} ${pairCommand(options.port, source)}`);
      return false;
    }
    return false;
  } finally {
    if (timer) clearTimeout(timer);
    process.removeListener('SIGINT', onSignal);
    process.removeListener('SIGTERM', onSignal);
    await bridge.close().catch(() => {});
  }
}

async function runDaemon(options: {
  publicUrl?: string;
  port: number;
  token: string;
  baseDir: string;
  targetsUrl?: string;
  targetsToken?: string;
}): Promise<void> {
  const logger = createDiagnosticLogger(options.baseDir);
  const store = new PinStore(options.baseDir);
  const start = () => startBridge({
    store,
    token: options.token,
    port: options.port,
    publicUrl: options.publicUrl,
    targetsUrl: options.targetsUrl,
    targetsToken: options.targetsToken,
    logger,
  });
  let bridge = await start();
  // Whoever held the port may have closed before saying who it was, so a stranger gets a second look.
  if (bridge.mode === 'port-conflict') bridge = await start();
  // An agent's session takes the port whenever no bridge answers, a daemon's restart included. It gives it back when asked,
  // though another session may take it first and is asked in turn.
  for (let free = false, until = Date.now() + 10_000; bridge.mode !== 'owner' && Date.now() < until; bridge = await start()) {
    if (bridge.mode === 'shared') {
      free = await askToStepAside(bridge.host, bridge.port, options.token);
      logger.info('lifecycle', 'daemon.handoff', { port: bridge.port, accepted: free });
    }
    if (!free) break;
    await new Promise((r) => setTimeout(r, 20));
  }

  if (bridge.mode !== 'owner') {
    logger.warn('lifecycle', 'daemon.failed', { mode: bridge.mode, port: bridge.port });
    const reason =
      bridge.mode === 'shared'
        ? `Another Foveo bridge is already running on http://${bridge.host}:${bridge.port}.`
        : `Port ${bridge.port} is already in use by another process.`;
    process.stderr.write(`[foveo] Failed to start daemon: ${reason}\n`);
    process.exit(1);
  }

  const buildCommit = resolveBuildCommit();
  logger.info('lifecycle', 'daemon.start', {
    port: bridge.port,
    version: SERVER_VERSION,
    ...(buildCommit ? { commit: buildCommit } : {}),
    publicMode: Boolean(options.publicUrl),
    targetsEnabled: Boolean(options.targetsUrl),
  });
  const targetsSuffix = options.targetsUrl ? `, Targets: ${options.targetsUrl}` : '';
  process.stderr.write(
    `[foveo] Daemon listening on http://${bridge.host}:${bridge.port} (MCP: /mcp, Bridge: /pins, Pair: /pair${targetsSuffix})\n`,
  );

  let shuttingDown = false;
  const shutdown = async () => {
    if (shuttingDown) return;
    shuttingDown = true;
    logger.info('lifecycle', 'daemon.shutdown', { port: bridge.port });
    try {
      await bridge.close();
    } catch {
      // ignore
    }
    process.exit(0);
  };

  process.once('SIGINT', shutdown);
  process.once('SIGTERM', shutdown);
}

async function main(): Promise<void> {
  const args = process.argv.slice(2);
  const subcommand = args[0] && !args[0].startsWith('-') ? args[0] : null;

  if (subcommand !== 'hands' && (args.includes('--help') || args.includes('-h') || subcommand === 'help')) {
    printHelp();
    return;
  }

  const portOverride = parsePortOverride(args);
  const port = resolvePort(portOverride);

  if (subcommand === 'hands') {
    await runHandsCli(args, port);
    return;
  }

  if (subcommand === 'logs') {
    const { values: logValues } = parseArgs({
      args: args.slice(1),
      options: {
        lines: { type: 'string', short: 'n' },
        path: { type: 'boolean' },
      },
    });
    const baseDir = getRuntimePaths().baseDir;
    const { logPath } = getLogPaths(baseDir);
    if (logValues.path) {
      process.stdout.write(`${logPath}\n`);
      return;
    }
    let maxLines = 100;
    if (logValues.lines !== undefined) {
      const trimmed = logValues.lines.trim();
      const parsed = /^\d+$/.test(trimmed) ? Number(trimmed) : NaN;
      if (!Number.isSafeInteger(parsed) || parsed < 1 || parsed > 10_000) {
        throw new Error(`Invalid --lines value "${logValues.lines}" (expected 1..10000)`);
      }
      maxLines = parsed;
    }
    const result = readRecentLogs(baseDir, maxLines);
    if (!result.exists || result.lines.length === 0) {
      process.stdout.write(`No Foveo logs yet at ${result.logPath}\n`);
      return;
    }
    process.stdout.write(result.lines.join('\n') + '\n');
    return;
  }

  if (subcommand === 'devices' || subcommand === 'revoke') {
    const id = subcommand === 'revoke' ? args[1] : undefined;
    if (subcommand === 'revoke' && !id?.match(/^[a-f0-9-]{36}$/)) throw new Error('Use foveo revoke <deviceId>');
    const config = readValidConfig(getRuntimePaths().configPath);
    if (!config || !await probeExistingBridge(BRIDGE_HOST, port, config.token)) {
      throw new Error('Start the local bridge and use its port to manage devices.');
    }
    const response = await fetch(`http://${BRIDGE_HOST}:${port}/devices${id ? '/' + id : ''}`, {
      method: id ? 'DELETE' : 'GET', headers: { 'X-Foveo-Token': config.token },
      redirect: 'error', signal: AbortSignal.timeout(3000),
    });
    if (!response.ok) throw new Error(id && response.status === 404 ? 'Unknown device.' : 'Cannot manage devices.');
    if (id) {
      process.stdout.write('Device revoked.\n');
    } else {
      const { devices } = await response.json() as { devices: Record<string, string>[] };
      process.stdout.write('ID\tLabel\tCreated\tLast used\n');
      for (const device of devices) {
        process.stdout.write([device.id, device.label, device.createdAt, device.lastUsedAt ?? 'never'].join('\t') + '\n');
      }
    }
    return;
  }

  if (subcommand === 'status') {
    const paths = getRuntimePaths();
    const config = readValidConfig(paths.configPath);
    const running = Boolean(config && await probeExistingBridge(BRIDGE_HOST, port, config.token, 650));
    const store = new PinStore(paths.baseDir);
    const stats = store.getStats();
    const agents = configuredAgents();
    const skills = installedSkills();
    const hubUrl = `http://${BRIDGE_HOST}:${port}`;
    const handsPolicy = readPolicy(paths.baseDir).policy;
    let liveClients: string[] = [];
    let hubVersion: string | undefined;
    let handsEnabled = handsPolicy.enabled;
    let handsBrowserConnected = false;
    let handsMacConnected = false;
    let verifiedBrowsers = 0;
    let activeBrowserEyes = 0;
    const recentBrowserWindowMs = 5 * 60_000;
    try {
      const browsers = new Devices(store).listBrowsers();
      const nowMs = Date.now();
      verifiedBrowsers = browsers.filter(d => d.lastUsedAt !== null).length;
      activeBrowserEyes = browsers.filter(d => {
        if (!d.lastUsedAt) return false;
        const ts = Date.parse(d.lastUsedAt);
        return Number.isFinite(ts) && nowMs - ts <= recentBrowserWindowMs;
      }).length;
    } catch {
      // ignore unreadable device store
    }
    if (running && config) {
      try {
        const res = await fetch(`${hubUrl}/health`, {
          headers: { 'X-Foveo-Token': config.token },
          redirect: 'error',
          signal: AbortSignal.timeout(1200),
        });
        if (res.ok) {
          const data = await res.json() as {
            version?: string;
            connectedClients?: Array<{ name?: string }>;
            handsEnabled?: boolean;
            handsBrowserConnected?: boolean;
            handsMacConnected?: boolean;
          };
          hubVersion = typeof data.version === 'string' ? data.version : undefined;
          if (Array.isArray(data.connectedClients)) {
            liveClients = data.connectedClients.flatMap(c => (typeof c?.name === 'string' ? [c.name] : []));
          }
          if (typeof data.handsEnabled === 'boolean') handsEnabled = data.handsEnabled;
          if (typeof data.handsBrowserConnected === 'boolean') handsBrowserConnected = data.handsBrowserConnected;
          if (typeof data.handsMacConnected === 'boolean') handsMacConnected = data.handsMacConnected;
        }
      } catch {
        // Keep status resilient if health times out
      }
    }
    const readiness = {
      configured: Boolean(config) && agents.length > 0,
      agentConnected: running && liveClients.length > 0,
      browserConnected: running && (handsBrowserConnected || activeBrowserEyes > 0),
      samplePassed: false,
    };
    if (args.includes('--json')) {
      process.stdout.write(JSON.stringify({
        hub: { running, url: hubUrl, version: hubVersion ?? SERVER_VERSION },
        pairing: { ready: Boolean(config), verifiedBrowsers },
        agents,
        connectedAgents: liveClients,
        skills,
        hands: { enabled: handsEnabled, browserConnected: handsBrowserConnected, macConnected: handsMacConnected },
        readiness,
        pins: { open: stats.openCount, openBatches: stats.openBatchCount },
      }, null, 2) + '\n');
      return;
    }
    const p = paint();
    const row = (ok: boolean, label: string, value: string, detail: string, warn = false) =>
      `  ${ok ? p.emerald(SYMBOL.on) : warn ? p.coral(SYMBOL.off) : p.dim(SYMBOL.off)} ${pad(p.dim(label), 10)}${pad(p.bold(value), 14)}${p.dim(detail)}`;
    const next = !config ? 'run npx foveo init'
      : stats.openBatchCount ? 'ask your agent to “check my Foveo pins”'
      : running ? `open ${hubUrl}/sample in Chrome to verify Eyes${handsEnabled ? ' + Hands' : ''}`
      : 'open Foveo in Chrome and choose Start Pin Mode';
    const agentDetail = agents.length
      ? `${agents.join(', ')}${liveClients.length ? ` · ${liveClients.length} live` : ''}`
      : 'no agent has Foveo configured';
    const handsDetail = !handsEnabled
      ? 'off by default (local only)'
      : handsBrowserConnected || handsMacConnected
        ? [handsBrowserConnected ? 'browser connected' : null, handsMacConnected ? 'Mac connected' : null].filter(Boolean).join(', ')
        : 'on, waiting for browser or Mac executor';
    process.stdout.write([
      header(p, 'Foveo', 'status'),
      '',
      row(running, 'Hub', running ? 'running' : 'not running', running ? `${hubUrl.replace('http://', '')} · v${hubVersion ?? SERVER_VERSION}` : 'starts by itself when your agent runs'),
      row(Boolean(config), 'Pairing', config ? 'ready' : 'not set up', config ? (verifiedBrowsers ? `${verifiedBrowsers} verified browser${verifiedBrowsers === 1 ? '' : 's'}` : 'Chrome can pair with this hub') : 'no pairing token yet'),
      row(agents.length > 0, 'Agents', agents.length ? `${agents.length} ready` : 'none', agentDetail),
      row(handsEnabled && (handsBrowserConnected || handsMacConnected), 'Hands', handsEnabled ? 'on' : 'off', handsDetail),
      row(skills.length > 0, 'Skills', skills.length ? `${skills.length} installed` : 'none', skills.join(', ') || 'installed by foveo init'),
      row(stats.openBatchCount === 0, 'Pins', stats.openCount ? `${stats.openCount} open` : 'all clear',
        stats.openBatchCount ? `${stats.openBatchCount} ${stats.openBatchCount === 1 ? 'batch' : 'batches'} waiting for your agent` : 'nothing waiting', true),
      '',
      `  ${p.dim('Next ·')} ${next}`,
      ...(config && args.includes('--print-token') ? ['', config.token] : []),
      '',
    ].join('\n'));
    return;
  }

  if (subcommand === 'init') {
    const dryRun = args.includes('--dry-run');
    // npm ships dist only. A source build must keep working before publication.
    const local = args.includes('--local') || isSourceCheckout();
    const noOpen = args.includes('--no-open');
    const noPair = args.includes('--no-pair');
    const only = getFlagValues(args, '--only');
    const cliPath = fileURLToPath(import.meta.url);

    const results = configureAgents({
      local,
      cliPath,
      port,
      dryRun,
      noSkill: args.includes('--no-skill'),
      only: only.length > 0 ? only : undefined,
    });
    const summary = formatInitSummary(results, { dryRun, local, port, cliPath, verbose: args.includes('--verbose') });
    process.stdout.write(summary);

    const hasErrors = results.some((r) => r.status === 'error');
    const p = paint();
    const hubNote = p.dim('The hub starts by itself whenever your agent runs. Check it any time with foveo status.');
    if (dryRun || noPair) {
      // With no agent configured the summary ends on the JSON to paste, so it stays parseable.
      const anyConfigured = results.some((r) => ['configured', 'already-configured'].includes(r.status));
      if (noPair && !dryRun && anyConfigured) process.stdout.write(hubNote + '\n');
      if (hasErrors) process.exitCode = 1;
      return;
    }

    const { config, paths } = loadOrCreateConfig();
    const paired = await runPairFlow({
      token: config.token,
      baseDir: paths.baseDir,
      port,
      noOpen,
    });
    // End on one next step: the agent to reload and the Chrome action to use.
    const agent = nextAgentLabel(results);
    const then = `${agent ? `reload ${agent}, then ` : ''}open Foveo in Chrome and choose Start Pin Mode`;
    if (paired === 'paired') {
      process.stdout.write(`\n${p.emerald(SYMBOL.ok)} Paired Chrome ${p.dim('·')} ${then[0].toUpperCase() + then.slice(1)}\n${hubNote}\n`);
    } else if (paired === 'shown') {
      process.stdout.write(`\n${p.coral(SYMBOL.arrow)} Once Chrome pairs, ${then}\n${hubNote}\n`);
    }
    if (!paired || hasErrors) process.exitCode = 1;
    return;
  }

  if (subcommand === 'pair') {
    const target = getFlagValues(args, '--url').at(-1);
    const handsOnly = args.includes('--hands');
    const unifiedConnect = args.includes('--connect');
    const { config, paths } = loadOrCreateConfig();
    if (handsOnly || unifiedConnect) {
      if (target !== undefined) {
        process.stderr.write('[foveo] --hands and --connect links work only on this computer (cannot be combined with --url).\n');
        process.exitCode = 1;
        return;
      }
      const mode = unifiedConnect ? 'connect' : 'hands';
      const link = await requestConnectLinkFromRunningBridge(BRIDGE_HOST, port, config.token, mode);
      if (!link.ok) {
        process.stderr.write(`[foveo] Start the local hub on http://${BRIDGE_HOST}:${port} before minting a ${mode} link.\n`);
        process.exitCode = 1;
        return;
      }
      const noOpen = args.includes('--no-open');
      const p = paint();
      process.stdout.write(['', p.dim(unifiedConnect ? 'Connect Eyes + Hands on this computer' : 'Connect Chrome Hands on this computer'), box([
        link.pairUrl,
        p.dim(noOpen
          ? `Open it in Chrome on this computer · expires in ${minutes(link.expiresInMs)}`
          : `Opening in Chrome… · link expires in ${minutes(link.expiresInMs)}`),
      ]), ''].join('\n'));
      if (!noOpen) openUrlInBrowser(link.pairUrl);
      return;
    }
    // A server-side browser must not consume the temporary bridge before the remote device pairs.
    const noOpen = args.includes('--no-open') || target !== undefined;
    const ok = await runPairFlow({
      codeTarget: pairingTarget(target ?? `http://${BRIDGE_HOST}:${port}`),
      token: config.token,
      baseDir: paths.baseDir,
      port,
      noOpen,
    });
    if (!ok) process.exitCode = 1;
    return;
  }

  // No arguments means stdio MCP. Reject typos before creating an inbox or
  // starting a server, while leaving subcommands to parse their own options.
  const { values } = parseArgs({
    args,
    options: {
      version: { type: 'boolean', short: 'V' },
      daemon: { type: 'boolean' },
      setup: { type: 'boolean' },
      'print-token': { type: 'boolean' },
      port: { type: 'string' },
      'public-url': { type: 'string' },
      'targets-url': { type: 'string' },
      'targets-token': { type: 'string' },
    },
  });
  if (values.version) {
    process.stdout.write(SERVER_VERSION + '\n');
    return;
  }

  const { config, paths } = loadOrCreateConfig();
  if (values['print-token']) {
    process.stdout.write(`${config.token}\n`);
    return;
  }

  if (values.setup) {
    printSetup(config.token, port, paths.configPath);
    return;
  }

  const targetsUrl = resolveTargetsUrl(values['targets-url']);
  const targetsToken = resolveTargetsToken(values['targets-token']);
  const rawUrl = values['public-url'] ?? process.env.FOVEO_PUBLIC_URL;
  const publicUrl = rawUrl === undefined ? undefined : pairingTarget(rawUrl);
  if (values.daemon) {
    await runDaemon({
      publicUrl,
      port,
      token: config.token,
      baseDir: paths.baseDir,
      targetsUrl,
      targetsToken,
    });
    return;
  }

  const logger = createDiagnosticLogger(paths.baseDir);
  const store = new PinStore(paths.baseDir);
  const clients = new Clients();
  const bridgeOptions = {
    stepAside: () => void stepAside(),
    clients,
    publicUrl,
    store,
    token: config.token,
    port,
    targetsUrl,
    targetsToken,
    logger,
  };
  let currentBridge: BridgeHandle = await startBridge(bridgeOptions);
  const buildCommit = resolveBuildCommit();
  logger.info('lifecycle', 'stdio.start', {
    mode: currentBridge.mode,
    port: currentBridge.port,
    version: SERVER_VERSION,
    ...(buildCommit ? { commit: buildCommit } : {}),
  });

  if (currentBridge.mode === 'owner') {
    process.stderr.write(`[foveo] Bridge listening on http://${currentBridge.host}:${currentBridge.port}\n`);
  } else if (currentBridge.mode === 'shared') {
    process.stderr.write(
      `[foveo] Sharing existing bridge on http://${currentBridge.host}:${currentBridge.port} via ${paths.baseDir}\n`,
    );
  } else {
    process.stderr.write(
      `[foveo] Warning: port ${currentBridge.port} is in use by another process. Set FOVEO_PORT to choose another port. MCP tools will still read/write ${paths.baseDir}.\n`,
    );
  }

  const localUrl = `http://${currentBridge.host}:${currentBridge.port}`;
  let session = '';
  let clientInfo: { name: string; version: string } | undefined;
  let shared: Promise<Client> | undefined;
  let sharedFailed = false;
  let fastReconnectPending = false;
  let shuttingDown = false;
  let promoting: Promise<void> | undefined;
  let failoverTimer: ReturnType<typeof setTimeout> | undefined;
  let failoverGeneration = 0;
  const failoverPollMs = resolveFailoverPollMs();
  const clearFailoverTimer = () => {
    if (failoverTimer) {
      clearTimeout(failoverTimer);
      failoverTimer = undefined;
    }
  };
  const nextFailoverDelayMs = () => {
    const jitterMax = failoverPollMs >= 2_000 ? Math.min(2_000, Math.round(failoverPollMs * 0.2)) : 0;
    return failoverPollMs + (jitterMax > 0 ? Math.floor(Math.random() * jitterMax) : 0);
  };

  const connectSharedClient = () => {
    if (!clientInfo) return;
    sharedFailed = false;
    const client = new Client(clientInfo);
    const bridge = currentBridge.id;
    // Every request carries the token, a dropped stream's own reconnect included, so each asks first whether that same bridge still has the port.
    const toBridge = async (url: string | URL, init?: RequestInit) => {
      if (!bridge || await probeExistingBridge(BRIDGE_HOST, port, config.token) !== bridge) {
        sharedFailed = true;
        throw new Error('The Foveo bridge has changed. Try again.');
      }
      return await fetch(url, init);
    };
    shared = client
      .connect(
        new StreamableHTTPClientTransport(new URL(localUrl + '/mcp'), {
          requestInit: { headers: { 'X-Foveo-Token': config.token }, redirect: 'error' },
          fetch: toBridge,
        }),
      )
      .then(() => {
        fastReconnectPending = false;
        logger.info('lifecycle', 'stdio.shared_connected', { port });
        return client;
      });
    void shared.catch(() => {
      sharedFailed = true;
      logger.warn('lifecycle', 'stdio.shared_failed', { port });
      if (!shuttingDown && currentBridge.mode !== 'owner' && !fastReconnectPending) {
        fastReconnectPending = true;
        watchOwner(Math.min(250, failoverPollMs));
      }
    });
  };

  const tryPromoteToOwner = () => (promoting ??= lookAtOwner().finally(() => { promoting = undefined; }));
  const lookAtOwner = async (): Promise<void> => {
    if (shuttingDown || currentBridge.mode === 'owner') return;
    try {
      const alive = await probeExistingBridge(BRIDGE_HOST, port, config.token, 650);
      if (shuttingDown) return;
      if (alive) {
        // Another bridge has the port now: it doesn't know this session yet.
        const moved = alive !== currentBridge.id;
        if (moved) fastReconnectPending = false;
        currentBridge = { ...currentBridge, mode: 'shared', id: alive };
        if (sharedFailed || moved) connectSharedClient();
        return;
      }
      const promoted = await startBridge(bridgeOptions);
      if (shuttingDown) {
        await promoted.close().catch(() => {});
        return;
      }
      if (promoted.mode === 'owner') {
        currentBridge = promoted;
        const oldShared = shared;
        shared = undefined;
        if (oldShared) {
          void oldShared.then((c) => c.close()).catch(() => {});
        }
        clearFailoverTimer();
        logger.info('lifecycle', 'stdio.promoted', { port: promoted.port });
        process.stderr.write(`[foveo] Promoted to bridge owner on http://${promoted.host}:${promoted.port}\n`);
      } else if (promoted.mode === 'shared') {
        currentBridge = promoted;
        connectSharedClient();
      }
    } catch {
      // Ignore transient promotion failures; next tick will retry
    }
  };

  const watchOwner = (initialDelayMs?: number) => {
    clearFailoverTimer();
    const generation = ++failoverGeneration;
    const scheduleNext = (delayMs: number) => {
      if (shuttingDown || currentBridge.mode === 'owner' || generation !== failoverGeneration) return;
      failoverTimer = setTimeout(() => {
        failoverTimer = undefined;
        void tryPromoteToOwner().finally(() => {
          if (!shuttingDown && currentBridge.mode !== 'owner' && generation === failoverGeneration) {
            scheduleNext(nextFailoverDelayMs());
          }
        });
      }, delayMs);
      failoverTimer.unref?.();
    };
    scheduleNext(initialDelayMs ?? nextFailoverDelayMs());
  };
  if (currentBridge.mode !== 'owner') watchOwner();

  const stepAside = async (): Promise<void> => {
    if (shuttingDown || currentBridge.mode !== 'owner') return;
    const { port: heldPort, host, close } = currentBridge;
    currentBridge = { mode: 'shared', port: heldPort, host, close: async () => {} };
    // The next look at the port connects to the bridge that has it by then.
    shared = undefined;
    await close().catch(() => {});
    logger.info('lifecycle', 'stdio.stepped_aside', { port: heldPort });
    process.stderr.write(`[foveo] Gave http://${host}:${heldPort} to a Foveo daemon\n`);
    if (!shuttingDown) watchOwner(Math.min(500, failoverPollMs));
  };

  const handlePairDevice: PairDevice = async (pairArgs) => {
    if (currentBridge.pairing) {
      return await devicePairing(currentBridge.pairing, publicUrl ?? localUrl)(pairArgs);
    }
    await tryPromoteToOwner();
    if (currentBridge.pairing) {
      return await devicePairing(currentBridge.pairing, publicUrl ?? localUrl)(pairArgs);
    }
    if (!shared) {
      return {
        isError: true,
        content: [{ type: 'text', text: 'Start a Foveo bridge to pair a device.' }],
      };
    }
    try {
      const client = await shared;
      return (await client.callTool({ name: 'pair_device', arguments: pairArgs })) as Awaited<ReturnType<PairDevice>>;
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      if (msg.includes('-32602') || /unknown tool|not found|pair_device/i.test(msg)) {
        return {
          isError: true,
          content: [
            {
              type: 'text',
              text: 'The running Foveo hub does not support chat pairing. Pair from Foveo for Mac (Settings -> Connections) or run `npx foveo pair`.',
            },
          ],
        };
      }
      sharedFailed = true;
      void tryPromoteToOwner();
      throw err;
    }
  };

  const mcpServer = createPinMcpServer(store, {
    reader: () => clients.touch(session),
    pairDevice: handlePairDevice,
  });
  const handsTools = registerHandsTools(mcpServer, async (name, handsArgs, agent) => {
    if (currentBridge.hands) return await currentBridge.hands.callTool(name, handsArgs, agent);
    // Plans live in the process that owns the bridge, so a second window forwards to it, by name to the one that has the port now.
    await tryPromoteToOwner();
    const { hands } = currentBridge as BridgeHandle;
    if (hands) return await hands.callTool(name, handsArgs, agent);
    if (!shared) return { isError: true, content: [{ type: 'text', text: 'Start a Foveo bridge to use Hands.' }] };
    try {
      const client = await shared;
      return (await client.callTool({ name, arguments: handsArgs as Record<string, unknown> })) as CallToolResult;
    } catch (err) {
      sharedFailed = true;
      void tryPromoteToOwner();
      throw err;
    }
  }, () => handsToolsVisible(readPolicy(paths.baseDir).policy, !publicUrl), () => clientInfo?.name);
  const handsPolicyFile = handsPaths(paths.baseDir).policy;
  fs.watchFile(handsPolicyFile, { interval: 1000, persistent: false }, () => handsTools.sync());

  mcpServer.server.oninitialized = () => {
    const info = mcpServer.server.getClientVersion();
    if (!info) return;
    clientInfo = info;
    session = clients.register(info);
    // A second stdio process shares storage, but invitations must live in the listening process.
    if (currentBridge.mode === 'shared') {
      connectSharedClient();
    }
  };
  const transport = new StdioServerTransport();
  await mcpServer.connect(transport);

  const shutdown = async () => {
    if (shuttingDown) return;
    shuttingDown = true;
    logger.info('lifecycle', 'stdio.shutdown', { mode: currentBridge.mode, port: currentBridge.port });
    clearFailoverTimer();
    fs.unwatchFile(handsPolicyFile);
    if (shared) {
      await shared.then((c) => c.close()).catch(() => {});
    }
    try {
      await mcpServer.close();
    } catch {
      // ignore
    }
    try {
      await currentBridge.close();
    } catch {
      // ignore
    }
    process.exit(0);
  };

  transport.onclose = () => {
    void shutdown();
  };
  process.once('SIGINT', shutdown);
  process.once('SIGTERM', shutdown);
}

main().catch((err) => {
  if (typeof err?.code === 'string' && err.code.startsWith('ERR_PARSE_ARGS_')) {
    process.stderr.write('[foveo] Invalid command or option. Run foveo --help for usage.\n');
    process.exitCode = 1;
    return;
  }
  process.stderr.write(`[foveo] Fatal error: ${err instanceof Error ? err.message : String(err)}\n`);
  process.exit(1);
});
