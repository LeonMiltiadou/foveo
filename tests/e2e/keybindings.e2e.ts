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
});
