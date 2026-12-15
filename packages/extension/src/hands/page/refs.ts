// Generation-stamped refs and the outline. Refs live only in this isolated world (a WeakMap and
// WeakRefs); nothing is ever written into the page.

import type { Target } from '../generated';
import {
  CONTEXT, INTERACTIVE, checkedOf, clean, composedChildren, composedParent, fingerprint, isSecure, isVisible,
  nameOf, roleOf, textOf,
} from './dom';
import { FOVEO_ROOT_ID } from '../../shared/foveoRoot';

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
  | { ok: false; error: 'stale_ref' | 'ambiguous_target' | 'not_found'; candidates?: string[]; detail?: string };

/** A ref from this generation resolves directly; an older one gets one identity re-check. */
export function byRef(ref: string): Resolved {
  const match = /^g(\d+):e(\d+)$/.exec(ref);
  if (!match) return { ok: false, error: 'stale_ref', detail: 'bad_ref' };
  const gen = Number(match[1]);
  const n = Number(match[2]);
  const el = byNumber.get(n)?.deref();
  if (!el || !el.isConnected) return { ok: false, error: 'stale_ref' };
  if (gen === currentGen) return { ok: true, el, n };
  const seen = fingerprints.get(gen)?.get(n);
  if (!seen || seen !== fingerprint(el)) return { ok: false, error: 'stale_ref' };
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
    if (el.id === FOVEO_ROOT_ID) continue;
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
    const want = clean(target.name, 200).toLowerCase();
    const exact: Element[] = [];
    const partial: Element[] = [];
    for (const el of visibleElements(scope)) {
      if (!roles.includes(roleOf(el))) continue;
      const name = nameOf(el, 200).toLowerCase();
      if (name === want) exact.push(el);
      else if (want && name.includes(want)) partial.push(el);
    }
    const found = exact.length ? exact : partial;
    if (found.length === 1) return { ok: true, el: found[0], n: register(found[0]) };
    if (!found.length) return { ok: false, error: 'not_found' };
    return { ok: false, error: 'ambiguous_target', candidates: candidatesOut(found) };
  }
  const want = clean(target.text, 200).toLowerCase();
  const matches = new Set<Element>();
  let scanned = 0;
  for (const el of visibleElements(document)) {
    if (++scanned > 6000) break;
    if (/^(HTML|BODY|HEAD)$/.test(el.tagName)) continue;
    if (textOf(el, 400).toLowerCase().includes(want)) matches.add(el);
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
  if (target.nth !== undefined) {
    const el = lifted[target.nth];
    return el ? { ok: true, el, n: register(el) } : { ok: false, error: 'not_found' };
  }
  if (lifted.length === 1) return { ok: true, el: lifted[0], n: register(lifted[0]) };
  if (!lifted.length) return { ok: false, error: 'not_found' };
  return { ok: false, error: 'ambiguous_target', candidates: candidatesOut(lifted) };
}

const safe = (text: string) => text.replace(/\[/g, '(').replace(/\]/g, ')').replace(/"/g, "'");

function valueOf(el: Element): string | undefined {
  if (isSecure(el)) return undefined;
  if (el instanceof HTMLSelectElement) return el.selectedOptions[0]?.textContent?.trim() ?? '';
  if (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement) return el.value;
  if ((el as HTMLElement).isContentEditable) return textOf(el, 80);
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

/** One outline line. Secure fields say so and never carry a value. */
export function describe(el: Element, role: string, withRef = true): string {
  const name = safe(nameOf(el, 80));
  const level = role === 'heading' ? `[${el.tagName.match(/^H(\d)$/)?.[1] ?? el.getAttribute('aria-level') ?? '2'}]` : '';
  let line = `${role}${level}${name ? ` "${name}"` : ''}`;
  if (withRef) line += ` [${refText(register(el))}]`;
  if (isSecure(el)) line += ' (secure field: value hidden, Foveo will not type here)';
  else {
    const value = valueOf(el);
    if (value) line += ` value="${safe(clean(value, 40))}"`;
  }
  const checked = checkedOf(el);
  if (checked !== undefined && ['checkbox', 'radio', 'switch', 'menuitemcheckbox', 'menuitemradio', 'button'].includes(role)) {
    if (role !== 'button' || el.hasAttribute('aria-pressed')) line += checked ? ' checked' : ' unchecked';
  }
  if ((el as HTMLButtonElement).disabled || el.getAttribute('aria-disabled') === 'true') line += ' disabled';
  if (el.getAttribute('aria-expanded')) line += el.getAttribute('aria-expanded') === 'true' ? ' expanded' : ' collapsed';
  if ((el as HTMLInputElement).required) line += ' required';
  if (role === 'link') {
    const href = shortHref(el);
    if (href) line += ` -> ${href}`;
  }
  if (role === 'iframe') line += ' (frame content listed below)';
  return line;
}

export interface LookArgs {
  gen: number;
  scope?: string;
  find?: string;
  detail?: 'compact' | 'full';
  maxChars: number;
  rects?: boolean;
}

export interface FrameRect { src: string; rect: [number, number, number, number] }

export interface LookOut {
  ok: boolean;
  error?: string;
  outline: string;
  partial: boolean;
  count: number;
  href: string;
  title: string;
  gen: number;
  vw: number;
  secure?: Array<[number, number, number, number]>;
  frames?: FrameRect[];
  crop?: [number, number, number, number];
}

const rectOf = (el: Element): [number, number, number, number] => {
  const r = el.getBoundingClientRect();
  return [Math.round(r.left), Math.round(r.top), Math.round(r.width), Math.round(r.height)];
};

export function look(args: LookArgs): LookOut {
  noteGeneration(args.gen);
  const base = { href: location.href, title: document.title, gen: currentGen, vw: innerWidth };
  let root: Element | Document = document;
  if (args.scope) {
    const scoped = byRef(args.scope);
    if (!scoped.ok) return { ok: false, error: scoped.error, outline: '', partial: false, count: 0, ...base };
    root = scoped.el;
  }
  const find = args.find ? clean(args.find, 200).toLowerCase() : '';
  const lines: string[] = [];
  let chars = 0;
  let count = 0;
  let partial = false;
  let more = 0;
  const secure: Array<[number, number, number, number]> = [];
  const frames: FrameRect[] = [];

  const visit = (el: Element, depth: number) => {
    if (el.id === FOVEO_ROOT_ID) return;
    if (!isVisible(el)) {
      if (getComputedStyle(el).display !== 'contents') return;
    }
    if (args.rects && isSecure(el)) secure.push(rectOf(el));
    if (args.rects && el instanceof HTMLIFrameElement) frames.push({ src: el.src || 'about:srcdoc', rect: rectOf(el) });
    const role = roleOf(el);
    const named = () => nameOf(el, 80) !== '';
    let include = INTERACTIVE.has(role) ||
      ['heading', 'dialog', 'alertdialog', 'alert', 'status'].includes(role) ||
      (CONTEXT.has(role) && named());
    let line = '';
    if (include) {
      if (find) {
        const hay = nameOf(el, 200).toLowerCase();
        include = hay.includes(find);
      }
      if (include) line = describe(el, role);
    } else if (args.detail === 'full' && !find) {
      const own = Array.from(el.childNodes).filter((n) => n.nodeType === Node.TEXT_NODE).map((n) => n.textContent).join(' ');
      const text = clean(own, 100);
      if (text.length > 1) {
        include = true;
        line = `text "${safe(text)}"`;
      }
    } else if (find && !INTERACTIVE.has(role)) {
      const own = Array.from(el.childNodes).filter((n) => n.nodeType === Node.TEXT_NODE).map((n) => n.textContent).join(' ');
      if (own.toLowerCase().includes(find)) {
        include = true;
        line = `text "${safe(clean(own, 100))}" [${refText(register(el))}]`;
      }
    }
    if (include) {
      const text = `${'  '.repeat(Math.min(depth, 6))}${line}`;
      if (chars + text.length + 1 > args.maxChars) {
        partial = true;
        more += 1;
      } else {
        lines.push(text);
        chars += text.length + 1;
        count += 1;
      }
    }
    // Interactive leaves (buttons, links, fields) do not need their insides listed.
    if (include && INTERACTIVE.has(role) && role !== 'iframe' && !['listbox', 'combobox'].includes(role)) return;
    if (role === 'combobox' && el instanceof HTMLSelectElement) return;
    for (const kid of composedChildren(el)) visit(kid, include ? depth + 1 : depth);
  };

  if (root instanceof Document) {
    for (const kid of composedChildren(root)) visit(kid, 0);
  } else {
    visit(root, 0);
  }
  if (more) lines.push(`… ${more} more not shown. Narrow with find or scope.`);
  return {
    ok: true, outline: lines.join('\n'), partial, count, ...base,
    ...(args.rects ? { secure, frames } : {}),
  };
}

export function rectForRef(ref: string): [number, number, number, number] | undefined {
  const found = byRef(ref);
  return found.ok ? rectOf(found.el) : undefined;
}
