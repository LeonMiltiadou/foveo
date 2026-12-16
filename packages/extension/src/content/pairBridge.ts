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

const CLOSE_AFTER_SECONDS = 3;

function updatePageUi(state: 'paired' | 'error', titleText: string, messageText: string, metaText?: string, chipText?: string): void {
  const root = document.getElementById('fvo-pair-root');
  const chip = document.getElementById('fvo-pair-chip');
  const title = document.getElementById('fvo-pair-title');
  const message = document.getElementById('fvo-pair-message');
  const meta = document.getElementById('fvo-pair-meta');

  root?.setAttribute('data-state', state);
  if (chip) chip.textContent = chipText ?? (state === 'paired' ? 'Paired' : 'Failed');
  if (title) title.textContent = titleText;
  if (message) message.textContent = messageText;
  if (meta && metaText) meta.textContent = metaText;
}

/** "Press ⌥⇧P on any page", with real key caps for the shortcut. */
function showShortcut(message: HTMLElement | null): void {
  if (!message) return;
  const mac = /Mac|iPhone|iPad/.test(navigator.platform || navigator.userAgent);
  message.replaceChildren('Press ');
  for (const key of mac ? ['⌥', '⇧', 'P'] : ['Alt', 'Shift', 'P']) {
    const kbd = document.createElement('kbd');
    kbd.textContent = key;
    message.append(kbd);
  }
  message.append(' on any page');
}

/** Close the tab after a short, visible countdown unless the person keeps it. */
function startAutoClose(): void {
  const root = document.getElementById('fvo-pair-root');
  const label = document.getElementById('fvo-pair-countdown');
  const keep = document.getElementById('fvo-pair-keep');
  let left = CLOSE_AFTER_SECONDS;
  const timer = window.setInterval(() => {
    left -= 1;
    if (left > 0) {
      if (label) label.textContent = `Closing tab in ${left}s…`;
      return;
    }
    window.clearInterval(timer);
    if (label) label.textContent = 'Closing tab…';
    void chrome.runtime.sendMessage({ type: 'CLOSE_PAIR_TAB' }).catch(() => {
      if (label) label.textContent = 'You can close this tab.';
    });
  }, 1000);
  keep?.addEventListener('click', () => {
    window.clearInterval(timer);
    root?.classList.add('kept');
    if (label) label.textContent = 'Tab kept open';
    keep.hidden = true;
  }, { once: true });
}

async function runAutoPair(): Promise<void> {
  const isPairPage =
    document.documentElement.dataset.foveoPair === '1' ||
    Boolean(document.querySelector('#fvo-pair-root[data-foveo-pair="1"]'));
  if (!isPairPage || !location.pathname.endsWith('/pair')) return;
  const bridgeUrl = location.origin + location.pathname.slice(0, -'/pair'.length);

  document.getElementById('fvo-pair-root')?.setAttribute('data-state', 'connecting');
  const rawHash = window.location.hash.replace(/^#/, '').trim();
  // Foveo for Mac's Connect link (?mode=hands) turns on Hands in this browser and leaves Eyes paired as it is.
  const handsMode = new URLSearchParams(window.location.search).get('mode') === 'hands';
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
      'Ask your agent for a new Foveo pairing link.',
    );
    return;
  }

  if (handsMode) {
    await connectHands(bridgeUrl, rawHash);
    return;
  }

  // A page on an arbitrary HTTPS host must never silently replace the user's bridge.
  if (location.protocol === 'https:' && !window.confirm(
    `Connect Foveo to ${bridgeUrl}? Future captures you send will go to this bridge. Only continue if you trust it.`,
  )) {
    updatePageUi('error', 'Pairing cancelled', 'Your connection is unchanged.');
    return;
  }

  try {
    const response = (await chrome.runtime.sendMessage({
      type: 'PAIR_WITH_NONCE',
      bridgeUrl,
      nonce: rawHash,
    })) as PairResponse | undefined;

    if (response?.ok) {
      updatePageUi('paired', 'Paired.', '', response.bridgeUrl || window.location.origin);
      showShortcut(document.getElementById('fvo-pair-message'));
      startAutoClose();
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

/** Hands only: the hub on this computer swaps the link for an executor token. The Eyes pairing is not read or changed. */
async function connectHands(bridgeUrl: string, nonce: string): Promise<void> {
  if (location.protocol !== 'http:' || !['127.0.0.1', 'localhost', '[::1]'].includes(location.hostname)) {
    updatePageUi('error', 'Connect failed', 'Connect links work only with Foveo on this computer.');
    return;
  }
  const title = document.getElementById('fvo-pair-title');
  if (title) title.textContent = 'Connecting Chrome Hands…';
  try {
    const response = (await chrome.runtime.sendMessage({ type: 'HANDS_CONNECT', bridgeUrl, nonce })) as PairResponse | undefined;
    if (response?.ok) {
      updatePageUi('paired', 'Chrome Hands connected.', 'Your agent can now use this browser. Screenshots still go where they did.',
        undefined, 'Connected');
      startAutoClose();
      return;
    }
    updatePageUi('error', 'Connect failed', response?.error || 'Could not reach Foveo on this computer.');
  } catch (err: unknown) {
    updatePageUi('error', 'Connect failed', err instanceof Error ? err.message : 'Unable to communicate with the Foveo extension.');
  }
}

void runAutoPair();
