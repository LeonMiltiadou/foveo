import { eyesRecoveryHint, HANDS_OFF, handsReply, recoveryHint, RELOAD_HANDS, versionMismatchHint } from '../shared/handsRecovery';
import { formatDiagnosticsReport, readDiagnostics, recordDiagnostic, safeHost } from '../shared/diagnostics';
import { agentName } from '../shared/agentName';
import { getEditorInstallLinks, isMacOS } from '../shared/install';
import { parseServerUrl } from '../shared/url';
import { DEFAULT_BRIDGE_URL, OPEN_CONNECT_KEY, type BridgeHealthResult } from '../shared/types';

const app = document.querySelector<HTMLElement>('.app')!;
const brand = document.querySelector<HTMLElement>('.brand')!;
const backBtn = document.getElementById('back-btn') as HTMLButtonElement;
const settingsBtn = document.getElementById('settings-btn') as HTMLButtonElement;
const mainView = document.getElementById('main-view')!;
const configSection = document.getElementById('config')!;
const settingsHeading = document.getElementById('settings-heading')!;
const statusBadge = document.getElementById('status-badge') as HTMLSpanElement;
const statusChip = statusBadge.parentElement!;
const toggleBtn = document.getElementById('toggle-btn') as HTMLButtonElement;
const toggleLabel = document.getElementById('toggle-label') as HTMLSpanElement;
const pageHint = document.getElementById('page-hint') as HTMLParagraphElement;
const hintText = document.getElementById('hint-text')!;
const connectLink = document.getElementById('connect-link') as HTMLButtonElement;
const offlineRow = document.getElementById('offline-row')!;
const retryBtn = document.getElementById('retry-btn') as HTMLButtonElement;
const footText = document.getElementById('foot-text')!;
const foot = document.getElementById('foot')!;
const current = document.getElementById('current')!;
const currentName = document.getElementById('current-name')!;
const currentSub = document.getElementById('current-sub')!;
const disconnectBtn = document.getElementById('disconnect-btn') as HTMLButtonElement;
const readinessBar = document.getElementById('readiness-bar')!;
const stateConfigured = document.getElementById('state-configured')!;
const stateAgent = document.getElementById('state-agent')!;
const stateBrowser = document.getElementById('state-browser')!;
const stateSample = document.getElementById('state-sample')!;
const sampleBtn = document.getElementById('sample-btn') as HTMLButtonElement;
const connectDiag = document.getElementById('connect-diag')!;
const setupCopy = document.getElementById('setup-copy')!;
const optMac = document.getElementById('opt-mac') as HTMLDetailsElement;
const optCli = document.getElementById('opt-cli') as HTMLDetailsElement;
const mac = isMacOS();
let supported: boolean | undefined;
const serverUrlInput = document.getElementById('server-url') as HTMLInputElement;
const codeFields = document.getElementById('code-fields')!;
const tokenFields = document.getElementById('token-fields')!;
const codeInput = document.querySelector<HTMLInputElement>('#code-input')!;
const switchMethod = document.querySelector<HTMLButtonElement>('#switch-method')!;
const tokenInput = document.getElementById('token-input') as HTMLInputElement;
const revealBtn = document.getElementById('reveal-btn') as HTMLButtonElement;
const saveBtn = document.getElementById('save-btn') as HTMLButtonElement;
const saveFeedback = document.getElementById('save-feedback') as HTMLSpanElement;
const connection = document.querySelector<HTMLDetailsElement>('#connection')!;
const handsBox = document.getElementById('hands')!;
const handsSwitch = document.getElementById('hands-switch') as HTMLInputElement;
const handsSub = document.getElementById('hands-sub')!;
const handsNote = document.getElementById('hands-note')!;
const handsLive = document.getElementById('hands-live')!;
const handsLiveText = document.getElementById('hands-live-text')!;
const handsLiveSwitch = document.getElementById('hands-live-switch') as HTMLInputElement;
const handsStop = document.getElementById('hands-stop') as HTMLButtonElement;
const copyDiagBtn = document.getElementById('copy-diagnostics') as HTMLButtonElement;
const diagStatus = document.getElementById('diag-status') as HTMLSpanElement;
interface HandsView { enabled: boolean; connected: boolean; serverUrl?: string; hubOff?: boolean; error?: string; plan?: { intent: string; step: number; total: number; mode: string } }
let hands: HandsView | undefined;
let lastHealth: BridgeHealthResult | undefined;
let lastStatus: BridgeHealthResult['status'] | undefined;
let loggedWorkerUnresponsive = false;
let loggedHandsWorkerStale = false;
let loggedMismatchSig: string | undefined;
let diagFeedbackTimer: number | undefined;
const extensionVersion = chrome.runtime.getManifest().version;
let settingsSource: HTMLButtonElement | undefined;
let healthRequest = 0;
let checkingHealth = false;
const tailscale = document.getElementById('tailscale')!;
const actions = document.querySelector<HTMLElement>('.actions')!;
let connectedUrl: string | undefined;
let discovery = 0;
let debounce: number;
type Method = 'code' | 'token' | 'checking' | 'tailscale' | 'connected';
let method: Method = 'code';
let manualMethod: 'code' | 'token' = 'code';

// Cursor and VS Code start the cross-platform relay; the Mac app has its own option.
const { cursorInstall, vscodeInstall } = getEditorInstallLinks(false);
document.querySelector<HTMLAnchorElement>('#cursor')!.href = cursorInstall;
document.querySelector<HTMLAnchorElement>('#vscode')!.href = vscodeInstall;
optMac.hidden = !mac;
// Chrome can leave a suggested key unassigned, or the user can change it.
void chrome.commands.getAll().then(commands => {
  const key = commands.find(command => command.name === 'toggle-pin-mode')?.shortcut;
  if (!key) return;
  const shortcut = document.getElementById('shortcut')!;
  shortcut.textContent = key;
  shortcut.hidden = false;
}).catch(() => { /* The toolbar button always works without a shortcut. */ });
document.getElementById('manage-shortcuts')!.addEventListener('click', () => {
  void chrome.tabs.create({ url: 'chrome://extensions/shortcuts' });
});
document.getElementById('version')!.textContent = `v${chrome.runtime.getManifest().version}`;

interface Receipt {
  batchId: string;
  title: string;
  status: 'queued' | 'read' | 'resolved';
  readBy?: string;
  prompt: string;
  pinCount?: number;
  sourceLabel?: string;
  pageUrl?: string;
  targetName?: string;
  resolvedAt?: string;
  hasThumbnail?: boolean;
}

const CHECK = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M5 12.5l4.5 4.5L19 7.5"/></svg>';
const thumbs = new Map<string, Promise<string | null>>();

function ago(iso?: string): string {
  const ms = iso ? Date.now() - Date.parse(iso) : NaN;
  if (!Number.isFinite(ms) || ms < 0) return '';
  const min = Math.round(ms / 60_000);
  if (min < 1) return 'just now';
  if (min < 60) return `${min} min ago`;
  const h = Math.round(min / 60);
  return h < 24 ? `${h} h ago` : `${Math.round(h / 24)} d ago`;
}

function rowLabel(row: Receipt): string {
  if (row.title?.trim()) return row.title.trim();
  try {
    return row.pageUrl ? new URL(row.pageUrl).host : row.sourceLabel || 'Untitled page';
  } catch {
    return row.sourceLabel || 'Untitled page';
  }
}

function rowStatus(row: Receipt): string {
  if (row.status === 'resolved') return ['Resolved', ago(row.resolvedAt)].filter(Boolean).join(' · ');
  if (row.status === 'read') return `${agentName(row.readBy)} is reading`;
  return row.targetName ? `Queued for ${row.targetName}` : 'Queued';
}

// A tiny page sketch for batches without a usable screenshot: four layouts, each with
// up to three pin spots. Pins are hollow while queued, coral once read, green when resolved.
const SKETCHES: Array<[string, Array<[number, number]>]> = [
  ['<rect width="9" height="30" class="b1"/><rect x="12" y="4" width="14" height="10" rx="1.5" class="b1"/><rect x="28" y="4" width="9" height="10" rx="1.5" class="b1"/><rect x="12" y="17" width="25" height="9" rx="1.5" class="b1"/>',
    [[23, 12], [31, 21], [17, 22]]],
  ['<rect x="3" y="3" width="34" height="24" rx="1" class="b2" opacity=".5"/><rect x="9" y="7" width="22" height="16" rx="2" class="b1"/><rect x="12" y="18" width="16" height="3" rx="1" class="b2"/>',
    [[27, 19], [14, 11], [24, 11]]],
  ['<rect x="5" y="5" width="30" height="3" rx="1.5" class="b2"/><rect x="5" y="5" width="18" height="3" rx="1.5" class="b3"/><rect x="5" y="12" width="30" height="13" rx="2" class="b1"/>',
    [[11, 15], [28, 20], [19, 23]]],
  ['<rect x="4" y="4" width="9" height="22" rx="1.5" class="b1"/><rect x="15.5" y="4" width="9" height="22" rx="1.5" class="b1"/><rect x="27" y="4" width="9" height="22" rx="1.5" class="b1"/>',
    [[20, 9], [8, 18], [31, 14]]],
];

function sketch(row: Receipt): string {
  let hash = 0;
  for (const ch of row.batchId) hash = (hash * 31 + ch.charCodeAt(0)) >>> 0;
  const [shapes, spots] = SKETCHES[hash % SKETCHES.length];
  const pins = spots.slice(0, Math.min(Number(row.pinCount) || 0, spots.length))
    .map(([x, y]) => `<circle cx="${x}" cy="${y}" r="${row.status === 'queued' ? 2.3 : 2.7}" class="pd ${row.status}"/>`).join('');
  return `<svg viewBox="0 0 40 30" aria-hidden="true"><rect width="40" height="30" class="b0"/>${shapes}${pins}</svg>`;
}

// The sketch shows at once; a real screenshot replaces it once the hub serves one.
// Thumbnails come through the background worker, which holds the pairing token.
function thumbFor(row: Receipt): HTMLElement {
  const thumb = document.createElement('span');
  thumb.className = 'th';
  thumb.innerHTML = sketch(row);
  if (!row.hasThumbnail) return thumb;
  if (!thumbs.has(row.batchId)) {
    thumbs.set(row.batchId, chrome.runtime.sendMessage({ type: 'BATCH_THUMBNAIL', batchId: row.batchId }).catch(() => null));
  }
  void thumbs.get(row.batchId)!.then(src => {
    if (!src) return;
    const img = new Image();
    img.alt = '';
    // A 1px placeholder is no preview: keep the sketch.
    img.onload = () => { if (img.naturalWidth >= 16) thumb.replaceChildren(img); };
    img.src = src;
  });
  return thumb;
}

const inbox = document.getElementById('inbox')!;
const receipts = document.getElementById('receipts')!;
let previous = '';

function renderReceipts(rows: Receipt[]) {
  const snapshot = JSON.stringify(rows);
  if (snapshot === previous) return;
  previous = snapshot;
  receipts.replaceChildren();
  for (const row of rows) {
    if (!row?.batchId || typeof row.prompt !== 'string' || !['queued', 'read', 'resolved'].includes(row.status)) continue;
    // Human labels first: the page, its pins, and what the agent did. No batch ids up top.
    const item = document.createElement('button');
    item.type = 'button';
    item.className = 'row';
    item.title = 'Copy the prompt for this batch';
    const thumb = thumbFor(row);
    const text = document.createElement('span');
    text.className = 'rt';
    const title = document.createElement('b');
    title.className = 'receipt-title';
    const count = document.createElement('i');
    const pins = Number(row.pinCount) || 0;
    count.textContent = pins ? ` · ${pins} ${pins === 1 ? 'pin' : 'pins'}` : '';
    title.append(rowLabel(row), count);
    const sub = document.createElement('span');
    sub.className = 'receipt-status';
    sub.textContent = rowStatus(row);
    text.append(title, sub);
    const dot = document.createElement('span');
    dot.className = `sd ${row.status}`;
    dot.title = row.status === 'resolved' ? 'Resolved' : row.status === 'read' ? 'Agent is reading' : 'Waiting';
    if (row.status === 'resolved') dot.innerHTML = CHECK;
    item.append(thumb, text, dot);
    item.onclick = async () => {
      try {
        await navigator.clipboard.writeText(row.prompt);
        sub.textContent = 'Copied prompt';
      } catch {
        sub.textContent = 'Couldn’t copy. Try again';
      }
      window.setTimeout(() => { sub.textContent = rowStatus(row); }, 1800);
    };
    receipts.append(item);
  }
  inbox.hidden = !receipts.childElementCount;
  document.getElementById('inbox-count')!.textContent = receipts.childElementCount ? `${receipts.childElementCount} latest` : '';
}

function syncView(): void {
  const connected = lastStatus === 'connected';
  const configured = lastStatus === 'connected' || lastStatus === 'offline' || lastStatus === 'unauthorized';
  const inConfig = Boolean(settingsSource);
  app.classList.toggle('is-settings', inConfig);
  brand.hidden = inConfig;
  backBtn.hidden = !inConfig;
  settingsHeading.hidden = !inConfig;
  settingsBtn.hidden = inConfig;
  mainView.hidden = inConfig;
  configSection.hidden = !inConfig;
  foot.hidden = inConfig;
  // Keep Eyes destination visible even when offline or unauthorized so users see which Hub is configured.
  current.hidden = !configured;
  // Show the truthful 4-state readiness strip whenever Eyes or Hands is configured/active.
  const hasAnyGrant = configured || Boolean(hands?.enabled);
  readinessBar.hidden = !hasAnyGrant;
  sampleBtn.hidden = !connected && !hands?.connected;
  // A notice (such as an Off the hub has not heard yet) stays in view even while the hub is unreachable.
  handsBox.hidden = !hands || (!configured && !hands.enabled && !hands.error);
  handsNote.hidden = handsBox.hidden || !handsNote.textContent;
  connectDiag.hidden = !hasAnyGrant || !connectDiag.textContent;
  setupCopy.textContent = connected ? 'Add another agent' : 'Copy works without an agent. Connect one to send pins directly.';
  renderReadiness();
}

function renderReadiness(): void {
  const eyesConfigured = lastStatus === 'connected' || lastStatus === 'offline' || lastStatus === 'unauthorized';
  const configured = eyesConfigured || Boolean(hands?.enabled);
  const agentConnected = lastStatus === 'connected' && Boolean(lastHealth?.clients?.length);
  const browserConnected = lastStatus === 'connected' || Boolean(hands?.connected);
  const samplePassed = Boolean(lastHealth?.samplePassedAt);

  stateConfigured.className = `rpill${configured ? ' is-ok' : ''}`;
  stateConfigured.title = configured ? 'Hub configured in this browser profile' : 'Not configured yet';

  stateAgent.className = `rpill${agentConnected ? ' is-ok' : ''}`;
  stateAgent.title = agentConnected
    ? `Live agent connected: ${lastHealth!.clients!.map(agentName).join(', ')}`
    : 'No live MCP agent connected to this Hub yet';

  stateBrowser.className = `rpill${browserConnected ? ' is-ok' : ''}`;
  stateBrowser.title = browserConnected
    ? 'Browser verified against Hub'
    : 'Browser not connected to Hub';

  stateSample.className = `rpill${samplePassed ? ' is-passed' : ''}`;
  stateSample.title = samplePassed ? 'Local sample verification passed' : 'Run Test sample to verify end-to-end';
}

function openSettings(source = settingsBtn): void {
  const moveFocus = source.matches(':focus-visible');
  settingsSource = source;
  connection.open = false;
  disarm();
  // Only an explicit connection request should expand pairing instructions.
  document.querySelectorAll<HTMLDetailsElement>('#setup details[open]').forEach(option => { option.open = false; });
  if (source === connectLink) (mac ? optMac : optCli).open = true;
  syncView();
  if (moveFocus) backBtn.focus({ preventScroll: true });
}

function closeSettings(moveFocus = false): void {
  if (!settingsSource) return;
  const source = settingsSource;
  settingsSource = undefined;
  connection.open = false;
  tokenInput.type = 'password';
  revealBtn.textContent = 'Show';
  disarm();
  syncView();
  if (moveFocus) (source.hidden ? settingsBtn : source).focus({ preventScroll: true });
}

function disarm(): void {
  disconnectBtn.classList.remove('is-armed');
  disconnectBtn.textContent = 'Disconnect';
}

function renderHint(): void {
  if (lastStatus === undefined && !offlineRow.hidden) {
    hintText.textContent = 'Reopen Foveo if this continues.';
    connectLink.hidden = true;
    return;
  }
  if (supported === undefined) return;
  if (!supported) {
    hintText.textContent = 'Open a regular web page or localhost tab to start pinning.';
    connectLink.hidden = true;
    return;
  }
  const status = lastStatus;
  connectLink.hidden = status === 'connected' || status === undefined;
  connectLink.textContent = status === 'offline' ? 'Connect another way →'
    : status === 'unauthorized' ? 'Pair again →' : 'Connect an agent to send directly →';
  hintText.textContent = status === 'connected' ? 'Click to pin, drag for a region. Pins go straight to your agent.'
    : status === 'unauthorized' ? 'This browser’s pairing no longer matches the hub.'
      : status === 'offline' ? '' : 'Works now with Copy.';
}

function renderHealth(health?: BridgeHealthResult): void {
  lastHealth = health;
  const status = health?.status;
  const connected = health?.status === 'connected';
  const configured = status === 'connected' || status === 'offline' || status === 'unauthorized';
  connectedUrl = connected ? health.serverUrl : undefined;
  if (method === 'connected' || method === 'tailscale') {
    setMethod(connectedUrl === parseServerUrl(serverUrlInput.value) ? 'connected' : 'tailscale');
  }
  statusChip.className = `chip is-${status ?? 'offline'}`;
  statusBadge.textContent = status ? {
    connected: 'Hub ready', unauthorized: 'Pair again', unconfigured: 'Not connected', offline: 'Hub offline',
  }[status] : 'Check failed';
  offlineRow.hidden = !!status && status !== 'offline';
  document.getElementById('offline-label')!.hidden = !status;
  document.getElementById('failed-label')!.hidden = !!status;
  const agents = [...new Set((health?.clients ?? []).map(agentName))];
  footText.replaceChildren();
  if (connected && agents.length) {
    const who = document.createElement('b');
    who.textContent = agents.slice(0, 2).join(' & ');
    footText.append('Sending to ', who);
  } else {
    footText.textContent = connected ? 'Hub ready. Open your agent to receive pins.' : 'No account, no upload. Runs on this device.';
  }
  if (configured && health) {
    let host = health.serverUrl;
    try { host = new URL(health.serverUrl).host; } catch { /* keep the raw URL */ }
    currentName.replaceChildren();
    if (connected && agents.length) {
      currentName.append(`Eyes · ${agents.join(', ')}`);
    } else {
      const badge = document.createElement('span');
      badge.className = 'rec soft';
      badge.textContent = 'Captures';
      currentName.append('Eyes ', badge);
    }
    currentSub.textContent = connected
      ? `Connected to ${host}${health.hubVersion ? ` (v${health.hubVersion})` : ''}`
      : status === 'offline'
        ? `Hub offline at ${host}`
        : `Token mismatch at ${host}`;
  }

  const mismatch = connected ? versionMismatchHint(extensionVersion, health?.hubVersion) : undefined;
  if (mismatch && health?.hubVersion) {
    const sig = `${extensionVersion}:${health.hubVersion}`;
    if (loggedMismatchSig !== sig) {
      loggedMismatchSig = sig;
      void recordDiagnostic('warn', 'health', 'version_mismatch', {
        extVersion: extensionVersion,
        hubVersion: health.hubVersion,
      });
    }
  }
  const eyesHint = (status === 'offline' || status === 'unauthorized') && health
    ? eyesRecoveryHint(status, health.serverUrl)
    : undefined;
  connectDiag.textContent = mismatch ?? eyesHint ?? '';

  lastStatus = status;
  renderHint();
  syncView();
  if (!connected) renderReceipts([]);
}

// An older worker can leave an unfamiliar message unanswered after an
// unpacked update. Limit the wait, and never read a transport error as a revoked pairing.
async function refreshHealth(): Promise<void> {
  const request = ++healthRequest;
  checkingHealth = true;
  let timer: number | undefined;
  let health: BridgeHealthResult | undefined;
  try {
    health = await Promise.race([
      chrome.runtime.sendMessage({ type: 'BRIDGE_HEALTH' }),
      new Promise<undefined>(resolve => { timer = window.setTimeout(resolve, 4500); }),
    ]);
  } catch {
    // The worker may have restarted while checking.
  } finally {
    window.clearTimeout(timer);
    if (request === healthRequest) checkingHealth = false;
  }
  if (request !== healthRequest) return;
  if (health === undefined) {
    if (!loggedWorkerUnresponsive) {
      loggedWorkerUnresponsive = true;
      void recordDiagnostic('warn', 'popup', 'worker.unresponsive');
    }
  } else {
    loggedWorkerUnresponsive = false;
  }
  renderHealth(health);
  if (health?.status === 'connected') {
    void chrome.runtime.sendMessage({ type: 'RECENT_BATCHES' }).then(rows => {
      if (request === healthRequest) renderReceipts(Array.isArray(rows) ? rows : []);
    }).catch(() => { /* A missing receipt must not change the hub status. */ });
  }
}

function renderHands(next: HandsView): void {
  hands = next;
  handsSwitch.checked = next.enabled;
  handsLiveSwitch.checked = next.enabled;
  const plan = next.plan;
  handsSub.textContent = !next.enabled ? 'Let your agent use this browser'
    : plan ? `Running · step ${plan.step} of ${plan.total}`
      : next.hubOff ? 'On here, but off in the Foveo hub'
        : next.connected ? 'On · your agent can use this browser' : 'On · connecting to Foveo…';
  const hint = recoveryHint(next.error) ?? (next.hubOff ? HANDS_OFF : undefined);
  handsNote.classList.toggle('needs-action', Boolean(hint));
  handsNote.textContent = hint ?? 'Passwords and card fields stay with you.';
  handsLive.hidden = !next.enabled;
  handsLive.classList.toggle('is-running', Boolean(plan));
  handsLiveText.textContent = plan
    ? `${plan.mode === 'paused' ? 'Paused' : plan.mode === 'asking' ? 'Asking' : 'Hands'} · ${plan.intent}`
    : next.hubOff ? 'Hands is off in the hub' : next.connected ? 'Hands is on' : 'Hands is on · connecting…';
  handsStop.hidden = !plan;
  syncView();
}

// An unpacked build may leave a worker running that doesn't answer Hands messages.
// Keep pin delivery independent and restore the last known switch position on failure.
async function requestHands(message: { type: 'HANDS_STATE' } | { type: 'HANDS_SET'; enabled: boolean }): Promise<HandsView> {
  const next = await handsReply<HandsView>(message, message.type === 'HANDS_STATE' ? 3000 : undefined);
  if (typeof next?.enabled === 'boolean' && typeof next.connected === 'boolean') {
    loggedHandsWorkerStale = false;
    return next;
  }
  if (!loggedHandsWorkerStale) {
    loggedHandsWorkerStale = true;
    void recordDiagnostic('warn', 'hands', 'worker.stale');
  }
  return { enabled: hands?.enabled ?? false, connected: false, error: RELOAD_HANDS };
}

let switchRevision = 0;
async function refreshHands(): Promise<void> {
  if (handsSwitch.disabled) return;
  const revision = switchRevision;
  const next = await requestHands({ type: 'HANDS_STATE' });
  if (revision === switchRevision) renderHands(next);
}

async function setHands(enabled: boolean): Promise<void> {
  switchRevision += 1;
  handsSwitch.disabled = true;
  handsLiveSwitch.disabled = true;
  try {
    const next = await requestHands({ type: 'HANDS_SET', enabled });
    renderHands(next);
    if (next.error) {
      if (!settingsSource) openSettings();
      handsNote.scrollIntoView({ block: 'nearest' });
    }
  } finally {
    handsSwitch.disabled = false;
    handsLiveSwitch.disabled = false;
  }
}

handsSwitch.addEventListener('change', () => void setHands(handsSwitch.checked));
handsLiveSwitch.addEventListener('change', () => void setHands(handsLiveSwitch.checked));
handsStop.addEventListener('click', async () => {
  await chrome.runtime.sendMessage({ type: 'HANDS_STOP' });
  await refreshHands();
});
sampleBtn.addEventListener('click', async () => {
  sampleBtn.disabled = true;
  const previous = sampleBtn.textContent;
  sampleBtn.textContent = 'Testing…';
  try {
    const res = (await chrome.runtime.sendMessage({ type: 'VERIFY_SAMPLE' })) as {
      ok?: boolean;
      error?: string;
    } | undefined;
    await refreshHealth();
    if (res?.error) {
      connectDiag.textContent = res.error;
      connectDiag.hidden = false;
    }
  } finally {
    sampleBtn.disabled = false;
    sampleBtn.textContent = previous || 'Test';
  }
});

// Poll separately and keep at most one outstanding Hands read. A pre-Hands
// worker may never answer this message, even while pin delivery is healthy.
async function pollHands(): Promise<void> {
  try {
    await refreshHands();
  } catch {
    // The next poll can reach a restarted worker.
  }
  window.setTimeout(() => void pollHands(), 1000);
}

async function init(): Promise<void> {
  const initialHealth = refreshHealth();
  void pollHands();
  window.setInterval(() => {
    if (!saveBtn.disabled && !checkingHealth) void refreshHealth();
  }, 4000);
  const [serverUrl, tabState, flags] = await Promise.all([
    chrome.runtime.sendMessage({ type: 'GET_BRIDGE_URL' }) as Promise<string>,
    chrome.runtime.sendMessage({ type: 'GET_ACTIVE_TAB_STATE' }),
    chrome.storage.local.get(OPEN_CONNECT_KEY),
  ]);
  if (!serverUrlInput.value) {
    serverUrlInput.value = serverUrl || DEFAULT_BRIDGE_URL;
    if (connection.open) discover();
  }
  supported = Boolean(tabState?.supported);
  toggleBtn.disabled = !supported;
  if (!supported) {
    toggleBtn.hidden = true;
    pageHint.setAttribute('role', 'status');
  } else if (tabState.active) {
    toggleBtn.classList.add('is-active');
    toggleLabel.textContent = 'Stop Pin Mode';
  }
  renderHint();
  await initialHealth;
  // Pin Mode's "Connect agent" lands straight on the connect choices.
  const asked = Number(flags?.[OPEN_CONNECT_KEY]) || 0;
  if (location.hash === '#connect' || Date.now() - asked < 15_000) {
    void chrome.storage.local.remove(OPEN_CONNECT_KEY);
    // Offline keeps the main view: its Retry row is the next step, not pairing again.
    if (lastStatus === 'unconfigured' || lastStatus === 'unauthorized') openSettings(connectLink);
  }
}

function setMethod(next: Method) {
  method = next;
  if (next === 'code' || next === 'token') manualMethod = next;
  codeFields.hidden = next !== 'code';
  tokenFields.hidden = next !== 'token';
  codeInput.required = next === 'code';
  tokenInput.required = next === 'token';
  tailscale.hidden = next === 'code' || next === 'token';
  tailscale.textContent = next === 'checking' ? 'Checking for Tailscale…'
    : next === 'connected' ? 'Connected via Tailscale' : 'Tailscale available · No code needed';
  tailscale.className = next === 'connected' ? 'is-ok' : '';
  actions.hidden = next === 'connected' || next === 'checking';
  switchMethod.hidden = next === 'tailscale';
  switchMethod.textContent = next === 'token' ? 'Use code instead' : 'Use token instead';
  saveBtn.textContent = next === 'token' ? 'Save & test' : next === 'tailscale' ? 'Connect' : 'Pair & connect';
  tokenInput.type = 'password';
  revealBtn.textContent = 'Show';
}

function discover() {
  const request = ++discovery;
  window.clearTimeout(debounce);
  const url = parseServerUrl(serverUrlInput.value);
  const fallback = manualMethod;
  if (!url?.startsWith('https://')) {
    setMethod(fallback);
    return;
  }
  setMethod('checking');
  debounce = window.setTimeout(async () => {
    let available = false;
    try {
      const challenge = crypto.randomUUID().replaceAll('-', '');
      const response = await fetch(`${url}/identify?challenge=${challenge}`, {
        redirect: 'error', credentials: 'omit', signal: AbortSignal.timeout(2500),
      });
      const result = response.ok && await response.json();
      available = result?.ok === true && result.service === 'foveo' && result.tailscalePair === true;
    } catch {
      // Older and unavailable bridges keep the manual pairing options.
    }
    if (request === discovery) {
      setMethod(available ? (connectedUrl === url ? 'connected' : 'tailscale') : fallback);
    }
  }, 200);
}

serverUrlInput.addEventListener('input', () => {
  codeInput.value = tokenInput.value = '';
  discover();
});

switchMethod.addEventListener('click', () => {
  setMethod(method === 'token' ? 'code' : 'token');
  saveFeedback.textContent = '';
  (method === 'token' ? tokenInput : codeInput).focus();
});

connection.addEventListener('toggle', () => {
  tokenInput.type = 'password';
  revealBtn.textContent = 'Show';
  if (connection.open && !saveBtn.disabled) {
    saveFeedback.textContent = '';
    discover();
  }
});

settingsBtn.addEventListener('click', () => openSettings());
connectLink.addEventListener('click', () => openSettings(connectLink));
retryBtn.addEventListener('click', async () => {
  retryBtn.disabled = true;
  retryBtn.textContent = 'Checking';
  try {
    await refreshHealth();
  } finally {
    retryBtn.disabled = false;
    retryBtn.textContent = 'Retry';
  }
});
document.getElementById('cli-copy')!.addEventListener('click', async (event) => {
  const button = event.currentTarget as HTMLButtonElement;
  const icon = button.innerHTML;
  try {
    await navigator.clipboard.writeText('npx foveo init');
    button.innerHTML = CHECK;
  } catch {
    button.title = 'Select the command to copy it';
  }
  window.setTimeout(() => { button.innerHTML = icon; }, 1400);
});
copyDiagBtn.addEventListener('click', async () => {
  window.clearTimeout(diagFeedbackTimer);
  diagStatus.className = 'diag-status';
  try {
    const entries = await readDiagnostics();
    const report = formatDiagnosticsReport(entries, {
      extensionVersion,
      eyesStatus: lastStatus ?? 'unresponsive',
      eyesHost: safeHost(lastHealth?.serverUrl ?? serverUrlInput.value),
      hubVersion: lastHealth?.hubVersion,
      agentCount: lastHealth?.clients?.length,
      handsEnabled: hands?.enabled,
      handsConnected: hands?.connected,
      handsHubOff: hands?.hubOff,
      handsHost: safeHost(hands?.serverUrl),
    });
    await navigator.clipboard.writeText(report);
    diagStatus.textContent = 'Copied';
  } catch {
    diagStatus.className = 'diag-status is-err';
    diagStatus.textContent = 'Couldn’t copy';
  }
  diagFeedbackTimer = window.setTimeout(() => {
    diagStatus.textContent = '';
    diagStatus.className = 'diag-status';
  }, 2200);
});
disconnectBtn.addEventListener('click', async () => {
  // Two steps: neutral first, red to confirm.
  if (!disconnectBtn.classList.contains('is-armed')) {
    disconnectBtn.classList.add('is-armed');
    disconnectBtn.textContent = 'Disconnect?';
    return;
  }
  disarm();
  const result = await chrome.runtime.sendMessage({ type: 'DISCONNECT' }) as { health?: BridgeHealthResult };
  if (result?.health) {
    ++healthRequest;
    checkingHealth = false;
    renderReceipts([]);
    renderHealth(result.health);
  }
});
backBtn.addEventListener('click', () => closeSettings(backBtn.matches(':focus-visible')));
document.addEventListener('keydown', (event) => {
  if (event.key === 'Escape' && settingsSource && !event.isComposing) {
    event.preventDefault();
    closeSettings(true);
  }
});

toggleBtn.addEventListener('click', async () => {
  const res = (await chrome.runtime.sendMessage({ type: 'TOGGLE_ACTIVE_TAB' })) as {
    ok?: boolean;
    active?: boolean;
    error?: string;
  };
  if (res?.ok) {
    window.close();
  } else if (res?.error) {
    pageHint.setAttribute('role', 'alert');
    hintText.textContent = res.error;
    connectLink.hidden = true;
  }
});

revealBtn.addEventListener('click', () => {
  const isHidden = tokenInput.type === 'password';
  tokenInput.type = isHidden ? 'text' : 'password';
  revealBtn.textContent = isHidden ? 'Hide' : 'Show';
});

const form = document.querySelector('form')!;
form.addEventListener('input', () => { saveFeedback.textContent = ''; });
form.addEventListener('submit', async (event) => {
  event.preventDefault();
  if (saveBtn.disabled || actions.hidden) return;
  const serverUrl = parseServerUrl(serverUrlInput.value);
  const useCode = method === 'code';
  const viaTailscale = method === 'tailscale';
  const code = codeInput.value.replace(/[-\s]/g, '').toUpperCase();
  saveFeedback.className = 'is-err';
  if (!serverUrl) {
    saveFeedback.textContent = 'Use an HTTPS or local bridge URL.';
    return;
  }
  if (method === 'token' && !tokenInput.value.trim()) {
    saveFeedback.textContent = 'Paste your pairing token.';
    return;
  }
  if (useCode && !/^[A-HJ-NP-Z2-9]{6}$/.test(code)) {
    saveFeedback.textContent = 'Enter 6 characters without I, O, 1 or 0.';
    return;
  }

  ++healthRequest;
  checkingHealth = false;
  serverUrlInput.disabled = saveBtn.disabled = switchMethod.disabled = true;
  saveFeedback.className = '';
  saveFeedback.textContent = 'Checking…';
  try {
    const result = await chrome.runtime.sendMessage(viaTailscale
      ? { type: 'PAIR_WITH_TAILSCALE', bridgeUrl: serverUrl }
      : useCode ? { type: 'PAIR_WITH_CODE', bridgeUrl: serverUrl, code }
      : { type: 'SAVE_SETTINGS', settings: { serverUrl, token: tokenInput.value.trim() } }
    ) as { health?: BridgeHealthResult; error?: string };
    if (!result?.health) {
      saveFeedback.className = 'is-err';
      saveFeedback.textContent = result?.error || 'Pairing failed. Check the bridge URL.';
      return;
    }
    serverUrlInput.value = result.health.serverUrl;
    codeInput.value = tokenInput.value = '';
    saveFeedback.textContent = '';
    renderReceipts([]);
    renderHealth(result.health);
    // Paired: back to the main view, where the next step is Start Pin Mode.
    if (result.health.status === 'connected') closeSettings();
    if (viaTailscale) setMethod('connected');
    if (result.health.status === 'connected') void refreshHealth();
    if (result.health.status === 'unauthorized') {
      saveFeedback.className = 'is-err';
      saveFeedback.textContent = 'Pair again or check your token.';
    }
  } catch {
    saveFeedback.className = 'is-err';
    saveFeedback.textContent = 'Could not test the bridge.';
  } finally {
    if (viaTailscale && method !== 'connected') setMethod('code');
    serverUrlInput.disabled = saveBtn.disabled = switchMethod.disabled = false;
  }
});

void init().catch(() => {
  hintText.textContent = 'Reopen Foveo to check this tab.';
});
