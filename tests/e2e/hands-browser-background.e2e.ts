import { expect, test } from '@playwright/test';
import { openLab, startHandsRig, status, tool, turnHandsOn, waitPlan, type HandsRig, type Json } from './hands-helpers.js';

let rig: HandsRig;
test.beforeAll(async () => {
  rig = await startHandsRig('background', true);
  await turnHandsOn(rig);
});
test.afterAll(async () => { await rig?.close(); });

const notes = { role: 'textbox', name: 'Notes' };
const original = 'Keep  dry\nOrder 7201, side door';
const corrected = original.replace('7201', '7319');
const steps = [
  { do: 'select_text', target: notes, text: '7201' },
  { do: 'type', target: notes, text: '7319', expect: { target: notes, value: corrected, match: 'exact' } },
  { do: 'select', target: { role: 'combobox', name: 'Country' }, option: 'France' },
  { do: 'press', target: { role: 'radio', name: 'Pro' } },
  { do: 'toggle', target: { role: 'checkbox', name: 'Gift wrap' }, on: true },
];
const save = { do: 'press', target: { role: 'button', name: 'Save draft' } };

async function run(target: string, intent: string, steps: object[]): Promise<Json> {
  const start = Date.now();
  const result = await tool(rig, 'hands_run', { target, intent, steps, request_id: crypto.randomUUID() });
  expect(result.json.status, result.text).toBeTruthy();
  return { ...result.json, elapsed: Date.now() - start };
}

async function setup(background: boolean) {
  const form = await openLab(rig, 'form.html');
  await form.locator('[name=notes]').fill(original);
  await form.locator('[name=name]').fill('Sample');
  await form.locator('[name=email]').fill('test@example.invalid');
  await form.locator('#editor').fill('Keep this');
  const target = 'tab:' + (await tool(rig, 'hands_look')).json.binding.tab;
  const other = await openLab(rig, 'widgets.html');
  await other.locator('[name=search]').fill('still typing');
  // Playwright otherwise reports focus even after switching away from the draft.
  const session = await rig.browser.context.newCDPSession(form);
  await session.send('Emulation.setFocusEmulationEnabled', { enabled: false });
  if (!background) await form.bringToFront();
  if (background) expect(await form.evaluate(() => document.hasFocus())).toBe(false);
  await expect.poll(async () => (await status(rig)).targets.some((t: { id: string }) => t.id === target)).toBe(true);
  // Detect even a brief switch away and back while the plan runs.
  const worker = rig.browser.serviceWorker;
  const switches = await worker.evaluateHandle(() => {
    const ids: number[] = [];
    const record = ({ tabId }: chrome.tabs.TabActiveInfo) => ids.push(tabId);
    chrome.tabs.onActivated.addListener(record);
    return { ids, record };
  });
  const active = () => worker.evaluate(async () => (await chrome.tabs.query({ active: true }))[0].url);
  const front = background ? other : form;
  expect(await active()).toBe(front.url());
  const readSearch = () => other.locator('[name=search]').evaluate((el: HTMLInputElement) => ({
    value: el.value, start: el.selectionStart, end: el.selectionEnd, focused: document.activeElement === el,
    orders: document.querySelector('#orders')!.textContent, scroll: scrollY,
  }));
  const initial = await readSearch();
  const requests: string[] = [];
  form.on('request', request => {
    const path = new URL(request.url()).pathname;
    if (path.startsWith('/api/')) requests.push(path);
  });
  const events = await form.evaluateHandle(() => {
    const log: string[] = [];
    for (const type of ['input', 'change']) {
      document.addEventListener(type, e => log.push(type + ':' + (e.target as HTMLInputElement).name));
    }
    document.querySelector('#save-draft')!.addEventListener('click', () => log.push('save'));
    document.addEventListener('submit', () => log.push('submit'));
    return log;
  });
  async function finish(typed = '') {
    expect(await readSearch()).toEqual({ ...initial, value: initial.value + typed,
      start: initial.start! + typed.length, end: initial.end! + typed.length });
    expect(await active()).toBe(front.url());
    expect(await switches.evaluate(({ ids, record }) => {
      chrome.tabs.onActivated.removeListener(record);
      return ids;
    })).toEqual([]);
    expect(rig.pageErrors).toEqual([]);
    expect(rig.lab.records).toEqual([]);
    await form.close();
    await other.close();
  }
  return { form, other, target, events, requests, finish };
}

test('default pace edits and saves a draft without bringing its tab forward', async () => {
  test.setTimeout(120_000);
  const timings = () => ({ edits: [] as number[], save: [] as number[] });
  const samples = { front: timings(), back: timings() };
  for (let pair = 0; pair < 3; pair++) {
    for (const tab of ['front', 'back'] as const) {
      const { form, target, events, requests, finish } = await setup(tab === 'back');
      const draft = await run(target, 'Correct the reference and update delivery', steps);
      expect(draft.status).toBe('done');
      expect(draft.steps.map((s: Json) => s.evidence)).toEqual([
        'selection_changed', 'value_changed', 'value_changed', 'checked_changed', 'checked_changed',
      ]);
      const start = Date.now();
      const saved = await run(target, 'Save the draft', [save]);
      expect(saved.status).toBe('done');
      // The press returning is separate from the page acknowledging the slow response.
      await expect.poll(() => form.locator('#draft-status').textContent(), { intervals: [25] }).toBe('Draft saved');
      console.log({ tab, stepsMs: draft.steps.map((s: Json) => s.ms), editsMs: draft.elapsed,
        pressMs: saved.elapsed, acknowledgedMs: Date.now() - start });
      samples[tab].edits.push(draft.elapsed);
      samples[tab].save.push(saved.elapsed);
      expect(await form.locator('#order').evaluate((el: HTMLFormElement) => Object.fromEntries(new FormData(el)))).toEqual({
        name: 'Sample', email: 'test@example.invalid', notes: corrected, country: 'fr', plan: 'pro', gift: 'on',
      });
      expect(await form.locator('#editor').textContent()).toBe('Keep this');
      expect(await events.jsonValue()).toEqual([
        'input:notes', 'change:notes', 'input:country', 'change:country',
        'input:plan', 'change:plan', 'input:gift', 'change:gift', 'save',
      ]);
      expect(requests).toEqual(['/api/slow']);
      if (pair === 0 && tab === 'back') {
        await form.locator('#order').screenshot({ path: test.info().outputPath('draft-acknowledged.png') });
      }
      await finish();
    }
  }
  // Compare paired runs on this machine, allowing for scheduler noise on shared runners.
  const median = (ms: number[]) => ms.sort((a, b) => a - b)[1];
  expect(median(samples.back.edits)).toBeLessThan(2 * median(samples.front.edits) + 500);
  expect(median(samples.back.save)).toBeLessThan(2 * median(samples.front.save) + 350);
});

test('a replaced editor and a press with no effect both stop before Save', async () => {
  const { form, target, events, requests, finish } = await setup(true);
  const noop = await run(target, 'Choose the starter plan', [
    { do: 'press', target: { role: 'radio', name: 'Starter' } }, save,
  ]);
  expect(noop).toMatchObject({ reason: 'needs_trusted_input', steps: [{ effect: 'noop' }, { status: 'not_run' }] });
  await form.locator('[name=notes]').evaluate((field: HTMLTextAreaElement, prior) => {
    field.addEventListener('input', async () => {
      await fetch('/lab.css');
      const replacement = field.cloneNode(true) as HTMLTextAreaElement;
      replacement.value = prior;
      field.replaceWith(replacement);
    }, { once: true });
  }, original);
  const result = await run(target, 'Correct Notes', [steps[0], { do: 'type', target: notes, text: '7319' }, save]);
  expect(result.reason).toBe('fill_unverified');
  expect(result.steps[2].status).toBe('not_run');
  expect(await form.locator('[name=notes]').inputValue()).toBe(original);
  expect((await events.jsonValue()).filter(e => e.startsWith('input'))).toEqual(['input:notes']);
  expect(requests).toEqual([]);
  await finish();
});

const saveAndCheck = { ...save, expect: { text: 'Draft saved', within_ms: 5000 } };

test('a check waits for the actual slow response in the other tab', async () => {
  const { form, target, events, requests, finish } = await setup(true);
  const result = await run(target, 'Check the draft acknowledgement', [saveAndCheck]);
  expect(result.status).toBe('done');
  expect(await form.locator('#draft-status').textContent()).toBe('Draft saved');
  expect(await events.jsonValue()).toEqual(['save']);
  expect(requests).toEqual(['/api/slow']);
  await finish();
});

test('stopping a background save leaves the next edit untouched even after the response', async () => {
  const { form, target, events, requests, finish } = await setup(true);
  const request = form.waitForRequest('**/api/slow');
  const pending = run(target, 'Save and then change the country', [saveAndCheck, steps[2]]);
  await request;
  expect(await form.locator('#draft-status').textContent()).toBe('Saving…');
  expect((await tool(rig, 'hands_stop', { action: 'stop' })).json.ok).toBe(true);
  const stopped = await waitPlan(rig, (await pending).plan_id);
  expect(stopped.status).toBe('stopped');
  expect(stopped.steps[0].status).toBe('unknown');
  expect(stopped.steps[1].status).toBe('not_run');
  await expect.poll(() => form.locator('#draft-status').textContent()).toBe('Draft saved');
  expect(await form.locator('select').inputValue()).toBe('');
  expect(await events.jsonValue()).toEqual(['save']);
  expect(requests).toEqual(['/api/slow']);
  await finish();
});

for (const answer of ['late', 'clock', 'failed'] as const) {
  test(`receiver evidence: ${answer} with no progress message`, async () => {
    const { form, target, finish } = await setup(true);
    await form.evaluate(answer => {
      const button = document.querySelector('#save-draft')!;
      const fresh = button.cloneNode(true) as HTMLButtonElement;
      button.replaceWith(fresh);
      fresh.setAttribute('aria-controls', 'draft-status');
      fresh.onclick = async () => {
        fresh.dataset.calls = String(Number(fresh.dataset.calls ?? 0) + 1);
        if (answer === 'late') {
          await fetch('/api/slow');
          document.querySelector('#draft-status')!.textContent = 'Saved';
        } else if (answer === 'failed') {
          fresh.textContent = 'Saving…';
          document.querySelector('#draft-status')!.textContent = 'Save failed';
        } else {
          setInterval(() => { document.querySelector('#words')!.textContent = String(Date.now()); }, 30);
        }
      };
    }, answer);
    const result = await run(target, 'Save once', [save]);
    await expect(form.locator('#save-draft')).toHaveAttribute('data-calls', '1');
    if (answer === 'late') {
      expect(result.steps[0]).toMatchObject({ effect: 'confirmed', evidence: 'receiver_changed' });
      expect(await form.locator('#draft-status').textContent()).toBe('Saved');
    } else expect(result.reason).toBe('needs_trusted_input');
    await finish();
  });
}

test('strict inactive edit preserves the foreground and refuses a shortcut before the first write', async () => {
  const { form, other, target, finish } = await setup(true);
  const edit = { do: 'fill', target: notes, text: 'Quiet' };
  const args = { target, intent: 'Update notes', background_only: true, steps: [edit] };
  const refused = await tool(rig, 'hands_run', { ...args, steps: [edit, { do: 'key', key: 'Tab' }], request_id: 'strict-key' });
  expect(refused.json.reason).toBe('background_unavailable');
  expect(await form.locator('[name=notes]').inputValue()).toBe(original);
  const preview = await tool(rig, 'hands_run', { ...args, mode: 'preview' });
  expect(preview.json.steps[0].route).toBe('dom');
  await form.locator('[name=notes]').evaluate(el => el.replaceWith(el.cloneNode(true)));
  const stale = await tool(rig, 'hands_run', { ...args, expected_plan_hash: preview.json.plan_hash, request_id: 'strict-stale' });
  expect(stale.json.error).toBe('plan_hash_mismatch');
  const current = await tool(rig, 'hands_run', { ...args, mode: 'preview' });
  const strict = { ...args, expected_plan_hash: current.json.plan_hash, request_id: 'strict-edit' };
  const pending = tool(rig, 'hands_run', strict);
  await other.keyboard.type(' here', { delay: 20 });
  const result = await pending;
  expect(result.json).toMatchObject({ status: 'done', steps: [{ route: 'dom', evidence: 'value_changed' }] });
  expect(await form.locator('[name=notes]').inputValue()).toBe('Quiet');
  expect((await tool(rig, 'hands_run', strict)).json.plan_id).toBe(result.json.plan_id);
  expect((await tool(rig, 'hands_run', { ...strict, background_only: false })).json.error).toBe('conflict');
  await finish(' here');
});

test('repeat save observes the same acknowledgement after a real busy transition', async () => {
  const { target, form, events, finish } = await setup(true);
  await form.locator('#draft-status').evaluate(el => { el.textContent = 'Draft saved'; });
  const result = await run(target, 'Save the draft again', [save]);
  expect(result).toMatchObject({ status: 'done', steps: [{ evidence: 'receiver_changed' }] });
  await expect(form.locator('#draft-status')).toHaveText('Draft saved');
  expect(await events.jsonValue()).toEqual(['save']);
  await finish();
});

test('unchanged fill binds the addressed editor for a following untargeted type', async () => {
  const { target, form, finish } = await setup(false);
  await form.locator('[name=email]').focus();
  const result = await run(target, 'Append to the existing notes', [
    { do: 'fill', target: notes, text: original }, { do: 'type', text: ' today' },
  ]);
  expect(result.status).toBe('done');
  expect(await form.locator('[name=email]').inputValue()).toBe('test@example.invalid');
  expect(await form.locator('[name=notes]').inputValue()).toBe(original + ' today');
  await finish();
});

for (const selfCommit of [true, false]) {
  test('quiet formatter commits once with self-commit ' + selfCommit, async () => {
    const { target, form, events, finish } = await setup(true);
    await form.locator('[name=notes]').evaluate((field: HTMLTextAreaElement, own) => {
      field.addEventListener('input', () => {
        if (own) field.dispatchEvent(new Event('change', { bubbles: true }));
        else field.value = field.value.toUpperCase();
      });
    }, selfCommit);
    const value = selfCommit ? 'abc' : 'ABC';
    const result = await tool(rig, 'hands_run', { target, intent: 'Commit once', background_only: true,
      request_id: crypto.randomUUID(), steps: [{ do: 'fill', target: notes, text: 'abc', expect: { value, match: 'exact' } }] });
    expect(result.json).toMatchObject({ status: 'done', steps: [{ route: 'dom', evidence: 'value_changed' }] });
    expect(await form.locator('[name=notes]').inputValue()).toBe(value);
    expect((await events.jsonValue()).sort()).toEqual(['change:notes', 'input:notes']);
    await finish();
  });
}
