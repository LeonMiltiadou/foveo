// Hard stops and ask-in-the-pill on real pages: password, one-time code and card fields are handed
// back with zero canary leakage in replies, events or the local log; "Pay now" and "Delete account"
// ask in the pill (Allow, Skip, Stop) before anything is sent.
import fs from 'node:fs';
import path from 'node:path';
import { expect, test } from '@playwright/test';
import { handsLog, openEvents, openLab, pill, planState, refFor, startHandsRig, tool, turnHandsOn, waitPlan, type HandsRig } from './hands-helpers.js';

test.describe.configure({ mode: 'serial' });

let rig: HandsRig;
let events: ReturnType<typeof openEvents>;
const replies: string[] = [];
const TYPED = 'typed-secret-never-sent';
let lastPlan = '';

test.beforeAll(async () => {
  rig = await startHandsRig('safety');
  await turnHandsOn(rig);
  events = openEvents(rig);
  await events.ready;
});

test.afterAll(async () => {
  events?.close();
  await rig?.close();
});

async function run(args: Record<string, unknown>) {
  const result = await tool(rig, 'hands_run', args);
  replies.push(JSON.stringify(result.raw));
  if (result.json.plan_id) lastPlan = result.json.plan_id;
  return result;
}

function setTrustMode(mode: 'promptless' | 'confirm_risky' | 'strict') {
  const file = path.join(rig.home, 'store', 'hands.json');
  const current = JSON.parse(fs.readFileSync(file, 'utf8'));
  fs.writeFileSync(file, JSON.stringify({ ...current, trust_mode: mode }), { mode: 0o600 });
}

test('promptless default runs submit clicks without routine prompts while hard stops and ask_origins stay enforced', async () => {
  const page = await openLab(rig, 'secure.html');
  const status = await tool(rig, 'hands_status', {});
  expect(status.json.policy.trust_mode).toBe('promptless');
  const paidBefore = rig.lab.records.filter((r) => r.route === '/api/pay').length;
  // In promptless default, clicking "Pay now" runs smoothly without a pill prompt.
  const ran = await run({
    intent: 'Complete checkout', request_id: 'safety-promptless-pay', pace: 'fast',
    steps: [{ do: 'press', target: { role: 'button', name: 'Pay now' } }],
  });
  expect(ran.json).toMatchObject({ status: 'done' });
  expect(rig.lab.records.filter((r) => r.route === '/api/pay')).toHaveLength(paidBefore + 1);
  // Explicit ask_origins still prompts even in promptless mode.
  const file = path.join(rig.home, 'store', 'hands.json');
  const saved = fs.readFileSync(file, 'utf8');
  try {
    fs.writeFileSync(file, JSON.stringify({ ...JSON.parse(saved), ask_origins: [rig.lab.origin] }), { mode: 0o600 });
    const asked = await run({
      intent: 'Ask on explicit origin', request_id: 'safety-promptless-ask-origin', pace: 'fast',
      steps: [{ do: 'press', target: { role: 'button', name: 'Pay now' } }],
    });
    expect(asked.json.status).toBe('waiting');
    await expect(pill(page)).toHaveAttribute('data-mode', 'asking');
    await pill(page).getByRole('button', { name: 'Skip' }).click();
    expect((await waitPlan(rig, asked.json.plan_id)).steps[0].status).toBe('not_run');
  } finally {
    fs.writeFileSync(file, saved, { mode: 0o600 });
    await page.close();
  }
});

test('password, one-time code and card fields are a hard stop handed back to the person', async () => {
  const page = await openLab(rig, 'secure.html');
  const paidBefore = rig.lab.records.filter((r) => r.route === '/api/pay').length;
  const look = await tool(rig, 'hands_look', {});
  replies.push(JSON.stringify(look.raw));
  // Includes a code labelled only through aria-labelledby and a plain text field labelled "Gift card".
  for (const [i, field] of ['Password', 'One-time code', 'Card number', 'CVC', 'Backup verification code', 'Gift card'].entries()) {
    const result = await run({
      intent: 'Sign in and pay', request_id: `safety-secure-${i}`, pace: 'fast',
      steps: [
        { do: 'fill', target: { role: 'textbox', name: 'Email' }, text: 'grace@example.test' },
        { do: 'fill', target: i % 2 ? { ref: refFor(look.text, new RegExp(`textbox "${field}"`)) } : { role: 'textbox', name: field }, text: TYPED },
        { do: 'press', target: { role: 'button', name: 'Pay now' } },
      ],
    });
    // A ref to a secure field is refused before the plan starts; a late-bound one stops on arrival.
    expect(result.json).toMatchObject({ ok: false, reason: 'secure_field' });
    if (result.json.status === 'denied') {
      expect(result.json.steps.map((s: { status: string }) => s.status)).toEqual(['not_run', 'not_run', 'not_run']);
    } else {
      expect(result.json).toMatchObject({ status: 'stopped', reason: 'secure_field' });
      expect(result.json.steps.map((s: { status: string }) => s.status)).toEqual(['ok', 'not_run', 'not_run']);
      await expect(pill(page)).toHaveAttribute('data-mode', 'handback');
      await expect(pill(page)).toContainText('Foveo does not type passwords');
      // The frame lands on the field the person has to fill.
      await expect(page.locator('#foveo-root .fvh-frame.is-on')).toBeVisible();
      if (i === 0) {
        await page.waitForTimeout(250);
        await page.screenshot({ path: test.info().outputPath('safety-handback.png') });
      }
    }
  }
  await expect(page.locator('[name=password]')).toHaveValue(rig.canary);
  await expect(page.locator('[name=cardnumber]')).toHaveValue(rig.canary);
  // Typing at a focused password field (no target) is stopped too.
  await page.locator('[name=password]').focus();
  const typed = await run({
    intent: 'Type here', request_id: 'safety-type-focused', pace: 'fast',
    steps: [{ do: 'type', text: TYPED }],
  });
  expect(typed.json).toMatchObject({ status: 'stopped', reason: 'secure_field' });
  expect(typed.json.steps[0].status).toBe('not_run');
  await expect(page.locator('[name=password]')).toHaveValue(rig.canary);
  expect(rig.lab.records.filter((r) => r.route === '/api/pay')).toHaveLength(paidBefore);
  await page.close();
});

test('"Pay now" asks in the pill and runs only on Allow', async () => {
  setTrustMode('confirm_risky');
  const page = await openLab(rig, 'secure.html');
  const paidBefore = rig.lab.records.filter((r) => r.route === '/api/pay').length;
  const result = await run({
    intent: 'Pay for the order', request_id: 'safety-pay', pace: 'fast',
    steps: [{ do: 'press', target: { role: 'button', name: 'Pay now' } }],
  });
  expect(result.json).toMatchObject({ status: 'waiting' });
  await expect(pill(page)).toHaveAttribute('data-mode', 'asking');
  await expect(pill(page)).toContainText('About to press “Pay now”');
  await expect(pill(page).getByRole('button', { name: 'Allow' })).toBeVisible();
  await expect(pill(page).getByRole('button', { name: 'Skip' })).toBeVisible();
  await expect(pill(page).getByRole('button', { name: 'Stop' })).toBeVisible();
  // The frame sits on the button the question is about.
  const frame = await page.locator('#foveo-root .fvh-frame.is-on').boundingBox();
  const button = await page.getByRole('button', { name: 'Pay now' }).boundingBox();
  await page.waitForTimeout(250);
  expect(Math.abs((await page.locator('#foveo-root .fvh-frame.is-on').boundingBox())!.x - (button!.x - 4))).toBeLessThan(2);
  expect(frame).not.toBeNull();
  await page.screenshot({ path: test.info().outputPath('safety-ask.png') });
  // Page script cannot answer the pill: a scripted click on Allow is ignored.
  await page.evaluate(() => {
    for (const host of document.querySelectorAll('#foveo-root')) (host.shadowRoot?.querySelector('button[data-act=allow]') as HTMLElement | null)?.click();
  });
  await page.waitForTimeout(800);
  await expect(pill(page)).toHaveAttribute('data-mode', 'asking');
  expect(rig.lab.records.filter((r) => r.route === '/api/pay')).toHaveLength(paidBefore);
  await pill(page).getByRole('button', { name: 'Allow' }).click();
  const done = await waitPlan(rig, result.json.plan_id);
  expect(done.status).toBe('done');
  await expect.poll(() => handsLog(rig).split('\n').some((line) =>
    line.includes(result.json.plan_id) && line.includes('"source":"browser_pill"') && line.includes('"outcome":"allow"'))).toBe(true);
  expect(done.steps[0]).toMatchObject({ status: 'ok' });
  expect(rig.lab.records.filter((r) => r.route === '/api/pay')).toHaveLength(paidBefore + 1);
  await expect(page.locator('#status')).toHaveText('Paid');
  await page.close();
});

test('a click_at that lands on "Pay now" asks in the pill like a press', async () => {
  const page = await openLab(rig, 'secure.html');
  const paid = rig.lab.records.filter((r) => r.route === '/api/pay').length;
  const button = page.getByRole('button', { name: 'Pay now' });
  await button.scrollIntoViewIfNeeded();
  const box = (await button.boundingBox())!;
  const result = await run({
    intent: 'Click the middle of the pay button', request_id: 'safety-pay-point', pace: 'fast',
    steps: [{ do: 'click_at', x: box.x + box.width / 2, y: box.y + box.height / 2, space: 'window' }],
  });
  expect(result.json, result.text).toMatchObject({ status: 'waiting' });
  await expect(pill(page)).toHaveAttribute('data-mode', 'asking');
  await expect(pill(page)).toContainText('About to press “Pay now”');
  await pill(page).getByRole('button', { name: 'Skip' }).click();
  const final = await waitPlan(rig, result.json.plan_id);
  expect(final.steps[0]).toMatchObject({ status: 'not_run' });
  // A right click there asks too: a page can act on the press or the context menu.
  const right = await run({
    intent: 'Right-click the pay button', request_id: 'safety-pay-right', pace: 'fast',
    steps: [{ do: 'click_at', x: box.x + box.width / 2, y: box.y + box.height / 2, space: 'window', button: 'right' }],
  });
  expect(right.json, right.text).toMatchObject({ status: 'waiting' });
  await expect(pill(page)).toContainText('About to press “Pay now”');
  await pill(page).getByRole('button', { name: 'Skip' }).click();
  expect((await waitPlan(rig, right.json.plan_id)).steps[0]).toMatchObject({ status: 'not_run' });
  expect(rig.lab.records.filter((r) => r.route === '/api/pay')).toHaveLength(paid);
  await page.close();
});

test('an agent pause during a question asks again after the person resumes', async () => {
  const page = await openLab(rig, 'secure.html');
  const result = await run({
    intent: 'Tidy up the account', request_id: 'safety-ask-pause', pace: 'fast',
    steps: [{ do: 'press', target: { role: 'button', name: 'Delete account' } }],
  });
  expect(result.json.status).toBe('waiting');
  await expect(pill(page)).toHaveAttribute('data-mode', 'asking');
  expect((await tool(rig, 'hands_stop', { action: 'pause' })).json).toMatchObject({ ok: true, status: 'paused' });
  await expect(pill(page)).toContainText('Paused by your agent');
  await pill(page).getByRole('button', { name: 'Resume' }).click();
  // Resume does not answer the question: it is asked again, and Skip still means nothing is sent.
  await expect(pill(page)).toHaveAttribute('data-mode', 'asking');
  await expect(pill(page)).toContainText('About to press “Delete account”');
  await pill(page).getByRole('button', { name: 'Skip' }).click();
  const final = await waitPlan(rig, result.json.plan_id);
  expect(final.status).toBe('done');
  expect(final.steps[0].status).toBe('not_run');
  expect(rig.lab.records.filter((r) => r.route === '/api/delete')).toHaveLength(0);
  await page.close();
});

test('"Delete account" can be skipped or stopped from the pill, and a late-bound match still asks', async () => {
  const page = await openLab(rig, 'secure.html');
  const skip = await run({
    intent: 'Clean up the account', request_id: 'safety-delete-skip', pace: 'fast',
    steps: [
      { do: 'press', target: { role: 'button', name: 'Delete account' } },
      { do: 'fill', target: { role: 'textbox', name: 'Email' }, text: 'kept@example.test' },
    ],
  });
  expect(skip.json.status).toBe('waiting');
  await pill(page).getByRole('button', { name: 'Skip' }).click();
  const skipped = await waitPlan(rig, skip.json.plan_id);
  expect(skipped).toMatchObject({ status: 'done' });
  expect(skipped.steps.map((s: { status: string }) => s.status)).toEqual(['not_run', 'ok']);
  await expect(page.locator('[name=email]')).toHaveValue('kept@example.test');

  // "account" says nothing about deleting; the button it lands on does, so the pill still asks.
  const late = await run({
    intent: 'Open the account button', request_id: 'safety-delete-late', pace: 'fast',
    steps: [{ do: 'press', target: { role: 'button', name: 'account' } }],
  });
  const waiting = late.json.status === 'waiting' ? late.json : await waitPlan(rig, late.json.plan_id, (s) => s === 'waiting');
  expect(waiting.status).toBe('waiting');
  await expect(pill(page)).toContainText('About to press “Delete account”');
  await pill(page).getByRole('button', { name: 'Stop' }).click();
  const stopped = await waitPlan(rig, late.json.plan_id);
  expect(stopped.status).toBe('stopped_by_user');
  await expect.poll(() => handsLog(rig).split('\n').some((line) =>
    line.includes(late.json.plan_id) && line.includes('"source":"browser_pill"') && line.includes('"outcome":"stop"'))).toBe(true);
  expect(rig.lab.records.filter((r) => r.route === '/api/delete')).toHaveLength(0);
  expect((await planState(rig, late.json.plan_id)).steps[0].status).toBe('not_run');
  await page.close();
});

test('no canary or typed secret reaches replies, the event stream or the local log', async () => {
  // Wait until the stream and the log hold the last plan's finish, so every plan above is covered.
  const finishedLast = new RegExp(`event: plan\\.finished\\ndata: [^\\n]*"plan_id":"${lastPlan}"`);
  await expect.poll(() => finishedLast.test(events.raw()), { timeout: 10_000 }).toBe(true);
  await expect.poll(() => handsLog(rig).split('\n').some((line) => line.includes('"kind":"plan.finished"') && line.includes(lastPlan)), { timeout: 10_000 }).toBe(true);
  const raw = events.raw();
  const log = handsLog(rig);
  for (const [where, text] of [['replies', replies.join('\n')], ['events', raw], ['log', log]] as const) {
    expect(text.includes(rig.canary), `${where} leaked the canary`).toBe(false);
    expect(text.includes(TYPED), `${where} leaked typed text`).toBe(false);
  }
  expect(rig.pageErrors).toEqual([]);
});

test('an unanswered pill expires without paying and releases the next plan', async () => {
  const page = await openLab(rig, 'secure.html');
  const paid = rig.lab.records.filter((r) => r.route === '/api/pay').length;
  const policy = path.join(rig.home, 'store', 'hands.json');
  const original = fs.readFileSync(policy, 'utf8');
  try {
    fs.writeFileSync(policy, JSON.stringify({ ...JSON.parse(original), decision_timeout_ms: 1000 }));
    const result = await run({
      intent: 'Check payment', request_id: 'safety-deadline', pace: 'fast',
      steps: [{ do: 'press', target: { role: 'button', name: 'Pay now' } }],
    });
    expect(result.json.status).toBe('waiting');
    await expect(pill(page)).toHaveAttribute('data-mode', 'asking');
    expect(await waitPlan(rig, result.json.plan_id, undefined, 4000)).toMatchObject({ status: 'denied', reason: 'timeout' });
    await expect(pill(page)).not.toHaveAttribute('data-mode', 'asking');
    expect(rig.lab.records.filter((r) => r.route === '/api/pay')).toHaveLength(paid);
    expect((await run({ intent: 'Continue', request_id: 'safety-after-timeout', steps: [{ do: 'wait', ms: 20 }] })).json.status).toBe('done');
    await expect.poll(() => events.raw()).toMatch(/event: decision\.made\ndata: [^\n]*browser_pill[^\n]*timeout/);
  } finally {
    fs.writeFileSync(policy, original);
    await page.close();
  }
});

test('external handoff uses the remaining time and cannot be answered twice', async () => {
  const page = await openLab(rig, 'secure.html');
  const paid = rig.lab.records.filter((r) => r.route === '/api/pay').length;
  const policy = path.join(rig.home, 'store', 'hands.json');
  const original = fs.readFileSync(policy, 'utf8');
  try {
    fs.writeFileSync(policy, JSON.stringify({ ...JSON.parse(original), approval: 'external', decision_timeout_ms: 3000 }));
    const result = await run({
      intent: 'Confirm payment', request_id: 'safety-pass-to-pill', pace: 'fast',
      steps: [{ do: 'press', target: { role: 'button', name: 'Pay now' } }],
    });
    expect(result.json.status).toBe('waiting');
    const question = (await planState(rig, result.json.plan_id));
    expect(question.decision_id).toBeTruthy();
    const handoff = () => fetch(rig.daemon.baseUrl + '/v1/hands/decisions/' + question.decision_id, {
      method: 'POST', headers: { Authorization: 'Bearer ' + rig.daemon.token, 'Content-Type': 'application/json' },
      body: JSON.stringify({ decision: 'ask_human', plan_hash: question.plan_hash }),
    });
    // Let the external stage use half the budget before displaying the pill.
    await page.waitForTimeout(1500);
    expect((await handoff()).status).toBe(200);
    await expect(pill(page)).toHaveAttribute('data-mode', 'asking');
    expect((await handoff()).status).toBe(409);
    expect(await waitPlan(rig, question.plan_id, undefined, 2500)).toMatchObject({ status: 'denied', reason: 'timeout' });
    expect(rig.lab.records.filter((r) => r.route === '/api/pay')).toHaveLength(paid);
  } finally {
    fs.writeFileSync(policy, original);
    await page.close();
  }
});
