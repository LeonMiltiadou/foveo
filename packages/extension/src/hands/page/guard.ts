// The stop gate's eyes in the page: any real (trusted) pointer travel, click, wheel or key hands
// control back to the person at once. Every Esc is reported; the service worker counts two within
// 500 ms across all frames of the running plan as Stop. Also relays page dialogs.

import { insideFoveo } from '../../shared/foveoRoot';
import { collapseDrawerIfOpen, isDraggingPill } from './ui';

export type GuardMessage =
  | { type: 'human'; kind: 'pointer' | 'click' | 'wheel' | 'key' | 'touch' }
  | { type: 'esc' }
  | { type: 'dialog'; kind: string; message: string }
  | { type: 'pill'; action: string; seq?: number; note?: string };

let port: chrome.runtime.Port | null = null;
/** The service worker answered on this port, so input reported here reaches it. */
let ready = false;
let onReady: Array<() => void> = [];
let armed = false;
/** Bumped on every human input; a step compares it before and after acting. */
export let humanSeq = 0;
/** When the person last touched this frame (or the worker interrupted it), on the shared system clock. */
export let lastHumanAt = 0;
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
  ready = false;
  try {
    const opened = chrome.runtime.connect({ name: 'foveo-hands' });
    port = opened;
    opened.onMessage.addListener((message: { type?: string }) => {
      if (message?.type !== 'ready' || port !== opened) return;
      ready = true;
      for (const wake of onReady.splice(0)) wake();
    });
    opened.onDisconnect.addListener(() => {
      if (port !== opened) return;
      port = null;
      ready = false;
    });
  } catch {
    port = null;
  }
}

/** Resolves true once the service worker has confirmed this frame's port (up to a second). */
function confirmed(): Promise<boolean> {
  if (ready) return Promise.resolve(true);
  return new Promise((resolve) => {
    const wake = () => {
      clearTimeout(timer);
      resolve(true);
    };
    const timer = setTimeout(() => {
      onReady = onReady.filter((w) => w !== wake);
      resolve(ready);
    }, 1000);
    onReady.push(wake);
  });
}

/** The service worker stopped the plan: any step still running here ends at its next check. */
export function interruptNow(): void {
  humanSeq += 1;
  lastHumanAt = Date.now();
}

function human(kind: 'pointer' | 'click' | 'wheel' | 'key' | 'touch'): void {
  humanSeq += 1;
  lastHumanAt = Date.now();
  send({ type: 'human', kind });
}

const onMove = (event: MouseEvent) => {
  if (!event.isTrusted || !watchPointer) return;
  if (isDraggingPill() || insideFoveo(event.composedPath()[0] as Node)) return;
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
  if (isDraggingPill() || insideFoveo(event.composedPath()[0] as Node)) return;
  human(event.type === 'wheel' ? 'wheel' : event.type === 'touchstart' ? 'touch' : 'click');
};

const onKey = (event: KeyboardEvent) => {
  if (!event.isTrusted) return;
  if (event.key === 'Escape') {
    if (event.repeat) return;
    if (collapseDrawerIfOpen()) return;
    humanSeq += 1;
    lastHumanAt = Date.now();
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

/**
 * While a plan runs: listen for the person, and hold a port so the service worker stays awake.
 * Arming counts only once the worker has confirmed the port: without it, the person's input could
 * stop a step here but never pause the plan.
 */
export async function arm(on: boolean): Promise<boolean> {
  setArmed(on);
  return on ? confirmed() : true;
}

function setArmed(on: boolean): void {
  if (on === armed) {
    // A restarted service worker closed the port: open it again so input still reaches it.
    if (on && !port) connect();
    return;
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
    ready = false;
  }
}

/** Pointer travel only counts while the plan is running; while asking or paused the person may move freely. */
export function watchPointerMoves(on: boolean): void {
  watchPointer = on;
  // A fresh baseline: travel while paused or asking never counts toward the next window.
  travel = 0;
  lastX = NaN;
  lastY = NaN;
}

export const isArmed = () => armed;
