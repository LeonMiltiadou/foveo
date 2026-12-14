import { spawn, spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { DEFAULT_PORT, SERVER_VERSION } from './config.js';
import { header, pad, paint, SYMBOL } from './terminal.js';

export type AgentId =
  | 'claude-code'
  | 'codex'
  | 'gemini'
  | 'antigravity'
  | 'cursor'
  | 'vscode'
  | 'windsurf'
  | 'claude-desktop'
  | 'pi';

export const ALL_AGENT_IDS: readonly AgentId[] = [
  'claude-code',
  'codex',
  'gemini',
  'antigravity',
  'cursor',
  'vscode',
  'windsurf',
  'claude-desktop',
  'pi',
];

const AGENT_ALIASES: Record<string, AgentId> = {
  claude: 'claude-code',
  'claude-code': 'claude-code',
  claudecode: 'claude-code',
  codex: 'codex',
  'codex-cli': 'codex',
  gemini: 'gemini',
  'gemini-cli': 'gemini',
  antigravity: 'antigravity',
  cursor: 'cursor',
  vscode: 'vscode',
  'vs-code': 'vscode',
  code: 'vscode',
  windsurf: 'windsurf',
  'claude-desktop': 'claude-desktop',
  claudedesktop: 'claude-desktop',
  desktop: 'claude-desktop',
  pi: 'pi',
};

export interface ServerEntrySpec {
  command: string;
  args: string[];
}

export type AgentConfigStatus =
  | 'configured'
  | 'already-configured'
  | 'would-configure'
  | 'not-detected'
  | 'error';

export interface AgentConfigResult {
  agent: AgentId;
  label: string;
  configPath: string;
  status: AgentConfigStatus;
  error?: string;
  skill?: string;
}

export interface ConfigureAgentsOptions {
  homeDir?: string;
  platform?: NodeJS.Platform;
  env?: NodeJS.ProcessEnv;
  local?: boolean;
  cliPath?: string;
  port?: number;
  dryRun?: boolean;
  noSkill?: boolean;
  only?: string[];
  commandExists?: (cmd: string) => boolean;
}

export function parseOnlyAgents(rawValues: string[]): AgentId[] {
  const result: AgentId[] = [];
  const seen = new Set<AgentId>();

  for (const chunk of rawValues) {
    for (const part of chunk.split(',')) {
      const normalized = part.trim().toLowerCase();
      if (!normalized) continue;
      const mapped = AGENT_ALIASES[normalized];
      if (!mapped) {
        throw new Error(
          `Unknown agent "${part.trim()}". Supported agents: ${ALL_AGENT_IDS.join(', ')}`,
        );
      }
      if (!seen.has(mapped)) {
        seen.add(mapped);
        result.push(mapped);
      }
    }
  }

  return result;
}

export function defaultCommandExists(cmd: string): boolean {
  const checker = process.platform === 'win32' ? 'where' : 'which';
  const res = spawnSync(checker, [cmd], { stdio: 'ignore' });
  return res.status === 0;
}

export function getClaudeDesktopConfigPath(
  homeDir: string,
  platform: NodeJS.Platform,
  env: NodeJS.ProcessEnv,
): string {
  if (platform === 'darwin') {
    return path.join(homeDir, 'Library', 'Application Support', 'Claude', 'claude_desktop_config.json');
  }
  if (platform === 'win32') {
    const appData = env.APPDATA || path.join(homeDir, 'AppData', 'Roaming');
    return path.join(appData, 'Claude', 'claude_desktop_config.json');
  }
  const xdgConfig = env.XDG_CONFIG_HOME || path.join(homeDir, '.config');
  return path.join(xdgConfig, 'Claude', 'claude_desktop_config.json');
}

export function getVsCodeMcpConfigPath(
  homeDir: string,
  platform: NodeJS.Platform,
  env: NodeJS.ProcessEnv,
): string {
  if (platform === 'darwin') {
    return path.join(homeDir, 'Library', 'Application Support', 'Code', 'User', 'mcp.json');
  }
  if (platform === 'win32') {
    const appData = env.APPDATA || path.join(homeDir, 'AppData', 'Roaming');
    return path.join(appData, 'Code', 'User', 'mcp.json');
  }
  const xdgConfig = env.XDG_CONFIG_HOME || path.join(homeDir, '.config');
  return path.join(xdgConfig, 'Code', 'User', 'mcp.json');
}

function writeFileAtomic(filePath: string, content: string): void {
  const dir = path.dirname(filePath);
  fs.mkdirSync(dir, { recursive: true });
  let existingMode: number | null = null;
  if (fs.existsSync(filePath)) {
    try {
      existingMode = fs.statSync(filePath).mode & 0o777;
    } catch {
      existingMode = null;
    }
  }
  const tmpPath = `${filePath}.${process.pid}.${crypto.randomBytes(4).toString('hex')}.tmp`;
  fs.writeFileSync(tmpPath, content, { encoding: 'utf8', mode: 0o600 });
  if (existingMode !== null) {
    try {
      fs.chmodSync(tmpPath, existingMode);
    } catch {
      // Ignore chmod failures on non-POSIX filesystems
    }
  }
  fs.renameSync(tmpPath, filePath);
}

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function arraysEqual(a: unknown, b: string[]): boolean {
  if (!Array.isArray(a) || a.length !== b.length) return false;
  return a.every((item, idx) => item === b[idx]);
}

function hasHttpTransportUrl(entry: Record<string, unknown>): boolean {
  for (const key of ['url', 'httpUrl', 'serverUrl']) {
    const val = entry[key];
    if (typeof val === 'string' && val.trim().length > 0) return true;
  }
  return false;
}

function isMacNativeCommand(cmd: string): boolean {
  const normalized = cmd.trim().replace(/\\/g, '/');
  if (!normalized) return false;
  return /\/Foveo\.app\/Contents\/MacOS\//i.test(normalized) || /(^|\/)foveo-mcp$/i.test(normalized);
}

function isMacNativeEntry(entry: Record<string, unknown>): boolean {
  return typeof entry.command === 'string' && isMacNativeCommand(entry.command);
}

function stripJsonc(raw: string): string {
  let out = '';
  let inString = false;
  let escaped = false;
  let i = 0;
  while (i < raw.length) {
    const ch = raw[i];
    const next = raw[i + 1];
    if (inString) {
      out += ch;
      if (escaped) {
        escaped = false;
      } else if (ch === '\\') {
        escaped = true;
      } else if (ch === '"') {
        inString = false;
      }
      i += 1;
      continue;
    }
    if (ch === '"') {
      inString = true;
      out += ch;
      i += 1;
    } else if (ch === '/' && next === '/') {
      i += 2;
      while (i < raw.length && raw[i] !== '\n') i += 1;
    } else if (ch === '/' && next === '*') {
      i += 2;
      while (i < raw.length && !(raw[i] === '*' && raw[i + 1] === '/')) i += 1;
      i += 2;
    } else {
      out += ch;
      i += 1;
    }
  }
  // Remove trailing commas before } or ] outside strings
  return out.replace(/,\s*([}\]])/g, '$1');
}

function parseJsonConfig(raw: string, allowJsonc: boolean): unknown {
  try {
    return JSON.parse(raw);
  } catch (err) {
    if (!allowJsonc) throw err;
    return JSON.parse(stripJsonc(raw));
  }
}

function upsertJsonMcpConfig(
  configPath: string,
  spec: ServerEntrySpec,
  options: { includeStdioType: boolean; containerKey: 'mcpServers' | 'servers' },
  dryRun: boolean,
): 'configured' | 'already-configured' | 'would-configure' {
  const { includeStdioType, containerKey } = options;
  let root: Record<string, unknown> = {};

  if (fs.existsSync(configPath)) {
    const raw = fs.readFileSync(configPath, 'utf8').trim();
    if (raw.length > 0) {
      let parsed: unknown;
      try {
        parsed = parseJsonConfig(raw, containerKey === 'servers');
      } catch {
        throw new Error(`Existing JSON file is malformed: ${configPath}`);
      }
      if (!isPlainObject(parsed)) {
        throw new Error(`Expected JSON object in ${configPath}`);
      }
      root = parsed;
    }
  }

  const existingServers = isPlainObject(root[containerKey]) ? { ...(root[containerKey] as Record<string, unknown>) } : {};
  const currentEntry = existingServers['foveo'];

  // Leave non-stdio transport entries (url/httpUrl/serverUrl/headers) and Mac native Foveo.app entries untouched
  if (isPlainObject(currentEntry)) {
    const isNonStdioType =
      typeof currentEntry.type === 'string' && currentEntry.type.trim().toLowerCase() !== 'stdio';
    if (hasHttpTransportUrl(currentEntry) || isNonStdioType || isMacNativeEntry(currentEntry)) {
      return 'already-configured';
    }
  }

  const desiredLauncher: Record<string, unknown> = includeStdioType
    ? { type: 'stdio', command: spec.command, args: [...spec.args] }
    : { command: spec.command, args: [...spec.args] };

  if (
    isPlainObject(currentEntry) &&
    currentEntry.command === spec.command &&
    arraysEqual(currentEntry.args, spec.args) &&
    (!includeStdioType || currentEntry.type === 'stdio')
  ) {
    return 'already-configured';
  }

  if (dryRun) {
    return 'would-configure';
  }

  // Merge onto existing compatible stdio entry so user fields like `env` are preserved,
  // while ensuring no HTTP transport keys are ever mixed with stdio command/args.
  if (isPlainObject(currentEntry)) {
    const cleaned: Record<string, unknown> = { ...currentEntry };
    delete cleaned.url;
    delete cleaned.httpUrl;
    delete cleaned.serverUrl;
    delete cleaned.headers;
    existingServers['foveo'] = { ...cleaned, ...desiredLauncher };
  } else {
    existingServers['foveo'] = desiredLauncher;
  }

  const nextRoot = {
    ...root,
    [containerKey]: existingServers,
  };

  writeFileAtomic(configPath, JSON.stringify(nextRoot, null, 2) + '\n');
  return 'configured';
}

const CODEX_SECTION_HEADER_RE =
  /^\s*\[\s*(?:mcp_servers|"mcp_servers"|'mcp_servers')\s*\.\s*(?:foveo|"foveo"|'foveo')\s*\]\s*(?:#.*)?$/;
const ANY_TOML_SECTION_RE = /^\s*\[/;
const TOML_KEY_RE = /^\s*([A-Za-z0-9_-]+|"[^"]+"|'[^']+')\s*=\s*(.*)$/;

function stripTomlInlineComment(value: string): string {
  let inDouble = false;
  let inSingle = false;
  let escaped = false;
  for (let i = 0; i < value.length; i += 1) {
    const ch = value[i];
    if (escaped) {
      escaped = false;
      continue;
    }
    if (inDouble && ch === '\\') {
      escaped = true;
      continue;
    }
    if (!inSingle && ch === '"') {
      inDouble = !inDouble;
    } else if (!inDouble && ch === "'") {
      inSingle = !inSingle;
    } else if (!inDouble && !inSingle && ch === '#') {
      return value.slice(0, i).trim();
    }
  }
  return value.trim();
}

function unquoteTomlKey(rawKey: string): string {
  const trimmed = rawKey.trim();
  if (
    (trimmed.startsWith('"') && trimmed.endsWith('"')) ||
    (trimmed.startsWith("'") && trimmed.endsWith("'"))
  ) {
    return trimmed.slice(1, -1);
  }
  return trimmed;
}

function parseTomlStringValue(raw: string): string | null {
  const clean = stripTomlInlineComment(raw);
  if (clean.startsWith('"') && clean.endsWith('"')) {
    try {
      const parsed = JSON.parse(clean);
      return typeof parsed === 'string' ? parsed : null;
    } catch {
      return null;
    }
  }
  if (clean.startsWith("'") && clean.endsWith("'")) {
    return clean.slice(1, -1);
  }
  return null;
}

function parseTomlStringArray(raw: string): string[] | null {
  const clean = stripTomlInlineComment(raw);
  if (!clean.startsWith('[') || !clean.endsWith(']')) return null;
  try {
    // Allow trailing commas common in TOML arrays
    const normalized = clean.replace(/,\s*\]$/, ']');
    const parsed = JSON.parse(normalized);
    if (Array.isArray(parsed) && parsed.every((item) => typeof item === 'string')) {
      return parsed;
    }
  } catch {
    // Fallback for single-quoted literal strings inside TOML arrays
    const inner = clean.slice(1, -1).trim();
    if (!inner) return [];
    const items: string[] = [];
    const tokenRe = /\s*(?:"((?:[^"\\]|\\.)*)"|'([^']*)')\s*(?:,|$)/gy;
    let lastIndex = 0;
    while (lastIndex < inner.length) {
      tokenRe.lastIndex = lastIndex;
      const m = tokenRe.exec(inner);
      if (!m) return null;
      if (m[1] !== undefined) {
        items.push(JSON.parse(`"${m[1]}"`) as string);
      } else {
        items.push(m[2]);
      }
      lastIndex = tokenRe.lastIndex;
    }
    return items;
  }
  return null;
}

export function upsertCodexTomlText(existingText: string, spec: ServerEntrySpec): { text: string; changed: boolean } {
  const commandLine = `command = ${JSON.stringify(spec.command)}`;
  const argsLine = `args = [${spec.args.map((arg) => JSON.stringify(arg)).join(', ')}]`;
  const renderedBlock = ['[mcp_servers.foveo]', commandLine, argsLine];

  const normalized = existingText.replace(/\r\n/g, '\n');
  const lines = normalized.length > 0 ? normalized.split('\n') : [];
  // Drop single trailing empty split element from trailing newline
  if (lines.length > 0 && lines[lines.length - 1] === '') {
    lines.pop();
  }

  const headerIdx = lines.findIndex((line) => CODEX_SECTION_HEADER_RE.test(line));
  let nextLines: string[];

  if (headerIdx !== -1) {
    let endIdx = headerIdx + 1;
    while (endIdx < lines.length && !ANY_TOML_SECTION_RE.test(lines[endIdx])) {
      endIdx += 1;
    }

    const sectionLines = lines.slice(headerIdx + 1, endIdx);

    // Inspect existing keys inside this table while preserving comments and extra fields (e.g. startup_timeout_sec)
    let hasUrl = false;
    let commandSpan: { start: number; end: number; value: string | null } | null = null;
    let argsSpan: { start: number; end: number; value: string[] | null } | null = null;

    for (let i = 0; i < sectionLines.length; i += 1) {
      const m = TOML_KEY_RE.exec(sectionLines[i]);
      if (!m) continue;
      const key = unquoteTomlKey(m[1]);
      const rawVal = m[2];

      if (key === 'url' || key === 'http_url' || key === 'server_url') {
        hasUrl = true;
      } else if (key === 'command') {
        commandSpan = { start: i, end: i, value: parseTomlStringValue(rawVal) };
      } else if (key === 'args') {
        let combined = stripTomlInlineComment(rawVal);
        let spanEnd = i;
        while (combined.startsWith('[') && !combined.endsWith(']') && spanEnd + 1 < sectionLines.length) {
          spanEnd += 1;
          combined += ' ' + stripTomlInlineComment(sectionLines[spanEnd]);
        }
        argsSpan = { start: i, end: spanEnd, value: parseTomlStringArray(combined) };
        i = spanEnd;
      }
    }

    // Leave remote/HTTP Codex server entries and Mac native Foveo.app entries untouched
    const isMacCommand = typeof commandSpan?.value === 'string' && isMacNativeCommand(commandSpan.value);
    if (hasUrl || isMacCommand) {
      return {
        text: existingText,
        changed: false,
      };
    }

    const commandMatches = commandSpan !== null && commandSpan.value === spec.command;
    const argsMatches = argsSpan !== null && arraysEqual(argsSpan.value, spec.args);
    if (commandMatches && argsMatches) {
      return {
        text: existingText,
        changed: false,
      };
    }

    const updatedSection: string[] = [];
    for (let i = 0; i < sectionLines.length; i += 1) {
      if (commandSpan && i >= commandSpan.start && i <= commandSpan.end) {
        if (i === commandSpan.start) {
          updatedSection.push(commandLine);
        }
        continue;
      }
      if (argsSpan && i >= argsSpan.start && i <= argsSpan.end) {
        if (i === argsSpan.start) {
          updatedSection.push(argsLine);
        }
        continue;
      }
      updatedSection.push(sectionLines[i]);
    }

    // Insert missing launcher fields before trailing blank lines
    let insertAt = updatedSection.length;
    while (insertAt > 0 && updatedSection[insertAt - 1].trim() === '') {
      insertAt -= 1;
    }
    const missing: string[] = [];
    if (!commandSpan) missing.push(commandLine);
    if (!argsSpan) missing.push(argsLine);
    if (missing.length > 0) {
      updatedSection.splice(insertAt, 0, ...missing);
    }

    nextLines = [...lines.slice(0, headerIdx + 1), ...updatedSection, ...lines.slice(endIdx)];
  } else {
    if (lines.length === 0) {
      nextLines = [...renderedBlock];
    } else {
      const needsBlank = lines[lines.length - 1].trim() !== '';
      nextLines = needsBlank ? [...lines, '', ...renderedBlock] : [...lines, ...renderedBlock];
    }
  }

  const nextText = nextLines.join('\n') + '\n';
  const prevComparable = lines.length > 0 ? lines.join('\n') + '\n' : '';
  return {
    text: nextText,
    changed: nextText !== prevComparable,
  };
}

function upsertCodexTomlConfig(
  configPath: string,
  spec: ServerEntrySpec,
  dryRun: boolean,
): 'configured' | 'already-configured' | 'would-configure' {
  const existing = fs.existsSync(configPath) ? fs.readFileSync(configPath, 'utf8') : '';
  const { text, changed } = upsertCodexTomlText(existing, spec);

  if (!changed) {
    return 'already-configured';
  }
  if (dryRun) {
    return 'would-configure';
  }
  writeFileAtomic(configPath, text);
  return 'configured';
}

interface AgentTarget {
  agent: AgentId;
  label: string;
  configPath: string;
  detected: boolean;
  format: 'json' | 'json-claude' | 'json-vscode' | 'toml';
}

export function serverEntry(options: ConfigureAgentsOptions): ServerEntrySpec {
  const portArgs =
    typeof options.port === 'number' && options.port !== DEFAULT_PORT
      ? ['--port', String(options.port)]
      : [];

  return options.local
    ? {
        command: 'node',
        args: [path.resolve(options.cliPath || path.join(import.meta.dirname, 'cli.js')), ...portArgs],
      }
    : {
        command: 'npx',
        args: ['-y', 'foveo', ...portArgs],
      };
}

function agentTargets(options: ConfigureAgentsOptions): AgentTarget[] {
  const homeDir = options.homeDir ?? os.homedir();
  const platform = options.platform ?? process.platform;
  const env = options.env ?? process.env;
  const commandExists = options.commandExists ?? defaultCommandExists;

  const claudeCodePath = path.join(homeDir, '.claude.json');
  const codexPath = path.join(homeDir, '.codex', 'config.toml');
  const geminiPath = path.join(homeDir, '.gemini', 'settings.json');
  const antigravityPath = path.join(homeDir, '.gemini', 'antigravity', 'mcp_config.json');
  const cursorPath = path.join(homeDir, '.cursor', 'mcp.json');
  const vscodePath = getVsCodeMcpConfigPath(homeDir, platform, env);
  const windsurfPath = path.join(homeDir, '.codeium', 'windsurf', 'mcp_config.json');
  const claudeDesktopPath = getClaudeDesktopConfigPath(homeDir, platform, env);
  const piPath = path.join(homeDir, '.pi', 'agent', 'mcp.json');

  const antigravityDetected =
    fs.existsSync(antigravityPath) || fs.existsSync(path.dirname(antigravityPath));

  return [
    {
      agent: 'claude-code',
      label: 'Claude Code',
      configPath: claudeCodePath,
      detected:
        fs.existsSync(claudeCodePath) ||
        fs.existsSync(path.join(homeDir, '.claude')) ||
        commandExists('claude'),
      format: 'json-claude',
    },
    {
      agent: 'codex',
      label: 'Codex CLI',
      configPath: codexPath,
      detected:
        fs.existsSync(codexPath) ||
        fs.existsSync(path.join(homeDir, '.codex')) ||
        commandExists('codex'),
      format: 'toml',
    },
    {
      agent: 'gemini',
      label: 'Gemini CLI',
      configPath: geminiPath,
      detected:
        fs.existsSync(geminiPath) ||
        fs.existsSync(path.join(homeDir, '.gemini')) ||
        commandExists('gemini'),
      format: 'json',
    },
    {
      agent: 'antigravity',
      label: 'Antigravity',
      configPath: antigravityPath,
      detected: antigravityDetected,
      format: 'json',
    },
    {
      agent: 'cursor',
      label: 'Cursor',
      configPath: cursorPath,
      detected: fs.existsSync(cursorPath) || fs.existsSync(path.join(homeDir, '.cursor')),
      format: 'json',
    },
    {
      agent: 'vscode',
      label: 'VS Code',
      configPath: vscodePath,
      detected: fs.existsSync(vscodePath) || fs.existsSync(path.dirname(vscodePath)),
      format: 'json-vscode',
    },
    {
      agent: 'windsurf',
      label: 'Windsurf',
      configPath: windsurfPath,
      detected:
        fs.existsSync(windsurfPath) || fs.existsSync(path.join(homeDir, '.codeium', 'windsurf')),
      format: 'json',
    },
    {
      agent: 'claude-desktop',
      label: 'Claude Desktop',
      configPath: claudeDesktopPath,
      detected:
        fs.existsSync(claudeDesktopPath) || fs.existsSync(path.dirname(claudeDesktopPath)),
      format: 'json',
    },
    {
      agent: 'pi',
      label: 'Pi',
      configPath: piPath,
      detected:
        fs.existsSync(piPath) ||
        fs.existsSync(path.join(homeDir, '.pi', 'agent')) ||
        fs.existsSync(path.join(homeDir, '.pi')) ||
        commandExists('pi'),
      format: 'json',
    },
  ];
}

const skillRoots: Partial<Record<AgentId, string>> = {
  'claude-code': '.claude',
  codex: '.codex',
  gemini: '.gemini',
  antigravity: '.gemini/config',
  cursor: '.cursor',
  pi: '.pi/agent',
};

function skillPath(agent: AgentId, home = os.homedir()): string | undefined {
  const root = skillRoots[agent];
  return root && path.join(home, root, 'skills', 'foveo', 'SKILL.md');
}

function installSkill(file: string, dryRun: boolean): string {
  const existing = fs.lstatSync(file, { throwIfNoEntry: false });
  if (existing && !existing.isFile()) return 'kept existing path';
  const source = fs.readFileSync(new URL('../SKILL.md', import.meta.url), 'utf8');
  if (existing) {
    return fs.readFileSync(file, 'utf8') === source ? 'up to date' : 'kept existing file';
  }
  if (dryRun) return 'would install';
  writeFileAtomic(file, source);
  return 'installed';
}

export function installedSkills(): string[] {
  return agentTargets({ commandExists: () => false }).filter(target => {
    const file = skillPath(target.agent);
    try {
      return target.detected && file && fs.statSync(file, { throwIfNoEntry: false })?.isFile();
    } catch {
      return false;
    }
  }).map(target => target.label);
}

// Inspect registrations independent of the launcher, port or remote transport.
export function configuredAgents(): string[] {
  return agentTargets({ commandExists: () => false }).filter(({ configPath, format }) => {
    try {
      const raw = fs.readFileSync(configPath, 'utf8');
      if (format === 'toml') return raw.split(/\r?\n/).some(line => CODEX_SECTION_HEADER_RE.test(line));
      const parsed = parseJsonConfig(raw, format === 'json-vscode') as Record<string, unknown>;
      return format === 'json-vscode'
        ? isPlainObject((parsed?.servers as Record<string, unknown> | undefined)?.['foveo'])
        : isPlainObject((parsed?.mcpServers as Record<string, unknown> | undefined)?.['foveo']);
    } catch {
      return false;
    }
  }).map(target => target.label);
}

export function configureAgents(options: ConfigureAgentsOptions = {}): AgentConfigResult[] {
  const targets = agentTargets(options);
  const spec = serverEntry(options);
  const dryRun = Boolean(options.dryRun);
  const onlySet = options.only?.length ? new Set(parseOnlyAgents(options.only)) : null;
  const results: AgentConfigResult[] = [];

  for (const target of targets) {
    if (onlySet) {
      // Allow `--only gemini` to also update Antigravity if present
      const explicitlyIncluded =
        onlySet.has(target.agent) ||
        (target.agent === 'antigravity' && onlySet.has('gemini') && target.detected);
      if (!explicitlyIncluded) {
        continue;
      }
    } else if (!target.detected) {
      results.push({
        agent: target.agent,
        label: target.label,
        configPath: target.configPath,
        status: 'not-detected',
      });
      continue;
    }

    try {
      let status: 'configured' | 'already-configured' | 'would-configure';
      if (target.format === 'toml') {
        status = upsertCodexTomlConfig(target.configPath, spec, dryRun);
      } else if (target.format === 'json-vscode') {
        status = upsertJsonMcpConfig(target.configPath, spec, { includeStdioType: true, containerKey: 'servers' }, dryRun);
      } else {
        status = upsertJsonMcpConfig(
          target.configPath,
          spec,
          { includeStdioType: target.format === 'json-claude', containerKey: 'mcpServers' },
          dryRun,
        );
      }

      const file = !options.noSkill && skillPath(target.agent, options.homeDir);
      const skill = file ? `Skill: ${installSkill(file, dryRun)}  ${file}` : undefined;
      results.push({
        agent: target.agent,
        label: target.label,
        configPath: target.configPath,
        status,
        skill,
      });
    } catch (err: unknown) {
      results.push({
        agent: target.agent,
        label: target.label,
        configPath: target.configPath,
        status: 'error',
        error: err instanceof Error ? err.message : String(err),
      });
    }
  }

  return results;
}

export interface InitSummaryOptions extends ConfigureAgentsOptions {
  verbose?: boolean;
  color?: boolean;
}

const STATUS_WORDS: Record<AgentConfigStatus, string> = {
  configured: 'connected',
  'already-configured': 'already connected',
  'would-configure': 'will connect',
  'not-detected': 'not installed',
  error: 'couldn’t write its config',
};

function tildify(file: string, homeDir = os.homedir()): string {
  return homeDir && file.startsWith(homeDir + path.sep) ? '~' + file.slice(homeDir.length) : file;
}

// One plain fix for the agent that failed, instead of a raw stack of error text.
function fixHint(item: AgentConfigResult, homeDir?: string): string {
  const where = tildify(item.configPath, homeDir);
  const error = item.error ?? '';
  if (/EACCES|EPERM|permission/i.test(error)) return `Fix: chmod u+w ${where}, then run init again`;
  if (/malformed|Expected JSON object/i.test(error)) return `Fix: ${where} isn’t valid JSON. Repair or move it, then run init again`;
  return `Fix: ${error || 'check ' + where}, then run init again`;
}

export function formatInitSummary(results: AgentConfigResult[], options: InitSummaryOptions): string {
  const p = paint(options.color);
  const detailed = Boolean(options.verbose || options.dryRun);
  const spec = serverEntry(options);
  const lines: string[] = [
    header(p, 'Foveo', `v${SERVER_VERSION}${options.dryRun ? ' · dry run' : ''}`),
    p.dim(options.dryRun
      ? 'Point, don’t explain. Showing what init would change. Nothing is written.'
      : 'Point, don’t explain. Setting up your coding agents and Chrome.'),
    '',
  ];

  const found = results.filter((r) => r.status !== 'not-detected');
  if (found.length === 0) {
    lines.push('No coding agents found on this machine.');
    lines.push('Add this server to your agent’s MCP config, then restart the agent:');
    lines.push(JSON.stringify({ mcpServers: { 'foveo': spec } }, null, 2));
  } else {
    lines.push(p.dim('Coding agents'));
    const label = Math.max(...results.map((r) => r.label.length)) + 3;
    for (const item of results) {
      const icon = item.status === 'error' ? p.danger(SYMBOL.fail)
        : item.status === 'not-detected' ? p.dim(SYMBOL.skip) : p.emerald(SYMBOL.ok);
      const word = item.status === 'error' ? p.danger(STATUS_WORDS[item.status])
        : item.status === 'not-detected' ? p.dim(STATUS_WORDS[item.status]) : STATUS_WORDS[item.status];
      lines.push(`  ${icon} ${pad(item.label, label)}${word}`);
      const sub = (text: string) => lines.push(`    ${' '.repeat(label)}${text}`);
      if (item.status === 'error') sub(fixHint(item, options.homeDir));
      if (item.status === 'not-detected') continue;
      if (detailed) sub(p.dim(tildify(item.configPath, options.homeDir)));
      if (item.skill && (detailed || item.skill.includes('kept'))) sub(p.dim(item.skill));
    }
  }

  if (detailed) {
    lines.push('', p.dim('Details'));
    lines.push(`  ${p.dim('Server command:')} ${[spec.command, ...spec.args].join(' ')}`);
    lines.push(`  ${p.dim('Hub:')} http://127.0.0.1:${options.port ?? DEFAULT_PORT}`);
  }
  lines.push('');
  return lines.join('\n');
}

// The agent to name in the closing line: Cursor first, since it needs a reload to see new servers.
export function nextAgentLabel(results: AgentConfigResult[]): string | undefined {
  const ready = results.filter((r) => ['configured', 'already-configured'].includes(r.status));
  return (ready.find((r) => r.agent === 'cursor') ?? ready[0])?.label;
}

export function openUrlInBrowser(url: string, platform: NodeJS.Platform = process.platform): boolean {
  try {
    let child;
    if (platform === 'darwin') {
      child = spawn('open', [url], { detached: true, stdio: 'ignore' });
    } else if (platform === 'win32') {
      child = spawn('cmd', ['/c', 'start', '', url], { detached: true, stdio: 'ignore' });
    } else {
      child = spawn('xdg-open', [url], { detached: true, stdio: 'ignore' });
    }
    child.on('error', () => {
      // Ignore launch errors in headless environments
    });
    child.unref();
    return true;
  } catch {
    return false;
  }
}
