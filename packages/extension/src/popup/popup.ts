import { cursorInstall, vscodeInstall } from '../shared/install';
import { parseServerUrl } from '../shared/url';
import { DEFAULT_BRIDGE_URL, type BridgeHealthResult } from '../shared/types';

const statusBadge = document.getElementById('status-badge') as HTMLSpanElement;
const toggleBtn = document.getElementById('toggle-btn') as HTMLButtonElement;
const toggleLabel = document.getElementById('toggle-label') as HTMLSpanElement;
const pageHint = document.getElementById('page-hint') as HTMLParagraphElement;
const defaultHint = pageHint.textContent;
const countsRow = document.getElementById('counts-row') as HTMLDivElement;
const openCountEl = document.getElementById('open-count') as HTMLElement;
const resolvedCountEl = document.getElementById('resolved-count') as HTMLElement;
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
const batchCount = document.getElementById('batch-count')!;
const connectionLabel = document.getElementById('connection-label')!;
let lastStatus: BridgeHealthResult['status'] | undefined;
let healthRequest = 0;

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
    const title = document.createElement('span');
    title.textContent = title.title = [row.batchId, row.title].join(' ');
    const pill = document.createElement('span');
    pill.className = 'pill ' + row.status;
    pill.textContent = pill.title = row.status === 'read' ? 'Read by ' + (row.readBy || 'AI agent')
      : row.status === 'resolved' ? 'Resolved' : 'Queued';
    const copy = document.createElement('button');
    copy.textContent = 'Copy Prompt';
    copy.setAttribute('aria-label', 'Copy Prompt for ' + row.batchId);
    copy.onclick = async () => {
      try {
        await navigator.clipboard.writeText(row.prompt);
        copy.textContent = 'Copied';
      } catch {
        copy.textContent = 'Try again';
      }
      window.setTimeout(() => { copy.textContent = 'Copy Prompt'; }, 1800);
    };
    item.append(title, pill, copy);
    receipts.append(item);
  }
  inbox.hidden = !receipts.childElementCount;
}

function renderHealth(health: BridgeHealthResult): void {
  const connected = health.status === 'connected';
  statusBadge.className = `badge is-${health.status}`;
  statusBadge.textContent = {
    connected: 'Connected', unauthorized: 'Token mismatch', unconfigured: 'Not paired', offline: 'Paired · Waiting',
  }[health.status];
  if (!toggleBtn.disabled) {
    pageHint.textContent = health.status === 'offline'
      ? 'Paired. Connects automatically when your agent session opens, or use Copy Prompt anytime.'
      : health.status === 'unauthorized'
        ? 'Pair again with a fresh code or check your token.'
        : defaultHint;
  }
  connectionLabel.textContent = connected || health.status === 'offline' ? 'Connection settings' : 'Manual / Remote HTTPS bridge';
  if (!lastStatus && !connection.open) setup.open = health.status === 'unconfigured';

  lastStatus = health.status;
  countsRow.hidden = !connected;
  if (!connected) renderReceipts([]);
  openCountEl.textContent = String(health.openCount);
  resolvedCountEl.textContent = String(health.resolvedCount);
  batchCount.replaceChildren();
  if (health.openBatchCount !== undefined) {
    const open = document.createElement('b');
    open.textContent = String(health.openBatchCount);
    batchCount.append('Batches ', open, ' open');
    if (health.resolvedBatchCount !== undefined) {
      const done = document.createElement('b');
      done.textContent = String(health.resolvedBatchCount);
      batchCount.append(' · ', done, ' resolved');
    }
  }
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
  serverUrlInput.value = serverUrl || DEFAULT_BRIDGE_URL;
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

switchMethod.addEventListener('click', () => {
  const useToken = tokenFields.hidden;
  tokenFields.hidden = !useToken;
  codeFields.hidden = useToken;
  codeInput.required = !useToken;
  tokenInput.required = useToken;
  switchMethod.textContent = useToken ? 'Use code instead' : 'Use token instead';
  saveBtn.textContent = useToken ? 'Save & Test' : 'Pair & Connect';
  saveFeedback.textContent = '';
  tokenInput.type = 'password';
  revealBtn.textContent = 'Show';
  (useToken ? tokenInput : codeInput).focus();
});

connection.addEventListener('toggle', () => {
  tokenInput.type = 'password';
  revealBtn.textContent = 'Show';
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
  if (saveBtn.disabled) return;
  const serverUrl = parseServerUrl(serverUrlInput.value);
  const useCode = tokenFields.hidden;
  const code = codeInput.value.replace(/[-\s]/g, '').toUpperCase();
  saveFeedback.className = 'is-err';
  if (!serverUrl) {
    saveFeedback.textContent = 'Use an HTTPS or local bridge URL.';
    return;
  }
  if (!useCode && !tokenInput.value.trim()) {
    saveFeedback.textContent = 'Paste your pairing token.';
    return;
  }
  if (useCode && !/^[A-HJ-NP-Z2-9]{6}$/.test(code)) {
    saveFeedback.textContent = 'Enter 6 characters without I, O, 1 or 0.';
    return;
  }

  ++healthRequest;
  saveBtn.disabled = switchMethod.disabled = true;
  saveFeedback.className = '';
  saveFeedback.textContent = 'Checking…';
  try {
    const result = await chrome.runtime.sendMessage(useCode
      ? { type: 'PAIR_WITH_CODE', bridgeUrl: serverUrl, code }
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
    if (result.health.status === 'connected') void refreshHealth();
    if (result.health.status === 'unauthorized') {
      saveFeedback.className = 'is-err';
      saveFeedback.textContent = 'Pair again or check your token.';
    }
  } catch {
    saveFeedback.className = 'is-err';
    saveFeedback.textContent = 'Could not test the bridge.';
  } finally {
    saveBtn.disabled = switchMethod.disabled = false;
  }
});

void init();
