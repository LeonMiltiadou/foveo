import type { PlacedPin, RedactionBox, ViewPosition } from '../shared/types';

// A redaction hides pixels; this hides the same text from the prompt. Anything a
// box covers on the page (text, form values, link targets, labels) is replaced
// with [REDACTED] wherever it shows up in the pin payload or copied prompt.

export const REDACTED = '[REDACTED]';

const ATTRIBUTES = ['href', 'src', 'value', 'title', 'alt', 'aria-label', 'placeholder'];

export interface RedactionCollection {
  /** Longer covered values (>= 4 chars): scrubbed everywhere in exported payloads. */
  global: string[];
  /** Covered short values (1..3 chars): scrubbed cleanly on token/field boundaries in pin context. */
  short: string[];
}

interface Rect { left: number; top: number; right: number; bottom: number }

function viewportBox(box: RedactionBox): Rect {
  if (box.positioning === 'fixed' && box.viewportX !== undefined && box.viewportY !== undefined) {
    return {
      left: box.viewportX,
      top: box.viewportY,
      right: box.viewportX + box.width,
      bottom: box.viewportY + box.height,
    };
  }
  const left = box.x - window.scrollX;
  const top = box.y - window.scrollY;
  return { left, top, right: left + box.width, bottom: top + box.height };
}

function viewportBoxes(redactions: RedactionBox[]): Rect[] {
  return redactions.map(viewportBox);
}

function overlap(a: Rect, b: Rect): number {
  const width = Math.min(a.right, b.right) - Math.max(a.left, b.left);
  const height = Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top);
  return width > 0 && height > 0 ? width * height : 0;
}

/** Share of `rect` hidden by any box, 0..1. */
function covered(rect: Rect, boxes: Rect[]): number {
  const area = (rect.right - rect.left) * (rect.bottom - rect.top);
  if (area <= 0) return 0;
  return Math.min(1, boxes.reduce((sum, box) => sum + overlap(rect, box), 0) / area);
}

function sortLongestFirst(values: Iterable<string>): string[] {
  return [...new Set(values)].sort((a, b) => b.length - a.length);
}

export function mergeRedactionCollections(...collections: RedactionCollection[]): RedactionCollection {
  const global = new Set<string>();
  const short = new Set<string>();
  for (const col of collections) {
    for (const v of col.global) global.add(v);
    for (const v of col.short) short.add(v);
  }
  return { global: sortLongestFirst(global), short: sortLongestFirst(short) };
}

/** Detect whether a drawn viewport rectangle sits over a fixed or sticky element. */
export function detectRedactionPositioning(
  vx: number,
  vy: number,
  width: number,
  height: number,
  host?: Element | null,
): 'document' | 'fixed' | 'sticky' {
  if (typeof document.elementsFromPoint !== 'function') return 'document';
  const points: Array<[number, number]> = [
    [vx + width / 2, vy + height / 2],
    [vx + Math.min(4, width / 4), vy + Math.min(4, height / 4)],
    [vx + width - Math.min(4, width / 4), vy + height - Math.min(4, height / 4)],
  ];
  let sawSticky = false;
  for (const [px, py] of points) {
    const stack = document.elementsFromPoint(px, py);
    for (const startEl of stack) {
      if (host && (startEl === host || host.contains(startEl))) continue;
      let cur: Element | null = startEl;
      while (cur && cur !== document.documentElement) {
        const pos = getComputedStyle(cur).position;
        if (pos === 'fixed') return 'fixed';
        if (pos === 'sticky') sawSticky = true;
        cur = cur.parentElement;
      }
      break;
    }
  }
  return sawSticky ? 'sticky' : 'document';
}

/** Whether every redaction's pixel projection can be established for an older saved view. */
export function canVerifyRedactionsForView(view: ViewPosition, redactions: RedactionBox[]): boolean {
  for (const box of redactions) {
    if (box.drawnView) {
      if (
        view.viewport.width !== box.drawnView.viewport.width ||
        view.viewport.height !== box.drawnView.viewport.height
      ) {
        return false;
      }
      if (
        box.positioning === 'sticky' &&
        (Math.abs(view.scrollX - box.drawnView.scrollX) > 2 || Math.abs(view.scrollY - box.drawnView.scrollY) > 2)
      ) {
        return false;
      }
    }
  }
  return true;
}

/** Collect covered text (both >= 4-char global strings and 1..3-char short values) on the live page. */
export function collectRedactionMatches(redactions: RedactionBox[], host?: Element | null): RedactionCollection {
  if (!redactions.length || !document.body) return { global: [], short: [] };
  const boxes = viewportBoxes(redactions);
  const global = new Set<string>();
  const short = new Set<string>();

  const add = (value: string | null | undefined, allowShort = false) => {
    const text = value?.trim();
    if (!text) return;
    if (text.length >= 4) global.add(text);
    else if (allowShort) short.add(text);
  };

  // 1. Visible words & contiguous runs, including adjacent inline text nodes under one box.
  const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
  const range = document.createRange();
  let inlineContainer: Element | null = null;
  let inlineParts: string[] = [];
  const flushInline = () => {
    if (inlineParts.length > 1) {
      const joined = inlineParts.join('').trim();
      add(joined, true);
      const spaced = inlineParts.join(' ').replace(/\s+/g, ' ').trim();
      add(spaced, true);
    }
    inlineParts = [];
    inlineContainer = null;
  };

  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    const parent = node.parentElement;
    if (!parent || (host && host.contains(parent)) || !node.nodeValue?.trim()) continue;
    if (!boxes.some(box => overlap(parent.getBoundingClientRect(), box) > 0)) {
      flushInline();
      continue;
    }
    const text = node.nodeValue;
    let run: { start: number; end: number } | null = null;
    let coveredAllInNode = true;
    let anyCoveredInNode = false;
    const flush = () => {
      if (!run) return;
      const slice = text.slice(run.start, run.end);
      add(slice, true);
      run = null;
    };
    for (const match of text.matchAll(/\S+/g)) {
      const start = match.index ?? 0;
      const end = start + match[0].length;
      range.setStart(node, start);
      range.setEnd(node, end);
      const hidden = [...range.getClientRects()].some(rect => covered(rect, boxes) >= 0.5);
      if (hidden) {
        anyCoveredInNode = true;
        if (match[0].length >= 6 || /\d/.test(match[0])) add(match[0], true);
        run = run ? { start: run.start, end } : { start, end };
      } else {
        coveredAllInNode = false;
        flush();
      }
    }
    flush();

    if (anyCoveredInNode && coveredAllInNode) {
      const block = closestBlock(parent);
      if (block !== inlineContainer) flushInline();
      inlineContainer = block;
      inlineParts.push(text);
    } else {
      flushInline();
    }
  }
  flushInline();

  // 2. Elements mostly under a box: full text (catches split inline spans & short codes), form values, attributes.
  for (const el of document.body.querySelectorAll('*')) {
    if (host && (el === host || host.contains(el))) continue;
    const rect = el.getBoundingClientRect();
    if (!rect.width || !rect.height || covered(rect, boxes) < 0.6) continue;
    const text = el.textContent?.replace(/\s+/g, ' ').trim();
    if (text && text.length <= 200) add(text, true);
    if (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement || el instanceof HTMLSelectElement) {
      add(el.value, true);
    }
    for (const name of ATTRIBUTES) add(el.getAttribute(name), true);
    for (const attr of el.attributes) {
      if (attr.name.startsWith('data-') && !attr.name.startsWith('data-fvo')) add(attr.value, true);
    }
  }

  return { global: sortLongestFirst(global), short: sortLongestFirst(short) };
}

function closestBlock(el: Element): Element | null {
  let cur: Element | null = el;
  while (cur && cur !== document.body) {
    const display = getComputedStyle(cur).display;
    if (display && !display.startsWith('inline')) return cur;
    cur = cur.parentElement;
  }
  return document.body;
}

/** Text the redaction boxes cover on the live page, longest first. */
export function collectRedactedText(redactions: RedactionBox[], host?: Element | null): string[] {
  return collectRedactionMatches(redactions, host).global;
}

/** Collect text from already-saved pins whose bounding box is covered by `redactions`. */
export function collectCoveredPinMatches(pins: Array<{ placed: PlacedPin }>, redactions: RedactionBox[]): RedactionCollection {
  if (!pins.length || !redactions.length) return { global: [], short: [] };
  const global = new Set<string>();
  const short = new Set<string>();
  const add = (value: string | null | undefined) => {
    const text = value?.trim();
    if (!text) return;
    if (text.length >= 4) global.add(text);
    else short.add(text);
  };
  for (const { placed } of pins) {
    if (isPlacedPinCovered(placed, redactions)) {
      add(placed.element.text);
      for (const child of placed.element.elements ?? []) add(child.text);
    }
  }
  return { global: sortLongestFirst(global), short: sortLongestFirst(short) };
}

function isPlacedPinCovered(placed: PlacedPin, redactions: RedactionBox[]): boolean {
  const b = placed.element.boundingBox;
  if (!b.width || !b.height) return false;
  const pinViewportRect: Rect = { left: b.x, top: b.y, right: b.x + b.width, bottom: b.y + b.height };
  const pinDocRect: Rect = {
    left: b.x + placed.scrollX,
    top: b.y + placed.scrollY,
    right: b.x + b.width + placed.scrollX,
    bottom: b.y + b.height + placed.scrollY,
  };
  const projectedBoxes: Rect[] = redactions.map(box => {
    if (box.positioning === 'fixed' && box.viewportX !== undefined && box.viewportY !== undefined) {
      return {
        left: box.viewportX + placed.scrollX,
        top: box.viewportY + placed.scrollY,
        right: box.viewportX + box.width + placed.scrollX,
        bottom: box.viewportY + box.height + placed.scrollY,
      };
    }
    return { left: box.x, top: box.y, right: box.x + box.width, bottom: box.y + box.height };
  });
  return covered(pinDocRect, projectedBoxes) >= 0.5 || covered(pinViewportRect, viewportBoxes(redactions)) >= 0.5;
}

function escapeRegExp(text: string): string {
  return text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

/** Replace every covered >= 4-char value (and its URL-encoded form) with [REDACTED]. */
export function scrubText(text: string, secrets: string[]): string {
  if (!secrets.length || !text) return text;
  let out = text;
  for (const secret of secrets) {
    for (const form of new Set([secret, encodeURIComponent(secret), secret.replace(/\s+/g, ' ')])) {
      if (form.length < 4) continue;
      out = out.replace(new RegExp(escapeRegExp(form), 'g'), REDACTED);
    }
  }
  return out;
}

/** Replace short (1..3 char) covered values on exact/word boundaries so prose & selectors stay intact. */
function scrubShortInText(text: string, shortSecrets: string[]): string {
  if (!shortSecrets.length || !text) return text;
  let out = text;
  const trimmed = out.trim();
  if (shortSecrets.includes(trimmed)) return REDACTED;
  for (const secret of shortSecrets) {
    if (!secret) continue;
    const re = new RegExp(`(?<![A-Za-z0-9_-])${escapeRegExp(secret)}(?![A-Za-z0-9_-])`, 'g');
    out = out.replace(re, REDACTED);
  }
  return out;
}

/** Replace short covered values only inside text nodes and sensitive attribute values of an HTML snippet. */
function scrubShortInHtml(html: string, shortSecrets: string[], fullyCovered: boolean): string {
  if (!html) return html;
  let out = html;
  if (fullyCovered) {
    out = out.replace(/>([^<>]+)</g, (_, inner: string) => (inner.trim() ? `>${REDACTED}<` : `>${inner}<`));
    for (const attr of ATTRIBUTES) {
      out = out.replace(
        new RegExp(`(\\b${attr}\\s*=\\s*)(["'])([^"']*)\\2`, 'gi'),
        (_, prefix: string, quote: string, val: string) => (val.trim() ? `${prefix}${quote}${REDACTED}${quote}` : `${prefix}${quote}${val}${quote}`),
      );
    }
  }
  if (!shortSecrets.length) return out;
  out = out.replace(/>([^<>]+)</g, (_, inner: string) => `>${scrubShortInText(inner, shortSecrets)}<`);
  for (const attr of ATTRIBUTES) {
    out = out.replace(
      new RegExp(`(\\b${attr}\\s*=\\s*)(["'])([^"']*)\\2`, 'gi'),
      (_, prefix: string, quote: string, val: string) => `${prefix}${quote}${scrubShortInText(val, shortSecrets)}${quote}`,
    );
  }
  return out;
}

/** Scrub every string inside a JSON-like value. Numbers and shapes stay as they were. */
export function scrubDeep<T>(value: T, secrets: string[]): T {
  if (!secrets.length) return value;
  if (typeof value === 'string') return scrubText(value, secrets) as T;
  if (Array.isArray(value)) return value.map(item => scrubDeep(item, secrets)) as T;
  if (value && typeof value === 'object') {
    const out: Record<string, unknown> = {};
    for (const [key, item] of Object.entries(value)) out[key] = scrubDeep(item, secrets);
    return out as T;
  }
  return value;
}

/** Scrub a placed pin's exported element context using both global and short/covered redactions. */
export function scrubPlacedPin(
  placed: PlacedPin,
  redactions: RedactionBox[],
  collection: RedactionCollection,
): PlacedPin {
  if (!redactions.length && !collection.global.length && !collection.short.length) return placed;
  const scrubbed = scrubDeep(placed, collection.global);
  const fullyCovered = isPlacedPinCovered(placed, redactions);
  const el = { ...scrubbed.element };
  if (fullyCovered && el.text.trim()) {
    el.text = REDACTED;
  } else if (collection.short.length && el.text) {
    el.text = scrubShortInText(el.text, collection.short);
  }
  if (el.outerHtml && (fullyCovered || collection.short.length)) {
    el.outerHtml = scrubShortInHtml(el.outerHtml, collection.short, fullyCovered);
  }
  if (el.elements && (fullyCovered || collection.short.length)) {
    el.elements = el.elements.map(child => ({
      ...child,
      text: fullyCovered && child.text.trim() ? REDACTED : scrubShortInText(child.text, collection.short),
    }));
  }
  return { ...scrubbed, element: el };
}
