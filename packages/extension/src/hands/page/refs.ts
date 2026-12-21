// Generation-stamped refs and the outline. Refs live only in this isolated world (a WeakMap and
// WeakRefs); nothing is ever written into the page.

import type { Match, Near, Target } from '../generated';
import { editDistance, normalizeText, sameText, textMatches } from '../match';
import {
  CONTEXT, INTERACTIVE, checkedOf, clean, composedChildren, composedParent, fingerprint, isDisabled, isPainted, isSecure, isVisible,
  nameOf, roleOf, textOf, walk,
} from './dom';
import { isFoveoHost } from '../../shared/foveoRoot';

const KEEP_GENERATIONS = 4;
const numbers = new WeakMap<Element, number>();
const byNumber = new Map<number, WeakRef<Element>>();
const fingerprints = new Map<number, Map<number, string>>();
let nextNumber = 1;
export let currentGen = 0;

export function noteGeneration(gen: number): void {
  if (gen <= currentGen) return;
  currentGen = gen;
  fingerprints.set(gen, new Map());
  for (const old of [...fingerprints.keys()]) if (old <= gen - KEEP_GENERATIONS) fingerprints.delete(old);
  // Forget numbers whose element the browser has collected. A detached element the page still holds
  // keeps its number, so it resolves again if the page puts it back.
  for (const [n, ref] of byNumber) if (!ref.deref()) byNumber.delete(n);
}

/** The element's stable number in this frame, recorded with its fingerprint in the current generation. */
export function register(el: Element): number {
  let n = numbers.get(el);
  if (!n) {
    n = nextNumber++;
    numbers.set(el, n);
    byNumber.set(n, new WeakRef(el));
  }
  if (!fingerprints.has(currentGen)) fingerprints.set(currentGen, new Map());
  fingerprints.get(currentGen)!.set(n, fingerprint(el));
  return n;
}

export const refText = (n: number) => `g${currentGen}:e${n}`;

export type Resolved =
  | { ok: true; el: Element; n: number }
  | { ok: false; error: 'stale_ref' | 'ambiguous_target' | 'not_found'; candidates?: string[]; detail?: ResolveDetail; near?: Near[] };

/**
 * Why a target did not resolve, when that matters to a gone check. gone: the element has left the page.
 * changed / bad_ref: the ref no longer proves which element it meant. incomplete: the search was cut short.
 * too_large: a match was found but the search could not prove it is the only one.
 */
export type ResolveDetail = 'gone' | 'changed' | 'bad_ref' | 'incomplete' | 'too_large';

/** A ref from this generation resolves directly; an older one gets one identity re-check. */
export function byRef(ref: string): Resolved {
  const match = /^g(\d+):e(\d+)$/.exec(ref);
  if (!match) return { ok: false, error: 'stale_ref', detail: 'bad_ref' };
  const gen = Number(match[1]);
  const n = Number(match[2]);
  // Numbers start at 1; one this frame never issued says nothing about any element.
  if (n < 1 || n >= nextNumber) return { ok: false, error: 'stale_ref', detail: 'bad_ref' };
  // Issued here and no longer held (collected) or not in the page: that element is gone.
  const el = byNumber.get(n)?.deref();
  if (!el || !el.isConnected) return { ok: false, error: 'stale_ref', detail: 'gone' };
  if (gen === currentGen) return { ok: true, el, n };
  const seen = fingerprints.get(gen)?.get(n);
  if (!seen || seen !== fingerprint(el)) return { ok: false, error: 'stale_ref', detail: 'changed' };
  return { ok: true, el, n };
}

const ROLE_ALIASES: Record<string, string[]> = {
  textbox: ['textbox', 'searchbox'],
  searchbox: ['searchbox', 'textbox'],
  button: ['button'],
  switch: ['switch', 'checkbox'],
};

function* visibleElements(root: Element | Document): Generator<Element> {
  const stack: Element[] = composedChildren(root).reverse();
  while (stack.length) {
    const el = stack.pop()!;
    if (isFoveoHost(el)) continue;
    if (!isVisible(el) && !(el instanceof HTMLSlotElement) && getComputedStyle(el).display !== 'contents') {
      // Hidden subtree: still descend only if the box is display:contents-like (no rect but visible kids).
      continue;
    }
    yield el;
    const kids = composedChildren(el);
    for (let i = kids.length - 1; i >= 0; i -= 1) stack.push(kids[i]);
  }
}

function candidatesOut(found: Element[]): string[] {
  return found.slice(0, 8).map((el) => `${roleOf(el) || 'text'} "${safe(nameOf(el, 60))}" [${refText(register(el))}]`);
}

/** Inside an open menu, listbox or dialog: those come first in a near list, as the person sees them first. */
function onTop(el: Element): boolean {
  for (let n: Element | null = el; n; n = composedParent(n)) {
    const role = roleOf(n);
    if (['menu', 'listbox', 'dialog', 'alertdialog'].includes(role) || (n instanceof HTMLDialogElement && n.open)) return true;
  }
  return false;
}

// A numbered sibling is a suggestion only. Never resolve a target by proximity.
function neighbourGap(want: string, have: string): number {
  const a = /\d+/.exec(want), b = /\d+/.exec(have);
  if (!a || !b || a.index !== b.index || want.slice(0, a.index) !== have.slice(0, b.index)
      || want.slice(a.index + a[0].length) !== have.slice(b.index + b[0].length)
      || !Number.isSafeInteger(+a[0]) || !Number.isSafeInteger(+b[0])) return Infinity;
  return Math.abs(+a[0] - +b[0]);
}

/**
 * Up to five controls close to what a target wanted, with fresh refs: a name containing or contained in the
 * wanted one, one a typo or two away, then the same role with another name. Open menus and dialogs first.
 */
function nearOf(target: Target, scope: Element | Document): Near[] {
  if ('ref' in target) return [];
  const want = normalizeText('text' in target ? target.text : 'value' in target ? target.value : target.name);
  const roles = 'role' in target ? ROLE_ALIASES[target.role] ?? [target.role] : undefined;
  const scored: Array<{ el: Element; score: number; gap: number }> = [];
  let scanned = 0;
  for (const el of visibleElements(scope)) {
    if (++scanned > 6000 || scored.length > 200) break;
    const role = roleOf(el);
    if (!INTERACTIVE.has(role) || role === 'iframe') continue;
    const name = normalizeText(nameOf(el, 200));
    const have = 'value' in target ? normalizeText(valueOf(el) ?? '') : name;
    const sameRole = roles?.includes(role) ?? false;
    let score = 0;
    if (want && have && (have.includes(want) || (have.length >= 2 && want.includes(have)))) score = 3;
    else if (want && have && have.length <= 60 && want.length <= 60 && editDistance(have, want) <= 2) score = 2;
    else if (sameRole && name) score = 1;
    if (!score) continue;
    if (roles && !sameRole) score -= 0.5;
    if (onTop(el)) score += 10;
    scored.push({ el, score, gap: neighbourGap(want, have) });
  }
  scored.sort((a, b) => b.score - a.score || a.gap - b.gap);
  return scored.slice(0, 5).map(({ el }) => ({ ref: refText(register(el)), role: roleOf(el).slice(0, 64) || undefined, name: nameOf(el, 200) || undefined }));
}

/** Late-bound targets resolve now, at the moment the step runs. No selectors, no script. */
export function resolveTarget(target: Target): Resolved {
  if ('ref' in target) return byRef(target.ref);
  if ('role' in target) {
    let scope: Element | Document = document;
    if (target.within) {
      const within = byRef(target.within);
      if (!within.ok) return within;
      scope = within.el;
    }
    const roles = ROLE_ALIASES[target.role] ?? [target.role];
    const byValue = 'value' in target;
    const want = byValue ? target.value : target.name;
    const mode: Match = target.match ?? 'contains';
    const exact: Element[] = [];
    const partial: Element[] = [];
    for (const el of visibleElements(scope)) {
      if (!roles.includes(roleOf(el))) continue;
      if (byValue && isSecure(el)) continue;
      const have = byValue ? valueOf(el, 400) ?? '' : nameOf(el, 200);
      if (mode === 'contains' && sameText(have, want)) exact.push(el);
      else if (textMatches(have, want, mode, !byValue)) partial.push(el);
    }
    const found = exact.length ? exact : partial;
    if (found.length === 1) return { ok: true, el: found[0], n: register(found[0]) };
    if (!found.length) return { ok: false, error: 'not_found', near: nearOf(target, scope) };
    return { ok: false, error: 'ambiguous_target', candidates: candidatesOut(found) };
  }
  const want = target.text;
  const mode: Match = target.match ?? 'contains';
  const matches = new Set<Element>();
  let scanned = 0;
  let incomplete = false;
  for (const el of visibleElements(document)) {
    if (++scanned > 6000) {
      incomplete = true;
      break;
    }
    if (/^(HTML|BODY|HEAD)$/.test(el.tagName)) continue;
    if (textMatches(textOf(el, 400), want, mode)) matches.add(el);
  }
  // Keep the deepest matches, then lift each to its nearest interactive ancestor.
  for (const el of [...matches]) {
    for (let p = composedParent(el); p; p = composedParent(p)) matches.delete(p);
  }
  const lifted: Element[] = [];
  for (const el of matches) {
    let pick = el;
    for (let p: Element | null = el; p; p = composedParent(p)) {
      if (INTERACTIVE.has(roleOf(p))) {
        pick = p;
        break;
      }
    }
    if (!lifted.includes(pick)) lifted.push(pick);
  }
  // A search cut short cannot prove a match is the only one (or the nth).
  if (incomplete && lifted.length) return { ok: false, error: 'ambiguous_target', candidates: candidatesOut(lifted), detail: 'too_large' };
  // Nor can it prove there is no match at all.
  if (incomplete) return { ok: false, error: 'not_found', detail: 'incomplete' };
  if (target.nth !== undefined) {
    const el = lifted[target.nth];
    return el ? { ok: true, el, n: register(el) } : { ok: false, error: 'not_found' };
  }
  if (lifted.length === 1) return { ok: true, el: lifted[0], n: register(lifted[0]) };
  if (!lifted.length) return { ok: false, error: 'not_found', near: nearOf(target, document) };
  return { ok: false, error: 'ambiguous_target', candidates: candidatesOut(lifted) };
}

// Keep quoted values reversible, without letting page text masquerade as a ref.
const safe = (text: string) => JSON.stringify(text).slice(1, -1).replace(/\[/g, '\\u005b').replace(/\]/g, '\\u005d');

export function valueOf(el: Element, max = 80): string | undefined {
  if (isSecure(el)) return undefined;
  if (el instanceof HTMLSelectElement) return el.selectedOptions[0]?.textContent?.trim() ?? '';
  if (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement) return el.value;
  if ((el as HTMLElement).isContentEditable) return textOf(el, max);
  return undefined;
}

function shortHref(el: Element): string {
  const href = (el as HTMLAnchorElement).href;
  if (!href) return '';
  try {
    const url = new URL(href);
    const path = url.origin === location.origin ? `${url.pathname}${url.search}${url.hash}` : `${url.origin}${url.pathname}`;
    return clean(path, 60);
  } catch {
    return '';
  }
}

const graphemes = new Intl.Segmenter(undefined, { granularity: 'grapheme' });
const FULL_VALUE = 2000;

/** Bound the input first. Escapes can cost up to six characters, so fit the quoted prefix
 * to the remaining outline space before cutting at a whole grapheme. */
function preview(value: string, full: boolean, space: number) {
  const limit = full ? FULL_VALUE : 40;
  const quote = (n: number) => `value="${safe(value.slice(0, n))}"`;
  let end = Math.min(value.length, limit);
  const text = quote(end);
  if (end === value.length && text.length <= space) return { text, cut: false };
  const marker = ' (truncated)';
  if (text.length + marker.length > space) {
    let low = 0;
    while (low < end) {
      const mid = Math.ceil((low + end) / 2);
      if (quote(mid).length + marker.length <= space) low = mid;
      else end = mid - 1;
    }
  }
  // Two extra code units let the segmenter see the next code point, including a surrogate pair.
  const boundary = graphemes.segment(value.slice(0, end + 2)).containing(end)?.index ?? end;
  return { text: quote(boundary) + marker, cut: true };
}

/** Failed checks always use the compact preview, even after a detailed look. */
export function valuePreview(value: string): string {
  return preview(value, false, Infinity).text;
}

/** Keep the ref separate until the line fits. Secure fields never carry a value. */
function description(el: Element, role: string, full: boolean, space: number) {
  const name = safe(nameOf(el, 80));
  const level = role === 'heading' ? `[${el.tagName.match(/^H(\d)$/)?.[1] ?? el.getAttribute('aria-level') ?? '2'}]` : '';
  const head = `${role}${level}${name ? ` "${name}"` : ''}`;
  let tail = '';
  const checked = checkedOf(el);
  if (checked !== undefined && ['checkbox', 'radio', 'switch', 'menuitemcheckbox', 'menuitemradio', 'button'].includes(role)) {
    if (role !== 'button' || el.hasAttribute('aria-pressed')) tail += checked ? ' checked' : ' unchecked';
  }
  if (isDisabled(el)) tail += ' disabled';
  if (el.getAttribute('aria-expanded')) tail += el.getAttribute('aria-expanded') === 'true' ? ' expanded' : ' collapsed';
  if ((el as HTMLInputElement).required) tail += ' required';
  if (role === 'link') {
    const href = shortHref(el);
    if (href) tail += ` -> ${href}`;
  }
  if (role === 'iframe') tail += ' (frame content listed below)';
  const secure = isSecure(el);
  const expand = full && !(el instanceof HTMLInputElement && el.type === 'file');
  const value = secure ? undefined : valueOf(el, expand ? FULL_VALUE + 1 : 80);
  const shown = value ? preview(value, expand, space - head.length - tail.length - 1) : undefined;
  if (secure) tail = ' (secure field: value hidden, Foveo will not type here)' + tail;
  else if (shown) tail = ' ' + shown.text + tail;
  return { head, tail, cut: shown?.cut ?? false };
}

export function describe(el: Element, role: string): string {
  const { head, tail } = description(el, role, false, Infinity);
  return `${head} [${refText(register(el))}]${tail}`;
}

export interface LookArgs {
  gen: number;
  scope?: string;
  find?: string;
  match?: Match;
  detail?: 'compact' | 'full';
  maxChars: number;
}

export interface FrameRect { src: string; rect: [number, number, number, number] }

// Also runs on plain HTTP, where randomUUID may not be exposed.
const incarnation = crypto.getRandomValues(new Uint32Array(4)).join('-');
const textIds = new WeakMap<Element, string>();
let nextText = 1;

export interface LookOut {
  incarnation: string;
  rows: import('../changes').Row[];
  boundary: string[];
  ok: boolean;
  error?: string;
  outline: string;
  partial: boolean;
  firstTruncated?: number;
  count: number;
  href: string;
  title: string;
  gen: number;
  vw: number;
}

const rectOf = (el: Element): [number, number, number, number] => {
  const r = el.getBoundingClientRect();
  return [Math.round(r.left), Math.round(r.top), Math.round(r.width), Math.round(r.height)];
};

export function look(args: LookArgs): LookOut {
  noteGeneration(args.gen);
  const rows: LookOut['rows'] = [];
  const boundary: string[] = [];
  const base = { incarnation, rows, boundary, href: location.href, title: document.title, gen: currentGen, vw: innerWidth };
  let root: Element | Document = document;
  if (args.scope) {
    const scoped = byRef(args.scope);
    if (!scoped.ok) return { ok: false, error: scoped.error, outline: '', partial: false, count: 0, ...base };
    root = scoped.el;
  }
  const find = args.find ? clean(args.find, 200) : '';
  const mode: Match = args.match ?? 'contains';
  const lines: string[] = [];
  let chars = 0;
  let count = 0;
  let partial = false;
  let more = 0;
  let firstTruncated: number | undefined;

  const visit = (el: Element, depth: number, parent = '') => {
    if (isFoveoHost(el)) return;
    if (!isVisible(el)) {
      if (getComputedStyle(el).display !== 'contents') return;
    }
    const role = roleOf(el);
    const named = () => nameOf(el, 80) !== '';
    let include = INTERACTIVE.has(role) ||
      ['heading', 'dialog', 'alertdialog', 'alert', 'status'].includes(role) ||
      (CONTEXT.has(role) && named());
    const indent = '  '.repeat(Math.min(depth, 6));
    let line = '';
    let cut = false;
    // Lines carry refs, but a ref is minted only once the line fits the budget.
    let withRef: (() => string) | undefined;
    if (include) {
      if (find) {
        include = textMatches(nameOf(el, 200), find, mode);
      }
      // Measure without a ref first, so lines past the budget never mint one.
      if (include) {
        const space = args.maxChars - chars - indent.length - 16 - 1;
        const parts = description(el, role, args.detail === 'full', space);
        line = parts.head + parts.tail;
        cut = parts.cut;
        withRef = () => `${parts.head} [${refText(register(el))}]${parts.tail}`;
      }
    } else if (args.detail === 'full' && !find) {
      const own = Array.from(el.childNodes).filter((n) => n.nodeType === Node.TEXT_NODE).map((n) => n.textContent).join(' ');
      const text = clean(own, 100);
      if (text.length > 1) {
        include = true;
        line = `text "${safe(text)}"`;
      }
    } else if (find && !INTERACTIVE.has(role)) {
      const own = Array.from(el.childNodes).filter((n) => n.nodeType === Node.TEXT_NODE).map((n) => n.textContent).join(' ');
      if (textMatches(own, find, mode)) {
        include = true;
        line = `text "${safe(clean(own, 100))}"`;
        withRef = () => `${line} [${refText(register(el))}]`;
      }
    }
    if (include) {
      if (chars + indent.length + line.length + (withRef ? 16 : 0) + 1 > args.maxChars) {
        partial = true;
        more += 1;
      } else {
        const textOnly = indent + line;
        if (withRef) line = withRef();
        if (!withRef && !textIds.has(el)) textIds.set(el, 'text-' + nextText++);
        const id = withRef ? String(numbers.get(el)) : textIds.get(el)!;
        rows.push({ id, parent, text: textOnly, line: indent + line });
        if (isSecure(el) || role === 'dialog' || role === 'alertdialog') boundary.push(id + ':' + role);
        parent = id;
        const text = `${indent}${line}`;
        if (cut) firstTruncated ??= lines.length;
        lines.push(text);
        chars += text.length + 1;
        count += 1;
      }
    }
    // Interactive leaves (buttons, links, fields) do not need their insides listed.
    if (include && INTERACTIVE.has(role) && role !== 'iframe' && !['listbox', 'combobox'].includes(role)) return;
    if (role === 'combobox' && el instanceof HTMLSelectElement) return;
    for (const kid of composedChildren(el)) visit(kid, include ? depth + 1 : depth, parent);
  };

  if (root instanceof Document) {
    for (const kid of composedChildren(root)) visit(kid, 0);
  } else {
    visit(root, 0);
  }
  if (more) lines.push(`… ${more} more not shown. Narrow with find or scope.`);
  return {
    ok: true, outline: lines.join('\n'), partial, firstTruncated, count, ...base,
  };
}

// Endpoint comparisons alone miss a field that appears and disappears while
// Chrome is capturing. Watch the page and each shadow tree until the second read.
let monitor: CaptureWatch | undefined;

class CaptureWatch {
  changed = false;
  readonly roots = new Set<ShadowRoot>();
  private readonly guarded = new Set<Element>();
  private readonly observer = new MutationObserver((records) => {
    if (records.some((r) => !isFoveoHost(r.target))) this.changed = true;
  });
  private readonly events = new AbortController();
  private frame = 0;

  private observe(tree: Document | ShadowRoot): void {
    this.observer.observe(tree, { childList: true, subtree: true, attributes: true, characterData: true });
    for (const name of ['animationstart', 'animationend', 'transitionrun', 'transitionend']) {
      tree.addEventListener(name, (event) => {
        if (event.target instanceof Element && this.guarded.has(event.target)) this.changed = true;
      }, { capture: true, signal: this.events.signal });
    }
  }

  start(): void {
    this.observe(document);
    const parents = new WeakMap<Element, Element>();
    const register = (root: ShadowRoot) => {
      this.roots.add(root);
      this.observe(root);
    };
    for (const el of walk(document, register, parents)) {
      if (!(el instanceof HTMLIFrameElement || el instanceof HTMLFrameElement || isSecure(el))) continue;
      for (let node: Element | undefined = el; node && !this.guarded.has(node); node = parents.get(node)) {
        this.guarded.add(node);
      }
    }
    // CSS and Web Animations can leave the DOM and both endpoint rectangles unchanged.
    const sample = () => {
      this.checkMotion();
      if (!this.changed && this.guarded.size) this.frame = requestAnimationFrame(sample);
    };
    sample();
  }

  checkMotion(): void {
    for (const el of this.guarded) {
      if (el.getAnimations().some((a) => a.pending || a.playState === 'running')) {
        this.changed = true;
        return;
      }
    }
  }

  stop(): void {
    cancelAnimationFrame(this.frame);
    this.events.abort();
    this.observer.disconnect();
  }
}

export function watchCapture(on: boolean): void {
  monitor?.stop();
  monitor = undefined;
  if (!on) return;
  const watch = new CaptureWatch();
  try {
    watch.start();
    monitor = watch;
  } catch (error) {
    watch.stop();
    throw error;
  }
}

/**
 * What a screenshot must black out, measured now: every painted secure field and every iframe in the
 * whole document, whatever a look's scope or outline pruning left out. Painted, not visible to
 * assistive tech: aria-hidden or inert content still shows in the picture.
 */
type Mark = { ref: string; rect: [number, number, number, number] };
export function masks(refs?: string[]): { incarnation: string; marks: Mark[]; complete: boolean; href: string; secure: Array<[number, number, number, number]>; frames: FrameRect[]; vw: number; vh: number; sx: number; sy: number } {
  const secure: Array<[number, number, number, number]> = [];
  const frames: FrameRect[] = [];
  // attachShadow on an existing host emits no light-DOM mutation. Any tree
  // we did not observe from the outset could already have lost a field.
  const remaining = new Set(monitor?.roots);
  let unknownRoot = false;
  for (const el of walk(document, (root) => { if (!remaining.delete(root)) unknownRoot = true; })) {
    if (el instanceof HTMLIFrameElement || el instanceof HTMLFrameElement) {
      if (isPainted(el)) frames.push({ src: (el as HTMLIFrameElement).src || 'about:srcdoc', rect: rectOf(el) });
      continue;
    }
    if (isSecure(el) && isPainted(el)) secure.push(rectOf(el));
  }
  const viewport = window.visualViewport;
  monitor?.checkMotion();
  const complete = !!monitor && !monitor.changed && !unknownRoot && !remaining.size && document.readyState === 'complete'
    && (!viewport || (viewport.scale === 1 && viewport.offsetLeft === 0 && viewport.offsetTop === 0));
  const marks: Mark[] = [];
  if (complete && window === top) for (const ref of refs ?? []) {
    const found = byRef(ref);
    if (!found.ok || !isPainted(found.el) || isSecure(found.el) || isDisabled(found.el) ||
        !INTERACTIVE.has(roleOf(found.el)) || found.el.matches('iframe, frame, [contenteditable]')) continue;
    const rect = rectOf(found.el);
    const [x, y, w, h] = rect;
    const hit = document.elementFromPoint(x + w / 2, y + h / 2);
    if (hit && found.el.contains(hit)) marks.push({ ref, rect });
  }
  return { incarnation, marks, complete, href: location.href, secure, frames, vw: innerWidth, vh: innerHeight, sx: scrollX, sy: scrollY };
}

export function rectForRef(ref: string): [number, number, number, number] | undefined {
  const found = byRef(ref);
  return found.ok ? rectOf(found.el) : undefined;
}
