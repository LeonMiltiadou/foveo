import { expect } from '@playwright/test';
import type { ExtensionBrowserHandle } from './helpers.js';

export async function finishBrowserLink(browser: ExtensionBrowserHandle, hub: string, link: string) {
  const { context } = browser;
  const pairing = await context.newPage();
  pairing.once('dialog', async dialog => {
    if (dialog.type() === 'confirm' && dialog.message().includes(hub)) await dialog.accept();
    else await dialog.dismiss();
  });
  try {
    await pairing.goto(link);
    await pairing.locator('#fvo-pair-root[data-state="paired"]').waitFor({ timeout: 8000 });
  } catch { throw new Error('The disposable browser did not confirm pairing'); }
  await pairing.close();
}

/** Exercise the installed extension without reading its token or replacing its settings. */
export async function sendBrowserNote(browser: ExtensionBrowserHandle, pageURL: string, hub: string,
  note: string, link?: string, beforeOfflineSend?: () => void) {
  const { context, extensionId } = browser;
  if (link) await finishBrowserLink(browser, hub, link);
  const popup = await context.newPage();
  await popup.goto('chrome-extension://' + extensionId + '/popup.html');
  await expect(popup.locator('#status-badge')).toHaveText('Hub ready');
  await expect(popup.locator('#server-url')).toHaveValue(hub);
  const page = await context.newPage();
  await page.goto(pageURL);
  await page.bringToFront();
  await popup.evaluate(() => chrome.runtime.sendMessage({ type: 'TOGGLE_ACTIVE_TAB' }));
  await expect(page.locator('.fvo-dock[data-bridge="connected"]')).toBeVisible();
  await page.locator('#upgrade-btn').click({ position: { x: 5, y: 5 } });
  const input = page.locator('#foveo-root .fvo-note-input');
  await input.fill(note);
  await input.press('Enter');
  const send = page.locator('#foveo-root .fvo-send-btn');
  await expect(send).toBeEnabled();
  beforeOfflineSend?.();
  await send.click();
  if (beforeOfflineSend) {
    await expect(page.locator('#foveo-root').getByText('Hub offline · Copy still works')).toBeVisible();
    await expect(send).not.toHaveAttribute('aria-label', 'Sent');
  } else {
    await expect(send).toHaveAttribute('aria-label', 'Sent');
  }
  await page.close();
  await popup.close();
}
