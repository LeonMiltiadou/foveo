import { getEditorInstallLinks } from '../shared/install';
import { parseServerUrl } from '../shared/url';
import { DEFAULT_BRIDGE_URL, type BridgeHealthResult } from '../shared/types';

const app = document.querySelector<HTMLElement>('.app')!;
const brand = document.querySelector<HTMLElement>('.brand')!;
const backBtn = document.getElementById('back-btn') as HTMLButtonElement;
const settingsBtn = document.getElementById('settings-btn') as HTMLButtonElement;
const mainView = document.getElementById('main-view')!;
const configSection = document.getElementById('config')!;
const settingsHeading = document.getElementById('settings-heading')!;
const statusBadge = document.getElementById('status-badge') as HTMLSpanElement;
const toggleBtn = document.getElementById('toggle-btn') as HTMLButtonElement;
const toggleLabel = document.getElementById('toggle-label') as HTMLSpanElement;
const pageHint = document.getElementById('page-hint') as HTMLParagraphElement;
const defaultHint = pageHint.textContent;
const serverUrlInput = document.getElementById('server-url') as HTMLInputElement;
const codeFields = document.getElementById('code-fields')!;
const tokenFields = document.getElementById('token-fields')!;
const codeInput = document.querySelector<HTMLInputElement>('#code-input')!;
const switchMethod = document.querySelector<HTMLButtonElement>('#switch-method')!;
const tokenInput = document.getElementById('token-input') as HTMLInputElement;
const revealBtn = document.getElementById('reveal-btn') as HTMLButtonElement;
const saveBtn = document.getElementById('save-btn') as HTMLButtonElement;
const saveFeedback = document.getElementById('save-feedback') as HTMLSpanElement;
const setup = document.querySelector<HTMLDetailsElement>('#setup')!;
const connection = document.querySelector<HTMLDetailsElement>('#connection')!;
let lastStatus: BridgeHealthResult['status'] | undefined;
let settingsOpen = false;
let healthRequest = 0;
const tailscale = document.getElementById('tailscale')!;
const actions = document.querySelector<HTMLElement>('.actions')!;
let connectedUrl: string | undefined;
let discovery = 0;
let debounce: number;
type Method = 'code' | 'token' | 'checking' | 'tailscale' | 'connected';
let method: Method = 'code';
let manualMethod: 'code' | 'token' = 'code';

const { cursorInstall, vscodeInstall } = getEditorInstallLinks();
document.querySelector<HTMLAnchorElement>('#cursor')!.href = cursorInstall;
document.querySelector<HTMLAnchorElement>('#vscode')!.href = vscodeInstall;

interface Receipt {
  batchId: string;
  title: string;
  status: 'queued' | 'read' | 'resolved';
  readBy?: string;
  prompt: string;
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
    const item = document.createElement('div');
    const main = document.createElement('div');
    main.className = 'receipt-main';
    const title = document.createElement('span');
    title.className = 'receipt-title';
    title.textContent = title.title = [row.batchId, row.title].join(' ');
    const status = document.createElement('span');
    status.className = 'receipt-status ' + row.status;
    status.textContent = status.title = row.status === 'read' ? 'Read by ' + (row.readBy || 'AI agent')
      : row.status === 'resolved' ? 'Resolved' : 'Queued';
    main.append(title, status);
    if (row.status !== 'resolved') {
      const copy = document.createElement('button');
      copy.textContent = 'Copy';
      copy.setAttribute('aria-label', 'Copy Prompt for ' + row.batchId);
      copy.onclick = async () => {
        try {
          await navigator.clipboard.writeText(row.prompt);
          copy.textContent = 'Copied';
        } catch {
          copy.textContent = 'Try again';
        }
        window.setTimeout(() => { copy.textContent = 'Copy'; }, 1800);
      };
      item.append(main, copy);
    } else {
      item.append(main);
    }
    receipts.append(item);
  }
  inbox.hidden = !receipts.childElementCount;
}

function syncView(): void {
  const connected = lastStatus === 'connected';
  const known = lastStatus !== undefined;
  const inSettings = settingsOpen;
  app.classList.toggle('is-settings', inSettings);
  brand.hidden = inSettings;
  backBtn.hidden = !inSettings;
  settingsBtn.hidden = !connected || inSettings;
  mainView.hidden = inSettings;
  configSection.hidden = !known || (connected && !inSettings);
  settingsHeading.hidden = !inSettings;
}

function openSettings(moveFocus = false): void {
  settingsOpen = true;
  connection.open = false;
  setup.open = true;
  syncView();
  if (moveFocus) backBtn.focus({ preventScroll: true });
}

function closeSettings(moveFocus = false): void {
  if (!settingsOpen) return;
  settingsOpen = false;
  connection.open = false;
  tokenInput.type = 'password';
  revealBtn.textContent = 'Show';
  syncView();
  if (moveFocus && !settingsBtn.hidden) settingsBtn.focus({ preventScroll: true });
}

function renderHealth(health: BridgeHealthResult): void {
  const connected = health.status === 'connected';
  connectedUrl = connected ? health.serverUrl : undefined;
  if (method === 'connected' || method === 'tailscale') {
    setMethod(connectedUrl === parseServerUrl(serverUrlInput.value) ? 'connected' : 'tailscale');
  }
  statusBadge.className = `badge is-${health.status}`;
  statusBadge.textContent = {
    connected: 'Connected', unauthorized: 'Token mismatch', unconfigured: 'Not paired', offline: 'Offline',
  }[health.status];
  if (!toggleBtn.disabled) {
    pageHint.textContent = health.status === 'offline'
      ? 'Paired. Connects automatically when your agent session opens, or use Copy Prompt anytime.'
      : health.status === 'unauthorized'
        ? 'Pair again with a fresh code or check your token.'
        : defaultHint;
  }
  if (!lastStatus && !connection.open) setup.open = health.status === 'unconfigured';

  lastStatus = health.status;
  syncView();
  if (!connected) renderReceipts([]);
}

async function refreshHealth(): Promise<void> {
  const request = ++healthRequest;
  const health = await chrome.runtime.sendMessage({ type: 'BRIDGE_HEALTH' });
  if (request !== healthRequest || !health) return;
  renderHealth(health);
  if (health.status === 'connected') {
    const rows = await chrome.runtime.sendMessage({ type: 'RECENT_BATCHES' });
    if (request === healthRequest) renderReceipts(rows ?? []);
  }
}

async function init(): Promise<void> {
  const [serverUrl, tabState] = await Promise.all([
    chrome.runtime.sendMessage({ type: 'GET_BRIDGE_URL' }) as Promise<string>,
    chrome.runtime.sendMessage({ type: 'GET_ACTIVE_TAB_STATE' }),
  ]);
  if (!serverUrlInput.value) {
    serverUrlInput.value = serverUrl || DEFAULT_BRIDGE_URL;
    if (connection.open) discover();
  }
  if (navigator.platform.includes('Mac')) toggleBtn.querySelector('kbd')!.textContent = 'Option+Shift+P';
  toggleBtn.disabled = !tabState?.supported;
  if (!tabState?.supported) {
    toggleBtn.hidden = true;
    pageHint.setAttribute('role', 'status');
    pageHint.textContent = 'Open a regular web page or localhost tab to start pinning.';
  } else if (tabState.active) {
    toggleBtn.classList.add('is-active');
    toggleLabel.textContent = 'Exit Pin Mode';
  }
  await refreshHealth();
  window.setInterval(() => {
    if (!saveBtn.disabled) void refreshHealth();
  }, 4000);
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
  saveBtn.textContent = next === 'token' ? 'Save & Test' : next === 'tailscale' ? 'Connect' : 'Pair & Connect';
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

settingsBtn.addEventListener('click', () => openSettings(settingsBtn.matches(':focus-visible')));
backBtn.addEventListener('click', () => closeSettings(backBtn.matches(':focus-visible')));
document.addEventListener('keydown', (event) => {
  if (event.key === 'Escape' && settingsOpen && !event.isComposing) {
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
    pageHint.textContent = res.error;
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
    if (result.health.status === 'connected') settingsOpen = true;
    renderReceipts([]);
    renderHealth(result.health);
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

void init();
