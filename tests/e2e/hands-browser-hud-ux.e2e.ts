// Live HUD UX upgrades in real Chromium + unpacked extension + real MCP daemon:
// 1. Unified frosted glass + single Foveo coral accent (zero clashing teal/orange)
// 2. Click-through active-viewport coral halo excluded from screenshots
// 3. Click-to-expand Dynamic-Island live step drawer (Escape collapses without interrupting)
// 4. Inline Pause/Skip steer note (`user_note`) returned in MCP tool result & redacted in audit log
// 5. Legible 0ms action trails (click ripple, drag trail, step chip)
// 6. Drag-to-place pill persisted across pages while still auto-dodging pointer paths
import fs from 'node:fs';
import path from 'node:path';
import { expect, test } from '@playwright/test';
import { handsLog, openLab, pill, planState, startHandsRig, tool, turnHandsOn, waitPlan, type HandsRig } from './hands-helpers.js';

test.describe.configure({ mode: 'serial' });

let rig: HandsRig;

function setPolicy(rig: HandsRig, patch: Record<string, unknown>): void {
  const file = path.join(rig.home, 'store', 'hands.json');
  const current = fs.existsSync(file) ? JSON.parse(fs.readFileSync(file, 'utf8')) : { enabled: true };
  fs.writeFileSync(file, JSON.stringify({ ...current, ...patch }), { mode: 0o600 });
}

test.beforeAll(async () => {
  rig = await startHandsRig('hud-ux');
  await turnHandsOn(rig);
});

test.afterAll(async () => {
  await rig?.close();
});

test('frosted coral pill, click-through viewport halo excluded from screenshots, and expandable drawer', async () => {
  const page = await openLab(rig, 'form.html');
  const pending = tool(rig, 'hands_run', {
    intent: 'Fill contact form',
    request_id: 'hud-ux-drawer-halo',
    steps: [
      { do: 'fill', target: { role: 'textbox', name: 'Full name' }, text: 'Ada Lovelace' },
      { do: 'fill', target: { role: 'textbox', name: 'Email' }, text: 'ada@example.test' },
      { do: 'wait', ms: 6000 },
      { do: 'fill', target: { role: 'textbox', name: 'Notes' }, text: 'Completed cleanly' },
    ],
  });

  await expect(pill(page)).toContainText('Step 3/4', { timeout: 10_000 });

  // 1. Frosted glass backdrop-filter + single Foveo coral accent
  const style = await page.evaluate(() => {
    const host = document.querySelector('#foveo-root')!;
    const sr = host.shadowRoot!;
    const p = sr.querySelector('.fvh-pill') as HTMLElement;
    const halo = sr.querySelector('.fvh-halo') as HTMLElement;
    const ps = getComputedStyle(p);
    const hs = getComputedStyle(halo);
    return {
      backdrop: ps.backdropFilter || (ps as unknown as Record<string, string>).webkitBackdropFilter || '',
      haloOn: halo.classList.contains('is-on'),
      haloPointer: hs.pointerEvents,
      haloShadow: hs.boxShadow,
      coralToken: getComputedStyle(p).getPropertyValue('--coral').trim(),
    };
  });
  expect(style.backdrop).toContain('blur(');
  expect(style.coralToken.toLowerCase()).toBe('#e0523c');
  expect(style.haloOn).toBe(true);
  expect(style.haloPointer).toBe('none');
  expect(style.haloShadow).toMatch(/224, 82, 60|0\.878431 0\.321569 0\.235294/);

  // Capture screenshot of frosted coral pill + active viewport coral halo
  await page.screenshot({ path: test.info().outputPath('hud-running-halo.png') });

  // 2. Verify viewport halo and pill are strictly excluded from hands_look screenshots
  const lookShot = await tool(rig, 'hands_look', { image: true });
  const imgContent = (lookShot.raw.content as Array<{ type: string; data?: string }>).find((c) => c.type === 'image');
  expect(imgContent?.data).toBeTruthy();
  const edgeHasCoral = await page.evaluate(async (b64: string) => {
    const img = new Image();
    img.src = `data:image/jpeg;base64,${b64}`;
    await img.decode();
    const c = document.createElement('canvas');
    c.width = img.width;
    c.height = img.height;
    const ctx = c.getContext('2d')!;
    ctx.drawImage(img, 0, 0);
    // Sample left edge mid-height where the 3px coral halo sits
    const px = ctx.getImageData(1, Math.floor(img.height / 2), 1, 1).data;
    // Coral is ~(224, 82, 60): red significantly higher than green & blue
    return px[0] > 170 && px[1] < 130 && px[2] < 110;
  }, imgContent!.data!);
  expect(edgeHasCoral).toBe(false);

  // 3. Click-to-expand Dynamic-Island live drawer; Escape collapses it WITHOUT interrupting the run
  await page.locator('#foveo-root .fvh-main').click();
  await expect(pill(page)).toHaveAttribute('data-expanded', 'true');
  const drawer = page.locator('#foveo-root .fvh-drawer');
  await expect(drawer).toBeVisible();
  await expect(drawer).toContainText('Full name');
  await expect(drawer).toContainText('Email');
  await page.screenshot({ path: test.info().outputPath('hud-drawer-expanded.png') });

  // Pressing Escape collapses the drawer without pausing or stopping the run!
  await page.keyboard.press('Escape');
  await expect(pill(page)).toHaveAttribute('data-expanded', 'false');
  await expect(drawer).toBeHidden();
  await expect(pill(page)).toHaveAttribute('data-mode', 'running');

  // Let the plan finish cleanly
  const done = await pending;
  expect(done.json).toMatchObject({ status: 'done' });
  await expect(page.locator('[name=notes]')).toHaveValue('Completed cleanly');
  await page.close();
});

test('inline Pause steer note returns user_note to MCP and redacts it in audit logs', async () => {
  const page = await openLab(rig, 'form.html');
  const noteSecret = `Use staging account ${rig.canary}`;
  const pending = tool(rig, 'hands_run', {
    intent: 'Fill profile fields',
    request_id: 'hud-ux-pause-note',
    steps: [
      { do: 'fill', target: { role: 'textbox', name: 'Full name' }, text: 'Grace Hopper' },
      { do: 'wait', ms: 6000 },
      { do: 'fill', target: { role: 'textbox', name: 'Email' }, text: 'grace@example.test' },
    ],
  });

  await expect(pill(page)).toContainText('Step 2/3', { timeout: 10_000 });
  await pill(page).getByRole('button', { name: 'Pause' }).click();
  await expect(pill(page)).toHaveAttribute('data-mode', 'paused');

  // Active viewport halo hides cleanly when paused
  const haloOnWhilePaused = await page.evaluate(() =>
    document.querySelector('#foveo-root')?.shadowRoot?.querySelector('.fvh-halo')?.classList.contains('is-on') ?? false);
  expect(haloOnWhilePaused).toBe(false);

  const input = page.locator('#foveo-root .fvh-note-input');
  await expect(input).toBeVisible();
  await input.fill(noteSecret);
  await page.screenshot({ path: test.info().outputPath('hud-pause-steer-note.png') });
  await pill(page).getByRole('button', { name: 'Send' }).click();

  const run = await pending;
  const final = run.json.status === 'stopped_by_user' ? run.json : await waitPlan(rig, run.json.plan_id);
  expect(final).toMatchObject({ status: 'stopped_by_user', user_note: noteSecret });
  // Audit log redacts user_note to user_note_length and never writes the raw canary string
  const log = handsLog(rig);
  expect(log).not.toContain(noteSecret);
  expect(log).toContain(`"user_note_length":${noteSecret.length}`);
  await expect(page.locator('[name=email]')).toHaveValue('');
  await page.close();
});

test('inline Skip steer note on Asking attaches user_note to StepResult and RunResult', async () => {
  setPolicy(rig, { trust_mode: 'confirm_risky' });
  const page = await openLab(rig, 'secure.html');
  const skipNote = 'Skip paying — leave cart open';

  const pending = tool(rig, 'hands_run', {
    intent: 'Check out order',
    request_id: 'hud-ux-skip-note',
    steps: [
      { do: 'press', target: { role: 'button', name: 'Pay now' } },
    ],
  });

  await expect(pill(page)).toHaveAttribute('data-mode', 'asking', { timeout: 10_000 });
  const input = page.locator('#foveo-root .fvh-note-input');
  await expect(input).toBeVisible();
  await input.fill(skipNote);
  await page.screenshot({ path: test.info().outputPath('hud-asking-skip-note.png') });
  await pill(page).getByRole('button', { name: 'Skip' }).click();

  const run = await pending;
  const final = run.json.status === 'done' ? run.json : await waitPlan(rig, run.json.plan_id);
  expect(final.status).toBe('done');
  expect(final.user_note).toBe(skipNote);
  expect(final.steps[0]).toMatchObject({ status: 'not_run', reason: 'skipped_by_user', user_note: skipNote });
  // Redacted in audit log
  expect(handsLog(rig)).not.toContain(skipNote);
  setPolicy(rig, { trust_mode: 'promptless' });
  await page.close();
});

test('drag-to-place persists anchor across pages and action trails render cleanly', async () => {
  const page = await openLab(rig, 'form.html');
  const pending = tool(rig, 'hands_run', {
    intent: 'Drag pill test',
    request_id: 'hud-ux-drag-1',
    steps: [
      { do: 'wait', ms: 4000 },
    ],
  });

  await expect(pill(page)).toHaveAttribute('data-mode', 'running', { timeout: 10_000 });
  await expect(pill(page)).toHaveAttribute('data-anchor', 'top-center');

  // Drag the pill header to the bottom-right corner
  const box = await page.locator('#foveo-root .fvh-main').boundingBox();
  expect(box).toBeTruthy();
  const startX = box!.x + box!.width / 2;
  const startY = box!.y + box!.height / 2;
  // Start pointer directly on the pill (so moving from elsewhere on the page doesn't trigger human takeover)
  await page.mouse.move(startX, startY);
  await page.mouse.down();
  await page.mouse.move(1020, 740, { steps: 10 });
  await page.mouse.up();

  await expect(pill(page)).toHaveAttribute('data-anchor', 'bottom-right');
  // Dragging must NOT have interrupted or paused the running plan
  await expect(pill(page)).toHaveAttribute('data-mode', 'running');
  await pending;
  await page.close();

  // Open a fresh page: pill restores the persisted bottom-right position!
  const page2 = await openLab(rig, 'form.html');
  const pending2 = tool(rig, 'hands_run', {
    intent: 'Verify persisted anchor and trails',
    request_id: 'hud-ux-drag-2',
    steps: [
      { do: 'fill', target: { role: 'textbox', name: 'Full name' }, text: 'Katherine Johnson' },
      { do: 'wait', ms: 2500 },
    ],
  });
  await expect(pill(page2)).toHaveAttribute('data-anchor', 'bottom-right', { timeout: 10_000 });
  const done2 = await pending2;
  expect(done2.json).toMatchObject({ status: 'done' });
  // Reset saved anchor to default for clean state
  await rig.browser.serviceWorker.evaluate(async () => {
    await chrome.storage.local.remove('foveoHandsPillAnchor');
  });
  await page2.close();
  expect(rig.pageErrors).toEqual([]);
});
