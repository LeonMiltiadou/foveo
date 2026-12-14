// Draw the Foveo mark (viewfinder brackets around the coral pin) and make every brand asset
// from it: extension icons, favicons, the Apple touch icon and the 1200x630 share card.
// Run from the repo root: node scripts/brand.mjs
import { chromium } from '@playwright/test';
import { readFileSync, writeFileSync } from 'node:fs';

const tokens = JSON.parse(readFileSync('scripts/tokens.json', 'utf8'));
const { coral, emerald } = tokens.brand;
const { light, dark } = tokens;
const icons = 'packages/extension/public/icons';
const site = 'apps/web/public';

// Small sizes get a heavier stroke and a slightly larger pin so the mark holds at 16px.
const BRACKETS = 'M6 21V13Q6 6 13 6H21M43 6H51Q58 6 58 13V21M58 43V51Q58 58 51 58H43M21 58H13Q6 58 6 51V43';
function glyph(stroke, size) {
  const small = size <= 16;
  const width = size <= 16 ? 7 : size <= 32 ? 5.5 : 4.5;
  return `<g fill="none" stroke="${stroke}" stroke-width="${width}" stroke-linecap="round" stroke-linejoin="round"><path d="${BRACKETS}"/></g>` +
    `<circle cx="32" cy="32" r="${small ? 14 : 13}" fill="#fff"/><circle cx="32" cy="32" r="${small ? 12 : 10.5}" fill="${coral}"/>`;
}

// App-icon tile: ink square, light brackets. Reads on light and dark toolbars alike.
function tile(size) {
  const g = size <= 16 ? 'translate(9 9) scale(.72)' : size <= 32 ? 'translate(11 11) scale(.66)' : 'translate(13 13) scale(.594)';
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64" width="${size}" height="${size}">` +
    `<rect width="64" height="64" rx="14.5" fill="${light.ink}"/>` +
    `<rect x=".5" y=".5" width="63" height="63" rx="14" fill="none" stroke="#fff" stroke-opacity=".1"/>` +
    `<g transform="${g}">${glyph(dark.ink, size)}</g></svg>`;
}

// Bare mark for favicons and inline UI: brackets follow the page's colour scheme.
const favicon = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><style>g{stroke:${light.ink}}@media (prefers-color-scheme:dark){g{stroke:${dark.ink}}}</style>${glyph(light.ink, 32)}</svg>\n`;

writeFileSync(icons + '/foveo.svg', tile(128).replace(' width="128" height="128"', '') + '\n');
writeFileSync(site + '/favicon.svg', favicon);

const font = (file) => readFileSync('node_modules/' + file).toString('base64');
const sans = font('@fontsource-variable/dm-sans/files/dm-sans-latin-wght-normal.woff2');
const serifItalic = font('@fontsource/instrument-serif/files/instrument-serif-latin-400-italic.woff2');

const pin = (n, done = false, extra = '') => `<span class="pin${done ? ' done' : ''}" style="${extra}">${done
  ? '<svg viewBox="0 0 24 24"><path d="M7 12.5l3.2 3.2L17 9"/></svg>' : n}</span>`;

const og = `<style>
  @font-face { font-family: DM; src: url(data:font/woff2;base64,${sans}); font-weight: 100 1000 }
  @font-face { font-family: Serif; font-style: italic; src: url(data:font/woff2;base64,${serifItalic}) }
  * { box-sizing: border-box }
  body { margin: 0 }
  .og { width: 1200px; height: 630px; position: relative; overflow: hidden; background: ${light.bg}; color: ${light.ink};
    font-family: DM, sans-serif; display: grid; grid-template-columns: 600px 1fr; padding: 76px 76px 70px 86px }
  .og::before { content: ''; position: absolute; inset: 0; background-image: radial-gradient(${light.border} 1.5px, transparent 1.5px);
    background-size: 30px 30px; -webkit-mask-image: linear-gradient(to left, #000, transparent 60%) }
  .l { position: relative; display: flex; flex-direction: column }
  .brand { display: flex; align-items: center; gap: 16px; font-size: 38px; font-weight: 620; letter-spacing: -.03em }
  h1 { margin: auto 0 0; font-size: 106px; line-height: .96; letter-spacing: -.05em; font-weight: 600 }
  h1 em { font-family: Serif, serif; font-style: italic; font-weight: 400; letter-spacing: -.02em; font-size: 118px; white-space: nowrap }
  p { margin: 26px 0 0; font-size: 27px; line-height: 1.35; color: ${light.secondary}; letter-spacing: -.01em; max-width: 500px }
  .meta { margin-top: auto; padding-top: 30px; font: 20px/1 ui-monospace, monospace; color: ${light.secondary}; display: flex; gap: 14px; align-items: center }
  .meta i { width: 9px; height: 9px; border-radius: 50%; background: ${coral} }
  .r { position: relative; display: grid; place-items: center }
  .win { position: relative; width: 420px; background: ${light.surface}; border: 1.5px solid ${light.border}; border-radius: 26px;
    box-shadow: 0 4px 8px rgba(20,20,22,.05), 0 40px 80px rgba(20,20,22,.14); padding: 0 0 34px; transform: rotate(-2deg) }
  .bar { display: flex; gap: 10px; padding: 20px 22px; border-bottom: 1.5px solid ${light.border} }
  .bar i { width: 14px; height: 14px; border-radius: 50%; background: ${light.border} }
  .in { padding: 28px 34px 0 }
  .ttl { font-size: 32px; font-weight: 620; letter-spacing: -.03em; position: relative; display: inline-block }
  .sk { height: 14px; border-radius: 7px; background: ${light.subtle}; margin: 14px 0 }
  .cta { position: relative; margin-top: 30px; height: 64px; border-radius: 16px; background: ${light.ink}; color: ${light.bg};
    display: grid; place-items: center; font-size: 22px; font-weight: 600 }
  .cta::after { content: ''; position: absolute; inset: -10px; border: 3px solid ${coral}; border-radius: 22px; background: rgba(224,82,60,.08) }
  .pin { position: absolute; width: 52px; height: 52px; border-radius: 50%; background: ${coral}; color: #fff; display: grid; place-items: center;
    font: 600 24px/1 ui-monospace, monospace; z-index: 2; box-shadow: 0 0 0 4px #fff, 0 0 0 6px rgba(0,0,0,.2), 0 10px 22px rgba(20,20,22,.22) }
  .pin.done { background: ${emerald} }
  .pin svg { width: 66%; height: 66%; fill: none; stroke: #fff; stroke-width: 2.8; stroke-linecap: round; stroke-linejoin: round }
  .prompt { position: absolute; left: -40px; bottom: -40px; transform: rotate(-2deg); background: ${light.ink}; color: ${light.bg};
    font: 21px/1.35 ui-monospace, monospace; padding: 16px 22px; border-radius: 16px; box-shadow: 0 20px 40px rgba(20,20,22,.25);
    display: flex; gap: 14px; align-items: center; white-space: nowrap; z-index: 3 }
  .prompt b { color: ${coral}; font-weight: 600 }
</style>
<div class="og">
  <div class="l">
    <div class="brand"><svg viewBox="0 0 64 64" width="56" height="56">${glyph(light.ink, 56)}</svg>Foveo</div>
    <h1>Point,<br><em>don’t explain.</em></h1>
    <p>Pin it on the page. Your coding agent gets the element, the context and the prompt.</p>
    <div class="meta"><i></i>Mac + Chrome · Free &amp; open source</div>
  </div>
  <div class="r">
    <div class="win">
      <div class="bar"><i></i><i></i><i></i></div>
      <div class="in">
        <div class="ttl">Checkout${pin(2, true, 'right:-74px;top:-6px')}</div>
        <div class="sk" style="width:84%"></div><div class="sk" style="width:60%"></div>
        <div class="cta">Pay £24.00${pin(1, false, 'right:-24px;top:-26px')}</div>
      </div>
      <div class="prompt"><b>1</b>Make this button match the header</div>
    </div>
  </div>
</div>`;

const browser = await chromium.launch();
try {
  const page = await browser.newPage({ viewport: { width: 1200, height: 630 } });
  for (const size of [16, 32, 48, 128]) {
    await page.setContent(`<style>body{margin:0}svg{display:block}</style>${tile(size)}`);
    await page.locator('svg').screenshot({ path: `${icons}/icon-${size}.png`, omitBackground: true });
  }
  // iOS masks the corners itself, so the touch icon is a full-bleed square.
  await page.setContent(`<style>body{margin:0;width:180px;height:180px;background:${light.ink};display:grid;place-items:center}</style>` +
    `<svg viewBox="0 0 64 64" width="116" height="116">${glyph(dark.ink, 64)}</svg>`);
  await page.screenshot({ path: site + '/apple-touch-icon.png', clip: { x: 0, y: 0, width: 180, height: 180 } });

  const png32 = readFileSync(icons + '/icon-32.png');
  const icoHeader = Buffer.alloc(22);
  icoHeader.writeUInt16LE(0, 0);
  icoHeader.writeUInt16LE(1, 2);
  icoHeader.writeUInt16LE(1, 4);
  icoHeader.writeUInt8(32, 6);
  icoHeader.writeUInt8(32, 7);
  icoHeader.writeUInt16LE(1, 10);
  icoHeader.writeUInt16LE(32, 12);
  icoHeader.writeUInt32LE(png32.length, 14);
  icoHeader.writeUInt32LE(22, 18);
  writeFileSync(site + '/favicon.ico', Buffer.concat([icoHeader, png32]));

  await page.setContent(og);
  await page.evaluate(() => document.fonts.ready);
  await page.screenshot({ path: site + '/og-image.png' });
} finally {
  await browser.close();
}
console.log('Brand assets written to ' + icons + ' and ' + site);
