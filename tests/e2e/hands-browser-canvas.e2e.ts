// The pointer verbs (click_at, drag, stroke) on a real canvas through the unpacked extension in real
// Chromium: points map into the tab, a held button is always released, nothing lands outside the tab,
// and opening an app is refused in a tab before anything runs.
import { expect, test } from '@playwright/test';
import { openLab, pill, startHandsRig, tool, turnHandsOn, type HandsRig, type Json } from './hands-helpers.js';

test.describe.configure({ mode: 'serial' });

let rig: HandsRig;

test.beforeAll(async () => {
  rig = await startHandsRig('canvas');
  await turnHandsOn(rig);
});

test.afterAll(async () => {
  await rig?.close();
});

const sketch = (page: import('@playwright/test').Page) => page.evaluate(() => (window as unknown as { sketch: Json }).sketch);

test('one plan draws a smile, double-clicks, drags and right-clicks on a canvas', async () => {
  const page = await openLab(rig, 'canvas.html');
  const smile = [[0.3, 0.55], [0.35, 0.63], [0.42, 0.68], [0.5, 0.7], [0.58, 0.68], [0.65, 0.63], [0.7, 0.55]];
  const run = await tool(rig, 'hands_run', {
    intent: 'Draw a smile on the sketch',
    request_id: 'canvas-1',
    pace: 'fast',
    steps: [
      { do: 'stroke', points: smile, duration_ms: 300 },
      { do: 'click_at', x: 0.5, y: 0.3, clicks: 2 },
      { do: 'drag', from: { x: 0.2, y: 0.85 }, to: [0.8, 0.85], duration_ms: 200 },
      { do: 'click_at', x: 100, y: 100, space: 'window', button: 'right' },
    ],
  });
  expect(run.raw.isError, run.text).toBeFalsy();
  expect(run.json).toMatchObject({ ok: true, status: 'done' });
  expect(run.json.steps.map((s: Json) => s.status)).toEqual(['ok', 'ok', 'ok', 'ok']);

  const seen = await sketch(page);
  const size = await page.evaluate(() => [innerWidth, innerHeight]);
  // Two strokes (the smile and the drag); five presses, each released once.
  expect(seen.strokes).toHaveLength(2);
  expect(seen.downs).toBe(5);
  expect(seen.ups).toBe(seen.downs);
  expect(seen.held).toBe(false);
  const [drawn, dragged] = seen.strokes as number[][][];
  expect(drawn.length).toBeGreaterThan(smile.length);
  expect(drawn[0][0]).toBeCloseTo(0.3 * size[0], 0);
  expect(drawn[0][1]).toBeCloseTo(0.55 * size[1], 0);
  expect(drawn.at(-1)![0]).toBeCloseTo(0.7 * size[0], 0);
  // The lowest point of the smile is in its middle.
  const lowest = drawn.reduce((a, b) => (b[1] > a[1] ? b : a));
  expect(lowest[0]).toBeGreaterThan(0.4 * size[0]);
  expect(lowest[0]).toBeLessThan(0.6 * size[0]);
  expect(dragged[0][0]).toBeCloseTo(0.2 * size[0], 0);
  expect(dragged.at(-1)![0]).toBeCloseTo(0.8 * size[0], 0);
  expect(seen.dblclicks).toBe(1);
  expect(seen.clicks).toBe(2);
  expect(seen.contextmenus).toBe(1);
  await expect(page.locator('#status')).toHaveText('Strokes: 2');
  await page.screenshot({ path: test.info().outputPath('canvas-smile.png') });
  await page.close();
});

test('a point outside the tab is refused and nothing reaches the page', async () => {
  const page = await openLab(rig, 'canvas.html');
  const run = await tool(rig, 'hands_run', {
    intent: 'Click past the edge', request_id: 'canvas-2', pace: 'fast',
    steps: [{ do: 'click_at', x: 1.5, y: 0.5 }, { do: 'stroke', points: [[0.1, 0.1], [0.9, 0.9]] }],
  });
  expect(run.json).toMatchObject({ status: 'stopped', reason: 'out_of_bounds' });
  expect(run.json.steps.map((s: Json) => s.status)).toEqual(['failed', 'not_run']);
  const seen = await sketch(page);
  expect(seen.downs + seen.clicks + seen.strokes.length).toBe(0);
  await page.close();
});

test('opening an app is for the Mac, so a tab plan that asks for one never starts', async () => {
  const page = await openLab(rig, 'canvas.html');
  const run = await tool(rig, 'hands_run', {
    intent: 'Open Freeform', request_id: 'canvas-3', steps: [{ do: 'open', app: 'Freeform' }, { do: 'click_at', x: 0.5, y: 0.5 }],
  });
  expect(run.json).toMatchObject({ status: 'denied' });
  expect((await sketch(page)).clicks).toBe(0);
  // And a URL with any other scheme never reaches a hub.
  const bad = await tool(rig, 'hands_run', { intent: 'Open a file', request_id: 'canvas-4', steps: [{ do: 'open', url: 'file:///etc/hosts' }] });
  expect(bad.raw.isError, bad.text).toBeTruthy();
  expect(bad.text).toMatch(/url|invalid/i);
  await page.close();
});

test('proof pixels work on this document and invalid later pixels prevent earlier input', async () => {
  const page = await openLab(rig, 'canvas.html');
  const first = { do: 'click_at', x: 0.5, y: 0.6 };
  const early = await tool(rig, 'hands_run', {
    intent: 'Check the picture before touching the canvas', request_id: 'missing-map', proof: 'on_stop', pace: 'fast',
    steps: [first, { do: 'click_at', x: 10, y: 10, space: 'image' }],
  });
  expect(early.json).toMatchObject({ status: 'stopped', reason: 'not_supported' });
  expect.soft(early.json.steps.map((s: Json) => s.status)).toEqual(['not_run', 'failed']);
  expect.soft((await sketch(page)).downs).toBe(0);
  const { w, h } = early.json.image_meta.image_pixels;
  const size = await page.evaluate(() => [innerWidth, innerHeight]);
  const drag = { do: 'drag', from: [w / 4, h / 2], to: [w / 2, h / 2], space: 'image', duration_ms: 150 };
  const draw = await tool(rig, 'hands_run', {
    intent: 'Draw from the stop picture', request_id: 'stop-map', proof: 'final', pace: 'fast', steps: [drag],
  });
  expect(draw.json, draw.text).toMatchObject({ status: 'done' });
  const [line] = (await sketch(page)).strokes;
  expect(Math.abs(line[0][0] - size[0] / 4)).toBeLessThan(3);
  expect(Math.abs(line[0][1] - size[1] / 2)).toBeLessThan(3);
  const pixels = draw.json.image_meta.image_pixels;
  const bad = await tool(rig, 'hands_run', {
    intent: 'Reject a bad middle point', request_id: 'bad-interior', pace: 'fast',
    steps: [first, { do: 'stroke', space: 'image', points: [[20, 30], [pixels.w + 2, 40], [50, 60]] }],
  });
  expect(bad.json).toMatchObject({ reason: 'out_of_bounds', steps: [{ status: 'not_run' }, { status: 'failed' }] });
  expect((await sketch(page)).downs).toBe(1);
  const next = { do: 'click_at', x: pixels.w / 2, y: pixels.h / 2, space: 'image' };
  const intent = 'Point using the final picture';
  const preview = await tool(rig, 'hands_run', { intent, mode: 'preview', steps: [next] });
  expect(preview.json.binding.image_id).not.toBe('none');
  const other = await openLab(rig, 'canvas.html');
  const unrelated = await tool(rig, 'hands_look');
  expect(unrelated.json.binding.tab).not.toBe(preview.json.binding.tab);
  await other.close();
  await page.bringToFront();
  const click = await tool(rig, 'hands_run', {
    intent, request_id: 'final-map', steps: [next], expected_plan_hash: preview.json.plan_hash,
  });
  expect(click.json).toMatchObject({ status: 'done' });
  expect((await sketch(page)).downs).toBe(2);
  const old = await tool(rig, 'hands_run', { intent, mode: 'preview', steps: [next] });
  const newer = await tool(rig, 'hands_look', { detail: 'image' });
  expect(newer.json.image_meta).toBeTruthy();
  const drift = await tool(rig, 'hands_run', {
    intent, request_id: 'old-preview', steps: [next], expected_plan_hash: old.json.plan_hash,
  });
  expect(drift.text).toContain('plan_hash_mismatch');
  expect((await sketch(page)).downs).toBe(2);
  await page.reload();
  const stale = await tool(rig, 'hands_run', {
    intent: 'Reject a replaced document', request_id: 'same-url-reload', steps: [first, next],
  });
  expect(stale.json).toMatchObject({ status: 'stopped', steps: [{ status: 'not_run' }, { status: 'failed' }] });
  expect((await sketch(page)).downs).toBe(0);
  await page.close();
});

test('a page scroll invalidates image pixels before a plan and between steps', async () => {
  const page = await openLab(rig, 'canvas.html');
  await page.evaluate(() => {
    document.documentElement.style.overflow = 'auto';
    document.body.style.height = '300vh';
    window.addEventListener('click', () => scrollTo(0, 220), { once: true });
  });
  const look = await tool(rig, 'hands_look', { detail: 'image' });
  expect(look.json.image_meta).toBeTruthy();
  const steps = [{ do: 'click_at', x: 0.5, y: 0.5 }, { do: 'click_at', space: 'image', x: 180, y: 180 }];
  const moved = await tool(rig, 'hands_run', {
    intent: 'Stop if the canvas page scrolls', pace: 'fast', request_id: 'page-moves', steps,
  });
  expect(await page.evaluate(() => scrollY)).toBe(220);
  expect(moved.json).toMatchObject({ status: 'stopped', reason: 'target_changed' });
  expect((await sketch(page)).downs).toBe(1);
  const old = await tool(rig, 'hands_run', {
    intent: 'Check the picture before input', request_id: 'already-scrolled', steps,
  });
  expect(old.json).toMatchObject({ status: 'stopped', reason: 'target_changed', steps: [{ status: 'not_run' }, { status: 'failed' }] });
  expect((await sketch(page)).downs).toBe(1);
  await page.close();
});

test('a point read off the look image lands where it shows, and resize invalidates it', async () => {
  const page = await openLab(rig, 'canvas.html');
  const look = await tool(rig, 'hands_look', { image: 'window' });
  const meta = look.json.image_meta;
  const size = await page.evaluate(() => [innerWidth, innerHeight]);
  expect(meta).toMatchObject({ window_points: { w: size[0], h: size[1] }, clipped: false, visible_rect: { x: 0, y: 0 } });
  expect(meta.scale).toBeCloseTo(meta.image_pixels.w / size[0], 1);

  await page.setViewportSize({ width: size[0] - 80, height: size[1] });
  const stale = await tool(rig, 'hands_run', {
    intent: 'Click a pixel after resize', request_id: 'canvas-resized',
    steps: [{ do: 'click_at', x: 50, y: 50, space: 'image' }],
  });
  expect(stale.json).toMatchObject({ status: 'stopped', reason: 'window_resized' });
  expect((await sketch(page)).downs).toBe(0);
  await page.setViewportSize({ width: size[0], height: size[1] });
  await tool(rig, 'hands_look', { detail: 'image' });
  const { w, h } = meta.image_pixels as { w: number; h: number };
  const run = await tool(rig, 'hands_run', {
    intent: 'Drag across the picture', request_id: 'canvas-image', pace: 'fast',
    steps: [{ do: 'drag', from: [w * 0.25, h * 0.4], to: { x: w * 0.75, y: h * 0.4 }, space: 'image', duration_ms: 150 }],
  });
  expect(run.json).toMatchObject({ status: 'done' });
  const [stroke] = (await sketch(page)).strokes as number[][][];
  expect(Math.abs(stroke[0][0] - 0.25 * size[0])).toBeLessThan(3);
  expect(Math.abs(stroke[0][1] - 0.4 * size[1])).toBeLessThan(3);
  expect(Math.abs(stroke.at(-1)![0] - 0.75 * size[0])).toBeLessThan(3);
  await page.close();
});

test('a resize keeps a drag between freshly resolved controls usable and invalidates a proof of a different route', async () => {
  const page = await openLab(rig, 'canvas.html');
  await page.evaluate(() => {
    for (const [name, left] of [['Start here', '20%'], ['End here', '70%']]) {
      const button = document.createElement('button');
      button.textContent = name;
      button.style.cssText = 'position:fixed;top:50%;z-index:10;left:' + left;
      button.onpointerdown = () => { document.body.dataset.pressed = name; };
      document.body.append(button);
    }
  });
  const drag = tool(rig, 'hands_run', {
    intent: 'Move between the buttons', request_id: 'drag-by-name', pace: 'fast',
    steps: [{ do: 'wait', ms: 1000 }, {
      do: 'drag', from: { role: 'button', name: 'Start here' }, to: { role: 'button', name: 'End here' }, duration_ms: 150,
    }],
  });
  await expect(pill(page)).toContainText('Step 1/2');
  await page.setViewportSize({ width: 920, height: 680 });
  const moved = await drag;
  expect(moved.json.status, moved.text).toBe('done');
  expect(await page.evaluate(() => document.body.dataset.pressed)).toBe('Start here');

  const proof = tool(rig, 'hands_run', {
    intent: 'Wait on the original route', request_id: 'proof-route', pace: 'fast', proof: 'final',
    steps: [{ do: 'wait', ms: 1000 }], finish: 'none',
  });
  await expect(pill(page)).toContainText('Step 1/1');
  await page.evaluate(() => history.pushState({}, '', '#another-view'));
  const result = await proof;
  expect(result.json.status).toBe('done');
  expect(result.json.proof_error).toBeTruthy();
  expect(result.json.image_meta).toBeUndefined();
  await page.close();
});
