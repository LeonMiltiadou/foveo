// The calm viewfinder: coral corner brackets on the target and one floating pill. Foveo tokens only.
// Lives in #foveo-root's shadow root, so every capture hides it and Hands never acts on it.

import studio from '../../shared/studio.css';
import { existingFoveoRoot, foveoRoot, showLayer } from '../../shared/foveoRoot';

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
:host([data-capture]), :host([data-hands-capture]) { opacity: 0 !important }
.fvh { position: fixed; inset: 0; pointer-events: none; color: var(--ink); font: 13px/18px var(--font-sans); -webkit-font-smoothing: antialiased }
.fvh * { box-sizing: border-box }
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
.fvh-ripple {
  position: fixed; width: 28px; height: 28px; margin: -14px 0 0 -14px; border-radius: 50%;
  border: 2px solid var(--coral); opacity: .55; scale: .3; animation: fvh-ripple .42s var(--ease) forwards;
}
@keyframes fvh-ripple { to { scale: 1.25; opacity: 0 } }
.fvh-pill {
  position: fixed; top: 12px; left: 0; right: 0; margin: 0 auto; width: max-content;
  display: flex; align-items: center; gap: 10px; max-width: min(720px, calc(100vw - 24px));
  height: 40px; padding: 0 6px 0 12px; border-radius: 999px;
  background: var(--glass); backdrop-filter: blur(18px) saturate(1.4); -webkit-backdrop-filter: blur(18px) saturate(1.4);
  border: 1px solid var(--border); box-shadow: var(--shadow);
  pointer-events: auto; user-select: none; opacity: 0; transform: translateY(-6px);
  transition: opacity .18s var(--ease), transform .18s var(--ease);
}
.fvh-pill.is-on { opacity: 1; transform: none }
.fvh-mark { width: 16px; height: 16px; flex: none; color: var(--coral) }
.fvh-mark svg { width: 16px; height: 16px; fill: none; stroke: currentColor; stroke-width: 2.4; stroke-linecap: round; stroke-linejoin: round; display: block }
.fvh-pill[data-mode="paused"] .fvh-mark, .fvh-pill[data-mode="stopped"] .fvh-mark { color: var(--ink) }
.fvh-pill[data-mode="done"] .fvh-mark { color: var(--emerald) }
.fvh-text { min-width: 0; display: flex; align-items: baseline; gap: 6px; white-space: nowrap; overflow: hidden }
.fvh-intent { flex: 0 1 auto; font-weight: 600; letter-spacing: -.01em; overflow: hidden; text-overflow: ellipsis; max-width: 300px }
.fvh-step { flex: 0 1 auto; min-width: 0; color: var(--secondary); overflow: hidden; text-overflow: ellipsis }
.fvh-btns { display: flex; align-items: center; gap: 4px; flex: none; margin-left: 2px }
.fvh-btns button {
  all: unset; box-sizing: border-box; height: 28px; padding: 0 10px; border-radius: 999px; cursor: pointer;
  font: 500 12.5px/28px var(--font-sans); color: var(--ink); background: color-mix(in srgb, var(--ink) 5.5%, transparent);
  transition: background-color .14s;
}
.fvh-btns button:hover { background: color-mix(in srgb, var(--ink) 10%, transparent) }
.fvh-btns button.ink { background: var(--ink); color: var(--on-ink) }
.fvh-btns button.ink:hover { background: color-mix(in srgb, var(--ink) 84%, var(--surface)) }
.fvh-btns button:focus-visible { outline: 2px solid var(--coral); outline-offset: 1px }
.fvh-btns kbd { font: 500 11px var(--mono); color: var(--tertiary); padding: 0 6px }
@media (prefers-reduced-motion: reduce) {
  .fvh-frame, .fvh-pill { transition: opacity .12s }
  .fvh-ripple { display: none }
}
`;

const BRACKETS = '<svg viewBox="0 0 16 16" aria-hidden="true"><path d="M2 6V3.5Q2 2 3.5 2H6M10 2h2.5Q14 2 14 3.5V6M14 10v2.5q0 1.5-1.5 1.5H10M6 14H3.5Q2 14 2 12.5V10"/></svg>';
const PAUSE = '<svg viewBox="0 0 16 16" aria-hidden="true"><path d="M5.5 3.5v9M10.5 3.5v9"/></svg>';
const CHECK = '<svg viewBox="0 0 16 16" aria-hidden="true"><path d="m3.5 8.5 3 3 6-7"/></svg>';

export type PillAction = 'pause' | 'takeover' | 'stop' | 'resume' | 'allow' | 'skip' | 'dismiss';

export interface PillState {
  mode: 'running' | 'asking' | 'paused' | 'handback' | 'done' | 'stopped' | 'hidden';
  intent?: string;
  step?: string;
  text?: string;
  /** Which question an Allow or Skip answers; a late click on an old question never counts. */
  seq?: number;
}

let layer: HTMLDivElement | null = null;
let frame: HTMLDivElement | null = null;
let pill: HTMLDivElement | null = null;
let hideTimer = 0;
let shownSeq: number | undefined;
let onAction: (action: PillAction, seq?: number) => void = () => {};

export function setActionHandler(handler: (action: PillAction, seq?: number) => void): void {
  onAction = handler;
}

function ensure(): HTMLDivElement {
  const { shadow } = foveoRoot();
  if (layer && layer.isConnected && layer.getRootNode() === shadow) return layer;
  const style = document.createElement('style');
  style.textContent = CSS;
  layer = document.createElement('div');
  layer.className = 'fvo-layer fvh';
  layer.setAttribute('data-foveo-hands', '');
  frame = document.createElement('div');
  frame.className = 'fvh-frame';
  frame.innerHTML = '<i></i><i></i><i></i><i></i>';
  pill = document.createElement('div');
  pill.className = 'fvh-pill';
  pill.setAttribute('role', 'status');
  pill.setAttribute('aria-live', 'polite');
  pill.addEventListener('click', (event) => {
    // Only a person's click or key press answers the pill; page script cannot click Allow or Resume.
    if (!event.isTrusted) return;
    const button = (event.target as Element).closest('button[data-act]');
    if (button) onAction(button.getAttribute('data-act') as PillAction, shownSeq);
  });
  layer.append(style, frame, pill);
  shadow.appendChild(layer);
  return layer;
}

/** The Hands layer shows only while its pill or frame is on screen. */
function sync(): void {
  if (layer?.isConnected) showLayer(layer, Boolean(pill?.classList.contains('is-on') || frame?.classList.contains('is-on')));
}

/** Hide or show Foveo's own UI for a capture. */
export function setCapture(on: boolean): void {
  // Its own marker: Pin Mode's capture and activation use data-capture and never release this one.
  const host = existingFoveoRoot();
  if (!host) return;
  if (on) host.setAttribute('data-hands-capture', '');
  else host.removeAttribute('data-hands-capture');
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

export function ripple(x: number, y: number): void {
  const root = ensure();
  const dot = document.createElement('div');
  dot.className = 'fvh-ripple';
  dot.style.left = `${x}px`;
  dot.style.top = `${y}px`;
  root.appendChild(dot);
  setTimeout(() => dot.remove(), 500);
}

const esc = (text: string) => text.replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]!));

export function setPill(state: PillState): void {
  clearTimeout(hideTimer);
  if (state.mode === 'hidden') {
    pill?.classList.remove('is-on');
    frame?.classList.remove('is-on');
    sync();
    return;
  }
  ensure();
  const p = pill!;
  p.dataset.mode = state.mode;
  shownSeq = state.seq;
  const mark = state.mode === 'done' ? CHECK : state.mode === 'paused' ? PAUSE : BRACKETS;
  const intent = state.intent ? `<span class="fvh-intent">${esc(state.intent)}</span>` : '';
  const step = state.step || state.text ? `<span class="fvh-step">${esc(state.step ?? state.text ?? '')}</span>` : '';
  let buttons = '';
  if (state.mode === 'running') {
    buttons = '<button data-act="pause" type="button">Pause</button><button data-act="takeover" type="button">Take over</button><kbd title="Press Esc twice to stop">Esc×2 Stop</kbd>';
  } else if (state.mode === 'asking') {
    buttons = '<button data-act="allow" class="ink" type="button">Allow</button><button data-act="skip" type="button">Skip</button><button data-act="stop" type="button">Stop</button>';
  } else if (state.mode === 'paused') {
    buttons = '<button data-act="resume" class="ink" type="button">Resume</button><button data-act="stop" type="button">Stop</button>';
  } else if (state.mode === 'handback') {
    buttons = '<button data-act="dismiss" class="ink" type="button">OK</button>';
  }
  p.innerHTML = `<span class="fvh-mark">${mark}</span><span class="fvh-text">${intent}${step}</span>${buttons ? `<span class="fvh-btns">${buttons}</span>` : ''}`;
  p.classList.add('is-on');
  if (state.mode !== 'running' && state.mode !== 'asking') frame?.classList.remove('is-on');
  if (state.mode === 'done' || state.mode === 'stopped') {
    hideTimer = window.setTimeout(() => {
      pill?.classList.remove('is-on');
      frame?.classList.remove('is-on');
      sync();
    }, state.mode === 'done' ? 2600 : 4200);
  }
  sync();
}

export function pillMode(): string | undefined {
  return pill?.classList.contains('is-on') ? pill.dataset.mode : undefined;
}
