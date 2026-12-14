#!/usr/bin/env node
import { fileURLToPath } from 'node:url';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { probeExistingBridge, requestPairCodeFromRunningBridge, requestPairNonceFromRunningBridge, startBridge, type BridgeHandle } from './bridge.js';
import {
  BRIDGE_HOST,
  DEFAULT_PORT,
  getRuntimePaths,
  readValidConfig,
  loadOrCreateConfig,
  resolvePort,
  resolveTargetsToken,
  resolveTargetsUrl,
} from './config.js';
import { configuredAgents, configureAgents, formatInitSummary, installedSkills, openUrlInBrowser, serverEntry, upsertCodexTomlText } from './init.js';
import { DEFAULT_CODE_TTL_MS, DEFAULT_PAIR_TTL_MS, isSourceCheckout, pairCommand, pairingTarget, PairingManager } from './pairing.js';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import { Clients } from './clients.js';
import { createPinMcpServer, devicePairing, type PairDevice } from './server.js';
import { PinStore } from './store.js';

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
      '  foveo status          Check the bridge, pairing, agents and open batches',
      '  foveo pair [flags]    Get a short pairing code, Mac link and local Chrome link',
      '  foveo devices         List paired devices on the running bridge',
      '  foveo revoke <id>     Remove one paired device immediately',
      '  foveo --daemon        Run persistent HTTP bridge + Streamable HTTP /mcp endpoint (no stdio)',
      '  foveo --setup         Print pairing token and manual MCP config snippets',
      '  foveo --print-token   Print only the local pairing token',
      '  foveo --help          Show this help message',
      '',
      'Init / Pair flags:',
      '  --dry-run                         Show detected agents and planned edits without writing files',
      '  --only <agents>                   Comma-separated list: claude-code,codex,gemini,antigravity,cursor,vscode,windsurf,claude-desktop,pi',
      '  --local                           Register this build (default in a source checkout)',
      '  --url <url>                       Bridge address for the Mac link (pair only, HTTPS or loopback)',
      '  --no-open                         Print the pairing link without opening the browser',
      '  --no-skill                        Skip installing the foveo skill',
      '  --no-pair                         Configure agents only (skip browser pairing step)',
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

function getFlagValues(args: string[], flagName: string): string[] {
  const values: string[] = [];
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i];
    if (arg === flagName) {
      const next = args[i + 1];
      if (!next || next.startsWith('-')) {
        throw new Error(`Missing value for ${flagName}`);
      }
      values.push(next);
      i += 1;
    } else if (arg.startsWith(`${flagName}=`)) {
      values.push(arg.slice(flagName.length + 1));
    }
  }
  return values;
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

async function runPairFlow(options: {
  token: string;
  baseDir: string;
  port: number;
  noOpen: boolean;
  codeTarget?: string;
}): Promise<boolean> {
  const host = BRIDGE_HOST;
  const timeoutMs = options.codeTarget ? DEFAULT_CODE_TTL_MS : DEFAULT_PAIR_TTL_MS;

  function showLinks(pairUrl: string, expiresInMs: number, code?: string): void {
    if (options.codeTarget && code) {
      const macLink = `foveo://pair?url=${encodeURIComponent(options.codeTarget)}&code=${code}`;
      process.stdout.write(`Pairing code (valid 5 min): ${code}\n1-click Mac link: ${macLink}\n`);
    }
    process.stdout.write(`Local Chrome pairing link (expires in ${Math.round(expiresInMs / 1000)}s):\n  ${pairUrl}\n`);
    if (!options.noOpen) openUrlInBrowser(pairUrl);
    process.stdout.write('Use the Chrome link on this computer only.\n');
  }

  async function reuseBridge(): Promise<boolean | undefined> {
    const existing = await requestPairNonceFromRunningBridge(host, options.port, options.token);
    if (!existing.ok) return undefined;
    process.stdout.write(`Reusing running bridge at http://${host}:${options.port}\n`);
    const code = options.codeTarget ? await requestPairCodeFromRunningBridge(host, options.port, options.token) : undefined;
    if (code === null) {
      process.stderr.write('Could not create a code. Update and restart the running bridge to enable short codes.\n');
    }
    showLinks(existing.pairUrl, existing.expiresInMs, code ?? undefined);
    return code !== null;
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
  if (options.codeTarget) process.stdout.write('Choose one pairing method. The temporary bridge stops after pairing.\n');
  showLinks(pairUrl, created.expiresInMs, options.codeTarget ? pairing.createCode().code : undefined);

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
      process.stdout.write('Paired.\n');
      return true;
    }
    if (outcome === 'timeout') {
      const source = isSourceCheckout();
      process.stdout.write(
        source
          ? `Pairing timed out. From the source folder run ${pairCommand(options.port, true)}\n`
          : `Pairing timed out. Run ${pairCommand(options.port, false)}\n`,
      );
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
  const store = new PinStore(options.baseDir);
  const bridge = await startBridge({
    store,
    token: options.token,
    port: options.port,
    publicUrl: options.publicUrl,
    targetsUrl: options.targetsUrl,
    targetsToken: options.targetsToken,
  });

  if (bridge.mode !== 'owner') {
    const reason =
      bridge.mode === 'shared'
        ? `Another Foveo bridge is already running on http://${bridge.host}:${bridge.port}.`
        : `Port ${bridge.port} is already in use by another process.`;
    process.stderr.write(`[foveo] Failed to start daemon: ${reason}\n`);
    process.exit(1);
  }

  const targetsSuffix = options.targetsUrl ? `, Targets: ${options.targetsUrl}` : '';
  process.stderr.write(
    `[foveo] Daemon listening on http://${bridge.host}:${bridge.port} (MCP: /mcp, Bridge: /pins, Pair: /pair${targetsSuffix})\n`,
  );

  let shuttingDown = false;
  const shutdown = async () => {
    if (shuttingDown) return;
    shuttingDown = true;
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

  if (args.includes('--help') || args.includes('-h') || subcommand === 'help') {
    printHelp();
    return;
  }

  const portOverride = parsePortOverride(args);
  const port = resolvePort(portOverride);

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
    const running = config && await probeExistingBridge(BRIDGE_HOST, port, config.token, 650);
    const stats = new PinStore(paths.baseDir).getStats();
    process.stdout.write([
      `Bridge: ${running ? 'running' : 'not running'} (http://${BRIDGE_HOST}:${port})`,
      `Pairing token initialized: ${config ? 'yes' : 'no'}`,
      `Installed skills: ${installedSkills().join(', ') || 'none'}`,
      `Configured agents: ${configuredAgents().join(', ') || 'none'}`,
      `Open batches: ${stats.openBatchCount}`,
      ...(config && args.includes('--print-token') ? [config.token] : []),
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
    const summary = formatInitSummary(results, { dryRun, local, port, cliPath });
    process.stdout.write(summary);

    const hasErrors = results.some((r) => r.status === 'error');
    if (dryRun || noPair) {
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
    if (!paired || hasErrors) process.exitCode = 1;
    return;
  }

  const { config, paths } = loadOrCreateConfig();

  if (subcommand === 'pair') {
    const target = getFlagValues(args, '--url').at(-1);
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

  if (args.includes('--print-token')) {
    process.stdout.write(`${config.token}\n`);
    return;
  }

  if (args.includes('--setup')) {
    printSetup(config.token, port, paths.configPath);
    return;
  }

  const targetsUrlValues = getFlagValues(args, '--targets-url');
  const targetsTokenValues = getFlagValues(args, '--targets-token');
  const targetsUrl = resolveTargetsUrl(
    targetsUrlValues.length > 0 ? targetsUrlValues[targetsUrlValues.length - 1] : undefined,
  );
  const targetsToken = resolveTargetsToken(
    targetsTokenValues.length > 0 ? targetsTokenValues[targetsTokenValues.length - 1] : undefined,
  );

  const rawUrl = getFlagValues(args, '--public-url').at(-1) ?? process.env.FOVEO_PUBLIC_URL;
  const publicUrl = rawUrl === undefined ? undefined : pairingTarget(rawUrl);
  if (args.includes('--daemon')) {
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

  const store = new PinStore(paths.baseDir);
  const clients = new Clients();
  const bridgeOptions = {
    clients,
    publicUrl,
    store,
    token: config.token,
    port,
    targetsUrl,
    targetsToken,
  };
  let currentBridge: BridgeHandle = await startBridge(bridgeOptions);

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
  let shuttingDown = false;
  let promoting = false;
  let failoverTimer: ReturnType<typeof setInterval> | undefined;

  const connectSharedClient = () => {
    if (!clientInfo) return;
    sharedFailed = false;
    const client = new Client(clientInfo);
    shared = client
      .connect(
        new StreamableHTTPClientTransport(new URL(localUrl + '/mcp'), {
          requestInit: { headers: { 'X-Foveo-Token': config.token }, redirect: 'error' },
        }),
      )
      .then(() => client);
    void shared.catch(() => {
      sharedFailed = true;
    });
  };

  const tryPromoteToOwner = async (): Promise<void> => {
    if (shuttingDown || promoting || currentBridge.mode === 'owner') return;
    promoting = true;
    try {
      const alive = await probeExistingBridge(BRIDGE_HOST, port, config.token, 650);
      if (shuttingDown) return;
      if (alive) {
        if (sharedFailed) connectSharedClient();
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
        if (failoverTimer) {
          clearInterval(failoverTimer);
          failoverTimer = undefined;
        }
        process.stderr.write(`[foveo] Promoted to bridge owner on http://${promoted.host}:${promoted.port}\n`);
      } else if (promoted.mode === 'shared') {
        currentBridge = promoted;
        connectSharedClient();
      }
    } catch {
      // Ignore transient promotion failures; next tick will retry
    } finally {
      promoting = false;
    }
  };

  if (currentBridge.mode === 'shared') {
    failoverTimer = setInterval(() => {
      void tryPromoteToOwner();
    }, 1500);
    failoverTimer.unref?.();
  }

  const handlePairDevice: PairDevice = async (pairArgs) => {
    if (currentBridge.pairing) {
      return await devicePairing(currentBridge.pairing, publicUrl ?? localUrl)(pairArgs);
    }
    await tryPromoteToOwner();
    if (currentBridge.pairing) {
      return await devicePairing(currentBridge.pairing, publicUrl ?? localUrl)(pairArgs);
    }
    if (sharedFailed) connectSharedClient();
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
      throw err;
    }
  };

  const mcpServer = createPinMcpServer(store, {
    reader: () => clients.touch(session),
    pairDevice: handlePairDevice,
  });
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
    if (failoverTimer) {
      clearInterval(failoverTimer);
      failoverTimer = undefined;
    }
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
  process.stderr.write(`[foveo] Fatal error: ${err instanceof Error ? err.message : String(err)}\n`);
  process.exit(1);
});
