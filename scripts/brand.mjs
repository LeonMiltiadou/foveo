// Rasterize the extension mark at native sizes and make the site assets from it.
import { chromium } from '@playwright/test';
import { readFileSync, writeFileSync } from 'node:fs';

const icons = 'packages/extension/public/icons';
const site = 'apps/web/public';
const svg = readFileSync(icons + '/foveo.svg', 'utf8');
writeFileSync(site + '/favicon.svg', svg);
const browser = await chromium.launch();
try {
  const page = await browser.newPage({ viewport: { width: 1200, height: 630 } });
  for (const size of [16, 32, 48, 128]) {
    await page.setContent('<style>body{margin:0}svg{width:' + size + 'px;height:auto}</style>' + svg);
    await page.locator('svg').screenshot({ path: icons + '/icon-' + size + '.png', omitBackground: true });
  }
  const font = readFileSync('node_modules/@fontsource-variable/dm-sans/files/dm-sans-latin-wght-normal.woff2').toString('base64');
  await page.setContent(`<style>
    @font-face { font-family: DM;src:url(data:font/woff2;base64,${font});font-weight:100 1000 }
    body{margin:0;background:#0f172a;color:#f8fafc;font:500 50px/1.1 DM;letter-spacing:-2px;padding:125px 85px}
    svg{width:680px;height:680px;position:absolute;right:-170px;top:-25px}
    b{display:block;font-size:142px;letter-spacing:-9px;margin-bottom:36px}
    small{display:block;color:#38bdf8;font-size:28px;letter-spacing:1px;margin-top:55px}
  </style>${svg}<b>Foveo</b>Visual context for humans<br>and AI agents.<small>Mac &nbsp; + &nbsp; Chrome &nbsp; / &nbsp; Local MCP</small>`);
  await page.evaluate(() => document.fonts.ready);
  await page.screenshot({ path: site + '/og-image.png' });
} finally {
  await browser.close();
}
