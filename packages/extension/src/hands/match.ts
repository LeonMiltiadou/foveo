// Text as a person reads it, the same rules Foveo for Mac uses (HandsText.normalize): NFKC, invisible
// direction and zero-width marks dropped, no-break and thin spaces read as spaces, spaces collapsed within
// each line (line breaks kept), ends trimmed, case folded. Then the four match modes of the schema.

import type { Expect, Match, Target, Wanted } from './generated';

const MARKS = /[\u061C\u200B-\u200F\u202A-\u202E\u2066-\u2069\uFEFF]/g;
const SPACES = /[\u00A0\u2007\u2009\u202F]/g;

export function normalizeText(text: string): string {
  return text
    .normalize('NFKC')
    .replace(MARKS, '')
    .replace(SPACES, ' ')
    .replace(/\r\n?/g, '\n')
    .split('\n')
    .map((line) => line.replace(/[^\S\n]+/g, ' ').trim())
    .join('\n')
    .trim()
    .toLowerCase();
}

/** Group separators a number may carry: 4,857 and 4.857 and 4 857 read as 4857. */
const SEPARATORS = /[,.'\u2009\u202F\u00A0 ]/g;
const NUMBER = /-?\d(?:[\d,.'\u2009\u202F\u00A0 ]*\d)?/g;

/** The digits of a number with its group separators dropped (and its sign kept). */
export const digitsOf = (text: string) => text.replace(SEPARATORS, '');

/** Every number written in the text, as digits. */
export function numbersIn(text: string): Array<{ digits: string; index: number; length: number }> {
  const out: Array<{ digits: string; index: number; length: number }> = [];
  for (const found of text.matchAll(NUMBER)) out.push({ digits: digitsOf(found[0]), index: found.index ?? 0, length: found[0].length });
  return out;
}

const compiled = new Map<string, RegExp | undefined>();

/** A regular expression from match regex, or undefined when it is too long or does not compile. */
export function regexOf(pattern: string, flags = 'i'): RegExp | undefined {
  if (pattern.length > 200) return undefined;
  const key = `${flags}/${pattern}`;
  if (compiled.has(key)) return compiled.get(key);
  let made: RegExp | undefined;
  try {
    made = new RegExp(pattern, flags);
  } catch {
    made = undefined;
  }
  if (compiled.size > 64) compiled.clear();
  compiled.set(key, made);
  return made;
}

/**
 * Whether what is there (`have`) matches what was asked for (`want`). `names`: contains works either way
 * round (a name inside the wanted words, or around them), as a target's name does; otherwise the wanted text
 * must be inside what is there, as a check's text is.
 */
export function textMatches(have: string, want: string, mode: Match = 'contains', names = false): boolean {
  if (mode === 'regex') return regexOf(want)?.test(normalizeText(have)) ?? false;
  const h = normalizeText(have);
  const w = normalizeText(want);
  if (mode === 'exact') return h === w;
  if (mode === 'number') {
    const wanted = digitsOf(w);
    return /\d/.test(wanted) && numbersIn(h).some((n) => n.digits === wanted);
  }
  if (!w) return h === '';
  if (h.includes(w)) return true;
  return names && h.length >= 2 && w.includes(h);
}

/** An exact match after normalizing: preferred over a partial one when a name resolves. */
export const sameText = (have: string, want: string) => normalizeText(have) === normalizeText(want);

/** Edit distance, stopping once it passes `limit` (returns limit + 1 then). */
export function editDistance(a: string, b: string, limit = 2): number {
  if (Math.abs(a.length - b.length) > limit) return limit + 1;
  let prev = Array.from({ length: b.length + 1 }, (_, i) => i);
  for (let i = 1; i <= a.length; i += 1) {
    const row = [i];
    let best = i;
    for (let j = 1; j <= b.length; j += 1) {
      row[j] = Math.min(prev[j] + 1, row[j - 1] + 1, prev[j - 1] + (a[i - 1] === b[j - 1] ? 0 : 1));
      best = Math.min(best, row[j]);
    }
    if (best > limit) return limit + 1;
    prev = row;
  }
  return prev[b.length];
}

/** What a name, value or text target asked for, as a failed step reports it. A ref target asks for nothing new. */
export function wantedOf(target: Target): Wanted | undefined {
  if ('ref' in target) return undefined;
  if ('text' in target) return { text: target.text.slice(0, 200) };
  if ('value' in target) return { role: target.role.slice(0, 64), value: target.value.slice(0, 200) };
  return { role: target.role.slice(0, 64), name: target.name.slice(0, 200) };
}

/** How long a check may take to come true: within_ms (3 seconds by default, at most 10). */
export const withinOf = (expect: Expect | undefined) => Math.min(Math.max(0, expect?.within_ms ?? 3000), 10_000);
