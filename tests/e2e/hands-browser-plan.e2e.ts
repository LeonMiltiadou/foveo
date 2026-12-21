// One MCP hands_run call fills and submits a real controlled form: the built daemon, the unpacked
// extension in real Chromium, and a fixture server that records exactly what was submitted.
import fs from 'node:fs';
import { expect, test } from '@playwright/test';
import { openLab, pill, refFor, startHandsRig, tool, turnHandsOn, type HandsRig } from './hands-helpers.js';

test.describe.configure({ mode: 'serial' });

let rig: HandsRig;

test.beforeAll(async () => {
  rig = await startHandsRig('plan');
  await turnHandsOn(rig, test.info().outputPath('popup-hands-on.png'));
});

test.afterAll(async () => {
  await rig?.close();
});

test('a 10-step fill and submit runs in one MCP call and the server records exactly that submission', async () => {
  const page = await openLab(rig, 'form.html');
  const look = await tool(rig, 'hands_look', {});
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
  const args = { intent: 'Fill in the order details and save them', request_id: 'plan-10', steps };

  const started = Date.now();
  const run = await tool(rig, 'hands_run', args);
  const wallMs = Date.now() - started;
  expect(run.raw.isError, run.text).toBeFalsy();
  expect(run.json).toMatchObject({ ok: true, status: 'done' });
  expect(run.json.steps).toHaveLength(10);
  for (const step of run.json.steps) expect(step).toMatchObject({ status: 'ok' });
  expect(run.json.steps.filter((s: { effect?: string }) => s.effect === 'confirmed').length).toBeGreaterThanOrEqual(8);

  const submissions = rig.lab.records.filter((r) => r.route === '/api/submit');
  expect(submissions).toHaveLength(1);
  expect(submissions[0].body).toEqual({
    name: 'Grace Hopper',
    email: 'grace@example.test',
    notes: 'Leave it at the door',
    country: 'uk',
    plan: 'pro',
    gift: true,
    message: 'Hello from Foveo Hands',
  });
  await expect(page).toHaveURL(/\/form\/done$/);
  await expect(page.getByRole('heading', { name: 'Thanks, details saved' })).toBeVisible();
  // The finish diff tells the agent what changed without another look.
  expect(String(run.json.context)).toContain('Thanks, details saved');
  await expect(pill(page)).toHaveAttribute('data-mode', 'done');
  await page.screenshot({ path: test.info().outputPath('plan-done.png') });

  const metrics = {
    wall_ms: wallMs,
    steps: steps.length,
    request_bytes: JSON.stringify(args).length,
    reply_bytes: run.text.length,
    look_bytes: look.text.length,
    step_ms: run.json.steps.map((s: { ms?: number }) => s.ms ?? 0),
  };
  fs.writeFileSync(test.info().outputPath('hands-plan-metrics.json'), JSON.stringify(metrics, null, 2));
  console.log(`[hands-plan] ${JSON.stringify(metrics)}`);
  expect(wallMs).toBeLessThan(20_000);

  // The same request_id returns the earlier result and never submits twice.
  const again = await tool(rig, 'hands_run', args);
  expect(again.json).toMatchObject({ status: 'done', plan_id: run.json.plan_id });
  expect(rig.lab.records.filter((r) => r.route === '/api/submit')).toHaveLength(1);
  await page.close();
  expect(rig.pageErrors).toEqual([]);
});

test('the viewfinder brackets land on the target and the pill shows the step while it runs', async () => {
  const page = await openLab(rig, 'form.html');
  const pending = tool(rig, 'hands_run', {
    intent: 'Write a calm note', request_id: 'plan-visual', pace: 'calm',
    steps: [
      { do: 'fill', target: { role: 'textbox', name: 'Full name' }, text: 'Katherine Johnson' },
      { do: 'wait', ms: 1500 },
      { do: 'type', target: { role: 'textbox', name: 'Notes' }, text: 'Checked twice.' },
    ],
  });
  await expect(pill(page)).toHaveAttribute('data-mode', 'running');
  await expect(pill(page)).toContainText('Write a calm note');
  await expect(pill(page)).toContainText(/Step 2\/3/);
  await expect(page.locator('#foveo-root .fvh-frame.is-on')).toHaveCount(1);
  await page.screenshot({ path: test.info().outputPath('plan-running.png') });
  const run = await pending;
  expect(run.json).toMatchObject({ status: 'done' });
  await expect(page.locator('[name=notes]')).toHaveValue('Checked twice.');
  await page.close();
});

test('open goes to another page on the same site and its check runs on the page it opened', async () => {
  const page = await openLab(rig, 'form.html');
  const run = await tool(rig, 'hands_run', {
    intent: 'Go to the widgets page', request_id: 'plan-open', pace: 'fast',
    steps: [
      { do: 'open', url: rig.lab.url('widgets.html'), expect: { visible: { role: 'heading', name: 'Widgets' } } },
      { do: 'assert', expect: { text: 'Refresh list' } },
    ],
  });
  expect(run.raw.isError, run.text).toBeFalsy();
  expect(run.json).toMatchObject({ status: 'done' });
  expect((run.json.steps as Array<{ status: string }>).map((s) => s.status)).toEqual(['ok', 'ok']);
  await expect(page).toHaveURL(rig.lab.url('widgets.html'));
  await expect(page.getByRole('heading', { name: 'Widgets' })).toBeVisible();

  // A check that cannot pass on the opened page stops the plan there.
  const failed = await tool(rig, 'hands_run', {
    intent: 'Go back to the order form', request_id: 'plan-open-fail', pace: 'fast',
    steps: [{ do: 'open', url: rig.lab.url('form.html'), expect: { text: 'This text is on no page' } }],
  });
  expect(failed.json).toMatchObject({ ok: false, status: 'stopped', reason: 'expect_failed' });
  await expect(page).toHaveURL(rig.lab.url('form.html'));
  await page.close();
});

test('a preview whose control is not on the page, with nothing before it to open one, is incomplete', async () => {
  const page = await openLab(rig, 'form.html');
  const stranded = await tool(rig, 'hands_run', {
    intent: 'Fill the name and publish', mode: 'preview',
    steps: [
      { do: 'fill', target: { role: 'textbox', name: 'Full name' }, text: 'Ada' },
      { do: 'press', target: { role: 'button', name: 'Publish everywhere' } },
    ],
  });
  expect(stranded.raw.isError, stranded.text).toBeFalsy();
  expect(stranded.json).toMatchObject({ verdict: 'incomplete', missing_steps: [2] });
  expect(stranded.json.steps[1]).toMatchObject({ i: 2, missing: true });
  expect(stranded.json.steps[0].missing).toBeUndefined();

  // A submit before it may bring the control, so the same missing step leaves the verdict alone.
  const opened = await tool(rig, 'hands_run', {
    intent: 'Save and publish', mode: 'preview',
    steps: [
      { do: 'press', target: { role: 'button', name: 'Save details' } },
      { do: 'press', target: { role: 'button', name: 'Publish everywhere' } },
    ],
  });
  expect(opened.json.missing_steps).toEqual([2]);
  expect(opened.json.steps[0]).toMatchObject({ opens: true });
  expect(opened.json.verdict).not.toBe('incomplete');
  // Nothing ran: previews have no side effects.
  await expect(page.locator('[name=name]')).toHaveValue('');
  await page.close();
});

test('confirmed steps say what changed, select_text selects inside a field, and a number check ignores separators', async () => {
  const page = await openLab(rig, 'form.html');
  const run = await tool(rig, 'hands_run', {
    intent: 'Fill a note and pick a word in it', request_id: 'plan-evidence', pace: 'fast',
    steps: [
      { do: 'fill', target: { role: 'textbox', name: 'Full name' }, text: 'Ada Lovelace' },
      { do: 'toggle', target: { role: 'checkbox', name: 'Gift wrap' }, on: true },
      { do: 'fill', target: { role: 'textbox', name: 'Notes' }, text: 'Ship 4,857 boxes, then boxes again' },
      { do: 'select_text', target: { role: 'textbox', name: 'Notes' }, text: 'boxes', occurrence: 2 },
      { do: 'assert', expect: { target: { role: 'textbox', name: 'Notes' }, value: '4857', match: 'number' } },
    ],
  });
  expect(run.raw.isError, run.text).toBeFalsy();
  expect(run.json).toMatchObject({ status: 'done' });
  const steps = run.json.steps as Array<{ status: string; effect?: string; evidence?: string }>;
  expect(steps.map((s) => s.status)).toEqual(['ok', 'ok', 'ok', 'ok', 'ok']);
  expect(steps[0]).toMatchObject({ effect: 'confirmed', evidence: 'value_changed' });
  expect(steps[1]).toMatchObject({ effect: 'confirmed', evidence: 'checked_changed' });
  expect(steps[3]).toMatchObject({ effect: 'confirmed', evidence: 'selection_changed' });
  const selection = await page.locator('[name=notes]').evaluate((t: HTMLTextAreaElement) => [t.selectionStart, t.selectionEnd]);
  expect(selection).toEqual([23, 28]);

  // Already on: confirmed, and nothing changed to name.
  const again = await tool(rig, 'hands_run', {
    intent: 'Keep gift wrap on', request_id: 'plan-evidence-again', pace: 'fast',
    steps: [{ do: 'toggle', target: { role: 'checkbox', name: 'Gift wrap' }, on: true }],
  });
  expect(again.json.steps[0]).toMatchObject({ status: 'ok', effect: 'confirmed' });
  expect(again.json.steps[0].evidence).toBeUndefined();

  // Outside a text field select_text is refused, with the gesture to use instead.
  const refused = await tool(rig, 'hands_run', {
    intent: 'Select the heading', request_id: 'plan-select-refused', pace: 'fast',
    steps: [{ do: 'select_text', target: { role: 'button', name: 'Save draft' }, text: 'draft' }],
  });
  expect(refused.json).toMatchObject({ status: 'stopped', reason: 'not_supported' });
  expect(refused.json.steps[0]).toMatchObject({ status: 'failed', reason: 'not_supported' });
  expect(String(refused.json.context)).toContain('click_at');
  await page.close();
});

test('a step whose control is not there stops with what it wanted and the controls near it', async () => {
  const page = await openLab(rig, 'form.html');
  const run = await tool(rig, 'hands_run', {
    intent: 'Save the draft', request_id: 'plan-near', pace: 'fast',
    steps: [{ do: 'press', target: { role: 'button', name: 'Sav draft' } }],
  });
  expect(run.json).toMatchObject({ status: 'stopped', reason: 'not_found' });
  const step = run.json.steps[0];
  expect(step).toMatchObject({ status: 'failed', reason: 'not_found', wanted: { role: 'button', name: 'Sav draft' } });
  expect(step.near.length).toBeGreaterThan(0);
  expect(step.near.length).toBeLessThanOrEqual(5);
  expect(step.near[0]).toMatchObject({ role: 'button', name: 'Save draft' });
  expect(String(run.json.context).length).toBeLessThanOrEqual(1300);
  expect(String(run.json.context)).toMatch(/button "Save draft" \[g\d+:e\d+\]/);
  await page.close();
});

test('a missing file suggests its numbered neighbours without pressing any of them', async () => {
  const page = await openLab(rig, 'form.html');
  await page.evaluate(() => {
    for (let index = 1; index <= 60; index++) {
      if (index === 55) continue;
      const button = document.createElement('button');
      button.textContent = 'Item ' + index + '.txt';
      button.onclick = () => { document.body.dataset.pressed = button.textContent!; };
      document.body.append(button);
    }
  });
  const result = await tool(rig, 'hands_run', {
    intent: 'Locate a missing sample', request_id: 'plan-neighbours', pace: 'fast',
    steps: [{ do: 'press', target: { role: 'button', name: 'Item 55.txt', match: 'exact' } }],
  });
  expect(result.json.reason).toBe('not_found');
  const names = result.json.steps[0].near.map((entry: { name: string }) => entry.name);
  expect(names.slice(0, 2).sort()).toEqual(['Item 54.txt', 'Item 56.txt']);
  expect(await page.locator('body').getAttribute('data-pressed')).toBeNull();
  await page.close();
});

test('duplicate removal survives finish diff and scoped revisions', async () => {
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
  const run = await tool(rig, 'hands_run', { intent: 'Drop one parcel', request_id: 'parcel',
    steps: [{ do: 'press', target: { role: 'button', name: 'Drop one' } }] });
  expect(run.json.context).toMatch(/Parcels[\s\S]*- .*"Parcel"/);
  const delta = await tool(rig, 'hands_look', { since_revision: first.json.revision });
  expect(delta.json).toMatchObject({ view: 'delta', base_revision: first.json.revision });
  expect(delta.text).toMatch(/Parcels[\s\S]*- .*"Parcel"/);
  expect(delta.text).toMatch(/~ .*"Drop one".* checked/);
  await page.getByRole('form', { name: 'Parcels' }).evaluate(group => {
    const button = document.createElement('button');
    button.textContent = 'New parcel';
    group.append(button);
  });
  const added = await tool(rig, 'hands_look', { since_revision: delta.json.revision });
  expect(added.text).toMatch(/Parcels[\s\S]*\+ .*"New parcel"/);
  const fallback = await tool(rig, 'hands_look', { since_revision: added.json.revision, find: 'Parcel' });
  expect(fallback.json.view).toBe('full');
  expect((await tool(rig, 'hands_look', { since_revision: first.json.revision })).json.view).toBe('full');
  await page.close();
});
