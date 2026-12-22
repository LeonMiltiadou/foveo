// Core Hands safety & privacy invariants on real pages:
// 1. Promptless default vs explicit ask_origins + linear regex ReDoS safety in real browser look
// 2. Password, OTP, card, CVC, gift card & focused password hard stops + zero canary/typed leaks
// 3. confirm_risky "Pay now" & click_at ask in pill (untrusted script click ignored, pause re-asks)
// 4. "Delete account" Skip/Stop & late-bound match ask
// 5. Unanswered pill expires without paying + external handoff remaining budget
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

test('promptless default runs submits while ask_origins still prompts and ReDoS regex patterns finish immediately', async () => {
  const page = await openLab(rig, 'secure.html');
  expect((await tool(rig, 'hands_status', {})).json.policy.trust_mode).toBe('promptless');
  const paidBefore = rig.lab.records.filter((r) => r.route === '/api/pay').length;
  const ran = await run({
    intent: 'Complete checkout', request_id: 'safety-promptless-pay', pace: 'fast',
    steps: [{ do: 'press', target: { role: 'button', name: 'Pay now' } }],
  });
  expect(ran.json).toMatchObject({ status: 'done' });
  expect(rig.lab.records.filter((r) => r.route === '/api/pay')).toHaveLength(paidBefore + 1);

  // Linear regex invariant through real browser hands_look: catastrophic backtracking patterns never stall.
  const started = Date.now();
  const validRegex = await tool(rig, 'hands_look', { find: '^Pay\\s+now$', match: 'regex' });
  expect(validRegex.text).toContain('button "Pay now"');
  const redos = await tool(rig, 'hands_look', { find: '(a+)+$', match: 'regex' });
  expect(redos.text).not.toContain('button "Pay now"');
  expect(Date.now() - started).toBeLessThan(5_000);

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

test('password, OTP, card, CVC, gift card and focused password fields hard-stop with zero canary/typed leaks', async () => {
  const page = await openLab(rig, 'secure.html');
  const paidBefore = rig.lab.records.filter((r) => r.route === '/api/pay').length;
  const look = await tool(rig, 'hands_look', {});
  replies.push(JSON.stringify(look.raw));

  for (const [i, field] of ['Password', 'One-time code', 'Card number', 'CVC', 'Backup verification code', 'Gift card'].entries()) {
    const result = await run({
      intent: 'Sign in and pay', request_id: `safety-secure-${i}`, pace: 'fast',
      steps: [
        { do: 'fill', target: { role: 'textbox', name: 'Email' }, text: 'grace@example.test' },
        { do: 'fill', target: i % 2 ? { ref: refFor(look.text, new RegExp(`textbox "${field}"`)) } : { role: 'textbox', name: field }, text: TYPED },
        { do: 'press', target: { role: 'button', name: 'Pay now' } },
      ],
    });
    expect(result.json).toMatchObject({ ok: false, reason: 'secure_field' });
    if (result.json.status === 'denied') {
      expect(result.json.steps.map((s: { status: string }) => s.status)).toEqual(['not_run', 'not_run', 'not_run']);
    } else {
      expect(result.json).toMatchObject({ status: 'stopped', reason: 'secure_field' });
      expect(result.json.steps.map((s: { status: string }) => s.status)).toEqual(['ok', 'not_run', 'not_run']);
      await expect(pill(page)).toHaveAttribute('data-mode', 'handback');
      await expect(pill(page)).toContainText('Foveo does not type passwords');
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
  expect(rig.lab.records.filter((r) => r.route === '/api/pay')).toHaveLength(paidBefore);
  await page.close();

  // Zero canary or typed secret leaks across replies, SSE stream, and local audit log.
  const finishedLast = new RegExp(`event: plan\\.finished\\ndata: [^\\n]*"plan_id":"${lastPlan}"`);
  await expect.poll(() => finishedLast.test(events.raw()), { timeout: 10_000 }).toBe(true);
  await expect.poll(() => handsLog(rig).split('\n').some((line) => line.includes('"kind":"plan.finished"') && line.includes(lastPlan)), { timeout: 10_000 }).toBe(true);
  for (const [where, text] of [['replies', replies.join('\n')], ['events', events.raw()], ['log', handsLog(rig)]] as const) {
    expect(text.includes(rig.canary), `${where} leaked the canary`).toBe(false);
    expect(text.includes(TYPED), `${where} leaked typed text`).toBe(false);
  }
});

test('"Pay now" press and click_at ask in pill, ignore untrusted clicks, and re-ask after pause', async () => {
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

  // Untrusted page script click on Allow is ignored.
  await page.evaluate(() => {
    for (const host of document.querySelectorAll('#foveo-root')) (host.shadowRoot?.querySelector('button[data-act=allow]') as HTMLElement | null)?.click();
  });
  await page.waitForTimeout(400);
  await expect(pill(page)).toHaveAttribute('data-mode', 'asking');
  expect(rig.lab.records.filter((r) => r.route === '/api/pay')).toHaveLength(paidBefore);

  // Agent pause during question re-asks on Resume.
  expect((await tool(rig, 'hands_stop', { action: 'pause' })).json).toMatchObject({ ok: true, status: 'paused' });
  await expect(pill(page)).toContainText('Paused by your agent');
  await pill(page).getByRole('button', { name: 'Resume' }).click();
  await expect(pill(page)).toHaveAttribute('data-mode', 'asking');

  await pill(page).getByRole('button', { name: 'Allow' }).click();
  const done = await waitPlan(rig, result.json.plan_id);
  expect(done.status).toBe('done');
  expect(rig.lab.records.filter((r) => r.route === '/api/pay')).toHaveLength(paidBefore + 1);

  // click_at landing on "Pay now" asks just like press, and refuses to run if its form mutates while waiting!
  await page.evaluate(() => {
    const dest = document.createElement('input');
    dest.name = 'destination';
    dest.readOnly = true;
    dest.value = 'West';
    document.getElementById('pay')!.closest('form')!.prepend(dest);
  });
  const button = page.getByRole('button', { name: 'Pay now' });
  await button.scrollIntoViewIfNeeded();
  const box = (await button.boundingBox())!;
  const paidBeforeMutate = rig.lab.records.filter((r) => r.route === '/api/pay').length;
  const mutated = await run({
    intent: 'Click pay button point', request_id: 'safety-pay-point-mutated', pace: 'fast',
    steps: [{ do: 'click_at', x: box.x + box.width / 2, y: box.y + box.height / 2, space: 'window' }],
  });
  expect(mutated.json).toMatchObject({ status: 'waiting' });
  await expect(pill(page)).toContainText('About to press “Pay now”');
  // Mutate a non-secure field inside the Payment form while the approval pill is open!
  await page.evaluate(() => { (document.querySelector('[name=destination]') as HTMLInputElement).value = 'North'; });
  await pill(page).getByRole('button', { name: 'Allow' }).click();
  const refused = await waitPlan(rig, mutated.json.plan_id);
  expect(refused).toMatchObject({ status: 'stopped', reason: 'target_changed' });
  expect(rig.lab.records.filter((r) => r.route === '/api/pay')).toHaveLength(paidBeforeMutate);
  await page.close();
});

test('"Delete account" can be skipped or stopped, and late-bound matches still ask', async () => {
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

  const late = await run({
    intent: 'Open account button', request_id: 'safety-delete-late', pace: 'fast',
    steps: [{ do: 'press', target: { role: 'button', name: 'account' } }],
  });
  const waiting = late.json.status === 'waiting' ? late.json : await waitPlan(rig, late.json.plan_id, (s) => s === 'waiting');
  expect(waiting.status).toBe('waiting');
  await expect(pill(page)).toContainText('About to press “Delete account”');
  await pill(page).getByRole('button', { name: 'Stop' }).click();
  const stopped = await waitPlan(rig, late.json.plan_id);
  expect(stopped.status).toBe('stopped_by_user');
  expect(rig.lab.records.filter((r) => r.route === '/api/delete')).toHaveLength(0);
  await page.close();
});

test('unanswered pill expires without paying and external handoff respects remaining budget', async () => {
  const page = await openLab(rig, 'secure.html');
  const paid = rig.lab.records.filter((r) => r.route === '/api/pay').length;
  const policy = path.join(rig.home, 'store', 'hands.json');
  const original = fs.readFileSync(policy, 'utf8');
  try {
    fs.writeFileSync(policy, JSON.stringify({ ...JSON.parse(original), approval: 'external', decision_timeout_ms: 2500 }));
    const result = await run({
      intent: 'Confirm payment', request_id: 'safety-pass-to-pill', pace: 'fast',
      steps: [{ do: 'press', target: { role: 'button', name: 'Pay now' } }],
    });
    expect(result.json.status).toBe('waiting');
    const question = await planState(rig, result.json.plan_id);
    const handoff = () => fetch(rig.daemon.baseUrl + '/v1/hands/decisions/' + question.decision_id, {
      method: 'POST', headers: { Authorization: 'Bearer ' + rig.daemon.token, 'Content-Type': 'application/json' },
      body: JSON.stringify({ decision: 'ask_human', plan_hash: question.plan_hash }),
    });
    await page.waitForTimeout(1000);
    expect((await handoff()).status).toBe(200);
    await expect(pill(page)).toHaveAttribute('data-mode', 'asking');
    expect((await handoff()).status).toBe(409);
    expect(await waitPlan(rig, question.plan_id, undefined, 3000)).toMatchObject({ status: 'denied', reason: 'timeout' });
    expect(rig.lab.records.filter((r) => r.route === '/api/pay')).toHaveLength(paid);
    expect((await run({ intent: 'Continue', request_id: 'safety-after-timeout', steps: [{ do: 'wait', ms: 20 }] })).json.status).toBe('done');
  } finally {
    fs.writeFileSync(policy, original);
    setTrustMode('promptless');
    await page.close();
  }
  expect(rig.pageErrors).toEqual([]);
});
