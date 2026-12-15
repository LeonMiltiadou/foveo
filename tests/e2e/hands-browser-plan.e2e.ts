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
  expect(failed.json).toMatchObject({ status: 'stopped', reason: 'expect_failed' });
  await expect(page).toHaveURL(rig.lab.url('form.html'));
  await page.close();
});
