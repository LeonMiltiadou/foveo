// Core stop-guard invariants on real pages:
// 1. Browser confirm, unexpected vs expected modal, unexpected URL change, ambiguous target, stale ref, and no-op trusted-input control
// 2. Combobox (custom + native disabled/ambiguous), date partial-edit, and editor readback guards
// 3. Scroll viewport checks, occluded control/list refusal, and scroll-limit no-op
import { expect, test } from '@playwright/test';
import { openLab, refFor, startHandsRig, tool, turnHandsOn, type HandsRig } from './hands-helpers.js';

test.describe.configure({ mode: 'serial' });

let rig: HandsRig;

test.beforeAll(async () => {
  rig = await startHandsRig('stops');
  await turnHandsOn(rig);
});

test.afterAll(async () => {
  await rig?.close();
});

const statuses = (json: Record<string, any>) => (json.steps as Array<{ status: string }>).map((s) => s.status);

test('dialogs, unexpected URL change, ambiguous target, stale ref, and no-op trusted control stop cleanly', async () => {
  const page = await openLab(rig, 'widgets.html');

  // 1. Browser confirm dialog stops plan immediately.
  page.once('dialog', (dialog) => { setTimeout(() => void dialog.dismiss(), 400); });
  const confirmRun = await tool(rig, 'hands_run', {
    intent: 'Reset and search', request_id: 'stop-confirm', pace: 'fast',
    steps: [
      { do: 'press', target: { role: 'button', name: 'Reset everything' } },
      { do: 'fill', target: { role: 'textbox', name: 'Search' }, text: 'nope' },
    ],
  });
  expect(confirmRun.json).toMatchObject({ status: 'stopped', reason: 'dialog' });
  expect(statuses(confirmRun.json)).toEqual(['unknown', 'not_run']);

  // 2. Unexpected page dialog stops; declared expect.visible dialog continues.
  const surprise = await tool(rig, 'hands_run', {
    intent: 'Open settings', request_id: 'stop-modal', pace: 'fast',
    steps: [
      { do: 'press', target: { role: 'button', name: 'Open settings' } },
      { do: 'fill', target: { role: 'textbox', name: 'Search' }, text: 'nope' },
    ],
  });
  expect(surprise.json).toMatchObject({ status: 'stopped', reason: 'dialog' });
  await page.locator('#close-settings').evaluate((b: HTMLButtonElement) => b.click());
  const expected = await tool(rig, 'hands_run', {
    intent: 'Turn on dark mode', request_id: 'stop-modal-ok', pace: 'fast',
    steps: [
      { do: 'press', target: { role: 'button', name: 'Open settings' }, expect: { visible: { role: 'dialog', name: 'Settings' } } },
      { do: 'toggle', target: { role: 'checkbox', name: 'Dark mode' }, on: true },
      { do: 'press', target: { role: 'button', name: 'Close' } },
    ],
  });
  expect(expected.json).toMatchObject({ status: 'done' });

  // 3. Ambiguous target returns candidates as refs.
  const ambig = await tool(rig, 'hands_run', {
    intent: 'Edit note', request_id: 'stop-ambig', pace: 'fast',
    steps: [{ do: 'press', target: { role: 'button', name: 'Edit' } }],
  });
  expect(ambig.json).toMatchObject({ status: 'stopped', reason: 'ambiguous_target' });
  expect(String(ambig.json.context).match(/button "Edit" \[g\d+:e\d+\]/g)).toHaveLength(2);

  // 4. Stale ref stops with fresh refs, never guessing.
  const look = await tool(rig, 'hands_look', { find: 'Archive' });
  const oldRef = refFor(look.text, /button "Archive note 1A"/);
  await tool(rig, 'hands_run', { intent: 'Refresh', request_id: 'stop-refresh', pace: 'fast', steps: [{ do: 'press', target: { role: 'button', name: 'Refresh list' } }] });
  const stale = await tool(rig, 'hands_run', {
    intent: 'Archive note', request_id: 'stop-stale', pace: 'fast',
    steps: [{ do: 'press', target: { ref: oldRef } }],
  });
  expect(stale.json).toMatchObject({ status: 'stopped', reason: 'stale_ref' });
  expect(String(stale.json.context)).toMatch(/button "Archive note 2A" \[g\d+:e\d+\]/);

  // 5. Control ignoring scripted clicks reports needs_trusted_input honestly.
  const noop = await tool(rig, 'hands_run', {
    intent: 'Verify', request_id: 'stop-trusted', pace: 'fast',
    steps: [{ do: 'press', target: { role: 'button', name: 'Verify you are human' } }],
  });
  expect(noop.json).toMatchObject({ status: 'stopped', reason: 'needs_trusted_input' });

  // 6. Unexpected URL change stops and returns fresh refs.
  const urlChange = await tool(rig, 'hands_run', {
    intent: 'Go on', request_id: 'stop-url', pace: 'fast',
    steps: [
      { do: 'press', target: { role: 'button', name: 'Next step' } },
      { do: 'fill', target: { role: 'textbox', name: 'Search' }, text: 'nope' },
    ],
  });
  expect(urlChange.json).toMatchObject({ status: 'stopped', reason: 'url_changed' });
  expect(statuses(urlChange.json)).toEqual(['ok', 'not_run']);
  await page.close();
});

test('combobox scope/disabled guards, date partial-edit refusal, and editor readback verification', async () => {
  // Custom combobox picks only from its own list.
  const widgets = await openLab(rig, 'widgets.html');
  const picked = await tool(rig, 'hands_run', {
    intent: 'Pick size', request_id: 'stops-combo', pace: 'fast',
    steps: [{ do: 'select', target: { role: 'combobox', name: 'Size' }, option: 'Large' }],
  });
  expect(picked.json).toMatchObject({ status: 'done' });
  await expect(widgets.locator('#size')).toHaveText('Size: Large');
  await expect(widgets.locator('#status')).not.toHaveText('Base: Large');
  await widgets.close();

  // Native disabled/ambiguous option refusal + partial date refusal + reset-edit fill_unverified.
  const page = await openLab(rig, 'form.html');
  await page.evaluate(() => {
    const panel = document.createElement('section');
    panel.innerHTML =
      '<select aria-label="Size"><option>Small</option><option disabled>Blocked</option><option>Same</option><option>Same</option></select>' +
      '<input type="date" aria-label="Visit date" value="2025-08-01">';
    document.body.prepend(panel);
  });
  const blocked = await tool(rig, 'hands_run', {
    intent: 'Choose disabled', request_id: 'combo-disabled', pace: 'fast',
    steps: [{ do: 'select', target: { role: 'combobox', name: 'Size', match: 'exact' }, option: 'Blocked' }],
  });
  expect(blocked.json.reason).toBe('disabled');
  const partialDate = await tool(rig, 'hands_run', {
    intent: 'Partial date', request_id: 'date-partial', pace: 'fast',
    steps: [{ do: 'fill', target: { role: 'textbox', name: 'Visit date' }, text: '24' }],
  });
  expect(partialDate.json.reason).toBe('fill_unverified');
  await expect(page.getByLabel('Visit date')).toHaveValue('2025-08-01');
  const fullDate = await tool(rig, 'hands_run', {
    intent: 'Whole date', request_id: 'date-full', pace: 'fast',
    steps: [{ do: 'fill', target: { role: 'textbox', name: 'Visit date' }, text: '2025-08-24' }],
  });
  expect(fullDate.json.status).toBe('done');
  await expect(page.getByLabel('Visit date')).toHaveValue('2025-08-24');

  // Resetting editor input fails fill_unverified even if a status message updates.
  await page.locator('[name=name]').evaluate((input: HTMLInputElement) => {
    const msg = document.createElement('output');
    input.after(msg);
    input.oninput = () => { input.value = ''; msg.textContent = 'Try again'; };
  });
  const reset = await tool(rig, 'hands_run', {
    intent: 'Resetting field', request_id: 'readback-reset', pace: 'fast',
    steps: [{ do: 'fill', target: { role: 'textbox', name: 'Full name' }, text: 'Abc' }],
  });
  expect(reset.json.reason).toBe('fill_unverified');
  await page.close();
});

test('scroll checks viewport, refuses occluded controls, and stops on scroll-limit no-op', async () => {
  const page = await openLab(rig, 'form.html');
  await page.evaluate(() => {
    document.body.innerHTML = `
      <div style="height:260vh"></div>
      <button id="end">Last entry</button>
      <div style="height:100vh"></div>
      <section role="region" aria-label="List" style="height:140px;overflow:auto"><div style="height:700px"></div></section>`;
    document.querySelector('#end')!.addEventListener('click', () => { document.body.dataset.clicked = 'yes'; });
  });
  const entry = { role: 'button', name: 'Last entry' };
  const reveal = await tool(rig, 'hands_run', { intent: 'Reveal entry', request_id: 'scroll-reveal', pace: 'fast', steps: [{ do: 'scroll', target: entry }] });
  expect(reveal.json.steps).toMatchObject([{ status: 'ok', effect: 'confirmed', evidence: 'target_visible' }]);

  await page.evaluate(() => {
    const cover = document.createElement('div');
    cover.style.cssText = 'position:fixed;inset:0;background:black;z-index:10';
    document.body.append(cover);
  });
  const occluded = await tool(rig, 'hands_run', {
    intent: 'Blocked scroll', request_id: 'scroll-occluded', pace: 'fast',
    steps: [{ do: 'scroll', target: entry }, { do: 'press', target: entry }],
  });
  expect(occluded.json).toMatchObject({ status: 'stopped', reason: 'occluded' });
  expect(await page.evaluate(() => document.body.dataset.clicked)).toBeUndefined();
  await page.evaluate(() => document.body.lastElementChild!.remove());

  const bottom = await tool(rig, 'hands_run', {
    intent: 'Hit bottom', request_id: 'scroll-limit', pace: 'fast',
    steps: [{ do: 'scroll', by: 'bottom' }, { do: 'scroll', by: 'page_down' }],
  });
  expect(bottom.json).toMatchObject({ status: 'stopped', reason: 'noop' });
  await page.close();
  expect(rig.pageErrors).toEqual([]);
});
