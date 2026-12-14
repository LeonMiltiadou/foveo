import type { RedactionBox } from '../shared/types';

// A redaction hides pixels; this hides the same text from the prompt. Anything a
// box covers on the page (text, form values, link targets, labels) is replaced
// with [REDACTED] wherever it shows up in the pin payload or copied prompt.

export const REDACTED = '[REDACTED]';

const ATTRIBUTES = ['href', 'src', 'value', 'title', 'alt', 'aria-label', 'placeholder'];

interface Rect { left: number; top: number; right: number; bottom: number }

function viewportBoxes(redactions: RedactionBox[]): Rect[] {
  return redactions.map(box => {
    const left = box.x - window.scrollX;
    const top = box.y - window.scrollY;
    return { left, top, right: left + box.width, bottom: top + box.height };
  });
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

/** Text the redaction boxes cover on the live page, longest first. */
export function collectRedactedText(redactions: RedactionBox[], host?: Element | null): string[] {
  if (!redactions.length || !document.body) return [];
  const boxes = viewportBoxes(redactions);
  const found = new Set<string>();
  const add = (value: string | null | undefined, min = 4) => {
    const text = value?.trim();
    if (text && text.length >= min) found.add(text);
  };

  // 1. Visible words: a word counts when most of it sits under a box.
  const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
  const range = document.createRange();
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    const parent = node.parentElement;
    if (!parent || (host && host.contains(parent)) || !node.nodeValue?.trim()) continue;
    if (!boxes.some(box => overlap(parent.getBoundingClientRect(), box) > 0)) continue;
    const text = node.nodeValue;
    let run: { start: number; end: number } | null = null;
    const flush = () => {
      if (!run) return;
      add(text.slice(run.start, run.end));
      run = null;
    };
    for (const match of text.matchAll(/\S+/g)) {
      const start = match.index ?? 0;
      const end = start + match[0].length;
      range.setStart(node, start);
      range.setEnd(node, end);
      const hidden = [...range.getClientRects()].some(rect => covered(rect, boxes) >= 0.5);
      if (hidden) {
        // Single words count when they look like data, not prose ("the", "Your").
        if (match[0].length >= 6 || /\d/.test(match[0])) add(match[0]);
        run = run ? { start: run.start, end } : { start, end };
      } else {
        flush();
      }
    }
    flush();
  }

  // 2. Elements mostly under a box: form values and the attributes that carry text.
  for (const el of document.body.querySelectorAll('*')) {
    if (host && (el === host || host.contains(el))) continue;
    const rect = el.getBoundingClientRect();
    if (!rect.width || !rect.height || covered(rect, boxes) < 0.6) continue;
    if (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement || el instanceof HTMLSelectElement) {
      add(el.value);
    }
    for (const name of ATTRIBUTES) add(el.getAttribute(name));
    for (const attr of el.attributes) {
      if (attr.name.startsWith('data-') && !attr.name.startsWith('data-fvo')) add(attr.value);
    }
  }

  return [...found].sort((a, b) => b.length - a.length);
}

function escapeRegExp(text: string): string {
  return text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

/** Replace every covered value (and its URL-encoded form) with [REDACTED]. */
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
