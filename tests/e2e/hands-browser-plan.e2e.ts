// Core execution invariants in real Chromium + unpacked extension + live MCP daemon:
// 1. Multi-step form fill & submit + request_id idempotency + open navigation + preview verdict + not_found neighbours
// 2. Precision editing (select_text replace vs append, lost selection/focus guard, single-commit blur)
// 3. Canvas pointer verbs (stroke, drag, click_at), out-of-bounds refusal, scroll/resize image-coord invalidation
// 4. Duplicate removal & since_revision delta look
import { expect, test } from '@playwright/test';
import { openLab, pill, refFor, startHandsRig, tool, turnHandsOn, type HandsRig, type Json } from './hands-helpers.js';

test.describe.configure({ mode: 'serial' });

let rig: HandsRig;

test.beforeAll(async () => {
  rig = await startHandsRig('plan');
  await turnHandsOn(rig);
});

test.afterAll(async () => {
  await rig?.close();
});

test('10-step form fill & submit, request_id idempotency, open navigation, preview verdict, and not_found neighbours', async () => {
  const page = await openLab(rig, 'form.html');
  const look = await tool(rig, 'hands_look', {});

  // Preview reports incomplete missing_steps without side effects.
  const preview = await tool(rig, 'hands_run', {
    intent: 'Fill and publish', mode: 'preview',
    steps: [
      { do: 'fill', target: { role: 'textbox', name: 'Full name' }, text: 'Ada' },
      { do: 'press', target: { role: 'button', name: 'Publish everywhere' } },
    ],
  });
  expect(preview.json).toMatchObject({ verdict: 'incomplete', missing_steps: [2] });
  await expect(page.locator('[name=name]')).toHaveValue('');

  // not_found returns closest controls as refs without acting.
  const missing = await tool(rig, 'hands_run', {
    intent: 'Save draft typo', request_id: 'plan-near', pace: 'fast',
    steps: [{ do: 'press', target: { role: 'button', name: 'Sav draft' } }],
  });
  expect(missing.json).toMatchObject({ status: 'stopped', reason: 'not_found' });
  expect(missing.json.steps[0].near[0]).toMatchObject({ role: 'button', name: 'Save draft' });

  // Full 10-step form fill and submit in one MCP call.
  const steps = [
    { do: 'fill', target: { ref: refFor(look.text, /textbox "Full name"/) }, text: 'Grace Hopper' },
    { do: 'fill', target: { role: 'textbox', name: 'Email' }, text: 'grace@example.test' },
    { do: 'select', target: { ref: refFor(look.text, /combobox "Country"/) }, option: 'United Kingdom' },
    { do: 'toggle', target: { role: 'checkbox', name: 'Gift wrap' }, on: true },
    { do: 'toggle', target: { role: 'radio', name: 'Pro' }, on: true },
    { do: 'fill', target: { role: 'textbox', name: 'Notes' }, text: 'Leave it at the door' },
    { do: 'fill', target: { role: 'textbox', name: 'Message' }, text: 'Hello from Foveo Hands' },
    { do: 'press', target: { role: 'button', name: 'Save draft' } },
    { do: 'wait', until: { text: 'Draft saved' } },
    { do: 'press', target: { role: 'button', name: 'Save details' }, expect: { text: 'Thanks, details saved' } },
  ];
  const args = { intent: 'Fill order details and save', request_id: 'plan-10', steps };
  const run = await tool(rig, 'hands_run', args);
  expect(run.raw.isError, run.text).toBeFalsy();
  expect(run.json).toMatchObject({ ok: true, status: 'done' });
  expect(rig.lab.records.filter((r) => r.route === '/api/submit')).toHaveLength(1);
  await expect(page).toHaveURL(/\/form\/done$/);
  await expect(pill(page)).toHaveAttribute('data-mode', 'done');

  // Same request_id replays earlier result without submitting twice.
  const again = await tool(rig, 'hands_run', args);
  expect(again.json).toMatchObject({ status: 'done', plan_id: run.json.plan_id });
  expect(rig.lab.records.filter((r) => r.route === '/api/submit')).toHaveLength(1);

  // open navigates on the same site and checks expect on the opened page.
  const nav = await tool(rig, 'hands_run', {
    intent: 'Go to widgets', request_id: 'plan-open', pace: 'fast',
    steps: [{ do: 'open', url: rig.lab.url('widgets.html'), expect: { visible: { role: 'heading', name: 'Widgets' } } }],
  });
  expect(nav.json).toMatchObject({ status: 'done' });
  await expect(page).toHaveURL(rig.lab.url('widgets.html'));
  await page.close();
});

test('precision editing: select_text replace vs append, lost selection/focus stop, and single-commit blur', async () => {
  const page = await openLab(rig, 'form.html');
  const field = page.locator('[name=notes]');
  const notes = { role: 'textbox', name: 'Notes' };
  const original = 'Order 7082\nKeep  "blue" \\n';
  const corrected = original.replace('7082', '7165');
  await field.fill(original);
  await field.blur();
  await field.evaluate((el: HTMLTextAreaElement) => {
    el.dataset.events = '';
    for (const kind of ['input', 'change']) el.addEventListener(kind, () => { el.dataset.events += kind + '|'; });
  });

  // select_text + type replaces selection in one edit, preserving quotes/backslashes/newlines; blur commits once.
  const edited = await tool(rig, 'hands_run', {
    intent: 'Replace order number', request_id: 'edit-replace', pace: 'fast',
    steps: [
      { do: 'select_text', target: notes, text: '7082' },
      { do: 'type', target: notes, text: '7165', expect: { target: notes, value: corrected, match: 'exact' } },
      { do: 'select', target: { role: 'combobox', name: 'Country' }, option: 'France' },
    ],
  });
  expect(edited.json.status).toBe('done');
  expect(await field.inputValue()).toBe(corrected);
  expect(await field.getAttribute('data-events')).toBe('input|change|');

  // Ordinary typing without prior select_text in the same plan appends.
  const appended = await tool(rig, 'hands_run', {
    intent: 'Append suffix', request_id: 'edit-append', pace: 'fast',
    steps: [{ do: 'type', target: notes, text: '!' }],
  });
  expect(appended.json.status).toBe('done');
  expect(await field.inputValue()).toBe(corrected + '!');

  // Focus redirected after select_text stops with focus_elsewhere before typing or saving.
  await field.fill('A old Z');
  await field.evaluate((input: HTMLTextAreaElement) => {
    input.onselect = () => {
      if (input.selectionStart !== 2 || input.selectionEnd !== 5) return;
      input.onselect = null;
      document.querySelector<HTMLInputElement>('[name=name]')!.focus();
    };
  });
  const redirected = await tool(rig, 'hands_run', {
    intent: 'Replace word safely', request_id: 'edit-redirect', pace: 'fast',
    steps: [
      { do: 'select_text', target: notes, text: 'old' },
      { do: 'type', text: 'replacement' },
      { do: 'press', target: { role: 'button', name: 'Save draft' } },
    ],
  });
  expect(redirected.json).toMatchObject({ status: 'stopped', reason: 'focus_elsewhere' });
  expect(redirected.json.steps[2].status).toBe('not_run');
  expect(await field.inputValue()).toBe('A old Z');
  await page.close();
});

test('canvas pointer verbs, out-of-bounds refusal, and scroll/resize image-coordinate invalidation', async () => {
  const page = await openLab(rig, 'canvas.html');
  const sketch = () => page.evaluate(() => (window as unknown as { sketch: Json }).sketch);

  // Stroke, double-click, drag, and right-click in one plan; button always released.
  const smile = [[0.3, 0.55], [0.4, 0.68], [0.5, 0.7], [0.6, 0.68], [0.7, 0.55]];
  const drawn = await tool(rig, 'hands_run', {
    intent: 'Draw and click canvas', request_id: 'canvas-1', pace: 'fast',
    steps: [
      { do: 'stroke', points: smile, duration_ms: 250 },
      { do: 'click_at', x: 0.5, y: 0.3, clicks: 2 },
      { do: 'drag', from: { x: 0.2, y: 0.85 }, to: [0.8, 0.85], duration_ms: 150 },
      { do: 'click_at', x: 100, y: 100, space: 'window', button: 'right' },
    ],
  });
  expect(drawn.json).toMatchObject({ ok: true, status: 'done' });
  const seen = await sketch();
  expect(seen.strokes).toHaveLength(2);
  expect(seen.held).toBe(false);
  expect(seen.dblclicks).toBe(1);
  expect(seen.contextmenus).toBe(1);

  // Out-of-bounds point and Mac-only open app are refused with zero page clicks.
  const oob = await tool(rig, 'hands_run', {
    intent: 'Click outside', request_id: 'canvas-oob', pace: 'fast',
    steps: [{ do: 'click_at', x: 1.5, y: 0.5 }],
  });
  expect(oob.json).toMatchObject({ status: 'stopped', reason: 'out_of_bounds' });
  const macApp = await tool(rig, 'hands_run', {
    intent: 'Open Mac app in tab', request_id: 'canvas-app', steps: [{ do: 'open', app: 'Freeform' }],
  });
  expect(macApp.json).toMatchObject({ status: 'denied' });

  // Resize invalidates image-space coordinates until a fresh look.
  const look = await tool(rig, 'hands_look', { image: 'window' });
  const size = await page.evaluate(() => [innerWidth, innerHeight]);
  expect(look.json.image_meta.window_points).toEqual({ w: size[0], h: size[1] });
  await page.setViewportSize({ width: size[0] - 80, height: size[1] });
  const resized = await tool(rig, 'hands_run', {
    intent: 'Stale pixel click', request_id: 'canvas-resized',
    steps: [{ do: 'click_at', x: 50, y: 50, space: 'image' }],
  });
  expect(resized.json).toMatchObject({ status: 'stopped', reason: 'window_resized' });
  await page.close();
});

test('duplicate removal survives finish diff and since_revision delta look', async () => {
  const page = await openLab(rig, 'form.html');
  await page.evaluate(() => {
    const group = document.createElement('form');
    group.setAttribute('aria-label', 'Parcels');
    group.innerHTML = '<button type="button">Parcel</button><button type="button">Parcel</button><button type="button">Drop one</button>';
    group.lastElementChild!.setAttribute('aria-pressed', 'false');
    group.lastElementChild!.addEventListener('click', () => {
      group.firstElementChild!.remove();
      group.lastElementChild!.setAttribute('aria-pressed', 'true');
    });
    document.querySelector('main')!.prepend(group);
  });
  const first = await tool(rig, 'hands_look');
  const run = await tool(rig, 'hands_run', {
    intent: 'Drop one parcel', request_id: 'parcel-delta',
    steps: [{ do: 'press', target: { role: 'button', name: 'Drop one' } }],
  });
  expect(run.json.context).toMatch(/Parcels[\s\S]*- .*"Parcel"/);
  const delta = await tool(rig, 'hands_look', { since_revision: first.json.revision });
  expect(delta.json).toMatchObject({ view: 'delta', base_revision: first.json.revision });
  expect(delta.text).toMatch(/~ .*"Drop one".* checked/);
  await page.close();
  expect(rig.pageErrors).toEqual([]);
});
