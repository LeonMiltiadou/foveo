export const DIAGNOSTICS_KEY = 'foveoDiagnostics';
export const MAX_DIAGNOSTIC_ENTRIES = 200;
const MAX_FIELD_STRING_LEN = 160;

export type DiagnosticLevel = 'info' | 'warn' | 'error';
export type DiagnosticArea = 'health' | 'pairing' | 'targets' | 'pins' | 'hands' | 'popup';
export type DiagnosticFieldValue = string | number | boolean | undefined | null;
export type DiagnosticFields = Record<string, DiagnosticFieldValue>;

export interface DiagnosticEntry {
  ts: string;
  level: DiagnosticLevel;
  area: DiagnosticArea;
  event: string;
  detail?: Record<string, string | number | boolean>;
}

export interface DiagnosticsReportContext {
  extensionVersion: string;
  eyesStatus?: string;
  eyesHost?: string;
  hubVersion?: string;
  agentCount?: number;
  handsEnabled?: boolean;
  handsConnected?: boolean;
  handsHubOff?: boolean;
  handsHost?: string;
}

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

export function safeHost(rawUrl: string | undefined): string | undefined {
  if (!rawUrl) return undefined;
  try {
    return new URL(rawUrl).host || undefined;
  } catch {
    return undefined;
  }
}

function stripUrlSecrets(rawUrl: string): string {
  try {
    const parsed = new URL(rawUrl);
    return `${parsed.protocol}//${parsed.host}${parsed.pathname}`;
  } catch {
    return rawUrl.replace(/\/\/[^/@\s]+@/, '//').split(/[?#]/, 1)[0];
  }
}

export function sanitizeDiagnosticString(raw: string): string {
  let out = raw.replace(CONTROL_CHARS_RE, ' ').trim();
  if (!out) return '';
  out = out.replace(DATA_IMAGE_RE, '[redacted-image]');
  out = out.replace(URL_RE, (match) => stripUrlSecrets(match));
  out = out.replace(HEADER_SECRET_RE, '$1=[redacted]');
  out = out.replace(BEARER_RE, 'Bearer [redacted]');
  out = out.replace(HANDS_TOKEN_RE, '[redacted]');
  out = out.replace(PAIR_CODE_RE, '[redacted]');
  out = out.replace(LONG_HEX_SECRET_RE, '[redacted]');
  out = out.replace(QUERY_OR_FRAGMENT_RE, '').trim();
  if (out.length > MAX_FIELD_STRING_LEN) {
    out = out.slice(0, MAX_FIELD_STRING_LEN);
  }
  return out;
}

function isForbiddenKey(key: string): boolean {
  return FORBIDDEN_KEY_RE.test(key) || FORBIDDEN_KEY_PART_RE.test(key);
}

const CANONICAL_BATCH_ID_RE = /^#[1-9]\d*$/;

export function sanitizeDiagnosticDetail(detail?: DiagnosticFields): Record<string, string | number | boolean> | undefined {
  if (!detail) return undefined;
  const clean: Record<string, string | number | boolean> = {};
  let count = 0;
  for (const [key, value] of Object.entries(detail)) {
    if (value === undefined || value === null || !key || isForbiddenKey(key)) continue;
    if (typeof value === 'boolean') {
      clean[key] = value;
      count += 1;
    } else if (typeof value === 'number') {
      if (Number.isFinite(value)) {
        clean[key] = value;
        count += 1;
      }
    } else if (typeof value === 'string') {
      if (key === 'batchId' && CANONICAL_BATCH_ID_RE.test(value.trim())) {
        clean[key] = value.trim();
        count += 1;
        continue;
      }
      const sanitized = sanitizeDiagnosticString(value);
      if (sanitized !== '') {
        clean[key] = sanitized;
        count += 1;
      }
    }
  }
  return count > 0 ? clean : undefined;
}

let writeQueue: Promise<void> = Promise.resolve();

export async function readDiagnostics(): Promise<DiagnosticEntry[]> {
  try {
    const result = await chrome.storage.local.get(DIAGNOSTICS_KEY);
    const raw = result?.[DIAGNOSTICS_KEY];
    if (!Array.isArray(raw)) return [];
    return raw.filter(
      (item): item is DiagnosticEntry =>
        Boolean(item) &&
        typeof item === 'object' &&
        typeof (item as DiagnosticEntry).ts === 'string' &&
        typeof (item as DiagnosticEntry).level === 'string' &&
        typeof (item as DiagnosticEntry).area === 'string' &&
        typeof (item as DiagnosticEntry).event === 'string',
    );
  } catch {
    return [];
  }
}

export function recordDiagnostic(
  level: DiagnosticLevel,
  area: DiagnosticArea,
  event: string,
  detail?: DiagnosticFields,
): Promise<void> {
  const entry: DiagnosticEntry = {
    ts: new Date().toISOString(),
    level,
    area,
    event: sanitizeDiagnosticString(event) || 'event',
    ...(detail ? { detail: sanitizeDiagnosticDetail(detail) } : {}),
  };
  if (entry.detail === undefined) delete entry.detail;

  const task = writeQueue.then(async () => {
    try {
      const existing = await readDiagnostics();
      existing.push(entry);
      const bounded = existing.length > MAX_DIAGNOSTIC_ENTRIES
        ? existing.slice(existing.length - MAX_DIAGNOSTIC_ENTRIES)
        : existing;
      await chrome.storage.local.set({ [DIAGNOSTICS_KEY]: bounded });
    } catch {
      // Diagnostic storage must never break extension behavior.
    }
  });
  writeQueue = task.catch(() => undefined);
  return task;
}

function formatEntry(entry: DiagnosticEntry): string {
  const lvl = entry.level.toUpperCase();
  const safeEvent = sanitizeDiagnosticString(entry.event) || 'event';
  const detail = sanitizeDiagnosticDetail(entry.detail);
  const fields = detail
    ? ' ' + Object.entries(detail).map(([k, v]) => `${k}=${JSON.stringify(v)}`).join(' ')
    : '';
  return `${entry.ts} [${lvl}] ${entry.area} ${safeEvent}${fields}`;
}

export function formatDiagnosticsReport(entries: DiagnosticEntry[], context: DiagnosticsReportContext): string {
  const version = sanitizeDiagnosticString(context.extensionVersion) || 'unknown';
  const eyesParts: string[] = [];
  if (context.eyesHost) eyesParts.push(`host=${sanitizeDiagnosticString(context.eyesHost)}`);
  if (context.hubVersion) eyesParts.push(`hub=v${sanitizeDiagnosticString(context.hubVersion)}`);
  if (typeof context.agentCount === 'number' && Number.isFinite(context.agentCount)) {
    eyesParts.push(`agents=${context.agentCount}`);
  }
  const eyesLine = `${sanitizeDiagnosticString(context.eyesStatus || 'unknown')}${eyesParts.length ? ` (${eyesParts.join(', ')})` : ''}`;

  const handsParts: string[] = [];
  if (typeof context.handsConnected === 'boolean') handsParts.push(`connected=${context.handsConnected}`);
  if (context.handsHubOff) handsParts.push('hubOff=true');
  if (context.handsHost) handsParts.push(`host=${sanitizeDiagnosticString(context.handsHost)}`);
  const handsStateLabel = context.handsEnabled === undefined ? 'unknown' : context.handsEnabled ? 'on' : 'off';
  const handsLine = `${handsStateLabel}${handsParts.length ? ` (${handsParts.join(', ')})` : ''}`;

  const lines = [
    'Foveo Extension Diagnostics',
    `Generated: ${new Date().toISOString()}`,
    `Extension: v${version}`,
    `Eyes: ${eyesLine}`,
    `Hands: ${handsLine}`,
    '',
    `Events (${entries.length}):`,
  ];

  if (entries.length === 0) {
    lines.push('(none)');
  } else {
    for (const entry of entries) {
      lines.push(formatEntry(entry));
    }
  }

  return lines.join('\n') + '\n';
}
