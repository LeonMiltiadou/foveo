import { expect, test } from '@playwright/test';
import { regexOf, textMatches } from '../../packages/extension/src/hands/match';
import { linearRegex } from '../../packages/extension/src/hands/regex';

// Foveo for Chrome tests match regex on its own linear-time matcher. It must agree with a JavaScript /i
// RegExp wherever both run, and finish quickly on the patterns that make a RegExp backtrack for minutes.

const PATTERNS = [
  'abc', '^abc$', 'a.c', 'a|b|cd', '^(a|ab)(c|bcd)(d*)$', 'colou?r', '\\d+', '^\\d{3}-\\d{4}$', '\\bcat\\b', '\\Bat',
  '[a-c]+', '[^a-c ]+', '[\\d_]+', '[\\w.-]+@[\\w-]+\\.\\w+', 'x*', 'a{2,3}', 'a{2,}', 'a{0,2}?b', '.*?c', 'a+?',
  '(?:ab)+', '(?<word>\\w+) \\w+', '\\$\\d+(\\.\\d\\d)?', 'é', 'ÉT', '\\u0041', '\\x41', '[{}]', 'a{', 'a{,2}',
  '^$', '\\s+', '\\S+', '\\W', 'h.llo w', 'order #\\d+', '^.*$', '(a|b)?c', '[-a]', '[a-]', '[\\b]', '\\/path\\/',
];
const TEXTS = [
  '', 'abc', 'ABC', 'xabcx', 'abbcd', 'color colour', 'call 555-1234 now', 'the cat scattered', 'aaaa', 'aab',
  'b', 'cab', 'Hello World', 'order #42 shipped', 'mail me@example.com', 'price $3.50 or $4', 'été', 'x\ny',
  'a-b_c', '{x}', 'a{,2}', 'café ÉTÉ', '/path/to', '   ', 'abcabc', 'aaab', 'ac bc c',
];

test('the linear matcher agrees with a JavaScript RegExp', () => {
  for (const pattern of PATTERNS) {
    const linear = linearRegex(pattern);
    expect(linear, pattern).toBeDefined();
    const native = new RegExp(pattern, 'gi');
    for (const text of TEXTS) {
      const want = [...text.matchAll(native)].filter((m) => m[0]).map((m) => ({ start: m.index ?? 0, length: m[0].length }));
      expect(linear!.find(text), `${pattern} on ${JSON.stringify(text)}`).toEqual(want);
      expect(linear!.test(text), `${pattern} test on ${JSON.stringify(text)}`).toBe(new RegExp(pattern, 'i').test(text));
    }
  }
});

test('patterns that make a RegExp backtrack finish at once', () => {
  const started = Date.now();
  // Overlapping quantifiers outside a group: polynomial with many quantifiers, exponential with optional ones.
  expect(textMatches(`${'a'.repeat(40)}!`, '^a+a+a+a+a+a+a+a+a+a+b$', 'regex')).toBe(false);
  expect(textMatches('a'.repeat(30), `${'a?'.repeat(30)}${'a'.repeat(30)}$`, 'regex')).toBe(true);
  expect(textMatches(`${'a'.repeat(20_000)}!`, '^.*.*.*.*x$', 'regex')).toBe(false);
  expect(textMatches(`${'ab'.repeat(10_000)}`, '(?:a|b)*c', 'regex')).toBe(false);
  expect(Date.now() - started).toBeLessThan(5_000);
});

test('refused and unreadable patterns match nothing', () => {
  for (const pattern of ['(a+)+$', '(a|aa)*', '(\\w)\\1', '(?=a)a', '(?<!a)b', '(?i)a', '[z-a]', 'a**', '(', 'x'.repeat(201)]) {
    expect(regexOf(pattern), pattern).toBeUndefined();
    expect(textMatches('aaa', pattern, 'regex'), pattern).toBe(false);
  }
  // {n,m} copies its body: a pattern too large to compile is refused, never slow.
  expect(regexOf('(?:abcdefghij){900}')).toBeUndefined();
});
