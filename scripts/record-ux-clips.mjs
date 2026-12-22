// Record 3 deterministic ~5-second real screen recordings of Foveo's UX & Live HUD
// in real Chromium + unpacked MV3 extension + live Node Hub/MCP daemon:
//   1. Unified Connect + harmless /sample verification & 4-state readiness
//   2. Live HUD frosted coral pill, viewport halo, step chips, and expandable drawer
//   3. Inline Pause/Steer note + Esc x2 takeover feel
//
// Outputs playable .webm clips (+ .mp4 and crisp keyframe .pngs when ffmpeg is installed).
import { spawnSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { chromium, expect } from '@playwright/test';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import { startHandsLab } from '../tests/fixtures/hands-lab/server.ts';
import {
  EXTENSION_DIST_PATH,
  getFreePort,
  makeTempDir,
  removeDirSafe,
  runBuiltCli,
  startBuiltDaemon,
} from '../tests/e2e/helpers.ts';

const ROOT_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

function parseArgs() {
  const args = process.argv.slice(2);
  let outDir = process.env.FOVEO_UX_CLIPS_DIR || path.join(ROOT_DIR, 'test-results', 'ux-clips');
  for (let i = 0; i < args.length; i += 1) {
    if (args[i] === '--out' && args[i + 1]) {
      outDir = path.resolve(args[i + 1]);
      i += 1;
    }
  }
  return { outDir };
}

function hasFfmpeg() {
  return spawnSync('which', ['ffmpeg'], { stdio: 'ignore' }).status === 0;
}

function postProcessClip(webmPath, outDir, baseName, keyframeSec = 2.5) {
  const finalWebm = path.join(outDir, `${baseName}.webm`);
  fs.copyFileSync(webmPath, finalWebm);
  const artifacts = { webm: finalWebm, mp4: null, png: null };

  if (hasFfmpeg()) {
    const mp4Path = path.join(outDir, `${baseName}.mp4`);
    const transcode = spawnSync(
      'ffmpeg',
      ['-y', '-loglevel', 'error', '-i', finalWebm, '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-movflags', '+faststart', '-crf', '22', mp4Path],
      { stdio: 'pipe' },
    );
    if (transcode.status === 0 && fs.existsSync(mp4Path)) artifacts.mp4 = mp4Path;

    const pngPath = path.join(outDir, `${baseName}-keyframe.png`);
    const snap = spawnSync(
      'ffmpeg',
      ['-y', '-loglevel', 'error', '-i', finalWebm, '-ss', String(keyframeSec), '-vframes', '1', pngPath],
      { stdio: 'pipe' },
    );
    if (snap.status === 0 && fs.existsSync(pngPath)) artifacts.png = pngPath;
  }
  return artifacts;
}

// Subtle pointer ripple overlay for Playwright recordings (lives outside #foveo-root).
async function installPointerOverlay(page) {
  await page.evaluate(() => {
    if (document.getElementById('foveo-rec-pointer')) return;
    const dot = document.createElement('div');
    dot.id = 'foveo-rec-pointer';
    dot.style.cssText =
      'position:fixed;z-index:2147483640;pointer-events:none;width:16px;height:16px;margin:-8px 0 0 -8px;' +
      'border-radius:50%;background:rgba(224,82,60,0.28);border:2px solid #E0523C;transition:transform 120ms ease;left:-40px;top:-40px';
    document.documentElement.appendChild(dot);
    window.addEventListener('pointermove', (e) => {
      dot.style.left = e.clientX + 'px';
      dot.style.top = e.clientY + 'px';
    }, true);
    window.addEventListener('pointerdown', () => {
      dot.style.transform = 'scale(1.45)';
    }, true);
    window.addEventListener('pointerup', () => {
      dot.style.transform = 'scale(1)';
    }, true);
  });
}

async function main() {
  if (process.platform === 'linux' && !process.env.DISPLAY) {
    const res = spawnSync(
      'xvfb-run',
      ['-a', '--server-args=-screen 0 1440x900x24', process.execPath, '--experimental-strip-types', fileURLToPath(import.meta.url), ...process.argv.slice(2)],
      { cwd: ROOT_DIR, stdio: 'inherit', env: process.env },
    );
    process.exit(res.status ?? 1);
  }

  const { outDir } = parseArgs();
  fs.mkdirSync(outDir, { recursive: true });
  const tempRoot = makeTempDir('foveo-ux-clips-');
  const rawVideosDir = path.join(tempRoot, 'raw-videos');
  fs.mkdirSync(rawVideosDir, { recursive: true });

  const storeDir = path.join(tempRoot, 'store');
  const mcp = new Client({ name: 'claude-code', version: '1.0' });
  let daemon;
  let lab;
  let context;
  const manifest = [];
  try {
    const port = await getFreePort();
    daemon = await startBuiltDaemon({ homeDir: tempRoot, storeDir, port });
    lab = await startHandsLab(`canary${randomBytes(6).toString('hex')}`);
    context = await chromium.launchPersistentContext(path.join(tempRoot, 'profile'), {
      headless: false,
      viewport: { width: 1280, height: 800 },
      recordVideo: { dir: rawVideosDir, size: { width: 1280, height: 800 } },
      args: [
        `--disable-extensions-except=${EXTENSION_DIST_PATH}`,
        `--load-extension=${EXTENSION_DIST_PATH}`,
        '--no-sandbox',
        '--disable-setuid-sandbox',
        '--hide-scrollbars',
      ],
    });
    let sw = context.serviceWorkers()[0];
    if (!sw) sw = await context.waitForEvent('serviceworker', { timeout: 15_000 });
    const extensionId = new URL(sw.url()).host;

    await mcp.connect(
      new StreamableHTTPClientTransport(new URL(`${daemon.baseUrl}/mcp`), {
        requestInit: { headers: { Authorization: `Bearer ${daemon.token}` } },
      }),
    );

    // -------------------------------------------------------------------------
    // Clip 1: Unified Connect + harmless /sample verification (~5s)
    // -------------------------------------------------------------------------
    {
      const cliLink = await runBuiltCli(['pair', '--connect', '--no-open', '--port', String(port)], {
        HOME: tempRoot,
        USERPROFILE: tempRoot,
        FOVEO_DIR: storeDir,
      });
      const pairUrl = cliLink.stdout.match(/http:\/\/127\.0\.0\.1:\d+\/pair\?mode=connect#eyes=[a-f0-9]{32}&hands=[a-f0-9]{32}/)?.[0];
      if (!pairUrl) throw new Error('Failed to mint Unified Connect URL');

      const page = await context.newPage();
      const video = page.video();
      await page.goto(pairUrl, { waitUntil: 'load' });
      await installPointerOverlay(page);
      await expect(page.locator('#fvo-pair-root')).toHaveAttribute('data-state', 'paired', { timeout: 15_000 });
      await page.waitForTimeout(1600);

      // Navigate into the harmless /sample form to show live readiness & instant sample check
      await page.goto(`${daemon.baseUrl}/sample`, { waitUntil: 'load' });
      await installPointerOverlay(page);
      await page.waitForTimeout(600);
      await mcp.callTool({
        name: 'hands_run',
        arguments: {
          intent: 'Verify sample form',
          request_id: 'clip-1-sample',
          pace: 'calm',
          steps: [
            { do: 'fill', target: { role: 'textbox', name: 'Full name' }, text: 'Ada Lovelace' },
            { do: 'press', target: { role: 'button', name: 'Save sample' } },
          ],
        },
      });
      await page.waitForTimeout(1600);
      await page.close();
      const webmPath = await video.path();
      manifest.push({ name: '01-unified-connect-and-sample', ...postProcessClip(webmPath, outDir, '01-unified-connect-and-sample', 3.0) });
    }

    // -------------------------------------------------------------------------
    // Clip 2: Live HUD frosted coral pill, viewport halo, step chips & drawer (~5s)
    // -------------------------------------------------------------------------
    {
      const page = await context.newPage();
      const video = page.video();
      await page.goto(lab.url('form.html'), { waitUntil: 'load' });
      await installPointerOverlay(page);
      await page.bringToFront();
      await mcp.callTool({ name: 'hands_look', arguments: {} });
      await page.waitForTimeout(300);

      const running = mcp.callTool({
        name: 'hands_run',
        arguments: {
          intent: 'Complete customer order',
          request_id: 'clip-2-hud',
          pace: 'calm',
          steps: [
            { do: 'fill', target: { role: 'textbox', name: 'Full name' }, text: 'Grace Hopper' },
            { do: 'fill', target: { role: 'textbox', name: 'Email' }, text: 'grace@example.test' },
            { do: 'wait', ms: 2600 },
            { do: 'fill', target: { role: 'textbox', name: 'Notes' }, text: 'Leave at front desk' },
          ],
        },
      });

      const pill = page.locator('#foveo-root .fvh-pill');
      await expect(pill).toContainText('Step 3/4', { timeout: 10_000 });
      await page.waitForTimeout(450);

      // Expand Dynamic-Island drawer cleanly while driving (direct pill click keeps active driving & coral halo)
      await page.locator('#foveo-root .fvh-main').click();
      await expect(pill).toHaveAttribute('data-expanded', 'true');
      await expect(pill).toHaveAttribute('data-mode', 'running');
      await page.waitForTimeout(1400);
      await page.keyboard.press('Escape');
      await expect(pill).toHaveAttribute('data-expanded', 'false');

      await running;
      await page.waitForTimeout(900);
      await page.close();
      const webmPath = await video.path();
      manifest.push({ name: '02-live-hud-pill-halo-drawer', ...postProcessClip(webmPath, outDir, '02-live-hud-pill-halo-drawer', 2.4) });
    }

    // -------------------------------------------------------------------------
    // Clip 3: Inline Pause steer note + Esc x2 takeover feel (~5s)
    // -------------------------------------------------------------------------
    {
      const page = await context.newPage();
      const video = page.video();
      await page.goto(lab.url('form.html'), { waitUntil: 'load' });
      await installPointerOverlay(page);
      await page.bringToFront();
      await mcp.callTool({ name: 'hands_look', arguments: {} });
      await page.waitForTimeout(300);

      const firstRun = mcp.callTool({
        name: 'hands_run',
        arguments: {
          intent: 'Fill shipping details',
          request_id: 'clip-3-steer',
          pace: 'calm',
          steps: [
            { do: 'fill', target: { role: 'textbox', name: 'Full name' }, text: 'Katherine Johnson' },
            { do: 'wait', ms: 4500 },
            { do: 'fill', target: { role: 'textbox', name: 'Email' }, text: 'should-not-run@example.test' },
          ],
        },
      });

      const pill = page.locator('#foveo-root .fvh-pill');
      await expect(pill).toContainText('Step 2/3', { timeout: 10_000 });
      await page.waitForTimeout(300);
      await pill.getByRole('button', { name: 'Pause' }).click();
      await expect(pill).toHaveAttribute('data-mode', 'paused');
      const noteInput = page.locator('#foveo-root .fvh-note-input');
      await noteInput.fill('Use staging address instead');
      await page.waitForTimeout(900);
      await pill.getByRole('button', { name: 'Send' }).click();
      await firstRun;
      await page.waitForTimeout(500);

      // Second quick run stopped cleanly via Esc x2 takeover
      const secondRun = mcp.callTool({
        name: 'hands_run',
        arguments: {
          intent: 'Update contact note',
          request_id: 'clip-3-esc',
          pace: 'calm',
          steps: [
            { do: 'fill', target: { role: 'textbox', name: 'Notes' }, text: 'Drafting note...' },
            { do: 'wait', ms: 4000 },
            { do: 'fill', target: { role: 'textbox', name: 'Email' }, text: 'blocked@example.test' },
          ],
        },
      });
      await expect(pill).toContainText('Step 2/3', { timeout: 10_000 });
      await page.waitForTimeout(350);
      await page.keyboard.press('Escape');
      await page.waitForTimeout(140);
      await page.keyboard.press('Escape');
      await secondRun;
      await page.waitForTimeout(1100);
      await page.close();
      const webmPath = await video.path();
      manifest.push({ name: '03-inline-steer-and-esc-takeover', ...postProcessClip(webmPath, outDir, '03-inline-steer-and-esc-takeover', 2.2) });
    }

    fs.writeFileSync(path.join(outDir, 'manifest.json'), JSON.stringify({ extensionId, clips: manifest }, null, 2) + '\n');
    console.log(`Recorded ${manifest.length} UX/HUD clips into ${outDir}`);
    for (const item of manifest) {
      console.log(`  - ${item.name}: ${path.basename(item.webm)}${item.mp4 ? `, ${path.basename(item.mp4)}` : ''}${item.png ? `, ${path.basename(item.png)}` : ''}`);
    }
  } finally {
    await mcp.close().catch(() => {});
    await context?.close().catch(() => {});
    await lab?.close().catch(() => {});
    await daemon?.stop().catch(() => {});
    removeDirSafe(tempRoot);
  }
}

await main();
