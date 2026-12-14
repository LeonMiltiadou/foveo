import { createReadStream, existsSync, statSync } from 'node:fs';
import { createServer, type Server } from 'node:http';
import { extname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test, type Page } from '@playwright/test';

const ROOT_DIR = resolve(fileURLToPath(new URL('../..', import.meta.url)));
const WEB_DIST_DIR = join(ROOT_DIR, 'apps', 'web', 'dist');

const MIME_TYPES: Record<string, string> = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.woff2': 'font/woff2',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.zip': 'application/zip',
};

async function startStaticServer(rootDir: string): Promise<{ server: Server; url: string }> {
  const server = createServer((req, res) => {
    const reqPath = (req.url || '/').split('?')[0];
    const rel = reqPath === '/' ? 'index.html' : reqPath.replace(/^\/+/, '');
    const filePath = resolve(rootDir, rel);
    if (!filePath.startsWith(rootDir) || !existsSync(filePath) || !statSync(filePath).isFile()) {
      res.writeHead(404);
      res.end('Not found');
      return;
    }
    res.writeHead(200, { 'Content-Type': MIME_TYPES[extname(filePath)] || 'application/octet-stream' });
    createReadStream(filePath).pipe(res);
  });

  await new Promise<void>(r => server.listen(0, '127.0.0.1', r));
  const address = server.address();
  if (!address || typeof address === 'string') throw new Error('Failed to bind static server');
  return { server, url: `http://127.0.0.1:${address.port}` };
}

function rectsOverlap(
  a: { x: number; y: number; width: number; height: number },
  b: { x: number; y: number; width: number; height: number },
): boolean {
  return a.x < b.x + b.width && a.x + a.width > b.x && a.y < b.y + b.height && a.y + a.height > b.y;
}

async function assertCaptureViewVisibleAndAligned(page: Page) {
  const activeView = page.locator('#mac .view.on');
  await expect(activeView).toHaveCount(1);

  const selectors = ['.selr', '.sz', '.hud', '.pin.d1', '.pin.d2', '.nb.d1', '.nb.d2'];
  for (const sel of selectors) {
    const el = activeView.locator(sel);
    await expect(el, `${sel} should be visible`).toBeVisible();
    const opacity = await el.evaluate(node => getComputedStyle(node).opacity);
    expect(opacity, `${sel} opacity`).toBe('1');
    const box = await el.boundingBox();
    expect(box, `${sel} bounding box`).not.toBeNull();
    expect(box!.width, `${sel} width`).toBeGreaterThan(0);
    expect(box!.height, `${sel} height`).toBeGreaterThan(0);
  }

  await expect(activeView.locator('.sz')).toHaveText('706 × 336');

  const selrBox = (await activeView.locator('.selr').boundingBox())!;
  const chartBox = (await activeView.locator('.chart').boundingBox())!;
  const kpiCards = activeView.locator('.kpi');
  const kpiCount = await kpiCards.count();
  expect(kpiCount).toBe(3);

  // Selection frame must cleanly enclose all KPI cards (never bisecting their labels) and the chart.
  for (let i = 0; i < kpiCount; i++) {
    const kpiBox = (await kpiCards.nth(i).boundingBox())!;
    const labelBox = (await kpiCards.nth(i).locator('span').first().boundingBox())!;
    expect(selrBox.y, `selr top should be above KPI ${i} label`).toBeLessThan(labelBox.y);
    expect(selrBox.x, `selr left should enclose KPI ${i}`).toBeLessThan(kpiBox.x);
    expect(selrBox.x + selrBox.width, `selr right should enclose KPI ${i}`).toBeGreaterThan(kpiBox.x + kpiBox.width);
  }
  expect(selrBox.y + selrBox.height, 'selr bottom should enclose chart').toBeGreaterThan(chartBox.y + chartBox.height);

  // Pin note bubbles must not overlap each other, and Pin 1 note must not cover the chart legend.
  const nb1Box = (await activeView.locator('.nb.d1').boundingBox())!;
  const nb2Box = (await activeView.locator('.nb.d2').boundingBox())!;
  const legendBox = (await activeView.locator('.legend').boundingBox())!;
  expect(rectsOverlap(nb1Box, nb2Box), 'nb1 and nb2 must not overlap').toBe(false);
  expect(rectsOverlap(nb1Box, legendBox), 'nb1 must not cover chart legend').toBe(false);
}

test.describe('MacShowcase (#mac)', () => {
  let server: Server;
  let baseUrl: string;

  test.beforeAll(async () => {
    const started = await startStaticServer(WEB_DIST_DIR);
    server = started.server;
    baseUrl = started.url;
  });

  test.afterAll(async () => {
    await new Promise<void>(r => server.close(() => r()));
  });

  test('renders cleanly under prefers-reduced-motion: reduce without tab strobing or hidden overlays', async ({ browser }) => {
    const context = await browser.newContext({
      viewport: { width: 1280, height: 960 },
      reducedMotion: 'reduce',
    });
    const page = await context.newPage();
    try {
      await page.goto(baseUrl, { waitUntil: 'networkidle' });
      await page.locator('#mac').scrollIntoViewIfNeeded();

      // Wait 1500ms and confirm Tab 0 remains selected (no strobing).
      await page.waitForTimeout(1500);
      await expect(page.locator('#mac-tab-0')).toHaveAttribute('aria-selected', 'true');
      await expect(page.locator('#mac-tab-1')).toHaveAttribute('aria-selected', 'false');
      await expect(page.locator('#mac-tab-2')).toHaveAttribute('aria-selected', 'false');

      await assertCaptureViewVisibleAndAligned(page);

      // Switch to Tab 1 (Redact & Annotate) and verify redaction bars, box, and pins are visible.
      await page.locator('#mac-tab-1').click();
      await expect(page.locator('#mac-tab-1')).toHaveAttribute('aria-selected', 'true');
      const tab1View = page.locator('#mac .view.on');
      for (const sel of ['.rbar.d1', '.rbar.d2', '.abox', '.pin.d1', '.pin.d2']) {
        const el = tab1View.locator(sel);
        await expect(el, `Tab 1 ${sel} should be visible`).toBeVisible();
        const opacity = await el.evaluate(node => getComputedStyle(node).opacity);
        expect(opacity, `Tab 1 ${sel} opacity`).toBe('1');
        const box = await el.boundingBox();
        expect(box!.width, `Tab 1 ${sel} width`).toBeGreaterThan(0);
        expect(box!.height, `Tab 1 ${sel} height`).toBeGreaterThan(0);
      }

      // Switch to Tab 2 (Inbox Zero) and verify completed state renders immediately without timers.
      await page.locator('#mac-tab-2').click();
      await expect(page.locator('#mac-tab-2')).toHaveAttribute('aria-selected', 'true');
      const zero = page.locator('#mac .view.on .zero.on');
      await expect(zero).toBeVisible();
      expect(await zero.evaluate(node => getComputedStyle(node).opacity)).toBe('1');
    } finally {
      await context.close();
    }
  });

  test('renders cleanly under prefers-reduced-motion: no-preference', async ({ browser }) => {
    const context = await browser.newContext({
      viewport: { width: 1280, height: 960 },
      reducedMotion: 'no-preference',
    });
    const page = await context.newPage();
    try {
      await page.goto(baseUrl, { waitUntil: 'networkidle' });
      await page.locator('#mac').scrollIntoViewIfNeeded();
      await page.waitForTimeout(2600);

      await expect(page.locator('#mac-tab-0')).toHaveAttribute('aria-selected', 'true');
      await assertCaptureViewVisibleAndAligned(page);
    } finally {
      await context.close();
    }
  });
});
