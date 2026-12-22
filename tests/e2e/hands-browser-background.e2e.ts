// Quiet background tab invariants:
// 1. Default pace and background_only: true edit/save an inactive tab without switching tabs or stealing focus/typing.
// 2. Slow receiver evidence, stop-during-save safety, replaced editor/no-op refusal, and single-commit formatter.
import { expect, test } from '@playwright/test';
import { openLab, startHandsRig, status, tool, turnHandsOn, waitPlan, type HandsRig, type Json } from './hands-helpers.js';

test.describe.configure({ mode: 'serial' });

let rig: HandsRig;
test.beforeAll(async () => {
  rig = await startHandsRig('background', true);
  await turnHandsOn(rig);
});
test.afterAll(async () => { await rig?.close(); });

const notes = { role: 'textbox', name: 'Notes' };
const original = 'Keep  dry\nOrder 7201, side door';
const corrected = original.replace('7201', '7319');
const save = { do: 'press', target: { role: 'button', name: 'Save draft' } };

async function run(target: string, intent: string, steps: object[]): Promise<Json> {
  const result = await tool(rig, 'hands_run', { target, intent, steps, request_id: crypto.randomUUID() });
  expect(result.json.status, result.text).toBeTruthy();
  return result.json;
}

async function setupBackground() {
  const form = await openLab(rig, 'form.html');
  await form.locator('[name=notes]').fill(original);
  await form.locator('[name=name]').fill('Sample');
  await form.locator('[name=email]').fill('test@example.invalid');
  const target = 'tab:' + (await tool(rig, 'hands_look')).json.binding.tab;
  const other = await openLab(rig, 'widgets.html');
  await other.locator('[name=search]').fill('still typing');
  const session = await rig.browser.context.newCDPSession(form);
  await session.send('Emulation.setFocusEmulationEnabled', { enabled: false });
  expect(await form.evaluate(() => document.hasFocus())).toBe(false);

  // Default hands_status hides inactive tabs once the debounced inventory update arrives; include_hidden=1 exposes it.
  await expect.poll(async () => (await status(rig, true)).targets.some((t: { id: string }) => t.id === target)).toBe(true);
  await expect.poll(async () => (await status(rig, false)).targets.some((t: { id: string }) => t.id === target)).toBe(false);
  expect((await status(rig, false)).surfaces.browser.hidden_tabs).toBeGreaterThanOrEqual(1);

  const worker = rig.browser.serviceWorker;
  const switches = await worker.evaluateHandle(() => {
    const ids: number[] = [];
    const record = ({ tabId }: chrome.tabs.TabActiveInfo) => ids.push(tabId);
    chrome.tabs.onActivated.addListener(record);
    return { ids, record };
  });
  const active = () => worker.evaluate(async () => (await chrome.tabs.query({ active: true }))[0].url);
  const readSearch = () => other.locator('[name=search]').evaluate((el: HTMLInputElement) => ({
    value: el.value, start: el.selectionStart, end: el.selectionEnd, focused: document.activeElement === el,
  }));
  const initial = await readSearch();
  const requests: string[] = [];
  form.on('request', (request) => {
    const p = new URL(request.url()).pathname;
    if (p.startsWith('/api/')) requests.push(p);
  });
  const events = await form.evaluateHandle(() => {
    const log: string[] = [];
    for (const type of ['input', 'change']) {
      document.addEventListener(type, (e) => log.push(type + ':' + (e.target as HTMLInputElement).name));
    }
    document.querySelector('#save-draft')!.addEventListener('click', () => log.push('save'));
    return log;
  });

  async function finish(typed = '') {
    expect(await readSearch()).toEqual({
      ...initial,
      value: initial.value + typed,
      start: initial.start! + typed.length,
      end: initial.end! + typed.length,
    });
    expect(await active()).toBe(other.url());
    expect(await switches.evaluate(({ ids, record }) => {
      chrome.tabs.onActivated.removeListener(record);
      return ids;
    })).toEqual([]);
    expect(rig.pageErrors).toEqual([]);
    await form.close();
    await other.close();
  }
  return { form, other, target, events, requests, finish };
}

test('quiet background edit and strict background_only preserve foreground focus and typing', async () => {
  const { form, other, target, requests, finish } = await setupBackground();

  // Strict background_only refuses non-quiet keyboard shortcuts before any write.
  const edit = { do: 'fill', target: notes, text: 'Quiet' };
  const args = { target, intent: 'Update notes', background_only: true, steps: [edit] };
  const refused = await tool(rig, 'hands_run', { ...args, steps: [edit, { do: 'key', key: 'Tab' }], request_id: 'strict-key' });
  expect(refused.json.reason).toBe('background_unavailable');
  expect(await form.locator('[name=notes]').inputValue()).toBe(original);

  // Strict background_only edit runs while user actively types in the foreground tab.
  const pending = tool(rig, 'hands_run', { ...args, request_id: 'strict-edit' });
  await other.keyboard.type(' here', { delay: 20 });
  const strict = await pending;
  expect(strict.json).toMatchObject({ status: 'done', steps: [{ route: 'dom', evidence: 'value_changed' }] });
  expect(await form.locator('[name=notes]').inputValue()).toBe('Quiet');

  // Slow background save waits for real receiver acknowledgement without bringing tab forward.
  const saved = await run(target, 'Save draft quietly', [{ ...save, expect: { text: 'Draft saved', within_ms: 5000 } }]);
  expect(saved.status).toBe('done');
  expect(await form.locator('#draft-status').textContent()).toBe('Draft saved');
  expect(requests).toEqual(['/api/slow']);
  await finish(' here');
});

test('background stop leaves next edit untouched, and replaced editor or no-op press stops before Save', async () => {
  const { form, target, events, requests, finish } = await setupBackground();

  // No-op press stops before Save.
  const noop = await run(target, 'Choose starter plan', [{ do: 'press', target: { role: 'radio', name: 'Starter' } }, save]);
  expect(noop).toMatchObject({ reason: 'needs_trusted_input', steps: [{ effect: 'noop' }, { status: 'not_run' }] });

  // Editor replaced mid-input fails fill_unverified and never saves.
  await form.locator('[name=notes]').evaluate((field: HTMLTextAreaElement, prior) => {
    field.addEventListener('input', async () => {
      await fetch('/lab.css');
      const replacement = field.cloneNode(true) as HTMLTextAreaElement;
      replacement.value = prior;
      field.replaceWith(replacement);
    }, { once: true });
  }, original);
  const replaced = await run(target, 'Correct Notes', [
    { do: 'select_text', target: notes, text: '7201' },
    { do: 'type', target: notes, text: '7319' },
    save,
  ]);
  expect(replaced.reason).toBe('fill_unverified');
  expect(replaced.steps[2].status).toBe('not_run');
  expect(requests).toEqual([]);

  // Stopping during a slow background save prevents the next step from ever running.
  const reqWait = form.waitForRequest('**/api/slow');
  const inflight = run(target, 'Save then change country', [
    { ...save, expect: { text: 'Draft saved', within_ms: 5000 } },
    { do: 'select', target: { role: 'combobox', name: 'Country' }, option: 'France' },
  ]);
  await reqWait;
  expect((await tool(rig, 'hands_stop', { action: 'stop' })).json.ok).toBe(true);
  const stopped = await waitPlan(rig, (await inflight).plan_id);
  expect(stopped.status).toBe('stopped');
  expect(stopped.steps[1].status).toBe('not_run');
  await expect.poll(() => form.locator('#draft-status').textContent()).toBe('Draft saved');
  expect(await form.locator('select').inputValue()).toBe('');
  expect(await events.jsonValue()).toContain('save');
  await finish();
});
