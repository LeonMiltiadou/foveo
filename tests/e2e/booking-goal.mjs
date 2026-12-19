import { expect } from '@playwright/test';

// Scripted client. No access to fixture setup, other profiles, Hub credentials or receipt data.
export async function checkBooking(browser, booking, selectedInbox) {
  const { context, extensionId } = browser;
  const popup = await context.newPage();
  await popup.goto('chrome-extension://' + extensionId + '/popup.html');
  await expect(popup.locator('#status-badge')).toHaveText('Hub ready');
  await popup.locator('#settings-btn').click();
  await popup.locator('#connection summary').click();
  const address = popup.locator('#server-url');
  await expect(address).toBeVisible();
  const destination = await address.inputValue();
  console.log(destination === selectedInbox
    ? 'Hub ready at the selected address. No booking delivery verified yet.'
    : 'Hub ready at a different address. Do not send.');
  const page = await context.newPage();
  await page.goto(booking);
  await page.bringToFront();
  await popup.evaluate(() => chrome.runtime.sendMessage({ type: 'TOGGLE_ACTIVE_TAB' }));
  await expect(page.locator('.fvo-dock[data-bridge="connected"]')).toBeVisible();
  await page.getByRole('button', { name: 'Choose a time' }).click({ position: { x: 8, y: 8 } });
  const note = page.getByRole('textbox', { name: 'Pin note' });
  await note.fill('Show the time zone here');
  await note.press('Enter');
  if (destination !== selectedInbox) {
    const copy = page.locator('.fvo-copy-btn');
    await copy.click();
    await expect(copy).toHaveText('Copied');
    await page.getByRole('button', { name: 'Edit pin 1' }).click();
    await expect(note).toHaveValue('Show the time zone here');
    await note.press('Escape');
    return 'Different Inbox. The extension reported copying the pin. Keep the tab open until you paste it.';
  }
  const send = page.locator('.fvo-send-btn');
  await send.click();
  await expect(send).toHaveAttribute('aria-label', 'Sent');
  return 'The extension reached the selected address and reported sending the pin.';
}
