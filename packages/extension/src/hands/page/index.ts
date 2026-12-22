// dist/hands.js: injected into a tab's isolated world only when Hands acts there. Pin Mode's
// content.js gains nothing. The service worker owns the plan; this file runs one bounded operation
// at a time and answers.

import type { Expect, Near, Step, Target } from '../generated';
import { act, clearSelection, controlsAt, inspect, opensOf, quietReceiver, pollExpect, type ActArgs } from './actions';
import { deepActive } from './dom';
import { arm, humanSeq, interruptNow, post, watchPointerMoves } from './guard';
import { byRef, currentGen, look, masks, watchCapture, rectForRef, refText, resolveTarget, type LookArgs } from './refs';
import { bracket, setActionHandler, setCapture, setPill, type PillState } from './ui';

export interface HandsPageApi {
  look: (args: LookArgs) => ReturnType<typeof look>;
  receiver: (args: { step: Step; ref?: string }) => string | undefined;
  resolve: (args: { target: Target }) => ResolveOut;
  act: (args: ActArgs) => ReturnType<typeof act>;
  /** The controls a pointer gesture would press, to classify before it runs. */
  controls: (args: { step: Step }) => ReturnType<typeof controlsAt>;
  /** Polls the check until it holds or its within_ms runs out. */
  expect: (args: { expect: Expect }) => Promise<{ passed: true } | { passed: false; detail: string; interrupted?: boolean }>;
  arm: (args: { on: boolean }) => Promise<boolean>;
  pointer: (args: { on: boolean }) => boolean;
  pill: (args: PillState) => boolean;
  /** Hides Foveo's UI for a screenshot; on, it returns what to black out, measured at that moment. */
  capture: (args: { on: boolean; refs?: string[] }) => Promise<ReturnType<typeof masks> | true>;
  masks: (refs?: string[]) => ReturnType<typeof masks>;
  /** True in the one frame whose document has focus on something other than a child frame. */
  focused: () => boolean;
  interrupt: () => boolean;
  rect: (args: { ref: string }) => [number, number, number, number] | undefined;
  /** Frames the element a question or a hand-back is about. */
  mark: (args: { ref: string }) => boolean;
  state: () => { gen: number; href: string; width: number; height: number; sx: number; sy: number };
}

export type ResolveOut =
  | { ok: true; ref: string; role: string; name: string; fingerprint: string; formState: string; secure: boolean; foveo: boolean; opens: boolean }
  | { ok: false; error: string; candidates?: string[]; near?: Near[] };

const api: HandsPageApi = {
  look,
  receiver: ({ step, ref }) => {
    const found = ref && byRef(ref);
    return quietReceiver(step, found && found.ok ? found.el : undefined);
  },
  resolve: ({ target }) => {
    const found = resolveTarget(target);
    if (!found.ok) {
      return { ok: false, error: found.error, ...(found.candidates ? { candidates: found.candidates } : {}), ...(found.near?.length ? { near: found.near } : {}) };
    }
    const info = inspect(found.el);
    return {
      ok: true, ref: refText(found.n), role: info.role, name: info.name, fingerprint: info.fingerprint,
      formState: info.formState, secure: info.secure, foveo: info.foveo, opens: opensOf(found.el),
    };
  },
  act,
  controls: ({ step }) => controlsAt(step),
  expect: async ({ expect }) => {
    const seq = humanSeq;
    const failed = await pollExpect(expect, undefined, seq);
    // The person took over while it was still false: that is a pause, not the check's answer.
    return failed ? { passed: false, detail: failed, ...(humanSeq !== seq ? { interrupted: true } : {}) } : { passed: true };
  },
  arm: async ({ on }) => {
    if (!on) {
      clearSelection();
      bracket(null);
    }
    return arm(on);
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
  capture: async ({ on, refs }) => {
    watchCapture(on);
    setCapture(on);
    // Two frames so the hidden pill and brackets are really off screen before the capture.
    await new Promise<void>((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => resolve())));
    return on ? masks(refs) : true;
  },
  masks,
  focused: () => document.hasFocus() && !(deepActive() instanceof HTMLIFrameElement || deepActive() instanceof HTMLFrameElement),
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
  state: () => ({ gen: currentGen, href: location.href, width: innerWidth, height: innerHeight, sx: scrollX, sy: scrollY }),
};

type HandsWindow = Window & { __foveoHands?: HandsPageApi };
const win = window as HandsWindow;
if (!win.__foveoHands) {
  win.__foveoHands = api;
  setActionHandler((action, seq, note) => {
    if (action === 'dismiss') setPill({ mode: 'hidden' });
    post({ type: 'pill', action, ...(seq !== undefined ? { seq } : {}), ...(note ? { note } : {}) });
  });
}
