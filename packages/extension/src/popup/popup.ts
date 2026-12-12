import { DEFAULT_BRIDGE_URL, type BridgeHealthResult, type ExtensionSettings } from '../shared/types';

const statusBadge = document.getElementById('status-badge') as HTMLSpanElement;
const toggleBtn = document.getElementById('toggle-btn') as HTMLButtonElement;
const toggleLabel = document.getElementById('toggle-label') as HTMLSpanElement;
const pageHint = document.getElementById('page-hint') as HTMLParagraphElement;
const defaultHint = pageHint.textContent;
const countsRow = document.getElementById('counts-row') as HTMLDivElement;
const openCountEl = document.getElementById('open-count') as HTMLElement;
const resolvedCountEl = document.getElementById('resolved-count') as HTMLElement;
const serverUrlInput = document.getElementById('server-url') as HTMLInputElement;
const tokenInput = document.getElementById('token-input') as HTMLInputElement;
const revealBtn = document.getElementById('reveal-btn') as HTMLButtonElement;
const saveBtn = document.getElementById('save-btn') as HTMLButtonElement;
const saveFeedback = document.getElementById('save-feedback') as HTMLSpanElement;
const copyCmdBtn = document.getElementById('copy-cmd-btn') as HTMLButtonElement;
const setupCmdEl = document.getElementById('setup-cmd') as HTMLElement;

const setup = document.querySelector<HTMLDetailsElement>('#setup')!;
const connection = document.querySelector<HTMLDetailsElement>('#connection')!;
const batchCount = document.getElementById('batch-count')!;
const connectionLabel = document.getElementById('connection-label')!;
let lastStatus: BridgeHealthResult['status'] | undefined;
let healthRequest = 0;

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
        ? 'Check your pairing token or run Quick Setup again.'
        : defaultHint;
  }
  connectionLabel.textContent = connected || health.status === 'offline' ? 'Connection settings' : 'Manual / Remote HTTPS bridge';
  if (!lastStatus && !connection.open) setup.open = health.status === 'unconfigured';

  lastStatus = health.status;
  countsRow.hidden = !connected;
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
  saveFeedback.className = connected ? 'is-ok' : health.status === 'offline' ? 'is-offline' : 'is-err';
  saveFeedback.textContent = {
    connected: 'Bridge connected.',
    unauthorized: 'Check the pairing token.',
    unconfigured: tokenInput.value ? 'Paste your pairing token.' : '',
    offline: 'Saved. Waiting for your agent.',
  }[health.status];
}

async function refreshHealth(): Promise<void> {
  const request = ++healthRequest;
  const health = await chrome.runtime.sendMessage({ type: 'BRIDGE_HEALTH' });
  if (request === healthRequest && health) renderHealth(health);
}

async function init(): Promise<void> {
  const [settings, tabState] = await Promise.all([
    chrome.runtime.sendMessage({ type: 'GET_SETTINGS' }) as Promise<ExtensionSettings>,
    chrome.runtime.sendMessage({ type: 'GET_ACTIVE_TAB_STATE' }),
  ]);
  serverUrlInput.value = settings?.serverUrl || DEFAULT_BRIDGE_URL;
  tokenInput.value = settings?.token || '';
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

document.querySelector('form')!.addEventListener('submit', async (event) => {
  event.preventDefault();
  ++healthRequest;
  saveBtn.disabled = true;
  saveFeedback.className = 'feedback';
  saveFeedback.textContent = 'Checking...';
  try {
    const res = (await chrome.runtime.sendMessage({
      type: 'SAVE_SETTINGS',
      settings: {
        serverUrl: serverUrlInput.value.trim() || DEFAULT_BRIDGE_URL,
        token: tokenInput.value.trim(),
      },
    })) as { settings: ExtensionSettings; health: BridgeHealthResult };

    if (res?.settings) {
      serverUrlInput.value = res.settings.serverUrl;
    }
    if (res?.health) {
      renderHealth(res.health);
    }
  } catch {
    saveFeedback.textContent = 'Could not test the bridge.';
  } finally {
    saveBtn.disabled = false;
  }
});

copyCmdBtn.addEventListener('click', async () => {
  const cmd = setupCmdEl.textContent?.trim() || '';
  try {
    await navigator.clipboard.writeText(cmd);
    copyCmdBtn.textContent = 'Copied';
    copyCmdBtn.classList.add('is-ok');
    setTimeout(() => {
      copyCmdBtn.classList.remove('is-ok');
      copyCmdBtn.textContent = 'Copy';
    }, 1500);
  } catch {
    copyCmdBtn.textContent = 'Failed';
  }
});

void init();
