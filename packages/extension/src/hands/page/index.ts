// dist/hands.js: injected into a tab's isolated world only when Hands acts there. Pin Mode's
// content.js gains nothing. The service worker owns the plan; this file runs one bounded operation
// at a time and answers.

import type { Target } from '../generated';
import { act, checkExpect, inspect, type ActArgs } from './actions';
import { fingerprint } from './dom';
import { arm, interruptNow, post, watchPointerMoves } from './guard';
import { byRef, currentGen, look, rectForRef, refText, resolveTarget, type LookArgs } from './refs';
import { bracket, setActionHandler, setCapture, setPill, type PillState } from './ui';

export interface HandsPageApi {
  look: (args: LookArgs) => ReturnType<typeof look>;
  resolve: (args: { target: Target }) => ResolveOut;
  act: (args: ActArgs) => ReturnType<typeof act>;
  expect: (args: { expect: Parameters<typeof checkExpect>[0] }) => string | undefined;
  arm: (args: { on: boolean }) => boolean;
  pointer: (args: { on: boolean }) => boolean;
  pill: (args: PillState) => boolean;
  capture: (args: { on: boolean }) => Promise<boolean>;
  interrupt: () => boolean;
  rect: (args: { ref: string }) => [number, number, number, number] | undefined;
  /** Frames the element a question or a hand-back is about. */
  mark: (args: { ref: string }) => boolean;
  state: () => { gen: number; href: string };
}

export type ResolveOut =
  | { ok: true; ref: string; role: string; name: string; fingerprint: string; secure: boolean; foveo: boolean }
  | { ok: false; error: string; candidates?: string[] };

const api: HandsPageApi = {
  look,
  resolve: ({ target }) => {
    const found = resolveTarget(target);
    if (!found.ok) return { ok: false, error: found.error, ...(found.candidates ? { candidates: found.candidates } : {}) };
    const info = inspect(found.el);
    return { ok: true, ref: refText(found.n), role: info.role, name: info.name, fingerprint: fingerprint(found.el), secure: info.secure, foveo: info.foveo };
  },
  act,
  expect: ({ expect }) => checkExpect(expect),
  arm: ({ on }) => {
    arm(on);
    if (!on) bracket(null);
    return true;
  },
  pointer: ({ on }) => {
    watchPointerMoves(on);
    return true;
  },
  pill: (state) => {
    if (window.top === window) setPill(state);
    if (state.mode !== 'running' && state.mode !== 'asking') bracket(null);
    return true;
  },
  capture: async ({ on }) => {
    setCapture(on);
    // Two frames so the hidden pill and brackets are really off screen before the capture.
    await new Promise<void>((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => resolve())));
    return true;
  },
  interrupt: () => {
    interruptNow();
    return true;
  },
  rect: ({ ref }) => rectForRef(ref),
  mark: ({ ref }) => {
    const found = byRef(ref);
    bracket(found.ok ? found.el : null);
    return found.ok;
  },
  state: () => ({ gen: currentGen, href: location.href }),
};

type HandsWindow = Window & { __foveoHands?: HandsPageApi };
const win = window as HandsWindow;
if (!win.__foveoHands) {
  win.__foveoHands = api;
  setActionHandler((action) => {
    if (action === 'dismiss') setPill({ mode: 'hidden' });
    post({ type: 'pill', action });
  });
}
