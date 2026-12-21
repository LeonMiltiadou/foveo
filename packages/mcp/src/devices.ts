import { createHash, randomBytes, randomUUID, timingSafeEqual } from 'node:crypto';
import { existsSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import type { PinStore } from './store.js';

export interface BrowserLink {
  owner: string;
  receipt: string;
  receivedAtMs?: number;
  batchId?: string;
}

interface Device {
  browser?: BrowserLink;
  id: string;
  label: string;
  tokenHash: string;
  createdAt: string;
  lastUsedAt: string | null;
}

export function tokenHash(token: string): string {
  return createHash('sha256').update(token).digest('hex');
}

export class Devices {
  private readonly path: string;

  constructor(private store: PinStore) {
    this.path = join(store.paths.baseDir, 'devices.json');
  }

  private read(): Device[] {
    return existsSync(this.path) ? JSON.parse(readFileSync(this.path, 'utf8')) : [];
  }

  private save(devices: Device[]) {
    const tmp = this.path + '.' + randomUUID() + '.tmp';
    writeFileSync(tmp, JSON.stringify(devices, null, 2) + '\n', { mode: 0o600, flag: 'wx' });
    renameSync(tmp, this.path);
  }

  list() {
    return this.read().map(({ id, label, createdAt, lastUsedAt }) => ({ id, label, createdAt, lastUsedAt }));
  }

  listBrowsers() {
    return this.read()
      .filter(d => Boolean(d.browser) || d.label === 'Browser extension')
      .map(({ id, label, createdAt, lastUsedAt }) => ({ id, label, createdAt, lastUsedAt }));
  }

  issue(label: string, browser?: BrowserLink) {
    return this.store.withLock(() => {
      const token = randomBytes(32).toString('hex');
      const deviceId = randomUUID();
      this.save([...this.read(), {
        id: deviceId, label, browser, tokenHash: tokenHash(token), createdAt: new Date().toISOString(), lastUsedAt: null,
      }]);
      return { token, deviceId };
    });
  }

  authenticate(token?: string): boolean {
    return Boolean(this.authenticatedId(token));
  }

  authenticatedId(token?: string): string | false {
    if (!token || !/^[a-f0-9]{64}$/.test(token)) return false;
    const hash = Buffer.from(tokenHash(token), 'hex');
    return this.store.withLock(() => {
      const devices = this.read();
      const device = devices.find(d => /^[a-f0-9]{64}$/.test(d.tokenHash) &&
        timingSafeEqual(hash, Buffer.from(d.tokenHash, 'hex')));
      if (!device) return false;
      // Coalesce the popup's concurrent health and inbox polls.
      if (!device.lastUsedAt || Date.now() - Date.parse(device.lastUsedAt) >= 1000) {
        device.lastUsedAt = new Date().toISOString();
        this.save(devices);
      }
      return device.id;
    });
  }

  browserStatus(owner: string, receipt: string) {
    const device = this.read().find(d => d.browser?.owner === owner && d.browser.receipt === receipt);
    if (!device) return { state: 'missing' };
    const receivedAtMs = device.browser?.receivedAtMs;
    if (receivedAtMs) return { state: 'sent', receivedAtMs, batchId: device.browser?.batchId };
    return { state: device.lastUsedAt ? 'verified' : 'redeemed' };
  }

  browserReceived(id: string, batchId: string) {
    this.store.withLock(() => {
      const devices = this.read();
      const browser = devices.find(d => d.id === id)?.browser;
      if (!browser) return;
      browser.batchId = batchId;
      browser.receivedAtMs = Date.now();
      this.save(devices);
    });
  }

  revoke(id: string): boolean {
    return this.store.withLock(() => {
      const devices = this.read();
      const remaining = devices.filter(d => d.id !== id);
      if (remaining.length === devices.length) return false;
      this.save(remaining);
      return true;
    });
  }
}
