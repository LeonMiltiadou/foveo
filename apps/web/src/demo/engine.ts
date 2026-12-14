// The live demo on the home page: pin, redact, copy and send on a fake checkout page, with a
// simulated agent on the right. Pins carry the same element context the Chrome extension
// extracts, and redacted text is scrubbed to [REDACTED] with the extension's own code.
import { buildUniqueSelector, extractElementContext, formatStandalonePrompt } from '../../../../packages/extension/src/content/domContext';
import { collectRedactedText, scrubDeep, scrubText } from '../../../../packages/extension/src/content/redactScrub';
import { batchPrompt } from '../../../../packages/mcp/src/prompt';
import { copyText, toast } from '../toast';

type Mode = 'pin' | 'redact';
interface Pin { id: number; anchor: HTMLElement; fx: number; fy: number; x: number; y: number; note: string; el: HTMLButtonElement; done: boolean }
interface Red { anchor: HTMLElement; dx: number; dy: number; w: number; h: number; el: HTMLElement }
interface Drag { x0: number; y0: number; x1: number; y1: number; anchor: HTMLElement; el: HTMLElement }

const PAGE_URL = 'https://app.acme.dev/billing/checkout';
const FIX: Record<string, { line: number; minus: string; plus: string; cls: string; why: string }> = {
  CheckoutButton: { line: 42, minus: 'max-width: 84px; text-overflow: ellipsis;', plus: 'max-width: none; padding-inline: 18px;', cls: 'fx-btn', why: 'label no longer clipped' },
  PriceTag: { line: 9, minus: 'color: #CFCFCF;', plus: 'color: var(--ink); /* 17.8:1 */', cls: 'fx-price', why: 'contrast 1.6:1 → 17.8:1' },
  PlanBadge: { line: 18, minus: 'position: absolute; left: 58px; top: -9px;', plus: 'position: static; margin-left: 8px;', cls: 'fx-badge', why: 'badge sits inline' },
};
const NOTES: Record<string, string> = {
  CheckoutButton: 'Label is clipped', PriceTag: 'Price is unreadable', PlanBadge: 'Badge overlaps the title',
};
const CHECK = '<svg class="ck" viewBox="0 0 24 24" aria-hidden="true"><path d="M7 12.5l3.3 3.3L17.2 9"/></svg>';
const MARK = '<svg aria-hidden="true"><use href="#mark"/></svg>';
const CANCEL = Symbol('cancel');

const esc = (s: string) => s.replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c]!);
const plural = (n: number, word: string) => `${n} ${word}${n === 1 ? '' : 's'}`;

export function mountDemo(root: HTMLElement): () => void {
  const $ = <T extends Element = HTMLElement>(s: string, r: ParentNode = root) => r.querySelector(s) as T;
  const $$ = <T extends Element = HTMLElement>(s: string, r: ParentNode = root) => [...r.querySelectorAll(s)] as T[];
  const abort = new AbortController();
  const on = <K extends keyof HTMLElementEventMap>(el: EventTarget, type: K | string, fn: (e: HTMLElementEventMap[K]) => void, opts: AddEventListenerOptions = {}) =>
    el.addEventListener(type, fn as EventListener, { ...opts, signal: abort.signal });
  const reduced = matchMedia('(prefers-reduced-motion: reduce)').matches;

  const page = $('.pg'), ovl = $('.ovl'), stage = $('.stage'), hov = $('.hov'), pop = $('.pop');
  const ta = $<HTMLTextAreaElement>('.pop textarea'), tb = $('.tb'), term = $('.term-body'), cur = $('.ghost-cur');
  const send = $<HTMLButtonElement>('.send'), menuPins = $('.menu-pins'), menuAgent = $('.menu-agent');
  const guard = $('.guard'), launcher = $<HTMLButtonElement>('.launcher'), hintEl = $('.hint-chip'), hintBar = $('.hint-chip .bar i');

  const D = {
    mode: 'pin' as Mode, pins: [] as Pin[], reds: [] as Red[], secrets: [] as string[],
    busy: false, auto: false, open: true, agent: 'Claude Code', cmd: 'claude', batch: 1,
    popPin: null as Pin | null, drag: null as Drag | null, tap: null as { x: number; y: number; t: EventTarget | null } | null,
  };
  let gen = 0;
  const timers = new Set<number>();
  const later = (fn: () => void, ms: number) => { const t = window.setTimeout(() => { timers.delete(t); fn(); }, ms); timers.add(t); return t; };
  const sleep = (g: number, ms: number) => new Promise<void>((res, rej) => later(() => g === gen ? res() : rej(CANCEL), ms));
  const run = (fn: (g: number) => Promise<void>) => fn(gen).catch(e => { if (e !== CANCEL) console.error(e); });

  // ---------- geometry ----------
  const rel = (el: Element) => {
    const a = el.getBoundingClientRect(), b = page.getBoundingClientRect();
    return { x: a.left - b.left, y: a.top - b.top, w: a.width || 1, h: a.height || 1 };
  };
  const anchorFor = (t: EventTarget | null) => {
    const a = t instanceof Element ? t.closest<HTMLElement>('[data-fv]') : null;
    return a && page.contains(a) ? a : page;
  };
  const component = (el: HTMLElement) => el.dataset.fv || 'CheckoutPage';
  const hex = (c: string) => {
    const m = c.match(/\d+/g);
    return m ? '#' + m.slice(0, 3).map(n => (+n).toString(16).padStart(2, '0')).join('').toUpperCase() : c;
  };
  const styleHint = (el: HTMLElement) => {
    if (el.dataset.css) return el.dataset.css;
    const cs = getComputedStyle(el);
    return `font: ${cs.fontWeight} ${Math.round(parseFloat(cs.fontSize))}px; color: ${hex(cs.color)}`;
  };
  const selector = (el: HTMLElement) => el === page ? 'main.checkout' : buildUniqueSelector(el);

  // ---------- hover label ----------
  function showHover(el: HTMLElement) {
    if (!el || el === page) return hideHover();
    const r = rel(el), p = 4;
    Object.assign(hov.style, { left: r.x - p + 'px', top: r.y - p + 'px', width: r.w + p * 2 + 'px', height: r.h + p * 2 + 'px' });
    hov.classList.toggle('below', r.y < 34);
    hov.classList.toggle('red', D.mode === 'redact');
    hov.querySelector('b')!.textContent = (D.mode === 'redact' ? 'Redact ' : '') + `<${component(el)} />`;
    hov.classList.add('on');
  }
  const hideHover = () => hov.classList.remove('on');

  // ---------- pins ----------
  function addPin(anchor: HTMLElement, x: number, y: number) {
    const r = rel(anchor);
    const el = document.createElement('button');
    el.type = 'button';
    el.className = 'pin';
    const pin: Pin = { id: D.pins.length + 1, anchor, fx: (x - r.x) / r.w, fy: (y - r.y) / r.h, x, y, note: '', el, done: false };
    el.innerHTML = `<span class="n">${pin.id}</span>${CHECK}`;
    el.setAttribute('aria-label', `Pin ${pin.id}`);
    on(el, 'pointerdown', e => e.stopPropagation());
    on(el, 'click', e => { e.stopPropagation(); if (D.busy) return; takeover(); openPop(pin); });
    ovl.appendChild(el);
    D.pins.push(pin);
    placePin(pin);
    updateCount();
    return pin;
  }
  function placePin(p: Pin) {
    const r = rel(p.anchor);
    p.x = r.x + p.fx * r.w; p.y = r.y + p.fy * r.h;
    p.el.style.left = p.x + 'px'; p.el.style.top = p.y + 'px';
  }
  function removePin(p: Pin) {
    p.el.remove();
    D.pins.splice(D.pins.indexOf(p), 1);
    D.pins.forEach((q, i) => { q.id = i + 1; q.el.querySelector('.n')!.textContent = String(q.id); q.el.setAttribute('aria-label', `Pin ${q.id}`); });
    updateCount();
  }
  const openPins = () => D.pins.filter(p => !p.done);
  function updateCount() {
    const n = D.pins.length, done = n > 0 && D.pins.every(p => p.done), c = $('.tb-count');
    $('.tb-n').textContent = String(n);
    $('.tb-nl').textContent = done ? 'resolved' : n === 1 ? 'pin' : 'pins';
    c.classList.toggle('zero', !n);
    c.classList.toggle('ok', done);
    if (!menuPins.hidden) renderPinsMenu();
  }

  // ---------- note popover ----------
  function openPop(p: Pin, auto = false) {
    closeMenus();
    if (D.popPin && D.popPin !== p) savePop();
    D.popPin = p;
    pop.querySelector('.mp')!.textContent = String(p.id);
    pop.querySelector('code')!.textContent = `<${component(p.anchor)} />`;
    ta.value = p.note;
    pop.hidden = false;
    positionPop();
    if (!auto) ta.focus({ preventScroll: true });
  }
  function positionPop() {
    const p = D.popPin;
    if (!p || pop.hidden) return;
    const W = page.clientWidth, H = page.clientHeight, w = pop.offsetWidth, h = pop.offsetHeight, m = 10;
    let left: number, top: number;
    if (p.x + 22 + w <= W - m) { left = p.x + 22; top = p.y - 18; }
    else if (p.x - 22 - w >= m) { left = p.x - 22 - w; top = p.y - 18; }
    else { left = Math.max(m, Math.min(W - w - m, p.x - w / 2)); top = p.y + 22; if (top + h > H - 72) top = p.y - 22 - h; }
    top = Math.max(m, Math.min(H - h - 72, top));
    pop.style.left = left + 'px'; pop.style.top = top + 'px';
  }
  function savePop() {
    const p = D.popPin;
    if (!p) return;
    p.note = ta.value.trim();
    closePop();
    if (!D.auto) p.el.focus({ preventScroll: true });
  }
  function closePop() { pop.hidden = true; D.popPin = null; }
  on($('.pop .save'), 'click', e => { e.stopPropagation(); savePop(); });
  on($('.pop .del'), 'click', e => { e.stopPropagation(); const p = D.popPin; closePop(); if (p) removePin(p); });
  on(ta, 'keydown', e => {
    const k = e as KeyboardEvent;
    if (k.key === 'Enter' && !k.shiftKey) { k.preventDefault(); savePop(); }
    if (k.key === 'Escape') { k.stopPropagation(); savePop(); }
  });
  on(pop, 'pointerdown', e => e.stopPropagation());

  // ---------- redaction ----------
  function makeRedEl() {
    const el = document.createElement('div');
    el.className = 'red-blk live';
    el.title = 'Redacted. Blacked out in the screenshot; the text under it is sent as [REDACTED].';
    ovl.insertBefore(el, pop);
    return el;
  }
  const setBox = (el: HTMLElement, x: number, y: number, w: number, h: number) =>
    Object.assign(el.style, { left: x + 'px', top: y + 'px', width: w + 'px', height: h + 'px' });
  function beginRed(x: number, y: number, target: EventTarget | null) {
    D.drag = { x0: x, y0: y, x1: x, y1: y, anchor: anchorFor(target), el: makeRedEl() };
    setBox(D.drag.el, x, y, 0, 0);
  }
  function moveRed(x: number, y: number) {
    const d = D.drag;
    if (!d) return;
    d.x1 = x; d.y1 = y;
    setBox(d.el, Math.min(d.x0, x), Math.min(d.y0, y), Math.abs(x - d.x0), Math.abs(y - d.y0));
  }
  function endRed() {
    const d = D.drag;
    if (!d) return;
    D.drag = null;
    let x = Math.min(d.x0, d.x1), y = Math.min(d.y0, d.y1), w = Math.abs(d.x1 - d.x0), h = Math.abs(d.y1 - d.y0);
    if (w < 6 && h < 6) {
      // A click in Redact blacks out the value under it.
      if (d.anchor === page) { d.el.remove(); toast('Drag across something to black it out'); return; }
      const t = d.anchor.querySelector<HTMLElement>('[data-secret],[data-pii],.val') || d.anchor, r = rel(t);
      x = r.x - 3; y = r.y - 3; w = r.w + 6; h = r.h + 6;
    }
    commitRed(d.anchor, d.el, x, y, w, h);
  }
  function redactEl(t: HTMLElement) {
    const r = rel(t);
    commitRed(anchorFor(t), makeRedEl(), r.x - 3, r.y - 3, r.w + 6, r.h + 6);
  }
  function commitRed(anchor: HTMLElement, el: HTMLElement, x: number, y: number, w: number, h: number) {
    const ar = rel(anchor);
    const red: Red = { anchor, dx: x - ar.x, dy: y - ar.y, w, h, el };
    el.classList.remove('live');
    el.classList.add('set');
    D.reds.push(red);
    placeRed(red);
    // The same scrub the extension runs: whatever text sits under a box leaves as [REDACTED].
    const box = el.getBoundingClientRect();
    const found = collectRedactedText([{ id: String(D.reds.length), x: box.left + scrollX, y: box.top + scrollY, width: box.width, height: box.height }]);
    D.secrets = [...new Set([...D.secrets, ...found])].sort((a, b) => b.length - a.length);
    markCovered();
    updateCount();
  }
  function placeRed(r: Red) { const a = rel(r.anchor); setBox(r.el, a.x + r.dx, a.y + r.dy, r.w, r.h); }
  function markCovered() {
    $$('[data-secret],[data-pii]', page).forEach(el => {
      if (el.dataset.covered) return;
      const r = el.getBoundingClientRect();
      const hidden = D.reds.some(red => {
        const b = red.el.getBoundingClientRect();
        const ix = Math.max(0, Math.min(b.right, r.right) - Math.max(b.left, r.left));
        const iy = Math.max(0, Math.min(b.bottom, r.bottom) - Math.max(b.top, r.top));
        return ix * iy > r.width * r.height * .45;
      });
      if (hidden) el.dataset.covered = '1';
    });
  }
  const exposedSecrets = () => $$('[data-secret]', page).filter(el => !el.dataset.covered);

  // ---------- layout ----------
  function layout() { D.pins.forEach(placePin); D.reds.forEach(placeRed); positionPop(); }
  let relayUntil = 0;
  function relayoutFor(ms: number) {
    const start = !relayUntil || performance.now() > relayUntil;
    relayUntil = performance.now() + ms;
    if (start) requestAnimationFrame(function tick() {
      if (abort.signal.aborted) return;
      layout();
      if (performance.now() < relayUntil) requestAnimationFrame(tick); else relayUntil = 0;
    });
  }
  on(window, 'resize', layout);
  const resizer = new ResizeObserver(layout);
  resizer.observe(page);

  // ---------- pointer input on the page ----------
  // If the real Foveo extension is in Pin Mode on this site, the demo steps aside and lets it pin.
  const extensionActive = () => { const host = document.getElementById('foveo-root'); return !!host && !host.hidden; };
  const pt = (e: PointerEvent) => { const b = page.getBoundingClientRect(); return { x: e.clientX - b.left, y: e.clientY - b.top }; };
  on(page, 'pointerdown', ev => {
    const e = ev as PointerEvent;
    if (!D.open || D.busy || e.button !== 0 || extensionActive()) return;
    if ((e.target as Element).closest('.pin,.pop')) return;
    takeover(); closeMenus(); hideGuard();
    const q = pt(e);
    if (D.mode === 'redact') {
      e.preventDefault();
      if (D.popPin) savePop();
      beginRed(q.x, q.y, e.target);
      try { page.setPointerCapture(e.pointerId); } catch {}
    } else {
      if (e.pointerType === 'mouse') e.preventDefault();
      D.tap = { x: q.x, y: q.y, t: e.target };
    }
  });
  on(page, 'pointermove', ev => {
    const e = ev as PointerEvent;
    if (D.auto) return;
    if (D.drag) { const q = pt(e); moveRed(q.x, q.y); return; }
    if (!D.open || D.busy || e.pointerType === 'touch' || extensionActive()) return hideHover();
    if ((e.target as Element).closest('.pin,.pop')) return hideHover();
    showHover(anchorFor(e.target));
  });
  on(page, 'pointerup', ev => {
    const e = ev as PointerEvent;
    if (D.drag) { endRed(); return; }
    const t = D.tap;
    D.tap = null;
    if (!t || !D.open || D.busy) return;
    const q = pt(e);
    if (Math.abs(q.x - t.x) < 10 && Math.abs(q.y - t.y) < 10) pinAt(t.x, t.y, t.t);
  });
  on(page, 'pointercancel', () => { D.tap = null; if (D.drag) endRed(); });
  on(page, 'pointerleave', () => { if (!D.auto) hideHover(); });
  // Keyboard: Enter or Space on a focusable part of the page pins (or redacts) its centre.
  on(page, 'click', ev => {
    const e = ev as MouseEvent;
    if (e.detail !== 0 || !D.open || D.busy || extensionActive()) return;
    const target = (e.target as Element).closest<HTMLElement>('[data-fv]');
    if (!target || !page.contains(target)) return;
    takeover();
    if (D.mode === 'redact') { redactEl(target.querySelector<HTMLElement>('[data-secret],[data-pii],.val') || target); return; }
    const r = rel(target);
    pinAt(r.x + r.w / 2, r.y + r.h / 2, target);
  });
  on(page, 'keydown', ev => {
    const e = ev as KeyboardEvent;
    if (e.key !== ' ' || !(e.target as Element).matches('[role=button]')) return;
    e.preventDefault();
    (e.target as HTMLElement).click();
  });
  on(page, 'keyup', ev => {
    const e = ev as KeyboardEvent;
    if (e.key === 'Enter' && (e.target as Element).matches('[role=button]') && !D.popPin) (e.target as HTMLElement).click();
  });
  function pinAt(x: number, y: number, target: EventTarget | null) {
    if (D.popPin) savePop();
    const a = anchorFor(target);
    const p = addPin(a, x, y);
    openPop(p);
    showHover(a);
    return p;
  }

  // ---------- toolbar ----------
  function setMode(m: Mode) {
    D.mode = m;
    page.dataset.mode = D.open ? m : 'off';
    $('.m-pin').setAttribute('aria-pressed', String(m === 'pin'));
    $('.m-red').setAttribute('aria-pressed', String(m === 'redact'));
    hideHover();
  }
  on($('.m-pin'), 'click', () => { takeover(); setMode('pin'); });
  on($('.m-red'), 'click', () => { takeover(); setMode('redact'); });
  function closeMenus() { menuPins.hidden = true; menuAgent.hidden = true; }
  let confirmClear = false;
  function renderPinsMenu() {
    const marks = D.pins.length + D.reds.length;
    let h = `<div class="mh">${D.pins.length ? `${D.pins.length} on this page` : 'Pins'}</div>`;
    if (!D.pins.length) h += '<div class="empty">No pins yet. Click anything on the page.</div>';
    for (const p of D.pins) {
      h += `<button type="button" role="menuitem" data-pid="${p.id}"><span class="mp${p.done ? ' ok' : ''}">${p.done ? '✓' : p.id}</span>` +
        `<span class="mt"><code>&lt;${esc(component(p.anchor))} /&gt;</code> ${esc(p.note || 'No note')}</span></button>`;
    }
    if (marks) h += `<hr><button type="button" role="menuitem" class="clear${confirmClear ? ' confirm' : ''}" data-clear>` +
      (confirmClear ? `Clear ${plural(marks, 'mark')}` : 'Clear all') + '</button>';
    menuPins.innerHTML = h;
  }
  on($('.tb-count'), 'click', e => {
    e.stopPropagation(); takeover();
    const open = menuPins.hidden;
    closeMenus();
    confirmClear = false;
    if (open) { renderPinsMenu(); menuPins.hidden = false; }
  });
  on(menuPins, 'click', e => {
    e.stopPropagation();
    const b = (e.target as Element).closest<HTMLButtonElement>('button');
    if (!b) return;
    if (b.hasAttribute('data-clear')) {
      if (!confirmClear) { confirmClear = true; renderPinsMenu(); return; }
      const marks = D.pins.length + D.reds.length;
      resetDemo(); hintYours(); toast(`Cleared ${plural(marks, 'mark')}`);
      return;
    }
    const p = D.pins[Number(b.dataset.pid) - 1];
    closeMenus();
    if (p && !D.busy) openPop(p);
  });
  on($('.caret'), 'click', e => {
    e.stopPropagation(); takeover();
    const open = menuAgent.hidden;
    closeMenus();
    menuAgent.hidden = !open;
  });
  $$<HTMLButtonElement>('[data-agent]', menuAgent).forEach(b => on(b, 'click', () => {
    D.agent = b.dataset.agent!; D.cmd = b.dataset.cmd!;
    $$('[data-agent]', menuAgent).forEach(x => x.setAttribute('aria-checked', String(x === b)));
    closeMenus();
    if (!D.busy) termReset();
    toast(`Sending to ${D.agent}`);
  }));
  on($('.agent-copy'), 'click', () => { closeMenus(); doCopy(); });

  function prompt() {
    const pins = D.pins.map(p => ({
      number: p.id, note: p.note,
      element: scrubDeep(extractElementContext(p.anchor, { componentName: component(p.anchor) }), D.secrets),
    }));
    return formatStandalonePrompt({
      url: PAGE_URL, title: 'Checkout · Acme', viewport: { width: page.offsetWidth, height: page.offsetHeight, dpr: devicePixelRatio || 1 },
      consoleErrors: [], pins, redactedAreas: D.reds.length,
    });
  }
  let copiedTimer = 0;
  function doCopy() {
    if (!D.pins.length) { toast('Drop a pin first. Click anything on the page.'); return; }
    if (D.popPin) savePop();
    copyText(prompt()).then(ok => {
      if (!ok) { toast('Couldn’t copy · Check clipboard access'); return; }
      const l = $('.tb-copy-l');
      l.textContent = 'Copied';
      $('.tb-copy use').setAttribute('href', '#i-check');
      clearTimeout(copiedTimer);
      copiedTimer = later(() => { l.textContent = 'Copy'; $('.tb-copy use').setAttribute('href', '#i-copy'); }, 1800);
      toast('Copied prompt · Paste it into any chat');
    });
  }
  on($('.tb-copy'), 'click', () => { takeover(); closeMenus(); doCopy(); });
  on(send, 'click', () => { takeover(); closeMenus(); trySend(); });
  function trySend() {
    if (D.busy) return;
    if (D.popPin) savePop();
    if (!D.pins.length) { toast('Drop a pin first. Click anything on the page.'); return; }
    if (!openPins().length) { toast('Every pin is resolved. Drop a new one, or Reset.'); return; }
    if (exposedSecrets().length) { guard.hidden = false; $<HTMLButtonElement>('.g-red').focus({ preventScroll: true }); return; }
    void run(runAgent);
  }
  function hideGuard() { guard.hidden = true; }
  on($('.g-any'), 'click', () => { hideGuard(); void run(runAgent); });
  on($('.g-red'), 'click', () => {
    hideGuard();
    exposedSecrets().forEach(redactEl);
    later(() => void run(runAgent), 380);
  });
  on($('.x'), 'click', () => {
    takeover(); closeMenus(); closePop(); hideGuard();
    D.open = false;
    tb.classList.add('hide');
    launcher.hidden = false;
    launcher.focus({ preventScroll: true });
    setMode(D.mode);
  });
  on(launcher, 'click', () => { showToolbar(); $<HTMLButtonElement>('.m-pin').focus({ preventScroll: true }); });
  function showToolbar() { D.open = true; tb.classList.remove('hide'); launcher.hidden = true; setMode(D.mode); }
  on(document, 'pointerdown', e => { if (!(e.target as Element).closest?.('.tb')) closeMenus(); });
  on(root, 'keydown', e => {
    if ((e as KeyboardEvent).key !== 'Escape') return;
    closeMenus(); hideGuard();
    if (D.popPin) savePop();
  });

  // ---------- agent terminal ----------
  function out(html: string, cls?: string) {
    const d = document.createElement('div');
    if (cls) d.className = cls;
    d.innerHTML = html;
    term.appendChild(d);
    term.scrollTop = term.scrollHeight;
    return d;
  }
  function termReset() {
    term.innerHTML = '';
    $('.term-title').textContent = `${D.cmd} - ~/acme/web`;
    $('.mcp').classList.remove('live', 'ok');
    out(`${MARK}<div><b>${esc(D.agent)}</b> <span class="d">· ~/acme/web</span><br><span class="d">foveo MCP connected · get_pins, resolve_pins, clear_pins</span></div>`, 't-hello');
    out('<span class="t-dim">Waiting for pins from Foveo. Pin something on the left, then hit </span><span class="t-em">Send to agent</span><span class="t-dim">.</span>');
    out('<span class="t-pr">›</span> <span class="tcaret"></span>', 't-idle');
  }
  function tool(name: string, args: string) {
    return out(`<span class="b"></span><span><b>${esc(name)}</b> <span class="a">${args}</span></span>`, 't-tool');
  }
  function okTool(d: HTMLElement, args?: string) {
    d.classList.add('ok');
    if (args != null) d.querySelector('.a')!.innerHTML = args;
  }
  async function typeUser(g: number, text: string) {
    term.querySelector('.t-idle')?.remove();
    const d = out('<span class="pr">›</span><span class="tx"></span><span class="tcaret"></span>', 't-user');
    const tx = d.querySelector('.tx')!;
    for (let i = 1; i <= text.length; i++) { tx.textContent = text.slice(0, i); await sleep(g, 14); }
    d.querySelector('.tcaret')!.remove();
  }
  function card(p: Pin) {
    const file = p.anchor.dataset.file || 'src/billing/Checkout.tsx:1';
    const sel = scrubText(selector(p.anchor), D.secrets);
    return `<div class="h"><span class="mp" data-mp="${p.id}">${p.id}</span><b>&lt;${esc(component(p.anchor))} /&gt;</b><span class="fl">${esc(file)}</span></div>` +
      `<div class="kv"><span>selector</span><code>${esc(sel)}</code><span>styles</span><code>${esc(styleHint(p.anchor))}</code>` +
      `<span>note</span><code class="nt">${p.note ? '"' + esc(p.note) + '"' : '<span class="t-dim">(no note)</span>'}</code></div>`;
  }
  function makeThumb() {
    const W = page.offsetWidth, H = page.offsetHeight, tw = Math.max(120, Math.min(220, term.clientWidth - 60)), s = tw / W;
    const wrap = document.createElement('div');
    wrap.className = 'thumb';
    wrap.style.width = tw + 'px';
    wrap.style.height = Math.round(H * s) + 'px';
    const c = page.cloneNode(true) as HTMLElement;
    $$('[id]', c).forEach(n => n.removeAttribute('id'));
    $$('.pop,.hov', c).forEach(n => n.remove());
    $$('button,[tabindex]', c).forEach(n => { n.setAttribute('tabindex', '-1'); n.setAttribute('aria-hidden', 'true'); });
    c.setAttribute('aria-hidden', 'true');
    c.style.cssText = `position:absolute;left:0;top:0;width:${W}px;height:${H}px;transform:scale(${s});transform-origin:0 0;pointer-events:none`;
    wrap.appendChild(c);
    return wrap;
  }
  function planEdits(pins: Pin[]) {
    const seen = new Set<string>();
    return pins.flatMap(p => {
      const c = component(p.anchor);
      if (seen.has(c)) return [];
      seen.add(c);
      const [file, line] = (p.anchor.dataset.file || 'src/billing/Checkout.tsx:1').split(':');
      const f = FIX[c];
      return f ? [{ file, line: f.line, minus: f.minus as string | null, plus: f.plus, cls: f.cls as string | null, why: f.why }]
        : [{ file, line: Number(line) || 1, minus: null, plus: `/* ${p.note || 'reviewed, no change needed'} */`, cls: null, why: 'applied your note' }];
    });
  }
  const sendLabel = (text: string, short: string, icon: string) => {
    $('.send-l .lg').textContent = text;
    $('.send-l .sm').textContent = short;
    send.querySelector('use')!.setAttribute('href', icon);
  };

  async function runAgent(g: number) {
    const pins = openPins();
    if (D.busy || !pins.length) return;
    D.busy = true;
    hideHover(); closeMenus();
    const batch = '#' + D.batch++;
    const pasted = batchPrompt(batch);
    // Like the extension: Send copies the short batch prompt to paste into your agent.
    if (!D.auto) void copyText(pasted).then(ok => toast(ok ? `Sent ${batch} · Prompt copied` : `Sent ${batch}`));
    send.classList.add('sending');
    send.setAttribute('aria-busy', 'true');
    const mc = $('.mcp');
    mc.classList.add('live');
    const t0 = performance.now();
    const shot = makeThumb(), nR = D.reds.length, n = pins.length;
    if (!D.auto) hint('busy', '<b>Sent.</b> Watch the agent work.');
    await typeUser(g, pasted);
    await sleep(g, 200);
    send.classList.remove('sending');
    send.classList.add('sent');
    send.removeAttribute('aria-busy');
    sendLabel('Sent', 'Sent', '#i-check');
    const t1 = tool('foveo', `get_pins({ batchId: "${batch}" })`);
    await sleep(g, 420);
    okTool(t1);
    out(`<b>${plural(n, 'pin')}</b> · ${plural(nR, 'redaction')} · app.acme.dev/billing/checkout`, 't-sub');
    for (const p of pins) { out(card(p), 't-card'); await sleep(g, 170); }
    const sh = out('', 't-shot');
    sh.appendChild(shot);
    const cap = document.createElement('div');
    cap.className = 'cap';
    cap.innerHTML = `<b>screenshot.png</b>${Math.round(page.offsetWidth * 2)} × ${Math.round(page.offsetHeight * 2)} @2x<br>` +
      (nR ? `${plural(nR, 'redaction')} blacked out.<br>Text under ${nR === 1 ? 'it' : 'them'} sent as [REDACTED].` : '<span class="t-warn">No redactions.</span>');
    sh.appendChild(cap);
    term.scrollTop = term.scrollHeight;
    await sleep(g, 480);
    const edits = planEdits(pins);
    const files = [...new Set(edits.map(e => e.file.split('/').pop()!))];
    const t2 = tool('Read', esc(files.join(', ')));
    await sleep(g, 420);
    okTool(t2, plural(files.length, 'file'));
    const t3 = tool('Edit', `${plural(edits.length, 'change')}…`);
    const pr = out('<i></i>', 't-prog');
    for (let j = 0; j < edits.length; j++) {
      await sleep(g, 440);
      const e = edits[j];
      out(`<div class="f"><span class="g">✓</span>${esc(e.file.split('/').pop()!)}<span>:${e.line} · ${esc(e.why)}</span></div>` +
        (e.minus ? `<div class="m">${esc(e.minus)}</div>` : '') + `<div class="p">${esc(e.plus)}</div>`, 't-diff');
      if (e.cls) { page.classList.add(e.cls); relayoutFor(1000); }
      (pr.firstChild as HTMLElement).style.width = ((j + 1) / edits.length * 100) + '%';
    }
    await sleep(g, 300);
    pr.classList.add('ok');
    okTool(t3, `<span class="t-mid">${plural(edits.length, 'change')} applied</span>`);
    const t4 = tool('foveo', `resolve_pins({ batchId: "${batch}" })`);
    await sleep(g, 380);
    for (const p of pins) {
      p.done = true;
      p.el.classList.add('done');
      p.el.setAttribute('aria-label', `Resolved pin ${p.id}`);
      term.querySelectorAll(`[data-mp="${p.id}"]`).forEach(mp => mp.classList.add('ok'));
      await sleep(g, 120);
    }
    okTool(t4);
    updateCount();
    out(`<span class="g">✓</span> ${n} resolved · pins turned green in Chrome`, 't-sub ok');
    mc.classList.remove('live');
    mc.classList.add('ok');
    const secs = ((performance.now() - t0) / 1000).toFixed(1);
    await sleep(g, 200);
    out(`<span class="gk"><svg viewBox="0 0 24 24"><path d="M6 12.5l4 4 8-9"/></svg></span>Done in ${secs}s<span class="t-dim">· ${plural(edits.length, 'file')} changed</span>`, 't-done');
    D.busy = false;
    root.dataset.state = 'resolved';
    later(() => { if (g === gen && !D.busy) { send.classList.remove('sent'); sendLabel('Send to agent', 'Send', '#i-send'); } }, 2400);
    if (!D.auto) hint('done', '<b>Fixed.</b> Pin something else, or Reset to bring the bugs back.');
  }

  // ---------- hint chip ----------
  function hint(state: string, html: string) {
    hintEl.className = 'hint-chip ' + state;
    hintEl.querySelector('.ht')!.innerHTML = html;
  }
  const hintYours = () => hint('', '<b>Your turn.</b> Click anything on the page, or Reset.');

  // ---------- reset ----------
  function resetDemo() {
    gen++;
    timers.forEach(t => clearTimeout(t));
    timers.clear();
    cancelAnimationFrame(autoRaf);
    Object.assign(D, { auto: false, busy: false, drag: null, tap: null, secrets: [], batch: 1 });
    confirmClear = false;
    cur.classList.remove('on');
    D.pins.forEach(p => p.el.remove()); D.pins = [];
    D.reds.forEach(r => r.el.remove()); D.reds = [];
    $$('.red-blk', ovl).forEach(n => n.remove());
    $$('[data-covered]', page).forEach(el => delete el.dataset.covered);
    page.classList.remove('fx-btn', 'fx-price', 'fx-badge');
    delete root.dataset.state;
    closePop(); closeMenus(); hideGuard(); hideHover(); showToolbar(); setMode('pin');
    send.classList.remove('sending', 'sent');
    send.removeAttribute('aria-busy');
    sendLabel('Send to agent', 'Send', '#i-send');
    hintBar.style.width = '0';
    termReset(); updateCount(); relayoutFor(900);
  }
  function takeover() { if (D.auto) { resetDemo(); hintYours(); } }
  on($('.reset'), 'click', () => { resetDemo(); hintYours(); });
  on($('.replay'), 'click', () => void autoplay());

  // ---------- ghost-cursor autoplay ----------
  const sRel = (el: Element, fx = .5, fy = .5) => {
    const a = el.getBoundingClientRect(), b = stage.getBoundingClientRect();
    return { x: a.left - b.left + a.width * fx, y: a.top - b.top + a.height * fy };
  };
  const pageOff = () => { const a = page.getBoundingClientRect(), b = stage.getBoundingClientRect(); return { x: a.left - b.left, y: a.top - b.top }; };
  function moveCur(p: { x: number; y: number }, ms = 0) {
    cur.style.transitionDuration = ms + 'ms';
    cur.style.transform = `translate(${p.x - 3}px,${p.y - 2}px)`;
  }
  function ripple(p: { x: number; y: number }) {
    const r = document.createElement('div');
    r.className = 'ripple';
    r.style.left = p.x + 'px'; r.style.top = p.y + 'px';
    stage.appendChild(r);
    later(() => r.remove(), 550);
  }
  async function autoPin(g: number, el: HTMLElement, fx: number, fy: number, moveMs: number) {
    const p = sRel(el, fx, fy), a = anchorFor(el);
    moveCur(p, moveMs);
    await sleep(g, moveMs + 30);
    showHover(a);
    await sleep(g, 120);
    ripple(p);
    const o = pageOff(), pin = addPin(a, p.x - o.x, p.y - o.y);
    openPop(pin, true);
    await sleep(g, 110);
    const note = NOTES[component(a)];
    for (let i = 1; i <= note.length; i++) { ta.value = note.slice(0, i); await sleep(g, 16); }
    await sleep(g, 160);
    savePop();
    hideHover();
  }
  let autoT0 = 0, autoRaf = 0;
  function autoBar() {
    const w = Math.min(1, (performance.now() - autoT0) / 6000);
    hintBar.style.width = w * 100 + '%';
    if (D.auto && w < 1) autoRaf = requestAnimationFrame(autoBar);
  }
  async function autoplay() {
    resetDemo();
    const g = gen;
    D.auto = true;
    root.dataset.state = 'autoplay';
    hint('auto', '<b>Watch:</b> one pass, about 6 seconds');
    autoT0 = performance.now();
    autoBar();
    try {
      const bw = $('.bw').getBoundingClientRect(), sb = stage.getBoundingClientRect();
      moveCur({ x: bw.left - sb.left + bw.width * .55, y: bw.top - sb.top + bw.height * .42 });
      await sleep(g, 60);
      cur.classList.add('on');
      await sleep(g, 260);
      await autoPin(g, $('#checkout'), .97, .08, 520);
      await autoPin(g, $('#price'), 1.14, .16, 420);
      await autoPin(g, $('#edition'), 1, .05, 380);
      const rb = $('.m-red'), p = sRel(rb);
      moveCur(p, 420);
      await sleep(g, 460);
      ripple(p);
      setMode('redact');
      await sleep(g, 160);
      const key = $('[data-secret]'), kr = key.getBoundingClientRect(), o = pageOff(), sbb = stage.getBoundingClientRect();
      const x0 = kr.left - sbb.left - 4, y0 = kr.top - sbb.top - 3, x1 = kr.right - sbb.left + 4, y1 = kr.bottom - sbb.top + 3;
      moveCur({ x: x0, y: y0 }, 420);
      await sleep(g, 450);
      showHover($('#api-key'));
      beginRed(x0 - o.x, y0 - o.y, key);
      hideHover();
      const s0 = performance.now(), dur = 420;
      await new Promise<void>((res, rej) => (function step() {
        if (g !== gen) return rej(CANCEL);
        const k = Math.min(1, (performance.now() - s0) / dur), e = 1 - Math.pow(1 - k, 3);
        const x = x0 + (x1 - x0) * e, y = y0 + (y1 - y0) * e;
        moveCur({ x, y });
        moveRed(x - o.x, y - o.y);
        if (k < 1) requestAnimationFrame(step); else res();
      })());
      endRed();
      await sleep(g, 260);
      const sp = sRel(send);
      moveCur(sp, 480);
      await sleep(g, 520);
      ripple(sp);
      await sleep(g, 80);
      const running = runAgent(g);
      await sleep(g, 300);
      cur.classList.remove('on');
      hint('auto', '<b>Your agent</b> is reading the pins…');
      await running;
      D.auto = false;
      root.dataset.state = 'resolved';
      hint('done', '<b>Your turn.</b> Click anything on the page, or Reset.');
    } catch (e) {
      if (e !== CANCEL) console.error(e);
    }
  }

  // ---------- start: autoplay once the demo scrolls into view ----------
  termReset();
  updateCount();
  let io: IntersectionObserver | undefined;
  if (!reduced && 'IntersectionObserver' in window) {
    io = new IntersectionObserver(entries => {
      if (!entries.some(en => en.isIntersecting)) return;
      io!.disconnect();
      later(() => { if (!D.pins.length && !D.busy && !D.reds.length) void autoplay(); }, 350);
    }, { threshold: .35 });
    io.observe(stage);
  } else {
    hintYours();
  }

  return () => {
    gen++;
    abort.abort();
    timers.forEach(t => clearTimeout(t));
    cancelAnimationFrame(autoRaf);
    resizer.disconnect();
    io?.disconnect();
    D.pins.forEach(p => p.el.remove());
    D.reds.forEach(r => r.el.remove());
    term.innerHTML = '';
  };
}
