import type http from 'node:http';
import { SERVER_VERSION } from '../config.js';
import type { PinStore } from '../store.js';
import { SurfaceSchema, TokenCreateInputSchema, type Scope } from './generated.js';
import { ALL_SCOPES, HandsError, sanitizeUserNote, type Caller, type HandsHub, type Principal } from './hub.js';
import { HandsTokens, readPolicy, writePolicy } from './policy.js';
import { sanitizePathname, type DiagnosticLogger } from '../logger.js';

const MAX_BODY_BYTES = 1024 * 1024;
const LOOPBACK = new Set(['127.0.0.1', '::1', '::ffff:127.0.0.1']);
const EXTENSION_ORIGIN = /^chrome-extension:\/\/([a-p]{32})$/;
const EXECUTOR_LABEL = 'Foveo for Chrome';
const EXECUTOR_TTL_MS = 30 * 86_400_000;
const FORWARD_HEADERS = ['x-forwarded-for', 'x-forwarded-host', 'forwarded', 'x-real-ip', 'tailscale-user-login', 'tailscale-user-name'];
const ENROLL_PATH = '/v1/hands/executor/enroll';

export interface HandsRouteContext {
  hub: HandsHub;
  store: PinStore;
  isDevice: (token: string) => boolean;
  verifyAdmin: (token: string | undefined) => boolean;
  /** The bridge is published beyond this machine (a public URL or a non-loopback listener). */
  publicMode: boolean;
  /** Spends a single-use Connect link minted by `POST /pair/create {"mode":"hands"}`. */
  redeemHandsLink: (nonce: unknown) => { ok: true } | { ok: false; reason: 'invalid' | 'expired' };
  logger?: DiagnosticLogger;
}

/** True when a request came straight from this machine, not through a proxy or a tunnel. */
export function isLocalRequest(req: http.IncomingMessage): boolean {
  if (!LOOPBACK.has(req.socket.remoteAddress ?? '')) return false;
  return !FORWARD_HEADERS.some((name) => req.headers[name] !== undefined);
}

function bearer(req: http.IncomingMessage): string | undefined {
  const header = req.headers.authorization;
  const match = typeof header === 'string' ? /^Bearer\s+(\S+)$/i.exec(header.trim()) : null;
  if (match) return match[1];
  const foveo = req.headers['x-foveo-token'];
  return typeof foveo === 'string' && foveo.trim() ? foveo.trim() : undefined;
}

function send(res: http.ServerResponse, status: number, body: unknown): void {
  if (res.headersSent) {
    res.end();
    return;
  }
  res.statusCode = status;
  res.setHeader('Content-Type', 'application/json; charset=utf-8');
  res.setHeader('Cache-Control', 'no-store');
  res.end(JSON.stringify(body));
}

function readBody(req: http.IncomingMessage): Promise<unknown> {
  return new Promise((resolve, reject) => {
    const chunks: Buffer[] = [];
    let size = 0;
    req.on('data', (chunk: Buffer) => {
      size += chunk.length;
      if (size > MAX_BODY_BYTES) {
        reject(new HandsError(413, 'too_large'));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => {
      if (!chunks.length) return resolve({});
      try {
        resolve(JSON.parse(Buffer.concat(chunks).toString('utf8')));
      } catch {
        reject(new HandsError(400, 'invalid_json'));
      }
    });
    req.on('error', reject);
  });
}

function need(principal: Principal, ...scopes: Array<Scope | 'admin'>): void {
  const ok = scopes.some((scope) => (scope === 'admin' ? principal.kind === 'admin' : principal.scopes.has(scope)));
  if (!ok) throw new HandsError(403, 'scope', `This token lacks ${scopes.join(' or ')}.`, { need: scopes });
}

/** The Host header names this machine's loopback listener, so a rebinding DNS name never reaches a Connect link. */
function loopbackHost(req: http.IncomingMessage, url: URL): boolean {
  const host = req.headers.host?.toLowerCase();
  const port = url.port || '80';
  return ['127.0.0.1', 'localhost', '[::1]'].some((name) => host === `${name}:${port}` || (port === '80' && host === name));
}

/**
 * Turns Hands on for Foveo for Chrome: pins the extension that asked and issues its executor token,
 * replacing any earlier one. Reached only by the admin token or a Connect link, and only from an extension.
 */
function enroll(ctx: HandsRouteContext, tokens: HandsTokens, res: http.ServerResponse, origin: string, extensionId: string, via: 'nonce' | 'admin'): void {
  if (readPolicy(ctx.store.paths.baseDir).error) throw new HandsError(409, 'policy_invalid');
  let created;
  try {
    const replaced = tokens.list().filter((old) => old.label === EXECUTOR_LABEL).map((old) => old.id);
    // Replace the browser in one write. A failed token write must never turn Hands on.
    created = tokens.create({ scopes: ['hands:executor'], ttl_ms: EXECUTOR_TTL_MS, label: EXECUTOR_LABEL, surface: 'browser' }, true);
    ctx.hub.forget(replaced);
    writePolicy(ctx.store, { enabled: true, pinnedExtensionId: extensionId });
  } catch {
    throw new HandsError(503, 'unavailable');
  }
  ctx.logger?.info('hands', 'executor.enrolled', { surface: 'browser', via });
  res.setHeader('Access-Control-Allow-Origin', origin);
  res.setHeader('Vary', 'Origin');
  send(res, 201, {
    ok: true,
    token: created.token,
    expires_at: created.expires_at,
    extension_id: extensionId,
    version: SERVER_VERSION,
  });
}

/** Whose call this is, in the wrapper's own words: `?caller=<id>&caller_name=<what the person calls it>`. */
function callerOf(url: URL): Caller | undefined {
  const id = url.searchParams.get('caller');
  if (id === null) return undefined;
  if (!/^[A-Za-z0-9_.:-]{1,128}$/.test(id)) throw new HandsError(400, 'invalid_caller', 'caller is 1 to 128 letters, digits, or _ . : -');
  const name = sanitizeUserNote(url.searchParams.get('caller_name'))?.slice(0, 100);
  return { id, ...(name ? { name } : {}) };
}

/** New work is admitted only if Hands is still on once the whole body has arrived. */
function admitted(hub: HandsHub): void {
  if (!hub.policy().enabled) throw new HandsError(403, 'hands_off');
}

/** Serves /v1/hands/*. Every refusal happens before any work, and none of it touches Eyes routes. */
export async function handleHandsRequest(req: http.IncomingMessage, res: http.ServerResponse, url: URL, ctx: HandsRouteContext): Promise<void> {
  const { hub } = ctx;
  const path = url.pathname;
  const method = req.method ?? 'GET';
  try {
    const policy = hub.policy();
    if ((ctx.publicMode || !isLocalRequest(req)) && !policy.allowRemote) {
      throw new HandsError(403, 'remote_refused', 'Hands only answers this machine. Turn on "Allow Hands from paired devices" to change that.');
    }

    const origin = typeof req.headers.origin === 'string' ? req.headers.origin : undefined;
    const executorRoute = path.startsWith('/v1/hands/executor/');
    if (origin !== undefined) {
      // Browsers never reach the driver routes. The executor channel takes exactly the pinned extension.
      const pinned = policy.pinnedExtensionId ? `chrome-extension://${policy.pinnedExtensionId}` : undefined;
      const enrolling = path === ENROLL_PATH && EXTENSION_ORIGIN.test(origin);
      if (!enrolling && (!executorRoute || origin !== pinned)) throw new HandsError(403, 'origin_refused');
      res.setHeader('Access-Control-Allow-Origin', origin);
      res.setHeader('Vary', 'Origin');
      if (method === 'OPTIONS') {
        res.setHeader('Access-Control-Allow-Headers', 'Content-Type, Authorization');
        res.setHeader('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
        res.statusCode = 204;
        res.end();
        return;
      }
    }

    const token = bearer(req);
    const tokens = new HandsTokens(ctx.store);
    if (method === 'POST' && path === ENROLL_PATH && token === undefined) {
      // Foveo for Mac's Connect button: a single-use link minted on this machine stands in for the admin
      // token, so Chrome gets only its executor token and Eyes stays paired wherever it is.
      if (ctx.publicMode || !isLocalRequest(req) || !loopbackHost(req, url)) {
        throw new HandsError(403, 'remote_refused', 'Connect links work only on this computer.');
      }
      const extensionId = EXTENSION_ORIGIN.exec(origin ?? '')?.[1];
      if (!extensionId) throw new HandsError(403, 'origin_refused', 'Only Foveo for Chrome can turn Hands on this way.');
      const input = await readBody(req) as { nonce?: unknown } | null;
      if (!input || typeof input !== 'object' || Array.isArray(input) || Object.keys(input).length !== 1) {
        throw new HandsError(400, 'invalid_request', 'Send {"nonce": "<link code>"}.');
      }
      if (!ctx.redeemHandsLink(input.nonce).ok) {
        throw new HandsError(401, 'link_expired', 'This Connect link expired or was already used. Click Connect in Foveo again.');
      }
      return enroll(ctx, tokens, res, origin!, extensionId, 'nonce');
    }
    let principal: Principal | undefined;
    if (ctx.verifyAdmin(token)) principal = { kind: 'admin', id: 'admin', scopes: ALL_SCOPES, valid: () => ctx.verifyAdmin(token) };
    else {
      // An unreadable token store is the hub's fault, not the caller's: answer 503 so clients retry instead of dropping the token.
      const check = () => {
        try {
          return tokens.authenticate(token);
        } catch {
          throw new HandsError(503, 'unavailable', 'The Hands token store cannot be read.');
        }
      };
      const scoped = check();
      if (scoped) principal = { kind: 'token', id: scoped.id, scopes: scoped.scopes, surface: scoped.surface, valid: () => check()?.id === scoped.id };
    }
    // A browser invite grants Eyes only. Report missing permission, never ask it to repeat pairing.
    if (!principal && method === 'POST' && path === ENROLL_PATH && token && ctx.isDevice(token)) {
      throw new HandsError(403, 'scope', 'This token lacks admin.', { need: ['admin'] });
    }
    if (!principal) throw new HandsError(401, 'unauthorized', 'Send Authorization: Bearer <token>.');

    if (method === 'GET' && path === '/v1/hands/status') {
      need(principal, 'hands:read');
      return send(res, 200, hub.status(principal, url.searchParams.get('include_hidden') === '1'));
    }

    if (method === 'POST' && path === '/v1/hands/tokens') {
      need(principal, 'admin');
      const input = TokenCreateInputSchema.safeParse(await readBody(req));
      if (!input.success) throw new HandsError(400, 'invalid_request', input.error.issues.map((i) => `${i.path.join('.')}: ${i.message}`).join('; '));
      return send(res, 201, { ok: true, ...tokens.create(input.data) });
    }

    const planMatch = /^\/v1\/hands\/plans\/(p_[a-f0-9]{12})(\/stop)?$/.exec(path);
    // Stop and reading a plan always work, even after Hands was turned off.
    if (planMatch && method === 'POST' && planMatch[2]) {
      need(principal, 'hands:run');
      return send(res, 200, hub.stop(planMatch[1], await readBody(req)));
    }
    if (planMatch && method === 'GET' && !planMatch[2]) {
      need(principal, 'hands:run', 'hands:read');
      return send(res, 200, hub.getPlan(planMatch[1], callerOf(url)));
    }
    // Ending a session always works, like a stop, even after Hands was turned off.
    if (method === 'POST' && path === '/v1/hands/session/end') {
      need(principal, 'hands:run');
      return send(res, 200, await hub.endSession(await readBody(req), { caller: callerOf(url) }));
    }
    // Resume is the person's: an agent's token never takes the Mac back.
    if (method === 'POST' && path === '/v1/hands/session/resume') {
      need(principal, 'hands:decide');
      return send(res, 200, await hub.resumeSession(await readBody(req)));
    }
    // So are the bar's own buttons, for an app that may press Resume.
    if (method === 'POST' && path === '/v1/hands/session/press') {
      need(principal, 'hands:decide');
      return send(res, 200, await hub.pressBar(await readBody(req)));
    }

    // While Hands is off an executor may still finish tearing down the plan it was running.
    if (!policy.enabled && executorRoute) {
      need(principal, 'hands:executor');
      if (method === 'GET' && path === '/v1/hands/executor/poll') {
        const command = hub.teardown(principal);
        if (!command) throw new HandsError(403, 'hands_off');
        return send(res, 200, command);
      }
      if (method === 'POST' && path === '/v1/hands/executor/result') {
        hub.result(principal, await readBody(req));
        return send(res, 200, { ok: true });
      }
    }

    if (method === 'POST' && path === ENROLL_PATH) {
      // Foveo for Chrome's Hands switch: the person turned Hands on in the popup. Only the admin
      // token (held by a browser paired on this machine) may do this, and only from an extension,
      // so a web page can never turn Hands on or pin itself.
      need(principal, 'admin');
      const extensionId = EXTENSION_ORIGIN.exec(origin ?? '')?.[1];
      if (!extensionId) throw new HandsError(403, 'origin_refused', 'Only Foveo for Chrome can turn Hands on this way.');
      await readBody(req);
      return enroll(ctx, tokens, res, origin!, extensionId, 'admin');
    }

    if (method === 'POST' && path === '/v1/hands/executor/leave') {
      // The Hands switch turned off: Hands stops on this hub and the executor token is revoked.
      need(principal, 'hands:executor');
      await readBody(req);
      // A leave from a token replaced while its body was in flight must not turn off the newer enrollment.
      if (principal.valid && !principal.valid()) throw new HandsError(401, 'unauthorized', 'This executor token was replaced.');
      if (hub.policy().enabled) writePolicy(ctx.store, { enabled: false });
      // The person turned Hands off in Chrome: that ends the session too, until Hands is turned on again.
      hub.switchedOff();
      hub.stopAll();
      if (principal.kind === 'token') tokens.revoke(principal.id);
      ctx.logger?.info('hands', 'executor.left', { surface: principal.surface ?? 'browser' });
      return send(res, 200, { ok: true, enabled: false });
    }

    if (!policy.enabled) throw new HandsError(403, 'hands_off', 'Hands is off. Turn it on with foveo hands config --enable.');

    if (method === 'POST' && path === '/v1/hands/look') {
      need(principal, 'hands:read');
      const body = await readBody(req);
      admitted(hub);
      return send(res, 200, { ok: true, ...await hub.look(body, { caller: callerOf(url) }) });
    }

    if (method === 'POST' && path === '/v1/hands/plans') {
      need(principal, 'hands:run');
      const wait = url.searchParams.get('wait') === '1';
      const input = await readBody(req);
      admitted(hub);
      const { status, body } = await hub.createPlan(input, { wait, caller: callerOf(url), left: () => res.destroyed });
      return send(res, status, body);
    }

    const decisionMatch = /^\/v1\/hands\/decisions\/(d_[a-f0-9]{12})$/.exec(path);
    if (decisionMatch && method === 'POST') {
      need(principal, 'hands:decide');
      return send(res, 200, hub.postDecision(decisionMatch[1], await readBody(req)));
    }

    if (method === 'GET' && path === '/v1/hands/events') {
      need(principal, 'hands:read', 'hands:decide');
      const last = req.headers['last-event-id'];
      hub.subscribe(res, principal, typeof last === 'string' ? last.trim() : url.searchParams.get('last_event_id') ?? undefined);
      return;
    }

    if (method === 'GET' && path === '/v1/hands/executor/poll') {
      need(principal, 'hands:executor');
      const surface = SurfaceSchema.safeParse(url.searchParams.get('surface') ?? 'browser');
      if (!surface.success) throw new HandsError(400, 'invalid_surface');
      const label = (url.searchParams.get('label') ?? 'Executor').replace(/[^\w .:-]/g, '').slice(0, 60) || 'Executor';
      const command = await hub.poll(principal, surface.data, label, res);
      if (res.destroyed) return;
      if (!command) {
        res.statusCode = 204;
        res.end();
        return;
      }
      return send(res, 200, command);
    }

    if (method === 'POST' && path === '/v1/hands/executor/result') {
      need(principal, 'hands:executor');
      hub.result(principal, await readBody(req));
      return send(res, 200, { ok: true });
    }

    if (method === 'POST' && path === '/v1/hands/executor/event') {
      need(principal, 'hands:executor');
      hub.event(principal, await readBody(req));
      return send(res, 200, { ok: true });
    }

    throw new HandsError(404, 'not_found');
  } catch (error) {
    if (error instanceof HandsError) {
      const level = error.status >= 500 ? 'error' : 'warn';
      ctx.logger?.write(level, 'hands', 'route.error', {
        method,
        path: sanitizePathname(path),
        status: error.status,
        reason: error.code,
      });
      return send(res, error.status, { ok: false, error: error.code, ...(error.message !== error.code ? { message: error.message } : {}), ...error.extra });
    }
    ctx.logger?.error('hands', 'route.error', {
      method,
      path: sanitizePathname(path),
      status: 500,
      reason: 'internal',
    });
    return send(res, 500, { ok: false, error: 'internal' });
  }
}
