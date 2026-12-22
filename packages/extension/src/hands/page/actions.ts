// The closed grammar: fifteen packaged operations. No selectors, no script, no clipboard.
// Every action waits for the page to settle (mutations quiet, layout done) instead of sleeping.

import type { Evidence, Expect, Near, Point, PointTarget, Space, Step, Target } from '../generated';
import { normalizeText, regexOf, textMatches, withinOf } from '../match';
import { checkedOf, composedParent, deepActive, fingerprint, formStateOf, isDisabled, isFoveo, isModal, isSecure, isVisible, nameOf, openModals, roleOf, walk } from './dom';
import { humanSeq, interruptNow, lastHumanAt } from './guard';
import { describe, register, refText, resolveTarget, valuePreview, type Resolved } from './refs';
import { bracket, dodgePill, dragTrail, ripple, stepChip } from './ui';

/** Local identity only. The worker keeps this within one document and plan. */
interface EditorIdentity { ref: string; fingerprint: string }

export interface ActArgs {
  expectedEditor?: EditorIdentity;
  background: boolean;
  receiver?: string;
  budget?: number;
  selectionId?: string;
  step: Step;
  viewport?: { width: number; height: number };
  image?: { href: string; sx: number; sy: number };
  /** The resolved target as a local ref (gN:eM), when the step has one. */
  ref?: string;
  /** The target's identity when it was resolved (and approved, for a step that asked first). */
  fingerprint?: string;
  /** Exposed form-state hash captured before approval; checked synchronously at dispatch. */
  formState?: string;
  /** Pointer-target snapshot captured before approval; checked synchronously at dispatch. */
  pointerSnapshot?: string[];
  pace: 'calm' | 'fast';
  /** When the worker made its last checks before sending this step. Input here since then means do not start. */
  since?: number;
}

export interface ActOut {
  status: 'ok' | 'failed' | 'unknown' | 'not_run';
  effect?: 'confirmed' | 'unverified' | 'noop';
  /** What Foveo read that confirms the step, only with effect confirmed and only when one of these is true. */
  evidence?: Evidence;
  /** Supplied only after reading the complete intended value from this editor. */
  editor?: EditorIdentity;
  /** Why the plan should stop after this step. */
  stop?: string;
  /** Short plain detail for context. */
  detail?: string;
  /** The step reached the page (an event was dispatched or a value changed). */
  acted: boolean;
  /** A URL change after this step is expected (links, submit controls, expect.url). */
  navigates?: boolean;
  /** Human input arrived while this step ran. */
  interrupted?: boolean;
  candidates?: string[];
  near?: Near[];
}

const SUBMIT_TYPES = new Set(['submit', 'image']);

function willNavigate(el: Element | undefined, step: Step): boolean {
  if ('expect' in step && step.expect?.url) return true;
  if (!el) return false;
  for (let n: Element | null = el; n; n = n.parentElement) {
    if (n instanceof HTMLAnchorElement && n.href) return true;
  }
  if (el instanceof HTMLButtonElement && el.form && (el.type || 'submit') === 'submit') return true;
  if (el instanceof HTMLInputElement && el.form && SUBMIT_TYPES.has(el.type)) return true;
  return false;
}

/**
 * True when pressing this control opens something a later step may need: a menu or popup it owns, a
 * collapsed section, another page by link, or a form submit. A preview counts such a step as an opener.
 */
export function opensOf(el: Element): boolean {
  const popup = el.getAttribute('aria-haspopup');
  if (popup && popup !== 'false') return true;
  if (el.getAttribute('aria-expanded') === 'false') return true;
  return willNavigate(el, { do: 'press', target: { ref: '' } });
}

const sleep = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

// Chrome can batch hidden timers seconds apart. Keep the same pace using the worker's clock.
async function delay(ms: number, background: boolean, signal?: AbortSignal): Promise<void> {
  if (!background && !document.hidden) return sleep(ms);
  const running = await chrome.runtime.sendMessage({ type: 'HANDS_DELAY', ms }).catch(() => false);
  if (!signal?.aborted && running !== true) interruptNow();
}

// A tab can become hidden between frames. Don't leave a suspended callback holding the step open.
function visibleFrames(): Promise<void> {
  return new Promise(resolve => {
    const finish = () => {
      cancelAnimationFrame(frame);
      document.removeEventListener('visibilitychange', finish);
      resolve();
    };
    let frame = requestAnimationFrame(() => { frame = requestAnimationFrame(finish); });
    document.addEventListener('visibilitychange', finish);
  });
}

// The identity lives only in this isolated document. Replacing an identical
// field (or the document itself) invalidates an outstanding quiet approval.
const receivers = new WeakMap<Element, string>();
export function quietReceiver(step: Step, el?: Element): string | undefined {
  if (step.do === 'assert' || step.do === 'wait') el = document.documentElement;
  else {
    if (document.hasFocus() || !el?.isConnected || isDisabled(el) || isSecure(el) || isFoveo(el)) return;
    if (step.do === 'fill' || step.do === 'type') {
      if (!(el instanceof HTMLTextAreaElement || el instanceof HTMLInputElement &&
          ['text', 'search', 'tel', 'url', 'email'].includes(el.type)) || !canEdit(el)) return;
    } else if (step.do === 'select') {
      if (!(el instanceof HTMLSelectElement)) return;
      const option = optionMatch(el, step.option);
      if (!option || option === 'ambiguous' || isDisabled(option)) return;
    } else if (step.do === 'toggle' || step.do === 'press') {
      if (!(el instanceof HTMLInputElement && ['radio', 'checkbox'].includes(el.type))) return;
    } else return;
  }
  if (!receivers.has(el)) receivers.set(el, crypto.getRandomValues(new Uint32Array(4)).join('-'));
  return receivers.get(el);
}

// Declared output (`aria-controls`), adjacent `<output>`, or a single semantic
// `<output>` / `role="status"` in the control's form/main/root scope.
// Never promote an arbitrary DOM mutation (like a ticking clock or counter).
function outputFor(el?: Element): Element | undefined {
  if (!el) return;
  const root = el.getRootNode();
  const id = el.getAttribute('aria-controls');
  if (id && (root instanceof Document || root instanceof ShadowRoot)) {
    const matches = root.querySelectorAll('#' + CSS.escape(id));
    if (matches.length === 1 && !isSecure(matches[0])) return matches[0];
    return;
  }
  const adjacent = el.nextElementSibling;
  if (adjacent instanceof HTMLOutputElement && !isSecure(adjacent)) return adjacent;
  if (el instanceof HTMLInputElement && (el.type === 'radio' || el.type === 'checkbox')) return;
  const scopes: Array<ParentNode | null> = [
    el.closest('form'),
    el.closest('main, [role="main"], dialog, [role="dialog"]'),
    root instanceof Document || root instanceof ShadowRoot ? root : null,
  ];
  for (const scope of scopes) {
    if (!scope) continue;
    const candidates = [...scope.querySelectorAll('output, [role="status"]')].filter((n) => !isFoveo(n) && !isSecure(n));
    if (candidates.length === 1) return candidates[0];
    if (candidates.length > 1) return;
  }
}

class Watch {
  readonly active = deepActive();
  last = performance.now();
  readonly modals = openModals();
  readonly output: Element | undefined;
  private baseline?: string;
  private sawBusy = false;
  private busy(text: string): boolean {
    return this.output?.getAttribute('aria-busy') === 'true' || /(?:…|\.\.\.|\b(?:saving|loading|pending)\b)/i.test(text);
  }
  private expanded?: string | null;
  private readonly controller = new AbortController();
  private readonly observer = new MutationObserver(() => {
    const status = this.output;
    if (status?.isConnected && outputFor(this.el) === status && !isSecure(status)) {
      const text = status.textContent?.slice(0, 512).trim() ?? '';
      if (text !== this.baseline && this.busy(text)) this.sawBusy = true;
    }
    this.signal();
  });
  private wake?: () => void;
  private readonly signal = () => { this.last = performance.now(); this.wake?.(); };
  readonly started = performance.now();

  constructor(private readonly background: boolean, private readonly expires: number, private readonly el?: Element) {
    this.output = outputFor(el);
    const signal = this.controller.signal;
    for (const node of [el, this.output]) {
      if (!node) continue;
      this.observer.observe(node, { subtree: true, childList: true, attributes: true, characterData: true });
      for (const type of ['input', 'change', 'scroll']) node.addEventListener(type, this.signal, { signal });
    }
    window.addEventListener('pagehide', this.signal, { signal });
    // scrollIntoView can move several nested owners without changing the target.
    document.addEventListener('scroll', this.signal, { signal });
    for (let owner = el && composedParent(el); owner; owner = composedParent(owner)) {
      owner.addEventListener('scroll', this.signal, { signal });
    }
    this.baseline = this.output?.textContent?.slice(0, 512).trim();
    this.expanded = el?.getAttribute('aria-expanded');
  }

  async reconcile(seq: number, ready: () => boolean, long = false): Promise<void> {
    const deadline = Math.min(this.expires, this.started + (long || this.output || this.el?.hasAttribute('aria-haspopup') ? 1500 : 300));
    while (seq === humanSeq && !ready() && !this.newModal()) {
      const remaining = deadline - performance.now();
      if (remaining <= 0) break;
      await new Promise<void>(resolve => {
        this.wake = resolve;
        void delay(Math.min(remaining, 40), this.background, this.controller.signal).then(resolve);
      });
      this.wake = undefined;
    }
  }

  /** Scroll handlers can keep moving a view without mutating the DOM. */
  async settle(pace: 'calm' | 'fast', position?: () => string): Promise<boolean> {
    const quiet = pace === 'fast' ? 60 : 140;
    const cap = Math.min(this.expires - performance.now(), pace === 'fast' ? 900 : 1500);
    const seq = humanSeq;
    const start = performance.now();
    let stationarySince = start;
    let lastPosition = position?.();
    // Hidden tabs need the same quiet window and final readback, but may never paint.
    if (!this.background && !document.hidden) await visibleFrames();
    for (;;) {
      if (humanSeq !== seq) return false;
      const now = performance.now();
      const current = position?.();
      if (current !== lastPosition) {
        lastPosition = current;
        stationarySince = now;
      }
      if (now - this.last >= quiet && now - stationarySince >= quiet) return true;
      if (now - start >= cap) return now - stationarySince >= quiet;
      const remaining = Math.min(cap - (now - start), quiet - (now - Math.max(this.last, stationarySince)));
      await delay(position ? Math.min(25, remaining) : remaining, this.background);
    }
  }

  stop(): void {
    this.controller.abort();
    this.observer.disconnect();
  }

  newModal(): Element | undefined {
    for (const el of openModals()) if (!this.modals.has(el)) return el;
    return undefined;
  }

  evidence(before: { checked?: boolean | null; value?: string }): Evidence | undefined {
    const el = this.el;
    if (this.newModal()) return 'sheet_opened';
    if (!el) return;
    if (!el.isConnected || [...this.modals].some(m => m.contains(el) && !openModals().has(m))) return 'element_gone';
    const checked = checkedOf(el);
    if (checked != null && before.checked != null && checked !== before.checked) return 'checked_changed';
    if (before.value !== undefined && editable(el) && !isSecure(el) && currentValue(el) !== before.value) return 'value_changed';
    if (this.expanded != null && el.hasAttribute('aria-expanded') && el.getAttribute('aria-expanded') !== this.expanded) return 'receiver_changed';
    if (this.output?.isConnected && outputFor(el) === this.output && !isSecure(this.output)) {
      const text = this.output.textContent?.slice(0, 512).trim();
      if (text && (text !== this.baseline || this.sawBusy) && !this.busy(text)
          && !/\b(?:error|failed|failure)\b/i.test(text)) return 'receiver_changed';
    }
  }
}

function center(el: Element): { x: number; y: number } {
  const r = el.getBoundingClientRect();
  return { x: Math.round(r.left + r.width / 2), y: Math.round(r.top + r.height / 2) };
}

function inView(el: Element): void {
  const r = el.getBoundingClientRect();
  if (r.bottom < 0 || r.top > innerHeight || r.right < 0 || r.left > innerWidth) {
    (el as HTMLElement).scrollIntoView?.({ block: 'center', inline: 'nearest', behavior: 'instant' as ScrollBehavior });
  }
}

function pointerSequence(el: Element, types: string[]): void {
  const { x, y } = center(el);
  const base = { bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, view: window, button: 0 };
  for (const type of types) {
    if (type.startsWith('pointer')) {
      el.dispatchEvent(new PointerEvent(type, { ...base, pointerId: 1, pointerType: 'mouse', isPrimary: true, buttons: type === 'pointerdown' ? 1 : 0 }));
    } else {
      el.dispatchEvent(new MouseEvent(type, { ...base, detail: type === 'click' || type.startsWith('mouse') ? 1 : 0, buttons: type === 'mousedown' ? 1 : 0 }));
    }
  }
}

/** The element under a viewport point, through open shadow roots. Never Foveo's own UI. */
function elementAt(x: number, y: number): Element | undefined {
  let el = document.elementFromPoint(x, y) ?? undefined;
  for (let inner = el?.shadowRoot?.elementFromPoint(x, y); inner && inner !== el; inner = inner.shadowRoot?.elementFromPoint(x, y)) el = inner;
  return el && !isFoveo(el) ? el : undefined;
}

/**
 * A point in the step's space as viewport (CSS pixel) coordinates. normalized: 0 to 1 across the viewport;
 * window: CSS pixels from its top-left. A point outside the viewport is refused, never clamped elsewhere.
 */
function toViewport(value: PointTarget, space: Space): { x: number; y: number; el?: Element } | 'out_of_bounds' | 'not_found' | 'not_supported' {
  const w = innerWidth;
  const h = innerHeight;
  if (Array.isArray(value) || ('x' in value && 'y' in value)) {
    // The service worker turns image pixels into tab points before a step reaches the page.
    if (space === 'image') return 'not_supported';
    const [x, y] = Array.isArray(value) ? value : [(value as { x: number }).x, (value as { y: number }).y];
    if (!(x >= 0 && y >= 0) || (space === 'window' ? x > w || y > h : x > 1 || y > 1)) return 'out_of_bounds';
    const px = space === 'window' ? x : x * w;
    const py = space === 'window' ? y : y * h;
    return { x: Math.min(px, w - 1), y: Math.min(py, h - 1) };
  }
  const found = resolveTarget(value as Target);
  if (!found.ok) return 'not_found';
  const { x, y } = center(found.el);
  return x >= 0 && y >= 0 && x < w && y < h ? { x, y, el: found.el } : 'out_of_bounds';
}

/** True when what shows at a point is that element (or inside it), not something laid over it. */
function shows(at: { x: number; y: number; el?: Element }): boolean {
  const hit = elementAt(at.x, at.y);
  if (!hit) return false;
  if (!at.el) return true;
  for (let n: Element | null = hit; n; n = composedParent(n)) if (n === at.el) return true;
  return false;
}

const CONTROL_ROLES = new Set(['button', 'link', 'menuitem', 'menuitemcheckbox', 'menuitemradio', 'tab', 'option', 'switch', 'checkbox', 'radio']);

/**
 * The controls a pointer gesture would press or release on (a right click too: a page can act on its
 * pointerdown or contextmenu), so the service worker can classify them as it does a ref: send, delete and
 * pay still ask first.
 */
export function controlsAt(step: Step): Array<ReturnType<typeof inspect>> {
  if (step.do !== 'click_at' && step.do !== 'drag' && step.do !== 'stroke') return [];
  const space = step.space ?? 'normalized';
  const ends: PointTarget[] = step.do === 'click_at' ? [[step.x, step.y]] : step.do === 'drag' ? [step.from, step.to] : [step.points[0], step.points[step.points.length - 1]];
  const out: Array<ReturnType<typeof inspect>> = [];
  for (const end of ends) {
    const at = toViewport(end, space);
    if (typeof at === 'string') continue;
    let control = at.el ?? elementAt(at.x, at.y);
    for (let n: Element | null = control ?? null; n; n = composedParent(n)) {
      if (CONTROL_ROLES.has(roleOf(n)) || (n instanceof HTMLInputElement && SUBMIT_TYPES.has(n.type))) {
        control = n;
        break;
      }
    }
    if (control) out.push(inspect(control));
  }
  return out;
}

/** Synthetic pointer events don't move Chromium's native range thumb. Let the input itself
 * clamp and snap values to its step. Only the slider under the original press can change. */
function rangeGesture(el: Element | undefined) {
  if (!(el instanceof HTMLInputElement) || el.type !== 'range' || isDisabled(el) || isSecure(el)) return;
  const initial = el.value;
  let last = initial;
  const active = () => el.isConnected && el.type === 'range' && !isDisabled(el) && !isSecure(el) && el.value === last;
  return {
    move(x: number, y: number) {
      if (!active() || elementAt(x, y) !== el) return;
      const rect = el.getBoundingClientRect();
      const style = getComputedStyle(el);
      const vertical = style.writingMode.startsWith('vertical');
      const rawFraction = vertical ? (y - rect.top) / rect.height : (x - rect.left) / rect.width;
      const fraction = Math.min(1, Math.max(0, rawFraction));
      const min = Number(el.min) || 0;
      const max = el.max === '' ? 100 : Number(el.max);
      const value = min + (max - min) * (style.direction === 'rtl' ? 1 - fraction : fraction);
      if (!Number.isFinite(value) || max <= min) return;
      el.valueAsNumber = value;
      if (el.value === last) return;
      last = el.value;
      el.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
    },
    commit() {
      if (last !== initial && active()) el.dispatchEvent(new Event('change', { bubbles: true }));
    },
  };
}

function pointerAt(type: string, x: number, y: number, button: number, buttons: number, detail = 1): boolean {
  const el = elementAt(x, y) ?? document.documentElement;
  const base = { bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, view: window, button, buttons };
  if (type.startsWith('pointer')) return el.dispatchEvent(new PointerEvent(type, { ...base, pointerId: 1, pointerType: 'mouse', isPrimary: true }));
  return el.dispatchEvent(new MouseEvent(type, { ...base, detail }));
}

/** `count` positions spread evenly along the line through the points (by length), first and last included. */
function along(points: Array<{ x: number; y: number }>, count: number): Array<{ x: number; y: number }> {
  const lengths = points.slice(1).map((p, i) => Math.hypot(p.x - points[i].x, p.y - points[i].y));
  const total = lengths.reduce((a, b) => a + b, 0);
  const n = Math.max(count, points.length, 2);
  if (!total) return Array.from({ length: n }, () => points[0]);
  const out: Array<{ x: number; y: number }> = [];
  let segment = 0;
  let walked = 0;
  for (let i = 0; i < n; i += 1) {
    const distance = (total * i) / (n - 1);
    while (segment < lengths.length - 1 && walked + lengths[segment] < distance) walked += lengths[segment++];
    const a = points[segment];
    const b = points[segment + 1];
    const f = lengths[segment] ? Math.min(1, Math.max(0, (distance - walked) / lengths[segment])) : 1;
    out.push({ x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f });
  }
  out[n - 1] = points[points.length - 1];
  return out;
}

/**
 * Press, move through the path, release. Human input stops it at once, and a press already sent is
 * always released at the last point reached.
 */
async function pressAlong(path: Array<{ x: number; y: number }>, durationMs: number, seq: number, drift: () => 'window_resized' | 'target_changed' | undefined): Promise<'done' | 'interrupted' | 'window_resized' | 'target_changed'> {
  const wait = Math.min(16, Math.max(8, durationMs / path.length));
  let last = path[0];
  pointerAt('pointermove', last.x, last.y, 0, 0);
  pointerAt('mousemove', last.x, last.y, 0, 0);
  const moved = drift();
  if (moved) return moved;
  const slider = rangeGesture(elementAt(last.x, last.y));
  const down = pointerAt('pointerdown', last.x, last.y, 0, 1);
  const moveSlider = pointerAt('mousedown', last.x, last.y, 0, 1) && down && slider;

  try {
    for (const point of path.slice(1)) {
      await sleep(wait);
      const change = drift();
      if (change) return change;
      if (humanSeq !== seq) return 'interrupted';
      pointerAt('pointermove', point.x, point.y, 0, 1);
      pointerAt('mousemove', point.x, point.y, 0, 1);
      if (moveSlider && humanSeq === seq) moveSlider.move(point.x, point.y);
      last = point;
    }
    return 'done';
  } finally {
    pointerAt('pointerup', last.x, last.y, 0, 0);
    pointerAt('mouseup', last.x, last.y, 0, 0);
    if (moveSlider && humanSeq === seq) moveSlider.commit();
  }
}

function press(el: Element): void {
  const { x, y } = center(el);
  const label = nameOf(el, 40);
  ripple(x, y, label ? `Click “${label}”` : 'Click');
  pointerSequence(el, ['pointerover', 'pointerenter', 'mouseover', 'mouseenter', 'pointermove', 'mousemove', 'pointerdown', 'mousedown']);
  if (el instanceof HTMLElement && el.tabIndex >= 0 && deepActive() !== el) el.focus({ preventScroll: true });
  pointerSequence(el, ['pointerup', 'mouseup', 'click']);
}

function editable(el: Element): el is HTMLInputElement | HTMLTextAreaElement | HTMLElement {
  return el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement || (el as HTMLElement).isContentEditable;
}

function currentValue(el: Element): string {
  if (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement || el instanceof HTMLSelectElement) return el.value;
  return (el as HTMLElement).innerText ?? el.textContent ?? '';
}

// Only the isolated page keeps the original text. Never send it to the worker or the event log.
interface FieldSelection {
  id: string;
  field: HTMLInputElement | HTMLTextAreaElement;
  value: string;
  start: number;
  end: number;
  identity: string;
}

let selection: FieldSelection | undefined;

function selectionHeld({ field, start, end, value, identity }: FieldSelection): boolean {
  return deepActive() === field && !isSecure(field) && fingerprint(field) === identity
    && field.selectionStart === start && field.selectionEnd === end && field.value === value;
}

export function clearSelection(): void {
  selection = undefined;
}

/** Insert text like a person typing: execCommand fires real beforeinput/input events and keeps undo. */
function insertText(el: Element, text: string, mode: 'fill' | 'append' | 'selection'): void {
  if (mode === 'fill') {
    if (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement) el.select();
    else {
      const range = document.createRange();
      range.selectNodeContents(el);
      const sel = (el.getRootNode() as Document | ShadowRoot & { getSelection?: () => Selection }).getSelection?.() ?? getSelection();
      sel?.removeAllRanges();
      sel?.addRange(range);
    }
  } else if (mode === 'append' && (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement)) {
    try {
      const end = el.value.length;
      el.setSelectionRange(end, end);
    } catch {
      // Some input types have no selection.
    }
  }
  // A page can handle the edit and restore the old value. Never replay the write.
  if (deepActive() !== el || !canEdit(el)) return;
  if (text) document.execCommand('insertText', false, text);
  else document.execCommand('delete', false);
}

function canEdit(el: Element): boolean {
  return el.isConnected && editable(el) && !isSecure(el) && !isDisabled(el) && el.getAttribute('aria-readonly') !== 'true'
    && !((el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement) && el.readOnly);
}

// The same value must qualify both when notifying the page and on final readback.
// A formatter needs an explicit exact result in this editor, never a partial match
// or a check against a different field.
function matchesEdit(target: HTMLElement, expected: string, initial: string, date: boolean, check?: Expect): boolean {
  const value = currentValue(target);
  if (value === expected) return true;
  if (date || initial === value || !check?.value || check.match === 'regex' || value !== check.value) return false;
  if (!check.target) return true;
  const named = resolveTarget(check.target);
  return named.ok && named.el === target;
}

const KEY_CODES: Record<string, string> = { Enter: 'Enter', Tab: 'Tab', Escape: 'Escape', Backspace: 'Backspace', Delete: 'Delete', Space: 'Space', ' ': 'Space' };

function focusables(): HTMLElement[] {
  const out: HTMLElement[] = [];
  for (const el of walk(document)) {
    if (!(el instanceof HTMLElement) || el.tabIndex < 0 || isDisabled(el)) continue;
    if (!isVisible(el) || isFoveo(el)) continue;
    out.push(el);
  }
  return out;
}

function pressKey(target: Element, combo: string): void {
  const parts = combo.split('+');
  const name = parts.pop()!;
  const mods = new Set(parts);
  const letter = /^[A-Za-z]$/.test(name);
  if (letter && !mods.size && name === name.toUpperCase()) mods.add('Shift');
  const key = name === 'Space' ? ' ' : !letter ? name : mods.has('Shift') ? name.toUpperCase() : name.toLowerCase();
  const init = {
    key, code: KEY_CODES[name] ?? (name.length === 1 ? (/\d/.test(name) ? `Digit${name}` : `Key${name.toUpperCase()}`) : name),
    bubbles: true, cancelable: true, composed: true,
    ctrlKey: mods.has('Control'), altKey: mods.has('Alt'), shiftKey: mods.has('Shift'), metaKey: mods.has('Meta'),
  };
  const down = new KeyboardEvent('keydown', init);
  const allowed = target.dispatchEvent(down);
  if (allowed && key.length === 1 && !init.ctrlKey && !init.metaKey) target.dispatchEvent(new KeyboardEvent('keypress', init));
  // Default actions a scripted key does not get by itself.
  if (allowed) {
    if ((init.ctrlKey || init.metaKey) && !init.altKey && !init.shiftKey && name.toLowerCase() === 'a' && (target instanceof HTMLInputElement || target instanceof HTMLTextAreaElement)) {
      target.select();
    } else if (name === 'Enter') {
      if (target instanceof HTMLInputElement && target.form && !['button', 'checkbox', 'radio'].includes(target.type)) target.form.requestSubmit();
      else if (target instanceof HTMLButtonElement || target instanceof HTMLAnchorElement || ['button', 'link'].includes(roleOf(target))) (target as HTMLElement).click();
      else if (target instanceof HTMLTextAreaElement || (target as HTMLElement).isContentEditable) document.execCommand('insertLineBreak');
    } else if (name === 'Space' && (target instanceof HTMLButtonElement || ['checkbox', 'radio', 'switch', 'button'].includes(roleOf(target)))) {
      (target as HTMLElement).click();
    } else if (name === 'Tab') {
      const list = focusables();
      const index = list.indexOf(target as HTMLElement);
      const next = list[(index + (init.shiftKey ? -1 : 1) + list.length) % list.length];
      next?.focus();
    } else if ((name === 'Backspace' || name === 'Delete') && editable(target)) {
      document.execCommand(name === 'Backspace' ? 'delete' : 'forwardDelete');
    } else if (key.length === 1 && !init.ctrlKey && !init.metaKey && !init.altKey && editable(target)) {
      document.execCommand('insertText', false, init.shiftKey ? key.toUpperCase() : key);
    }
  }
  target.dispatchEvent(new KeyboardEvent('keyup', init));
}

function optionMatch(select: HTMLSelectElement, want: string): HTMLOptionElement | 'ambiguous' | undefined {
  const opts = Array.from(select.options);
  const lower = want.trim().toLowerCase();
  const exact = opts.filter((o) => o.text.trim().toLowerCase() === lower || o.value.toLowerCase() === lower);
  if (exact.length === 1) return exact[0];
  if (exact.length > 1) return 'ambiguous';
  const partial = opts.filter((o) => o.text.toLowerCase().includes(lower));
  if (partial.length === 1) return partial[0];
  return partial.length ? 'ambiguous' : undefined;
}

/** The control's value as the check reads it: the field's own value, else its text. */
function valueText(el: Element): string {
  return currentValue(el);
}

/** A url check: the address equals it (exact), matches it (regex), holds the number (number), or contains it. */
function urlMatches(href: string, want: string, mode: Expect['match']): boolean {
  if (mode === 'exact') return href === want;
  if (mode === 'regex' || mode === 'number') return textMatches(safeDecode(href), want, mode);
  return href === want || href.includes(want);
}

/** An address as a person reads it (4%2C857 is 4,857); one that does not decode stays as it is. */
function safeDecode(href: string): string {
  try {
    return decodeURIComponent(href);
  } catch {
    return href;
  }
}

/** Present means one visible match. Ambiguity or a broken scope is never taken as present or gone. */
function presence(target: Target): 'present' | 'gone' | 'unsure' {
  // A pattern that is refused or does not compile matches nothing, so it proves nothing gone.
  if ('match' in target && target.match === 'regex') {
    const pattern = 'name' in target ? target.name : 'value' in target ? target.value : 'text' in target ? target.text : '';
    if (!regexOf(pattern)) return 'unsure';
  }
  const found = resolveTarget(target);
  if (found.ok) return isVisible(found.el) ? 'present' : 'gone';
  // A search cut short proves nothing either way.
  if (found.error === 'not_found') return found.detail === 'incomplete' ? 'unsure' : 'gone';
  // Only a ref whose element has left the page is gone. A changed or unknown ref, or a lost scope, says nothing.
  if (found.error === 'stale_ref' && 'ref' in target && found.detail === 'gone') return 'gone';
  return 'unsure';
}

/** Text the person can see: hidden subtrees are skipped, open shadow roots and slots included. */
function renderedText(limit: number): string {
  let out = (document.body?.innerText ?? '').slice(0, limit);
  for (const el of walk(document)) {
    if (out.length >= limit) break;
    if (!el.shadowRoot && !(el.getRootNode() instanceof ShadowRoot)) continue;
    if (!isVisible(el)) continue;
    for (const node of el.childNodes) if (node.nodeType === Node.TEXT_NODE) out += ` ${node.textContent ?? ''}`;
  }
  return out;
}

export function checkExpect(expect: Expect | undefined, el?: Element): string | undefined {
  if (!expect) return undefined;
  // A match or a time limit alone holds nothing: a check must name something to check.
  if (!expect.visible && !expect.gone && expect.text === undefined && expect.url === undefined && expect.value === undefined) {
    return 'the check names nothing to check (visible, gone, text, url or value)';
  }
  if (expect.visible) {
    const state = presence(expect.visible);
    if (state !== 'present') {
      const found = resolveTarget(expect.visible);
      return `expected visible: ${found.ok ? 'hidden' : found.error}`;
    }
  }
  if (expect.gone) {
    const state = presence(expect.gone);
    if (state === 'present') return 'expected gone: still there';
    if (state === 'unsure') return 'expected gone: Foveo cannot tell (the ref changed, the target is ambiguous, or the page is too large to search)';
  }
  if (expect.text && !textMatches(renderedText(100_000), expect.text, expect.match ?? 'contains')) {
    return 'expected text not found';
  }
  if (expect.url && !urlMatches(location.href, expect.url, expect.match)) return 'expected url not reached';
  if (expect.value !== undefined) {
    if (expect.target) {
      const found = resolveTarget(expect.target);
      if (!found.ok) return `expected value: ${found.error}`;
      el = found.el;
    }
    if (!el) return 'expected value: no target';
    if (isSecure(el)) return 'expected value: secure field';
    const value = valueText(el);
    if (!textMatches(value, expect.value, expect.match ?? 'contains')) {
      return el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement
        ? `expected value differs, actual ${valuePreview(value)}` : 'expected value differs';
    }
  }
  return undefined;
}

/**
 * The check, read every 100 ms until it holds or within_ms runs out. A url check also waits for the page to
 * finish loading. Human input stops the wait at once, with the check as it stands then.
 */
export async function pollExpect(expect: Expect | undefined, el?: Element, seq = humanSeq, started = performance.now(), expires = Infinity): Promise<string | undefined> {
  if (!expect) return undefined;
  const deadline = Math.min(expires, started + withinOf(expect));
  for (;;) {
    let failed = checkExpect(expect, el);
    if (!failed && expect.url && document.readyState !== 'complete') failed = 'expected url: the page is still loading';
    if (!failed || performance.now() >= deadline || humanSeq !== seq) return failed;
    await delay(Math.min(100, Math.max(0, deadline - performance.now())), document.hidden);
  }
}

/** Where `text` sits in a field's value, case aside, as UTF-16 offsets: its occurrence-th place. */
function findInValue(value: string, text: string, occurrence: number): { start: number; length: number } | undefined {
  // The text as written: offsets must point into the value itself.
  const hay = value.toLowerCase();
  const want = text.toLowerCase();
  if (hay.length !== value.length || want.length !== text.length) return undefined;
  let seen = 0;
  for (let at = hay.indexOf(want); at >= 0; at = hay.indexOf(want, at + 1)) if ((seen += 1) === occurrence) return { start: at, length: text.length };
  return undefined;
}

async function waitFor(check: () => boolean, ms: number, seq: number): Promise<'ok' | 'timeout' | 'interrupted'> {
  const deadline = performance.now() + ms;
  while (performance.now() < deadline) {
    if (humanSeq !== seq) return 'interrupted';
    if (check()) return 'ok';
    await sleep(60);
  }
  if (humanSeq !== seq) return 'interrupted';
  return check() ? 'ok' : 'timeout';
}

function lookup(ref: string | undefined): Resolved | undefined {
  if (!ref) return undefined;
  return resolveTarget({ ref });
}

const TOGGLE_ROLES = new Set(['checkbox', 'radio', 'switch', 'menuitemcheckbox', 'menuitemradio']);

/** Run one step on an already resolved target. Bounded: the service worker never waits on more. */
export async function act(args: ActArgs): Promise<ActOut> {
  const { step, pace } = args;
  const expires = performance.now() + (args.budget ?? Infinity);
  const pictureMoved = () => args.image &&
    (args.image.href !== location.href || args.image.sx !== scrollX || args.image.sy !== scrollY);
  if (pictureMoved()) return { status: 'failed', stop: 'target_changed', detail: 'The page moved since the picture. Look again.', acted: false };
  const resized = () => !args.viewport || innerWidth !== args.viewport.width || innerHeight !== args.viewport.height;
  const seq = humanSeq;
  // The person touched this frame after the worker's last check: their input wins, even if the worker missed it.
  if (args.since !== undefined && lastHumanAt >= args.since) return { status: 'not_run', acted: false, interrupted: true };
  const resolved = lookup(args.ref);
  if (resolved && !resolved.ok) return { status: 'failed', stop: resolved.error, acted: false, candidates: resolved.candidates, near: resolved.near };
  const el = resolved?.ok ? resolved.el : undefined;
  if (el && isFoveo(el)) return { status: 'not_run', stop: 'foveo_ui', acted: false };
  // The control must still be the one that was resolved (and approved): same role, name, kind, and approved form state.
  const changed = () => Boolean(
    el && (
      !el.isConnected ||
      (args.fingerprint && fingerprint(el) !== args.fingerprint) ||
      (args.formState !== undefined && formStateOf(el) !== args.formState)
    ),
  );
  const pointerChanged = () => {
    if (!args.pointerSnapshot) return false;
    const after = controlsAt(step).map((c) => `${c.fingerprint}|${c.formState}`);
    return after.length !== args.pointerSnapshot.length || after.some((v, idx) => v !== args.pointerSnapshot![idx]);
  };
  if (changed() || pointerChanged()) return { status: 'not_run', stop: args.formState !== undefined || args.pointerSnapshot ? 'target_changed' : 'stale_ref', detail: 'The control or form changed before Foveo acted.', acted: false };

  if (args.receiver && quietReceiver(step, el) !== args.receiver) {
    return { status: 'not_run', stop: 'background_unavailable', acted: false };
  }
  if (el && !args.receiver) {
    if (step.do !== 'scroll' || step.by) inView(el);
    bracket(el);
    if (pace === 'calm') await delay(140, args.background);
    if (humanSeq !== seq) return { status: 'not_run', acted: false, interrupted: true };
    if (changed()) return { status: 'not_run', stop: 'stale_ref', detail: 'The control changed before Foveo acted.', acted: false };
  }
  if (args.expectedEditor) {
    const last = lookup(args.expectedEditor.ref);
    if (!last?.ok || last.el !== deepActive() || !canEdit(last.el) || fingerprint(last.el) !== args.expectedEditor.fingerprint) {
      return { status: 'failed', stop: 'focus_elsewhere', acted: false };
    }
  }
  const followsSelection = step.do !== 'select_text' && args.selectionId;
  const selected = followsSelection ? selection : undefined;
  if (followsSelection && (!selected || selected.id !== args.selectionId || (el && selected.field !== el)
      || !selectionHeld(selected) || !canEdit(selected.field))) {
    return { status: 'failed', stop: 'focus_elsewhere', acted: false, detail: 'The selection changed. Select the text again.' };
  }
  clearSelection();
  const focused = step.do === 'key' && !el ? deepActive() : null;
  const control = el ?? (focused && editable(focused) ? focused : undefined);
  const watch = new Watch(args.background, expires, control);
  let expectHeld = false;
  // What the step's own control said before it acted, so a change there can be named as evidence.
  const before: { checked?: boolean | null; value?: string } = control
    ? { checked: checkedOf(control), value: isSecure(control) ? undefined : currentValue(control) } : {};
  let hit: Element | undefined;
  let acted = false;
  let effect: ActOut['effect'] = 'unverified';
  let evidence: Evidence | undefined;
  let edit: { target: HTMLElement; initial: string; expected: string; date: boolean; identity: string } | undefined;
  let scroll: { scroller: Element; start: number } | undefined;
  let scrollPosition: (() => string) | undefined;
  let settledPosition: string | undefined;
  let changeValue: string | undefined;
  let stopObservingChange: (() => void) | undefined;
  let stop: string | undefined;
  let detail: string | undefined;
  let choiceStillSelected: (() => boolean) | undefined;
  let customChoice: (() => 'changed' | 'unchanged' | undefined) | undefined;
  // Both fill and select must choose the same enabled option, even if a focus
  // handler rebuilds the list. Two options can share a value, so verify identity.
  const choose = (select: HTMLSelectElement, label: string): ActOut | undefined => {
    const option = optionMatch(select, label);
    if (!option || option === 'ambiguous') {
      return { status: 'failed', stop: option ? 'ambiguous_target' : 'not_found', detail: 'Options: ' +
        Array.from(select.options).slice(0, 12).map(o => o.text.trim()).join(', '), acted: false };
    }
    if (isDisabled(select) || isDisabled(option)) return { status: 'failed', stop: 'disabled', acted: false };
    if (select.selectedIndex === option.index) {
      effect = 'confirmed';
      detail = 'already selected';
      return;
    }
    const value = option.value;
    const text = option.text;
    const sameOption = () => select.isConnected && optionMatch(select, label) === option && option.value === value && option.text === text;
    if (!args.receiver) select.focus({ preventScroll: true });
    if (humanSeq !== seq) return { status: 'not_run', acted: false, interrupted: true };
    if (isDisabled(select) || isDisabled(option)) return { status: 'failed', stop: 'disabled', acted: false };
    if ((!args.receiver && deepActive() !== select) || changed() || !sameOption()) {
      return { status: 'failed', stop: 'target_changed', acted: false };
    }
    choiceStillSelected = () => sameOption() && select.options[select.selectedIndex] === option;
    select.selectedIndex = option.index;
    acted = true;
    select.dispatchEvent(new Event('input', { bubbles: true }));
    if (humanSeq !== seq) return { status: 'unknown', acted, interrupted: true };
    if (!choiceStillSelected()) return { status: 'failed', stop: 'target_changed', acted };
    select.dispatchEvent(new Event('change', { bubbles: true }));
    if (!choiceStillSelected()) return { status: 'failed', stop: 'target_changed', acted };
    effect = 'confirmed';
    evidence = 'value_changed';
  };
  try {
    if (performance.now() >= expires) return { status: 'not_run', stop: 'timeout', acted: false };
    expectHeld = (step.do === 'press' || step.do === 'key') && !!step.expect && !checkExpect(step.expect, control);
    if (humanSeq !== seq || changed() || pointerChanged() || (args.receiver && quietReceiver(step, el) !== args.receiver)) {
      return { status: 'not_run', stop: 'target_changed', acted: false };
    }
    switch (step.do) {
      case 'press': {
        if (!el) return { status: 'failed', stop: 'not_found', acted: false };
        if (isDisabled(el)) {
          return { status: 'failed', stop: 'disabled', detail: 'The control is disabled.', acted: false };
        }
        if (args.receiver && el instanceof HTMLInputElement) el.click();
        else press(el);
        acted = true;
        break;
      }
      case 'fill':
      case 'type': {
        const target = el ?? deepActive();
        if (target && !el) before.value = isSecure(target) ? undefined : currentValue(target);
        if (target && isDisabled(target)) return { status: 'failed', stop: 'disabled', acted: false };
        if (!target || !editable(target)) {
          if (target instanceof HTMLSelectElement && step.do === 'fill') {
            const failure = choose(target, step.text);
            if (failure) return failure;
            break;
          }
          return { status: 'failed', stop: 'not_editable', detail: 'That target does not take text.', acted: false };
        }
        if (isSecure(target)) return { status: 'not_run', stop: 'secure_field', acted: false };
        if (!canEdit(target)) return { status: 'failed', stop: 'not_editable', acted: false };
        if (!el) bracket(target);
        const range = target instanceof HTMLInputElement && target.type === 'range';
        if (range) {
          if (step.do !== 'fill') return { status: 'failed', stop: 'not_supported', detail: 'Use fill with a numeric value for sliders.', acted: false };
          const numeric = Number(step.text);
          const min = target.min === '' ? 0 : Number(target.min);
          const max = target.max === '' ? 100 : Number(target.max);
          if (!Number.isFinite(numeric) || !Number.isFinite(min) || !Number.isFinite(max) || numeric < min || numeric > max) {
            return { status: 'failed', stop: 'not_supported', detail: 'Check the slider range and numeric value.', acted: false };
          }
          const initial = target.value;
          target.valueAsNumber = numeric;
          const expectedValue = target.value;
          if (expectedValue === initial) {
            effect = 'confirmed';
            break;
          }
          acted = true;
          target.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
          target.dispatchEvent(new Event('change', { bubbles: true }));
          await watch.settle(pace);
          if (!target.isConnected || target.value !== expectedValue) {
            return { status: 'failed', stop: 'fill_unverified', acted: true, detail: 'The slider did not keep the requested value.' };
          }
          effect = 'confirmed';
          evidence = 'value_changed';
          break;
        }
        const date = target instanceof HTMLInputElement && ['date', 'month', 'week', 'time', 'datetime-local'].includes(target.type);
        const initial = currentValue(target);
        const replace = selected && selected.start !== selected.end;
        let expected = step.do === 'fill' ? step.text : replace
          ? initial.slice(0, selected.start) + step.text + initial.slice(selected.end)
          : initial + step.text;
        if (date) {
          // Invalid fragments clear a live date. Validate before focusing or changing it.
          const probe = document.createElement('input');
          probe.type = target.type;
          probe.value = step.text;
          if (step.do !== 'fill' || (step.text && !probe.value)) {
            return { status: 'failed', stop: 'fill_unverified', acted: false,
              detail: 'Nothing was typed. Fill the whole date or time in the field’s standard format, or use its picker.' };
          }
          expected = probe.value;
        }
        const identity = fingerprint(target);
        const ready = () => canEdit(target) && fingerprint(target) === identity &&
          (args.receiver ? quietReceiver(step, target) === args.receiver : deepActive() === target);
        if (!args.receiver && deepActive() !== target) target.focus({ preventScroll: true });
        // Even a no-op fill binds the next untargeted key to this editor.
        if (humanSeq !== seq) return { status: 'not_run', acted: false, interrupted: true };
        if (!ready() || currentValue(target) !== initial) return { status: 'failed', stop: 'focus_elsewhere', acted: false };
        edit = { target, initial, expected, date, identity };
        if (step.do === 'fill' && initial === expected) break;
        if (!args.background && !document.hidden) {
          const pt = center(target);
          const fieldName = nameOf(target, 32);
          stepChip(pt.x, pt.y, fieldName ? `${step.do === 'fill' ? 'Fill' : 'Type'} “${fieldName}”` : step.do === 'fill' ? 'Fill' : 'Type');
        }
        const field = target instanceof HTMLInputElement || target instanceof HTMLTextAreaElement;
        if (field) {
          // Some formatters dispatch change themselves. Never notify the page twice.
          const observe = () => { if (canEdit(target)) changeValue = target.value; };
          target.addEventListener('change', observe, true);
          stopObservingChange = () => target.removeEventListener('change', observe, true);
        }
        if (args.receiver && field) {
          const prototype = target instanceof HTMLInputElement ? HTMLInputElement.prototype : HTMLTextAreaElement.prototype;
          Object.getOwnPropertyDescriptor(prototype, 'value')!.set!.call(target, expected);
          acted = true;
          target.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
        } else if (date) {
          if (initial !== expected) {
            target.value = expected;
            acted = true;
            target.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
          }
        } else if (step.do === 'fill' || replace) {
          // Replace in one edit so later chunks cannot land after the unselected suffix.
          insertText(target, step.text, replace ? 'selection' : 'fill');
          acted = true;
        } else {
          // Recheck the same editor before every chunk, even after a page input handler.
          const chars = Array.from(step.text);
          for (let i = 0; i < chars.length; i += 20) {
            if (humanSeq !== seq) return { status: 'unknown', acted, interrupted: true };
            if (!ready()) return { status: 'failed', stop: 'focus_elsewhere', acted };
            insertText(target, chars.slice(i, i + 20).join(''), 'append');
            acted = true;
            if (pace === 'calm' && chars.length > 20) await delay(16, args.background);
          }
        }
        // Let a deferred formatter finish before a change handler sees the raw text.
        if (field && !date && step.expect?.value && step.expect.value !== expected) await watch.settle(pace);
        // Chromium commits native text edits on blur. Sending change here as well can save twice.
        // Assigned dates and values rewritten by a formatter still need their explicit commit.
        if (acted && field && changeValue === undefined && humanSeq === seq && ready() && !watch.newModal()
            && (args.receiver || date || target.value !== expected) && matchesEdit(target, expected, initial, date, step.expect)) {
          target.dispatchEvent(new Event('change', { bubbles: true }));
        }
        break;
      }
      case 'key': {
        const target = el ?? deepActive() ?? document.body;
        if (isDisabled(target)) return { status: 'failed', stop: 'disabled', acted: false };
        if (isSecure(target)) return { status: 'not_run', stop: 'secure_field', acted: false };
        if (el && deepActive() !== el) (el as HTMLElement).focus?.({ preventScroll: true });
        if (el && editable(target) && (deepActive() !== target || !canEdit(target) || changed())) {
          return { status: 'failed', stop: 'focus_elsewhere', acted: false };
        }
        pressKey(target, step.key);
        acted = true;
        break;
      }
      case 'select': {
        if (el && isDisabled(el)) return { status: 'failed', stop: 'disabled', acted: false };
        if (!el) return { status: 'failed', stop: 'not_found', acted: false };
        if (el instanceof HTMLSelectElement) {
          const failure = choose(el, step.option);
          if (failure) return failure;
          break;
        }
        // A custom listbox or combobox: open it, then press the one option with that name, looking
        // only inside the list this control owns.
        if (roleOf(el) !== 'listbox') {
          press(el);
          acted = true;
          await watch.settle(pace);
          if (humanSeq !== seq) return { status: 'unknown', acted, interrupted: true };
        }
        const popup = ownedList(el);
        if (!popup) {
          return { status: 'failed', stop: 'not_found', detail: 'Could not tell which list belongs to that control. Look again and press the option by ref.', acted };
        }
        const option = resolveTarget({ role: 'option', name: step.option, within: refText(register(popup)) });
        if (!option.ok) return { status: 'failed', stop: option.error, candidates: option.candidates, acted };
        // A custom picker may expose selection only in the button label.
        // Match the exact option we resolved, never a generic text change.
        const chosen = normalizeText(nameOf(option.el, 200));
        const matchesChosen = (value: string) => !!chosen && (value === chosen || value.endsWith(': ' + chosen));
        const prior = normalizeText(currentValue(el));
        const alreadySelected = option.el.getAttribute('aria-selected') === 'true' || matchesChosen(prior);
        customChoice = () => {
          if (!el.isConnected || isSecure(el)) return undefined;
          const selected = popup.contains(option.el) && option.el.getAttribute('aria-selected') === 'true';
          const now = normalizeText(currentValue(el));
          if (alreadySelected) return selected || matchesChosen(now) ? 'unchanged' : undefined;
          return selected || (now !== prior && matchesChosen(now)) ? 'changed' : undefined;
        };
        bracket(option.el);
        if (humanSeq !== seq) return { status: 'unknown', acted, interrupted: true };
        press(option.el);
        acted = true;
        break;
      }
      case 'toggle': {
        if (!el) return { status: 'failed', stop: 'not_found', acted: false };
        const before = checkedOf(el);
        if (before === undefined && !TOGGLE_ROLES.has(roleOf(el))) return { status: 'failed', stop: 'not_toggle', acted: false };
        if (before === step.on) {
          effect = 'confirmed';
          detail = 'already set';
          break;
        }
        if (!step.on && roleOf(el) === 'radio') return { status: 'failed', stop: 'not_toggle', detail: 'A radio button is turned off by choosing another one.', acted: false };
        if (args.receiver && el instanceof HTMLInputElement) el.click();
        else press(el);
        acted = true;
        break;
      }
      case 'scroll': {
        if (el && !step.by) {
          (el as HTMLElement).scrollIntoView({ block: 'center', behavior: 'instant' as ScrollBehavior });
        } else {
          if (el && !shows({ ...center(el), el })) {
            return { status: 'failed', stop: 'occluded', acted: false, detail: 'The middle of the scroll area is covered or outside the view.' };
          }
          const scroller = el ?? document.scrollingElement ?? document.documentElement;
          scroll = { scroller, start: scroller.scrollTop };
          const amount = scroller.clientHeight * (step.by === 'page_up' ? -0.85 : 0.85);
          if (step.by === 'top') scroller.scrollTo({ top: 0, behavior: 'instant' as ScrollBehavior });
          else if (step.by === 'bottom') scroller.scrollTo({ top: scroller.scrollHeight, behavior: 'instant' as ScrollBehavior });
          else scroller.scrollBy({ top: amount, behavior: 'instant' as ScrollBehavior });
        }
        scrollPosition = () => {
          const rect = el?.getBoundingClientRect();
          return [scroll?.scroller.scrollTop, rect?.left, rect?.top, rect?.width, rect?.height].join(',');
        };
        acted = true;
        break;
      }
      case 'hover': {
        if (!el) return { status: 'failed', stop: 'not_found', acted: false };
        pointerSequence(el, ['pointerover', 'pointerenter', 'mouseover', 'mouseenter', 'pointermove', 'mousemove']);
        acted = true;
        break;
      }
      case 'focus': {
        if (!el) return { status: 'failed', stop: 'not_found', acted: false };
        if (isSecure(el)) return { status: 'not_run', stop: 'secure_field', acted: false };
        (el as HTMLElement).focus?.({ preventScroll: true });
        acted = true;
        effect = deepActive() === el ? 'confirmed' : 'unverified';
        if (effect === 'confirmed' && watch.active !== el) evidence = 'focus_changed';
        break;
      }
      case 'wait': {
        const ms = Math.min(step.ms ?? 10_000, 10_000);
        let outcome: 'ok' | 'timeout' | 'interrupted';
        if (step.until) outcome = await waitFor(() => presence(step.until!) === 'present', ms, seq);
        else if (step.gone) outcome = await waitFor(() => presence(step.gone!) === 'gone', ms, seq);
        else outcome = (await waitFor(() => false, ms, seq)) === 'interrupted' ? 'interrupted' : 'ok';
        if (outcome === 'interrupted') return { status: 'not_run', acted: false, interrupted: true };
        if (outcome === 'timeout') return { status: 'failed', stop: 'wait_timeout', acted: false };
        return { status: 'ok', effect: 'confirmed', acted: false };
      }
      case 'assert': {
        const failed = await pollExpect(step.expect, undefined, seq);
        if (humanSeq !== seq) return { status: 'not_run', acted: false, interrupted: true };
        return failed ? { status: 'failed', stop: 'assert_failed', detail: failed, acted: false } : { status: 'ok', effect: 'confirmed', acted: false };
      }
      case 'select_text': {
        if (!el) return { status: 'failed', stop: 'not_found', acted: false };
        if (isSecure(el)) return { status: 'not_run', stop: 'secure_field', acted: false };
        const unsupported: ActOut = {
          status: 'failed', stop: 'not_supported', acted: false,
          detail: 'Foveo can select text only inside a text field or text area here. Use click_at and drag over the text instead.',
        };
        if (!(el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement)) return unsupported;
        const value = el.value;
        const range = step.range ?? (step.text !== undefined ? findInValue(value, step.text, step.occurrence ?? 1) : undefined);
        if (!range) {
          return { status: 'failed', stop: 'not_found', detail: `That text is not in the field${(step.occurrence ?? 1) > 1 ? ` ${step.occurrence} times` : ''}.`, acted: false };
        }
        if (range.start + range.length > value.length) return { status: 'failed', stop: 'not_found', detail: `The field holds ${value.length} characters.`, acted: false };
        if (deepActive() !== el) el.focus({ preventScroll: true });
        try {
          el.setSelectionRange(range.start, range.start + range.length);
        } catch {
          // Some input types (email, number) have no selection Foveo can set.
          return unsupported;
        }
        acted = true;
        // The same place holding the same text as before focus: a focus handler that rewrote the field is not
        // what was asked for.
        if (isSecure(el)) return { status: 'not_run', stop: 'secure_field', acted };
        const kept = el.selectionStart === range.start && el.selectionEnd === range.start + range.length;
        const same = el.value.slice(range.start, range.start + range.length) === value.slice(range.start, range.start + range.length);
        effect = kept && same ? 'confirmed' : 'unverified';
        if (effect !== 'confirmed') {
          const detail = kept ? 'The field changed its text when it took focus; nothing was typed.' : 'The field did not keep the selection.';
          return { status: 'failed', stop: 'step_failed', detail, acted, interrupted: humanSeq !== seq };
        }
        if (args.selectionId) selection = {
          id: args.selectionId, field: el, value, start: range.start, end: range.start + range.length, identity: fingerprint(el),
        };
        evidence = 'selection_changed';
        break;
      }
      case 'open':
        // The service worker navigates the tab; the page never does.
        return { status: 'failed', stop: 'internal', acted: false };
      case 'click_at': {
        if (resized()) return { status: 'failed', stop: 'window_resized', acted: false };
        const at = toViewport([step.x, step.y], step.space ?? 'normalized');
        if (typeof at === 'string') return { status: 'failed', stop: at, acted: false };
        dodgePill([at]);
        // Kept, so a click that lands on a link is known to navigate.
        hit = elementAt(at.x, at.y);
        if (!hit) return { status: 'failed', stop: 'occluded', acted: false };
        const button = step.button === 'right' ? 2 : 0;
        const chip = button === 2 ? 'Right-click' : (step.clicks ?? 1) === 2 ? 'Double-click' : 'Click';
        ripple(at.x, at.y, chip);
        pointerAt('pointermove', at.x, at.y, 0, 0);
        pointerAt('mousemove', at.x, at.y, 0, 0);
        for (let click = 1; click <= (step.clicks ?? 1); click += 1) {
          if (humanSeq !== seq) return { status: acted ? 'unknown' : 'not_run', acted, interrupted: true };
          if (resized() || pictureMoved() || elementAt(at.x, at.y) !== hit) return { status: 'failed', stop: resized() ? 'window_resized' : 'target_changed', acted };
          const slider = button === 0 ? rangeGesture(hit) : undefined;
          const down = pointerAt('pointerdown', at.x, at.y, button, button === 2 ? 2 : 1, click);
          const mouseDown = pointerAt('mousedown', at.x, at.y, button, button === 2 ? 2 : 1, click);
          const under = elementAt(at.x, at.y);
          if (click === 1 && under instanceof HTMLElement && under.tabIndex >= 0 && deepActive() !== under) under.focus({ preventScroll: true });
          if (down && mouseDown && humanSeq === seq) slider?.move(at.x, at.y);
          pointerAt('pointerup', at.x, at.y, button, 0, click);
          pointerAt('mouseup', at.x, at.y, button, 0, click);
          if (humanSeq === seq) slider?.commit();
          pointerAt(button === 2 ? 'contextmenu' : 'click', at.x, at.y, button, 0, click);
          acted = true;
        }
        if ((step.clicks ?? 1) === 2 && button === 0) pointerAt('dblclick', at.x, at.y, 0, 0, 2);
        break;
      }
      case 'drag':
      case 'stroke': {
        const space = step.space ?? 'normalized';
        const anchors: Point[] | PointTarget[] = step.do === 'drag' ? [step.from, step.to] : step.points;
        if (anchors.some(p => Array.isArray(p) || 'x' in p) && resized()) {
          return { status: 'failed', stop: 'window_resized', acted: false };
        }
        const points: Array<{ x: number; y: number }> = [];
        const resolvedAnchors: Array<{ x: number; y: number; el?: Element }> = [];
        for (const anchor of anchors) {
          const at = toViewport(anchor, space);
          if (typeof at === 'string') return { status: 'failed', stop: at, acted: false };
          resolvedAnchors.push(at);
        }
        dodgePill(resolvedAnchors);
        for (const at of resolvedAnchors) {
          // A target counts only where it shows: an overlay on it takes the press instead.
          if (!shows(at)) return { status: 'failed', stop: 'occluded', acted: false };
          points.push({ x: at.x, y: at.y });
        }
        const duration = step.duration_ms ?? (step.do === 'drag' ? 400 : 600);
        const path = along(points, Math.max(points.length, Math.min(400, Math.round(duration / 12))));
        dodgePill(path);
        // Every point on the way, not only the ends: Foveo's pill between two of them stops it before the press.
        if (path.some((p) => !elementAt(p.x, p.y))) return { status: 'failed', stop: 'occluded', acted: false };
        dragTrail(points, step.do === 'drag' ? 'Drag' : 'Stroke');
        acted = true;
        const width = innerWidth, height = innerHeight;
        const result = await pressAlong(path, duration, seq, () =>
          innerWidth !== width || innerHeight !== height ? 'window_resized' : pictureMoved() ? 'target_changed' : undefined);
        if (result === 'window_resized' || result === 'target_changed') return { status: 'failed', stop: result, acted };
        if (result === 'interrupted') return { status: 'unknown', acted, interrupted: true };
        break;
      }
    }
    if (acted || edit) {
      if (await watch.settle(pace, scrollPosition)) settledPosition = scrollPosition?.();
      if (edit) {
        const { target, expected, initial, date } = edit;
        await watch.reconcile(seq, () => !target.isConnected || matchesEdit(target, expected, initial, date, 'expect' in step ? step.expect : undefined));
      } else if (customChoice) {
        await watch.reconcile(seq, () => !!customChoice!());
        const outcome = customChoice();
        effect = outcome ? 'confirmed' : 'noop';
        if (outcome === 'changed') evidence = 'selection_changed';
      } else if (step.do === 'toggle' && el) {
        await watch.reconcile(seq, () => changed() || checkedOf(el) === step.on);
      } else if (step.do === 'press' && !step.expect) {
        await watch.reconcile(seq, () => !!watch.evidence(before), willNavigate(el, step));
      }

    }
  } finally {
    stopObservingChange?.();
    watch.stop();
  }

  const interrupted = humanSeq !== seq;
  const modal = watch.newModal();
  // Use the common settle once, then read the live control, never a detached checkbox.
  if (acted && !interrupted && step.do === 'toggle' && el) {
    if (changed()) return { status: 'failed', stop: 'target_changed', acted };
    effect = checkedOf(el) === step.on ? 'confirmed' : 'noop';
    if (effect === 'confirmed') evidence = 'checked_changed';
  }
  if (acted && !edit && step.do !== 'scroll' && effect === 'unverified') {
    if (step.do === 'press' || step.do === 'select' || step.do === 'key') {
      // A native value or checked state can change without a DOM mutation. Focus alone proves neither.
      evidence = watch.evidence(before);
      effect = evidence ? 'confirmed' : 'noop';
    } else if ((evidence = watch.evidence(before))) {
      effect = 'confirmed';
    }
  }
  if (effect !== 'confirmed') evidence = undefined;
  const failedExpect = 'expect' in step ? await pollExpect(step.expect, edit?.target ?? control, seq, watch.started, expires) : undefined;
  if ((step.do === 'press' || step.do === 'key') && step.expect && !failedExpect && !evidence && !expectHeld) {
    effect = 'confirmed';
    evidence = 'expect_matched';
  }
  // Read again after the check's wait: the person may have taken over meanwhile, which is a pause, not a failure.
  if (humanSeq !== seq) return { status: 'ok', effect, acted, interrupted: true };
  if (step.do === 'scroll' && !modal && !failedExpect) {
    if (el && (!isVisible(el) || changed())) return { status: 'failed', stop: 'target_changed', effect, acted };
    if (settledPosition === undefined || settledPosition !== scrollPosition?.()) {
      return { status: 'failed', stop: 'step_failed', effect, acted, detail: 'The view kept moving. Look again before continuing.' };
    }
    if (el && !shows({ ...center(el), el })) return {
      status: 'failed', stop: 'occluded', effect, acted, detail: 'The centre of the item is covered or outside the view.',
    };
    if (scroll) {
      const { scroller, start } = scroll;
      if (!el && scroller !== (document.scrollingElement ?? document.documentElement)) {
        return { status: 'failed', stop: 'target_changed', effect, acted };
      }
      const end = scroller.scrollTop;
      const reached = step.by === 'top' ? Math.abs(end) < 1
        : step.by === 'bottom' ? Math.abs(Math.max(0, scroller.scrollHeight - scroller.clientHeight) - end) <= 1
        : step.by === 'page_up' ? end < start : end > start;
      if (!reached) return {
        status: 'failed', stop: end === start ? 'noop' : 'step_failed', effect: end === start ? 'noop' : 'unverified', acted,
        detail: end === start ? 'The view did not move. It may already be at the edge.' : 'The view did not reach the requested position.',
      };
      if (end !== start) evidence = 'scroll_changed';
    } else if (el) {
      evidence = 'target_visible';
    }
    effect = 'confirmed';
  }
  if (step.do === 'select_text' && selection && !selectionHeld(selection)) {
    return { status: 'failed', stop: 'focus_elsewhere', effect: 'unverified', acted, detail: 'The field did not keep the selection.' };
  }
  if (choiceStillSelected && !choiceStillSelected()) return { status: 'failed', stop: 'target_changed', effect: 'unverified', acted };
  // Only the settled editor itself can verify an edit. A changed status line is unrelated.
  let editor: EditorIdentity | undefined;
  const failedCheck = failedExpect ? { status: 'failed', stop: 'expect_failed', detail: failedExpect, acted, interrupted } as const : undefined;
  if (edit && !modal) {
    const { target, initial, expected, date } = edit;
    if (!canEdit(target)) return failedCheck ?? { status: 'failed', stop: 'fill_unverified', effect: 'unverified', acted };
    const value = currentValue(target);
    const field = target instanceof HTMLInputElement || target instanceof HTMLTextAreaElement;
    if (!matchesEdit(target, expected, initial, date, 'expect' in step ? step.expect : undefined)
        || (acted && field && (date || value !== expected || changeValue !== undefined) && changeValue !== value)
        || (date && target instanceof HTMLInputElement && !target.validity.valid)) {
      return failedCheck ?? { status: 'failed', stop: 'fill_unverified', effect: 'unverified', acted };
    }
    if ((args.receiver ? quietReceiver(step, target) !== args.receiver : deepActive() !== target) || fingerprint(target) !== edit.identity) {
      return failedCheck ?? { status: 'failed', stop: 'focus_elsewhere', effect: 'unverified', acted };
    }
    editor = { ref: refText(register(target)), fingerprint: edit.identity };
    effect = 'confirmed';
    if (before.value !== value) evidence = 'value_changed';
  }
  if (failedCheck) return { ...failedCheck, effect, evidence, editor };
  if (modal && !('expect' in step && step.expect)) {
    stop = 'dialog';
    detail = `A dialog opened: ${describe(modal, roleOf(modal) || 'dialog')}`;
  }
  if (!stop && effect === 'noop' && step.do === 'press') {
    stop = 'needs_trusted_input';
    detail = `Nothing changed after pressing "${nameOf(el!, 60)}". It may only answer a real click.`;
  }
  if (!stop && effect === 'noop' && (step.do === 'toggle' || step.do === 'select')) stop = 'noop';
  if (el && !args.receiver && effect === 'confirmed') bracket(el, 'ok');
  return {
    status: 'ok', effect, acted, interrupted,
    ...(evidence ? { evidence } : {}),
    ...(editor ? { editor } : {}),
    navigates: willNavigate(el ?? hit, step),
    ...(stop ? { stop } : {}),
    ...(detail ? { detail } : {}),
  };
}

/** The list a combobox or button opens: the one it names (aria-controls or aria-owns), or itself. */
function ownedList(el: Element): Element | undefined {
  if (roleOf(el) === 'listbox') return el;
  const root = el.getRootNode() as Document | ShadowRoot;
  for (const attr of ['aria-controls', 'aria-owns']) {
    for (const id of (el.getAttribute(attr) ?? '').split(/\s+/).filter(Boolean)) {
      const found = root.getElementById?.(id) ?? document.getElementById(id);
      if (found && isVisible(found)) return found;
    }
  }
  // Inside the control itself (a disclosure that renders its options as children).
  for (const kid of walk(el)) if (roleOf(kid) === 'listbox' && isVisible(kid)) return kid;
  return undefined;
}

/** What the service worker needs to classify a resolved target before acting. */
export function inspect(el: Element): { role: string; name: string; secure: boolean; foveo: boolean; modal: boolean; fingerprint: string; formState: string } {
  return {
    role: roleOf(el), name: nameOf(el, 200), secure: isSecure(el), foveo: isFoveo(el), modal: isModal(el),
    fingerprint: fingerprint(el), formState: formStateOf(el),
  };
}

export function targetOf(step: Step): Target | undefined {
  return 'target' in step ? step.target : undefined;
}
