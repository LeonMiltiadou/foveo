// Small, dependency-free terminal styling for the CLI. Colour only on a real terminal,
// never when NO_COLOR is set (https://no-color.org) or output is piped to a file or agent.
import { tokens } from './theme.js';

function rgb(hex: string): string {
  const n = Number.parseInt(hex.slice(1), 16);
  return `${n >> 16};${(n >> 8) & 255};${n & 255}`;
}

export function colorEnabled(stream: NodeJS.WriteStream = process.stdout, env: NodeJS.ProcessEnv = process.env): boolean {
  if (env.NO_COLOR !== undefined && env.NO_COLOR !== '') return false;
  if (env.FORCE_COLOR !== undefined && env.FORCE_COLOR !== '0') return true;
  return Boolean(stream.isTTY) && env.TERM !== 'dumb';
}

export interface Paint {
  coral(text: string): string;
  emerald(text: string): string;
  danger(text: string): string;
  bold(text: string): string;
  dim(text: string): string;
}

export function paint(enabled = colorEnabled()): Paint {
  const wrap = (open: string) => (text: string) => (enabled ? `\x1b[${open}m${text}\x1b[0m` : text);
  return {
    coral: wrap(`38;2;${rgb(tokens.brand.coral)}`),
    emerald: wrap(`38;2;${rgb(tokens.brand.emerald)}`),
    danger: wrap(`38;2;${rgb(tokens.brand.danger)}`),
    bold: wrap('1'),
    dim: wrap('2'),
  };
}

export const SYMBOL = { mark: '◆', ok: '✔', skip: '–', fail: '✖', on: '●', off: '○', arrow: '→' } as const;

export function shortcutLabel(platform: NodeJS.Platform = process.platform): string {
  return platform === 'darwin' ? '⌥⇧P' : 'Alt+Shift+P';
}

// Visible width, ignoring colour codes.
function width(text: string): number {
  return [...text.replace(/\x1b\[[\d;]*m/g, '')].length;
}

export function pad(text: string, size: number): string {
  return text + ' '.repeat(Math.max(1, size - width(text)));
}

// A rounded box around a few lines, so the one thing to click stands out.
export function box(lines: string[], indent = '  '): string {
  const inner = Math.max(...lines.map(width)) + 2;
  return [
    `${indent}╭${'─'.repeat(inner)}╮`,
    ...lines.map((line) => `${indent}│ ${line}${' '.repeat(inner - 1 - width(line))}│`),
    `${indent}╰${'─'.repeat(inner)}╯`,
  ].join('\n');
}

export function header(p: Paint, title: string, detail?: string): string {
  return `${p.coral(SYMBOL.mark)} ${p.bold(title)}${detail ? ' ' + p.dim(detail) : ''}`;
}
