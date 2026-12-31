import { CONNECT_FROM_MAC, CONNECT_LOCAL_ONLY, handsReply, LOCAL_ONLY, RELOAD_HANDS, recoveryHint } from '../shared/handsRecovery';
import { recordDiagnostic, safeHost } from '../shared/diagnostics';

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

function updatePageUi(
  state: 'paired' | 'partial' | 'error',
  titleText: string,
  messageText: string,
  metaText?: string,
  chipText?: string,
): void {
  const root = document.getElementById('fvo-pair-root');
  const chip = document.getElementById('fvo-pair-chip');
  const title = document.getElementById('fvo-pair-title');
  const message = document.getElementById('fvo-pair-message');
  const meta = document.getElementById('fvo-pair-meta');

  root?.setAttribute('data-state', state);
  if (chip) chip.textContent = chipText ?? (state === 'paired' ? 'Paired' : state === 'partial' ? 'Partial' : 'Failed');
  if (title) title.textContent = titleText;
  if (message) message.textContent = messageText;
  if (meta && metaText) meta.textContent = metaText;
}

function updateLegUi(leg: 'eyes' | 'hands', status: 'pending' | 'ok' | 'error', badge: string, detail: string): void {
  const row = document.getElementById(`fvo-leg-${leg}`);
  const pill = document.getElementById(`fvo-leg-${leg}-status`);
  const desc = document.getElementById(`fvo-leg-${leg}-detail`);
  row?.setAttribute('data-leg', status);
  if (pill) pill.textContent = badge;
  if (desc) desc.textContent = detail;
}

/** Point the retry box at ONLY the failed grant so a working grant is never replaced. */
function updateRetryHint(failed: 'eyes' | 'hands' | 'both'): void {
  const cmd = document.querySelector<HTMLElement>('.retry code');
  if (cmd) {
    const base = (cmd.textContent ?? '').replace(/\s+--(?:hands|connect)\b/g, '');
    if (failed === 'hands') {
      cmd.textContent = base.replace(/\bpair\b/, 'pair --hands');
    } else if (failed === 'both') {
      cmd.textContent = base.replace(/\bpair\b/, 'pair --connect');
    } else {
      cmd.textContent = base;
    }
    return;
  }
  const text = document.querySelector<HTMLElement>('.retry p');
  if (text && failed === 'hands') {
    text.textContent = 'Or choose Connect Browser Hands in Foveo.';
  } else if (text && failed === 'both') {
    text.textContent = 'Or choose Connect Both in Foveo.';
  }
}

function showSampleAction(bridgeUrl: string): void {
  const row = document.getElementById('fvo-pair-sample-row');
  const link = document.getElementById('fvo-pair-sample') as HTMLAnchorElement | null;
  if (!row || !link) return;
  try {
    const parsed = new URL(bridgeUrl);
    if (parsed.protocol === 'http:' && ['127.0.0.1', 'localhost', '[::1]'].includes(parsed.hostname)) {
      link.href = `${bridgeUrl}/sample`;
      row.hidden = false;
    }
  } catch {
    // Ignore non-standard bridge URLs
  }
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
  const mode = new URLSearchParams(window.location.search).get('mode');
  // Foveo for Mac's Connect link (?mode=hands) turns on Hands in this browser and leaves Eyes paired as it is.
  const handsMode = mode === 'hands';
  const connectMode = mode === 'connect';
  // Immediately strip single-use nonces from the address bar and session history
  try {
    window.history.replaceState(null, '', window.location.pathname);
  } catch {
    // Ignore history API restrictions
  }

  if (connectMode) {
    await connectBoth(bridgeUrl, rawHash);
    return;
  }

  if (!NONCE_PATTERN.test(rawHash)) {
    void recordDiagnostic('warn', 'pairing', 'connect.invalid_link', {
      mode: handsMode ? 'hands' : 'eyes',
      host: safeHost(bridgeUrl),
    });
    updatePageUi(
      'error',
      handsMode ? 'Connect failed' : 'Missing pairing code',
      handsMode ? 'This Connect link is incomplete. ' + CONNECT_FROM_MAC : 'Ask your agent for a new Foveo pairing link.',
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
      updatePageUi('paired', 'Paired.', 'On a web page, open Foveo and choose Start Pin Mode.', response.bridgeUrl || window.location.origin);
      showSampleAction(bridgeUrl);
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
    updatePageUi('error', 'Connect failed', LOCAL_ONLY);
    return;
  }
  const title = document.getElementById('fvo-pair-title');
  if (title) title.textContent = 'Connecting Chrome Hands…';
  const response = await handsReply<PairResponse>({ type: 'HANDS_CONNECT', bridgeUrl, nonce });
  if (response?.ok) {
    void recordDiagnostic('info', 'pairing', 'connect.complete', {
      mode: 'hands',
      host: safeHost(bridgeUrl),
      handsOk: true,
    });
    updatePageUi('paired', 'Chrome Hands connected.', 'Your agent can now use this browser. Screenshots still go where they did.',
      undefined, 'Connected');
    showSampleAction(bridgeUrl);
    startAutoClose();
    return;
  }
  void recordDiagnostic('warn', 'pairing', response ? 'connect.failed' : 'connect.worker_stale', {
    mode: 'hands',
    host: safeHost(bridgeUrl),
  });
  updateRetryHint('hands');
  updatePageUi('error', 'Connect failed', recoveryHint(response?.error) || RELOAD_HANDS);
}

/** Unified local Connect: redeems independent Eyes + Hands one-use nonces on the originating local hub. */
async function connectBoth(bridgeUrl: string, rawHash: string): Promise<void> {
  const root = document.getElementById('fvo-pair-root');
  root?.setAttribute('data-mode', 'connect');
  if (location.protocol !== 'http:' || !['127.0.0.1', 'localhost', '[::1]'].includes(location.hostname)) {
    updateLegUi('eyes', 'error', 'Blocked', 'Not paired on a remote address.');
    updateLegUi('hands', 'error', 'Blocked', CONNECT_LOCAL_ONLY);
    updatePageUi('error', 'Connect failed', CONNECT_LOCAL_ONLY);
    return;
  }

  const params = new URLSearchParams(rawHash);
  const eyesNonce = (params.get('eyes') ?? '').trim();
  const handsNonce = (params.get('hands') ?? '').trim();
  if (!NONCE_PATTERN.test(eyesNonce) || !NONCE_PATTERN.test(handsNonce)) {
    updateLegUi('eyes', NONCE_PATTERN.test(eyesNonce) ? 'pending' : 'error',
      NONCE_PATTERN.test(eyesNonce) ? 'Skipped' : 'Invalid', 'Missing or malformed Eyes link code.');
    updateLegUi('hands', NONCE_PATTERN.test(handsNonce) ? 'pending' : 'error',
      NONCE_PATTERN.test(handsNonce) ? 'Skipped' : 'Invalid', 'Missing or malformed Hands link code.');
    updatePageUi('error', 'Connect failed', 'This Connect link is incomplete. Request a new Connect link from Foveo.');
    return;
  }

  const title = document.getElementById('fvo-pair-title');
  if (title) title.textContent = 'Connecting Eyes & Hands…';
  updateLegUi('eyes', 'pending', 'Connecting…', `Pairing captures with ${bridgeUrl}`);
  updateLegUi('hands', 'pending', 'Connecting…', `Enrolling browser control on ${bridgeUrl}`);

  const [eyesOutcome, handsOutcome] = await Promise.all([
    (async (): Promise<PairResponse> => {
      try {
        const res = (await chrome.runtime.sendMessage({
          type: 'PAIR_WITH_NONCE',
          bridgeUrl,
          nonce: eyesNonce,
        })) as PairResponse | undefined;
        return res ?? { ok: false, error: 'Unable to reach the Foveo extension.' };
      } catch (err) {
        return { ok: false, error: err instanceof Error ? err.message : 'Unable to reach the Foveo extension.' };
      }
    })(),
    (async (): Promise<PairResponse> => {
      const res = await handsReply<PairResponse>({ type: 'HANDS_CONNECT', bridgeUrl, nonce: handsNonce });
      if (!res) {
        void recordDiagnostic('warn', 'pairing', 'connect.worker_stale', {
          mode: 'connect',
          host: safeHost(bridgeUrl),
        });
      }
      return res ?? { ok: false, error: RELOAD_HANDS };
    })(),
  ]);

  void recordDiagnostic(
    eyesOutcome.ok && handsOutcome.ok ? 'info' : 'warn',
    'pairing',
    'connect.complete',
    {
      mode: 'connect',
      host: safeHost(bridgeUrl),
      eyesOk: eyesOutcome.ok,
      handsOk: handsOutcome.ok,
    },
  );

  if (eyesOutcome.ok) {
    updateLegUi('eyes', 'ok', 'Connected', `Captures send to ${eyesOutcome.bridgeUrl || bridgeUrl}.`);
  } else {
    const err = eyesOutcome.error?.includes('expired')
      ? 'Eyes link expired or already used. Retry Pair Browser without resetting Hands.'
      : eyesOutcome.error || 'Could not pair Eyes with this Hub.';
    updateLegUi('eyes', 'error', 'Needs retry', err);
  }

  if (handsOutcome.ok) {
    updateLegUi('hands', 'ok', 'Connected', 'Your agent can drive tabs on this computer.');
  } else {
    updateLegUi('hands', 'error', 'Needs retry', recoveryHint(handsOutcome.error) || RELOAD_HANDS);
  }

  if (eyesOutcome.ok && handsOutcome.ok) {
    updatePageUi(
      'paired',
      'Connected.',
      'Sending captures (Eyes) and browser control (Hands) are both ready on this computer.',
      eyesOutcome.bridgeUrl || bridgeUrl,
      'Connected',
    );
    showSampleAction(bridgeUrl);
    startAutoClose();
    return;
  }

  if (eyesOutcome.ok && !handsOutcome.ok) {
    updateRetryHint('hands');
    updatePageUi(
      'partial',
      'Eyes paired; Hands needs retry',
      'Sending captures is saved and working. Retry only Hands Connect in Foveo; your Eyes pairing stays intact.',
      eyesOutcome.bridgeUrl || bridgeUrl,
      'Eyes ready',
    );
    return;
  }

  if (!eyesOutcome.ok && handsOutcome.ok) {
    updateRetryHint('eyes');
    updatePageUi(
      'partial',
      'Hands connected; Eyes needs retry',
      'Browser control is connected and working. Retry only Pair Browser in Foveo; Hands stays connected.',
      bridgeUrl,
      'Hands ready',
    );
    return;
  }

  updateRetryHint('both');
  updatePageUi(
    'error',
    'Connect failed',
    'Neither link completed. Check that Foveo is running on this computer and request a fresh Connect link.',
  );
}

void runAutoPair();
