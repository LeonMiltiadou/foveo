import { createHash, randomBytes, randomUUID, timingSafeEqual } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import type { PinStore } from '../store.js';
import { PolicySchema, ScopeSchema, type Policy, type Scope, type Surface } from './generated.js';

export interface HandsPaths {
  policy: string;
  dir: string;
  tokens: string;
  log: string;
}

export function handsPaths(baseDir: string): HandsPaths {
  const dir = path.join(baseDir, 'hands');
  return {
    policy: path.join(baseDir, 'hands.json'),
    dir,
    tokens: path.join(dir, 'tokens.json'),
    log: path.join(dir, 'log.jsonl'),
  };
}

export function ensureHandsDir(paths: HandsPaths): void {
  fs.mkdirSync(paths.dir, { recursive: true, mode: 0o700 });
  try {
    fs.chmodSync(paths.dir, 0o700);
  } catch {
    // Ignore on non-POSIX filesystems
  }
}

function writePrivate(file: string, text: string): void {
  const tmp = `${file}.${randomUUID()}.tmp`;
  fs.writeFileSync(tmp, text, { mode: 0o600, flag: 'wx' });
  fs.renameSync(tmp, file);
}

export interface PolicyRead {
  policy: Policy;
  /** Set when hands.json exists but is invalid. Hands then stays off: it fails closed. */
  error?: string;
}

const cache = new Map<string, { key: string; read: PolicyRead }>();

export function readPolicy(baseDir: string): PolicyRead {
  const file = handsPaths(baseDir).policy;
  let stat: fs.Stats;
  try {
    stat = fs.statSync(file);
  } catch {
    return { policy: PolicySchema.parse({}) };
  }
  const key = `${stat.mtimeMs}:${stat.size}:${stat.ino}`;
  const hit = cache.get(file);
  if (hit?.key === key) return hit.read;
  let read: PolicyRead;
  try {
    const policy = JSON.parse(fs.readFileSync(file, 'utf8'));
    // Ignore only the retired preference. Keep all other policy checks strict.
    if (policy && typeof policy === 'object') delete policy.pace;
    const parsed = PolicySchema.safeParse(policy);
    read = parsed.success
      ? { policy: parsed.data }
      : { policy: PolicySchema.parse({}), error: parsed.error.issues.map((i) => `${i.path.join('.') || 'policy'}: ${i.message}`).join('; ') };
  } catch {
    read = { policy: PolicySchema.parse({}), error: 'hands.json is not valid JSON' };
  }
  cache.set(file, { key, read });
  return read;
}

/** Read, change and write under the store lock, so two concurrent edits never undo each other. */
export function writePolicy(store: PinStore, patch: Partial<Policy>): Policy {
  const baseDir = store.paths.baseDir;
  return store.withLock(() => {
    cache.delete(handsPaths(baseDir).policy);
    const current = readPolicy(baseDir);
    if (current.error) throw new Error(`Fix ${handsPaths(baseDir).policy} first: ${current.error}`);
    const next = PolicySchema.parse({ ...current.policy, ...patch });
    writePrivate(handsPaths(baseDir).policy, JSON.stringify(next, null, 2) + '\n');
    return next;
  });
}

interface StoredToken {
  id: string;
  label: string;
  scopes: Scope[];
  surface?: Surface;
  tokenHash: string;
  createdAt: string;
  expiresAt: string;
}

const TOKEN_RE = /^fvh_[a-f0-9]{64}$/;
const hashToken = (token: string) => createHash('sha256').update(token).digest('hex');

/** Scoped Hands tokens. Only hashes are stored; the token is shown once. */
export class HandsTokens {
  private readonly paths: HandsPaths;

  constructor(private readonly store: PinStore) {
    this.paths = handsPaths(store.paths.baseDir);
  }

  /** Only a missing file is an empty store. Anything unreadable stops here, so it is never overwritten. */
  private read(): StoredToken[] {
    let text: string;
    try {
      text = fs.readFileSync(this.paths.tokens, 'utf8');
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === 'ENOENT') return [];
      throw new Error(`Cannot read ${this.paths.tokens}`);
    }
    const parsed = JSON.parse(text) as unknown;
    const valid = Array.isArray(parsed) && parsed.every((t) => t && typeof t === 'object' &&
      typeof t.id === 'string' && typeof t.tokenHash === 'string' && typeof t.expiresAt === 'string' &&
      Array.isArray(t.scopes) && t.scopes.every((scope: unknown) => ScopeSchema.safeParse(scope).success));
    if (!valid) throw new Error(`${this.paths.tokens} is not a valid token store`);
    return parsed as StoredToken[];
  }

  private save(tokens: StoredToken[]): void {
    ensureHandsDir(this.paths);
    writePrivate(this.paths.tokens, JSON.stringify(tokens, null, 2) + '\n');
  }

  create(input: { scopes: Scope[]; ttl_ms: number; label: string; surface?: Surface }, replaceLabel = false) {
    const scopes = [...new Set(input.scopes.map((s) => ScopeSchema.parse(s)))];
    return this.store.withLock(() => {
      const token = `fvh_${randomBytes(32).toString('hex')}`;
      const now = Date.now();
      const record: StoredToken = {
        id: `ht_${randomBytes(6).toString('hex')}`,
        label: input.label,
        scopes,
        ...(input.surface ? { surface: input.surface } : {}),
        tokenHash: hashToken(token),
        createdAt: new Date(now).toISOString(),
        expiresAt: new Date(now + input.ttl_ms).toISOString(),
      };
      const kept = this.read().filter((t) => Date.parse(t.expiresAt) > now && (!replaceLabel || t.label !== input.label));
      this.save([...kept, record]);
      return { id: record.id, token, label: record.label, scopes, expires_at: record.expiresAt };
    });
  }

  /** Null for an unknown or expired token. Throws when the store cannot be read, so that is never mistaken for a revoked token. */
  authenticate(token: string | undefined): { id: string; scopes: Set<Scope>; surface?: Surface } | null {
    if (!token || !TOKEN_RE.test(token)) return null;
    const hash = Buffer.from(hashToken(token), 'hex');
    const now = Date.now();
    const stored = this.read();
    const found = stored.find((t) => /^[a-f0-9]{64}$/.test(t.tokenHash) &&
      timingSafeEqual(hash, Buffer.from(t.tokenHash, 'hex')));
    if (!found || !(Date.parse(found.expiresAt) > now)) return null;
    return { id: found.id, scopes: new Set(found.scopes), surface: found.surface };
  }

  list() {
    const now = Date.now();
    return this.read().map(({ id, label, scopes, surface, createdAt, expiresAt }) => ({
      id, label, scopes, surface, created_at: createdAt, expires_at: expiresAt, expired: !(Date.parse(expiresAt) > now),
    }));
  }

  revoke(id: string): boolean {
    return this.store.withLock(() => {
      const tokens = this.read();
      const remaining = tokens.filter((t) => t.id !== id);
      if (remaining.length === tokens.length) return false;
      this.save(remaining);
      return true;
    });
  }
}
