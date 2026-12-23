// Instant human takeover with real input: a real Playwright mouse move pauses within one step,
// Esc twice stops, nothing runs once the gate closes, and only the person can resume.
import { expect, test } from '@playwright/test';
import { openLab, pill, planState, startHandsRig, status, tool, turnHandsOn, waitPlan, type HandsRig } from './hands-helpers.js';

test.describe.configure({ mode: 'serial' });

let rig: HandsRig;

test.beforeAll(async () => {
  rig = await startHandsRig('takeover');
  await turnHandsOn(rig);
});

test.afterAll(async () => {
  await rig?.close();
});

const longPlan = (id: string) => ({
  intent: 'Fill in the contact fields', request_id: id, pace: 'calm',
  steps: [
    { do: 'fill', target: { role: 'textbox', name: 'Full name' }, text: 'Grace Hopper' },
    { do: 'wait', ms: 2500 },
    { do: 'fill', target: { role: 'textbox', name: 'Email' }, text: 'grace@example.test' },
    { do: 'fill', target: { role: 'textbox', name: 'Notes' }, text: 'Hello' },
  ],
});

test('a real mouse move pauses at once; only Resume in the pill lets the plan go on', async () => {
  const page = await openLab(rig, 'form.html');
  await page.mouse.move(600, 700);
  const pending = tool(rig, 'hands_run', longPlan('takeover-mouse'));
  await expect(pill(page)).toContainText('Step 2/4');
  const movedAt = Date.now();
  await page.mouse.move(640, 560, { steps: 6 });

  const run = await pending;
  expect(run.json).toMatchObject({ status: 'paused_by_user', ok: false, verified: false });
  const planId = run.json.plan_id as string;
  expect(Date.now() - movedAt).toBeLessThan(2000);
  await expect(pill(page)).toHaveAttribute('data-mode', 'paused');
  await expect(pill(page)).toContainText('You have control');
  await page.screenshot({ path: test.info().outputPath('takeover-paused.png') });

  // The gate is closed: nothing else runs, however long we wait.
  await page.waitForTimeout(3500);
  await expect(page.locator('[name=email]')).toHaveValue('');
  const held = await planState(rig, planId);
  expect(held.status).toBe('paused_by_user');
  expect(held.ok).toBe(false);
  expect(held.verified).toBe(false);
  expect(held.steps.slice(2).map((s: { status: string }) => s.status)).toEqual(['not_run', 'not_run']);

  // There is no resume tool; a second plan from the agent is refused while this one waits.
  const tools = (await rig.mcp.listTools()).tools.map((t) => t.name).sort();
  expect(tools.filter((t) => t.startsWith('hands_'))).toEqual(['hands_end_session', 'hands_look', 'hands_run', 'hands_status', 'hands_stop']);
  const cleanup = await tool(rig, 'hands_end_session', { tidy: 'hide' });
  expect(cleanup.json).toMatchObject({ error: 'paused_by_user' });
  await expect(pill(page)).toHaveAttribute('data-mode', 'paused');
  const busy = await tool(rig, 'hands_run', { ...longPlan('takeover-busy') });
  expect(busy.json).toMatchObject({ error: 'busy' });

  await pill(page).getByRole('button', { name: 'Resume' }).click();
  const done = await waitPlan(rig, planId);
  expect(done.status).toBe('done');
  await expect(page.locator('[name=email]')).toHaveValue('grace@example.test');
  await expect(page.locator('[name=notes]')).toHaveValue('Hello');
  await page.close();
});

test('Esc twice stops the plan and no step starts after the gate closes', async () => {
  const page = await openLab(rig, 'form.html');
  const pending = tool(rig, 'hands_run', longPlan('takeover-esc'));
  await expect(pill(page)).toContainText('Step 2/4');
  await page.keyboard.press('Escape');
  await page.keyboard.press('Escape');
  const run = await pending;
  const final = run.json.status === 'stopped_by_user' ? run.json : await waitPlan(rig, run.json.plan_id);
  expect(final).toMatchObject({ status: 'stopped_by_user' });
  expect(final.steps.map((s: { status: string }) => s.status)).toEqual(['ok', 'not_run', 'not_run', 'not_run']);
  await page.waitForTimeout(3000);
  await expect(page.locator('[name=email]')).toHaveValue('');
  await expect(page.locator('[name=name]')).toHaveValue('Grace Hopper');
  await page.close();
});

test('the agent can pause, but only the person resumes; the popup Stop ends a plan', async () => {
  const page = await openLab(rig, 'form.html');
  // A last long wait keeps the plan running until the popup's Stop, however fast the fills are.
  const plan = longPlan('takeover-agent-pause');
  const pending = tool(rig, 'hands_run', { ...plan, steps: [...plan.steps, { do: 'wait', ms: 10_000 }] });
  await expect(pill(page)).toContainText('Step 2/5');
  const paused = await tool(rig, 'hands_stop', { action: 'pause' });
  expect(paused.json).toMatchObject({ ok: true, status: 'paused' });
  const run = await pending;
  expect(run.json.status).toBe('paused');
  expect(run.json.ok).toBe(false);
  expect(run.json.verified).toBe(false);
  await expect(pill(page)).toContainText('Paused by your agent');
  await page.waitForTimeout(1500);
  await expect(page.locator('[name=email]')).toHaveValue('');
  // The hub reads paused until the person resumes, whatever the executor already had in flight.
  expect((await planState(rig, run.json.plan_id)).status).toBe('paused');
  const popup = await rig.browser.context.newPage();
  await popup.goto(`chrome-extension://${rig.browser.extensionId}/popup.html`, { waitUntil: 'domcontentloaded' });
  await page.bringToFront();
  await pill(page).getByRole('button', { name: 'Resume' }).click();
  await expect.poll(async () => (await planState(rig, run.json.plan_id)).status).toBe('running');
  await expect(page.locator('[name=notes]')).toHaveValue('Hello');

  // Stop from the popup while the last step is still running.
  await popup.bringToFront();
  await expect(popup.locator('#hands-live')).toBeVisible();
  await expect(popup.locator('#hands-stop')).toBeVisible();
  await popup.screenshot({ path: test.info().outputPath('popup-running.png') });
  await popup.locator('#hands-stop').click();
  const final = await waitPlan(rig, run.json.plan_id);
  expect(final.status).toBe('stopped_by_user');
  await expect(popup.locator('#hands-stop')).toBeHidden();
  await popup.close();
  expect((await status(rig)).plan.status).toBe('stopped_by_user');
  await page.close();
  expect(rig.pageErrors).toEqual([]);
});
