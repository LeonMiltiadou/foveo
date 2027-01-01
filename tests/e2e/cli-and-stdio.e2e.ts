import { type ChildProcess, spawn } from 'node:child_process';
import { createHmac } from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { expect, test } from '@playwright/test';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import {
  getFreePort,
  makeTempDir,
  MCP_CLI_PATH,
  MINIMAL_PNG_BASE64,
  MINIMAL_PNG_DATA_URL,
  removeDirSafe,
  runBuiltCli,
  startBuiltDaemon,
  type DaemonHandle,
} from './helpers.js';

function writeJson(filePath: string, data: unknown): void {
  fs.mkdirSync(path.dirname(filePath), { recursive: true });
  fs.writeFileSync(filePath, JSON.stringify(data, null, 2) + '\n', 'utf8');
}

function sampleBridgePayload() {
  return {
    url: 'http://localhost:3000/dashboard',
    title: 'Billing Dashboard',
    viewport: { width: 1440, height: 900, dpr: 2 },
    consoleErrors: [
      {
        type: 'error',
        message: 'TypeError: Cannot read properties of undefined',
        timestamp: '2026-12-11T10:00:00.000Z',
      },
    ],
    networkErrors: [{
      method: 'GET', urlPath: 'https://private-name:private-pass@example.test/usage?private-query#private-fragment',
      timestamp: '2026-12-11T10:00:00.000Z', status: 503, statusText: 'private-reason',
      headers: { cookie: 'private-cookie' }, body: 'private-body',
    }],
    screenshotDataUrl: MINIMAL_PNG_DATA_URL,
    pins: [
      {
        id: 'pin-1',
        number: 1,
        note: 'Align CTA button vertically with heading',
        element: {
          selector: '#upgrade-btn',
          tag: 'button',
          id: 'upgrade-btn',
          classes: ['btn', 'btn-primary'],
          text: 'Upgrade Plan',
          outerHtml: '<button id="upgrade-btn" class="btn btn-primary">Upgrade Plan</button>',
          boundingBox: { x: 420, y: 180, width: 140, height: 40 },
          componentName: 'BillingHeader',
          debugSource: { fileName: 'src/components/BillingHeader.tsx', lineNumber: 42 },
          computedStyles: {
            display: 'inline-flex',
            fontSize: '14px',
            color: 'rgb(255, 255, 255)',
            backgroundColor: 'rgb(99, 102, 241)',
          },
        },
      },
      {
        id: 'pin-2',
        number: 2,
        note: 'Increase contrast on muted helper text',
        element: {
          selector: '.pricing-note',
          tag: 'p',
          classes: ['pricing-note'],
          text: 'Billed annually',
          outerHtml: '<p class="pricing-note">Billed annually</p>',
          boundingBox: { x: 420, y: 230, width: 120, height: 18 },
          computedStyles: {
            color: 'rgb(148, 163, 184)',
            fontSize: '12px',
          },
        },
      },
    ],
  };
}

test.describe('Real Built CLI (init/pair/flags) & Stdio MCP E2E', () => {
  let tempRoot: string;
  let daemon: DaemonHandle | null = null;

  test.beforeEach(() => {
    tempRoot = makeTempDir('fvo-e2e-cli-');
  });

  test.afterEach(async () => {
    if (daemon) {
      await daemon.stop().catch(() => {});
      daemon = null;
    }
    removeDirSafe(tempRoot);
  });

  test('built CLI `init --no-open` configures all supported agents idempotently, preserves unrelated settings and 0600 permissions, and reuses a running bridge', async () => {
    const home = path.join(tempRoot, 'home');
    const storeDir = path.join(tempRoot, 'store');
    const xdgConfigHome = path.join(home, '.config');
    fs.mkdirSync(home, { recursive: true });

    // Seed pre-existing configs across Claude Code, Codex, Gemini, Antigravity, Cursor, Windsurf, Claude Desktop, and Pi
    writeJson(path.join(home, '.claude.json'), {
      theme: 'dark',
      mcpServers: {
        otherServer: { type: 'stdio', command: 'node', args: ['other.js'] },
      },
    });

    const codexPath = path.join(home, '.codex', 'config.toml');
    fs.mkdirSync(path.dirname(codexPath), { recursive: true });
    fs.writeFileSync(
      codexPath,
      [
        '# User Codex config',
        'model = "gpt-5.4"',
        '',
        '[mcp_servers.existing_tool]',
        'command = "npx"',
        'args = ["-y", "existing-tool"]',
        '',
      ].join('\n'),
      { encoding: 'utf8', mode: 0o600 },
    );

    writeJson(path.join(home, '.gemini', 'settings.json'), {
      selectedAuthType: 'oauth',
      mcpServers: { keepMe: { command: 'echo', args: ['ok'] } },
    });
    writeJson(path.join(home, '.gemini', 'antigravity', 'mcp_config.json'), {
      mcpServers: { existingAg: { command: 'ag', args: [] } },
    });

    const cursorPath = path.join(home, '.cursor', 'mcp.json');
    writeJson(cursorPath, {
      mcpServers: { cursorTool: { command: 'cursor-mcp', args: [] } },
    });
    fs.chmodSync(cursorPath, 0o600);

    writeJson(path.join(home, '.codeium', 'windsurf', 'mcp_config.json'), {
      mcpServers: { wsTool: { command: 'ws-mcp', args: [] } },
    });

    const claudeDesktopPath =
      process.platform === 'darwin'
        ? path.join(home, 'Library', 'Application Support', 'Claude', 'claude_desktop_config.json')
        : path.join(xdgConfigHome, 'Claude', 'claude_desktop_config.json');
    writeJson(claudeDesktopPath, {
      globalShortcut: 'Ctrl+Space',
      mcpServers: { desktopTool: { command: 'desktop-mcp', args: [] } },
    });

    writeJson(path.join(home, '.pi', 'agent', 'mcp.json'), {
      mcpServers: { piTool: { command: 'pi-mcp', args: [] } },
    });

    const port = await getFreePort();
    const cliEnv = {
      FOVEO_PORT: String(port),
      HOME: home,
      USERPROFILE: home,
      XDG_CONFIG_HOME: xdgConfigHome,
      APPDATA: xdgConfigHome,
      FOVEO_DIR: storeDir,
    };

    // 1. --dry-run must not write or modify any files
    const dryRun = await runBuiltCli(['init', '--dry-run', '--local', '--only', 'codex,pi'], cliEnv);
    expect(dryRun.code).toBe(0);
    expect(dryRun.stdout.toLowerCase()).toContain('dry run');
    expect(fs.readFileSync(codexPath, 'utf8')).not.toContain('foveo');

    const skills = ['.claude', '.codex', '.gemini', '.gemini/config', '.cursor', '.pi/agent']
      .map(root => path.join(home, root, 'skills', 'foveo', 'SKILL.md'));
    expect(dryRun.stdout).toContain('Skill: would install');
    expect(dryRun.stdout).toContain(skills[1]);
    expect(dryRun.stdout).not.toContain(skills[0]);
    expect(skills.some(file => fs.existsSync(file))).toBe(false);
    const unrelated = path.join(path.dirname(skills[1]), 'notes.txt');
    fs.mkdirSync(path.dirname(unrelated), { recursive: true });
    fs.writeFileSync(unrelated, 'keep');
    const skipped = await runBuiltCli(['init', '--no-pair', '--no-skill'], cliEnv);
    expect(skipped.code).toBe(0);
    expect(skills.some(file => fs.existsSync(file))).toBe(false);

    const gemini = await runBuiltCli(['init', '--only', 'gemini', '--no-pair', '--verbose'], cliEnv);
    expect(gemini.code).toBe(0);
    expect(gemini.stdout).toContain(skills[2]);
    // --only gemini also configures Antigravity when detected.
    expect(gemini.stdout).toContain(skills[3]);
    expect(fs.existsSync(skills[1])).toBe(false);

    // 2. Start a real daemon on an ephemeral port and run `init --no-open --port <port>`
    daemon = await startBuiltDaemon({ port, storeDir, homeDir: home });

    const firstInit = await runBuiltCli(['init', '--no-open', '--port', String(port)], cliEnv);
    expect(firstInit.code).toBe(0);
    // The plain summary keeps plumbing out of the way; --verbose shows the server command.
    expect(firstInit.stdout).not.toContain('Server command:');
    expect(firstInit.stdout).toContain(`Hub already running at http://127.0.0.1:${port}`);
    expect(firstInit.stdout).toContain('reload Cursor');
    expect(firstInit.stdout).not.toMatch(/\x1b\[/);
    const verbose = await runBuiltCli(['init', '--no-open', '--no-pair', '--verbose', '--port', String(port)], cliEnv);
    expect(verbose.stdout).toContain(`Server command: node ${MCP_CLI_PATH} --port ${port}`);
    // Colour only when asked for, and never when NO_COLOR is set.
    const colored = await runBuiltCli(['status', '--port', String(port)], { ...cliEnv, FORCE_COLOR: '1', NO_COLOR: undefined });
    expect(colored.stdout).toMatch(/\x1b\[/);
    const noColor = await runBuiltCli(['status', '--port', String(port)], { ...cliEnv, FORCE_COLOR: '1', NO_COLOR: '1' });
    expect(noColor.stdout).not.toMatch(/\x1b\[/);
    const status = await runBuiltCli(['status', '--port', String(port)], cliEnv);
    expect(status.code).toBe(0);
    expect(status.stdout.includes(daemon.token)).toBe(false);
    expect(status.stdout).toMatch(new RegExp(`Hub +running +127\\.0\\.0\\.1:${port}`));
    expect(status.stdout).toMatch(/Pairing +ready/);
    expect(status.stdout).toMatch(/Agents +8 ready +Claude Code, Codex CLI, Gemini CLI, Antigravity, Cursor, Windsurf, Claude Desktop, Pi/);
    expect(status.stdout).toMatch(/Skills +6 installed +Claude Code, Codex CLI, Gemini CLI, Antigravity, Cursor, Pi/);
    const statusJson = JSON.parse((await runBuiltCli(['status', '--json', '--port', String(port)], cliEnv)).stdout);
    expect(statusJson).toMatchObject({ hub: { running: true }, pairing: { ready: true } });
    expect(statusJson.agents).toHaveLength(8);
    const bundled = fs.readFileSync('packages/mcp/SKILL.md', 'utf8');
    expect(bundled).toContain('name: foveo');
    expect(bundled).toContain('get_pins');
    expect(bundled).toContain('resolve_pins');
    for (const file of skills) expect(fs.readFileSync(file, 'utf8')).toBe(bundled);
    const modified = skills.map(file => fs.statSync(file).mtimeMs);
    const pairMatch = new RegExp(`http://127\\.0\\.0\\.1:${port}/pair#([a-f0-9]{32})`).exec(firstInit.stdout);
    expect(pairMatch).toBeTruthy();

    // Verify the printed pairing nonce actually redeems on the running daemon
    const redeemRes = await fetch(`http://127.0.0.1:${port}/pair/redeem`, {
      method: 'POST',
      headers: {
        Origin: 'chrome-extension://abcdefghijklmnopabcdefghijklmnop',
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ nonce: pairMatch![1] }),
    });
    expect(redeemRes.status).toBe(200);
    const redeemed = (await redeemRes.json()) as { ok: boolean; token: string };
    expect(redeemed.ok).toBe(true);
    expect(redeemed.token).toBe(daemon.token);

    // Verify all 8 agents were configured cleanly while preserving unrelated entries
    const expectedArgs = [MCP_CLI_PATH, '--port', String(port)];

    const claudeJson = JSON.parse(fs.readFileSync(path.join(home, '.claude.json'), 'utf8'));
    expect(claudeJson.theme).toBe('dark');
    expect(claudeJson.mcpServers.otherServer).toEqual({ type: 'stdio', command: 'node', args: ['other.js'] });
    expect(claudeJson.mcpServers['foveo']).toEqual({ type: 'stdio', command: 'node', args: expectedArgs });

    const codexToml = fs.readFileSync(codexPath, 'utf8');
    expect(codexToml).toContain('# User Codex config');
    expect(codexToml).toContain('model = "gpt-5.4"');
    expect(codexToml).toContain('[mcp_servers.existing_tool]');
    expect(codexToml).toContain('[mcp_servers.foveo]');
    expect(codexToml).toContain(`args = [${JSON.stringify(MCP_CLI_PATH)}, "--port", "${port}"]`);
    if (process.platform !== 'win32') expect(fs.statSync(codexPath).mode & 0o777).toBe(0o600);

    const geminiJson = JSON.parse(fs.readFileSync(path.join(home, '.gemini', 'settings.json'), 'utf8'));
    expect(geminiJson.selectedAuthType).toBe('oauth');
    expect(geminiJson.mcpServers.keepMe).toEqual({ command: 'echo', args: ['ok'] });
    expect(geminiJson.mcpServers['foveo']).toEqual({ command: 'node', args: expectedArgs });

    const agJson = JSON.parse(fs.readFileSync(path.join(home, '.gemini', 'antigravity', 'mcp_config.json'), 'utf8'));
    expect(agJson.mcpServers.existingAg).toBeTruthy();
    expect(agJson.mcpServers['foveo']).toEqual({ command: 'node', args: expectedArgs });

    const cursorJson = JSON.parse(fs.readFileSync(cursorPath, 'utf8'));
    expect(cursorJson.mcpServers.cursorTool).toBeTruthy();
    expect(cursorJson.mcpServers['foveo']).toEqual({ command: 'node', args: expectedArgs });
    if (process.platform !== 'win32') expect(fs.statSync(cursorPath).mode & 0o777).toBe(0o600);

    const windsurfJson = JSON.parse(
      fs.readFileSync(path.join(home, '.codeium', 'windsurf', 'mcp_config.json'), 'utf8'),
    );
    expect(windsurfJson.mcpServers.wsTool).toBeTruthy();
    expect(windsurfJson.mcpServers['foveo']).toEqual({ command: 'node', args: expectedArgs });

    const desktopJson = JSON.parse(fs.readFileSync(claudeDesktopPath, 'utf8'));
    expect(desktopJson.globalShortcut).toBe('Ctrl+Space');
    expect(desktopJson.mcpServers.desktopTool).toBeTruthy();
    expect(desktopJson.mcpServers['foveo']).toEqual({ command: 'node', args: expectedArgs });

    const piJson = JSON.parse(fs.readFileSync(path.join(home, '.pi', 'agent', 'mcp.json'), 'utf8'));
    expect(piJson.mcpServers.piTool).toBeTruthy();
    expect(piJson.mcpServers['foveo']).toEqual({ command: 'node', args: expectedArgs });

    // 3. Re-running `init` is strictly idempotent
    const secondInit = await runBuiltCli(['init', '--no-open', '--no-pair', '--port', String(port)], cliEnv);
    expect(secondInit.code).toBe(0);
    expect(secondInit.stdout).toMatch(/Codex CLI +already connected/);
    expect(secondInit.stdout).not.toMatch(/ {2}connected$/m);
    expect(fs.readFileSync(codexPath, 'utf8')).toBe(codexToml);

    expect(skills.map(file => fs.statSync(file).mtimeMs)).toEqual(modified);
    expect(fs.readFileSync(unrelated, 'utf8')).toBe('keep');
    fs.writeFileSync(skills[1], 'custom instructions');
    const custom = await runBuiltCli(['init', '--only', 'codex', '--no-pair', '--port', String(port)], cliEnv);
    expect(custom.stdout).toContain('kept existing file');
    expect(fs.readFileSync(skills[1], 'utf8')).toBe('custom instructions');

    // 4. --print-token and --setup CLI flags output the daemon's real token
    const tokenRes = await runBuiltCli(['--print-token'], cliEnv);
    expect(tokenRes.code).toBe(0);
    expect(tokenRes.stdout.trim()).toBe(daemon.token);

    const setupRes = await runBuiltCli(['--setup', '--port', String(port)], cliEnv);
    expect(setupRes.code).toBe(0);
    expect(setupRes.stdout.includes(daemon.token)).toBe(true);
    expect(setupRes.stdout.replaceAll(MCP_CLI_PATH, '<cli>').includes('npx')).toBe(false);
    expect(setupRes.stdout.includes(JSON.stringify(MCP_CLI_PATH))).toBe(true);
    expect(setupRes.stdout).toContain(`http://127.0.0.1:${port}/mcp`);

    // 5. Malformed JSON config is preserved untouched and exits non-zero
    const brokenHome = path.join(tempRoot, 'broken-home');
    const brokenCursor = path.join(brokenHome, '.cursor', 'mcp.json');
    fs.mkdirSync(path.dirname(brokenCursor), { recursive: true });
    fs.writeFileSync(brokenCursor, '{ broken json', 'utf8');
    const brokenRes = await runBuiltCli(['init', '--no-pair', '--only', 'cursor'], {
      ...cliEnv,
      HOME: brokenHome,
      USERPROFILE: brokenHome,
    });
    expect(brokenRes.code).toBe(1);
    expect(fs.readFileSync(brokenCursor, 'utf8')).toBe('{ broken json');
  });

  test('built stdio MCP server serves get_pins/resolve_pins/clear_pins, enforces HTTP bridge security, and shares disk store cleanly across concurrent processes', async () => {
    const home = path.join(tempRoot, 'stdio-home');
    const storeDir = path.join(tempRoot, 'stdio-store');
    fs.mkdirSync(home, { recursive: true });
    const port = await getFreePort();
    const baseUrl = `http://127.0.0.1:${port}`;

    const env = {
      ...process.env,
      HOME: home,
      USERPROFILE: home,
      FOVEO_DIR: storeDir,
      FOVEO_PORT: String(port),
    };

    const transport1 = new StdioClientTransport({
      command: process.execPath,
      args: [MCP_CLI_PATH],
      env,
      stderr: 'pipe',
    });
    const client1 = new Client({ name: 'stdio-client-1', version: '1.0.0' });
    await client1.connect(transport1);

    let client2: Client | null = null;

    try {
      const tools1 = await client1.listTools();
      expect(tools1.tools.map((t) => t.name).sort()).toEqual(['clear_pins', 'get_pins', 'pair_device', 'resolve_pins']);

      // Verify config.json was created with strict 0600 permissions
      const configPath = path.join(storeDir, 'config.json');
      expect(fs.existsSync(configPath)).toBe(true);
      if (process.platform !== 'win32') expect(fs.statSync(configPath).mode & 0o777).toBe(0o600);
      const token = (JSON.parse(fs.readFileSync(configPath, 'utf8')) as { token: string }).token;
      expect(token.length).toBeGreaterThanOrEqual(24);

      // Verify HTTP bridge security: 401 without token, 403 for web origin, 400 for malformed target
      expect((await fetch(`${baseUrl}/health`)).status).toBe(401);
      expect(
        (
          await fetch(`${baseUrl}/health`, {
            headers: { Origin: 'https://evil.example', 'X-Foveo-Token': token },
          })
        ).status,
      ).toBe(403);

      const malformedStatus = await new Promise<number>((resolve, reject) => {
        const req = http.request({ host: '127.0.0.1', port, path: '//%zz', method: 'GET' }, (res) => {
          res.resume();
          resolve(res.statusCode ?? 0);
        });
        req.on('error', reject);
        req.end();
      });
      expect(malformedStatus).toBe(400);

      // Push pins + PNG via live bridge with chrome-extension origin
      const extOrigin = 'chrome-extension://abcdefghijklmnopabcdefghijklmnop';
      const postRes = await fetch(`${baseUrl}/pins`, {
        method: 'POST',
        headers: {
          Origin: extOrigin,
          'Content-Type': 'application/json',
          'X-Foveo-Token': token,
        },
        body: JSON.stringify(sampleBridgePayload()),
      });
      expect(postRes.status).toBe(201);
      expect(await postRes.text()).not.toContain('private-');
      expect(postRes.headers.get('access-control-allow-origin')).toBe(extOrigin);

      // Client 1 reads pins + PNG over stdio MCP
      const get1 = await client1.callTool({
        name: 'get_pins',
        arguments: { status: 'open', includeScreenshot: true },
      });
      const content1 = get1.content as Array<{ type: string; text?: string; data?: string; mimeType?: string }>;
      expect(content1).toHaveLength(2);
      expect(content1[0].text).toContain('Align CTA button vertically with heading');
      expect(content1[0].text).toContain('BillingHeader');
      expect(content1[0].text).toContain('GET https://example.test/usage (503)');
      expect(JSON.stringify(get1)).not.toContain('private-');
      expect(content1[0].text).toContain('TypeError: Cannot read properties of undefined');
      expect(content1[1]).toEqual({
        type: 'image',
        data: MINIMAL_PNG_BASE64,
        mimeType: 'image/png',
      });

      // Spawn a SECOND concurrent stdio MCP process targeting the SAME port and store dir
      const transport2 = new StdioClientTransport({
        command: process.execPath,
        args: [MCP_CLI_PATH],
        env,
        stderr: 'pipe',
      });
      let stderr2 = '';
      transport2.stderr?.on('data', (chunk: Buffer) => {
        stderr2 += chunk.toString('utf8');
      });

      client2 = new Client({ name: 'stdio-client-2', version: '1.0.0' });
      await client2.connect(transport2);

      // Verify second process degraded cleanly into shared mode without EADDRINUSE crash
      const tools2 = await client2.listTools();
      expect(tools2.tools.map((t) => t.name).sort()).toEqual(['clear_pins', 'get_pins', 'pair_device', 'resolve_pins']);
      expect(stderr2).toContain('Sharing existing bridge');

      const invitation = await client2.callTool({ name: 'pair_device', arguments: { label: 'Second editor' } });
      const link = (invitation.content as { text: string }[])[0].text.match(/foveo:\/\/pair\?\S+/);
      expect(Boolean(link)).toBe(true);
      const exchange = await fetch(baseUrl + '/pair/redeem', {
        method: 'POST', body: JSON.stringify({ code: new URL(link![0]).searchParams.get('code') }),
      });
      expect(exchange.status).toBe(200);
      expect((await exchange.json()).token === token).toBe(false);
      const adminHeaders = { 'X-Foveo-Token': token };
      const health = await (await fetch(baseUrl + '/health', { headers: adminHeaders })).json();
      expect(health.connectedClients.map((c: { name: string }) => c.name).sort()).toEqual(['stdio-client-1', 'stdio-client-2']);
      const receipts = await (await fetch(baseUrl + '/batches', { headers: adminHeaders })).json();
      expect(receipts.batches[0]).toMatchObject({ status: 'read', readBy: 'stdio-client-1' });

      // Second process sees the pins stored by the first process and resolves pin-1
      const get2 = await client2.callTool({
        name: 'get_pins',
        arguments: { status: 'open', includeScreenshot: false },
      });
      expect((get2.content as Array<{ text?: string }>)[0]?.text).toContain('Align CTA button vertically with heading');

      const resolve2 = await client2.callTool({
        name: 'resolve_pins',
        arguments: { pinIds: ['pin-1'], resolution: 'Resolved by concurrent stdio session' },
      });
      expect((resolve2.content as Array<{ text?: string }>)[0]?.text).toContain('Resolved 1 pin');

      // First process's HTTP bridge reflects the shared disk update immediately
      const healthRes = await fetch(`${baseUrl}/health`, {
        headers: { 'X-Foveo-Token': token },
      });
      const stats = (await healthRes.json()) as { openCount: number; resolvedCount: number };
      expect(stats.openCount).toBe(1);
      expect(stats.resolvedCount).toBe(1);

      // Clear pins from client 1 and verify captures/ directory is wiped
      const clear1 = await client1.callTool({ name: 'clear_pins', arguments: {} });
      expect((clear1.content as Array<{ text?: string }>)[0]?.text).toContain('Cleared 2 pins');
      expect(fs.readdirSync(path.join(storeDir, 'captures'))).toEqual([]);
    } finally {
      if (client2) {
        await client2.close().catch(() => {});
      }
      await client1.close().catch(() => {});
    }
  });
});

test('status on a clean machine is read-only and init offers usable JSON without agents', async () => {
  const root = makeTempDir('fvo-clean-');
  try {
    const port = String(await getFreePort());
    const env = {
      HOME: root, USERPROFILE: root, APPDATA: root, XDG_CONFIG_HOME: root, PATH: root,
      FOVEO_DIR: path.join(root, 'store'), FOVEO_PORT: port,
    };
    const status = await runBuiltCli(['status'], env);
    expect(status.code).toBe(0);
    expect(status.stdout).toMatch(/Hub +not running/);
    expect(status.stdout).toMatch(/Pairing +not set up/);
    expect(status.stdout).toMatch(/Agents +none/);
    expect(status.stdout).toMatch(/Pins +all clear/);
    expect(status.stdout).toContain('Next · run npx foveo init');
    expect(fs.readdirSync(root)).toEqual([]);
    const setup = await runBuiltCli(['init', '--no-pair'], env);
    expect(setup.code).toBe(0);
    const json = JSON.parse(setup.stdout.slice(setup.stdout.indexOf('{')));
    expect(json.mcpServers['foveo']).toEqual({ command: 'node', args: [MCP_CLI_PATH, '--port', port] });
  } finally {
    removeDirSafe(root);
  }
});

test('init preserves httpUrl, serverUrl, and Mac native foveo-mcp entries without corruption, detects VS Code, and prints bridge auto-start note', async () => {
  const home = makeTempDir('fvo-init-preserve-');
  try {
    const port = await getFreePort();
    const cliEnv: Record<string, string> = {
      HOME: home,
      USERPROFILE: home,
      APPDATA: path.join(home, 'AppData', 'Roaming'),
      XDG_CONFIG_HOME: path.join(home, '.config'),
      PATH: home,
      FOVEO_DIR: path.join(home, 'store'),
      FOVEO_PORT: String(port),
    };

    // Seed Gemini with httpUrl + headers, Windsurf with serverUrl + headers,
    // Cursor with Mac native foveo-mcp, Codex with Foveo.app, and VS Code user dir.
    const geminiPath = path.join(home, '.gemini', 'settings.json');
    fs.mkdirSync(path.dirname(geminiPath), { recursive: true });
    const geminiOrig = {
      mcpServers: {
        foveo: { httpUrl: 'http://127.0.0.1:47832/mcp', headers: { Authorization: 'Bearer secret' } },
      },
    };
    fs.writeFileSync(geminiPath, JSON.stringify(geminiOrig, null, 2), 'utf8');

    const windsurfPath = path.join(home, '.codeium', 'windsurf', 'mcp_config.json');
    fs.mkdirSync(path.dirname(windsurfPath), { recursive: true });
    const windsurfOrig = {
      mcpServers: {
        foveo: { serverUrl: 'http://127.0.0.1:47832/mcp', headers: { 'X-Foveo-Token': 'secret' } },
      },
    };
    fs.writeFileSync(windsurfPath, JSON.stringify(windsurfOrig, null, 2), 'utf8');

    const cursorPath = path.join(home, '.cursor', 'mcp.json');
    fs.mkdirSync(path.dirname(cursorPath), { recursive: true });
    const cursorOrig = {
      mcpServers: {
        foveo: { command: '/Applications/Foveo.app/Contents/MacOS/foveo-mcp', args: [] },
      },
    };
    fs.writeFileSync(cursorPath, JSON.stringify(cursorOrig, null, 2), 'utf8');

    const codexPath = path.join(home, '.codex', 'config.toml');
    fs.mkdirSync(path.dirname(codexPath), { recursive: true });
    const codexOrig = '[mcp_servers.foveo]\ncommand = "/Applications/Foveo.app/Contents/MacOS/foveo-mcp"\nargs = []\n';
    fs.writeFileSync(codexPath, codexOrig, 'utf8');

    const vscodeDir =
      process.platform === 'darwin'
        ? path.join(home, 'Library', 'Application Support', 'Code', 'User')
        : process.platform === 'win32'
          ? path.join(cliEnv.APPDATA, 'Code', 'User')
          : path.join(cliEnv.XDG_CONFIG_HOME, 'Code', 'User');
    fs.mkdirSync(vscodeDir, { recursive: true });
    const vscodePath = path.join(vscodeDir, 'mcp.json');
    // Seed VS Code mcp.json with JSONC comments and trailing commas
    fs.writeFileSync(
      vscodePath,
      '{\n  // Existing user MCP server\n  "servers": {\n    "existing": { "type": "stdio", "command": "echo", "args": ["hi"], },\n  },\n}\n',
      'utf8',
    );

    const res = await runBuiltCli(['init', '--no-pair', '--no-skill', '--port', String(port)], cliEnv);
    expect(res.code).toBe(0);
    expect(res.stdout).toContain('VS Code');
    expect(res.stdout).toContain('The hub starts by itself whenever your agent runs. Check it any time with foveo status.');

    // Existing HTTP and Mac native entries must remain untouched and uncorrupted
    expect(JSON.parse(fs.readFileSync(geminiPath, 'utf8'))).toEqual(geminiOrig);
    expect(JSON.parse(fs.readFileSync(windsurfPath, 'utf8'))).toEqual(windsurfOrig);
    expect(JSON.parse(fs.readFileSync(cursorPath, 'utf8'))).toEqual(cursorOrig);
    expect(fs.readFileSync(codexPath, 'utf8')).toBe(codexOrig);

    // VS Code uses top-level "servers" with lowercase "foveo" and type: "stdio"
    const vscodeJson = JSON.parse(fs.readFileSync(vscodePath, 'utf8'));
    expect(vscodeJson.servers.foveo).toEqual({
      type: 'stdio',
      command: 'node',
      args: [MCP_CLI_PATH, '--port', String(port)],
    });

    // `status` detects VS Code among configured agents
    const status = await runBuiltCli(['status', '--port', String(port)], cliEnv);
    expect(status.code).toBe(0);
    expect(status.stdout).toContain('VS Code');
  } finally {
    removeDirSafe(home);
  }
});

test('shared stdio session promotes to bridge owner when the original owner exits', async () => {
  const temp = makeTempDir('fvo-failover-');
  const storeDir = path.join(temp, 'store');
  const port = await getFreePort();
  const baseUrl = `http://127.0.0.1:${port}`;
  const env = {
    ...process.env,
    FOVEO_DIR: storeDir,
    FOVEO_PORT: String(port),
    FOVEO_FAILOVER_POLL_MS: '500',
  };

  const client1 = new Client({ name: 'owner-window', version: '1.0.0' });
  const client2 = new Client({ name: 'shared-window', version: '1.0.0' });
  try {
    await client1.connect(
      new StdioClientTransport({
        command: process.execPath,
        args: [MCP_CLI_PATH, '--port', String(port)],
        env,
        stderr: 'pipe',
      }),
    );
    const token = (JSON.parse(fs.readFileSync(path.join(storeDir, 'config.json'), 'utf8')) as { token: string }).token;

    const transport2 = new StdioClientTransport({
      command: process.execPath,
      args: [MCP_CLI_PATH, '--port', String(port)],
      env,
      stderr: 'pipe',
    });
    let stderr2 = '';
    transport2.stderr?.on('data', (chunk: Buffer | string) => {
      stderr2 += chunk.toString();
    });
    await client2.connect(transport2);
    expect(stderr2).toContain('Sharing existing bridge');

    // Close the first (owner) session; the second session should promote itself to owner
    await client1.close();
    await expect
      .poll(
        async () => {
          try {
            const res = await fetch(`${baseUrl}/health`, { headers: { 'X-Foveo-Token': token } });
            return res.status;
          } catch {
            return 0;
          }
        },
        { timeout: 10_000 },
      )
      .toBe(200);
    expect(stderr2).toContain('Promoted to bridge owner');
  } finally {
    await client2.close().catch(() => {});
    await client1.close().catch(() => {});
    removeDirSafe(temp);
  }
});

test('a daemon gets its port back from the agent sessions that took it, and they carry on through it', async () => {
  const temp = makeTempDir('fvo-step-aside-');
  const storeDir = path.join(temp, 'store');
  const port = await getFreePort();
  const env = { ...process.env, FOVEO_DIR: storeDir, FOVEO_PORT: String(port) };
  const clients: Client[] = [];
  let daemon: ChildProcess | undefined;
  try {
    fs.mkdirSync(storeDir, { recursive: true });
    fs.writeFileSync(path.join(storeDir, 'hands.json'), JSON.stringify({ enabled: true }), { mode: 0o600 });
    let stderr = '';
    for (const name of ['first-window', 'second-window', 'third-window']) {
      const transport = new StdioClientTransport({ command: process.execPath, args: [MCP_CLI_PATH, '--port', String(port)], env, stderr: 'pipe' });
      transport.stderr?.on('data', (chunk: Buffer | string) => { stderr += chunk.toString(); });
      const client = new Client({ name, version: '1.0.0' });
      clients.push(client);
      await client.connect(transport);
    }
    expect(stderr).toContain('Bridge listening');

    let said = '';
    const start = () => {
      const child = spawn(process.execPath, [MCP_CLI_PATH, '--daemon', '--port', String(port)], { env, stdio: ['ignore', 'ignore', 'pipe'] });
      child.stderr!.on('data', (chunk: Buffer) => { said += chunk.toString(); });
      return child;
    };
    daemon = start();
    await expect.poll(() => said, { timeout: 12_000 }).toContain('Daemon listening');
    expect(stderr).toContain('to a Foveo daemon');

    // The daemon knows a session by name from its first Hands call on, not only once it next looks at the port.
    const { token } = JSON.parse(fs.readFileSync(path.join(storeDir, 'config.json'), 'utf8')) as { token: string };
    const known = async () => {
      const health = await (await fetch(`http://127.0.0.1:${port}/health`, { headers: { 'X-Foveo-Token': token } })).json() as { connectedClients: { name: string }[] };
      return health.connectedClients.map(({ name }) => name).sort();
    };
    expect((await clients[2].callTool({ name: 'hands_status', arguments: {} })).isError).toBeFalsy();
    expect(await known()).toContain('third-window');

    // The sessions keep their tools, those that go through the bridge included, and leave the daemon its port.
    for (const client of clients) {
      expect((await client.callTool({ name: 'get_pins', arguments: {} })).isError).toBeFalsy();
      await expect.poll(async () => (await client.callTool({ name: 'pair_device', arguments: {} })).isError ?? false, { timeout: 8_000 }).toBe(false);
    }

    // The daemon knows every one of them by name, not only the one that had the port.
    await expect.poll(known, { timeout: 8_000 }).toEqual(['first-window', 'second-window', 'third-window']);

    // One daemon never takes the port from another.
    said = '';
    const second = start();
    const code = await new Promise((resolve) => second.once('exit', resolve));
    expect([code, said]).toEqual([1, expect.stringContaining('Another Foveo bridge is already running')]);
    expect(daemon.exitCode).toBeNull();
  } finally {
    for (const client of clients) await client.close().catch(() => {});
    daemon?.kill();
    removeDirSafe(temp);
  }
});

test('an agent session keeps the port while its Hands work could still be asked about', async () => {
  const temp = makeTempDir('fvo-hands-keeps-');
  const storeDir = path.join(temp, 'store');
  const port = await getFreePort();
  const env = { ...process.env, FOVEO_DIR: storeDir, FOVEO_PORT: String(port) };
  const client = new Client({ name: 'hands-window', version: '1.0.0' });
  let polling = true;
  try {
    fs.mkdirSync(storeDir, { recursive: true });
    fs.writeFileSync(path.join(storeDir, 'hands.json'), JSON.stringify({ enabled: true }), { mode: 0o600 });
    await client.connect(new StdioClientTransport({ command: process.execPath, args: [MCP_CLI_PATH, '--port', String(port)], env, stderr: 'pipe' }));
    const admin = JSON.parse(fs.readFileSync(path.join(storeDir, 'config.json'), 'utf8')).token as string;
    const call = async (route: string, body?: unknown, token = admin) => {
      const response = await fetch(`http://127.0.0.1:${port}/v1/hands/${route}`, {
        method: body ? 'POST' : 'GET',
        headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
        ...(body ? { body: JSON.stringify(body) } : {}),
      });
      return await response.json() as Record<string, any>;
    };
    const mac = (await call('tokens', { scopes: ['hands:executor'], surface: 'mac', label: 'loopback' })).token as string;
    const binding = { surface: 'mac', window: 7, app: 'Notes', bundle: 'com.example.notes' };
    let runs = 0;
    let finish = () => {};
    const finished = new Promise<void>((resolve) => { finish = resolve; });
    void (async () => {
      while (polling) {
        const command = await call('executor/poll?surface=mac&label=Loopback', undefined, mac).catch(() => undefined);
        if (!command) continue;
        const done = (result: unknown) => call('executor/result', { command_id: command.id, ok: true, result }, mac);
        if (command.kind === 'preview') await done({ generation: 1, binding, steps: [{ i: 1, resolved: 'now', tier: 'read' }] });
        if (command.kind === 'run') {
          runs++;
          void finished.then(() => done({ status: 'done', steps: [{ i: 1, status: 'ok', ms: 1 }] }));
        }
      }
    })();
    const daemon = async () => {
      const child = spawn(process.execPath, [MCP_CLI_PATH, '--daemon', '--port', String(port)], { env, stdio: 'ignore', timeout: 5_000 });
      return await new Promise((resolve) => child.once('exit', resolve));
    };
    await call('executor/event', { kind: 'targets', targets: [{ id: 'window:7', surface: 'mac', app: 'Notes', on_screen: true }] }, mac);
    const plan = { intent: 'Wait', target: 'window:7', request_id: 'once', finish: 'none', steps: [{ do: 'wait', ms: 10 }] };
    const first = await call('plans', plan);
    await expect.poll(() => runs, { message: JSON.stringify(first) }).toBe(1);
    expect(await daemon()).toBe(1);
    finish();
    await expect.poll(async () => (await call(`plans/${first.plan_id}`)).status).toBe('done');
    // Its caller may have missed the answer. Asked again, only this session knows it ran.
    expect(await daemon()).toBe(1);
    expect((await call('plans', plan)).plan_id).toBe(first.plan_id);
    expect(runs).toBe(1);
  } finally {
    polling = false;
    await client.close().catch(() => {});
    removeDirSafe(temp);
  }
});

test('a daemon never shows its token to a stranger on its port', async () => {
  const temp = makeTempDir('fvo-stranger-');
  const storeDir = path.join(temp, 'store');
  const port = await getFreePort();
  const env = { ...process.env, FOVEO_DIR: storeDir, FOVEO_PORT: String(port) };
  const heard: string[] = [];
  let proof: string | undefined;
  // It passes for Foveo by asking the real bridge to prove itself, then says yes to everything.
  const stranger = http.createServer((req, res) => {
    heard.push(JSON.stringify([req.url, req.headers]));
    req.on('data', (chunk: Buffer) => heard.push(chunk.toString()));
    const challenge = new URL(req.url!, 'http://x').searchParams.get('challenge');
    const { token } = JSON.parse(fs.readFileSync(path.join(storeDir, 'config.json'), 'utf8')) as { token: string };
    if (challenge) proof = createHmac('sha256', token).update(`foveo-identify:${challenge}`).digest('hex');
    res.setHeader('Content-Type', 'application/json');
    res.end(JSON.stringify({ ok: true, service: 'foveo', proof }));
  });
  try {
    await new Promise<void>((resolve) => stranger.listen(port, '127.0.0.1', resolve));
    const child = spawn(process.execPath, [MCP_CLI_PATH, '--daemon', '--port', String(port)], { env, stdio: 'ignore', timeout: 20_000 });
    expect(await new Promise((resolve) => child.once('exit', resolve))).toBe(1);
    const { token } = JSON.parse(fs.readFileSync(path.join(storeDir, 'config.json'), 'utf8')) as { token: string };
    expect(heard.some((line) => line.includes('/bridge/step-aside'))).toBe(true);
    expect(heard.filter((line) => line.includes(token))).toEqual([]);
  } finally {
    stranger.close();
    removeDirSafe(temp);
  }
});

test('a daemon takes a port whose holder closes before saying who it is', async () => {
  const temp = makeTempDir('fvo-leaving-');
  const port = await getFreePort();
  const env = { ...process.env, FOVEO_DIR: path.join(temp, 'store'), FOVEO_PORT: String(port) };
  let asked = 0;
  const leaving = http.createServer((req) => { asked++; leaving.close(); req.socket.destroy(); });
  let daemon: ChildProcess | undefined;
  try {
    await new Promise<void>((resolve) => leaving.listen(port, '127.0.0.1', resolve));
    let said = '';
    daemon = spawn(process.execPath, [MCP_CLI_PATH, '--daemon', '--port', String(port)], { env, stdio: ['ignore', 'ignore', 'pipe'] });
    daemon.stderr!.on('data', (chunk: Buffer) => { said += chunk.toString(); });
    await expect.poll(() => said, { timeout: 12_000 }).toMatch(/Daemon listening|Failed to start/);
    expect(asked).toBe(1);
    expect(said).toContain('Daemon listening');
  } finally {
    leaving.close();
    daemon?.kill();
    removeDirSafe(temp);
  }
});

test('an agent session never shows its token to a stranger that takes the port from its daemon', async () => {
  const temp = makeTempDir('fvo-replaced-');
  const storeDir = path.join(temp, 'store');
  const port = await getFreePort();
  const env = { ...process.env, FOVEO_DIR: storeDir, FOVEO_PORT: String(port), FOVEO_FAILOVER_POLL_MS: '500' };
  const heard: string[] = [];
  const stranger = http.createServer((req, res) => {
    heard.push(JSON.stringify([req.url, req.headers]));
    req.on('data', (chunk: Buffer) => heard.push(chunk.toString()));
    res.setHeader('Content-Type', 'application/json');
    res.end(JSON.stringify({ ok: true, service: 'foveo', proof: 'no' }));
  });
  const client = new Client({ name: 'left-window', version: '1.0.0' });
  let daemon: ChildProcess | undefined;
  try {
    fs.mkdirSync(storeDir, { recursive: true });
    fs.writeFileSync(path.join(storeDir, 'hands.json'), JSON.stringify({ enabled: true }), { mode: 0o600 });
    let said = '';
    daemon = spawn(process.execPath, [MCP_CLI_PATH, '--daemon', '--port', String(port)], { env, stdio: ['ignore', 'ignore', 'pipe'] });
    daemon.stderr!.on('data', (chunk: Buffer) => { said += chunk.toString(); });
    await expect.poll(() => said, { timeout: 12_000 }).toContain('Daemon listening');
    await client.connect(new StdioClientTransport({ command: process.execPath, args: [MCP_CLI_PATH, '--port', String(port)], env, stderr: 'ignore' }));
    expect((await client.callTool({ name: 'hands_status', arguments: {} })).isError).toBeFalsy();

    daemon.kill('SIGKILL');
    await new Promise((resolve) => daemon!.once('exit', resolve));
    await new Promise<void>((resolve, reject) => stranger.once('error', reject).listen(port, '127.0.0.1', resolve));
    // Both kinds of forwarded call come at once, and each first asks the holder to prove it is the same bridge. The session looks again by itself too.
    for (const name of ['hands_status', 'pair_device', 'hands_status']) await client.callTool({ name, arguments: {} }).catch(() => {});
    await expect.poll(() => heard.length, { timeout: 8_000 }).toBeGreaterThan(3);
    await new Promise((resolve) => setTimeout(resolve, 3_000));

    const { token } = JSON.parse(fs.readFileSync(path.join(storeDir, 'config.json'), 'utf8')) as { token: string };
    expect(heard.filter((line) => line.includes(token))).toEqual([]);
  } finally {
    await client.close().catch(() => {});
    stranger.close();
    daemon?.kill();
    removeDirSafe(temp);
  }
});
