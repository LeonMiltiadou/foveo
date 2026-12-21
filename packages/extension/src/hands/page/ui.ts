// The calm viewfinder: frosted glass Dynamic-Island pill, click-through viewport coral halo,
// coral corner brackets, 0ms action trails, inline steer note, and drag-to-place persistence.
// Lives in #foveo-root's shadow root, so every capture hides it and Hands never acts on it.

import studio from '../../shared/studio.css';
import { existingFoveoRoot, foveoRoot, showLayer } from '../../shared/foveoRoot';

export type PillAnchor = 'top-center' | 'top-left' | 'top-right' | 'bottom-center' | 'bottom-left' | 'bottom-right';
export const PILL_ANCHOR_KEY = 'foveoHandsPillAnchor';

const VALID_ANCHORS = new Set<PillAnchor>(['top-center', 'top-left', 'top-right', 'bottom-center', 'bottom-left', 'bottom-right']);

const CSS = `
${studio}
:host {
  all: initial !important;
  display: block !important;
  position: fixed !important;
  inset: 0 !important;
  z-index: 2147483647 !important;
  pointer-events: none !important;
  direction: ltr !important;
}
:host([hidden]), :host::before, :host::after { display: none !important }
:host([data-capture]), :host([data-hands-capture]) { opacity: 0 !important; visibility: hidden !important }
.fvh { position: fixed; inset: 0; pointer-events: none; color: var(--ink); font: 13px/18px var(--font-sans); -webkit-font-smoothing: antialiased }
.fvh * { box-sizing: border-box }

/* Click-through soft coral viewport halo while Hands drives this tab */
.fvh-halo {
  position: fixed; inset: 0; pointer-events: none; opacity: 0;
  box-shadow: inset 0 0 0 3px color-mix(in srgb, var(--coral) 62%, transparent),
              inset 0 0 20px color-mix(in srgb, var(--coral) 18%, transparent);
  transition: opacity .2s var(--ease);
}
.fvh-halo.is-on { opacity: 1 }

/* Coral corner brackets */
.fvh-frame {
  position: fixed; left: 0; top: 0; width: 0; height: 0; opacity: 0;
  transition: left .2s var(--ease), top .2s var(--ease), width .2s var(--ease), height .2s var(--ease), opacity .16s;
  --c: var(--coral);
}
.fvh-frame.is-on { opacity: 1 }
/* Leaving is instant, so a frame never drifts over the wrong spot as the page changes under it. */
.fvh-frame:not(.is-on) { transition: none }
.fvh-frame.is-ok { --c: var(--emerald) }
.fvh-frame i { position: absolute; width: 12px; height: 12px; border: 0 solid var(--c); transition: border-color .16s }
.fvh-frame i:nth-child(1) { left: 0; top: 0; border-left-width: 2.5px; border-top-width: 2.5px; border-top-left-radius: 4px }
.fvh-frame i:nth-child(2) { right: 0; top: 0; border-right-width: 2.5px; border-top-width: 2.5px; border-top-right-radius: 4px }
.fvh-frame i:nth-child(3) { right: 0; bottom: 0; border-right-width: 2.5px; border-bottom-width: 2.5px; border-bottom-right-radius: 4px }
.fvh-frame i:nth-child(4) { left: 0; bottom: 0; border-left-width: 2.5px; border-bottom-width: 2.5px; border-bottom-left-radius: 4px }

/* 0ms non-blocking action trails: click ripple, drag stroke fade, step chip */
.fvh-ripple {
  position: fixed; width: 28px; height: 28px; margin: -14px 0 0 -14px; border-radius: 50%;
  border: 2.5px solid var(--coral); opacity: .72; scale: .3; pointer-events: none;
  animation: fvh-ripple .44s var(--ease) forwards;
}
@keyframes fvh-ripple { to { scale: 1.45; opacity: 0 } }
.fvh-chip {
  position: fixed; transform: translate(-50%, -100%); pointer-events: none;
  padding: 2px 8px; border-radius: 999px; font: 600 11px/16px var(--font-sans);
  background: color-mix(in srgb, var(--coral) 92%, transparent); color: var(--on-accent);
  box-shadow: 0 3px 10px rgba(20,20,22,0.22); white-space: nowrap; max-width: 240px;
  overflow: hidden; text-overflow: ellipsis;
  animation: fvh-chip .68s var(--ease) forwards;
}
@keyframes fvh-chip { 0% { opacity: 0; transform: translate(-50%, -80%) scale(.94) } 18% { opacity: 1; transform: translate(-50%, -105%) scale(1) } 78% { opacity: 1 } 100% { opacity: 0; transform: translate(-50%, -125%) } }
.fvh-trail {
  position: fixed; inset: 0; width: 100vw; height: 100vh; pointer-events: none; overflow: visible;
  animation: fvh-trail .65s var(--ease) forwards;
}
@keyframes fvh-trail { 0% { opacity: .82 } 100% { opacity: 0 } }

/* Unified frosted glass Dynamic-Island pill */
.fvh-pill {
  position: fixed;
  display: flex; flex-direction: column; width: max-content; min-width: 280px;
  max-width: min(560px, calc(100vw - 24px));
  border-radius: 22px;
  background: var(--glass);
  backdrop-filter: blur(22px) saturate(1.6); -webkit-backdrop-filter: blur(22px) saturate(1.6);
  border: 1px solid var(--border-strong);
  box-shadow: inset 0 1px 0 rgba(255,255,255,0.34), var(--shadow-lg);
  pointer-events: auto; user-select: none; opacity: 0; transform: translateY(-6px);
  transition: opacity .18s var(--ease), transform .18s var(--ease), border-radius .2s var(--ease);
}
.fvh-pill[data-mode="asking"] {
  border-color: color-mix(in srgb, var(--coral) 50%, var(--border-strong));
}
.fvh-pill[data-expanded="true"], .fvh-pill[data-mode="paused"], .fvh-pill[data-mode="asking"] {
  border-radius: 18px;
}
.fvh-pill.is-on { opacity: 1; transform: none }
.fvh-pill.is-dragging { transition: none !important; cursor: grabbing !important }

/* Anchor positions */
.fvh-pill[data-anchor="top-center"] { top: 12px; left: 50%; transform: translate(-50%, -6px) }
.fvh-pill[data-anchor="top-center"].is-on { transform: translateX(-50%) }
.fvh-pill[data-anchor="top-left"] { top: 12px; left: 12px }
.fvh-pill[data-anchor="top-right"] { top: 12px; right: 12px }
.fvh-pill[data-anchor="bottom-center"] { bottom: 12px; left: 50%; transform: translate(-50%, 6px) }
.fvh-pill[data-anchor="bottom-center"].is-on { transform: translateX(-50%) }
.fvh-pill[data-anchor="bottom-left"] { bottom: 12px; left: 12px }
.fvh-pill[data-anchor="bottom-right"] { bottom: 12px; right: 12px }

.fvh-head {
  display: flex; align-items: center; gap: 9px;
  min-height: 40px; padding: 0 7px 0 12px; cursor: grab;
}
.fvh-pill.is-dragging .fvh-head { cursor: grabbing }
.fvh-main {
  display: flex; align-items: center; gap: 8px; flex: 1 1 auto; min-width: 0; cursor: pointer;
}
.fvh-mark { width: 16px; height: 16px; flex: none; display: inline-flex; align-items: center; justify-content: center; color: var(--coral) }
.fvh-mark svg { width: 16px; height: 16px; fill: none; stroke: currentColor; stroke-width: 2.4; stroke-linecap: round; stroke-linejoin: round; display: block }
.fvh-dot {
  position: relative; width: 16px; height: 16px; display: inline-flex; align-items: center; justify-content: center;
}
.fvh-dot::before {
  content: ""; position: absolute; width: 15px; height: 15px; border-radius: 50%;
  background: color-mix(in srgb, var(--coral) 24%, transparent);
  animation: fvh-pulse 1.65s ease-in-out infinite alternate;
}
.fvh-dot::after {
  content: ""; width: 8px; height: 8px; border-radius: 50%; background: var(--coral); position: relative;
}
@keyframes fvh-pulse { from { transform: scale(.72) } to { transform: scale(1.08) } }
.fvh-pill[data-mode="paused"] .fvh-mark, .fvh-pill[data-mode="stopped"] .fvh-mark { color: var(--ink) }
.fvh-pill[data-mode="handback"] .fvh-mark { color: var(--coral) }
.fvh-pill[data-mode="done"] .fvh-mark { color: var(--emerald) }

.fvh-text { min-width: 0; display: flex; align-items: baseline; gap: 6px; white-space: nowrap; overflow: hidden; flex: 1 1 auto }
.fvh-intent { flex: 0 1 auto; font-weight: 600; letter-spacing: -.01em; overflow: hidden; text-overflow: ellipsis; max-width: 230px }
.fvh-step { flex: 0 1 auto; min-width: 0; color: var(--secondary); overflow: hidden; text-overflow: ellipsis }
.fvh-chev { width: 12px; height: 12px; flex: none; color: var(--tertiary); transition: transform .18s var(--ease) }
.fvh-pill[data-expanded="true"] .fvh-chev { transform: rotate(180deg) }

.fvh-btns { display: flex; align-items: center; gap: 4px; flex: none; margin-left: 2px }
.fvh-btns button, .fvh-note-send {
  all: unset; box-sizing: border-box; height: 27px; padding: 0 10px; border-radius: 999px; cursor: pointer;
  font: 600 12px/27px var(--font-sans); color: var(--ink);
  background: color-mix(in srgb, var(--ink) 6.5%, transparent);
  transition: background-color .14s;
}
.fvh-btns button:hover, .fvh-note-send:hover { background: color-mix(in srgb, var(--ink) 12%, transparent) }
.fvh-btns button.primary, .fvh-note-send.primary {
  background: var(--coral); color: var(--on-accent);
}
.fvh-btns button.primary:hover, .fvh-note-send.primary:hover { background: var(--coral-hover) }
.fvh-note-send:disabled { opacity: .45; cursor: default }
.fvh-note-send:disabled:hover { background: var(--coral) }
.fvh-btns button:focus-visible, .fvh-note-send:focus-visible { outline: 2px solid var(--coral); outline-offset: 1px }
.fvh-btns kbd { font: 500 11px var(--mono); color: var(--tertiary); padding: 0 5px }

/* Inline steer note row (Pause & Asking/Skip) */
.fvh-note-row {
  display: flex; align-items: center; gap: 6px;
  padding: 6px 8px 8px 12px;
  border-top: 1px solid var(--border);
}
.fvh-note-input {
  all: unset; box-sizing: border-box; flex: 1 1 auto; min-width: 180px; height: 27px;
  padding: 0 9px; border-radius: 8px; font: 400 12px/27px var(--font-sans);
  color: var(--ink); background: color-mix(in srgb, var(--ink) 5%, transparent);
  border: 1px solid var(--border); user-select: text; cursor: text;
}
.fvh-note-input::placeholder { color: var(--tertiary) }
.fvh-note-input:focus { border-color: color-mix(in srgb, var(--coral) 65%, transparent); outline: none }

/* Expandable Dynamic-Island live step drawer */
.fvh-drawer {
  border-top: 1px solid var(--border);
  padding: 8px 12px 10px;
  display: flex; flex-direction: column; gap: 5px;
}
.fvh-drawer-row {
  display: flex; align-items: center; gap: 8px; font: 400 12px/17px var(--font-sans); color: var(--secondary);
}
.fvh-drawer-row[data-status="running"] { color: var(--ink); font-weight: 600 }
.fvh-drawer-dot { width: 8px; height: 8px; border-radius: 50%; flex: none; background: var(--tertiary) }
.fvh-drawer-row[data-status="running"] .fvh-drawer-dot { background: var(--coral) }
.fvh-drawer-row[data-status="ok"] .fvh-drawer-dot { background: var(--emerald) }
.fvh-drawer-row[data-status="failed"] .fvh-drawer-dot { background: var(--danger) }
.fvh-drawer-label { flex: 1 1 auto; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap }
.fvh-drawer-ms { flex: none; font: 500 11px/16px var(--mono); color: var(--tertiary) }

@media (prefers-reduced-motion: reduce) {
  .fvh-frame, .fvh-pill, .fvh-halo { transition: opacity .12s }
  .fvh-ripple, .fvh-trail { display: none }
  .fvh-dot::before { animation: none }
}
`;

const PAUSE = '<svg viewBox="0 0 16 16" aria-hidden="true"><path d="M5.5 3.5v9M10.5 3.5v9"/></svg>';
const CHECK = '<svg viewBox="0 0 16 16" aria-hidden="true"><path d="m3.5 8.5 3 3 6-7"/></svg>';
const CHEVRON = '<svg class="fvh-chev" viewBox="0 0 12 12" aria-hidden="true"><path d="M2.5 4.5 6 8l3.5-3.5" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"/></svg>';

export type PillAction = 'pause' | 'takeover' | 'stop' | 'resume' | 'allow' | 'skip' | 'dismiss' | 'steer';

export interface PillStepItem {
  i: number;
  label: string;
  status: 'running' | 'ok' | 'skipped' | 'failed';
  ms?: number;
}

export interface PillState {
  mode: 'running' | 'asking' | 'paused' | 'handback' | 'done' | 'stopped' | 'hidden';
  intent?: string;
  step?: string;
  text?: string;
  /** Which question an Allow or Skip answers; a late click on an old question never counts. */
  seq?: number;
  /** Last ~6 steps for the expandable Dynamic-Island live drawer. */
  steps?: PillStepItem[];
}

let layer: HTMLDivElement | null = null;
let halo: HTMLDivElement | null = null;
let frame: HTMLDivElement | null = null;
let pill: HTMLDivElement | null = null;
let hideTimer = 0;
let shownSeq: number | undefined;
let lastState: PillState | null = null;
let drawerOpen = false;
let noteDraft = '';
let preferredAnchor: PillAnchor = 'top-center';
let activeAnchor: PillAnchor = 'top-center';
let anchorLoaded = false;
let onAction: (action: PillAction, seq?: number, note?: string) => void = () => {};

// Drag state
let dragPointerId: number | null = null;
let dragStartX = 0;
let dragStartY = 0;
let dragOffsetX = 0;
let dragOffsetY = 0;
let dragged = false;
let suppressNextToggle = false;

export function isDraggingPill(): boolean {
  return dragPointerId !== null;
}

export function setActionHandler(handler: (action: PillAction, seq?: number, note?: string) => void): void {
  onAction = handler;
}

function loadSavedAnchor(): void {
  if (anchorLoaded) return;
  anchorLoaded = true;
  try {
    chrome.storage?.local?.get(PILL_ANCHOR_KEY, (data) => {
      const saved = data?.[PILL_ANCHOR_KEY];
      if (typeof saved === 'string' && VALID_ANCHORS.has(saved as PillAnchor)) {
        preferredAnchor = saved as PillAnchor;
        activeAnchor = preferredAnchor;
        if (pill && !pill.classList.contains('is-dragging')) {
          pill.dataset.anchor = activeAnchor;
        }
      }
    });
  } catch {
    // Storage unavailable in isolated tests.
  }
}

function saveAnchor(anchor: PillAnchor): void {
  preferredAnchor = anchor;
  activeAnchor = anchor;
  try {
    chrome.storage?.local?.set({ [PILL_ANCHOR_KEY]: anchor });
  } catch {
    // Best effort.
  }
}

export function nearestAnchor(centerX: number, centerY: number, width: number, height: number): PillAnchor {
  const top = centerY <= height / 2;
  const relX = width > 0 ? centerX / width : 0.5;
  if (relX < 1 / 3) return top ? 'top-left' : 'bottom-left';
  if (relX > 2 / 3) return top ? 'top-right' : 'bottom-right';
  return top ? 'top-center' : 'bottom-center';
}

function applyAnchor(anchor: PillAnchor): void {
  activeAnchor = anchor;
  if (!pill) return;
  pill.style.left = '';
  pill.style.top = '';
  pill.style.right = '';
  pill.style.bottom = '';
  pill.style.transform = '';
  pill.dataset.anchor = anchor;
}

/** Auto-dodge pointer steps that pass near the pill, while preserving preferredAnchor afterwards. */
export function dodgePill(points: Array<{ x: number; y: number }>): void {
  if (!pill || !pill.classList.contains('is-on') || !points.length) return;
  const rect = pill.getBoundingClientRect();
  const pad = 24;
  const hits = points.some((p) =>
    p.x >= rect.left - pad && p.x <= rect.right + pad && p.y >= rect.top - pad && p.y <= rect.bottom + pad);
  if (!hits) return;
  const opposites: Record<PillAnchor, PillAnchor[]> = {
    'top-center': ['bottom-center', 'bottom-right', 'bottom-left', 'top-right', 'top-left'],
    'bottom-center': ['top-center', 'top-right', 'top-left', 'bottom-right', 'bottom-left'],
    'top-left': ['bottom-right', 'bottom-left', 'top-right', 'bottom-center', 'top-center'],
    'top-right': ['bottom-left', 'bottom-right', 'top-left', 'bottom-center', 'top-center'],
    'bottom-left': ['top-right', 'top-left', 'bottom-right', 'top-center', 'bottom-center'],
    'bottom-right': ['top-left', 'top-right', 'bottom-left', 'top-center', 'bottom-center'],
  };
  for (const candidate of opposites[activeAnchor] ?? ['bottom-center']) {
    applyAnchor(candidate);
    const next = pill.getBoundingClientRect();
    const clear = !points.some((p) =>
      p.x >= next.left - pad && p.x <= next.right + pad && p.y >= next.top - pad && p.y <= next.bottom + pad);
    if (clear) return;
  }
}

function currentNote(): string | undefined {
  const input = pill?.querySelector<HTMLInputElement>('.fvh-note-input');
  const raw = (input ? input.value : noteDraft).trim();
  return raw ? raw.slice(0, 300) : undefined;
}

/** Collapses the open drawer (or blurs the steer input) on Escape without interrupting the run. */
export function collapseDrawerIfOpen(): boolean {
  const active = pill?.getRootNode() instanceof ShadowRoot ? (pill.getRootNode() as ShadowRoot).activeElement : null;
  if (active instanceof HTMLInputElement && active.classList.contains('fvh-note-input')) {
    active.blur();
    return true;
  }
  if (!drawerOpen) return false;
  drawerOpen = false;
  if (lastState && lastState.mode !== 'hidden') renderPill(lastState);
  return true;
}

function ensure(): HTMLDivElement {
  loadSavedAnchor();
  const { shadow } = foveoRoot();
  if (layer && layer.isConnected && layer.getRootNode() === shadow) return layer;
  const style = document.createElement('style');
  style.textContent = CSS;
  layer = document.createElement('div');
  layer.className = 'fvo-layer fvh';
  layer.setAttribute('data-foveo-hands', '');
  halo = document.createElement('div');
  halo.className = 'fvh-halo';
  halo.setAttribute('aria-hidden', 'true');
  frame = document.createElement('div');
  frame.className = 'fvh-frame';
  frame.innerHTML = '<i></i><i></i><i></i><i></i>';
  pill = document.createElement('div');
  pill.className = 'fvh-pill';
  pill.dataset.anchor = activeAnchor;
  pill.dataset.expanded = 'false';
  pill.setAttribute('role', 'status');
  pill.setAttribute('aria-live', 'polite');

  pill.addEventListener('click', (event) => {
    // Only a person's click or key press answers the pill; page script cannot click Allow or Resume.
    if (!event.isTrusted) return;
    const target = event.target as Element;
    const button = target.closest('button[data-act]');
    if (button) {
      const act = button.getAttribute('data-act') as PillAction;
      const note = act === 'steer' || act === 'skip' || act === 'stop' || act === 'resume' ? currentNote() : undefined;
      if (act === 'steer' && !note) return;
      noteDraft = '';
      onAction(act, shownSeq, note);
      return;
    }
    if (target.closest('.fvh-note-row') || target.closest('.fvh-drawer')) return;
    if (suppressNextToggle) {
      suppressNextToggle = false;
      return;
    }
    if (lastState && ['running', 'paused', 'handback', 'done', 'stopped'].includes(lastState.mode)) {
      drawerOpen = !drawerOpen;
      renderPill(lastState);
    }
  });

  pill.addEventListener('input', (event) => {
    const target = event.target as HTMLElement;
    if (target instanceof HTMLInputElement && target.classList.contains('fvh-note-input')) {
      noteDraft = target.value;
      const sendBtn = pill?.querySelector<HTMLButtonElement>('button[data-act="steer"]');
      if (sendBtn) sendBtn.disabled = !noteDraft.trim();
    }
  });

  pill.addEventListener('keydown', (event) => {
    if (!event.isTrusted) return;
    const target = event.target as HTMLElement;
    if (target instanceof HTMLInputElement && target.classList.contains('fvh-note-input')) {
      if (event.key === 'Enter' && lastState?.mode === 'paused') {
        event.preventDefault();
        const note = currentNote();
        if (note) {
          noteDraft = '';
          onAction('steer', shownSeq, note);
        }
      } else if (event.key === 'Escape') {
        event.preventDefault();
        event.stopPropagation();
        target.blur();
      }
    }
  });

  // Drag-to-place on the pill header (excluding buttons and inputs)
  pill.addEventListener('pointerdown', (event) => {
    if (!event.isTrusted || event.button !== 0 || !pill) return;
    const target = event.target as Element;
    if (target.closest('button, input, .fvh-note-row, .fvh-drawer')) return;
    const rect = pill.getBoundingClientRect();
    dragPointerId = event.pointerId;
    dragStartX = event.clientX;
    dragStartY = event.clientY;
    dragOffsetX = event.clientX - rect.left;
    dragOffsetY = event.clientY - rect.top;
    dragged = false;
    try { pill.setPointerCapture(event.pointerId); } catch {}
  });

  pill.addEventListener('pointermove', (event) => {
    if (dragPointerId !== event.pointerId || !pill) return;
    const dist = Math.hypot(event.clientX - dragStartX, event.clientY - dragStartY);
    if (!dragged && dist < 5) return;
    if (!dragged) {
      dragged = true;
      pill.classList.add('is-dragging');
      pill.style.right = 'auto';
      pill.style.bottom = 'auto';
      pill.style.transform = 'none';
    }
    const rect = pill.getBoundingClientRect();
    const x = Math.max(8, Math.min(window.innerWidth - rect.width - 8, event.clientX - dragOffsetX));
    const y = Math.max(8, Math.min(window.innerHeight - rect.height - 8, event.clientY - dragOffsetY));
    pill.style.left = `${x}px`;
    pill.style.top = `${y}px`;
  });

  const finishDrag = (event: PointerEvent) => {
    if (dragPointerId !== event.pointerId || !pill) return;
    dragPointerId = null;
    try { pill.releasePointerCapture(event.pointerId); } catch {}
    if (!dragged) return;
    dragged = false;
    suppressNextToggle = true;
    const rect = pill.getBoundingClientRect();
    pill.classList.remove('is-dragging');
    const snapped = nearestAnchor(rect.left + rect.width / 2, rect.top + rect.height / 2, window.innerWidth, window.innerHeight);
    saveAnchor(snapped);
    applyAnchor(snapped);
  };
  pill.addEventListener('pointerup', finishDrag);
  pill.addEventListener('pointercancel', finishDrag);

  layer.append(style, halo, frame, pill);
  shadow.appendChild(layer);
  return layer;
}

/** The Hands layer shows only while its pill, halo, or frame is on screen. */
function sync(): void {
  if (layer?.isConnected) {
    showLayer(layer, Boolean(
      pill?.classList.contains('is-on') || frame?.classList.contains('is-on') || halo?.classList.contains('is-on'),
    ));
  }
}

/** Hide or show Foveo's own UI (pill, brackets, viewport coral halo, trails) for a capture. */
export function setCapture(on: boolean): void {
  // Its own marker: Pin Mode's capture and activation use data-capture and never release this one.
  const host = existingFoveoRoot();
  if (!host) return;
  if (on) {
    host.setAttribute('data-hands-capture', '');
    if (halo) halo.style.display = 'none';
  } else {
    host.removeAttribute('data-hands-capture');
    if (halo) halo.style.display = '';
  }
}

export function bracket(el: Element | null, tone: 'act' | 'ok' = 'act'): void {
  if (!el) {
    frame?.classList.remove('is-on');
    sync();
    return;
  }
  ensure();
  const r = el.getBoundingClientRect();
  const pad = 4;
  Object.assign(frame!.style, {
    left: `${r.left - pad}px`, top: `${r.top - pad}px`,
    width: `${Math.max(r.width + pad * 2, 18)}px`, height: `${Math.max(r.height + pad * 2, 18)}px`,
  });
  frame!.classList.toggle('is-ok', tone === 'ok');
  // From hidden, appear in place (fade only); between targets, glide.
  if (!frame!.classList.contains('is-on')) frame!.getBoundingClientRect();
  frame!.classList.add('is-on');
  sync();
}

export function ripple(x: number, y: number, label?: string): void {
  const root = ensure();
  const dot = document.createElement('div');
  dot.className = 'fvh-ripple';
  dot.style.left = `${x}px`;
  dot.style.top = `${y}px`;
  root.appendChild(dot);
  setTimeout(() => dot.remove(), 500);
  if (label) stepChip(x, y, label);
}

export function stepChip(x: number, y: number, label: string): void {
  if (!label) return;
  const root = ensure();
  const chip = document.createElement('div');
  chip.className = 'fvh-chip';
  chip.textContent = label.slice(0, 48);
  chip.style.left = `${Math.max(70, Math.min(window.innerWidth - 70, x))}px`;
  chip.style.top = `${Math.max(30, y - 10)}px`;
  root.appendChild(chip);
  setTimeout(() => chip.remove(), 720);
}

export function dragTrail(points: Array<{ x: number; y: number }>, label?: string): void {
  if (points.length < 2) return;
  const root = ensure();
  const ns = 'http://www.w3.org/2000/svg';
  const svg = document.createElementNS(ns, 'svg');
  svg.setAttribute('class', 'fvh-trail');
  svg.setAttribute('aria-hidden', 'true');
  const poly = document.createElementNS(ns, 'polyline');
  poly.setAttribute('fill', 'none');
  poly.setAttribute('stroke', 'var(--coral)');
  poly.setAttribute('stroke-width', '3');
  poly.setAttribute('stroke-linecap', 'round');
  poly.setAttribute('stroke-linejoin', 'round');
  poly.setAttribute('points', points.map((p) => `${Math.round(p.x)},${Math.round(p.y)}`).join(' '));
  svg.appendChild(poly);
  root.appendChild(svg);
  setTimeout(() => svg.remove(), 700);
  const end = points[points.length - 1];
  if (label && end) stepChip(end.x, end.y, label);
}

const esc = (text: string) => text.replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]!));

const formatMs = (ms?: number) => (ms === undefined ? '' : ms < 1000 ? `${ms}ms` : `${(ms / 1000).toFixed(1)}s`);

function renderPill(state: PillState): void {
  const p = pill!;
  const prevInput = p.querySelector<HTMLInputElement>('.fvh-note-input');
  const hadFocus = Boolean(prevInput) && p.getRootNode() instanceof ShadowRoot && (p.getRootNode() as ShadowRoot).activeElement === prevInput;
  const selStart = prevInput?.selectionStart ?? null;
  const selEnd = prevInput?.selectionEnd ?? null;

  p.dataset.mode = state.mode;
  p.dataset.expanded = drawerOpen ? 'true' : 'false';
  if (!p.classList.contains('is-dragging')) p.dataset.anchor = activeAnchor;
  shownSeq = state.seq;

  const mark = state.mode === 'done'
    ? `<span class="fvh-mark">${CHECK}</span>`
    : state.mode === 'paused' || state.mode === 'stopped'
      ? `<span class="fvh-mark">${PAUSE}</span>`
      : '<span class="fvh-mark"><span class="fvh-dot" aria-hidden="true"></span></span>';
  const intent = state.intent ? `<span class="fvh-intent">${esc(state.intent)}</span>` : '';
  const step = state.step || state.text ? `<span class="fvh-step">${esc(state.step ?? state.text ?? '')}</span>` : '';
  const hasSteps = Boolean(state.steps?.length);
  const chev = hasSteps && state.mode !== 'asking' ? CHEVRON : '';

  let buttons = '';
  if (state.mode === 'running') {
    buttons = '<button data-act="pause" type="button">Pause</button><button data-act="takeover" type="button">Take over</button><kbd title="Press Esc twice to stop">Esc×2 Stop</kbd>';
  } else if (state.mode === 'asking') {
    buttons = '<button data-act="allow" class="primary" type="button">Allow</button><button data-act="skip" type="button">Skip</button><button data-act="stop" type="button">Stop</button>';
  } else if (state.mode === 'paused') {
    buttons = '<button data-act="resume" class="primary" type="button">Resume</button><button data-act="stop" type="button">Stop</button>';
  } else if (state.mode === 'handback') {
    buttons = '<button data-act="dismiss" class="primary" type="button">OK</button>';
  }

  let noteRow = '';
  if (state.mode === 'paused') {
    noteRow = `<div class="fvh-note-row"><input class="fvh-note-input" type="text" maxlength="300" placeholder="Tell agent what to do instead…" value="${esc(noteDraft)}" aria-label="Tell agent what to do instead" /><button data-act="steer" class="fvh-note-send primary" type="button"${noteDraft.trim() ? '' : ' disabled'}>Send</button></div>`;
  } else if (state.mode === 'asking') {
    noteRow = `<div class="fvh-note-row"><input class="fvh-note-input" type="text" maxlength="300" placeholder="Optional note for agent on Skip or Stop…" value="${esc(noteDraft)}" aria-label="Optional note for agent on Skip or Stop" /></div>`;
  }

  let drawer = '';
  if (drawerOpen && state.mode !== 'asking') {
    const items = (state.steps ?? []).slice(-6);
    const rows = items.length
      ? items.map((item) => `<div class="fvh-drawer-row" data-status="${esc(item.status)}"><span class="fvh-drawer-dot" aria-hidden="true"></span><span class="fvh-drawer-label">${esc(item.label)}</span>${item.ms !== undefined ? `<span class="fvh-drawer-ms">${esc(formatMs(item.ms))}</span>` : ''}</div>`).join('')
      : '<div class="fvh-drawer-row"><span class="fvh-drawer-label">No steps recorded yet.</span></div>';
    drawer = `<div class="fvh-drawer" role="region" aria-label="Recent steps">${rows}</div>`;
  }

  p.innerHTML = `<div class="fvh-head"><div class="fvh-main">${mark}<span class="fvh-text">${intent}${step}</span>${chev}</div>${buttons ? `<span class="fvh-btns">${buttons}</span>` : ''}</div>${noteRow}${drawer}`;

  if (hadFocus) {
    const nextInput = p.querySelector<HTMLInputElement>('.fvh-note-input');
    if (nextInput) {
      nextInput.focus();
      if (selStart !== null && selEnd !== null) {
        try { nextInput.setSelectionRange(selStart, selEnd); } catch {}
      }
    }
  }
}

export function setPill(state: PillState): void {
  clearTimeout(hideTimer);
  const modeChanged = lastState?.mode !== state.mode || lastState?.seq !== state.seq;
  if (modeChanged && state.mode !== 'paused' && state.mode !== 'asking') {
    noteDraft = '';
  }
  if (state.mode === 'hidden') {
    lastState = state;
    drawerOpen = false;
    noteDraft = '';
    pill?.classList.remove('is-on');
    frame?.classList.remove('is-on');
    halo?.classList.remove('is-on');
    sync();
    return;
  }
  ensure();
  if (state.mode === 'running' && activeAnchor !== preferredAnchor && !pill!.classList.contains('is-dragging')) {
    applyAnchor(preferredAnchor);
  }
  lastState = state;
  renderPill(state);
  pill!.classList.add('is-on');
  const activeHalo = state.mode === 'running' || state.mode === 'asking';
  halo?.classList.toggle('is-on', activeHalo);
  if (!activeHalo) frame?.classList.remove('is-on');
  if (state.mode === 'done' || state.mode === 'stopped') {
    hideTimer = window.setTimeout(() => {
      drawerOpen = false;
      pill?.classList.remove('is-on');
      frame?.classList.remove('is-on');
      halo?.classList.remove('is-on');
      sync();
    }, state.mode === 'done' ? 2600 : 4200);
  }
  sync();
}

export function pillMode(): string | undefined {
  return pill?.classList.contains('is-on') ? pill.dataset.mode : undefined;
}
