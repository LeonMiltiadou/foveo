import fs from 'node:fs';
import path from 'node:path';

export type LogLevel = 'debug' | 'info' | 'warn' | 'error';

export type LogFieldValue = string | number | boolean | undefined | null;
export type LogFields = Record<string, LogFieldValue>;

export const DEFAULT_LOG_MAX_BYTES = 2 * 1024 * 1024;
export const DEFAULT_LOG_MAX_FILES = 3;
export const DEFAULT_LOG_LEVEL: LogLevel = 'info';
const LOG_LEVEL_WEIGHT: Record<LogLevel, number> = {
  debug: 10,
  info: 20,
  warn: 30,
  error: 40,
};
const MIN_LOG_MAX_BYTES = 512;
const MAX_LOG_MAX_BYTES = 50 * 1024 * 1024;
const MAX_FIELD_STRING_LEN = 160;

// Keys whose values could carry credentials, pairing secrets, page content, or user input.
const FORBIDDEN_KEY_RE =
  /^(code|note|text|body|title|prompt|value|input|html|dom|selector|cookie|cookies|header|headers|query|search|fragment)$/i;
const FORBIDDEN_KEY_PART_RE =
  /(token|secret|pass(word|wd)?|cookie|auth(orization)?|nonce|pair(ing)?[-_]?code|challenge|proof|sig(nature)?|credential|api[-_]?key|outer[-_]?html|inner[-_]?text|pin[-_]?note|user[-_]?note|screenshot|data[-_]?url|redaction|form[-_]?input)/i;

const URL_RE = /\bhttps?:\/\/[^\s"'<>]+/gi;
const BEARER_RE = /\bBearer\s+\S+/gi;
const HANDS_TOKEN_RE = /\bfvh_[a-f0-9]+\b/gi;
const HEADER_SECRET_RE = /\b(x-foveo-token|x-pin-token|authorization|cookie)\s*[:=].*/gi;
const LONG_HEX_SECRET_RE = /\b[a-f0-9]{24,}\b/gi;
const PAIR_CODE_RE = /\b[A-HJ-NP-Z2-9]{3}-[A-HJ-NP-Z2-9]{3}\b/g;
const DATA_IMAGE_RE = /data:image\/[^,\s]+,[^\s"']+/gi;
const QUERY_OR_FRAGMENT_RE = /[?#][^\s"'<>]+/g;
const CONTROL_CHARS_RE = /[\r\n\t\x00-\x1f\x7f]+/g;

export interface LogPaths {
  logsDir: string;
  logPath: string;
}

export function getLogPaths(baseDir: string): LogPaths {
  const logsDir = path.join(baseDir, 'logs');
  return {
    logsDir,
    logPath: path.join(logsDir, 'bridge.log'),
  };
}

export function resolveLogLevel(overrideLevel?: LogLevel): LogLevel {
  if (overrideLevel && overrideLevel in LOG_LEVEL_WEIGHT) return overrideLevel;
  const raw = process.env.FOVEO_LOG_LEVEL?.trim().toLowerCase();
  if (raw === 'debug' || raw === 'info' || raw === 'warn' || raw === 'error') {
    return raw;
  }
  return DEFAULT_LOG_LEVEL;
}

export function resolveLogMaxBytes(overrideBytes?: number): number {
  const candidate =
    typeof overrideBytes === 'number' && Number.isFinite(overrideBytes)
      ? overrideBytes
      : process.env.FOVEO_LOG_MAX_BYTES
        ? Number.parseInt(process.env.FOVEO_LOG_MAX_BYTES, 10)
        : DEFAULT_LOG_MAX_BYTES;
  if (!Number.isFinite(candidate) || candidate <= 0) return DEFAULT_LOG_MAX_BYTES;
  return Math.max(MIN_LOG_MAX_BYTES, Math.min(MAX_LOG_MAX_BYTES, Math.floor(candidate)));
}

export function safeUrlHost(rawUrl: string | undefined): string | undefined {
  if (!rawUrl) return undefined;
  try {
    const parsed = new URL(rawUrl);
    return parsed.host || undefined;
  } catch {
    return undefined;
  }
}

export function sanitizePathname(pathname: string): string {
  const clean = pathname.replace(CONTROL_CHARS_RE, '').split(/[?#]/, 1)[0] || '/';
  return clean.slice(0, MAX_FIELD_STRING_LEN);
}

function stripUrlSecrets(rawUrl: string): string {
  try {
    const parsed = new URL(rawUrl);
    return `${parsed.protocol}//${parsed.host}${parsed.pathname}`;
  } catch {
    return rawUrl.replace(/\/\/[^/@\s]+@/, '//').split(/[?#]/, 1)[0];
  }
}

export function sanitizeLogString(raw: string): string {
  let out = raw.replace(CONTROL_CHARS_RE, ' ').trim();
  if (!out) return '';
  out = out.replace(DATA_IMAGE_RE, '[redacted-image]');
  out = out.replace(URL_RE, (match) => stripUrlSecrets(match));
  out = out.replace(HEADER_SECRET_RE, '$1=[redacted]');
  out = out.replace(BEARER_RE, 'Bearer [redacted]');
  out = out.replace(HANDS_TOKEN_RE, '[redacted]');
  out = out.replace(PAIR_CODE_RE, '[redacted]');
  out = out.replace(LONG_HEX_SECRET_RE, '[redacted]');
  // Strip any remaining query strings or fragments (e.g. /identify?challenge=..., #nonce)
  out = out.replace(QUERY_OR_FRAGMENT_RE, '').trim();
  if (out.length > MAX_FIELD_STRING_LEN) {
    out = out.slice(0, MAX_FIELD_STRING_LEN);
  }
  return out;
}

export function isForbiddenLogKey(key: string): boolean {
  return FORBIDDEN_KEY_RE.test(key) || FORBIDDEN_KEY_PART_RE.test(key);
}

const CANONICAL_BATCH_ID_RE = /^#[1-9]\d*$/;

export function sanitizeLogFields(fields?: LogFields): Record<string, string | number | boolean> {
  if (!fields) return {};
  const clean: Record<string, string | number | boolean> = {};
  for (const [key, value] of Object.entries(fields)) {
    if (value === undefined || value === null) continue;
    if (!key || key === 'ts' || key === 'level' || key === 'subsystem' || key === 'event') continue;
    if (isForbiddenLogKey(key)) continue;
    if (typeof value === 'boolean') {
      clean[key] = value;
    } else if (typeof value === 'number') {
      if (Number.isFinite(value)) clean[key] = value;
    } else if (typeof value === 'string') {
      if (key === 'batchId' && CANONICAL_BATCH_ID_RE.test(value.trim())) {
        clean[key] = value.trim();
        continue;
      }
      const sanitized = sanitizeLogString(value);
      if (sanitized !== '') clean[key] = sanitized;
    }
  }
  return clean;
}

export interface DiagnosticLoggerOptions {
  baseDir: string;
  maxBytes?: number;
  maxFiles?: number;
  minLevel?: LogLevel;
}

export class DiagnosticLogger {
  readonly logsDir: string;
  readonly logPath: string;
  readonly minLevel: LogLevel;
  private readonly maxBytes: number;
  private readonly maxFiles: number;
  private dirReady = false;

  constructor(options: DiagnosticLoggerOptions) {
    const paths = getLogPaths(options.baseDir);
    this.logsDir = paths.logsDir;
    this.logPath = paths.logPath;
    this.minLevel = resolveLogLevel(options.minLevel);
    this.maxBytes = resolveLogMaxBytes(options.maxBytes);
    this.maxFiles =
      typeof options.maxFiles === 'number' && Number.isInteger(options.maxFiles) && options.maxFiles >= 1
        ? options.maxFiles
        : DEFAULT_LOG_MAX_FILES;
  }

  debug(subsystem: string, event: string, fields?: LogFields): void {
    this.write('debug', subsystem, event, fields);
  }

  info(subsystem: string, event: string, fields?: LogFields): void {
    this.write('info', subsystem, event, fields);
  }

  warn(subsystem: string, event: string, fields?: LogFields): void {
    this.write('warn', subsystem, event, fields);
  }

  error(subsystem: string, event: string, fields?: LogFields): void {
    this.write('error', subsystem, event, fields);
  }

  write(level: LogLevel, subsystem: string, event: string, fields?: LogFields): void {
    if (LOG_LEVEL_WEIGHT[level] < LOG_LEVEL_WEIGHT[this.minLevel]) return;
    try {
      const record = {
        ts: new Date().toISOString(),
        level,
        subsystem: sanitizeLogString(subsystem) || 'bridge',
        event: sanitizeLogString(event) || 'event',
        ...sanitizeLogFields(fields),
      };
      const line = JSON.stringify(record) + '\n';
      const byteLen = Buffer.byteLength(line, 'utf8');

      this.ensureLogsDir();
      const created = this.rotateIfNeeded(byteLen);
      fs.appendFileSync(this.logPath, line, { encoding: 'utf8', mode: 0o600 });
      if (created) {
        try {
          fs.chmodSync(this.logPath, 0o600);
        } catch {
          // Ignore chmod failures on non-POSIX filesystems
        }
      }
    } catch {
      // Diagnostic logging must never break runtime operations.
    }
  }

  private ensureLogsDir(): void {
    if (this.dirReady && fs.existsSync(this.logsDir)) return;
    fs.mkdirSync(this.logsDir, { recursive: true, mode: 0o700 });
    try {
      fs.chmodSync(this.logsDir, 0o700);
    } catch {
      // Ignore chmod failures on non-POSIX filesystems
    }
    this.dirReady = true;
  }

  /** Returns true when a fresh bridge.log will be created on the upcoming append. */
  private rotateIfNeeded(nextBytes: number): boolean {
    const stat = fs.statSync(this.logPath, { throwIfNoEntry: false });
    if (!stat) return true;
    if (stat.size + nextBytes <= this.maxBytes) return false;

    const lockPath = path.join(this.logsDir, '.rotate.lock');
    let lockFd: number | undefined;
    try {
      lockFd = fs.openSync(lockPath, 'wx', 0o600);
    } catch (err: unknown) {
      const code = (err as NodeJS.ErrnoException)?.code;
      if (code === 'EEXIST') {
        // Recover stale lock left by a crashed process; otherwise let the other writer finish rotating.
        const lockStat = fs.statSync(lockPath, { throwIfNoEntry: false });
        if (lockStat && Date.now() - lockStat.mtimeMs > 10_000) {
          fs.rmSync(lockPath, { force: true });
          try {
            lockFd = fs.openSync(lockPath, 'wx', 0o600);
          } catch {
            return false;
          }
        } else {
          return false;
        }
      } else {
        return false;
      }
    }

    try {
      // Re-check size after acquiring the lock so two concurrent writers never double-rotate.
      const freshStat = fs.statSync(this.logPath, { throwIfNoEntry: false });
      if (!freshStat) return true;
      if (freshStat.size + nextBytes <= this.maxBytes) return false;

      if (this.maxFiles <= 1) {
        fs.rmSync(this.logPath, { force: true });
        return true;
      }

      for (let i = this.maxFiles - 1; i >= 1; i -= 1) {
        const src = i === 1 ? this.logPath : `${this.logPath}.${i - 1}`;
        const dst = `${this.logPath}.${i}`;
        if (i === this.maxFiles - 1) {
          fs.rmSync(dst, { force: true });
        }
        try {
          fs.renameSync(src, dst);
        } catch (renameErr: unknown) {
          if ((renameErr as NodeJS.ErrnoException)?.code !== 'ENOENT') {
            throw renameErr;
          }
        }
      }
      return true;
    } finally {
      if (lockFd !== undefined) {
        try {
          fs.closeSync(lockFd);
        } catch {
          // ignore
        }
        fs.rmSync(lockPath, { force: true });
      }
    }
  }
}

export function createDiagnosticLogger(
  baseDir: string,
  options?: { maxBytes?: number; maxFiles?: number; minLevel?: LogLevel },
): DiagnosticLogger {
  return new DiagnosticLogger({
    baseDir,
    maxBytes: options?.maxBytes,
    maxFiles: options?.maxFiles,
    minLevel: options?.minLevel,
  });
}

export interface ReadLogsResult {
  logPath: string;
  exists: boolean;
  lines: string[];
}

export function readRecentLogs(baseDir: string, maxLines = 100, maxFiles = DEFAULT_LOG_MAX_FILES): ReadLogsResult {
  const { logPath } = getLogPaths(baseDir);
  const files: string[] = [];
  for (let i = maxFiles - 1; i >= 1; i -= 1) {
    files.push(`${logPath}.${i}`);
  }
  files.push(logPath);

  const collected: string[] = [];
  let exists = false;
  for (const file of files) {
    try {
      if (!fs.existsSync(file)) continue;
      exists = true;
      const content = fs.readFileSync(file, 'utf8');
      for (const line of content.split(/\r?\n/)) {
        if (line.trim()) collected.push(line);
      }
    } catch {
      // Skip unreadable rotated files cleanly
    }
  }

  const limit = Math.max(1, Math.min(10_000, Math.floor(maxLines)));
  return {
    logPath,
    exists,
    lines: collected.slice(-limit),
  };
}
