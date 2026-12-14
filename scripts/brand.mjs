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
  await page.setContent('<style>body{margin:0;width:180px;height:180px;background:#fbfbfd;display:grid;place-items:center}svg{width:136px;height:136px}</style>' + svg);
  await page.screenshot({ path: site + '/apple-touch-icon.png', clip: { x: 0, y: 0, width: 180, height: 180 } });
  const png32 = readFileSync(icons + '/icon-32.png');
  const icoHeader = Buffer.alloc(22);
  icoHeader.writeUInt16LE(0, 0);
  icoHeader.writeUInt16LE(1, 2);
  icoHeader.writeUInt16LE(1, 4);
  icoHeader.writeUInt8(32, 6);
  icoHeader.writeUInt8(32, 7);
  icoHeader.writeUInt8(0, 8);
  icoHeader.writeUInt8(0, 9);
  icoHeader.writeUInt16LE(1, 10);
  icoHeader.writeUInt16LE(32, 12);
  icoHeader.writeUInt32LE(png32.length, 14);
  icoHeader.writeUInt32LE(22, 18);
  writeFileSync(site + '/favicon.ico', Buffer.concat([icoHeader, png32]));
  const font = readFileSync('node_modules/@fontsource-variable/dm-sans/files/dm-sans-latin-wght-normal.woff2').toString('base64');
  await page.setContent(`<style>
    @font-face { font-family: DM; src: url(data:font/woff2;base64,${font}); font-weight: 100 1000 }
    body {
      margin: 0;
      width: 1200px;
      height: 630px;
      box-sizing: border-box;
      background: #fbfbfd;
      color: #1d1d1f;
      font: 500 48px/1.15 DM, -apple-system, BlinkMacSystemFont, system-ui, sans-serif;
      letter-spacing: -1.8px;
      padding: 112px 86px;
      display: flex;
      align-items: center;
      justify-content: space-between;
    }
    main { max-width: 610px }
    svg { width: 370px; height: 370px; flex: none }
    b { display: block; font-size: 126px; font-weight: 680; letter-spacing: -6px; line-height: 1; margin-bottom: 42px }
    small { display: block; color: #636366; font-size: 26px; font-weight: 500; letter-spacing: -0.2px; margin-top: 52px }
  </style><main><b>Foveo</b>Show exactly<br>what you mean.<small>Mac &nbsp; + &nbsp; Chrome &nbsp; / &nbsp; Free and open source</small></main>${svg}`);
  await page.evaluate(() => document.fonts.ready);
  await page.screenshot({ path: site + '/og-image.png' });
} finally {
  await browser.close();
}
