import { batchPrompt } from './prompt.js';
import { parseDesktop } from './desktop.js';
import { networkErrors } from './network.js';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { ensureDirectories, getRuntimePaths, resolveRetentionDays } from './config.js';
import type {
  BatchRecord,
  BatchSummary,
  CaptureRecord,
  ConsoleErrorEntry,
  BrowserSubmission,
  PinInput,
  PinRecord,
  PinStatus,
  PinStoreData,
  PinSubmissionInput,
  PruneExpiredBatchesResult,
  RecentBatchItem,
  RecentBatchPinItem,
  RuntimePaths,
} from './types.js';

const PNG_MAGIC = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
const MAX_CAPTURE_BYTES = 18 * 1024 * 1024; // 18 MB decoded PNG ceiling
const LOCK_RETRY_MS = 20;
const LOCK_TIMEOUT_MS = 4000;
const STALE_LOCK_MS = 15000;
const DAY_MS = 24 * 60 * 60 * 1000;
const MAX_PRUNE_CHECK_INTERVAL_MS = 30_000;

function hasOwnKey<T>(record: Record<string, T>, key: string): boolean {
  return Object.prototype.hasOwnProperty.call(record, key);
}

function parseTimestampMs(iso: string | undefined): number | undefined {
  if (typeof iso !== 'string' || !iso.trim()) return undefined;
  const ms = Date.parse(iso);
  return Number.isFinite(ms) ? ms : undefined;
}

export function formatSourceLabel(options: {
  source: 'browser' | 'desktop';
  url?: string;
  title?: string;
  appName?: string;
}): string {
  if (options.source === 'desktop') {
    const app = options.appName?.trim();
    return app || 'Mac';
  }

  const rawUrl = options.url?.trim();
  if (rawUrl) {
    try {
      const parsed = new URL(rawUrl);
      if ((parsed.protocol === 'http:' || parsed.protocol === 'https:') && parsed.host) {
        const host = parsed.host;
        const segments = parsed.pathname.split('/').filter(Boolean);
        if (segments.length === 0) return host;
        if (segments.length <= 2) {
          const joined = '/' + segments.join('/');
          if (joined.length <= 32) return `${host}${joined}`;
        }
        const firstTwo = '/' + segments.slice(0, 2).join('/');
        if (firstTwo.length <= 28) return `${host}${firstTwo}/…`;
        const firstOne = '/' + segments[0];
        if (firstOne.length <= 28) return `${host}${firstOne}${segments.length > 1 ? '/…' : ''}`;
        return `${host}/${segments[0].slice(0, 24)}…`;
      }
    } catch {
      // Fall back to page title or 'Browser'
    }
  }

  return options.title?.trim() || 'Browser';
}

function captureIds(pin: PinRecord): string[] {
  return pin.captureIds ?? (pin.captureId ? [pin.captureId] : []);
}

export function normalizeBatchId(raw: string | undefined): string | undefined {
  if (typeof raw !== 'string') return undefined;
  const trimmed = raw.trim();
  if (!trimmed) return undefined;
  const match = /^#?(\d+)$/.exec(trimmed);
  if (!match) return trimmed;
  const num = Number.parseInt(match[1], 10);
  if (!Number.isFinite(num) || num < 0) return trimmed;
  return `#${num}`;
}

export function parseBatchNumber(batchId: string | undefined): number {
  const normalized = normalizeBatchId(batchId);
  if (!normalized) return 0;
  const match = /^#(\d+)$/.exec(normalized);
  return match ? Number.parseInt(match[1], 10) : 0;
}

export function extractOrigin(url: string): string {
  try {
    const parsed = new URL(url);
    return parsed.protocol === 'desktop:' ? 'desktop://' + parsed.host : parsed.origin;
  } catch {
    return url;
  }
}

export function getEffectiveBatchKey(pin: PinRecord): string {
  return normalizeBatchId(pin.batchId) ?? `legacy:${extractOrigin(pin.url)}`;
}

function createEmptyStore(nextBatchNumber = 1): PinStoreData {
  return {
    version: 1,
    nextBatchNumber: Math.max(1, Math.floor(nextBatchNumber)),
    batches: {},
    pins: [],
    captures: {},
  };
}

export class PinStore {
  public readonly paths: RuntimePaths;
  private lastPruneCheckMs = 0;
  private lastPruneMtimeMs = -1;

  constructor(overrideDir?: string) {
    this.paths = getRuntimePaths(overrideDir);
    try {
      this.maybePruneExpiredBatches();
    } catch {
      // Ignore retention check errors during store initialization
    }
  }

  public withLock<T>(fn: () => T): T {
    ensureDirectories(this.paths);
    const deadline = Date.now() + LOCK_TIMEOUT_MS;
    let lockFd: number | null = null;

    while (lockFd === null) {
      try {
        lockFd = fs.openSync(this.paths.lockPath, 'wx', 0o600);
        fs.writeFileSync(lockFd, `${process.pid}\n`);
      } catch (err: unknown) {
        const code = (err as NodeJS.ErrnoException)?.code;
        if (code !== 'EEXIST') {
          throw err;
        }
        // Check for stale lock from a crashed process
        try {
          const stat = fs.statSync(this.paths.lockPath);
          if (Date.now() - stat.mtimeMs > STALE_LOCK_MS) {
            fs.unlinkSync(this.paths.lockPath);
            continue;
          }
        } catch {
          continue;
        }
        if (Date.now() >= deadline) {
          throw new Error('Timed out waiting for Foveo store lock');
        }
        // Short synchronous backoff
        const waitUntil = Date.now() + LOCK_RETRY_MS;
        while (Date.now() < waitUntil) {
          // spin briefly
        }
      }
    }

    try {
      return fn();
    } finally {
      try {
        fs.closeSync(lockFd);
      } catch {
        // ignore
      }
      try {
        fs.unlinkSync(this.paths.lockPath);
      } catch {
        // ignore
      }
    }
  }

  public readStore(): PinStoreData {
    if (!fs.existsSync(this.paths.storePath)) {
      return createEmptyStore();
    }
    try {
      const raw = fs.readFileSync(this.paths.storePath, 'utf8');
      const parsed = JSON.parse(raw) as Partial<PinStoreData>;
      if (parsed && Array.isArray(parsed.pins) && parsed.captures && typeof parsed.captures === 'object') {
        const batches: Record<string, BatchRecord> =
          parsed.batches && typeof parsed.batches === 'object'
            ? (parsed.batches as Record<string, BatchRecord>)
            : {};

        let maxBatchNum = 0;
        for (const rec of Object.values(batches)) {
          if (typeof rec?.number === 'number' && Number.isFinite(rec.number) && rec.number > maxBatchNum) {
            maxBatchNum = rec.number;
          }
        }
        for (const pin of parsed.pins) {
          const pinNum = parseBatchNumber(pin.batchId);
          if (pinNum > maxBatchNum) {
            maxBatchNum = pinNum;
          }
        }

        const parsedNext =
          typeof parsed.nextBatchNumber === 'number' &&
          Number.isInteger(parsed.nextBatchNumber) &&
          parsed.nextBatchNumber >= 1
            ? parsed.nextBatchNumber
            : 1;

        return {
          version: 1,
          nextBatchNumber: Math.max(parsedNext, maxBatchNum + 1),
          batches,
          pins: parsed.pins,
          captures: parsed.captures as Record<string, CaptureRecord>,
        };
      }
    } catch {
      // Fall back to empty store if corrupted
    }
    return createEmptyStore();
  }

  private writeStoreAtomic(data: PinStoreData): void {
    ensureDirectories(this.paths);
    const tmpPath = `${this.paths.storePath}.${process.pid}.${crypto.randomBytes(4).toString('hex')}.tmp`;
    fs.writeFileSync(tmpPath, JSON.stringify(data, null, 2) + '\n', { encoding: 'utf8', mode: 0o600 });
    fs.renameSync(tmpPath, this.paths.storePath);
  }

  private resolveSafeCaptureFilePath(fileName: string): string | null {
    if (typeof fileName !== 'string' || !fileName.endsWith('.png')) return null;
    if (
      path.basename(fileName) !== fileName ||
      fileName.includes('/') ||
      fileName.includes('\\') ||
      fileName.includes('\0') ||
      fileName.includes('..')
    ) {
      return null;
    }
    const capturesRoot = path.resolve(this.paths.capturesDir);
    const candidate = path.resolve(capturesRoot, fileName);
    if (!candidate.startsWith(capturesRoot + path.sep)) return null;
    try {
      const st = fs.lstatSync(candidate);
      if (!st.isFile() || st.isSymbolicLink()) return null;
      const realRoot = fs.realpathSync(capturesRoot);
      const realCandidate = fs.realpathSync(candidate);
      if (!realCandidate.startsWith(realRoot + path.sep)) return null;
      return realCandidate;
    } catch {
      return null;
    }
  }

  private findBatchThumbnailFile(store: PinStoreData, batchKey: string, batchPins?: PinRecord[]): string | null {
    const batchRec = hasOwnKey(store.batches, batchKey) ? store.batches[batchKey] : undefined;
    const pins = (batchPins ?? store.pins.filter((p) => getEffectiveBatchKey(p) === batchKey))
      .slice()
      .sort((a, b) => a.number - b.number || a.createdAt.localeCompare(b.createdAt));

    const candidateIds: string[] = [];
    const seen = new Set<string>();
    const pushCandidate = (id: string | undefined) => {
      if (!id || seen.has(id)) return;
      seen.add(id);
      candidateIds.push(id);
    };

    pushCandidate(batchRec?.captureId);
    for (const id of batchRec?.captureIds ?? []) pushCandidate(id);
    for (const pin of pins) {
      for (const id of captureIds(pin)) pushCandidate(id);
    }
    for (const cap of Object.values(store.captures)) {
      if (normalizeBatchId(cap.batchId) === batchKey) {
        pushCandidate(cap.id);
      }
    }

    for (const capId of candidateIds) {
      const rec = hasOwnKey(store.captures, capId) ? store.captures[capId] : undefined;
      if (!rec) continue;
      const safePath = this.resolveSafeCaptureFilePath(rec.fileName);
      if (safePath) return safePath;
    }

    return null;
  }

  public readBatchThumbnail(rawBatchId: string | undefined): Buffer | null {
    this.maybePruneExpiredBatches();
    const batchId = normalizeBatchId(rawBatchId);
    if (!batchId) return null;
    const store = this.readStore();
    const batchRec = hasOwnKey(store.batches, batchId) ? store.batches[batchId] : undefined;
    const batchPins = store.pins.filter((p) => getEffectiveBatchKey(p) === batchId);
    if (!batchRec && batchPins.length === 0) return null;

    const filePath = this.findBatchThumbnailFile(store, batchId, batchPins);
    if (!filePath) return null;

    try {
      const buf = fs.readFileSync(filePath);
      if (buf.length < PNG_MAGIC.length || !buf.subarray(0, PNG_MAGIC.length).equals(PNG_MAGIC)) {
        return null;
      }
      return buf;
    } catch {
      return null;
    }
  }

  private pruneUnreferencedAssets(store: PinStoreData): number {
    let prunedCaptures = 0;
    const referencedCaptures = new Set(store.pins.flatMap(captureIds));
    for (const batch of Object.values(store.batches)) {
      if (batch.captureId) referencedCaptures.add(batch.captureId);
      for (const id of batch.captureIds ?? []) referencedCaptures.add(id);
    }
    for (const [id, rec] of Object.entries(store.captures)) {
      if (!referencedCaptures.has(id)) {
        delete store.captures[id];
        prunedCaptures += 1;
        const safePath = this.resolveSafeCaptureFilePath(rec.fileName);
        if (safePath) {
          try {
            fs.unlinkSync(safePath);
          } catch {
            // ignore
          }
        }
      }
    }

    const referencedBatches = new Set(
      store.pins.map((p) => normalizeBatchId(p.batchId)).filter((id): id is string => Boolean(id)),
    );
    for (const id of Object.keys(store.batches)) {
      if (!store.batches[id].shotStatus && !referencedBatches.has(normalizeBatchId(id) || id)) {
        delete store.batches[id];
      }
    }

    return prunedCaptures;
  }

  public addSubmission(raw: PinSubmissionInput): {
    batch: BatchRecord;
    batchId: string;
    origin: string;
    pins: PinRecord[];
    captureId?: string;
    captures: CaptureRecord[];
  } {
    if (raw?.source !== undefined && raw.source !== 'browser' && raw.source !== 'desktop') {
      throw new Error('Unknown capture source');
    }
    const input = raw?.source === 'desktop' ? parseDesktop(raw) : raw;
    const browser = input?.source !== 'desktop' ? input : undefined;
    if (!input || (browser && (typeof browser.url !== 'string' || !Array.isArray(browser.pins) ||
        !browser.pins.length || browser.pins.some(p => !p.element)))) {
      throw new Error('Submission must include a url and at least one pin');
    }

    const now = new Date().toISOString();
    const origin = extractOrigin(input.url);
    const targetId = typeof input.targetId === 'string' && input.targetId.trim() ? input.targetId.trim() : undefined;
    const targetName =
      typeof input.targetName === 'string' && input.targetName.trim() ? input.targetName.trim() : undefined;

    const numbers = input.pins.map((pin, index) => Number.isFinite(pin.number) ? pin.number : index + 1);
    const images: NonNullable<BrowserSubmission['captures']> = input.captures?.length ? input.captures : browser?.screenshotDataUrl
      ? [{ screenshotDataUrl: browser.screenshotDataUrl, pinNumbers: numbers, viewport: browser.viewport,
          scrollX: browser.pins[0].scrollX, scrollY: browser.pins[0].scrollY }]
      : [];
    if (!Array.isArray(images) || (browser && images.length > 4)) throw new Error('Expected up to four screenshots');
    const decoded = images.map(({ screenshotDataUrl, pinNumbers, scrollX, scrollY, viewport }) => {
      if (!Array.isArray(pinNumbers) || (browser && !pinNumbers.length) || pinNumbers.some(n => !numbers.includes(n))) {
        throw new Error('Each screenshot must reference pins in this submission');
      }
      const id = `cap_${Date.now()}_${crypto.randomBytes(4).toString('hex')}`;
      const record: CaptureRecord = {
        id, url: input.url, title: input.title || '', createdAt: now,
        fileName: `${id}.png`, mimeType: 'image/png', pinNumbers, scrollX, scrollY, viewport,
      };
      return { record, png: decodePngDataUrl(screenshotDataUrl) };
    });
    const captures = decoded.map(image => image.record);
    const captureId = captures[0]?.id;
    const failures = networkErrors(browser?.networkErrors);
    const consoleErrors: ConsoleErrorEntry[] = Array.isArray(browser?.consoleErrors)
      ? browser.consoleErrors.slice(-20).map((entry) => ({
          type: entry.type === 'unhandledrejection' ? 'unhandledrejection' : 'error',
          message: String(entry.message ?? '').slice(0, 500),
          timestamp: typeof entry.timestamp === 'string' ? entry.timestamp : now,
        }))
      : [];

    const created = this.withLock(() => {
      const store = this.readStore();
      const batchNumber = store.nextBatchNumber;
      const batchId = `#${batchNumber}`;
      store.nextBatchNumber = batchNumber + 1;

      for (const capture of captures) capture.batchId = batchId;
      const rawBrowserNote =
        typeof browser?.batchNote === 'string'
          ? browser.batchNote.trim()
          : typeof browser?.note === 'string'
            ? browser.note.trim()
            : '';
      const batch: BatchRecord = {
        source: input.source ?? 'browser',
        ...(input.source === 'desktop' ? {
          appName: input.appName, windowTitle: input.windowTitle, batchNote: input.batchNote,
          captureIds: captures.map(c => c.id),
          shotStatus: input.pins.length ? undefined : 'open',
        } : {
          ...(rawBrowserNote ? { batchNote: rawBrowserNote } : {}),
          ...(captures.length ? { captureIds: captures.map(c => c.id) } : {}),
        }),
        id: batchId,
        number: batchNumber,
        origin,
        url: input.url,
        title: input.title || '',
        createdAt: now,
        ...(captureId ? { captureId } : {}),
        ...(targetId ? { targetId } : {}),
        ...(targetName ? { targetName } : {}),
      };

      const existingPinIds = new Set(store.pins.map((p) => p.id));
      const items: PinInput[] = input.pins;
      const createdPins: PinRecord[] = items.map((item, idx) => {
        const requestedId =
          typeof item.id === 'string' && item.id.trim()
            ? item.id.trim()
            : `pin_${Date.now()}_${crypto.randomBytes(4).toString('hex')}`;
        // Never steal or overwrite pin IDs that belong to earlier batches
        let uniqueId = requestedId;
        if (existingPinIds.has(uniqueId)) {
          uniqueId = `${requestedId}_b${batchNumber}`;
          while (existingPinIds.has(uniqueId)) {
            uniqueId = `${requestedId}_b${batchNumber}_${crypto.randomBytes(2).toString('hex')}`;
          }
        }
        existingPinIds.add(uniqueId);
        const number = numbers[idx];
        const ids = captures.filter(c => c.pinNumbers?.includes(number)).map(c => c.id);
        const viewport = item.viewport ?? browser?.viewport;

        return {
          id: uniqueId,
          batchId,
          number,
          source: batch.source,
          ...(browser ? { kind: item.kind ?? 'element' } : {
            x: item.x, y: item.y, bounds: item.bounds, captureIndex: item.captureIndex,
          }),
          scrollX: Number(item.scrollX) || 0,
          scrollY: Number(item.scrollY) || 0,
          note: String(item.note ?? '').trim(),
          status: 'open',
          createdAt: now,
          url: input.url,
          title: input.title || '',
          viewport: {
            width: Number(viewport?.width) || 0,
            height: Number(viewport?.height) || 0,
            dpr: Number(viewport?.dpr) || 1,
          },
          element: item.element,
          consoleErrors,
          ...(failures.length ? { networkErrors: failures } : {}),
          ...(ids.length ? { captureId: ids[0], captureIds: ids } : {}),
        };
      });

      store.batches[batchId] = batch;
      store.pins = [...store.pins, ...createdPins];
      const written: string[] = [];
      try {
        for (const { record, png } of decoded) {
          const file = path.join(this.paths.capturesDir, record.fileName);
          fs.writeFileSync(file, png, { mode: 0o600, flag: 'wx' });
          written.push(file);
          store.captures[record.id] = record;
        }
        this.pruneUnreferencedAssets(store);
        this.writeStoreAtomic(store);
      } catch (error) {
        for (const file of written) fs.rmSync(file, { force: true });
        throw error;
      }

      return { batch, batchId, origin, pins: createdPins, captureId, captures };
    });

    return created;
  }

  public setBatchTargetName(rawBatchId: string, targetName: string): void {
    const batchId = normalizeBatchId(rawBatchId);
    const trimmed = targetName.trim();
    if (!batchId || !trimmed) return;
    this.withLock(() => {
      const store = this.readStore();
      if (!hasOwnKey(store.batches, batchId)) return;
      if (store.batches[batchId].targetName === trimmed) return;
      store.batches[batchId].targetName = trimmed;
      this.writeStoreAtomic(store);
    });
  }

  public getPins(filter: { status?: PinStatus | 'all'; url?: string; batchId?: string } = {}): {
    pins: PinRecord[];
    captures: CaptureRecord[];
    batches: Record<string, BatchRecord>;
  } {
    this.maybePruneExpiredBatches();
    const store = this.readStore();
    const statusFilter = filter.status ?? 'open';
    const urlFilter = filter.url?.trim().toLowerCase();
    const batchFilter = normalizeBatchId(filter.batchId);

    const pins = store.pins.filter((pin) => {
      if (statusFilter !== 'all' && pin.status !== statusFilter) {
        return false;
      }
      if (urlFilter && !pin.url.toLowerCase().includes(urlFilter)) {
        return false;
      }
      if (batchFilter && getEffectiveBatchKey(pin) !== batchFilter) {
        return false;
      }
      return true;
    });

    const seenCaptureIds = new Set<string>();
    const captures: CaptureRecord[] = [];
    const batches: Record<string, BatchRecord> = {};

    // Desktop images belong to the stack, including frames with no pin.
    const matchingIds = new Set(pins.map(pin => pin.batchId));
    for (const batch of Object.values(store.batches)) {
      if (batch.source !== 'desktop') continue;
      if (batchFilter && batch.id !== batchFilter) continue;
      if (urlFilter && !batch.url.toLowerCase().includes(urlFilter)) continue;
      if (!matchingIds.has(batch.id) && !(batch.shotStatus &&
          (statusFilter === 'all' || batch.shotStatus === statusFilter))) continue;
      batches[batch.id] = batch;
      for (const id of batch.captureIds ?? []) {
        if (store.captures[id]) {
          seenCaptureIds.add(id);
          captures.push(store.captures[id]);
        }
      }
    }

    for (const pin of pins) {
      const normalizedPinBatch = normalizeBatchId(pin.batchId);
      if (normalizedPinBatch && store.batches[normalizedPinBatch]) {
        batches[normalizedPinBatch] = store.batches[normalizedPinBatch];
      }
      for (const id of captureIds(pin)) {
        if (seenCaptureIds.has(id)) continue;
        const rec = store.captures[id];
        if (rec) {
          seenCaptureIds.add(id);
          captures.push(rec);
        }
      }
    }

    // Newest captures first
    captures.sort((a, b) => b.createdAt.localeCompare(a.createdAt));

    return { pins, captures, batches };
  }

  public markRead(ids: Set<string>, readBy: string): void {
    if (!ids.size) return;
    this.withLock(() => {
      const store = this.readStore();
      const open = new Set(store.pins.filter(pin => pin.status === 'open').map(pin => pin.batchId));
      let changed = false;
      for (const id of ids) {
        const batch = store.batches[id];
        if (!batch || batch.readAt || !(batch.shotStatus === 'open' || open.has(id))) continue;
        batch.readBy = readBy;
        batch.readAt = new Date().toISOString();
        changed = true;
      }
      if (changed) this.writeStoreAtomic(store);
    });
  }

  public recentBatches(limit: number): RecentBatchItem[] {
    this.maybePruneExpiredBatches();
    const store = this.readStore();
    const grouped = new Map<string, PinRecord[]>();

    for (const pin of store.pins) {
      const key = getEffectiveBatchKey(pin);
      const list = grouped.get(key) ?? [];
      list.push(pin);
      grouped.set(key, list);
    }

    interface CandidateBatch {
      id: string;
      number: number;
      createdAt: string;
      batchRec?: BatchRecord;
      pins: PinRecord[];
    }

    const candidates: CandidateBatch[] = [];
    for (const batch of Object.values(store.batches)) {
      if (!batch.shotStatus || grouped.has(batch.id)) continue;
      candidates.push({
        id: batch.id,
        number: batch.number,
        createdAt: batch.createdAt,
        batchRec: batch,
        pins: [],
      });
    }

    for (const [key, pins] of grouped.entries()) {
      const batchRec = hasOwnKey(store.batches, key) ? store.batches[key] : undefined;
      const sortedPins = pins
        .slice()
        .sort((a, b) => a.number - b.number || a.createdAt.localeCompare(b.createdAt));
      const sample = sortedPins[0];
      candidates.push({
        id: batchRec?.id ?? key,
        number: batchRec?.number ?? parseBatchNumber(key),
        createdAt: batchRec?.createdAt ?? sample.createdAt,
        batchRec,
        pins: sortedPins,
      });
    }

    candidates.sort((a, b) => b.number - a.number || b.createdAt.localeCompare(a.createdAt));

    return candidates.slice(0, limit).map((entry): RecentBatchItem => {
      const { id, createdAt, batchRec, pins } = entry;
      const sample = pins[0];
      const source: 'browser' | 'desktop' = batchRec?.source ?? sample?.source ?? 'browser';
      const url = batchRec?.url ?? sample?.url ?? '';
      const title = batchRec?.title ?? sample?.title ?? '';
      const hasOpenPins = pins.some((p) => p.status === 'open');
      const isOpen = pins.length > 0 ? hasOpenPins : batchRec?.shotStatus === 'open';
      const status: 'queued' | 'read' | 'resolved' = isOpen
        ? batchRec?.readAt
          ? 'read'
          : 'queued'
        : 'resolved';

      const latestPinResolvedAt = pins.reduce<string | undefined>(
        (acc, p) => (p.resolvedAt && (!acc || p.resolvedAt > acc) ? p.resolvedAt : acc),
        undefined,
      );
      const resolvedAt = status === 'resolved' ? (batchRec?.resolvedAt ?? latestPinResolvedAt) : undefined;
      const note = batchRec?.batchNote?.trim() || undefined;
      const targetName = batchRec?.targetName?.trim() || undefined;
      const pageUrl = source === 'browser' && url.trim() ? url.trim() : undefined;
      const pinItems: RecentBatchPinItem[] = pins.map((pin) => ({
        id: pin.id,
        number: pin.number,
        note: pin.note,
        status: pin.status,
      }));

      return {
        batchId: id,
        status,
        ...(batchRec?.readBy !== undefined ? { readBy: batchRec.readBy } : {}),
        ...(batchRec?.readAt !== undefined ? { readAt: batchRec.readAt } : {}),
        prompt: batchPrompt(id),
        pinCount: pinItems.length,
        createdAt,
        title,
        source,
        sourceLabel: formatSourceLabel({
          source,
          url,
          title,
          appName: batchRec?.appName,
        }),
        ...(pageUrl ? { pageUrl } : {}),
        ...(note ? { note } : {}),
        ...(targetName ? { targetName } : {}),
        ...(resolvedAt ? { resolvedAt } : {}),
        hasThumbnail: this.findBatchThumbnailFile(store, id, pins) !== null,
        pins: pinItems,
      };
    });
  }

  public getBatchSummaries(status: PinStatus | 'all' = 'open'): BatchSummary[] {
    this.maybePruneExpiredBatches();
    const store = this.readStore();
    const grouped = new Map<string, PinRecord[]>();

    for (const pin of store.pins) {
      const key = getEffectiveBatchKey(pin);
      const list = grouped.get(key) ?? [];
      list.push(pin);
      grouped.set(key, list);
    }

    const summaries: BatchSummary[] = [];
    for (const batch of Object.values(store.batches)) {
      if (!batch.shotStatus || grouped.has(batch.id) || (status !== 'all' && status !== batch.shotStatus)) continue;
      summaries.push({
        ...batch, openCount: 0, resolvedCount: 0, totalCount: 0,
        previewNote: batch.batchNote?.slice(0, 120) || '(screenshot)',
      });
    }
    for (const [key, pins] of grouped.entries()) {
      const openPins = pins
        .filter((p) => p.status === 'open')
        .sort((a, b) => a.number - b.number || a.createdAt.localeCompare(b.createdAt));
      const resolvedCount = pins.length - openPins.length;

      if (status === 'open' && openPins.length === 0) continue;
      if (status === 'resolved' && resolvedCount === 0) continue;

      const batchRec = store.batches[key];
      const sample = openPins[0] ?? pins[0];
      const previewSource = batchRec?.batchNote || openPins[0]?.note || pins[0]?.note || '';
      const trimmedPreview = previewSource.trim();
      const previewNote =
        trimmedPreview.length > 120 ? `${trimmedPreview.slice(0, 117)}...` : trimmedPreview || '(no note)';

      summaries.push({
        source: batchRec?.source,
        readAt: batchRec?.readAt,
        readBy: batchRec?.readBy,
        id: batchRec?.id ?? key,
        number: batchRec?.number ?? parseBatchNumber(key),
        origin: batchRec?.origin ?? extractOrigin(sample.url),
        url: batchRec?.url ?? sample.url,
        title: batchRec?.title ?? sample.title,
        createdAt: batchRec?.createdAt ?? sample.createdAt,
        openCount: openPins.length,
        resolvedCount,
        totalCount: pins.length,
        previewNote,
        ...(batchRec?.targetId ? { targetId: batchRec.targetId } : {}),
        ...(batchRec?.targetName ? { targetName: batchRec.targetName } : {}),
      });
    }

    summaries.sort((a, b) => b.number - a.number || b.createdAt.localeCompare(a.createdAt));
    return summaries;
  }

  public readCaptureBase64(capture: CaptureRecord): string | null {
    const filePath = path.join(this.paths.capturesDir, path.basename(capture.fileName));
    if (!fs.existsSync(filePath)) return null;
    try {
      const buf = fs.readFileSync(filePath);
      return buf.toString('base64');
    } catch {
      return null;
    }
  }

  public resolvePins(options: {
    batchId?: string;
    pinIds?: string[];
    all?: boolean;
    resolution?: string;
  }): {
    resolvedShots: number;
    resolvedIds: string[];
    remainingOpen: number;
    batchId?: string;
  } {
    const now = new Date().toISOString();
    const resolutionText = options.resolution?.trim() || undefined;
    const batchId = normalizeBatchId(options.batchId);
    const idSet = options.pinIds && options.pinIds.length > 0 ? new Set(options.pinIds) : null;

    if (options.all && (batchId || idSet)) {
      throw new Error('Do not combine all: true with batchId or pinIds');
    }

    if (!options.all && !batchId && !idSet) {
      throw new Error('Provide batchId, pinIds, or set all: true');
    }

    return this.withLock(() => {
      const store = this.readStore();
      const resolvedIds: string[] = [];
      let resolvedShots = 0;
      for (const batch of Object.values(store.batches)) {
        if (batch.shotStatus !== 'open' || idSet || (!options.all && batch.id !== batchId)) continue;
        batch.shotStatus = 'resolved';
        batch.resolution = resolutionText;
        batch.resolvedAt = now;
        resolvedShots++;
      }

      const touchedBatchKeys = new Set<string>();
      for (const pin of store.pins) {
        if (pin.status !== 'open') continue;
        const matches =
          Boolean(options.all) ||
          ((!batchId || getEffectiveBatchKey(pin) === batchId) && (!idSet || idSet.has(pin.id)));

        if (matches) {
          pin.status = 'resolved';
          pin.resolvedAt = now;
          if (resolutionText) {
            pin.resolution = resolutionText;
          }
          resolvedIds.push(pin.id);
          touchedBatchKeys.add(getEffectiveBatchKey(pin));
        }
      }

      for (const key of touchedBatchKeys) {
        if (!hasOwnKey(store.batches, key)) continue;
        const stillHasOpen = store.pins.some((p) => getEffectiveBatchKey(p) === key && p.status === 'open');
        if (!stillHasOpen) {
          store.batches[key].resolvedAt = now;
          if (resolutionText) {
            store.batches[key].resolution = resolutionText;
          }
        }
      }

      this.writeStoreAtomic(store);
      const remainingOpen = store.pins.filter((p) => p.status === 'open').length;
      return { resolvedShots, resolvedIds, remainingOpen, ...(batchId ? { batchId } : {}) };
    });
  }

  public resolveBatch(rawBatchId: string): { batchId: string; status: 'resolved' } | null {
    const batchId = normalizeBatchId(rawBatchId);
    if (!batchId) return null;

    return this.withLock(() => {
      const store = this.readStore();
      const batch = hasOwnKey(store.batches, batchId) ? store.batches[batchId] : undefined;
      const batchPins = store.pins.filter((p) => getEffectiveBatchKey(p) === batchId);
      if (!batch && batchPins.length === 0) return null;

      const now = new Date().toISOString();
      let hadOpenPin = false;
      for (const pin of batchPins) {
        if (pin.status !== 'resolved') {
          pin.status = 'resolved';
          pin.resolvedAt = now;
          hadOpenPin = true;
        } else if (!pin.resolvedAt) {
          pin.resolvedAt = now;
        }
      }

      if (batch) {
        const wasShotOpen = batch.shotStatus === 'open';
        if (batchPins.length === 0) {
          batch.shotStatus = 'resolved';
        } else {
          delete batch.shotStatus;
        }
        if (hadOpenPin || wasShotOpen || !batch.resolvedAt) {
          batch.resolvedAt = now;
        }
      }

      this.writeStoreAtomic(store);
      return { batchId, status: 'resolved' };
    });
  }

  public reopenBatch(rawBatchId: string): { batchId: string; status: 'open' } | null {
    const batchId = normalizeBatchId(rawBatchId);
    if (!batchId) return null;

    return this.withLock(() => {
      const store = this.readStore();
      const batch = hasOwnKey(store.batches, batchId) ? store.batches[batchId] : undefined;
      const batchPins = store.pins.filter((p) => getEffectiveBatchKey(p) === batchId);
      if (!batch && batchPins.length === 0) return null;

      for (const pin of batchPins) {
        pin.status = 'open';
        delete pin.resolvedAt;
        delete pin.resolution;
      }

      if (batch) {
        if (batchPins.length === 0) {
          batch.shotStatus = 'open';
        } else {
          delete batch.shotStatus;
        }
        delete batch.resolvedAt;
        delete batch.resolution;
      }

      this.writeStoreAtomic(store);
      return { batchId, status: 'open' };
    });
  }

  public clearResolvedBatches(): { clearedBatches: number; clearedPins: number } {
    return this.withLock(() => {
      const store = this.readStore();
      const grouped = new Map<string, PinRecord[]>();
      for (const pin of store.pins) {
        const key = getEffectiveBatchKey(pin);
        const list = grouped.get(key) ?? [];
        list.push(pin);
        grouped.set(key, list);
      }

      const resolvedKeys = new Set<string>();
      for (const [key, pins] of grouped.entries()) {
        if (pins.length > 0 && pins.every((p) => p.status === 'resolved')) {
          resolvedKeys.add(key);
        }
      }
      for (const [id, batch] of Object.entries(store.batches)) {
        const key = normalizeBatchId(id) ?? id;
        if (!grouped.has(key) && batch.shotStatus === 'resolved') {
          resolvedKeys.add(key);
        }
      }

      if (resolvedKeys.size === 0) {
        return { clearedBatches: 0, clearedPins: 0 };
      }

      const beforePins = store.pins.length;
      store.pins = store.pins.filter((p) => !resolvedKeys.has(getEffectiveBatchKey(p)));
      const clearedPins = beforePins - store.pins.length;

      for (const id of Object.keys(store.batches)) {
        const key = normalizeBatchId(id) ?? id;
        if (resolvedKeys.has(key)) {
          delete store.batches[id];
        }
      }

      this.pruneUnreferencedAssets(store);
      this.writeStoreAtomic(store);
      return { clearedBatches: resolvedKeys.size, clearedPins };
    });
  }

  private inspectExpiredBatches(
    store: PinStoreData,
    cutoffMs: number,
  ): { toDelete: Set<string>; toArchive: Set<string> } {
    const grouped = new Map<string, PinRecord[]>();
    for (const pin of store.pins) {
      const key = getEffectiveBatchKey(pin);
      const list = grouped.get(key) ?? [];
      list.push(pin);
      grouped.set(key, list);
    }

    const allKeys = new Set<string>(grouped.keys());
    for (const [id, batch] of Object.entries(store.batches)) {
      if (batch.shotStatus) {
        allKeys.add(normalizeBatchId(id) ?? id);
      }
    }

    const toDelete = new Set<string>();
    const toArchive = new Set<string>();

    for (const key of allKeys) {
      const pins = grouped.get(key) ?? [];
      const batchRec = hasOwnKey(store.batches, key) ? store.batches[key] : undefined;
      const isOpen = pins.length > 0 ? pins.some((p) => p.status === 'open') : batchRec?.shotStatus === 'open';
      const isResolved = !isOpen && (pins.length > 0 || batchRec?.shotStatus === 'resolved');

      const minPinCreatedAt = pins.reduce<string | undefined>(
        (acc, p) => (!acc || p.createdAt < acc ? p.createdAt : acc),
        undefined,
      );
      const maxPinResolvedAt = pins.reduce<string | undefined>(
        (acc, p) => (p.resolvedAt && (!acc || p.resolvedAt > acc) ? p.resolvedAt : acc),
        undefined,
      );
      const createdAt = batchRec?.createdAt ?? minPinCreatedAt;

      if (isResolved) {
        const resolvedAt = batchRec?.resolvedAt ?? maxPinResolvedAt;
        const ts = parseTimestampMs(resolvedAt ?? createdAt);
        if (ts !== undefined && ts < cutoffMs) {
          toDelete.add(key);
        }
      } else if (isOpen) {
        const ts = parseTimestampMs(batchRec?.readAt ?? createdAt);
        if (ts !== undefined && ts < cutoffMs) {
          toArchive.add(key);
        }
      }
    }

    return { toDelete, toArchive };
  }

  public pruneExpiredBatches(retentionDays?: number, nowMs: number = Date.now()): PruneExpiredBatchesResult {
    const days = resolveRetentionDays(retentionDays);
    if (days <= 0 || !fs.existsSync(this.paths.storePath)) {
      return { deletedBatches: 0, deletedPins: 0, archivedBatches: 0, deletedCaptures: 0 };
    }

    const cutoffMs = nowMs - days * DAY_MS;
    const preview = this.inspectExpiredBatches(this.readStore(), cutoffMs);
    if (preview.toDelete.size === 0 && preview.toArchive.size === 0) {
      return { deletedBatches: 0, deletedPins: 0, archivedBatches: 0, deletedCaptures: 0 };
    }

    return this.withLock(() => {
      const store = this.readStore();
      const { toDelete, toArchive } = this.inspectExpiredBatches(store, cutoffMs);
      if (toDelete.size === 0 && toArchive.size === 0) {
        return { deletedBatches: 0, deletedPins: 0, archivedBatches: 0, deletedCaptures: 0 };
      }

      const nowIso = new Date(nowMs).toISOString();
      const beforePins = store.pins.length;
      if (toDelete.size > 0) {
        store.pins = store.pins.filter((p) => !toDelete.has(getEffectiveBatchKey(p)));
        for (const id of Object.keys(store.batches)) {
          const key = normalizeBatchId(id) ?? id;
          if (toDelete.has(key)) {
            delete store.batches[id];
          }
        }
      }
      const deletedPins = beforePins - store.pins.length;

      if (toArchive.size > 0) {
        for (const pin of store.pins) {
          if (toArchive.has(getEffectiveBatchKey(pin)) && pin.status === 'open') {
            pin.status = 'resolved';
            pin.resolvedAt = nowIso;
          }
        }
        for (const id of Object.keys(store.batches)) {
          const key = normalizeBatchId(id) ?? id;
          if (!toArchive.has(key)) continue;
          const batchRec = store.batches[id];
          const hasPins = store.pins.some((p) => getEffectiveBatchKey(p) === key);
          if (!hasPins) {
            batchRec.shotStatus = 'resolved';
          } else {
            delete batchRec.shotStatus;
          }
          batchRec.resolvedAt = nowIso;
        }
      }

      const deletedCaptures = this.pruneUnreferencedAssets(store);
      this.writeStoreAtomic(store);
      return {
        deletedBatches: toDelete.size,
        deletedPins,
        archivedBatches: toArchive.size,
        deletedCaptures,
      };
    });
  }

  private maybePruneExpiredBatches(): void {
    const days = resolveRetentionDays();
    if (days <= 0) return;
    let mtimeMs: number;
    try {
      mtimeMs = fs.statSync(this.paths.storePath).mtimeMs;
    } catch {
      return;
    }
    const nowMs = Date.now();
    const intervalMs = Math.max(250, Math.min(MAX_PRUNE_CHECK_INTERVAL_MS, Math.floor((days * DAY_MS) / 4)));
    if (mtimeMs === this.lastPruneMtimeMs && nowMs - this.lastPruneCheckMs < intervalMs) {
      return;
    }
    this.pruneExpiredBatches(days, nowMs);
    this.lastPruneCheckMs = nowMs;
    try {
      this.lastPruneMtimeMs = fs.statSync(this.paths.storePath).mtimeMs;
    } catch {
      this.lastPruneMtimeMs = mtimeMs;
    }
  }

  public clearPins(options: { batchId?: string } = {}): {
    clearedPins: number;
    clearedCaptures: number;
    batchId?: string;
  } {
    const hasBatchSelector = options.batchId !== undefined;
    const batchId = normalizeBatchId(options.batchId);
    if (hasBatchSelector && !batchId) {
      throw new Error('batchId must not be empty; omit batchId to clear all pins');
    }

    return this.withLock(() => {
      const store = this.readStore();

      if (batchId) {
        const before = store.pins.length;
        store.pins = store.pins.filter((p) => getEffectiveBatchKey(p) !== batchId);
        const clearedPins = before - store.pins.length;
        delete store.batches[batchId];
        const clearedCaptures = this.pruneUnreferencedAssets(store);
        this.writeStoreAtomic(store);
        return { clearedPins, clearedCaptures, batchId };
      }

      const clearedPins = store.pins.length;
      const clearedCaptures = Object.keys(store.captures).length;

      // Remove all files inside capturesDir
      try {
        if (fs.existsSync(this.paths.capturesDir)) {
          for (const entry of fs.readdirSync(this.paths.capturesDir)) {
            if (entry.endsWith('.png')) {
              try {
                fs.unlinkSync(path.join(this.paths.capturesDir, entry));
              } catch {
                // ignore
              }
            }
          }
        }
      } catch {
        // ignore
      }

      // Preserve monotonic nextBatchNumber across full clears so batch IDs never collide
      this.writeStoreAtomic(createEmptyStore(store.nextBatchNumber));
      return { clearedPins, clearedCaptures };
    });
  }

  public getStats(): { openCount: number; resolvedCount: number; totalCount: number; openBatchCount: number; resolvedBatchCount: number } {
    this.maybePruneExpiredBatches();
    const store = this.readStore();
    let openCount = 0;
    let resolvedCount = 0;
    const batchKeys = new Set<string>();
    const openBatchKeys = new Set<string>();
    for (const batch of Object.values(store.batches)) {
      if (!batch.shotStatus) continue;
      batchKeys.add(batch.id);
      if (batch.shotStatus === 'open') openBatchKeys.add(batch.id);
    }
    for (const pin of store.pins) {
      const key = normalizeBatchId(pin.batchId) ?? `legacy:${extractOrigin(pin.url)}`;
      batchKeys.add(key);
      if (pin.status === 'open') {
        openCount += 1;
        openBatchKeys.add(key);
      } else {
        resolvedCount += 1;
      }
    }
    return {
      openCount,
      resolvedCount,
      totalCount: store.pins.length,
      openBatchCount: openBatchKeys.size,
      resolvedBatchCount: batchKeys.size - openBatchKeys.size,
    };
  }
}

export function decodePngDataUrl(dataUrl: string): Buffer {
  const prefix = 'data:image/png;base64,';
  const trimmed = dataUrl.trim();
  const base64 = trimmed.startsWith(prefix) ? trimmed.slice(prefix.length) : trimmed;
  const buf = Buffer.from(base64, 'base64');
  if (buf.length < PNG_MAGIC.length || !buf.subarray(0, PNG_MAGIC.length).equals(PNG_MAGIC)) {
    throw new Error('Invalid PNG screenshot payload');
  }
  if (buf.length > MAX_CAPTURE_BYTES) {
    throw new Error('Screenshot payload exceeds maximum allowed size');
  }
  return buf;
}
