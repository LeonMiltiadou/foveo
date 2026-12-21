// Text as a person reads it, the same rules Foveo for Mac uses (HandsText.normalize): NFKC, invisible
// direction and zero-width marks dropped, no-break and thin spaces read as spaces, spaces collapsed within
// each line (line breaks kept), ends trimmed, case folded. Then the four match modes of the schema.

import type { Expect, Match, Target, Wanted } from './generated';
import { linearRegex, type LinearRegex } from './regex';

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

/**
 * A number as written: groups of three split by a separator (, . ' ’ or a space, no-break and thin spaces
 * included) with an optional decimal part, or plain digits with one. The same rule as Foveo for Mac
 * (HandsText.numbers), so "Items 1 2" holds two numbers and 3,5 is three and a half.
 */
const NUMBER = /-?\d{1,3}(?:[,.'\u2019 \u00A0\u2007\u2009\u202F]\d{3})+(?:[.,]\d+)?|-?\d+(?:[.,]\d+)?/g;
const GROUP = /[,.'\u2019 \u00A0\u2007\u2009\u202F]/;

/** One number in one form: group separators dropped, the decimal part after a full stop, zeros trimmed. */
export function canonicalNumber(token: string): string {
  let text = token.replace('\u2212', '-');
  const negative = text.startsWith('-');
  if (negative) text = text.slice(1);
  let whole = text;
  let fraction = '';
  // The last separator is the decimal point when what follows it is not a group of three (4,857.5 and 3,5).
  let last = -1;
  for (let i = text.length - 1; i >= 0; i -= 1) if (GROUP.test(text[i])) { last = i; break; }
  if (last >= 0) {
    const after = text.slice(last + 1);
    if (after.length !== 3 && (text[last] === '.' || text[last] === ',')) {
      whole = text.slice(0, last);
      fraction = after;
    }
  }
  whole = whole.replace(/\D/g, '').replace(/^0+/, '');
  fraction = fraction.replace(/0+$/, '');
  return (negative ? '-' : '') + (whole || '0') + (fraction ? `.${fraction}` : '');
}

/** Every number written in the text, each in one form (`digits`), with where it sits. */
export function numbersIn(text: string): Array<{ digits: string; index: number; length: number }> {
  const out: Array<{ digits: string; index: number; length: number }> = [];
  for (const found of text.replace(/\u2212/g, '-').matchAll(NUMBER)) {
    out.push({ digits: canonicalNumber(found[0]), index: found.index ?? 0, length: found[0].length });
  }
  return out;
}

/** The first number in what was asked for, in that form. */
export const wantedNumber = (text: string) => numbersIn(normalizeText(text))[0]?.digits;

/**
 * Patterns Foveo refuses: those that can run for minutes on a short string elsewhere (a quantified group that
 * holds a quantifier or an alternation, (a+)+ or (a|aa)*, and back-references), and look-arounds and inline
 * flags, which the linear-time matcher does not read. The same rule as Foveo for Mac.
 */
export function runaway(pattern: string): boolean {
  // Read group by group, however deep, so extra parentheses (^((a+))+$) hide nothing.
  const p = pattern;
  const groups: boolean[] = []; // per open group: holds a quantifier or an alternation, at any depth
  let i = 0;
  while (i < p.length) {
    const c = p[i];
    if (c === '\\') {
      // A back-reference, or an octal escape (\012) that reads like one.
      if (i + 1 < p.length && (/[1-9]/.test(p[i + 1]) || p[i + 1] === 'k' || (p[i + 1] === '0' && /[0-9]/.test(p[i + 2] ?? '')))) return true;
      i += 2;
      continue;
    }
    if (c === '[') {
      i += 1;
      while (i < p.length && p[i] !== ']') i += p[i] === '\\' ? 2 : 1;
      i += 1;
      continue;
    }
    if (c === '(') {
      groups.push(false);
      i += 1;
      // (?: and (?<name> only: the group's kind, never a quantifier.
      if (p[i] === '?') {
        i += 1;
        if (p[i] === ':') i += 1;
        else if (p[i] === '<' && /[A-Za-z_]/.test(p[i + 1] ?? '')) {
          while (i < p.length && p[i] !== '>') i += 1;
          i += 1;
        } else return true;
      }
      continue;
    }
    if (c === ')') {
      const risky = groups.pop() ?? false;
      i += 1;
      const repeated = i < p.length && '+*{'.includes(p[i]);
      if (risky && repeated) return true;
      if (groups.length) groups[groups.length - 1] = groups[groups.length - 1] || risky || repeated || p[i] === '?';
      continue;
    }
    if ('+*?{|'.includes(c) && groups.length) groups[groups.length - 1] = true;
    i += 1;
  }
  return false;
}

/** The most text a regular expression is tested against. */
const REGEX_TEXT = 20_000;

const compiled = new Map<string, LinearRegex | undefined>();

/**
 * A regular expression from match regex (case-insensitive), or undefined when it is too long, refused, or
 * does not compile. It runs on a linear-time matcher, never a native RegExp: nothing on a page can interrupt a
 * RegExp that backtracks, so a check's deadline could not stop one.
 */
export function regexOf(pattern: string): LinearRegex | undefined {
  if (pattern.length > 200 || runaway(pattern)) return undefined;
  if (compiled.has(pattern)) return compiled.get(pattern);
  let made: LinearRegex | undefined;
  try {
    new RegExp(pattern, 'i'); // the JavaScript syntax rules; compiling runs nothing
    made = linearRegex(pattern);
  } catch {
    made = undefined;
  }
  if (compiled.size > 64) compiled.clear();
  compiled.set(pattern, made);
  return made;
}

/**
 * Whether what is there (`have`) matches what was asked for (`want`). `names`: contains works either way
 * round (a name inside the wanted words, or around them), as a target's name does; otherwise the wanted text
 * must be inside what is there, as a check's text is.
 */
export function textMatches(have: string, want: string, mode: Match = 'contains', names = false): boolean {
  if (mode === 'regex') {
    // Never a prefix: cutting the text would make up an end for $ to match. Longer text is not read, so it
    // never matches (and the check says so instead of passing on part of it).
    const text = normalizeText(have);
    return text.length <= REGEX_TEXT && (regexOf(want)?.test(text) ?? false);
  }
  const h = normalizeText(have);
  const w = normalizeText(want);
  if (mode === 'exact') return h === w;
  if (mode === 'word') {
    if (!w) return false;
    const isWordCodePoint = (cp: number | undefined) => cp !== undefined && /[\p{L}\p{N}]/u.test(String.fromCodePoint(cp));
    const codePointBefore = (text: string, index: number): number | undefined => {
      if (index <= 0) return undefined;
      const prev = text.charCodeAt(index - 1);
      if (prev >= 0xdc00 && prev <= 0xdfff && index >= 2) {
        const lead = text.charCodeAt(index - 2);
        if (lead >= 0xd800 && lead <= 0xdbff) return text.codePointAt(index - 2);
      }
      return prev;
    };
    for (let at = h.indexOf(w); at >= 0; at = h.indexOf(w, at + 1)) {
      const before = codePointBefore(h, at);
      const after = at + w.length < h.length ? h.codePointAt(at + w.length) : undefined;
      if (!isWordCodePoint(before) && !isWordCodePoint(after)) return true;
    }
    return false;
  }
  if (mode === 'number') {
    const wanted = wantedNumber(w);
    return wanted !== undefined && numbersIn(h).some((n) => n.digits === wanted);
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
