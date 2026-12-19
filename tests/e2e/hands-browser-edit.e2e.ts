// Exercise the built extension through MCP. Read the actual controls and requests independently.
import { expect, test } from '@playwright/test';
import { openLab, startHandsRig, tool, turnHandsOn, type HandsRig } from './hands-helpers.js';

let rig: HandsRig;
test.beforeAll(async () => {
  rig = await startHandsRig('edit');
  await turnHandsOn(rig);
});
test.afterAll(async () => { await rig?.close(); });

const notes = { role: 'textbox', name: 'Notes' };
const save = { do: 'press', target: { role: 'button', name: 'Save draft' } };
const exact = (value: string) => ({ target: notes, value, match: 'exact', within_ms: 0 });
const run = async (intent: string, steps: object[]) =>
  (await tool(rig, 'hands_run', { intent, steps, request_id: crypto.randomUUID(), pace: 'fast' })).json;

test('replace just the selected number, diagnose a wrong line break and recover without retyping', async () => {
  const page = await openLab(rig, 'form.html');
  const field = page.getByRole('textbox', { name: 'Notes' });
  const original = 'Order 7082\nKeep  "blue" \\n';
  const corrected = original.replace('7082', '7165');
  await field.fill(original);
  const requests: string[] = [];
  page.on('request', request => {
    const path = new URL(request.url()).pathname;
    if (path.startsWith('/api/')) requests.push(path);
  });

  const look = await tool(rig, 'hands_look');
  expect(look.text).toContain('value=' + JSON.stringify(original));
  const result = await run('Correct the order number', [
    { do: 'select_text', target: notes, text: '7082' },
    { do: 'type', text: '7165', expect: exact(corrected.replace('\n', ' ')) },
    save,
  ]);
  expect(result).toMatchObject({ status: 'stopped', reason: 'expect_failed' });
  expect(result.steps[0]).toMatchObject({ effect: 'confirmed', evidence: 'selection_changed' });
  expect(result.steps[1]).toMatchObject({ status: 'failed', effect: 'confirmed', evidence: 'value_changed' });
  expect(result.steps[2].status).toBe('not_run');
  expect(result.context).toContain('value=' + JSON.stringify(corrected));
  expect(requests).toEqual([]);
  expect(await field.inputValue()).toBe(corrected);

  const recovery = await run('Check the corrected draft and save once', [
    { do: 'assert', expect: exact(corrected) }, save, { do: 'wait', until: { text: 'Draft saved' } },
  ]);
  expect(recovery.status).toBe('done');
  await expect(page.locator('#draft-status')).toHaveText('Draft saved');
  expect(await field.inputValue()).toBe(corrected);
  expect(requests).toEqual(['/api/slow']);
  await page.locator('#order').screenshot({ path: test.info().outputPath('corrected-draft.png') });
  await page.close();
  expect(rig.pageErrors).toEqual([]);
});

test('Backspace reports a value change, and no change at the start', async () => {
  const page = await openLab(rig, 'form.html');
  const field = page.locator('[name=notes]');
  await field.fill('Batch 24OLD\nKeep dry');
  const result = await run('Remove a duplicate suffix', [
    { do: 'select_text', target: notes, text: 'OLD' },
    { do: 'key', key: 'Backspace', expect: exact('Batch 24\nKeep dry') },
    { do: 'select_text', target: notes, range: { start: 0, length: 0 } },
    { do: 'key', target: notes, key: 'Backspace' },
  ]);
  expect(await field.inputValue()).toBe('Batch 24\nKeep dry');
  expect(result.status).toBe('done');
  expect(result.steps[1]).toMatchObject({ effect: 'confirmed', evidence: 'value_changed' });
  expect(result.steps[3].effect).toBe('noop');
  expect(result.steps[3].evidence).toBeUndefined();
  await page.close();
});

test('targeted typing replaces a selected range in one edit and ordinary typing still appends', async () => {
  const page = await openLab(rig, 'form.html');
  const field = page.locator('[name=name]');
  const target = { role: 'textbox', name: 'Full name' };
  const replacement = 'a longer replacement 🛠️ in the middle';
  await field.fill('A old Z');
  const result = await run('Change the middle and append a suffix', [
    { do: 'select_text', target, range: { start: 2, length: 3 } },
    { do: 'type', target, text: replacement, expect: { value: `A ${replacement} Z`, match: 'exact' } },
    { do: 'type', text: '!' },
  ]);
  expect(result.status).toBe('done');
  expect(result.steps[1]).toMatchObject({ effect: 'confirmed', evidence: 'value_changed', verification: 'editor_only' });
  expect(await field.inputValue()).toBe(`A ${replacement} Z!`);

  // A highlighted word from a previous plan does not authorize replacement here.
  expect((await run('Highlight a word', [{ do: 'select_text', target, text: 'longer' }])).status).toBe('done');
  expect((await run('Append to the field', [{ do: 'type', target, text: '?' }])).status).toBe('done');
  expect(await field.inputValue()).toBe(`A ${replacement} Z!?`);
  await page.close();
});

test('a lost selection or changed field stops before typing or saving', async () => {
  const page = await openLab(rig, 'form.html');
  const field = page.locator('[name=notes]');
  for (const change of ['collapse', 'rewrite', 'redirect']) {
    await field.fill('A old Z');
    await field.evaluate((input: HTMLTextAreaElement, change) => {
      input.onselect = () => {
        // Ignore a pending select event from setting up the field.
        if (input.selectionStart !== 2 || input.selectionEnd !== 5) return;
        input.onselect = null;
        input.dataset.changed = change;
        if (change === 'collapse') input.setSelectionRange(0, 0);
        if (change === 'rewrite') {
          input.value = 'A new Z';
          input.setSelectionRange(2, 5);
        }
        if (change === 'redirect') document.querySelector<HTMLInputElement>('[name=name]')!.focus();
      };
    }, change);
    const result = await run('Replace the selected word', [
      { do: 'select_text', target: notes, text: 'old' },
      { do: 'type', text: 'replacement' }, save,
    ]);
    expect(await field.getAttribute('data-changed')).toBe(change);
    expect(result, change).toMatchObject({ status: 'stopped', reason: 'focus_elsewhere' });
    expect(result.steps[2].status).toBe('not_run');
    expect(await field.inputValue()).toBe(change === 'rewrite' ? 'A new Z' : 'A old Z');
    expect(await page.locator('[name=name]').inputValue()).toBe('');
    expect(await page.locator('#draft-status').textContent()).toBe('');
  }
  await page.close();
});

test('look and failed checks bound quoted values and withhold secure fields', async () => {
  const page = await openLab(rig, 'form.html');
  const prefix = 'Line one\n' + 'x'.repeat(31);
  await page.locator('[name=notes]').fill(prefix + 'HIDDEN_TAIL'.repeat(500));
  const result = await run('Verify the draft', [{ do: 'assert', expect: exact('something else') }]);
  expect(result.reason).toBe('assert_failed');
  for (const text of [(await tool(rig, 'hands_look')).text, result.context]) {
    expect(text).toContain('value=' + JSON.stringify(prefix) + ' (truncated)');
    expect(text).not.toContain('HIDDEN_TAIL');
  }
  await page.goto(rig.lab.url('secure.html'));
  const check = await run('Check a protected field', [
    { do: 'assert', expect: { target: { role: 'textbox', name: 'Password' }, value: 'absent', within_ms: 0 } },
  ]);
  expect(check.reason).toBe('assert_failed');
  expect(check.context).toContain('expected value: secure field');
  expect(JSON.stringify(check)).not.toContain(rig.canary);
  expect((await tool(rig, 'hands_look')).text).not.toContain(rig.canary);
  await page.close();
});

test('the MCP tool list explains replacement, append and line breaks before editing', async () => {
  const { tools } = await rig.mcp.listTools();
  const description = (name: string) => tools.find(t => t.name === name)?.description;
  expect(description('hands_run')).toMatch(/appends.*select_text.*replaces/);
  expect(description('hands_run')).toContain('line breaks');
  expect(description('hands_look')).toContain('\\n');
  expect(rig.pageErrors).toEqual([]);
});

test('one Notes edit commits once on blur and pressing a radio verifies its checked state', async () => {
  const page = await openLab(rig, 'form.html');
  const field = page.locator('[name=notes]');
  await field.fill('Batch 15\nKeep cool');
  await field.blur();
  await field.evaluate((input: HTMLTextAreaElement) => {
    input.dataset.events = '';
    for (const kind of ['input', 'change']) input.addEventListener(kind, () => {
      input.dataset.events += kind + '|' + input.value + '|';
    });
  });
  const result = await run('Correct the batch, choose France, Pro and gift wrap', [
    { do: 'select_text', target: notes, text: '15' },
    { do: 'type', target: notes, text: '27', expect: exact('Batch 27\nKeep cool') },
    { do: 'select', target: { role: 'combobox', name: 'Country' }, option: 'France' },
    { do: 'press', target: { role: 'radio', name: 'Pro' } },
    { do: 'toggle', target: { role: 'checkbox', name: 'Gift wrap' }, on: true },
  ]);
  expect(await field.inputValue()).toBe('Batch 27\nKeep cool');
  expect.soft(await field.getAttribute('data-events')).toBe('input|Batch 27\nKeep cool|change|Batch 27\nKeep cool|');
  await expect(page.getByLabel('Country')).toHaveValue('fr');
  await expect(page.getByLabel('Pro', { exact: true })).toBeChecked();
  await expect(page.getByLabel('Starter')).not.toBeChecked();
  expect.soft(result.steps[3]).toMatchObject({ status: 'ok', effect: 'confirmed', evidence: 'checked_changed' });
  expect(result.status).toBe('done');
  await expect(page.getByLabel('Gift wrap')).toBeChecked();

  const unchanged = await run('Press the selected plan again', [
    { do: 'press', target: { role: 'radio', name: 'Pro' } }, save,
  ]);
  expect(unchanged.reason).toBe('needs_trusted_input');
  expect(unchanged.steps[0].effect).toBe('noop');
  expect(unchanged.steps[1].status).toBe('not_run');
  await page.close();
});
