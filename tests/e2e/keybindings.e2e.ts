import { writeFileSync } from 'node:fs';
import { expect, test } from '@playwright/test';
import {
  launchChromiumWithExtension,
  makeTempDir,
  removeDirSafe,
  startSampleAppServer,
  type ExtensionBrowserHandle,
  type SampleAppHandle,
} from './helpers.js';

test.describe('Chrome Pin Mode Keyboard Shortcuts & Undo/Redo E2E', () => {
  let tempRoot: string;
  let sampleApp: SampleAppHandle | null = null;
  let browser: ExtensionBrowserHandle | null = null;

  test.beforeEach(() => {
    tempRoot = makeTempDir('fvo-e2e-keys-');
  });

  test.afterEach(async () => {
    if (browser) {
      await browser.close().catch(() => {});
      browser = null;
    }
    if (sampleApp) {
      await sampleApp.close().catch(() => {});
      sampleApp = null;
    }
    removeDirSafe(tempRoot);
  });

  async function openPinMode() {
    sampleApp = await startSampleAppServer();
    browser = await launchChromiumWithExtension(`${tempRoot}/profile`);
    const { context, extensionId } = browser;
    await context.grantPermissions(['clipboard-read', 'clipboard-write'], {
      origin: new URL(sampleApp.url).origin,
    });

    const popup = await context.newPage();
    await popup.goto(`chrome-extension://${extensionId}/popup.html`);
    const page = await context.newPage();
    await page.setViewportSize({ width: 1200, height: 820 });

    const consoleErrors: string[] = [];
    const pageErrors: string[] = [];
    page.on('console', (msg) => {
      if (msg.type() === 'error') consoleErrors.push(msg.text());
    });
    page.on('pageerror', (err) => {
      pageErrors.push(err.message);
    });

    await page.goto(sampleApp.url);
    await popup.evaluate(() => chrome.runtime.sendMessage({ type: 'TOGGLE_ACTIVE_TAB' }));
    await expect(page.locator('#foveo-root .fvo-dock')).toBeVisible();
    return { page, consoleErrors, pageErrors };
  }

  test('Undo/redo pins, redactions, note edits, and Clear all with Meta and Control shortcuts', async () => {
    const { page, consoleErrors, pageErrors } = await openPinMode();
    const note = page.getByRole('textbox', { name: 'Pin note' });

    // Drop Pin #1
    await page.locator('#upgrade-btn').click();
    await note.fill('Make Upgrade CTA bolder');
    await note.press('Enter');
    await expect(page.locator('#foveo-root .fvo-count')).toHaveText('1 pin');

    // Drop Pin #2
    await page.locator('#dark-webhook-btn').click();
    await note.fill('Add webhook status badge');
    await note.press('Enter');
    await expect(page.locator('#foveo-root .fvo-count')).toHaveText('2 pins');
    await expect(page.locator('#foveo-root .fvo-pin .fvo-pin-n')).toHaveText(['1', '2']);

    // Draw 1 redaction box over #secret-api-key using R shortcut
    await page.keyboard.press('r');
    await expect(page.locator('#foveo-root [data-tool="redact"]')).toHaveAttribute('aria-pressed', 'true');
    const secret = (await page.locator('#secret-api-key').boundingBox())!;
    await page.mouse.move(secret.x - 4, secret.y - 4);
    await page.mouse.down();
    await page.mouse.move(secret.x + secret.width + 4, secret.y + secret.height + 4, { steps: 5 });
    await page.mouse.up();
    await expect(page.locator('#foveo-root .fvo-redact-box')).toHaveCount(1);

    // Return to Pin tool
    await page.keyboard.press('p');

    // Undo redaction (Control+z)
    await page.keyboard.press('Control+z');
    await expect(page.locator('#foveo-root .fvo-redact-box')).toHaveCount(0);
    await expect(page.locator('#foveo-root .fvo-toast')).toContainText('Undid redaction');
    await expect(page.locator('#foveo-root .fvo-pin')).toHaveCount(2);

    // Undo pin #2 (Meta+z)
    await page.keyboard.press('Meta+z');
    await expect(page.locator('#foveo-root .fvo-pin')).toHaveCount(1);
    await expect(page.locator('#foveo-root .fvo-pin .fvo-pin-n')).toHaveText(['1']);
    await expect(page.locator('#foveo-root .fvo-count')).toHaveText('1 pin');
    await expect(page.locator('#foveo-root .fvo-toast')).toContainText('Undid pin');

    // Redo pin #2 (Control+Shift+z)
    await page.keyboard.press('Control+Shift+z');
    await expect(page.locator('#foveo-root .fvo-pin')).toHaveCount(2);
    await expect(page.locator('#foveo-root .fvo-pin .fvo-pin-n')).toHaveText(['1', '2']);
    await expect(page.locator('#foveo-root .fvo-count')).toHaveText('2 pins');
    await expect(page.locator('#foveo-root .fvo-toast')).toContainText('Redid pin');

    // Redo redaction (Meta+Shift+z)
    await page.keyboard.press('Meta+Shift+z');
    await expect(page.locator('#foveo-root .fvo-redact-box')).toHaveCount(1);
    await expect(page.locator('#foveo-root .fvo-toast')).toContainText('Redid redaction');

    // Edit Pin #1 note, undo with Control+z, redo with Control+y
    await page.getByRole('button', { name: 'Edit pin 1' }).click();
    await note.fill('Updated CTA copy');
    await note.press('Enter');
    await page.keyboard.press('Control+z');
    await expect(page.locator('#foveo-root .fvo-toast')).toContainText('Undid note');
    await page.getByRole('button', { name: 'Edit pin 1' }).click();
    await expect(note).toHaveValue('Make Upgrade CTA bolder');
    await note.press('Escape');

    await page.keyboard.press('Control+y');
    await expect(page.locator('#foveo-root .fvo-toast')).toContainText('Redid note');
    await page.getByRole('button', { name: 'Edit pin 1' }).click();
    await expect(note).toHaveValue('Updated CTA copy');
    await note.press('Escape');

    // Clear all -> undo restores pins and redactions
    await page.locator('#foveo-root .fvo-pins-btn').click();
    await page.locator('#foveo-root .fvo-clear-btn').click();
    await page.locator('#foveo-root .fvo-clear-btn.is-armed').click();
    await expect(page.locator('#foveo-root .fvo-pin')).toHaveCount(0);
    await expect(page.locator('#foveo-root .fvo-redact-box')).toHaveCount(0);
    await expect(page.locator('#foveo-root .fvo-count')).toHaveText('No pins');

    await page.keyboard.press('Control+z');
    await expect(page.locator('#foveo-root .fvo-pin')).toHaveCount(2);
    await expect(page.locator('#foveo-root .fvo-pin .fvo-pin-n')).toHaveText(['1', '2']);
    await expect(page.locator('#foveo-root .fvo-redact-box')).toHaveCount(1);
    await expect(page.locator('#foveo-root .fvo-toast')).toContainText('Undid clear');

    expect(consoleErrors).toEqual([]);
    expect(pageErrors).toEqual([]);
  });

  test('Input safety in textarea, focused pin Delete, Copy shortcut, and ? shortcuts popover', async () => {
    const { page, consoleErrors, pageErrors } = await openPinMode();
    const note = page.getByRole('textbox', { name: 'Pin note' });

    // Create 2 pins
    await page.locator('#upgrade-btn').click();
    await note.fill('First pin note');
    await note.press('Enter');

    await page.locator('#dark-webhook-btn').click();
    await note.fill('Second pin note');
    await note.press('Enter');
    await expect(page.locator('#foveo-root .fvo-count')).toHaveText('2 pins');

    // Typing inside pin note textarea + pressing Control+z / Meta+z must NOT undo canvas pins
    await page.getByRole('button', { name: 'Edit pin 2' }).click();
    await expect(note).toBeFocused();
    await page.keyboard.type(' extra');
    await page.keyboard.press('Control+z');
    await page.keyboard.press('Meta+z');
    await expect(page.locator('#foveo-root .fvo-pin')).toHaveCount(2);
    await expect(page.locator('#foveo-root .fvo-toast')).not.toHaveClass(/is-visible/);
    await note.press('Escape');

    // Delete focused pin via Delete key, then undo to restore it
    const pin1 = page.getByRole('button', { name: 'Edit pin 1' });
    await pin1.focus();
    await page.keyboard.press('Delete');
    await expect(page.locator('#foveo-root .fvo-pin')).toHaveCount(1);
    await expect(page.locator('#foveo-root .fvo-pin .fvo-pin-n')).toHaveText(['1']);
    await expect(page.locator('#foveo-root .fvo-count')).toHaveText('1 pin');

    await page.keyboard.press('Control+z');
    await expect(page.locator('#foveo-root .fvo-pin')).toHaveCount(2);
    await expect(page.locator('#foveo-root .fvo-pin .fvo-pin-n')).toHaveText(['1', '2']);

    // Backspace when no pin is focused must not trigger browser Back navigation
    const urlBefore = page.url();
    await page.locator('#foveo-root .fvo-dock').focus();
    await page.keyboard.press('Backspace');
    expect(page.url()).toBe(urlBefore);
    await expect(page.locator('#foveo-root .fvo-pin')).toHaveCount(2);

    // Control+c when page text IS selected must NOT trigger Foveo Copy
    await page.evaluate(() => {
      const el = document.querySelector('#pricing-note')!;
      const range = document.createRange();
      range.selectNodeContents(el);
      const sel = window.getSelection()!;
      sel.removeAllRanges();
      sel.addRange(range);
    });
    await page.keyboard.press('Control+c');
    await expect(page.locator('#foveo-root .fvo-toast')).not.toContainText('Copied prompt');

    // Clear selection -> Control+c triggers Copy prompt
    await page.evaluate(() => window.getSelection()?.removeAllRanges());
    await page.keyboard.press('Control+c');
    await expect(page.locator('#foveo-root .fvo-toast')).toContainText('Copied prompt');
    const copiedText = await page.evaluate(() => navigator.clipboard.readText());
    expect(copiedText).toContain('First pin note');
    expect(copiedText).toContain('Second pin note');

    // ? toggles the Keyboard Shortcuts popover, Esc closes it first without exiting Pin Mode
    const shortcutsMenu = page.locator('#foveo-root .fvo-shortcuts-menu');
    await expect(shortcutsMenu).toBeHidden();
    await page.keyboard.press('?');
    await expect(shortcutsMenu).toBeVisible();
    await expect(shortcutsMenu).toContainText('Keyboard shortcuts');
    await expect(shortcutsMenu).toContainText('Pin tool');
    await expect(shortcutsMenu).toContainText('Redact tool');
    await expect(shortcutsMenu).toContainText('Undo');
    await expect(shortcutsMenu).toContainText('Redo');
    await expect(shortcutsMenu).toContainText('Copy prompt');
    await expect(shortcutsMenu).toContainText('Send to agent');

    await page.screenshot({ path: test.info().outputPath('shortcuts-popover.png'), animations: 'disabled' });

    // First Esc closes shortcuts popover, Pin Mode stays active
    await page.keyboard.press('Escape');
    await expect(shortcutsMenu).toBeHidden();
    await expect(page.locator('#foveo-root .fvo-dock')).toBeVisible();

    // Second Esc exits Pin Mode
    await page.keyboard.press('Escape');
    await expect(page.locator('#foveo-root .fvo-dock')).toBeHidden();

    expect(consoleErrors).toEqual([]);
    expect(pageErrors).toEqual([]);
  });

  test('Copy after a missed view is text only until the original pin is revisited', async () => {
    const { page, consoleErrors, pageErrors } = await openPinMode();
    const note = page.getByRole('textbox', { name: 'Pin note' });
    const copy = page.locator('.fvo-copy-btn');
    const toast = page.locator('.fvo-toast');
    const read = () => page.evaluate(async () => {
      const [item] = await navigator.clipboard.read();
      return { types: item.types, text: await (await item.getType('text/plain')).text() };
    });
    // The top of the page and the pinned section have different pixels.
    await page.evaluate(() => {
      const intro = document.createElement('header');
      intro.style.cssText = 'height:1000px;padding:48px;background:white';
      intro.innerHTML = '<h1>Account overview</h1><p>Billing and plan settings are below.</p>';
      document.body.prepend(intro);
      document.body.style.paddingBottom = '400px';
      window.scrollTo(0, 1000);
    });
    const button = page.locator('#upgrade-btn');
    const box = (await button.boundingBox())!;
    const secret = (await page.locator('#secret-api-key').boundingBox())!;
    await page.keyboard.press('r');
    await page.mouse.move(secret.x - 4, secret.y - 4);
    await page.mouse.down();
    await page.mouse.move(secret.x + secret.width + 4, secret.y + secret.height + 4);
    await page.mouse.up();
    await page.keyboard.press('p');
    // A discarded region can still have a capture in flight as the next pin is placed.
    await page.mouse.move(70, 50);
    await page.mouse.down();
    await page.mouse.move(400, 130, { steps: 4 });
    await page.mouse.up();
    await note.press('Escape');
    await expect(page.locator('.fvo-count')).toHaveText('No pins');
    // Make the scroll deterministic. The page moves during the button capture, before
    // Chrome can paint a clean frame. No capture, timer, extension or clipboard API is mocked.
    await page.evaluate(() => {
      document.addEventListener('mouseup', () => window.scrollTo(0, 0), { capture: true, once: true });
    });
    await button.click();
    await note.fill('Keep this annotation');
    await note.press('Enter');
    await page.getByRole('heading', { name: 'Account overview' }).click();
    await note.fill('Discard this headline note');
    await note.press('Escape');
    await expect(page.locator('.fvo-count')).toHaveText('1 pin');
    await copy.click();
    await expect(toast).toContainText('Copied text only');
    await expect(toast).toContainText('pin 1');
    expect(await page.evaluate(() => scrollY)).toBe(0);
    const fallback = await read();
    expect(fallback.types).not.toContain('image/png');
    expect(fallback.text).toContain('Keep this annotation');
    expect(fallback.text).not.toContain('Discard this headline note');
    expect(fallback.text).toContain('Screenshot: unavailable');
    expect(fallback.text).not.toContain('Screenshot: attached');
    expect(fallback.text).not.toContain('HIDDEN_SAMPLE_TEXT');
    await expect(toast).toHaveCSS('opacity', '1');
    await page.screenshot({ path: test.info().outputPath('copy-text-only.png'),
      clip: { x: 265, y: 680, width: 665, height: 140 } });

    await page.locator('.fvo-pins-btn').click();
    await page.getByRole('menuitem', { name: /Keep this annotation/ }).click();
    await expect(note).toHaveValue('Keep this annotation');
    await note.press('Escape');
    expect(await page.evaluate(() => scrollY)).toBe(1000);
    // Same scroll offset, wrong layout. Never put a pin over unrelated pixels.
    await button.evaluate(el => { el.style.transform = 'translateX(40px)'; });
    // Make Chrome reject the write without reading the pending PNG. The original
    // click can still copy text via execCommand and must replace any prior image.
    await page.evaluate(async () => {
      const canvas = new OffscreenCanvas(1, 1);
      canvas.getContext('2d')!.fillRect(0, 0, 1, 1);
      await navigator.clipboard.write([new ClipboardItem({
        'text/plain': new Blob(['Before retry'], { type: 'text/plain' }),
        'image/png': await canvas.convertToBlob(),
      })]);
    });
    expect((await read()).types).toContain('image/png');
    const fallbackCopies = await page.evaluateHandle(() => {
      const activations: boolean[] = [];
      document.addEventListener('copy', () => activations.push(navigator.userActivation.isActive), true);
      return activations;
    });
    const origin = new URL(page.url()).origin;
    await page.context().clearPermissions();
    await page.context().grantPermissions([], { origin });
    try {
      await copy.click();
      await expect.poll(() => fallbackCopies.jsonValue()).toEqual([true]);
    } finally {
      await page.context().grantPermissions(['clipboard-read', 'clipboard-write'], { origin });
    }
    await expect(toast).toHaveText('Copied text only · Screenshot unavailable');
    const refused = await read();
    expect(refused.types).not.toContain('image/png');
    expect(refused.text).toEqual(fallback.text);
    expect(await page.evaluate(() => scrollY)).toBe(1000);

    // Even with clipboard access restored, the button is still in the wrong place.
    await page.evaluate(() => navigator.clipboard.writeText('Before retry'));
    await copy.click();
    await expect(toast).toContainText('Copied text only');
    await expect.poll(() => page.evaluate(() => navigator.clipboard.readText())).toContain('Keep this annotation');
    expect((await read()).types).not.toContain('image/png');
    await button.evaluate(el => { el.style.transform = ''; });
    const covered = page.locator('#secret-api-key');
    await covered.evaluate(el => { el.style.transform = 'translateX(300px)'; });
    await page.evaluate(() => navigator.clipboard.writeText('Before moving the key'));
    await copy.click();
    await expect.poll(() => page.evaluate(() => navigator.clipboard.readText())).toContain('Screenshot: unavailable');
    expect((await read()).types).not.toContain('image/png');
    await covered.evaluate(el => { el.style.transform = ''; });
    await copy.click();
    await expect(toast).toHaveText('Copied prompt + screenshot');
    const recovered = await read();
    expect(recovered.types).toContain('image/png');
    expect(recovered.text).toContain('Screenshot: attached');
    expect(recovered.text).toContain('#upgrade-btn');
    expect(recovered.text).toContain('Keep this annotation');
    expect(recovered.text).not.toContain('Discard this headline note');
    expect(recovered.text).toContain('Redacted: 1 area');
    expect(recovered.text).not.toContain('HIDDEN_SAMPLE_TEXT');
    const pixels = await page.evaluate(async ({ box, secret }) => {
      const png = await (await navigator.clipboard.read())[0].getType('image/png');
      const bitmap = await createImageBitmap(png);
      const canvas = document.createElement('canvas');
      canvas.width = bitmap.width;
      canvas.height = bitmap.height;
      const ctx = canvas.getContext('2d')!;
      ctx.drawImage(bitmap, 0, 0);
      bitmap.close();
      const colors = (rect: typeof box) => {
        const { data } = ctx.getImageData(rect.x, rect.y, rect.width, rect.height);
        const found = new Set<string>();
        for (let i = 0; i < data.length; i += 4) found.add(data.slice(i, i + 4).join(','));
        return [...found];
      };
      return { button: colors(box), secret: colors(secret), png: canvas.toDataURL().split(',')[1] };
    }, { box, secret });
    // The coral highlight tints the blue button slightly.
    expect(pixels.button.some(color => {
      const [r, g, b] = color.split(',').map(Number);
      return r < 70 && g < 120 && b > 200;
    })).toBe(true);
    expect(pixels.button).toContain('224,82,60,255');
    expect(pixels.secret).toEqual(['20,20,22,255']);
    writeFileSync(test.info().outputPath('copy-recovered.png'), Buffer.from(pixels.png, 'base64'));
    expect(await fallbackCopies.jsonValue()).toEqual([true]);
    await expect(page.locator('.fvo-count')).toHaveText('1 pin');
    expect(consoleErrors).toEqual([]);
    expect(pageErrors).toEqual([]);
  });
});
