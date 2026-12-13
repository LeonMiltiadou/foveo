import { randomUUID } from 'node:crypto';
import { tokenHash } from './devices.js';

type ClientInfo = { name: string; version?: string };
const MAX_CLIENTS = 128;
const MAX_IDLE = 30 * 60_000;

// The transport stays request-scoped. Only the authenticated handshake metadata
// survives, so clients sharing a token never inherit each other's names.
export class Clients {
  private sessions = new Map<string, { client: ClientInfo; seen: number; owner?: string }>();

  register(info: ClientInfo, token?: string) {
    const id = randomUUID();
    const client = { name: info.name.trim().slice(0, 100) || 'AI agent', version: info.version?.slice(0, 100) };
    if (this.sessions.size >= MAX_CLIENTS) this.sessions.delete(this.sessions.keys().next().value!);
    this.sessions.set(id, { client, seen: Date.now(), owner: token && tokenHash(token) });
    return id;
  }

  touch(id: string, token?: string) {
    const entry = this.sessions.get(id);
    if (!entry || entry.owner !== (token && tokenHash(token))) return;
    entry.seen = Date.now();
    return entry.client.name;
  }

  list() {
    const recent = new Map<string, ClientInfo & { lastSeenAt: string }>();
    for (const { client, seen } of this.sessions.values()) {
      if (Date.now() - seen > MAX_IDLE) continue;
      const lastSeenAt = new Date(seen).toISOString();
      if ((recent.get(client.name)?.lastSeenAt ?? '') < lastSeenAt) {
        recent.set(client.name, { ...client, lastSeenAt });
      }
    }
    return [...recent.values()];
  }
}
