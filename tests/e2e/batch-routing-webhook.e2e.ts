import { expect, test, type Page } from '@playwright/test';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import {
  getFreePort,
  launchChromiumWithExtension,
  makeTempDir,
  parsePngDimensions,
  removeDirSafe,
  runBuiltCli,
  startBuiltDaemon,
  startMockTargetsWebhookServer,
  startSampleAppServer,
  type DaemonHandle,
  type ExtensionBrowserHandle,
  type MockTargetsWebhookHandle,
  type SampleAppHandle,
} from './helpers.js';

async function pairExtensionWithDaemon(options: {
  context: ExtensionBrowserHandle['context'];
  port: number;
  homeDir: string;
  storeDir: string;
}): Promise<void> {
  const pairCli = await runBuiltCli(['pair', '--no-open', '--port', String(options.port)], {
    HOME: options.homeDir,
    USERPROFILE: options.homeDir,
    FOVEO_DIR: options.storeDir,
  });
  expect(pairCli.code).toBe(0);
  const pairMatch = new RegExp(`(http://127\\.0\\.0\\.1:${options.port}/pair#([a-f0-9]{32}))`).exec(pairCli.stdout);
  expect(pairMatch).toBeTruthy();

  const pairPage = await options.context.newPage();
  await pairPage.goto(pairMatch![1], { waitUntil: 'domcontentloaded' });
  await expect(pairPage.locator('#fvo-pair-root')).toHaveAttribute('data-state', 'paired');
  await pairPage.close();
}

async function activatePinModeOnPage(popupPage: Page, targetPage: Page): Promise<void> {
  await targetPage.bringToFront();
  const toggleRes = await popupPage.evaluate(async () => {
    return (await chrome.runtime.sendMessage({ type: 'TOGGLE_ACTIVE_TAB' })) as {
      ok?: boolean;
      active?: boolean;
    };
  });
  expect(toggleRes.ok).toBe(true);
  expect(toggleRes.active).toBe(true);
  await expect(targetPage.locator('#foveo-root .fvo-dock')).toBeVisible();
  await expect(targetPage.locator('#foveo-root .fvo-dock[data-bridge="connected"]')).toBeVisible();
}

test.describe('Multi-Project Batch Routing & Opt-In Targets Webhook E2E', () => {
  let tempRoot: string;
  let daemon: DaemonHandle | null = null;
  let siteA: SampleAppHandle | null = null;
  let siteB: SampleAppHandle | null = null;
  let webhook: MockTargetsWebhookHandle | null = null;
  let browser: ExtensionBrowserHandle | null = null;

  test.beforeEach(() => {
    tempRoot = makeTempDir('fvo-e2e-batch-');
  });

  test.afterEach(async () => {
    if (browser) {
      await browser.close().catch(() => {});
      browser = null;
    }
    if (daemon) {
      await daemon.stop().catch(() => {});
      daemon = null;
    }
    if (webhook) {
      await webhook.close().catch(() => {});
      webhook = null;
    }
    if (siteA) {
      await siteA.close().catch(() => {});
      siteA = null;
    }
    if (siteB) {
      await siteB.close().catch(() => {});
      siteB = null;
    }
    removeDirSafe(tempRoot);
  });

  test('isolates numbered batches across origins, auto-copies "Check Foveo batch #<n> (get_pins).", shows multi-batch directory on unfiltered get_pins(), and resolves/clears per batchId without touching other projects', async () => {
    const port = await getFreePort();
    const homeDir = `${tempRoot}/home`;
    const storeDir = `${tempRoot}/store`;
    const userDataDir = `${tempRoot}/chrome-profile`;

    siteA = await startSampleAppServer({
      title: 'Acme Billing Workspace',
      heading: 'Billing & Usage Overview',
      buttonLabel: 'Upgrade to Pro',
      path: '/billing',
    });
    siteB = await startSampleAppServer({
      title: 'Orbit Analytics Studio',
      heading: 'Realtime Funnel Metrics',
      buttonLabel: 'Export CSV Report',
      path: '/analytics',
    });

    daemon = await startBuiltDaemon({ port, storeDir, homeDir });
    browser = await launchChromiumWithExtension(userDataDir);

    const { context, extensionId } = browser;
    await context.grantPermissions(['clipboard-read', 'clipboard-write'], {
      origin: new URL(siteA.url).origin,
    });
    await context.grantPermissions(['clipboard-read', 'clipboard-write'], {
      origin: new URL(siteB.url).origin,
    });

    // Verify GET /targets reports disabled when --targets-url is not configured
    const targetsRes = await fetch(`${daemon.baseUrl}/targets`, {
      headers: { 'X-Foveo-Token': daemon.token },
    });
    expect(targetsRes.status).toBe(200);
    expect(await targetsRes.json()).toEqual({ enabled: false, targets: [] });

    await pairExtensionWithDaemon({ context, port, homeDir, storeDir });

    const popupPage = await context.newPage();
    await popupPage.goto(`chrome-extension://${extensionId}/popup.html`, { waitUntil: 'domcontentloaded' });
    await expect(popupPage.locator('#status-badge')).toHaveText('Hub ready');

    // 1. Submit Batch #1 from Site A (default zero-clutter dock: no target picker rendered)
    const pageA = await context.newPage();
    await pageA.goto(siteA.url, { waitUntil: 'load' });
    await activatePinModeOnPage(popupPage, pageA);
    await expect(pageA.locator('#foveo-root .fvo-target-picker')).toHaveCount(0);

    await pageA.locator('#upgrade-btn').click();
    const noteInputA = pageA.locator('#foveo-root .fvo-note-input');
    await expect(noteInputA).toBeVisible();
    await noteInputA.fill('Tighten horizontal padding on Billing Upgrade CTA');
    await noteInputA.press('Enter');

    await pageA.locator('#foveo-root .fvo-send-btn').click();
    await expect(pageA.locator('#foveo-root .fvo-toast')).toContainText('Sent #1 · Prompt copied');
    expect(await pageA.evaluate(() => navigator.clipboard.readText())).toBe('Check Foveo batch #1 (get_pins).');
    await expect(pageA.locator('#foveo-root .fvo-dock')).toBeHidden();

    // 2. Submit Batch #2 from Site B (distinct origin)
    const pageB = await context.newPage();
    await pageB.goto(siteB.url, { waitUntil: 'load' });
    await activatePinModeOnPage(popupPage, pageB);
    await expect(pageB.locator('#foveo-root .fvo-target-picker')).toHaveCount(0);

    await pageB.locator('#upgrade-btn').click();
    const noteInputB = pageB.locator('#foveo-root .fvo-note-input');
    await expect(noteInputB).toBeVisible();
    await noteInputB.fill('Make Export CSV button primary indigo in Analytics Studio');
    await noteInputB.press('Enter');

    await pageB.locator('#foveo-root .fvo-send-btn').click();
    await expect(pageB.locator('#foveo-root .fvo-toast')).toContainText('Sent #2 · Prompt copied');
    expect(await pageB.evaluate(() => navigator.clipboard.readText())).toBe('Check Foveo batch #2 (get_pins).');
    await expect(pageB.locator('#foveo-root .fvo-dock')).toBeHidden();

    // 3. Connect real Streamable HTTP MCP client and verify multi-project routing & isolation
    const client = new Client({ name: 'e2e-batch-client', version: '1.0.0' });
    const transport = new StreamableHTTPClientTransport(new URL(`${daemon.baseUrl}/mcp`), {
      requestInit: {
        headers: { Authorization: `Bearer ${daemon.token}` },
      },
    });
    await client.connect(transport);

    try {
      // 3a. Unfiltered get_pins() with 2 open batches returns ONLY the compact directory (zero mixed screenshots!)
      const dirRes = await client.callTool({
        name: 'get_pins',
        arguments: {},
      });
      const dirContent = dirRes.content as Array<{ type: string; text?: string }>;
      expect(dirContent).toHaveLength(1);
      expect(dirContent[0].type).toBe('text');
      const dirText = dirContent[0].text || '';
      expect(dirText).toContain('Found 2 open pin batches');
      expect(dirText).toContain('**#1**');
      expect(dirText).toContain('Acme Billing Workspace');
      expect(dirText).toContain('Tighten horizontal padding on Billing Upgrade CTA');
      expect(dirText).toContain('**#2**');
      expect(dirText).toContain('Orbit Analytics Studio');
      expect(dirText).toContain('Make Export CSV button primary indigo in Analytics Studio');
      expect(dirText).toContain('get_pins({ batchId: "#<n>" })');

      // 3b. get_pins({ batchId: "#1" }) returns ONLY Site A's pins + Site A's annotated PNG
      const batch1Res = await client.callTool({
        name: 'get_pins',
        arguments: { batchId: '#1', includeScreenshot: true },
      });
      const batch1Content = batch1Res.content as Array<{ type: string; text?: string; data?: string; mimeType?: string }>;
      expect(batch1Content).toHaveLength(2);
      expect(batch1Content[0].text).toContain('Batch #1');
      expect(batch1Content[0].text).toContain('Tighten horizontal padding on Billing Upgrade CTA');
      expect(batch1Content[0].text).not.toContain('Make Export CSV button primary indigo in Analytics Studio');
      expect(batch1Content[0].text).toContain('resolve_pins({ batchId: "#1"');
      expect(batch1Content[1].type).toBe('image');
      expect(batch1Content[1].mimeType).toBe('image/png');
      const dims1 = parsePngDimensions(Buffer.from(batch1Content[1].data!, 'base64'));
      expect(dims1.width).toBeGreaterThanOrEqual(800);

      // 3c. Bare numeric batchId ("1") normalizes to "#1"
      const batch1BareRes = await client.callTool({
        name: 'get_pins',
        arguments: { batchId: '1', includeScreenshot: false },
      });
      const batch1BareText = (batch1BareRes.content as Array<{ text?: string }>)[0]?.text || '';
      expect(batch1BareText).toContain('Batch #1');
      expect(batch1BareText).toContain('Tighten horizontal padding on Billing Upgrade CTA');

      // 3d. resolve_pins({ batchId: "#1" }) resolves ONLY #1, leaving #2 open and untouched
      const resolve1Res = await client.callTool({
        name: 'resolve_pins',
        arguments: { batchId: '#1', resolution: 'Updated CTA horizontal padding to 16px' },
      });
      const resolve1Text = (resolve1Res.content as Array<{ text?: string }>)[0]?.text || '';
      expect(resolve1Text).toContain('Resolved 1 pin in batch #1');
      expect(resolve1Text).toContain('Remaining open pins: 1');

      // Verify popup inbox reflects Batch #1 resolved while Batch #2 stays queued
      await popupPage.reload({ waitUntil: 'domcontentloaded' });
      await expect(popupPage.locator('#receipts > .row')).toHaveCount(2);
      await expect(popupPage.locator('#receipts > .row').nth(0).locator('.receipt-title')).toContainText('· 1 pin');
      await expect(popupPage.locator('#receipts > .row').nth(0).locator('.receipt-status')).toHaveText('Queued');
      await expect(popupPage.locator('#receipts > .row').nth(0).locator('.sd')).toHaveClass(/queued/);
      await expect(popupPage.locator('#receipts > .row').nth(1).locator('.receipt-status')).toHaveText(/^Resolved/);
      await expect(popupPage.locator('#receipts > .row').nth(1).locator('.sd')).toHaveClass(/resolved/);

      // 3e. Now that only 1 open batch remains (#2), unfiltered get_pins() returns #2 directly with screenshot!
      const singleOpenRes = await client.callTool({
        name: 'get_pins',
        arguments: {},
      });
      const singleOpenContent = singleOpenRes.content as Array<{
        type: string;
        text?: string;
        data?: string;
        mimeType?: string;
      }>;
      expect(singleOpenContent).toHaveLength(2);
      expect(singleOpenContent[0].text).toContain('Batch #2');
      expect(singleOpenContent[0].text).toContain('Make Export CSV button primary indigo in Analytics Studio');
      expect(singleOpenContent[0].text).not.toContain('Tighten horizontal padding on Billing Upgrade CTA');
      expect(singleOpenContent[1].type).toBe('image');

      // 3f. Blank batchId in clear_pins must error and NEVER wipe all batches
      const blankClearRes = await client.callTool({
        name: 'clear_pins',
        arguments: { batchId: '   ' },
      });
      expect(blankClearRes.isError).toBe(true);
      const stillOpenCheck = await client.callTool({
        name: 'get_pins',
        arguments: { batchId: '#2', includeScreenshot: false },
      });
      expect((stillOpenCheck.content as Array<{ text?: string }>)[0]?.text).toContain(
        'Make Export CSV button primary indigo in Analytics Studio',
      );

      // 3g. Re-opening Pin Mode on Site B starts clean and sending a new pin creates Batch #3 without destroying Batch #2
      await activatePinModeOnPage(popupPage, pageB);
      await expect(pageB.locator('#foveo-root .fvo-count')).toHaveText('No pins');
      await pageB.locator('#dark-webhook-btn').click();
      await expect(noteInputB).toBeVisible();
      await noteInputB.fill('Second pin added on Analytics Studio');
      await noteInputB.press('Enter');
      await pageB.locator('#foveo-root .fvo-send-btn').click();
      await expect(pageB.locator('#foveo-root .fvo-toast')).toContainText('Sent #3 · Prompt copied');
      await expect(pageB.locator('#foveo-root .fvo-dock')).toBeHidden();

      const preservedBatch2 = await client.callTool({
        name: 'get_pins',
        arguments: { batchId: '#2', includeScreenshot: false },
      });
      expect((preservedBatch2.content as Array<{ text?: string }>)[0]?.text).toContain(
        'Make Export CSV button primary indigo in Analytics Studio',
      );
      const batch3Check = await client.callTool({
        name: 'get_pins',
        arguments: { batchId: '#3', includeScreenshot: false },
      });
      expect((batch3Check.content as Array<{ text?: string }>)[0]?.text).toContain(
        'Second pin added on Analytics Studio',
      );

      // 3h. Scoped clear_pins removes only the requested batch
      const clear3Res = await client.callTool({
        name: 'clear_pins',
        arguments: { batchId: '#3' },
      });
      expect((clear3Res.content as Array<{ text?: string }>)[0]?.text).toContain('from batch #3');

      const clear2Res = await client.callTool({
        name: 'clear_pins',
        arguments: { batchId: '#2' },
      });
      expect((clear2Res.content as Array<{ text?: string }>)[0]?.text).toContain('Cleared 1 pin');
      expect((clear2Res.content as Array<{ text?: string }>)[0]?.text).toContain('from batch #2');

      const healthJson = (await (
        await fetch(`${daemon.baseUrl}/health`, { headers: { 'X-Foveo-Token': daemon.token } })
      ).json()) as { openCount: number; resolvedCount: number };
      expect(healthJson.openCount).toBe(0);
      expect(healthJson.resolvedCount).toBe(1);
    } finally {
      await client.close();
    }
  });

  test('renders opt-in target picker only when --targets-url is configured, dispatches directly to webhook with Bearer auth, remembers target per origin, and falls back to clipboard copy on dispatch failure', async () => {
    const port = await getFreePort();
    const homeDir = `${tempRoot}/home`;
    const storeDir = `${tempRoot}/store`;
    const userDataDir = `${tempRoot}/chrome-profile`;
    const webhookSecret = crypto.randomUUID();

    siteA = await startSampleAppServer({
      title: 'Acme Billing Workspace',
      heading: 'Billing & Usage Overview',
      buttonLabel: 'Upgrade to Pro',
      path: '/billing',
    });

    webhook = await startMockTargetsWebhookServer({
      expectedToken: webhookSecret,
      accepts: ['pictures'],
      targets: [
        {
          id: 'target-billing-ui',
          name: 'Billing Frontend',
          subtitle: 'acme/web · feat/billing-refresh',
          status: 'active',
        },
        {
          id: 'target-analytics-ui',
          name: 'Analytics Studio',
          subtitle: 'acme/analytics · main',
          status: 'idle',
        },
      ],
    });

    daemon = await startBuiltDaemon({
      port,
      storeDir,
      homeDir,
      targetsUrl: webhook.url,
      targetsToken: webhookSecret,
    });
    browser = await launchChromiumWithExtension(userDataDir, 2);

    const { context, extensionId } = browser;
    await context.grantPermissions(['clipboard-read', 'clipboard-write'], {
      origin: new URL(siteA.url).origin,
    });

    await pairExtensionWithDaemon({ context, port, homeDir, storeDir });

    const popupPage = await context.newPage();
    await popupPage.goto(`chrome-extension://${extensionId}/popup.html`, { waitUntil: 'domcontentloaded' });
    await expect(popupPage.locator('#status-badge')).toHaveText('Hub ready');

    const appPage = await context.newPage();
    await appPage.setViewportSize({ width: 1100, height: 640 });
    await appPage.goto(siteA.url, { waitUntil: 'load' });
    await activatePinModeOnPage(popupPage, appPage);

    // 1. Target picker pill renders beside Send when --targets-url is configured
    // Routing lives in the Send button's chevron. The button names where pins go.
    const picker = appPage.locator('#foveo-root .fvo-target-picker');
    const trigger = appPage.locator('#foveo-root .fvo-target-trigger');
    const sendButton = appPage.locator('#foveo-root .fvo-send-btn');
    await expect(picker).toBeVisible();
    await expect(appPage.locator('#foveo-root .fvo-send-group .fvo-target-picker')).toHaveCount(1);
    await expect(trigger).toHaveAttribute('aria-label', 'Choose where to send');
    await expect(sendButton).toHaveText('Send to agent');

    // 2. Open target dropdown and verify Local inbox + live targets from GET /targets
    await trigger.click();
    const menu = appPage.locator('#foveo-root .fvo-target-menu.is-open');
    await expect(menu).toBeVisible();
    await expect(menu.locator('.fvo-target-option')).toHaveCount(3);
    await expect(menu).toContainText('Local inbox');
    await expect(menu).toContainText('Billing Frontend');
    await expect(menu).toContainText('acme/web · feat/billing-refresh');
    await expect(menu).toContainText('Analytics Studio');
    await expect(menu).toBeInViewport({ ratio: 1 });
    await appPage.screenshot({ path: test.info().outputPath('picker.png'), animations: 'disabled' });
    await trigger.press('ArrowDown');
    await expect(menu.getByRole('option').first()).toBeFocused();
    await appPage.keyboard.press('Escape');
    await expect(menu).toBeHidden();

    // A dragged toolbar must keep the menu reachable after a viewport resize.
    // The toolbar drags by its background, with no separate handle.
    const bar = (await appPage.locator('.fvo-dock').boundingBox())!;
    await appPage.mouse.move(bar.x + 2, bar.y + bar.height / 2);
    await appPage.mouse.down();
    await appPage.mouse.move(1099, 3, { steps: 4 });
    await appPage.mouse.up();
    await trigger.click();
    await expect(appPage.locator('.fvo-pin')).toHaveCount(0);
    await appPage.setViewportSize({ width: 390, height: 380 });
    await expect(menu).toBeInViewport({ ratio: 1 });
    await expect(appPage.locator('.fvo-dock')).toBeInViewport({ ratio: 1 });
    await expect(appPage.locator('.fvo-pin')).toHaveCount(0);
    await appPage.setViewportSize({ width: 1100, height: 640 });

    // 3. Select "Billing Frontend", drop a pin, and click Send
    await menu.locator('.fvo-target-option[data-target-id="target-billing-ui"]').click();
    await expect(menu).toBeHidden();
    await expect(sendButton).toHaveText('Send to Billing Frontend');

    const upgrade = (await appPage.locator('#upgrade-btn').boundingBox())!;
    await appPage.locator('#upgrade-btn').click();
    const noteInput = appPage.locator('#foveo-root .fvo-note-input');
    await expect(noteInput).toBeVisible();
    await noteInput.fill('Align Upgrade button with card header baseline');
    await noteInput.press('Enter');
    // The picture is taken as the pin is made, so the pin's place goes by the size of the page then.
    await appPage.waitForTimeout(1000);
    await appPage.setViewportSize({ width: 800, height: 640 });

    await appPage.locator('#foveo-root .fvo-send-btn').click();
    await expect(appPage.locator('#foveo-root .fvo-toast')).toContainText('Sent #1 → Billing Frontend');
    await expect(appPage.locator('#foveo-root .fvo-dock')).toBeHidden();

    // 4. Verify live webhook received POST /dispatch with expected Bearer token & structured batch payload
    expect(webhook.dispatches).toHaveLength(1);
    const dispatch = webhook.dispatches[0];
    expect(dispatch.authorization).toBe(`Bearer ${webhookSecret}`);
    expect(dispatch.body.batchId).toBe('#1');
    expect(dispatch.body.targetId).toBe('target-billing-ui');
    expect(dispatch.body.targetName).toBe('Billing Frontend');
    expect(dispatch.body.url).toBe(siteA.url);
    expect(dispatch.body.origin).toBe(new URL(siteA.url).origin);
    expect(dispatch.body.title).toBe('Acme Billing Workspace');
    expect(dispatch.body.pinCount).toBe(1);
    expect(dispatch.body.pins).toHaveLength(1);
    expect(dispatch.body.pins[0].note).toBe('Align Upgrade button with card header baseline');
    expect(dispatch.body.pins[0].selector).toContain('#upgrade-btn');
    // It asked for pictures, so it gets the annotated one and where the pin sits on it.
    expect(dispatch.body.pictures).toHaveLength(1);
    const picture = parsePngDimensions(Buffer.from(dispatch.body.pictures![0].split(',')[1], 'base64'));
    expect(picture.width / picture.height).toBeCloseTo(1100 / 640, 1);
    expect(dispatch.body.pins[0].picture).toBe(0);
    const { x, y, width, height } = dispatch.body.pins[0].place!;
    expect(x * 1100).toBeCloseTo(upgrade.x, -1);
    expect(y * 640).toBeCloseTo(upgrade.y, -1);
    expect(width * 1100).toBeCloseTo(upgrade.width, -1);
    expect(height * 640).toBeCloseTo(upgrade.height, -1);

    // 5. Verify Batch #1 is also stored in PinStore for the dispatched agent to read via MCP get_pins
    const client = new Client({ name: 'e2e-webhook-client', version: '1.0.0' });
    const transport = new StreamableHTTPClientTransport(new URL(`${daemon.baseUrl}/mcp`), {
      requestInit: {
        headers: { Authorization: `Bearer ${daemon.token}` },
      },
    });
    await client.connect(transport);

    try {
      const getBatch1 = await client.callTool({
        name: 'get_pins',
        arguments: { batchId: '#1', includeScreenshot: true },
      });
      const content1 = getBatch1.content as Array<{ type: string; text?: string; data?: string }>;
      expect(content1).toHaveLength(2);
      expect(content1[0].text).toContain('Batch #1');
      expect(content1[0].text).toContain('Target: Billing Frontend');
      expect(content1[0].text).toContain('Align Upgrade button with card header baseline');
      expect(content1[1].type).toBe('image');

      // 6. Reload the page and re-open Pin Mode -> per-origin target memory restores "Billing Frontend"
      await appPage.reload({ waitUntil: 'load' });
      await activatePinModeOnPage(popupPage, appPage);
      await expect(appPage.locator('#foveo-root .fvo-send-btn')).toHaveText('Send to Billing Frontend');

      // A site never sent from starts with the same target, listed above the local inbox.
      siteB = await startSampleAppServer({
        title: 'Acme Analytics',
        heading: 'Analytics',
        buttonLabel: 'Export',
        path: '/analytics',
      });
      const otherPage = await context.newPage();
      await otherPage.goto(siteB.url, { waitUntil: 'load' });
      await activatePinModeOnPage(popupPage, otherPage);
      await expect(otherPage.locator('#foveo-root .fvo-send-btn')).toHaveText('Send to Billing Frontend');
      await otherPage.locator('#foveo-root .fvo-target-trigger').click();
      await expect(otherPage.locator('#foveo-root .fvo-target-menu.is-open').getByRole('option').last()).toContainText('Local inbox');
      await otherPage.close();
      await appPage.bringToFront();

      // 7. Simulate dispatch webhook outage -> batch #2 still saves safely & Chrome falls back to copying "Check Foveo batch #2 (get_pins)."
      webhook.setFailDispatch(true);
      await appPage.locator('#dark-webhook-btn').click();
      await expect(noteInput).toBeVisible();
      await noteInput.fill('Boost dark button contrast even when webhook is down');
      await noteInput.press('Enter');

      await appPage.locator('#foveo-root .fvo-send-btn').click();
      await expect(appPage.locator('#foveo-root .fvo-toast')).toContainText(
        'Saved #2 · Simulated target adapter outage · Copied',
      );
      expect(await appPage.evaluate(() => navigator.clipboard.readText())).toBe('Check Foveo batch #2 (get_pins).');
      await expect(appPage.locator('#foveo-root .fvo-dock')).toBeHidden();

      const getBatch2 = await client.callTool({
        name: 'get_pins',
        arguments: { batchId: '#2', includeScreenshot: false },
      });
      expect((getBatch2.content as Array<{ text?: string }>)[0]?.text).toContain(
        'Boost dark button contrast even when webhook is down',
      );
    } finally {
      await client.close();
    }

    // Re-enter Pin Mode, drop a fresh pin, then reconnect while the destination list fails. No new batch until an explicit choice.
    await activatePinModeOnPage(popupPage, appPage);
    await expect(appPage.locator('#foveo-root .fvo-count')).toHaveText('No pins');
    await appPage.locator('#upgrade-btn').click();
    await expect(noteInput).toBeVisible();
    await noteInput.fill('Confirm destination after target outage');
    await noteInput.press('Enter');

    await daemon.stop();
    // Offline, Send turns into "Connect agent" and Copy stays available.
    await expect(appPage.locator('.fvo-send-btn')).toHaveText('Connect agent');
    await expect(appPage.getByRole('button', { name: 'Copy', exact: true })).toBeEnabled();
    webhook.setFailDispatch(false);
    webhook.setFailTargets(true);
    daemon = await startBuiltDaemon({ port, storeDir, homeDir, targetsUrl: webhook.url, targetsToken: webhookSecret });
    const send = appPage.locator('.fvo-send-btn');
    await send.click();
    await expect(send).toHaveText('Choose target');
    await expect(menu).toContainText('saved target is gone');
    const local = menu.getByRole('option', { name: /Local inbox/ });
    await expect(local).toHaveAttribute('aria-selected', 'false');
    const top = (await menu.boundingBox())!.y - 20;
    await appPage.screenshot({
      path: test.info().outputPath('choose-target.png'), animations: 'disabled',
      clip: { x: 190, y: top, width: 720, height: 640 - top },
    });
    const status = await runBuiltCli(['status', '--port', String(port)], {
      HOME: homeDir, USERPROFILE: homeDir, FOVEO_DIR: storeDir,
    });
    expect(status.stdout).toContain('2 batches waiting for your agent');
    const statusJson = await runBuiltCli(['status', '--json', '--port', String(port)], {
      HOME: homeDir, USERPROFILE: homeDir, FOVEO_DIR: storeDir,
    });
    expect(JSON.parse(statusJson.stdout)).toMatchObject({ hub: { running: true }, pairing: { ready: true }, pins: { openBatches: 2 } });
    await local.click();
    await send.click();
    await expect(appPage.locator('.fvo-toast')).toContainText('Sent #3');
    expect(await appPage.evaluate(() => navigator.clipboard.readText())).toBe('Check Foveo batch #3 (get_pins).');
    await expect(appPage.locator('.fvo-dock')).toBeHidden();
    expect(webhook.dispatches).toHaveLength(1);
  });
});
