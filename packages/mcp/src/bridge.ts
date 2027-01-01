import { batchPrompt } from './prompt.js';
import crypto from 'node:crypto';
import http from 'node:http';
import { StreamableHTTPServerTransport } from '@modelcontextprotocol/sdk/server/streamableHttp.js';
import { BRIDGE_HOST, SERVER_VERSION, verifyToken } from './config.js';
import { DEFAULT_PAIR_TTL_MS, PairingManager, renderPairingPageHtml, renderSamplePageHtml } from './pairing.js';
import { InitializeRequestSchema } from '@modelcontextprotocol/sdk/types.js';
import { Clients } from './clients.js';
import { offersTailscalePair, verifyTailscale } from './tailscale.js';
import { Devices } from './devices.js';
import { createPinMcpServer, devicePairing } from './server.js';
import { normalizeBatchId, type PinStore } from './store.js';
import { ALL_SCOPES, HandsHub } from './hands/hub.js';
import { handleHandsRequest, isLocalRequest } from './hands/routes.js';
import { handsToolsVisible, registerHandsTools } from './hands/tools.js';
import { createDiagnosticLogger, safeUrlHost, sanitizePathname, type DiagnosticLogger } from './logger.js';
import type {
  BoundingBox,
  CaptureRecord,
  DispatchTarget,
  DispatchWebhookPayload,
  PinRecord,
  PinStatus,
  PinSubmissionInput,
  TargetsResponse,
} from './types.js';

const MAX_BODY_BYTES = 24 * 1024 * 1024; // 24 MB ceiling for JSON + base64 PNG
const IDENTIFY_CHALLENGE_RE = /^[a-f0-9]{16,128}$/i;
const TARGETS_FETCH_TIMEOUT_MS = 2_000;
const DISPATCH_POST_TIMEOUT_MS = 3_000;
// Pictures take longer to send, and to keep.
const DISPATCH_PICTURES_TIMEOUT_MS = 15_000;

function sanitizeTargetList(raw: unknown): DispatchTarget[] | null {
  const list = Array.isArray(raw)
    ? raw
    : raw && typeof raw === 'object' && Array.isArray((raw as { targets?: unknown }).targets)
      ? (raw as { targets: unknown[] }).targets
      : null;
  if (!list) return null;

  const targets: DispatchTarget[] = [];
  for (const item of list) {
    if (!item || typeof item !== 'object') continue;
    const rec = item as Record<string, unknown>;
    const id = typeof rec.id === 'string' ? rec.id.trim() : '';
    const name = typeof rec.name === 'string' ? rec.name.trim() : '';
    if (!id || !name) continue;
    const subtitle = typeof rec.subtitle === 'string' && rec.subtitle.trim() ? rec.subtitle.trim() : undefined;
    const status = typeof rec.status === 'string' && rec.status.trim() ? rec.status.trim() : undefined;
    targets.push({
      id,
      name,
      ...(subtitle ? { subtitle } : {}),
      ...(status ? { status } : {}),
    });
  }
  return targets;
}

/** Where a pin sits, as fractions of its picture. */
function placeOnPicture(pin: PinRecord, capture: CaptureRecord): BoundingBox | undefined {
  if (pin.source === 'desktop') {
    if (pin.bounds) return pin.bounds;
    return pin.x === undefined || pin.y === undefined ? undefined : { x: pin.x, y: pin.y, width: 0, height: 0 };
  }
  const box = pin.element?.boundingBox;
  const { width, height } = capture.viewport ?? pin.viewport;
  if (!box || !width || !height) return undefined;
  // The box was measured where the page was scrolled to for the pin, and the picture may be from further along.
  const x = box.x + (pin.scrollX ?? 0) - (capture.scrollX ?? pin.scrollX ?? 0);
  const y = box.y + (pin.scrollY ?? 0) - (capture.scrollY ?? pin.scrollY ?? 0);
  return { x: x / width, y: y / height, width: box.width / width, height: box.height / height };
}

async function fetchTargetsFromWebhook(
  targetsUrl: string,
  targetsToken?: string,
  logger?: DiagnosticLogger,
): Promise<TargetsResponse & { wantsPictures?: boolean }> {
  const startedAt = Date.now();
  const host = safeUrlHost(targetsUrl);
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), TARGETS_FETCH_TIMEOUT_MS);

  try {
    const headers: Record<string, string> = {
      Accept: 'application/json',
    };
    if (targetsToken) {
      headers.Authorization = `Bearer ${targetsToken}`;
    }

    const res = await fetch(`${targetsUrl}/targets`, {
      method: 'GET',
      headers,
      signal: controller.signal,
    });

    if (!res.ok) {
      await res.body?.cancel().catch(() => undefined);
      logger?.warn('targets', 'fetch.error', {
        host,
        status: res.status,
        reason: 'http_error',
        ms: Date.now() - startedAt,
      });
      return {
        enabled: true,
        targets: [],
        error: `Targets webhook returned HTTP ${res.status}`,
      };
    }

    const parsed = (await res.json()) as unknown;
    const targets = sanitizeTargetList(parsed);
    if (!targets) {
      logger?.warn('targets', 'fetch.error', {
        host,
        status: res.status,
        reason: 'invalid_payload',
        ms: Date.now() - startedAt,
      });
      return {
        enabled: true,
        targets: [],
        error: 'Targets webhook returned an invalid payload',
      };
    }

    const accepts = (parsed as { accepts?: unknown }).accepts;
    // A picture never crosses a network in the clear.
    const safe = targetsUrl.startsWith('https:') || isLocalhostOrigin(targetsUrl);
    const wantsPictures = safe && Array.isArray(accepts) && accepts.includes('pictures');
    logger?.info('targets', 'fetch.ok', {
      host,
      status: res.status,
      targetCount: targets.length,
      wantsPictures,
      ms: Date.now() - startedAt,
    });
    return { enabled: true, targets, wantsPictures };
  } catch (err: unknown) {
    const isAbort = err instanceof Error && err.name === 'AbortError';
    logger?.warn('targets', 'fetch.error', {
      host,
      reason: isAbort ? 'timeout' : 'network_error',
      ms: Date.now() - startedAt,
    });
    return {
      enabled: true,
      targets: [],
      error: isAbort
        ? 'Targets webhook timed out'
        : err instanceof Error
          ? err.message
          : 'Could not reach targets webhook',
    };
  } finally {
    clearTimeout(timer);
  }
}

interface DispatchResult {
  dispatched: boolean;
  targetName?: string;
  dispatchError?: string;
  dispatchReason?: string;
}

/** A webhook's own words for the person, from `{ "error": "..." }`. */
function reasonIn(text: string): string | undefined {
  try {
    const { error } = JSON.parse(text) as { error?: unknown };
    return typeof error === 'string' && error.trim() ? error.trim().slice(0, 120) : undefined;
  } catch {
    return undefined;
  }
}

async function dispatchBatchToWebhook(
  targetsUrl: string,
  targetsToken: string | undefined,
  payload: DispatchWebhookPayload,
  logger?: DiagnosticLogger,
): Promise<DispatchResult> {
  const startedAt = Date.now();
  const host = safeUrlHost(targetsUrl);
  const hasPictures = Boolean(payload.pictures?.length);
  const controller = new AbortController();
  const timer = setTimeout(
    () => controller.abort(),
    payload.pictures ? DISPATCH_PICTURES_TIMEOUT_MS : DISPATCH_POST_TIMEOUT_MS,
  );

  try {
    const headers: Record<string, string> = {
      'Content-Type': 'application/json',
      Accept: 'application/json',
    };
    if (targetsToken) {
      headers.Authorization = `Bearer ${targetsToken}`;
    }

    const res = await fetch(`${targetsUrl}/dispatch`, {
      method: 'POST',
      headers,
      body: JSON.stringify(payload),
      signal: controller.signal,
    });

    if (!res.ok) {
      const text = await res.text().catch(() => '');
      const reason = reasonIn(text);
      logger?.warn('dispatch', 'post.error', {
        host,
        status: res.status,
        batchId: payload.batchId,
        pinCount: payload.pinCount,
        hasPictures,
        reason: 'http_error',
        hasWebhookReason: Boolean(reason),
        ms: Date.now() - startedAt,
      });
      if (reason) {
        return { dispatched: false, dispatchError: `Dispatch webhook returned HTTP ${res.status}`, dispatchReason: reason };
      }
      const detail = text.trim().slice(0, 120);
      return {
        dispatched: false,
        dispatchError: detail
          ? `Dispatch webhook returned HTTP ${res.status}: ${detail}`
          : `Dispatch webhook returned HTTP ${res.status}`,
      };
    }

    let resolvedTargetName = payload.targetName;
    try {
      const data = (await res.json()) as { targetName?: unknown };
      if (!resolvedTargetName && typeof data?.targetName === 'string' && data.targetName.trim()) {
        resolvedTargetName = data.targetName.trim();
      }
    } catch {
      // 2xx with empty/non-JSON body is fine
    }

    logger?.info('dispatch', 'post.ok', {
      host,
      status: res.status,
      batchId: payload.batchId,
      pinCount: payload.pinCount,
      hasPictures,
      ms: Date.now() - startedAt,
    });

    return {
      dispatched: true,
      ...(resolvedTargetName ? { targetName: resolvedTargetName } : {}),
    };
  } catch (err: unknown) {
    const isAbort = err instanceof Error && err.name === 'AbortError';
    logger?.warn('dispatch', 'post.error', {
      host,
      batchId: payload.batchId,
      pinCount: payload.pinCount,
      hasPictures,
      reason: isAbort ? 'timeout' : 'network_error',
      ms: Date.now() - startedAt,
    });
    return {
      dispatched: false,
      dispatchError: isAbort
        ? 'Dispatch webhook timed out'
        : err instanceof Error
          ? err.message
          : 'Could not reach dispatch webhook',
    };
  } finally {
    clearTimeout(timer);
  }
}

export function computeIdentifyProof(token: string, challenge: string): string {
  return crypto.createHmac('sha256', token).update(`foveo-identify:${challenge}`).digest('hex');
}

/** Asks for the port at `at`. It says who asks without holding the token, as whoever listens there may not be Foveo. */
function stepAsideProof(token: string, at: number): string {
  return `${at}.${crypto.createHmac('sha256', token).update(`foveo-step-aside:${at}`).digest('hex')}`;
}

export interface BridgeHandle {
  mode: 'owner' | 'shared' | 'port-conflict';
  /** Which bridge a shared one goes to. */
  id?: string;
  port: number;
  host: string;
  pairing?: PairingManager;
  hands?: HandsHub;
  close: () => Promise<void>;
}

export interface StartBridgeOptions {
  publicUrl?: string;
  clients?: Clients;
  store: PinStore;
  token: string;
  port: number;
  host?: string;
  pairing?: PairingManager;
  targetsUrl?: string;
  targetsToken?: string;
  /** Gives the port up to a daemon that asks for it, once the answer is sent. An agent's session has this, a daemon doesn't. */
  stepAside?: () => void;
  logger?: DiagnosticLogger;
}

export function isExtensionOrigin(origin: string | undefined): boolean {
  if (!origin) return false;
  return /^(chrome|moz)-extension:\/\/[a-z0-9-]+$/i.test(origin);
}

export function isLocalhostOrigin(origin: string | undefined): boolean {
  if (!origin) return false;
  try {
    const parsed = new URL(origin);
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') return false;
    return parsed.hostname === '127.0.0.1' || parsed.hostname === 'localhost' || parsed.hostname === '[::1]';
  } catch {
    return false;
  }
}

export function isExactBridgeOrigin(origin: string | undefined, port: number): boolean {
  if (!origin) return false;
  return origin === `http://127.0.0.1:${port}` || origin === `http://localhost:${port}`;
}

export function isAllowedOrigin(origin: string | undefined): boolean {
  if (!origin) return true;
  return isExtensionOrigin(origin);
}

export function isAllowedMcpOrigin(origin: string | undefined): boolean {
  if (!origin) return true;
  return isExtensionOrigin(origin) || isLocalhostOrigin(origin);
}

export function isAllowedPairRedeemOrigin(origin: string | undefined, port: number): boolean {
  if (!origin) return false;
  return isExtensionOrigin(origin) || isExactBridgeOrigin(origin, port);
}

export function extractAuthToken(req: http.IncomingMessage): string | undefined {
  const foveo = req.headers['x-foveo-token'];
  if (typeof foveo === 'string' && foveo.trim()) return foveo.trim();
  const pinHeader = Array.isArray(req.headers['x-pin-token'])
    ? req.headers['x-pin-token'][0]
    : req.headers['x-pin-token'];
  if (typeof pinHeader === 'string' && pinHeader.trim()) {
    return pinHeader.trim();
  }

  const authHeader = Array.isArray(req.headers.authorization)
    ? req.headers.authorization[0]
    : req.headers.authorization;
  if (typeof authHeader === 'string') {
    const match = /^Bearer\s+(.+)$/i.exec(authHeader.trim());
    if (match && match[1].trim()) {
      return match[1].trim();
    }
  }

  return undefined;
}

function setCorsHeaders(
  res: http.ServerResponse,
  origin: string | undefined,
  allowOriginCheck: (o: string | undefined) => boolean,
): void {
  if (origin && allowOriginCheck(origin)) {
    res.setHeader('Access-Control-Allow-Origin', origin);
    res.setHeader('Vary', 'Origin');
    res.setHeader(
      'Access-Control-Allow-Headers',
      'Content-Type, X-Foveo-Token, X-Pin-Token, Authorization, Mcp-Session-Id, MCP-Protocol-Version, Last-Event-ID',
    );
    res.setHeader('Access-Control-Expose-Headers', 'Mcp-Session-Id');
    res.setHeader('Access-Control-Allow-Methods', 'GET, POST, DELETE, OPTIONS');
  }
}

function sendJson(
  res: http.ServerResponse,
  statusCode: number,
  body: unknown,
  origin?: string,
  allowOriginCheck: (o: string | undefined) => boolean = isAllowedOrigin,
): void {
  setCorsHeaders(res, origin, allowOriginCheck);
  res.statusCode = statusCode;
  res.setHeader('Content-Type', 'application/json; charset=utf-8');
  res.setHeader('Cache-Control', 'no-store');
  res.end(JSON.stringify(body));
}

async function readJsonBody(req: http.IncomingMessage): Promise<unknown> {
  return new Promise((resolve, reject) => {
    const chunks: Buffer[] = [];
    let totalBytes = 0;
    let settled = false;

    req.on('data', (chunk: Buffer) => {
      if (settled) return;
      totalBytes += chunk.length;
      if (totalBytes > MAX_BODY_BYTES) {
        settled = true;
        reject(new HttpError(413, 'Request body exceeds maximum size'));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });

    req.on('end', () => {
      if (settled) return;
      settled = true;
      if (chunks.length === 0) {
        resolve({});
        return;
      }
      try {
        const text = Buffer.concat(chunks).toString('utf8');
        resolve(JSON.parse(text));
      } catch {
        reject(new HttpError(400, 'Invalid JSON body'));
      }
    });

    req.on('error', (err) => {
      if (settled) return;
      settled = true;
      reject(err);
    });
  });
}

class HttpError extends Error {
  constructor(
    public readonly statusCode: number,
    message: string,
  ) {
    super(message);
  }
}

function isRoutineHttpProbe(method: string, pathname: string, status: number): boolean {
  if (method === 'OPTIONS' && status === 204) return true;
  if (method === 'GET' && status === 200 && (pathname === '/identify' || pathname === '/health')) return true;
  if (method === 'GET' && status === 204 && pathname === '/v1/hands/executor/poll') return true;
  return false;
}

export interface BridgeServerContext {
  server: http.Server;
  pairing: PairingManager;
  hands: HandsHub;
  closeTransports: () => Promise<void>;
}

export function createBridgeServerContext(options: StartBridgeOptions): BridgeServerContext {
  const { store, token } = options;
  const clients = options.clients ?? new Clients();
  const devices = new Devices(store);
  let tailscaleAttempts: number[] = [];
  const publicOrigin = options.publicUrl && new URL(options.publicUrl).origin;
  function authenticateDevice(provided?: string) {
    try {
      return devices.authenticatedId(provided);
    } catch {
      return false;
    }
  }
  const host = options.host || BRIDGE_HOST;
  const pairing = options.pairing ?? new PairingManager();
  const targetsUrl = options.targetsUrl?.trim() ? options.targetsUrl.trim().replace(/\/+$/, '') : undefined;
  const targetsToken = options.targetsToken?.trim() || undefined;
  // Unknown until the webhook has listed its targets.
  let webhookWantsPictures: boolean | undefined;
  const activeTransports = new Set<StreamableHTTPServerTransport>();
  const logger = options.logger ?? createDiagnosticLogger(store.paths.baseDir);
  const hands = new HandsHub(store.paths.baseDir, logger);
  /** Another one on the same port has none of this one's sessions. */
  const bridgeId = crypto.randomUUID();
  // Hands answers only this machine unless the user allows paired devices.
  const publicMode = Boolean(options.publicUrl) || !['127.0.0.1', 'localhost', '::1'].includes(host);

  const server = http.createServer(async (req, res) => {
    const startedAt = Date.now();
    const method = req.method || 'GET';
    const addr = server.address();
    const actualPort = typeof addr === 'object' && addr ? addr.port : options.port;
    const origin = typeof req.headers.origin === 'string' ? req.headers.origin : undefined;
    let reqUrl: URL;
    try {
      reqUrl = new URL(req.url || '/', `http://${host}:${actualPort}`);
    } catch {
      logger.warn('http', 'request', { method, path: '/', status: 400, reason: 'invalid_target', ms: Date.now() - startedAt });
      sendJson(res, 400, { ok: false, error: 'Invalid request target' });
      return;
    }
    const pathname = reqUrl.pathname;
    const safePath = sanitizePathname(pathname);
    res.once('finish', () => {
      const status = res.statusCode;
      const level = status >= 500
        ? 'error'
        : status >= 400
          ? 'warn'
          : isRoutineHttpProbe(method, safePath, status)
            ? 'debug'
            : 'info';
      logger.write(level, 'http', 'request', {
        method,
        path: safePath,
        status,
        ms: Date.now() - startedAt,
      });
    });
    const bridgeUrl = `http://${host}:${actualPort}`;

    if (pathname.startsWith('/v1/hands/')) {
      await handleHandsRequest(req, res, reqUrl, {
        hub: hands, store, publicMode, isDevice: (provided) => Boolean(authenticateDevice(provided)),
        verifyAdmin: (provided) => verifyToken(token, provided),
        redeemHandsLink: (nonce) => pairing.redeemHandsNonce(nonce),
        logger,
      });
      return;
    }

    // Cryptographic listener identity check so local CLI clients verify the bridge before sending X-Foveo-Token
    if (pathname === '/identify' && req.method === 'GET') {
      if (!isAllowedOrigin(origin)) {
        res.statusCode = 403;
        res.setHeader('Content-Type', 'application/json; charset=utf-8');
        res.end(JSON.stringify({ ok: false, error: 'Origin not allowed' }));
        return;
      }
      const challenge = reqUrl.searchParams.get('challenge') || '';
      if (!IDENTIFY_CHALLENGE_RE.test(challenge)) {
        sendJson(res, 400, { ok: false, error: 'Invalid challenge' }, origin);
        return;
      }
      const skipTailscaleCheck = reqUrl.searchParams.get('probe') === '1' && isLocalRequest(req);
      sendJson(
        res,
        200,
        {
          ok: true,
          service: 'foveo',
          version: SERVER_VERSION,
          bridge: bridgeId,
          proof: computeIdentifyProof(token, challenge),
          tailscalePair: skipTailscaleCheck ? false : await offersTailscalePair(req, actualPort),
        },
        origin,
      );
      return;
    }

    // Route-specific origin rules
    if (pathname === '/pair' && req.method === 'GET') {
      if (origin && !isExactBridgeOrigin(origin, actualPort) && origin !== publicOrigin) {
        sendJson(res, 403, { ok: false, error: 'Origin not allowed' });
        return;
      }
      res.statusCode = 200;
      res.setHeader('Content-Type', 'text/html; charset=utf-8');
      res.setHeader('Cache-Control', 'no-store');
      res.setHeader('Referrer-Policy', 'no-referrer');
      res.setHeader('X-Frame-Options', 'DENY');
      res.setHeader(
        'Content-Security-Policy',
        "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'",
      );
      res.end(renderPairingPageHtml(options.publicUrl ?? bridgeUrl, undefined, actualPort));
      return;
    }

    if (pathname === '/sample' && req.method === 'GET') {
      if (origin && !isExactBridgeOrigin(origin, actualPort) && origin !== publicOrigin) {
        sendJson(res, 403, { ok: false, error: 'Origin not allowed' });
        return;
      }
      res.statusCode = 200;
      res.setHeader('Content-Type', 'text/html; charset=utf-8');
      res.setHeader('Cache-Control', 'no-store');
      res.setHeader('Referrer-Policy', 'no-referrer');
      res.setHeader('X-Frame-Options', 'DENY');
      res.setHeader(
        'Content-Security-Policy',
        "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'",
      );
      res.end(renderSamplePageHtml(options.publicUrl ?? bridgeUrl));
      return;
    }

    if (pathname === '/pair/redeem' || pathname === '/pair/tailscale') {
      // Only a configured bridge origin is trusted, never a URL supplied in chat.
      const checkPairOrigin = (o?: string) => isAllowedPairRedeemOrigin(o, actualPort) || (!!o && o === publicOrigin);
      if (origin !== undefined && !checkPairOrigin(origin)) {
        logger.warn('auth', 'origin_refused', { path: safePath, hasOrigin: true });
        res.statusCode = 403;
        res.setHeader('Content-Type', 'application/json; charset=utf-8');
        res.end(JSON.stringify({ ok: false, error: 'Origin not allowed for pairing' }));
        return;
      }

      if (req.method === 'OPTIONS') {
        setCorsHeaders(res, origin, checkPairOrigin);
        res.statusCode = 204;
        res.end();
        return;
      }

      if (req.method !== 'POST') {
        sendJson(res, 405, { ok: false, error: 'Method not allowed' }, origin, checkPairOrigin);
        return;
      }

      try {
        if (pathname === '/pair/tailscale') {
          const now = Date.now();
          tailscaleAttempts = tailscaleAttempts.filter(time => now - time < 60_000);
          if (tailscaleAttempts.length >= 20) {
            logger.warn('pairing', 'tailscale.rejected', { status: 429, reason: 'rate_limited' });
            res.setHeader('Retry-After', Math.ceil((tailscaleAttempts[0] + 60_000 - now) / 1000));
            sendJson(res, 429, { ok: false, error: 'Too many attempts. Try again in a minute.' }, origin, checkPairOrigin);
            return;
          }
          tailscaleAttempts.push(now);
          const input = await readJsonBody(req) as { label?: string };
          if (!input || typeof input !== 'object' || Array.isArray(input) ||
              (input.label !== undefined && typeof input.label !== 'string')) {
            throw new HttpError(400, 'Expected an optional device label.');
          }
          const peer = await verifyTailscale(req, actualPort, input.label);
          if (!peer) {
            logger.warn('pairing', 'tailscale.rejected', { status: 403, reason: 'unverified' });
            throw new HttpError(403, 'Could not verify this device through Tailscale Serve. Use a pairing code instead.');
          }
          if (!res.destroyed) {
            logger.info('pairing', 'tailscale.ok');
            sendJson(res, 200, { ok: true, ...peer, ...devices.issue(peer.label) }, origin, checkPairOrigin);
          }
          return;
        }
        const body = (await readJsonBody(req)) as { nonce?: string; code?: unknown };
        if (body?.code !== undefined) {
          const result = pairing.redeemCode(body.code);
          if (!result.ok) {
            logger.warn('pairing', 'code.redeemed', { ok: false, reason: result.reason });
            sendJson(res, result.reason === 'rate_limited' ? 429 : 401, { error: result.reason }, origin, checkPairOrigin);
            return;
          }
          logger.info('pairing', 'code.redeemed', { ok: true, invite: Boolean(result.invite) });
          // The caller knows the remote URL. Our local address may point at a different machine.
          sendJson(res, 200, { ok: true, token: result.invite ? devices.issue(result.invite.label).token : token }, origin, checkPairOrigin);
          return;
        }

        const result = pairing.redeemNonce(body?.nonce, origin === undefined);
        if (!result.ok) {
          logger.warn('pairing', 'nonce.redeemed', { ok: false, reason: result.reason });
          if (result.reason === 'origin') {
            sendJson(res, 403, { ok: false, error: 'Origin required for local links' });
            return;
          }
          const message = result.reason === 'expired'
            ? 'Pairing link expired. Ask your agent for a new one.'
            : 'Invalid or already used pairing link.';
          sendJson(res, 401, { ok: false, error: message }, origin, checkPairOrigin);
          return;
        }
        logger.info('pairing', 'nonce.redeemed', { ok: true, invite: Boolean(result.invite) });
        sendJson(res, 200, {
          ok: true, token: result.invite ? devices.issue(result.invite.label,
            isExtensionOrigin(origin) ? result.invite.browser : undefined).token : token,
          bridgeUrl: result.invite?.url ?? bridgeUrl,
        }, origin, checkPairOrigin);
      } catch (err: unknown) {
        if (err instanceof HttpError) {
          sendJson(res, err.statusCode, { ok: false, error: err.message }, origin, checkPairOrigin);
          return;
        }
        sendJson(res, 400, { ok: false, error: 'Invalid pairing request' }, origin, checkPairOrigin);
      }
      return;
    }

    if (pathname === '/mcp') {
      if (!isAllowedMcpOrigin(origin)) {
        logger.warn('auth', 'origin_refused', { path: safePath, hasOrigin: Boolean(origin) });
        res.statusCode = 403;
        res.setHeader('Content-Type', 'application/json; charset=utf-8');
        res.end(JSON.stringify({ ok: false, error: 'Origin not allowed' }));
        return;
      }

      if (req.method === 'OPTIONS') {
        setCorsHeaders(res, origin, isAllowedMcpOrigin);
        res.statusCode = 204;
        res.end();
        return;
      }

      const providedToken = extractAuthToken(req);
      const admin = verifyToken(token, providedToken);
      if (!admin && !authenticateDevice(providedToken)) {
        logger.warn('auth', 'unauthorized', { path: safePath, routeKind: 'mcp', supplied: Boolean(providedToken) });
        sendJson(
          res,
          401,
          { ok: false, error: 'Invalid or missing X-Foveo-Token or Authorization Bearer token' },
          origin,
          isAllowedMcpOrigin,
        );
        return;
      }

      setCorsHeaders(res, origin, isAllowedMcpOrigin);

      if (req.method !== 'POST') {
        res.statusCode = 405;
        res.setHeader('Allow', 'POST');
        res.setHeader('Content-Type', 'application/json; charset=utf-8');
        res.end(
          JSON.stringify({
            jsonrpc: '2.0',
            error: {
              code: -32000,
              message: 'Method not allowed.',
            },
            id: null,
          }),
        );
        return;
      }

      const session = req.headers['mcp-session-id'];
      let reader: string | undefined;
      const mcpServer = createPinMcpServer(store, {
        pairDevice: admin ? devicePairing(pairing, options.publicUrl ?? bridgeUrl) : undefined,
        reader: () => reader,
      });
      const local = !publicMode && isLocalRequest(req);
      registerHandsTools(mcpServer, (name, args, agent) => hands.callTool(name, args, agent), () => handsToolsVisible(hands.policy(), local), () => reader);
      const transport = new StreamableHTTPServerTransport({
        sessionIdGenerator: undefined,
      });
      activeTransports.add(transport);

      let cleanedUp = false;
      const cleanup = () => {
        if (cleanedUp) return;
        cleanedUp = true;
        activeTransports.delete(transport);
        void transport.close().catch(() => {});
        void mcpServer.close().catch(() => {});
      };

      res.once('close', cleanup);

      try {
        // Observe only messages accepted by the HTTP transport. The SDK chains
        // this listener when it connects the request-scoped server.
        transport.onmessage = message => {
          if ('method' in message && message.method === 'initialize' && 'id' in message) {
            const init = InitializeRequestSchema.safeParse(message);
            if (init.success) {
              const id = clients.register(init.data.params.clientInfo, providedToken);
              res.setHeader('Mcp-Session-Id', id);
            }
          } else if (typeof session === 'string') {
            reader = clients.touch(session, providedToken);
          }
        };
        await mcpServer.connect(transport);
        await transport.handleRequest(req, res);
      } catch (err: unknown) {
        cleanup();
        if (!res.headersSent) {
          sendJson(
            res,
            500,
            {
              jsonrpc: '2.0',
              error: {
                code: -32603,
                message: err instanceof Error ? err.message : 'Internal server error',
              },
              id: null,
            },
            origin,
            isAllowedMcpOrigin,
          );
        }
      }
      return;
    }

    // All remaining bridge endpoints: block web origins outright before doing anything else
    if (!isAllowedOrigin(origin)) {
      logger.warn('auth', 'origin_refused', { path: safePath, hasOrigin: Boolean(origin) });
      res.statusCode = 403;
      res.setHeader('Content-Type', 'application/json; charset=utf-8');
      res.end(JSON.stringify({ ok: false, error: 'Origin not allowed' }));
      return;
    }

    if (req.method === 'OPTIONS') {
      setCorsHeaders(res, origin, isAllowedOrigin);
      res.statusCode = 204;
      res.end();
      return;
    }

    if (req.method === 'POST' && pathname === '/bridge/step-aside') {
      const proof = String(req.headers['x-foveo-step-aside'] ?? ''), at = Number.parseInt(proof, 10);
      const { stepAside } = options;
      if (!(Math.abs(Date.now() - at) < 10_000) || !verifyToken(stepAsideProof(token, at), proof)) {
        sendJson(res, 401, { ok: false, error: 'Invalid or missing proof' }, origin);
      } else if (!stepAside || hands.busy) {
        sendJson(res, 409, { ok: false, error: stepAside ? 'A Hands plan is running here, or ended in the last minute' : 'This bridge is a daemon' }, origin);
      } else {
        res.once('close', stepAside);
        sendJson(res, 200, { ok: true }, origin);
      }
      return;
    }

    const providedToken = extractAuthToken(req);
    const isAdmin = verifyToken(token, providedToken);
    const deviceRoute = [
      '/health',
      '/captures',
      '/pins',
      '/pins/resolve',
      '/batches',
      '/batches/thumbnail',
      '/batches/resolve',
      '/batches/reopen',
      '/batches/clear-resolved',
      '/targets',
      '/pair/create',
      '/pair/status',
    ].includes(pathname);
    const caller = isAdmin ? 'admin' : deviceRoute && authenticateDevice(providedToken);
    if (!caller) {
      logger.warn('auth', 'unauthorized', { path: safePath, routeKind: 'bridge', supplied: Boolean(providedToken) });
      sendJson(res, 401, { ok: false, error: 'Invalid or missing X-Foveo-Token header' }, origin);
      return;
    }

    try {
      if (req.method === 'GET' && pathname === '/health') {
        const stats = store.getStats();
        const handsPolicy = hands.policy();
        let handsBrowserConnected = false;
        let handsMacConnected = false;
        try {
          const handsStatus = hands.status({ kind: 'admin', id: 'admin', scopes: ALL_SCOPES }, false) as {
            surfaces?: { browser?: { executors?: number }; mac?: { executors?: number } };
          };
          handsBrowserConnected = (handsStatus.surfaces?.browser?.executors ?? 0) > 0;
          handsMacConnected = (handsStatus.surfaces?.mac?.executors ?? 0) > 0;
        } catch {
          // Keep health responsive even if Hands status is unavailable.
        }
        sendJson(
          res,
          200,
          {
            ok: true,
            service: 'foveo',
            version: SERVER_VERSION,
            port: actualPort,
            targetsEnabled: Boolean(targetsUrl),
            connectedClients: clients.list(),
            handsEnabled: handsPolicy.enabled,
            handsBrowserConnected,
            handsMacConnected,
            ...stats,
          },
          origin,
        );
        return;
      }

      if (req.method === 'GET' && pathname === '/batches') {
        const limit = Number(reqUrl.searchParams.get('limit') ?? 20);
        if (!Number.isSafeInteger(limit) || limit < 1) {
          sendJson(res, 400, { ok: false, error: 'Expected a positive limit' }, origin);
          return;
        }
        sendJson(res, 200, { ok: true, batches: store.recentBatches(Math.min(limit, 100)) }, origin);
        return;
      }

      if (req.method === 'GET' && pathname === '/batches/thumbnail') {
        const rawBatchId = reqUrl.searchParams.get('batchId') ?? undefined;
        const batchId = normalizeBatchId(rawBatchId);
        if (!batchId) {
          sendJson(res, 400, { ok: false, error: 'Missing batchId' }, origin);
          return;
        }
        const png = store.readBatchThumbnail(batchId);
        if (!png) {
          sendJson(res, 404, { ok: false, error: 'Thumbnail not found' }, origin);
          return;
        }
        setCorsHeaders(res, origin, isAllowedOrigin);
        res.statusCode = 200;
        res.setHeader('Content-Type', 'image/png');
        res.setHeader('Content-Length', String(png.length));
        res.setHeader('Cache-Control', 'private, max-age=300');
        res.setHeader('X-Content-Type-Options', 'nosniff');
        res.end(png);
        return;
      }

      if (req.method === 'POST' && pathname === '/batches/resolve') {
        const body = (await readJsonBody(req)) as { batchId?: unknown };
        const batchId = typeof body?.batchId === 'string' ? normalizeBatchId(body.batchId) : undefined;
        if (!batchId) {
          sendJson(res, 400, { ok: false, error: 'Missing batchId' }, origin);
          return;
        }
        const result = store.resolveBatch(batchId);
        if (!result) {
          sendJson(res, 404, { ok: false, error: 'Batch not found' }, origin);
          return;
        }
        sendJson(res, 200, { ok: true, batchId: result.batchId, status: result.status }, origin);
        return;
      }

      if (req.method === 'POST' && pathname === '/batches/reopen') {
        const body = (await readJsonBody(req)) as { batchId?: unknown };
        const batchId = typeof body?.batchId === 'string' ? normalizeBatchId(body.batchId) : undefined;
        if (!batchId) {
          sendJson(res, 400, { ok: false, error: 'Missing batchId' }, origin);
          return;
        }
        const result = store.reopenBatch(batchId);
        if (!result) {
          sendJson(res, 404, { ok: false, error: 'Batch not found' }, origin);
          return;
        }
        sendJson(res, 200, { ok: true, batchId: result.batchId, status: result.status }, origin);
        return;
      }

      if (req.method === 'POST' && pathname === '/batches/clear-resolved') {
        await readJsonBody(req);
        const result = store.clearResolvedBatches();
        sendJson(
          res,
          200,
          { ok: true, clearedBatches: result.clearedBatches, clearedPins: result.clearedPins },
          origin,
        );
        return;
      }

      if (req.method === 'GET' && pathname === '/devices') {
        sendJson(res, 200, { ok: true, devices: devices.list() }, origin);
        return;
      }

      if (req.method === 'DELETE' && pathname.startsWith('/devices/')) {
        const ok = devices.revoke(pathname.slice('/devices/'.length));
        sendJson(res, ok ? 200 : 404, { ok }, origin);
        return;
      }

      if (req.method === 'GET' && pathname === '/targets') {
        if (!targetsUrl) {
          sendJson(res, 200, { enabled: false, targets: [] } satisfies TargetsResponse, origin);
          return;
        }
        const { wantsPictures, ...targetsResponse } = await fetchTargetsFromWebhook(targetsUrl, targetsToken, logger);
        webhookWantsPictures = wantsPictures ?? webhookWantsPictures;
        sendJson(res, 200, targetsResponse, origin);
        return;
      }

      if (req.method === 'POST' && pathname === '/pair/code') {
        const body = await readJsonBody(req) as { ttlMs?: number };
        if (!body || typeof body !== 'object' || Array.isArray(body) ||
            (body.ttlMs !== undefined && !Number.isFinite(body.ttlMs))) {
          sendJson(res, 400, { error: 'Expected an object with optional numeric ttlMs' }, origin);
          return;
        }
        const createdCode = pairing.createCode(body.ttlMs);
        logger.info('pairing', 'code.created', { ttlMs: createdCode.expiresInMs });
        sendJson(res, 200, { ok: true, ...createdCode }, origin);
        return;
      }

      if (req.method === 'POST' && pathname === '/pair/status') {
        const input = await readJsonBody(req) as { browserReceipt?: unknown } | null;
        const id = input?.browserReceipt;
        if (typeof id !== 'string' || !/^[a-f0-9-]{36}$/.test(id)) throw new HttpError(400, 'Invalid receipt');
        const status = pairing.pendingBrowser(caller, id) ? { state: 'pending' } : devices.browserStatus(caller, id);
        sendJson(res, 200, { ok: true, ...status }, origin);
        return;
      }

      if (req.method === 'POST' && pathname === '/pair/create') {
        const input = await readJsonBody(req).catch(() => ({})) as { mode?: unknown; browser?: unknown } | null;
        const mode = input && typeof input === 'object' ? input.mode : undefined;
        if (mode !== undefined && mode !== 'hands' && mode !== 'connect') {
          sendJson(res, 400, { ok: false, error: 'Expected mode "hands", "connect" or no mode' }, origin);
          return;
        }
        if (mode === 'hands') {
          // A Connect link for Foveo for Chrome's Hands. Only the person's own admin token, asking from this
          // machine, may make one, and the link always names this machine's loopback address.
          if (!isAdmin || publicMode || !isLocalRequest(req)) {
            sendJson(res, 403, { ok: false, error: 'Hands links are made only on this computer.' }, origin);
            return;
          }
          const created = pairing.createHandsNonce();
          logger.info('pairing', 'nonce.created', { mode: 'hands' });
          sendJson(res, 201, {
            ok: true,
            mode: 'hands',
            nonce: created.nonce,
            pairUrl: `http://127.0.0.1:${actualPort}/pair?mode=hands#${created.nonce}`,
            expiresInMs: created.expiresInMs,
          }, origin);
          return;
        }
        if (mode === 'connect') {
          // Unified local Connect link: mints two independent single-use nonces (one Eyes invite, one Hands nonce).
          // Strictly loopback-only and admin-only, so it never collapses credentials or pairs another machine.
          if (!isAdmin || publicMode || !isLocalRequest(req)) {
            sendJson(res, 403, { ok: false, error: 'Connect links with Hands are made only on this computer.' }, origin);
            return;
          }
          const eyes = pairing.createBrowserInvite('Browser', bridgeUrl, caller);
          const handsLink = pairing.createHandsNonce();
          logger.info('pairing', 'nonce.created', { mode: 'connect' });
          sendJson(res, 201, {
            ok: true,
            mode: 'connect',
            eyesNonce: eyes.nonce,
            handsNonce: handsLink.nonce,
            browserReceipt: eyes.browserReceipt,
            pairUrl: `http://127.0.0.1:${actualPort}/pair?mode=connect#eyes=${eyes.nonce}&hands=${handsLink.nonce}`,
            eyesPairUrl: `http://127.0.0.1:${actualPort}/pair#${eyes.nonce}`,
            handsPairUrl: `http://127.0.0.1:${actualPort}/pair?mode=hands#${handsLink.nonce}`,
            expiresInMs: Math.min(eyes.expiresInMs, handsLink.expiresInMs),
          }, origin);
          return;
        }
        const targetUrl = options.publicUrl ?? bridgeUrl;
        const tracked = input?.browser === true;
        const created = tracked || !isAdmin || options.publicUrl
          ? pairing.createBrowserInvite('Browser', targetUrl, tracked ? caller : undefined)
          : pairing.createNonce();
        logger.info('pairing', 'nonce.created', { mode: 'eyes', tracked });
        sendJson(
          res,
          201,
          {
            ok: true,
            nonce: created.nonce,
            browserReceipt: 'browserReceipt' in created ? created.browserReceipt : undefined,
            pairUrl: `${targetUrl}/pair#${created.nonce}`,
            expiresInMs: created.expiresInMs,
          },
          origin,
        );
        return;
      }

      if (req.method === 'GET' && pathname === '/pins') {
        const statusParam = reqUrl.searchParams.get('status') || 'all';
        const status: PinStatus | 'all' =
          statusParam === 'open' || statusParam === 'resolved' || statusParam === 'all' ? statusParam : 'all';
        const urlFilter = reqUrl.searchParams.get('url') || undefined;
        const batchIdFilter = reqUrl.searchParams.get('batchId') || undefined;
        const { pins, batches } = store.getPins({ status, url: urlFilter, batchId: batchIdFilter });
        const openBatches = store.getBatchSummaries('open');
        sendJson(res, 200, { ok: true, pins, batches, openBatches }, origin);
        return;
      }

      if (req.method === 'POST' && (pathname === '/pins' || pathname === '/captures')) {
        const body = (await readJsonBody(req)) as PinSubmissionInput;
        const result = store.addSubmission(body);
        if (!isAdmin && body.source === 'browser' && isExtensionOrigin(origin)) {
          // A receipt write must never make the caller repeat an accepted submission.
          try { devices.browserReceived(caller, result.batchId); } catch { /* Delivery still succeeded. */ }
        }
        const requestedTargetId =
          typeof body?.targetId === 'string' && body.targetId.trim() ? body.targetId.trim() : undefined;

        let dispatchResult: DispatchResult | undefined;
        if (requestedTargetId && targetsUrl) {
          webhookWantsPictures ??= (await fetchTargetsFromWebhook(targetsUrl, targetsToken, logger)).wantsPictures;
          const captures = webhookWantsPictures ? result.captures : undefined;
          const dispatchPayload: DispatchWebhookPayload = {
            batchId: result.batchId,
            targetId: requestedTargetId,
            ...(result.batch.targetName ? { targetName: result.batch.targetName } : {}),
            url: result.batch.url,
            origin: result.origin,
            title: result.batch.title,
            createdAt: result.batch.createdAt,
            ...(result.batch.batchNote ? { note: result.batch.batchNote } : {}),
            pinCount: result.pins.length,
            ...(captures
              ? { pictures: captures.map((c) => `data:${c.mimeType};base64,${store.readCaptureBase64(c) ?? ''}`) }
              : {}),
            pins: result.pins.map((p) => {
              const picture = captures?.findIndex((c) => c.pinNumbers?.includes(p.number)) ?? -1;
              const place = captures?.[picture] && placeOnPicture(p, captures[picture]);
              return {
                number: p.number,
                note: p.note,
                selector: p.element?.selector,
                ...(p.element?.componentName ? { componentName: p.element.componentName } : {}),
                ...(picture >= 0 ? { picture } : {}),
                ...(place ? { place } : {}),
              };
            }),
          };
          dispatchResult = await dispatchBatchToWebhook(targetsUrl, targetsToken, dispatchPayload, logger);
        }

        const resolvedTargetName = dispatchResult?.targetName ?? result.batch.targetName;
        if (dispatchResult?.dispatched && resolvedTargetName && resolvedTargetName !== result.batch.targetName) {
          store.setBatchTargetName(result.batchId, resolvedTargetName);
        }

        sendJson(
          res,
          201,
          {
            ok: true,
            batchId: result.batchId,
            origin: result.origin,
            source: result.batch.source,
            prompt: batchPrompt(result.batchId),
            captureId: result.captureId,
            captures: result.captures.map(({ id, pinNumbers }) => ({ id, pinNumbers })),
            count: result.pins.length,
            pins: result.pins,
            ...(dispatchResult
              ? {
                  dispatched: dispatchResult.dispatched,
                  ...(resolvedTargetName ? { targetName: resolvedTargetName } : {}),
                  ...(dispatchResult.dispatchError ? { dispatchError: dispatchResult.dispatchError } : {}),
                  ...(dispatchResult.dispatchReason ? { dispatchReason: dispatchResult.dispatchReason } : {}),
                }
              : {}),
          },
          origin,
        );
        return;
      }

      if (req.method === 'POST' && pathname === '/pins/resolve') {
        const body = (await readJsonBody(req)) as {
          batchId?: string;
          pinIds?: string[];
          all?: boolean;
          resolution?: string;
        };
        const result = store.resolvePins({
          batchId: typeof body?.batchId === 'string' ? body.batchId : undefined,
          pinIds: Array.isArray(body?.pinIds) ? body.pinIds : undefined,
          all: Boolean(body?.all),
          resolution: typeof body?.resolution === 'string' ? body.resolution : undefined,
        });
        sendJson(res, 200, { ok: true, ...result }, origin);
        return;
      }

      if (req.method === 'DELETE' && pathname === '/pins') {
        const batchId = reqUrl.searchParams.has('batchId') ? (reqUrl.searchParams.get('batchId') ?? '') : undefined;
        const result = store.clearPins({ batchId });
        sendJson(res, 200, { ok: true, ...result }, origin);
        return;
      }

      sendJson(res, 404, { ok: false, error: 'Not found' }, origin);
    } catch (err: unknown) {
      if (err instanceof HttpError) {
        sendJson(res, err.statusCode, { ok: false, error: err.message }, origin);
        return;
      }
      const message = err instanceof Error ? err.message : 'Internal server error';
      sendJson(res, 400, { ok: false, error: message }, origin);
    }
  });

  const closeTransports = async () => {
    const closing = Array.from(activeTransports).map((t) => t.close().catch(() => {}));
    activeTransports.clear();
    await Promise.all(closing);
  };

  return { server, pairing, hands, closeTransports };
}

export function createBridgeServer(options: StartBridgeOptions): http.Server {
  return createBridgeServerContext(options).server;
}

/** Which Foveo bridge with this token listens there, or false. One from before bridges had ids is always the same. */
export async function probeExistingBridge(host: string, port: number, token: string, timeoutMs = 1500): Promise<string | false> {
  const challenge = crypto.randomBytes(16).toString('hex');
  const expectedProof = computeIdentifyProof(token, challenge);

  return new Promise((resolve) => {
    const req = http.request(
      {
        host,
        port,
        path: `/identify?challenge=${encodeURIComponent(challenge)}&probe=1`,
        method: 'GET',
        signal: AbortSignal.timeout(timeoutMs),
      },
      (res) => {
        const chunks: Buffer[] = [];
        res.on('data', (chunk: Buffer) => chunks.push(chunk));
        res.on('end', () => {
          if (res.statusCode !== 200) {
            resolve(false);
            return;
          }
          try {
            const parsed = JSON.parse(Buffer.concat(chunks).toString('utf8')) as {
              ok?: boolean;
              service?: string;
              bridge?: string;
              proof?: string;
            };
            if (!parsed.ok || parsed.service !== 'foveo' || typeof parsed.proof !== 'string') {
              resolve(false);
              return;
            }
            const a = Buffer.from(expectedProof, 'utf8');
            const b = Buffer.from(parsed.proof, 'utf8');
            resolve(a.length === b.length && crypto.timingSafeEqual(a, b) && (parsed.bridge || 'unnamed'));
          } catch {
            resolve(false);
          }
        });
      },
    );

    req.on('close', () => resolve(false));
    req.on('error', () => resolve(false));
    req.end();
  });
}

async function requestPairing(
  host: string,
  port: number,
  token: string,
  path: '/pair/create' | '/pair/code',
  body?: Record<string, unknown>,
) {
  // Never send the token to an unverified listener or follow a redirect with it.
  if (!await probeExistingBridge(host, port, token)) return null;
  try {
    const response = await fetch(`http://${host}:${port}${path}`, {
      method: 'POST',
      headers: {
        'X-Foveo-Token': token,
        ...(body ? { 'Content-Type': 'application/json' } : {}),
      },
      ...(body ? { body: JSON.stringify(body) } : {}),
      redirect: 'error',
      signal: AbortSignal.timeout(1500),
    });
    if (!response.ok) return null;
    const data = await response.json() as {
      ok?: boolean;
      nonce?: string;
      code?: string;
      pairUrl?: string;
      expiresInMs?: number;
    };
    return data?.ok ? data : null;
  } catch {
    return null;
  }
}

export async function requestPairNonceFromRunningBridge(
  host: string, port: number, token: string,
): Promise<{ ok: true; nonce: string; pairUrl: string; expiresInMs: number } | { ok: false }> {
  const data = await requestPairing(host, port, token, '/pair/create');
  if (!data?.nonce || !/^[a-f0-9]{32}$/.test(data.nonce)) return { ok: false };
  return {
    ok: true,
    nonce: data.nonce,
    pairUrl: `http://${host}:${port}/pair#${data.nonce}`,
    expiresInMs: data.expiresInMs ?? DEFAULT_PAIR_TTL_MS,
  };
}

export async function requestConnectLinkFromRunningBridge(
  host: string,
  port: number,
  token: string,
  mode: 'hands' | 'connect',
): Promise<{ ok: true; pairUrl: string; expiresInMs: number } | { ok: false }> {
  const data = await requestPairing(host, port, token, '/pair/create', { mode });
  if (!data?.pairUrl) return { ok: false };
  return {
    ok: true,
    pairUrl: data.pairUrl,
    expiresInMs: data.expiresInMs ?? DEFAULT_PAIR_TTL_MS,
  };
}

export async function requestPairCodeFromRunningBridge(host: string, port: number, token: string) {
  const data = await requestPairing(host, port, token, '/pair/code');
  return data?.code && /^[A-HJ-NP-Z2-9]{3}-[A-HJ-NP-Z2-9]{3}$/.test(data.code) ? data.code : null;
}

/** Asks an agent's session that holds the port to give it up. False when it says no: a daemon, a session with Hands work, an older Foveo. */
export async function askToStepAside(host: string, port: number, token: string): Promise<boolean> {
  try {
    const response = await fetch(`http://${host}:${port}/bridge/step-aside`, {
      method: 'POST',
      headers: { 'X-Foveo-Step-Aside': stepAsideProof(token, Date.now()) },
      redirect: 'error',
      signal: AbortSignal.timeout(1500),
    });
    return response.ok;
  } catch {
    // Gone between two looks at the port is no refusal.
    return true;
  }
}

export async function startBridge(options: StartBridgeOptions): Promise<BridgeHandle> {
  const host = options.host || BRIDGE_HOST;
  const logger = options.logger ?? createDiagnosticLogger(options.store.paths.baseDir);
  const ctx = createBridgeServerContext({ ...options, logger });

  return new Promise((resolve, reject) => {
    const onError = async (err: NodeJS.ErrnoException) => {
      if (err.code === 'EADDRINUSE') {
        ctx.hands.close();
        const alreadyRunning = await probeExistingBridge(host, options.port, options.token);
        const mode = alreadyRunning ? 'shared' : 'port-conflict';
        logger.write(mode === 'shared' ? 'info' : 'warn', 'bridge', `start.${mode === 'shared' ? 'shared' : 'port_conflict'}`, {
          port: options.port,
          host,
        });
        resolve({
          ...(alreadyRunning ? { id: alreadyRunning } : {}),
          mode,
          port: options.port,
          host,
          close: async () => {},
        });
        return;
      }
      logger.error('bridge', 'start.error', { port: options.port, host, errno: err.code });
      reject(err);
    };

    ctx.server.once('error', onError);
    ctx.server.listen(options.port, host, () => {
      ctx.server.removeListener('error', onError);
      const address = ctx.server.address();
      const boundPort = typeof address === 'object' && address ? address.port : options.port;
      const effectivePublicMode = Boolean(options.publicUrl) || !['127.0.0.1', 'localhost', '::1'].includes(host);
      logger.info('bridge', 'start.owner', {
        port: boundPort,
        host,
        publicMode: effectivePublicMode,
        targetsEnabled: Boolean(options.targetsUrl),
      });
      resolve({
        mode: 'owner',
        port: boundPort,
        host,
        pairing: ctx.pairing,
        hands: ctx.hands,
        close: async () => {
          logger.info('bridge', 'stop', { port: boundPort });
          ctx.hands.close();
          await ctx.closeTransports();
          await new Promise<void>((done, fail) => {
            ctx.server.close((closeErr) => (closeErr ? fail(closeErr) : done()));
            if (typeof ctx.server.closeAllConnections === 'function') {
              ctx.server.closeAllConnections();
            }
          });
        },
      });
    });
  });
}
