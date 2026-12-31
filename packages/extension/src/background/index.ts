import {
  OPEN_CONNECT_KEY,
  type BatchStatusResult,
  type BridgeHealthResult,
  type BridgeTargetsResult,
  type DispatchTarget,
  type ExtensionSettings,
  type RuntimeMessage,
  type SendPinsPayload,
  type SendPinsResult,
} from '../shared/types';
import { normalizeServerUrl, parseServerUrl } from '../shared/url';
import { recordDiagnostic, safeHost } from '../shared/diagnostics';
import { versionMismatchHint } from '../shared/handsRecovery';
import { compositeAnnotatedScreenshot, stackScreenshots } from './compositor';
import { connectHands, handsDelay, handsState, initHands, setHandsEnabled, stopActivePlan } from './hands';

const STORAGE_KEY = 'foveoSettings';
const SAMPLE_PASSED_KEY = 'foveoSamplePassed';
// Generous enough for a Tailscale link still waking up with the Mac, short enough that the popup never hangs.
const HEALTH_TIMEOUT_MS = 4000;
const ORIGIN_TARGET_KEY_PREFIX = 'foveoOriginTarget:';
/** The last target picked on any site, for a site with no pick of its own. */
const LAST_TARGET_KEY = 'foveoLastTarget';

async function loadSamplePassed(): Promise<Record<string, number>> {
  const result = await chrome.storage.local.get(SAMPLE_PASSED_KEY);
  const raw = result[SAMPLE_PASSED_KEY];
  return raw && typeof raw === 'object' ? (raw as Record<string, number>) : {};
}

async function setSamplePassed(serverUrl: string, timestamp: number | null): Promise<void> {
  const map = await loadSamplePassed();
  const normalized = normalizeServerUrl(serverUrl);
  if (timestamp === null) delete map[normalized];
  else map[normalized] = timestamp;
  await chrome.storage.local.set({ [SAMPLE_PASSED_KEY]: map });
}

async function loadSettings(): Promise<ExtensionSettings> {
  const result = await chrome.storage.local.get(STORAGE_KEY);
  const stored = result[STORAGE_KEY] as Partial<ExtensionSettings> | undefined;
  return {
    serverUrl: normalizeServerUrl(stored?.serverUrl),
    token: typeof stored?.token === 'string' ? stored.token.trim() : '',
  };
}

async function saveSettings(settings: ExtensionSettings): Promise<ExtensionSettings> {
  const normalized: ExtensionSettings = {
    serverUrl: normalizeServerUrl(settings.serverUrl),
    token: settings.token.trim(),
  };
  await chrome.storage.local.set({ [STORAGE_KEY]: normalized });
  return normalized;
}

let lastHealthSig: string | undefined;

function recordHealthCheck(
  sig: string,
  level: 'info' | 'warn' | 'error',
  event: string,
  detail: Record<string, string | number | boolean | undefined>,
  force = false,
): void {
  if (!force && sig === lastHealthSig) return;
  lastHealthSig = sig;
  void recordDiagnostic(level, 'health', event, detail);
}

async function checkBridgeHealth(override?: ExtensionSettings): Promise<BridgeHealthResult> {
  const startedAt = Date.now();
  const settings = override
    ? { serverUrl: normalizeServerUrl(override.serverUrl), token: override.token.trim() }
    : await loadSettings();
  const host = safeHost(settings.serverUrl);

  if (!settings.token) {
    const hands = await handsState();
    const sampleMap = await loadSamplePassed();
    const handsPassedAt = hands.serverUrl && typeof sampleMap[hands.serverUrl] === 'number'
      ? sampleMap[hands.serverUrl]
      : undefined;
    recordHealthCheck(`unconfigured:${host ?? ''}`, 'info', 'check.unconfigured', { host });
    return {
      status: 'unconfigured',
      serverUrl: settings.serverUrl,
      ...(handsPassedAt ? { samplePassedAt: handsPassedAt } : {}),
      openCount: 0,
      resolvedCount: 0,
      error: 'Open Foveo to pair with a link or short code.',
    };
  }

  try {
    const res = await fetch(`${settings.serverUrl}/health`, {
      redirect: 'error',
      signal: AbortSignal.timeout(HEALTH_TIMEOUT_MS),
      method: 'GET',
      headers: {
        'X-Foveo-Token': settings.token,
      },
    });
    const ms = Date.now() - startedAt;

    if (res.status === 401 || res.status === 403) {
      recordHealthCheck(`unauthorized:${host ?? ''}:${res.status}`, 'warn', 'check.unauthorized', {
        host,
        status: res.status,
        ms,
      }, Boolean(override));
      return {
        status: 'unauthorized',
        serverUrl: settings.serverUrl,
        openCount: 0,
        resolvedCount: 0,
        error: 'Token mismatch. Open Foveo and pair again.',
      };
    }

    if (!res.ok) {
      recordHealthCheck(`http:${host ?? ''}:${res.status}`, 'warn', 'check.http_error', {
        host,
        status: res.status,
        ms,
      }, Boolean(override));
      return {
        status: 'offline',
        serverUrl: settings.serverUrl,
        openCount: 0,
        resolvedCount: 0,
        error: `Bridge responded with HTTP ${res.status}`,
      };
    }

    const data = (await res.json()) as {
      ok?: boolean;
      version?: string;
      handsEnabled?: boolean;
      handsBrowserConnected?: boolean;
      openBatchCount?: number;
      resolvedBatchCount?: number;
      openCount?: number;
      resolvedCount?: number;
      connectedClients?: Array<{ name?: string }>;
    };
    const sampleMap = await loadSamplePassed();
    const samplePassedAt = typeof sampleMap[settings.serverUrl] === 'number' ? sampleMap[settings.serverUrl] : undefined;
    const hubVersion = typeof data.version === 'string' && data.version.trim() ? data.version.trim() : undefined;
    const extVersion = chrome.runtime.getManifest().version;
    const mismatch = Boolean(data.ok && versionMismatchHint(extVersion, hubVersion));
    const status = data.ok ? 'connected' : 'offline';
    const clientCount = Array.isArray(data.connectedClients)
      ? data.connectedClients.filter(c => typeof c?.name === 'string').length
      : 0;
    recordHealthCheck(
      `${status}:${host ?? ''}:${hubVersion ?? ''}:${mismatch}`,
      mismatch ? 'warn' : data.ok ? 'info' : 'warn',
      mismatch ? 'check.version_mismatch' : data.ok ? 'check.ok' : 'check.not_ok',
      {
        host,
        hubVersion,
        extVersion: mismatch ? extVersion : undefined,
        clientCount,
        handsEnabled: typeof data.handsEnabled === 'boolean' ? data.handsEnabled : undefined,
        ms,
      },
      Boolean(override),
    );

    return {
      status,
      serverUrl: settings.serverUrl,
      ...(hubVersion ? { hubVersion } : {}),
      ...(typeof data.handsEnabled === 'boolean' ? { handsEnabled: data.handsEnabled } : {}),
      ...(typeof data.handsBrowserConnected === 'boolean' ? { handsBrowserConnected: data.handsBrowserConnected } : {}),
      ...(samplePassedAt ? { samplePassedAt } : {}),
      openBatchCount: data.openBatchCount,
      resolvedBatchCount: data.resolvedBatchCount,
      openCount: Number(data.openCount) || 0,
      resolvedCount: Number(data.resolvedCount) || 0,
      clients: Array.isArray(data.connectedClients)
        ? data.connectedClients.flatMap(c => typeof c?.name === 'string' ? [c.name] : [])
        : [],
    };
  } catch {
    recordHealthCheck(`offline:${host ?? ''}`, 'warn', 'check.offline', {
      host,
      ms: Date.now() - startedAt,
    }, Boolean(override));
    return {
      status: 'offline',
      serverUrl: settings.serverUrl,
      openCount: 0,
      resolvedCount: 0,
      error: 'Local MCP server is not running on this port.',
    };
  }
}

async function ensureInjected(tabId: number): Promise<void> {
  // Inject main-world bridge first (component hints + console errors)
  try {
    await chrome.scripting.executeScript({
      target: { tabId },
      world: 'MAIN',
      files: ['main-bridge.js'],
    });
  } catch {
    // Some pages may restrict MAIN world; isolated overlay still works cleanly
  }

  await chrome.scripting.executeScript({
    target: { tabId },
    files: ['content.js'],
  });
}

async function togglePinModeOnTab(tabId: number): Promise<{ active: boolean; pinCount: number }> {
  await ensureInjected(tabId);
  const res = (await chrome.tabs.sendMessage(tabId, { type: 'TOGGLE_PIN_MODE' })) as
    | { active: boolean; pinCount: number }
    | undefined;
  return res ?? { active: false, pinCount: 0 };
}

async function getActiveTab(): Promise<chrome.tabs.Tab | null> {
  const tabs = await chrome.tabs.query({ active: true, currentWindow: true });
  return tabs[0] ?? null;
}

async function loadOriginTarget(origin: string): Promise<string | null> {
  if (!origin) return null;
  const key = `${ORIGIN_TARGET_KEY_PREFIX}${origin}`;
  const result = await chrome.storage.local.get([key, LAST_TARGET_KEY]);
  // Empty is the local inbox, picked for this site.
  const val = result[key] ?? result[LAST_TARGET_KEY];
  return typeof val === 'string' && val.trim() ? val.trim() : null;
}

async function saveOriginTarget(origin: string, targetId: string | null): Promise<void> {
  if (!origin) return;
  const key = `${ORIGIN_TARGET_KEY_PREFIX}${origin}`;
  const picked = targetId?.trim() ?? '';
  await chrome.storage.local.set({ [key]: picked, ...(picked ? { [LAST_TARGET_KEY]: picked } : {}) });
}

async function fetchBridgeTargets(): Promise<BridgeTargetsResult> {
  const startedAt = Date.now();
  const settings = await loadSettings();
  const host = safeHost(settings.serverUrl);
  if (!settings.token) {
    return { ok: false, enabled: false, targets: [] };
  }

  try {
    const res = await fetch(`${settings.serverUrl}/targets`, {
      redirect: 'error',
      method: 'GET',
      headers: {
        'X-Foveo-Token': settings.token,
      },
    });
    const ms = Date.now() - startedAt;
    if (!res.ok) {
      void recordDiagnostic('warn', 'targets', 'fetch.failed', { host, status: res.status, reason: 'http_error', ms });
      return { ok: false, enabled: false, targets: [] };
    }
    const data = (await res.json()) as {
      enabled?: boolean;
      targets?: DispatchTarget[];
      error?: string;
    };
    const targets = Array.isArray(data.targets) ? data.targets : [];
    const hasError = typeof data.error === 'string' && data.error.length > 0;
    void recordDiagnostic(hasError ? 'warn' : 'info', 'targets', 'fetch.ok', {
      host,
      enabled: Boolean(data.enabled),
      count: targets.length,
      hasError,
      ms,
    });
    return {
      ok: true,
      enabled: Boolean(data.enabled),
      targets,
      ...(typeof data.error === 'string' ? { error: data.error } : {}),
    };
  } catch {
    void recordDiagnostic('warn', 'targets', 'fetch.failed', {
      host,
      reason: 'network_error',
      ms: Date.now() - startedAt,
    });
    return { ok: false, enabled: false, targets: [] };
  }
}

async function captureViewport(tab?: chrome.tabs.Tab) {
  if (!tab?.id) return;
  const isActive = async () => (await chrome.tabs.query({ active: true, windowId: tab.windowId }))[0]?.id === tab.id;
  // Switching away and back can pass both active-tab checks with another tab's pixels.
  let switched = false;
  const onActivated = (info: chrome.tabs.TabActiveInfo) => {
    if (info.windowId === tab.windowId) switched = true;
  };
  chrome.tabs.onActivated.addListener(onActivated);
  try {
    if (!await isActive() || switched) return;
    const rawDataUrl = await chrome.tabs.captureVisibleTab(tab.windowId, { format: 'png' });
    if (await isActive() && !switched) return { rawDataUrl };
  } catch (error) {
    return { retry: !switched && String(error).includes('MAX_CAPTURE_VISIBLE_TAB_CALLS_PER_SECOND') };
  } finally {
    chrome.tabs.onActivated.removeListener(onActivated);
  }
}

async function handleSendPins(payload: SendPinsPayload): Promise<SendPinsResult> {
  const startedAt = Date.now();
  const settings = await loadSettings();
  const host = safeHost(settings.serverUrl);
  const pinCount = payload.pins.length;
  const captureCount = payload.captures.length;
  const hasTarget = Boolean(payload.targetId);
  if (!settings.token) {
    void recordDiagnostic('warn', 'pins', 'send.failed', { host, reason: 'unconfigured', pinCount, captureCount });
    return { ok: false, error: 'Missing pairing token. Open the Foveo popup to connect.' };
  }

  // Composite one bitmap at a time. Never include a raw capture in the POST.
  const captures = [];
  for (const view of payload.captures) {
    captures.push(await compositeAnnotatedScreenshot(view, payload.pins, payload.redactions));
  }

  let response: Response;
  try {
    response = await fetch(`${settings.serverUrl}/pins`, {
      redirect: 'error',
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'X-Foveo-Token': settings.token,
      },
      body: JSON.stringify({
        source: 'browser',
        url: payload.url,
        title: payload.title,
        viewport: payload.viewport,
        consoleErrors: payload.consoleErrors,
        networkErrors: payload.networkErrors,
        captures,
        ...(payload.targetId ? { targetId: payload.targetId } : {}),
        ...(payload.targetName ? { targetName: payload.targetName } : {}),
        pins: payload.pins,
      }),
    });
  } catch {
    void recordDiagnostic('error', 'pins', 'send.failed', {
      host,
      reason: 'network_error',
      pinCount,
      captureCount,
      hasTarget,
      ms: Date.now() - startedAt,
    });
    return { ok: false, error: 'Could not reach the Foveo bridge.' };
  }

  const ms = Date.now() - startedAt;
  if (response.status === 401 || response.status === 403) {
    void recordDiagnostic('warn', 'pins', 'send.failed', {
      host,
      status: response.status,
      reason: 'unauthorized',
      pinCount,
      captureCount,
      hasTarget,
      ms,
    });
    return { ok: false, error: 'Invalid pairing token. Check the Foveo popup.' };
  }
  if (!response.ok) {
    const errText = await response.text().catch(() => '');
    void recordDiagnostic('error', 'pins', 'send.failed', {
      host,
      status: response.status,
      reason: 'http_error',
      pinCount,
      captureCount,
      hasTarget,
      ms,
    });
    return { ok: false, error: `Bridge rejected submission (${response.status}): ${errText.slice(0, 120)}` };
  }

  const json = (await response.json()) as {
    ok: boolean;
    batchId?: string;
    origin?: string;
    count?: number;
    captureId?: string;
    pins?: Array<{ id: string; number: number; batchId?: string }>;
    dispatched?: boolean;
    targetName?: string;
    dispatchError?: string;
    dispatchReason?: string;
  };
  if (json.dispatched === false) {
    void recordDiagnostic('warn', 'pins', 'send.dispatch_failed', {
      host,
      batchId: json.batchId,
      pinCount,
      captureCount,
      hasTarget,
      hasReason: Boolean(json.dispatchReason || json.dispatchError),
      ms,
    });
  } else {
    void recordDiagnostic('info', 'pins', 'send.ok', {
      host,
      batchId: json.batchId,
      pinCount,
      captureCount,
      hasTarget,
      dispatched: json.dispatched,
      ms,
    });
  }
  return {
    ok: Boolean(json.ok),
    batchId: json.batchId,
    origin: json.origin,
    count: json.count,
    captureId: json.captureId,
    pins: Array.isArray(json.pins)
      ? json.pins.map((p) => ({ id: p.id, number: p.number, ...(p.batchId ? { batchId: p.batchId } : {}) }))
      : undefined,
    dispatched: json.dispatched,
    targetName: json.targetName,
    dispatchError: json.dispatchError,
    dispatchReason: json.dispatchReason,
  };
}

async function handlePair(
  bridgeUrl: string,
  credential: { nonce: string } | { code: string } | 'tailscale',
): Promise<{ ok: boolean; bridgeUrl?: string; health?: BridgeHealthResult; error?: string }> {
  const startedAt = Date.now();
  const method = credential === 'tailscale' ? 'tailscale' : 'code' in credential ? 'code' : 'nonce';
  const normalizedBridgeUrl = parseServerUrl(bridgeUrl);
  const host = safeHost(normalizedBridgeUrl ?? bridgeUrl);
  if (!normalizedBridgeUrl) {
    void recordDiagnostic('warn', 'pairing', 'redeem.failed', { method, reason: 'invalid_url' });
    return { ok: false, error: 'Use an HTTPS or local bridge URL.' };
  }
  const tailscale = credential === 'tailscale';
  if (tailscale && !normalizedBridgeUrl.startsWith('https://')) {
    void recordDiagnostic('warn', 'pairing', 'redeem.failed', { method, host, reason: 'https_required' });
    return { ok: false, error: 'Tailscale requires an HTTPS bridge.' };
  }
  let response: Response;
  try {
    response = await fetch(`${normalizedBridgeUrl}/pair/${tailscale ? 'tailscale' : 'redeem'}`, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
      },
      body: JSON.stringify(tailscale ? {} : credential),
      redirect: 'error',
      signal: AbortSignal.timeout(8000),
    });
  } catch {
    void recordDiagnostic('warn', 'pairing', 'redeem.failed', {
      method,
      host,
      reason: 'network_error',
      ms: Date.now() - startedAt,
    });
    return { ok: false, error: 'Could not reach the bridge. Check the URL.' };
  }

  const data = (await response.json().catch(() => ({}))) as {
    ok?: boolean;
    token?: string;
    error?: string;
  };

  if (!response.ok || !data?.ok || typeof data.token !== 'string' || !data.token.trim()) {
    const reason = response.status === 429
      ? 'rate_limited'
      : response.status === 401
        ? 'unauthorized'
        : response.status === 403
          ? 'forbidden'
          : 'rejected';
    void recordDiagnostic('warn', 'pairing', 'redeem.failed', {
      method,
      host,
      status: response.status,
      reason,
      ms: Date.now() - startedAt,
    });
    if (tailscale) {
      return { ok: false, error: response.status === 429
        ? 'Too many attempts. Try again in a minute.'
        : 'Tailscale couldn’t verify this device. Try a code.' };
    }
    if ('code' in credential) {
      const error = response.status === 429 ? 'Too many attempts. Try again in 5 minutes.'
        : response.status === 401 ? 'Invalid or expired code. Ask your agent for a new code.'
        : 'Pairing failed. Check the URL and bridge version.';
      return { ok: false, error };
    }
    return {
      ok: false,
      error: data?.error || `Pairing rejected (HTTP ${response.status}).`,
    };
  }

  // A remote bridge may report its own loopback address behind an HTTPS proxy.
  const saved = { serverUrl: normalizedBridgeUrl, token: data.token.trim() };
  const health = await checkBridgeHealth(saved);
  if (tailscale && health.status !== 'connected') {
    void recordDiagnostic('warn', 'pairing', 'redeem.failed', {
      method,
      host,
      reason: 'health_failed',
      healthStatus: health.status,
      ms: Date.now() - startedAt,
    });
    return { ok: false, error: 'Couldn’t confirm the connection. Try a code.' };
  }
  await saveSettings(saved);
  if (health.status !== 'connected') {
    void recordDiagnostic('warn', 'pairing', 'redeem.failed', {
      method,
      host,
      reason: 'health_failed',
      healthStatus: health.status,
      ms: Date.now() - startedAt,
    });
    return {
      ok: false,
      bridgeUrl: saved.serverUrl,
      health,
      error: health.error || 'Token saved, but bridge health check failed.',
    };
  }

  void recordDiagnostic('info', 'pairing', 'redeem.ok', {
    method,
    host,
    ms: Date.now() - startedAt,
  });
  return {
    ok: true,
    bridgeUrl: saved.serverUrl,
    health,
  };
}

/** The popup, either in Chrome's action bubble or opened as a tab (#connect). */
function isPopup(url?: string): boolean {
  const popup = chrome.runtime.getURL('popup.html');
  return url === popup || Boolean(url?.startsWith(popup + '#'));
}

function canPin(url?: string): boolean {
  if (!url || !/^https?:\/\//.test(url)) return false;
  const { hostname, pathname } = new URL(url);
  return hostname !== 'chromewebstore.google.com' &&
    !(hostname === 'chrome.google.com' && pathname.startsWith('/webstore'));
}

async function flashRestrictedBadge(tabId?: number): Promise<void> {
  try {
    const details = tabId !== undefined ? { tabId } : {};
    await chrome.action.setBadgeBackgroundColor({ ...details, color: '#e0523c' });
    await chrome.action.setBadgeText({ ...details, text: '!' });
    setTimeout(() => {
      void chrome.action.setBadgeText({ ...details, text: '' }).catch(() => {});
    }, 2000);
  } catch {
    // Ignore if tab closed or action badge unavailable
  }
}

// Hands stays off until the popup's switch turns it on: with it off this only reads one setting.
initHands(loadSettings);

chrome.commands.onCommand.addListener(async (command) => {
  if (command === 'hands-stop') {
    stopActivePlan();
    return;
  }
  if (command !== 'toggle-pin-mode') return;
  const tab = await getActiveTab();
  if (!tab?.id || !canPin(tab.url)) {
    void flashRestrictedBadge(tab?.id);
    return;
  }
  try {
    await togglePinModeOnTab(tab.id);
  } catch (err) {
    void flashRestrictedBadge(tab.id);
    console.warn('[Foveo] Failed to toggle Pin Mode:', err);
  }
});

chrome.runtime.onMessage.addListener((message: RuntimeMessage, sender, sendResponse) => {
  (async () => {
    switch (message.type) {
      case 'TOGGLE_ACTIVE_TAB': {
        const tab = await getActiveTab();
        if (!tab?.id || !canPin(tab.url)) {
          sendResponse({ ok: false, error: 'Open a regular web page or localhost tab to start pinning.' });
          return;
        }
        const state = await togglePinModeOnTab(tab.id);
        sendResponse({ ok: true, ...state });
        return;
      }

      case 'GET_ACTIVE_TAB_STATE': {
        const tab = await getActiveTab();
        if (!tab?.id || !canPin(tab.url)) {
          sendResponse({ active: false, pinCount: 0, supported: false });
          return;
        }
        try {
          const state = (await chrome.tabs.sendMessage(tab.id, { type: 'GET_PIN_MODE_STATE' })) as {
            active: boolean;
            pinCount: number;
          };
          sendResponse({ ...state, supported: true });
        } catch {
          sendResponse({ active: false, pinCount: 0, supported: true });
        }
        return;
      }

      case 'GET_BRIDGE_URL': {
        sendResponse((await loadSettings()).serverUrl);
        return;
      }

      case 'SAVE_SETTINGS': {
        const saved = await saveSettings(message.settings);
        const health = await checkBridgeHealth(saved);
        void recordDiagnostic('info', 'pairing', 'settings.saved', {
          host: safeHost(saved.serverUrl),
          configured: Boolean(saved.token),
          healthStatus: health.status,
        });
        sendResponse({ health });
        return;
      }

      case 'BRIDGE_HEALTH': {
        const health = await checkBridgeHealth(message.settings);
        sendResponse(health);
        return;
      }

      case 'RECENT_BATCHES': {
        const settings = await loadSettings();
        if (!settings.token) return sendResponse([]);
        try {
          const res = await fetch(settings.serverUrl + '/batches?limit=4', {
            headers: { 'X-Foveo-Token': settings.token }, redirect: 'error', signal: AbortSignal.timeout(2500),
          });
          const data = res.ok ? await res.json() : null;
          sendResponse(Array.isArray(data?.batches) ? data.batches.slice(0, 4) : []);
        } catch {
          sendResponse([]);
        }
        return;
      }

      case 'GET_TARGETS': {
        const targets = await fetchBridgeTargets();
        sendResponse(targets);
        return;
      }

      case 'GET_ORIGIN_TARGET': {
        const targetId = await loadOriginTarget(message.origin);
        sendResponse({ targetId });
        return;
      }

      case 'SET_ORIGIN_TARGET': {
        await saveOriginTarget(message.origin, message.targetId);
        sendResponse({ ok: true });
        return;
      }

      case 'PAIR_WITH_TAILSCALE':
        if (!isPopup(sender.url)) {
          sendResponse({ ok: false, error: 'Connect from the Foveo popup.' });
          return;
        }
        sendResponse(await handlePair(message.bridgeUrl, 'tailscale'));
        return;

      case 'PAIR_WITH_CODE':
      case 'PAIR_WITH_NONCE': {
        if (message.type === 'PAIR_WITH_NONCE' &&
            (!sender.url || new URL(sender.url).origin !== new URL(message.bridgeUrl).origin)) {
          sendResponse({ ok: false, error: 'Open the link on the bridge itself.' });
          return;
        }
        const result = await handlePair(message.bridgeUrl,
          message.type === 'PAIR_WITH_CODE' ? { code: message.code } : { nonce: message.nonce });
        sendResponse(result);
        return;
      }

      case 'CAPTURE_VIEWPORT':
        sendResponse(await captureViewport(sender.tab));
        return;

      case 'SEND_PINS': {
        const result = await handleSendPins(message.payload);
        sendResponse(result);
        return;
      }

      case 'GET_BRIDGE_PINS': {
        const settings = await loadSettings();
        if (!settings.token) {
          sendResponse({ ok: false, pins: [] });
          return;
        }
        const qs = new URLSearchParams({ status: 'all' });
        if (message.url) qs.set('url', message.url);
        const res = await fetch(`${settings.serverUrl}/pins?${qs.toString()}`, {
          redirect: 'error',
          headers: { 'X-Foveo-Token': settings.token },
        });
        if (!res.ok) {
          sendResponse({ ok: false, pins: [] });
          return;
        }
        const data = (await res.json()) as { ok: boolean; pins: unknown[] };
        sendResponse(data);
        return;
      }

      case 'OPEN_CONNECT': {
        // Pin Mode's "Connect agent" opens the popup on its connect choices.
        await chrome.storage.local.set({ [OPEN_CONNECT_KEY]: Date.now() });
        try {
          await chrome.action.openPopup();
          sendResponse({ ok: true, via: 'popup' });
        } catch {
          await chrome.tabs.create({ url: chrome.runtime.getURL('popup.html#connect'), openerTabId: sender.tab?.id });
          sendResponse({ ok: true, via: 'tab' });
        }
        return;
      }

      case 'BATCH_STATUS': {
        const settings = await loadSettings();
        const result: BatchStatusResult = { ok: false };
        if (!settings.token) return sendResponse(result);
        try {
          const res = await fetch(settings.serverUrl + '/batches?limit=20', {
            headers: { 'X-Foveo-Token': settings.token }, redirect: 'error', signal: AbortSignal.timeout(2500),
          });
          const data = res.ok ? await res.json() as { batches?: Array<BatchStatusResult & { batchId: string }> } : null;
          const batch = data?.batches?.find(b => b.batchId === message.batchId);
          sendResponse(batch ? { ok: true, status: batch.status, readBy: batch.readBy, pins: batch.pins } : result);
        } catch {
          sendResponse(result);
        }
        return;
      }

      case 'BATCH_THUMBNAIL': {
        const settings = await loadSettings();
        if (!settings.token) return sendResponse(null);
        try {
          const res = await fetch(`${settings.serverUrl}/batches/thumbnail?batchId=${encodeURIComponent(message.batchId)}`, {
            headers: { 'X-Foveo-Token': settings.token }, redirect: 'error', signal: AbortSignal.timeout(2500),
          });
          if (!res.ok) return sendResponse(null);
          const bytes = new Uint8Array(await res.arrayBuffer());
          let binary = '';
          for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
          sendResponse(`data:image/png;base64,${btoa(binary)}`);
        } catch {
          sendResponse(null);
        }
        return;
      }

      case 'COMPOSITE_CAPTURES': {
        // Copy mode: the same redacted, annotated pixels Send would post, as one image.
        const shots = [];
        for (const view of message.captures) {
          shots.push((await compositeAnnotatedScreenshot(view, message.pins, message.redactions)).screenshotDataUrl);
        }
        sendResponse({ ok: shots.length > 0, dataUrl: shots.length ? await stackScreenshots(shots) : undefined });
        return;
      }

      case 'DISCONNECT': {
        // Forget the Eyes pairing token on this browser. Hands and the hub stay untouched.
        if (!isPopup(sender.url)) {
          sendResponse({ ok: false });
          return;
        }
        const current = await loadSettings();
        await saveSettings({ serverUrl: current.serverUrl, token: '' });
        await setSamplePassed(current.serverUrl, null);
        void recordDiagnostic('info', 'pairing', 'disconnected', { host: safeHost(current.serverUrl) });
        sendResponse({ ok: true, health: await checkBridgeHealth() });
        return;
      }

      case 'OPEN_SAMPLE': {
        const [eyes, hands] = await Promise.all([loadSettings(), handsState()]);
        const isLocal = (u?: string) => {
          if (!u) return false;
          try {
            return ['127.0.0.1', 'localhost', '[::1]'].includes(new URL(u).hostname);
          } catch {
            return false;
          }
        };
        const base = (hands.enabled && isLocal(hands.serverUrl) ? hands.serverUrl : undefined)
          ?? (isLocal(eyes.serverUrl) ? eyes.serverUrl : undefined)
          ?? 'http://127.0.0.1:47832';
        const sampleUrl = `${base}/sample`;
        await chrome.tabs.create({ url: sampleUrl });
        sendResponse({ ok: true, sampleUrl });
        return;
      }

      case 'VERIFY_SAMPLE': {
        const [health, hands] = await Promise.all([checkBridgeHealth(), handsState()]);
        const eyesConfigured = health.status !== 'unconfigured';
        const eyesConnected = health.status === 'connected';
        const eyesOk = !eyesConfigured || eyesConnected;
        const handsOk = !hands.enabled || hands.connected;
        if (!eyesConnected && !hands.connected) {
          sendResponse({
            ok: false,
            eyesOk,
            handsOk,
            error: health.status === 'offline'
              ? 'Hub is offline. Start your agent or open Foveo, then test again.'
              : 'Connect Eyes or Hands first before testing on the sample.',
          });
          return;
        }
        const isLocal = (u?: string) => {
          if (!u) return false;
          try {
            return ['127.0.0.1', 'localhost', '[::1]'].includes(new URL(u).hostname);
          } catch {
            return false;
          }
        };
        const sampleBase = (hands.connected && isLocal(hands.serverUrl) ? hands.serverUrl : undefined)
          ?? (eyesConnected && isLocal(health.serverUrl) ? health.serverUrl : undefined);
        let sampleUrl: string | undefined;
        if (sampleBase) {
          try {
            const probe = await fetch(`${sampleBase}/sample`, { redirect: 'error', signal: AbortSignal.timeout(3000) });
            const body = probe.ok ? await probe.text() : '';
            if (probe.ok && body.includes('data-foveo-sample="1"')) {
              sampleUrl = `${sampleBase}/sample`;
              await chrome.tabs.create({ url: sampleUrl });
            } else {
              sendResponse({
                ok: false,
                eyesOk,
                handsOk,
                error: 'Could not verify the local sample page on this Hub. Update or restart Foveo, then try again.',
              });
              return;
            }
          } catch {
            sendResponse({
              ok: false,
              eyesOk,
              handsOk,
              error: 'Could not reach the local sample page on this Hub. Check that Foveo is running, then try again.',
            });
            return;
          }
        }
        const ok = eyesOk && handsOk;
        const now = Date.now();
        const keyUrl = eyesConnected ? health.serverUrl : (hands.serverUrl ?? health.serverUrl);
        if (ok) {
          await setSamplePassed(keyUrl, now);
        }
        const error = !eyesOk
          ? 'Hands is connected, but Eyes pairing needs attention.'
          : !handsOk
            ? 'Eyes is ready, but Hands is still connecting.'
            : undefined;
        sendResponse({
          ok,
          eyesOk,
          handsOk,
          sampleUrl,
          ...(ok ? { samplePassedAt: now } : {}),
          ...(error ? { error } : {}),
        });
        return;
      }

      case 'CLOSE_PAIR_TAB': {
        // Only the pairing page may close itself, after it showed "Paired."
        const tabId = sender.tab?.id;
        if (tabId === undefined || !sender.url || new URL(sender.url).pathname !== '/pair') {
          sendResponse({ ok: false });
          return;
        }
        await chrome.tabs.remove(tabId);
        sendResponse({ ok: true });
        return;
      }

      case 'HANDS_DELAY':
        sendResponse(await handsDelay(sender, message.ms));
        return;

      case 'HANDS_STATE':
        sendResponse(await handsState());
        return;

      case 'HANDS_SET':
        // Only the popup may turn Hands on or off, never a page.
        if (!isPopup(sender.url)) {
          sendResponse({ enabled: false, connected: false, error: 'Turn Hands on from the Foveo popup.' });
          return;
        }
        sendResponse(await setHandsEnabled(message.enabled === true));
        return;

      case 'HANDS_STOP':
        sendResponse({ ok: stopActivePlan() });
        return;

      case 'HANDS_CONNECT': {
        // Only the Connect page served by Foveo on this computer may connect Hands this way. Eyes is untouched.
        const bridgeUrl = parseServerUrl(message.bridgeUrl);
        const page = sender.url ? new URL(sender.url) : undefined;
        if (!bridgeUrl || !page || sender.tab?.id === undefined || page.origin !== new URL(bridgeUrl).origin ||
            !page.pathname.endsWith('/pair')) {
          sendResponse({ ok: false, error: 'Open the Connect link from Foveo on this computer.' });
          return;
        }
        sendResponse(await connectHands(bridgeUrl, message.nonce));
        return;
      }

      case 'CLEAR_BRIDGE_PINS': {
        const settings = await loadSettings();
        if (!settings.token) {
          sendResponse({ ok: false });
          return;
        }
        const res = await fetch(`${settings.serverUrl}/pins`, {
          redirect: 'error',
          method: 'DELETE',
          headers: { 'X-Foveo-Token': settings.token },
        });
        sendResponse({ ok: res.ok });
        return;
      }
    }
  })().catch((err) => {
    sendResponse({ ok: false, error: err instanceof Error ? err.message : String(err) });
  });

  return true;
});
