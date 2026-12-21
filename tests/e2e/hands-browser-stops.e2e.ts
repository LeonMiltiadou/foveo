// Stop guards on real pages: a browser dialog, a page dialog, an unexpected URL change, an
// ambiguous late-bound target, a stale ref and a control that ignores scripted clicks. Each stops
// the plan at once, leaves the rest not_run and hands back fresh refs.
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

test('a browser confirm mid-plan stops it and nothing after runs', async () => {
  const page = await openLab(rig, 'widgets.html');
  const dialogs: string[] = [];
  // The person answers the dialog a moment later.
  page.on('dialog', (dialog) => {
    dialogs.push(dialog.message());
    setTimeout(() => void dialog.dismiss(), 600);
  });
  const run = await tool(rig, 'hands_run', {
    intent: 'Reset and search', request_id: 'stop-confirm', pace: 'fast',
    steps: [
      { do: 'press', target: { role: 'button', name: 'Reset everything' } },
      { do: 'fill', target: { role: 'textbox', name: 'Search' }, text: 'should not appear' },
      { do: 'press', target: { role: 'button', name: 'Refresh list' } },
    ],
  });
  expect(run.json).toMatchObject({ status: 'stopped', reason: 'dialog' });
  // The dialog report comes from the page, so the press that raised it is reported as unknown.
  expect(statuses(run.json)).toEqual(['unknown', 'not_run', 'not_run']);
  expect(String(run.json.context)).toContain('Discard everything?');
  expect(dialogs).toEqual(['Discard everything?']);
  await expect(page.locator('#status')).toHaveText('Kept');
  await expect(page.locator('[name=search]')).toHaveValue('');
  await page.close();
});

test('a page dialog that opens unexpectedly stops the plan; an expected one does not', async () => {
  const page = await openLab(rig, 'widgets.html');
  const surprise = await tool(rig, 'hands_run', {
    intent: 'Open settings then search', request_id: 'stop-modal', pace: 'fast',
    steps: [
      { do: 'press', target: { role: 'button', name: 'Open settings' } },
      { do: 'fill', target: { role: 'textbox', name: 'Search' }, text: 'nope' },
    ],
  });
  expect(surprise.json).toMatchObject({ status: 'stopped', reason: 'dialog' });
  expect(statuses(surprise.json)).toEqual(['ok', 'not_run']);
  expect(String(surprise.json.context)).toContain('dialog "Settings"');
  await page.locator('#close-settings').evaluate((b: HTMLButtonElement) => b.click());

  const expected = await tool(rig, 'hands_run', {
    intent: 'Turn on dark mode', request_id: 'stop-modal-expected', pace: 'fast',
    steps: [
      { do: 'press', target: { role: 'button', name: 'Open settings' }, expect: { visible: { role: 'dialog', name: 'Settings' } } },
      { do: 'toggle', target: { role: 'checkbox', name: 'Dark mode' }, on: true },
      { do: 'press', target: { role: 'button', name: 'Close' } },
    ],
  });
  expect(expected.json).toMatchObject({ status: 'done' });
  await expect(page.locator('[name=dark]')).toBeChecked();
  await page.close();
});

test('an unexpected URL change stops the plan and returns fresh refs', async () => {
  const page = await openLab(rig, 'widgets.html');
  const run = await tool(rig, 'hands_run', {
    intent: 'Go on and search', request_id: 'stop-url', pace: 'fast',
    steps: [
      { do: 'press', target: { role: 'button', name: 'Next step' } },
      { do: 'fill', target: { role: 'textbox', name: 'Search' }, text: 'nope' },
    ],
  });
  expect(run.json).toMatchObject({ status: 'stopped', reason: 'url_changed' });
  expect(statuses(run.json)).toEqual(['ok', 'not_run']);
  expect(String(run.json.context)).toMatch(/textbox "Search" \[g\d+:e\d+\]/);
  await expect(page).toHaveURL(/\/widgets\/step-2$/);
  await expect(page.locator('[name=search]')).toHaveValue('');

  // Declared with expect.url, the same move is fine.
  await page.goto(rig.lab.url('widgets.html'));
  const declared = await tool(rig, 'hands_run', {
    intent: 'Go on and search', request_id: 'stop-url-declared', pace: 'fast',
    steps: [
      { do: 'press', target: { role: 'button', name: 'Next step' }, expect: { url: '/widgets/step-2' } },
      { do: 'fill', target: { role: 'textbox', name: 'Search' }, text: 'found it' },
    ],
  });
  expect(declared.json).toMatchObject({ status: 'done' });
  await expect(page.locator('[name=search]')).toHaveValue('found it');
  await page.close();
});

test('an ambiguous late-bound target stops with the candidates as refs', async () => {
  const page = await openLab(rig, 'widgets.html');
  const run = await tool(rig, 'hands_run', {
    intent: 'Edit the note', request_id: 'stop-ambiguous', pace: 'fast',
    steps: [
      { do: 'press', target: { role: 'button', name: 'Edit' } },
      { do: 'fill', target: { role: 'textbox', name: 'Search' }, text: 'nope' },
    ],
  });
  expect(run.json).toMatchObject({ status: 'stopped', reason: 'ambiguous_target' });
  expect(statuses(run.json)).toEqual(['failed', 'not_run']);
  expect(String(run.json.context).match(/button "Edit" \[g\d+:e\d+\]/g)).toHaveLength(2);
  await expect(page.locator('[name=search]')).toHaveValue('');
  await page.close();
});

test('a stale ref stops with fresh refs, never a nearest-match guess', async () => {
  const page = await openLab(rig, 'widgets.html');
  const look = await tool(rig, 'hands_look', { find: 'Archive' });
  const old = refFor(look.text, /button "Archive note 1A"/);
  const refresh = await tool(rig, 'hands_run', {
    intent: 'Refresh the list', request_id: 'stop-stale-refresh', pace: 'fast',
    steps: [{ do: 'press', target: { role: 'button', name: 'Refresh list' } }],
  });
  expect(refresh.json).toMatchObject({ status: 'done' });
  const run = await tool(rig, 'hands_run', {
    intent: 'Archive the first note', request_id: 'stop-stale', pace: 'fast',
    steps: [
      { do: 'press', target: { ref: old } },
      { do: 'fill', target: { role: 'textbox', name: 'Search' }, text: 'nope' },
    ],
  });
  expect(run.json).toMatchObject({ status: 'stopped', reason: 'stale_ref' });
  expect(statuses(run.json)).toEqual(['failed', 'not_run']);
  expect(String(run.json.context)).toMatch(/button "Archive note 2A" \[g\d+:e\d+\]/);
  await page.close();
});

test('a control that ignores scripted clicks is reported as a no-op, honestly', async () => {
  const page = await openLab(rig, 'widgets.html');
  const run = await tool(rig, 'hands_run', {
    intent: 'Verify', request_id: 'stop-trusted', pace: 'fast',
    steps: [
      { do: 'press', target: { role: 'button', name: 'Verify you are human' } },
      { do: 'fill', target: { role: 'textbox', name: 'Search' }, text: 'nope' },
    ],
  });
  expect(run.json).toMatchObject({ status: 'stopped', reason: 'needs_trusted_input' });
  expect(run.json.steps[0]).toMatchObject({ status: 'ok', effect: 'noop' });
  expect(run.json.steps[1]).toMatchObject({ status: 'not_run' });
  await expect(page.locator('#status')).toHaveText('');
  await page.close();
  expect(rig.pageErrors).toEqual([]);
});

test('a custom combobox picks from its own list, never from another list with the same option', async () => {
  const page = await openLab(rig, 'widgets.html');
  const result = await tool(rig, 'hands_run', {
    intent: 'Pick a size', request_id: 'stops-combobox', pace: 'fast',
    steps: [{ do: 'select', target: { role: 'combobox', name: 'Size' }, option: 'Large' }],
  });
  expect(result.json).toMatchObject({ status: 'done' });
  expect(result.json.steps[0].evidence).toBe('selection_changed');
  await expect(page.locator('#size')).toHaveText('Size: Large');
  await expect(page.locator('#status')).not.toHaveText('Base: Large');
  const unchanged = await tool(rig, 'hands_run', {
    intent: 'Keep the same size', request_id: 'stops-combobox-same', pace: 'fast',
    steps: [{ do: 'select', target: { role: 'combobox', name: 'Size' }, option: 'Large' }],
  });
  expect(unchanged.json).toMatchObject({ status: 'done' });
  expect(unchanged.json.steps[0].evidence).toBeUndefined();
  await expect(page.locator('#size')).toHaveText('Size: Large');
  await page.locator('#size-list').evaluate(list => {
    list.addEventListener('click', () => { document.querySelector('#size')!.textContent = 'Size: unavailable'; });
  });
  const denied = await tool(rig, 'hands_run', {
    intent: 'Choose a different size', request_id: 'stops-wrong-size',
    steps: [{ do: 'select', target: { role: 'combobox', name: 'Size' }, option: 'Small' }],
  });
  expect(denied.json).toMatchObject({ status: 'stopped', reason: 'noop' });
  await expect(page.locator('#size')).toHaveText('Size: unavailable');
  await page.close();
  expect(rig.pageErrors).toEqual([]);
});

test('native options stay in the named list and cannot be chosen while disabled', async () => {
  const page = await openLab(rig, 'form.html');
  await page.evaluate(() => {
    const panel = document.createElement('section');
    panel.innerHTML = '<select aria-label="Size"><option>Small</option><option>Large</option>' +
      '<option disabled>Blocked</option><optgroup disabled label="Later"><option>Unavailable</option></optgroup>' +
      '<option>Same</option><option>Same</option></select>' +
      '<select aria-label="Other"><option>Small</option><option>Large</option></select>';
    document.body.prepend(panel);
    panel.dataset.events = '';
    for (const name of ['input', 'change']) panel.addEventListener(name, event => {
      panel.dataset.events += (event.target as HTMLSelectElement).value + ':' + name + '|';
    });
  });
  const size = page.getByLabel('Size', { exact: true });
  const target = { role: 'combobox', name: 'Size', match: 'exact' };
  for (const [option, reason] of [['Large', ''], ['Same', 'ambiguous_target'], ['Missing', 'not_found'],
    ['Blocked', 'disabled'], ['Unavailable', 'disabled']]) {
    const result = await tool(rig, 'hands_run', {
      intent: 'Choose a size', request_id: 'native-option-' + option, pace: 'fast',
      steps: [{ do: 'select', target, option }, { do: 'wait', ms: 1 }],
    });
    if (reason) {
      expect.soft(result.json.reason, option).toBe(reason);
      expect.soft(statuses(result.json), option).toEqual(['failed', 'not_run']);
    } else expect.soft(result.json.steps[0].evidence).toBe('value_changed');
    expect.soft(await size.inputValue(), option).toBe('Large');
    expect.soft(await page.getByLabel('Other', { exact: true }).inputValue(), option).toBe('Small');
    expect.soft(await size.evaluate(el => el.parentElement?.dataset.events), option).toBe('Large:input|Large:change|');
  }
  for (const mode of ['focus', 'change']) {
    await size.evaluate((list: HTMLSelectElement, when) => {
      list.blur();
      list.onfocus = when === 'focus' ? () => { list.options[0].value = 'new'; } : null;
      list.onchange = when === 'change' ? () => requestAnimationFrame(() => { list.selectedIndex = 1; }) : null;
    }, mode);
    const result = await tool(rig, 'hands_run', {
      intent: 'Check the choice stayed selected', request_id: 'native-replaced-' + mode, pace: 'fast',
      steps: [{ do: 'select', target, option: 'Small' }, { do: 'wait', ms: 1 }],
    });
    expect.soft(result.json.reason, mode).toBe('target_changed');
    expect.soft(statuses(result.json), mode).toEqual(['failed', 'not_run']);
    expect.soft(await size.inputValue(), mode).toBe('Large');
  }
  await page.close();
});

test('a ref whose control changed is never taken as gone', async () => {
  const page = await openLab(rig, 'widgets.html');
  const first = await tool(rig, 'hands_look', {});
  const refresh = refFor(first.text, /button "Refresh list"/);
  // Same element, still on screen, new name: the old ref no longer proves which control it meant.
  await page.evaluate(() => { document.getElementById('refresh')!.textContent = 'Reload list'; });
  await tool(rig, 'hands_look', {});
  const run = await tool(rig, 'hands_run', {
    intent: 'Check the old button is gone', request_id: 'changed-not-gone', pace: 'fast',
    steps: [{ do: 'assert', expect: { gone: { ref: refresh } } }],
  });
  expect(run.json).toMatchObject({ status: 'stopped' });
  expect(statuses(run.json)).toEqual(['failed']);
  expect(String(run.json.context)).toContain('Foveo cannot tell');
  await expect(page.getByRole('button', { name: 'Reload list' })).toBeVisible();

  // A ref number the page never issued (they start at 1) is not proof of anything either.
  const gen = /\[g(\d+):e\d+\]/.exec(first.text)![1];
  const unknown = await tool(rig, 'hands_run', {
    intent: 'Check a ref that was never issued', request_id: 'never-issued-not-gone', pace: 'fast',
    steps: [{ do: 'assert', expect: { gone: { ref: `g${gen}:e0` } } }],
  });
  expect(unknown.json.status).not.toBe('done');
  expect(statuses(unknown.json)).not.toEqual(['ok']);
  await page.close();
});

test('a day alone cannot clear or commit a date, and a full edit fires one change', async () => {
  const page = await openLab(rig, 'form.html');
  await page.evaluate(() => {
    const date = document.createElement('input');
    date.type = 'date';
    date.setAttribute('aria-label', 'Visit date');
    date.value = '2025-08-01';
    date.dataset.log = '';
    for (const kind of ['input', 'change']) date.addEventListener(kind, () => { date.dataset.log += kind + ' ' + date.value + '|'; });
    document.body.prepend(date);
  });
  const date = page.getByLabel('Visit date');
  const fill = (text: string) => tool(rig, 'hands_run', {
    intent: 'Set a visit date', request_id: 'date-' + text, pace: 'fast',
    steps: [{ do: 'fill', target: { role: 'textbox', name: 'Visit date' }, text }, { do: 'wait', ms: 1 }],
  });
  const partial = await fill('24');
  expect(partial.json.reason).toBe('fill_unverified');
  expect(statuses(partial.json)).toEqual(['failed', 'not_run']);
  await expect(date).toHaveValue('2025-08-01');
  await expect(date).toHaveAttribute('data-log', '');
  const whole = await fill('2025-08-24');
  expect(whole.json.status).toBe('done');
  expect(whole.json.steps[0].verification).toBe('editor_only');
  await expect(date).toHaveValue('2025-08-24');
  await expect(date).toHaveAttribute('data-log', 'input 2025-08-24|change 2025-08-24|');
});

test('date edits keep following keys in the right form and respect effective disablement', async () => {
  const page = await openLab(rig, 'form.html');
  await page.evaluate(() => {
    const fixture = document.createElement('section');
    fixture.innerHTML = '<form><input id="other"></form><form><fieldset><input type="date" aria-label="Appointment"></fieldset></form>';
    document.body.prepend(fixture);
    const other = fixture.querySelector('input')!;
    const date = fixture.querySelector('input[type=date]') as HTMLInputElement;
    const group = fixture.querySelector('fieldset')!;
    for (const event of ['input', 'change', 'keydown']) {
      fixture.addEventListener(event, (e) => { fixture.dataset.log += (e.target === date ? 'date-' : 'other-') + event + '|'; });
    }
    date.onfocus = () => {
      if (group.dataset.mode === 'lock') group.disabled = true;
      if (group.dataset.mode === 'redirect') other.focus();
    };
    date.onchange = () => {
      if (group.dataset.mode === 'blur') other.focus();
      if (group.dataset.mode === 'later') setTimeout(() => other.focus(), 300);
    };
  });
  const field = page.getByLabel('Appointment');
  for (const mode of ['normal', 'disabled', 'lock', 'redirect', 'blur', 'later']) {
    await field.evaluate((date: HTMLInputElement, scenario) => {
      const group = date.closest('fieldset')!;
      group.dataset.mode = scenario;
      group.disabled = scenario === 'disabled';
      date.value = '2025-01-01';
      document.getElementById('other')!.focus();
      date.closest('section')!.dataset.log = '';
    }, mode);
    const run = await tool(rig, 'hands_run', {
      intent: 'Set appointment and check key routing', request_id: 'date-form-' + mode, pace: 'fast',
      steps: [
        { do: 'fill', target: { role: 'textbox', name: 'Appointment' }, text: '2025-02-02' },
        ...(mode === 'later' ? [{ do: 'wait', ms: 600 }] : []),
        { do: 'key', key: 'ArrowRight' },
      ],
    });
    const receipt = await field.evaluate((date: HTMLInputElement) => [date.value, date.closest('section')!.dataset.log]);
    if (mode === 'normal') {
      expect.soft(receipt, mode).toEqual(['2025-02-02', 'date-input|date-change|date-keydown|']);
    } else {
      expect.soft(statuses(run.json).at(-1), mode).toBe(mode === 'later' ? 'failed' : 'not_run');
      if (mode === 'later') expect(run.json.reason).toBe('focus_elsewhere');
      expect.soft(receipt, mode).toEqual(['blur', 'later'].includes(mode) ? ['2025-02-02', 'date-input|date-change|'] : ['2025-01-01', '']);
    }
  }
  await page.close();
});

test('editor readback cannot come from a status message or a partial edit', async () => {
  const page = await openLab(rig, 'form.html');
  const field = page.locator('[name=name]');
  for (const mode of ['reset', 'late', 'partial']) {
    await field.evaluate((input: HTMLInputElement, scenario) => {
      input.value = '';
      input.dataset.events = '';
      const message = document.createElement('output');
      input.after(message);
      input.oninput = () => {
        input.dataset.events += 'input|';
        const edit = () => {
          input.value = scenario === 'partial' ? 'A' : '';
          message.textContent = 'Try again';
        };
        if (scenario === 'late') requestAnimationFrame(edit);
        else edit();
      };
    }, mode);
    const run = await tool(rig, 'hands_run', {
      intent: 'Check the form accepted the edit', request_id: 'readback-' + mode, pace: 'fast',
      steps: [{ do: mode === 'partial' ? 'type' : 'fill', target: { role: 'textbox', name: 'Full name' }, text: 'Abc' }, { do: 'wait', ms: 1 }],
    });
    expect.soft(run.json.reason, mode).toBe('fill_unverified');
    expect.soft(run.json.steps[0].verification, mode).toBeUndefined();
    expect.soft(run.json.steps[0].effect, mode).not.toBe('confirmed');
    expect.soft(statuses(run.json), mode).toEqual(['failed', 'not_run']);
    expect.soft(await field.getAttribute('data-events'), mode).toBe('input|');
  }
  await page.close();
});

test('transformed text needs an exact expected value in the same editor after one write', async () => {
  const page = await openLab(rig, 'form.html');
  const field = page.locator('[name=name]');
  for (const mode of ['upper', 'deferred', 'self-commit', 'rewritten', 'partial', 'unchanged', 'other']) {
    await field.evaluate((input: HTMLInputElement, mode) => {
      input.value = mode === 'unchanged' ? 'ABC' : '';
      input.dataset.events = '';
      input.oninput = () => {
        input.dataset.events += 'input|';
        const format = () => { input.value = mode === 'partial' ? 'ABC!' : input.value.toUpperCase(); };
        if (mode === 'deferred') queueMicrotask(format);
        else format();
        if (mode === 'self-commit') input.dispatchEvent(new Event('change', { bubbles: true }));
      };
      input.dataset.committed = '';
      input.onchange = () => {
        input.dataset.events += 'change|';
        input.dataset.committed = input.value;
        if (mode === 'rewritten') input.value = 'ABC!';
      };
      (document.querySelector('[name=email]') as HTMLInputElement).value = 'ABC';
    }, mode);
    const run = await tool(rig, 'hands_run', {
      intent: 'Check uppercase field', request_id: 'uppercase-' + mode, pace: 'fast',
      steps: [
        { do: 'fill', target: { role: 'textbox', name: 'Full name' }, text: 'abc',
          expect: { value: 'ABC', ...(mode === 'other' ? { target: { role: 'textbox', name: 'Email' } } : {}) } },
        { do: 'wait', ms: 1 },
      ],
    });
    const accepted = ['upper', 'deferred', 'self-commit'].includes(mode);
    const changed = accepted || mode === 'rewritten';
    expect.soft(await field.inputValue(), mode).toBe(['partial', 'rewritten'].includes(mode) ? 'ABC!' : 'ABC');
    expect.soft(await field.getAttribute('data-events'), mode).toBe(changed ? 'input|change|' : 'input|');
    expect.soft(await field.getAttribute('data-committed'), mode).toBe(changed ? 'ABC' : '');
    if (accepted) {
      expect.soft(run.json.status, mode).toBe('done');
      expect.soft(run.json.steps[0].verification).toBe('editor_only');
    } else {
      expect.soft(statuses(run.json), mode).toEqual(['failed', 'not_run']);
      expect.soft(run.json.steps[0].effect).not.toBe('confirmed');
    }
  }
  await page.close();
});

test('scroll checks the requested viewport and stops before a covered or unreachable control', async () => {
  const page = await openLab(rig, 'form.html');
  await page.evaluate(() => {
    document.body.innerHTML = `
      <div style="height:300vh"></div>
      <button id="end">Last entry</button>
      <div style="height:100vh"></div>
      <section role="region" aria-label="List" style="height:140px;overflow:auto">
        <div style="height:800px"></div>
      </section>`;
    document.querySelector('#end')!.addEventListener('click', () => document.body.dataset.clicked = 'yes');
  });
  const entry = { role: 'button', name: 'Last entry' };
  const run = async (id: string, steps: object[]) => (await tool(rig, 'hands_run', {
    intent: 'Inspect the last entry', request_id: id, pace: 'fast', steps,
  })).json;

  const down = await run('scroll-first', [{ do: 'scroll', by: 'page_down' }]);
  expect.soft(down.steps).toMatchObject([{ status: 'ok', effect: 'confirmed', evidence: 'scroll_changed' }]);
  expect(await page.evaluate(() => scrollY)).toBeGreaterThan(0);
  const reveal = await run('scroll-reveal', [{ do: 'scroll', target: entry }]);
  expect.soft(reveal.steps).toMatchObject([{ status: 'ok', effect: 'confirmed', evidence: 'target_visible' }]);
  await expect(page.locator('#end')).toBeInViewport({ ratio: 1 });

  await page.evaluate(() => {
    const cover = document.createElement('div');
    cover.style.cssText = 'position:fixed;inset:0;background:black;z-index:10';
    document.body.append(cover);
  });
  const covered = await run('scroll-covered', [{ do: 'scroll', target: entry }, { do: 'press', target: entry }]);
  expect.soft(covered).toMatchObject({ status: 'stopped', reason: 'occluded' });
  expect.soft(statuses(covered)).toEqual(['failed', 'not_run']);
  expect.soft(await page.evaluate(() => document.body.dataset.clicked)).toBeUndefined();
  await page.evaluate(() => document.body.lastElementChild!.remove());

  const list = page.getByRole('region', { name: 'List' });
  const bottom = await run('scroll-bottom', [{ do: 'scroll', by: 'bottom' }, { do: 'scroll', by: 'bottom' }]);
  expect(bottom.steps).toMatchObject([{ evidence: 'scroll_changed' }, { effect: 'confirmed' }]);
  expect(bottom.steps[1].evidence).toBeUndefined();
  const nested = await run('scroll-inside', [{ do: 'scroll', target: { role: 'region', name: 'List' }, by: 'page_down' }]);
  expect(nested.steps).toMatchObject([{ evidence: 'scroll_changed' }]);
  const top = await list.evaluate((el) => el.scrollTop);
  expect(top).toBeGreaterThan(0);
  expect(top).toBeLessThanOrEqual(140);
  const limit = await run('scroll-limit', [{ do: 'scroll', by: 'page_down' }, { do: 'press', target: entry }]);
  expect.soft(limit).toMatchObject({ status: 'stopped', reason: 'noop' });
  expect.soft(statuses(limit)).toEqual(['failed', 'not_run']);
  await page.close();
});

test('covered lists stop before scrolling or continuing, even when a panel appears during motion', async () => {
  const page = await openLab(rig, 'form.html');
  await page.evaluate(() => {
    document.body.innerHTML = `
      <section role="region" aria-label="Stock" style="height:140px;overflow:auto">
        <div style="height:900px"></div>
      </section>
      <button>Continue</button>
      <div id="cover" style="position:fixed;inset:0;z-index:10;background:white"></div>`;
    document.querySelector('button')!.onclick = () => { document.body.dataset.clicked = 'yes'; };
  });
  const list = page.getByRole('region', { name: 'Stock' });
  for (const when of ['before', 'during']) {
    if (when === 'during') await list.evaluate(el => {
      const cover = document.getElementById('cover')!;
      cover.hidden = true;
      el.addEventListener('scroll', () => { cover.hidden = false; }, { once: true });
    });
    const { json } = await tool(rig, 'hands_run', {
      intent: 'Read stock', request_id: 'scroll-cover-' + when, pace: 'fast',
      steps: [{ do: 'scroll', target: { role: 'region', name: 'Stock' }, by: 'page_down' },
        { do: 'press', target: { role: 'button', name: 'Continue' } }],
    });
    expect.soft(json.reason, when).toBe('occluded');
    expect.soft(statuses(json), when).toEqual(['failed', 'not_run']);
    expect.soft(json.steps[0].evidence).toBeUndefined();
    expect.soft(await list.evaluate(el => el.scrollTop > 0)).toBe(when === 'during');
    expect.soft(await page.evaluate(() => document.body.dataset.clicked)).toBeUndefined();
  }
  await page.close();
});

test('a scroll waits until offsets settle even without DOM mutations', async () => {
  const page = await openLab(rig, 'form.html');
  await page.evaluate(() => {
    document.body.innerHTML = '<button>Continue</button><div style="height:300vh"></div>';
    document.querySelector('button')!.onclick = () => { document.body.dataset.clicked = 'yes'; };
    addEventListener('scroll', () => {
      const start = performance.now();
      const y = scrollY;
      const animate = () => {
        const fraction = Math.max(0, 1 - (performance.now() - start) / 500);
        scrollTo({ top: y * fraction, behavior: 'instant' });
        if (fraction) requestAnimationFrame(animate);
      };
      requestAnimationFrame(animate);
    }, { once: true });
  });
  const { json } = await tool(rig, 'hands_run', {
    intent: 'Check progress', request_id: 'scroll-return', pace: 'fast',
    steps: [{ do: 'scroll', by: 'page_down' }, { do: 'press', target: { role: 'button', name: 'Continue' } }],
  });
  expect.soft(json.reason).toBe('noop');
  expect.soft(statuses(json)).toEqual(['failed', 'not_run']);
  expect.soft(await page.evaluate(() => [scrollY, document.body.dataset.clicked])).toEqual([0, undefined]);
  await page.close();
});
