/**
 * A linear-time regular expression matcher for match regex. A native RegExp can backtrack for minutes on a
 * short string (^a+a+a+a+b$), and nothing on the page can interrupt it; this one tries every way at once
 * (a Pike VM), so its work grows with the text times the pattern and never more. It is case-insensitive and
 * reads the JavaScript syntax without look-arounds or back-references (Foveo refuses those anyway).
 */

type Inst =
  | { op: 'char'; test: (c: number) => boolean }
  | { op: 'split'; x: number; y: number }
  | { op: 'jmp'; x: number }
  | { op: 'assert'; kind: '^' | '$' | 'b' | 'B' }
  | { op: 'match' };

type Node =
  | { t: 'char'; test: (c: number) => boolean }
  | { t: 'assert'; kind: '^' | '$' | 'b' | 'B' }
  | { t: 'seq'; items: Node[] }
  | { t: 'alt'; items: Node[] }
  | { t: 'repeat'; node: Node; min: number; max: number; lazy: boolean };

/** The most instructions a pattern may compile to: {n,m} copies its body. */
const MAX_PROGRAM = 1_000;

class Unsupported extends Error {}

const isWord = (c: number) => (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c === 95;
const isDigit = (c: number) => c >= 48 && c <= 57;
const isSpace = (c: number) =>
  (c >= 9 && c <= 13) || c === 32 || c === 0xa0 || c === 0x1680 || (c >= 0x2000 && c <= 0x200a) ||
  c === 0x2028 || c === 0x2029 || c === 0x202f || c === 0x205f || c === 0x3000 || c === 0xfeff;
const isLineEnd = (c: number) => c === 10 || c === 13 || c === 0x2028 || c === 0x2029;

/** Case folding as a JavaScript /i RegExp without u does it: upper case, one unit, never non-ASCII to ASCII. */
function canon(c: number): number {
  const up = String.fromCharCode(c).toUpperCase();
  if (up.length !== 1) return c;
  const u = up.charCodeAt(0);
  return c >= 128 && u < 128 ? c : u;
}

/** A set test that ignores case: the unit itself, or another unit that folds to the same one. */
function folded(test: (c: number) => boolean): (c: number) => boolean {
  return (c) => {
    if (test(c)) return true;
    const up = canon(c);
    if (up !== c && test(up)) return true;
    const low = String.fromCharCode(c).toLowerCase();
    return low.length === 1 && low.charCodeAt(0) !== c && canon(low.charCodeAt(0)) === up && test(low.charCodeAt(0));
  };
}

class Parser {
  i = 0;
  constructor(private readonly p: string) {}

  parse(): Node {
    const node = this.alt();
    if (this.i < this.p.length) throw new Unsupported();
    return node;
  }

  private alt(): Node {
    const items = [this.seq()];
    while (this.p[this.i] === '|') {
      this.i += 1;
      items.push(this.seq());
    }
    return items.length === 1 ? items[0] : { t: 'alt', items };
  }

  private seq(): Node {
    const items: Node[] = [];
    while (this.i < this.p.length && this.p[this.i] !== '|' && this.p[this.i] !== ')') items.push(this.repeat());
    return { t: 'seq', items };
  }

  private repeat(): Node {
    const atom = this.atom();
    const bounds = this.quantifier();
    if (!bounds) return atom;
    if (atom.t === 'assert') throw new Unsupported();
    const lazy = this.p[this.i] === '?';
    if (lazy) this.i += 1;
    if (this.quantifierAhead()) throw new Unsupported();
    return { t: 'repeat', node: atom, min: bounds[0], max: bounds[1], lazy };
  }

  private quantifierAhead(): boolean {
    const save = this.i;
    const found = this.quantifier() !== undefined;
    this.i = save;
    return found;
  }

  /** [min, max] (max -1 for no limit) when a quantifier starts here. A { that is not one is a plain brace. */
  private quantifier(): [number, number] | undefined {
    const c = this.p[this.i];
    if (c === '*') return (this.i += 1), [0, -1];
    if (c === '+') return (this.i += 1), [1, -1];
    if (c === '?') return (this.i += 1), [0, 1];
    if (c !== '{') return undefined;
    const m = /^\{(\d+)(,(\d*))?\}/.exec(this.p.slice(this.i));
    if (!m) return undefined;
    this.i += m[0].length;
    const min = Number(m[1]);
    const max = m[2] === undefined ? min : m[3] === '' ? -1 : Number(m[3]);
    if (min > MAX_PROGRAM || max > MAX_PROGRAM || (max !== -1 && max < min)) throw new Unsupported();
    return [min, max];
  }

  private atom(): Node {
    const c = this.p[this.i];
    if (c === '(') {
      this.i += 1;
      if (this.p[this.i] === '?') {
        // Only (?: and (?<name>: look-arounds and inline flags are not read here.
        if (this.p[this.i + 1] === ':') this.i += 2;
        else if (this.p[this.i + 1] === '<' && /^[A-Za-z_$]/.test(this.p[this.i + 2] ?? '')) {
          const close = this.p.indexOf('>', this.i);
          if (close < 0) throw new Unsupported();
          this.i = close + 1;
        } else throw new Unsupported();
      }
      const inner = this.alt();
      if (this.p[this.i] !== ')') throw new Unsupported();
      this.i += 1;
      return inner;
    }
    if (c === ')' || c === '*' || c === '+' || c === '?') throw new Unsupported();
    if (c === '[') return this.charClass();
    this.i += 1;
    if (c === '.') return { t: 'char', test: (u) => !isLineEnd(u) };
    if (c === '^' || c === '$') return { t: 'assert', kind: c };
    if (c === '\\') {
      const e = this.p[this.i];
      if (e === 'b' || e === 'B') return (this.i += 1), { t: 'assert', kind: e };
      const set = this.escapeSet();
      if (set) return { t: 'char', test: folded(set) };
      return this.literal(this.escapeUnit());
    }
    return this.literal(c.charCodeAt(0));
  }

  private literal(unit: number): Node {
    const want = canon(unit);
    return { t: 'char', test: (u) => u === unit || canon(u) === want };
  }

  /** \d \D \w \W \s \S as a set, when one comes next. */
  private escapeSet(): ((c: number) => boolean) | undefined {
    const e = this.p[this.i];
    const sets: Record<string, (c: number) => boolean> = {
      d: isDigit, D: (c) => !isDigit(c), w: isWord, W: (c) => !isWord(c), s: isSpace, S: (c) => !isSpace(c),
    };
    if (!(e in sets)) return undefined;
    this.i += 1;
    return sets[e];
  }

  /** One escaped unit after a backslash: \n \t \xHH \uHHHH \0, or the character itself. */
  private escapeUnit(): number {
    const e = this.p[this.i];
    if (e === undefined) throw new Unsupported();
    this.i += 1;
    const simple: Record<string, number> = { n: 10, r: 13, t: 9, f: 12, v: 11 };
    if (e in simple) return simple[e];
    if (e === '0' && !isDigit(this.p.charCodeAt(this.i))) return 0;
    if (/[1-9]|k|c|p|P/.test(e)) throw new Unsupported();
    const hex = e === 'x' ? 2 : e === 'u' ? 4 : 0;
    if (hex) {
      const digits = this.p.slice(this.i, this.i + hex);
      if (!new RegExp(`^[0-9a-fA-F]{${hex}}$`).test(digits)) return e.charCodeAt(0);
      this.i += hex;
      return parseInt(digits, 16);
    }
    return e.charCodeAt(0);
  }

  private charClass(): Node {
    this.i += 1;
    const negated = this.p[this.i] === '^';
    if (negated) this.i += 1;
    const parts: Array<(c: number) => boolean> = [];
    while (this.p[this.i] !== ']') {
      if (this.i >= this.p.length) throw new Unsupported();
      const from = this.classItem();
      if (typeof from === 'number' && this.p[this.i] === '-' && this.p[this.i + 1] !== ']' && this.i + 1 < this.p.length) {
        this.i += 1;
        const to = this.classItem();
        if (typeof to === 'number') {
          if (to < from) throw new Unsupported();
          parts.push((c) => c >= from && c <= to);
          continue;
        }
        parts.push((c) => c === from, (c) => c === 45, to);
        continue;
      }
      parts.push(typeof from === 'number' ? (c) => c === from : from);
    }
    this.i += 1;
    const any = folded((c) => parts.some((part) => part(c)));
    return { t: 'char', test: negated ? (c) => !any(c) : any };
  }

  /** A unit, or a set (\d and the like), inside [...]. */
  private classItem(): number | ((c: number) => boolean) {
    const c = this.p[this.i];
    if (c !== '\\') return (this.i += 1), c.charCodeAt(0);
    this.i += 1;
    if (this.p[this.i] === 'b') return (this.i += 1), 8;
    if (this.p[this.i] === '-') return (this.i += 1), 45;
    return this.escapeSet() ?? this.escapeUnit();
  }
}

function compile(node: Node, prog: Inst[]): void {
  if (prog.length > MAX_PROGRAM) throw new Unsupported();
  switch (node.t) {
    case 'char':
      prog.push({ op: 'char', test: node.test });
      return;
    case 'assert':
      prog.push({ op: 'assert', kind: node.kind });
      return;
    case 'seq':
      for (const item of node.items) compile(item, prog);
      return;
    case 'alt': {
      // split L1, next; L1: a; jmp end; next: split L2, ... ; last
      const jumps: Array<Extract<Inst, { op: 'jmp' }>> = [];
      node.items.forEach((item, index) => {
        if (index === node.items.length - 1) return compile(item, prog);
        const split: Extract<Inst, { op: 'split' }> = { op: 'split', x: prog.length + 1, y: 0 };
        prog.push(split);
        compile(item, prog);
        const jump: Extract<Inst, { op: 'jmp' }> = { op: 'jmp', x: 0 };
        prog.push(jump);
        jumps.push(jump);
        split.y = prog.length;
      });
      for (const jump of jumps) jump.x = prog.length;
      return;
    }
    case 'repeat': {
      for (let n = 0; n < node.min; n += 1) compile(node.node, prog);
      if (node.max === -1) {
        const split: Extract<Inst, { op: 'split' }> = { op: 'split', x: 0, y: 0 };
        const loop = prog.length;
        prog.push(split);
        compile(node.node, prog);
        prog.push({ op: 'jmp', x: loop });
        const body = loop + 1, out = prog.length;
        [split.x, split.y] = node.lazy ? [out, body] : [body, out];
        return;
      }
      // Each optional copy: split (this copy, or skip the rest).
      const splits: Array<Extract<Inst, { op: 'split' }>> = [];
      for (let n = node.min; n < node.max; n += 1) {
        const split: Extract<Inst, { op: 'split' }> = { op: 'split', x: prog.length + 1, y: 0 };
        splits.push(split);
        prog.push(split);
        compile(node.node, prog);
      }
      const out = prog.length;
      for (const split of splits) [split.x, split.y] = node.lazy ? [out, split.x] : [split.x, out];
      return;
    }
  }
}

export interface LinearRegex {
  /** Whether it matches anywhere in `text`. */
  test(text: string): boolean;
  /** Its non-empty, non-overlapping matches, left to right, as UTF-16 offsets. */
  find(text: string): Array<{ start: number; length: number }>;
}

/** The pattern compiled, or undefined when it uses syntax this matcher does not read or grows too large. */
export function linearRegex(pattern: string): LinearRegex | undefined {
  const prog: Inst[] = [];
  try {
    compile(new Parser(pattern).parse(), prog);
  } catch (error) {
    if (error instanceof Unsupported) return undefined;
    throw error;
  }
  prog.push({ op: 'match' });
  if (prog.length > MAX_PROGRAM) return undefined;
  const marks = new Int32Array(prog.length);

  const holds = (kind: '^' | '$' | 'b' | 'B', s: string, pos: number) => {
    if (kind === '^') return pos === 0;
    if (kind === '$') return pos === s.length;
    const before = pos > 0 && isWord(s.charCodeAt(pos - 1));
    const after = pos < s.length && isWord(s.charCodeAt(pos));
    return kind === 'b' ? before !== after : before === after;
  };

  // Each thread is [pc, start]. Lists are kept in priority order, so the first to match is the one a
  // backtracking engine would have found.
  const exec = (s: string, from: number): { start: number; end: number } | undefined => {
    marks.fill(-1);
    const add = (list: number[], pc: number, start: number, pos: number) => {
      // An explicit stack in priority order: the x branch of a split before its y branch.
      const stack = [pc];
      while (stack.length) {
        const at = stack.pop()!;
        if (marks[at] === pos) continue;
        marks[at] = pos;
        const inst = prog[at];
        if (inst.op === 'jmp') stack.push(inst.x);
        else if (inst.op === 'split') stack.push(inst.y, inst.x);
        else if (inst.op === 'assert') {
          if (holds(inst.kind, s, pos)) stack.push(at + 1);
        } else list.push(at, start);
      }
    };
    let found: { start: number; end: number } | undefined;
    let current: number[] = [];
    add(current, 0, from, from);
    for (let pos = from; pos <= s.length; pos += 1) {
      const next: number[] = [];
      const unit = pos < s.length ? s.charCodeAt(pos) : -1;
      for (let k = 0; k < current.length; k += 2) {
        const inst = prog[current[k]];
        if (inst.op === 'match') {
          found = { start: current[k + 1], end: pos };
          break; // the threads after this one rank lower
        }
        if (inst.op === 'char' && unit >= 0 && inst.test(unit)) add(next, current[k] + 1, current[k + 1], pos + 1);
      }
      if (!found && pos < s.length) add(next, 0, pos + 1, pos + 1);
      current = next;
      // No thread left: done once a match is in hand (a later start ranks lower); otherwise try the next start.
      if (!current.length && found) break;
    }
    return found;
  };

  return {
    test: (text) => exec(text, 0) !== undefined,
    find: (text) => {
      const out: Array<{ start: number; length: number }> = [];
      let from = 0;
      while (from <= text.length) {
        const hit = exec(text, from);
        if (!hit) break;
        if (hit.end > hit.start) out.push({ start: hit.start, length: hit.end - hit.start });
        from = hit.end > hit.start ? hit.end : hit.start + 1;
      }
      return out;
    },
  };
}
