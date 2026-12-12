const NONCE_PATTERN = /^[a-f0-9]{16,128}$/i;

interface PairResponse {
  ok: boolean;
  bridgeUrl?: string;
  error?: string;
  health?: {
    status: string;
    serverUrl: string;
    error?: string;
  };
}

function updatePageUi(state: 'paired' | 'error', titleText: string, messageText: string, metaText?: string): void {
  const root = document.getElementById('fvo-pair-root');
  const icon = document.getElementById('fvo-pair-icon');
  const title = document.getElementById('fvo-pair-title');
  const message = document.getElementById('fvo-pair-message');
  const meta = document.getElementById('fvo-pair-meta');
  const help = document.getElementById('fvo-pair-help');

  if (root) {
    root.setAttribute('data-state', state);
  }
  if (icon) {
    icon.textContent = state === 'paired' ? '✓' : '!';
  }
  if (title) {
    title.textContent = titleText;
  }
  if (message) {
    message.textContent = messageText;
  }
  if (meta && metaText) {
    meta.textContent = metaText;
  }
  if (help) {
    help.hidden = true;
  }
}

async function runAutoPair(): Promise<void> {
  const isPairPage =
    document.documentElement.dataset.foveoPair === '1' ||
    Boolean(document.querySelector('#fvo-pair-root[data-foveo-pair="1"]'));
  if (!isPairPage) return;

  document.getElementById('fvo-pair-root')?.setAttribute('data-state', 'connecting');
  const rawHash = window.location.hash.replace(/^#/, '').trim();
  // Immediately strip the single-use nonce from the address bar and session history
  try {
    window.history.replaceState(null, '', window.location.pathname);
  } catch {
    // Ignore history API restrictions
  }

  if (!NONCE_PATTERN.test(rawHash)) {
    updatePageUi(
      'error',
      'Missing pairing code',
      'This page needs a single-use link from your terminal.',
    );
    return;
  }

  try {
    const response = (await chrome.runtime.sendMessage({
      type: 'PAIR_WITH_NONCE',
      bridgeUrl: window.location.origin,
      nonce: rawHash,
    })) as PairResponse | undefined;

    if (response?.ok) {
      updatePageUi(
        'paired',
        'Extension paired',
        'You can close this tab.',
        response.bridgeUrl || window.location.origin,
      );
      return;
    }

    updatePageUi(
      'error',
      'Pairing failed',
      response?.error?.includes('expired') ? 'This single-use link expired.' : response?.error || 'Could not reach the local bridge.',
    );
  } catch (err: unknown) {
    updatePageUi(
      'error',
      'Pairing failed',
      err instanceof Error ? err.message : 'Unable to communicate with the Foveo extension.',
    );
  }
}

void runAutoPair();
