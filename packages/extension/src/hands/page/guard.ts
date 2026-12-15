// The stop gate's eyes in the page: any real (trusted) pointer travel, click, wheel or key hands
// control back to the person at once. Every Esc is reported; the service worker counts two within
// 500 ms across all frames of the running plan as Stop. Also relays page dialogs.

import { insideFoveo } from '../../shared/foveoRoot';

export type GuardMessage =
  | { type: 'human'; kind: 'pointer' | 'click' | 'wheel' | 'key' | 'touch' }
  | { type: 'esc' }
  | { type: 'dialog'; kind: string; message: string }
  | { type: 'pill'; action: string; seq?: number };

let port: chrome.runtime.Port | null = null;
let armed = false;
/** Bumped on every human input; a step compares it before and after acting. */
export let humanSeq = 0;
let watchPointer = true;
let travel = 0;
let lastX = NaN;
let lastY = NaN;

function send(message: GuardMessage): void {
  try {
    port?.postMessage(message);
  } catch {
    port = null;
  }
}

export function post(message: GuardMessage): void {
  if (!port) connect();
  send(message);
}

function connect(): void {
  try {
    port = chrome.runtime.connect({ name: 'foveo-hands' });
    port.onDisconnect.addListener(() => {
      port = null;
    });
  } catch {
    port = null;
  }
}

/** The service worker stopped the plan: any step still running here ends at its next check. */
export function interruptNow(): void {
  humanSeq += 1;
}

function human(kind: 'pointer' | 'click' | 'wheel' | 'key' | 'touch'): void {
  humanSeq += 1;
  send({ type: 'human', kind });
}

const onMove = (event: MouseEvent) => {
  if (!event.isTrusted || !watchPointer) return;
  if (insideFoveo(event.composedPath()[0] as Node)) return;
  // Synthetic moves after a scroll keep the same screen point and report no movement.
  const moved = Math.abs(event.movementX) + Math.abs(event.movementY);
  const jump = Number.isNaN(lastX) ? 0 : Math.abs(event.screenX - lastX) + Math.abs(event.screenY - lastY);
  lastX = event.screenX;
  lastY = event.screenY;
  travel += Math.max(moved, jump);
  if (travel > 4) {
    travel = 0;
    human('pointer');
  }
};

const onPress = (event: Event) => {
  if (!event.isTrusted) return;
  if (insideFoveo(event.composedPath()[0] as Node)) return;
  human(event.type === 'wheel' ? 'wheel' : event.type === 'touchstart' ? 'touch' : 'click');
};

const onKey = (event: KeyboardEvent) => {
  if (!event.isTrusted) return;
  if (event.key === 'Escape') {
    if (event.repeat) return;
    humanSeq += 1;
    send({ type: 'esc' });
    return;
  }
  if (insideFoveo(event.composedPath()[0] as Node)) return;
  human('key');
};

const DIALOG_KINDS = new Set(['alert', 'confirm', 'prompt']);

const onDialog = (event: Event) => {
  let detail: unknown;
  try {
    detail = JSON.parse(String((event as CustomEvent).detail));
  } catch {
    return; // Not from the dialog wrapper.
  }
  if (!detail || typeof detail !== 'object') return;
  const { kind, message } = detail as { kind?: unknown; message?: unknown };
  if (typeof kind !== 'string' || !DIALOG_KINDS.has(kind)) return;
  send({ type: 'dialog', kind, message: typeof message === 'string' ? message.slice(0, 200) : '' });
};

/** While a plan runs: listen for the person, and hold a port so the service worker stays awake. */
export function arm(on: boolean): boolean {
  if (on === armed) {
    // A restarted service worker closed the port: open it again so input still reaches it.
    if (on && !port) connect();
    return armed;
  }
  armed = on;
  const opts = { capture: true, passive: true } as const;
  if (on) {
    connect();
    travel = 0;
    lastX = NaN;
    lastY = NaN;
    window.addEventListener('mousemove', onMove, opts);
    window.addEventListener('mousedown', onPress, opts);
    window.addEventListener('wheel', onPress, opts);
    window.addEventListener('touchstart', onPress, opts);
    window.addEventListener('keydown', onKey, opts);
    document.addEventListener('foveo-hands-dialog', onDialog, true);
  } else {
    window.removeEventListener('mousemove', onMove, opts);
    window.removeEventListener('mousedown', onPress, opts);
    window.removeEventListener('wheel', onPress, opts);
    window.removeEventListener('touchstart', onPress, opts);
    window.removeEventListener('keydown', onKey, opts);
    document.removeEventListener('foveo-hands-dialog', onDialog, true);
    try {
      port?.disconnect();
    } catch {
      // Already gone.
    }
    port = null;
  }
  return armed;
}

/** Pointer travel only counts while the plan is running; while asking or paused the person may move freely. */
export function watchPointerMoves(on: boolean): void {
  watchPointer = on;
  travel = 0;
}

export const isArmed = () => armed;
