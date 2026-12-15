import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { build } from 'esbuild';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const rootDir = path.resolve(__dirname, '..');
const distDir = path.join(rootDir, 'dist');
const publicDir = path.join(rootDir, 'public');
const popupDir = path.join(rootDir, 'src', 'popup');

fs.rmSync(distDir, { recursive: true, force: true });
fs.mkdirSync(distDir, { recursive: true });

// Copy static assets (manifest.json + icons)
fs.cpSync(publicDir, distDir, { recursive: true });

// Copy popup HTML & CSS
fs.copyFileSync(path.join(rootDir, 'src', 'shared', 'studio.css'), path.join(distDir, 'studio.css'));
fs.copyFileSync(path.join(popupDir, 'popup.html'), path.join(distDir, 'popup.html'));
fs.copyFileSync(path.join(popupDir, 'popup.css'), path.join(distDir, 'popup.css'));

// Bundle each MV3 entrypoint as a self-contained script
await Promise.all([
  build({
    entryPoints: [path.join(rootDir, 'src', 'background', 'index.ts')],
    outfile: path.join(distDir, 'background.js'),
    bundle: true,
    format: 'esm',
    target: 'chrome120',
    platform: 'browser',
    minify: false,
    sourcemap: false,
  }),
  build({
    entryPoints: [path.join(rootDir, 'src', 'content', 'overlay.ts')],
    outfile: path.join(distDir, 'content.js'),
    loader: { '.css': 'text' },
    bundle: true,
    format: 'iife',
    target: 'chrome120',
    platform: 'browser',
    minify: false,
    sourcemap: false,
  }),
  build({
    entryPoints: [path.join(rootDir, 'src', 'content', 'mainBridge.ts')],
    outfile: path.join(distDir, 'main-bridge.js'),
    bundle: true,
    format: 'iife',
    target: 'chrome120',
    platform: 'browser',
    minify: false,
    sourcemap: false,
  }),
  build({
    entryPoints: [path.join(rootDir, 'src', 'content', 'pairBridge.ts')],
    outfile: path.join(distDir, 'pair-bridge.js'),
    bundle: true,
    format: 'iife',
    target: 'chrome120',
    platform: 'browser',
    minify: false,
    sourcemap: false,
  }),
  // Hands: injected only when Hands acts on a tab, so Pin Mode's content.js gains nothing.
  build({
    entryPoints: [path.join(rootDir, 'src', 'hands', 'page', 'index.ts')],
    outfile: path.join(distDir, 'hands.js'),
    loader: { '.css': 'text' },
    bundle: true,
    format: 'iife',
    target: 'chrome120',
    platform: 'browser',
    minify: false,
    sourcemap: false,
  }),
  build({
    entryPoints: [path.join(rootDir, 'src', 'popup', 'popup.ts')],
    outfile: path.join(distDir, 'popup.js'),
    bundle: true,
    format: 'iife',
    target: 'chrome120',
    platform: 'browser',
    minify: false,
    sourcemap: false,
  }),
]);

console.log('Built Chrome extension into packages/extension/dist');
