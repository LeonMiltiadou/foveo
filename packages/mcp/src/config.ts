import crypto from 'node:crypto';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import type { BridgeConfig, RuntimePaths } from './types.js';

export const DEFAULT_PORT = 47832;
export const BRIDGE_HOST = '127.0.0.1';
export const SERVER_VERSION: string = createRequire(import.meta.url)('../package.json').version;
export const DEFAULT_RETENTION_DAYS = 7;
export const DEFAULT_FAILOVER_POLL_MS = 10_000;
const MIN_FAILOVER_POLL_MS = 200;
const MAX_FAILOVER_POLL_MS = 60_000;

let cachedBuildCommit: string | null | undefined;

/**
 * Returns the short Foveo git commit once per process (zero subprocesses):
 * 1. Prefers `dist/build-info.json` stamped when building the package (so published npm installs report Foveo's commit).
 * 2. Falls back to Foveo's own `.git/HEAD` only inside a Foveo source checkout (never reads a consuming project's `.git`).
 */
export function resolveBuildCommit(): string | undefined {
  if (cachedBuildCommit !== undefined) return cachedBuildCommit ?? undefined;
  try {
    const buildInfoPath = path.join(path.dirname(fileURLToPath(import.meta.url)), 'build-info.json');
    if (fs.existsSync(buildInfoPath)) {
      const parsed = JSON.parse(fs.readFileSync(buildInfoPath, 'utf8')) as { commit?: unknown };
      if (typeof parsed.commit === 'string' && /^[a-f0-9]{7,12}$/i.test(parsed.commit.trim())) {
        cachedBuildCommit = parsed.commit.trim().toLowerCase();
        return cachedBuildCommit;
      }
    }
  } catch {
    // Fall through to source checkout lookup if available
  }
  try {
    if (!fs.existsSync(new URL('../src/cli.ts', import.meta.url))) {
      cachedBuildCommit = null;
      return undefined;
    }
    const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../..');
    const dotGit = path.join(repoRoot, '.git');
    if (!fs.existsSync(dotGit)) {
      cachedBuildCommit = null;
      return undefined;
    }
    let gitDir = dotGit;
    if (fs.statSync(dotGit).isFile()) {
      const pointer = fs.readFileSync(dotGit, 'utf8').trim();
      const match = /^gitdir:\s*(.+)$/i.exec(pointer);
      if (!match) {
        cachedBuildCommit = null;
        return undefined;
      }
      gitDir = path.resolve(repoRoot, match[1].trim());
    }
    const head = fs.readFileSync(path.join(gitDir, 'HEAD'), 'utf8').trim();
    let sha: string | undefined;
    if (/^[a-f0-9]{40}$/i.test(head)) {
      sha = head;
    } else if (head.startsWith('ref:')) {
      const refName = head.slice(4).trim();
      if (/^[A-Za-z0-9._/-]+$/.test(refName) && !refName.startsWith('/') && !refName.includes('..')) {
        const candidateDirs = [gitDir];
        const commonDirFile = path.join(gitDir, 'commondir');
        if (fs.existsSync(commonDirFile)) {
          const commonRel = fs.readFileSync(commonDirFile, 'utf8').trim();
          if (commonRel) candidateDirs.push(path.resolve(gitDir, commonRel));
        }
        for (const dir of candidateDirs) {
          const refFile = path.join(dir, refName);
          if (fs.existsSync(refFile)) {
            const refVal = fs.readFileSync(refFile, 'utf8').trim();
            if (/^[a-f0-9]{40}$/i.test(refVal)) {
              sha = refVal;
              break;
            }
          }
        }
        if (!sha) {
          for (const dir of candidateDirs) {
            const packedPath = path.join(dir, 'packed-refs');
            if (!fs.existsSync(packedPath)) continue;
            const packed = fs.readFileSync(packedPath, 'utf8');
            for (const line of packed.split(/\r?\n/)) {
              if (!line || line.startsWith('#') || line.startsWith('^')) continue;
              const [hash, name] = line.split(' ');
              if (name === refName && /^[a-f0-9]{40}$/i.test(hash)) {
                sha = hash;
                break;
              }
            }
            if (sha) break;
          }
        }
      }
    }
    cachedBuildCommit = sha ? sha.slice(0, 7).toLowerCase() : null;
    return cachedBuildCommit ?? undefined;
  } catch {
    cachedBuildCommit = null;
    return undefined;
  }
}

export function resolveFailoverPollMs(overrideMs?: number): number {
  let candidate: number;
  if (typeof overrideMs === 'number' && Number.isFinite(overrideMs)) {
    candidate = overrideMs;
  } else {
    const raw = process.env.FOVEO_FAILOVER_POLL_MS?.trim();
    if (!raw) return DEFAULT_FAILOVER_POLL_MS;
    if (!/^\d+$/.test(raw)) return DEFAULT_FAILOVER_POLL_MS;
    candidate = Number(raw);
  }
  if (!Number.isSafeInteger(candidate) || candidate <= 0) return DEFAULT_FAILOVER_POLL_MS;
  return Math.max(MIN_FAILOVER_POLL_MS, Math.min(MAX_FAILOVER_POLL_MS, Math.floor(candidate)));
}

export function resolveBaseDir(overrideDir?: string): string {
  return overrideDir || process.env.FOVEO_DIR || process.env.FOVEO_HOME || path.join(os.homedir(), '.foveo');
}

export function resolvePort(overridePort?: number): number {
  if (typeof overridePort === 'number' && Number.isInteger(overridePort) && overridePort > 0 && overridePort <= 65535) {
    return overridePort;
  }
  const envVal = process.env.FOVEO_PORT;
  if (envVal) {
    const parsed = Number.parseInt(envVal, 10);
    if (Number.isInteger(parsed) && parsed > 0 && parsed <= 65535) {
      return parsed;
    }
  }
  return DEFAULT_PORT;
}

export function resolveTargetsUrl(overrideUrl?: string): string | undefined {
  const raw = (overrideUrl ?? process.env.FOVEO_TARGETS_URL ?? '').trim();
  if (!raw) return undefined;
  let parsed: URL;
  try {
    parsed = new URL(raw);
  } catch {
    throw new Error(`Invalid targets webhook URL "${raw}"`);
  }
  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
    throw new Error(`Targets webhook URL must use http:// or https:// (got "${raw}")`);
  }
  return raw.replace(/\/+$/, '');
}

export function resolveTargetsToken(overrideToken?: string): string | undefined {
  const raw = (overrideToken ?? process.env.FOVEO_TARGETS_TOKEN ?? '').trim();
  return raw || undefined;
}

export function resolveRetentionDays(overrideDays?: number): number {
  if (typeof overrideDays === 'number' && Number.isFinite(overrideDays)) {
    return overrideDays <= 0 ? 0 : overrideDays;
  }
  const raw = process.env.FOVEO_RETENTION_DAYS;
  if (typeof raw === 'string' && raw.trim() !== '') {
    const parsed = Number(raw.trim());
    if (Number.isFinite(parsed) && parsed >= 0) {
      return parsed;
    }
  }
  return DEFAULT_RETENTION_DAYS;
}

export function getRuntimePaths(overrideDir?: string): RuntimePaths {
  const baseDir = resolveBaseDir(overrideDir);
  const logsDir = path.join(baseDir, 'logs');
  return {
    baseDir,
    configPath: path.join(baseDir, 'config.json'),
    storePath: path.join(baseDir, 'store.json'),
    capturesDir: path.join(baseDir, 'captures'),
    lockPath: path.join(baseDir, '.store.lock'),
    logsDir,
    logPath: path.join(logsDir, 'bridge.log'),
  };
}

export function ensureDirectories(paths: RuntimePaths): void {
  fs.mkdirSync(paths.baseDir, { recursive: true, mode: 0o700 });
  fs.mkdirSync(paths.capturesDir, { recursive: true, mode: 0o700 });
  try {
    fs.chmodSync(paths.baseDir, 0o700);
    fs.chmodSync(paths.capturesDir, 0o700);
  } catch {
    // Ignore chmod failures on non-POSIX filesystems
  }
}

export function generatePairingToken(): string {
  // 24 hex chars (96 bits of entropy): short enough to copy easily, strong enough for localhost auth
  return crypto.randomBytes(12).toString('hex');
}

export function loadOrCreateConfig(overrideDir?: string): { config: BridgeConfig; paths: RuntimePaths } {
  const paths = getRuntimePaths(overrideDir);
  ensureDirectories(paths);

  if (fs.existsSync(paths.configPath)) {
    const existing = readValidConfig(paths.configPath, true);
    if (existing) {
      return { config: existing, paths };
    }
  }

  const candidate: BridgeConfig = {
    token: generatePairingToken(),
    createdAt: new Date().toISOString(),
  };

  try {
    // Use wx for atomic create-if-not-exists so concurrent MCP launches share one token
    fs.writeFileSync(paths.configPath, JSON.stringify(candidate, null, 2) + '\n', {
      encoding: 'utf8',
      mode: 0o600,
      flag: 'wx',
    });
    return { config: candidate, paths };
  } catch (err: unknown) {
    const code = (err as NodeJS.ErrnoException)?.code;
    if (code === 'EEXIST') {
      const existing = readValidConfig(paths.configPath, true);
      if (existing) {
        return { config: existing, paths };
      }
      // File existed but was corrupt: rewrite atomically
      const tmpPath = `${paths.configPath}.${process.pid}.${crypto.randomBytes(4).toString('hex')}.tmp`;
      fs.writeFileSync(tmpPath, JSON.stringify(candidate, null, 2) + '\n', { encoding: 'utf8', mode: 0o600 });
      fs.renameSync(tmpPath, paths.configPath);
      return { config: candidate, paths };
    }
    throw err;
  }
}

export function readValidConfig(configPath: string, securePermissions = false): BridgeConfig | null {
  try {
    const raw = fs.readFileSync(configPath, 'utf8');
    const parsed = JSON.parse(raw) as Partial<BridgeConfig>;
    if (typeof parsed.token === 'string' && parsed.token.trim().length >= 16) {
      try {
        if (securePermissions) fs.chmodSync(configPath, 0o600);
      } catch {
        // Ignore on non-POSIX filesystems
      }
      return {
        token: parsed.token.trim(),
        createdAt: typeof parsed.createdAt === 'string' ? parsed.createdAt : new Date().toISOString(),
      };
    }
  } catch {
    // Corrupt or unreadable
  }
  return null;
}

export function verifyToken(expected: string, provided: string | undefined): boolean {
  if (!provided) return false;
  const a = Buffer.from(expected, 'utf8');
  const b = Buffer.from(provided.trim(), 'utf8');
  if (a.length !== b.length) return false;
  return crypto.timingSafeEqual(a, b);
}
