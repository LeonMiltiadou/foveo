import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { build } from 'esbuild';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const rootDir = path.resolve(__dirname, '..');
const distDir = path.join(rootDir, 'dist');
const publicDir = path.join(rootDir, 'public');
const popupDir = path.join(rootDir, 'src', 'popup');

// dist/ is updated in place, never deleted: Chrome and other Chromium browsers load it unpacked and hold on
// to the folder itself, so removing it mid-session drops the extension and its pairing. Everything is built in
// memory first, then each changed file is swapped in whole, and only files the build no longer makes are removed.

/** Every file the build makes, by its path inside dist/. */
const outputs = new Map();

function addTree(dir, prefix = '') {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const rel = prefix ? `${prefix}/${entry.name}` : entry.name;
    if (entry.isDirectory()) addTree(path.join(dir, entry.name), rel);
    else outputs.set(rel, fs.readFileSync(path.join(dir, entry.name)));
  }
}

// Static assets (manifest.json + icons), then the popup's HTML & CSS
addTree(publicDir);
outputs.set('studio.css', fs.readFileSync(path.join(rootDir, 'src', 'shared', 'studio.css')));
outputs.set('popup.html', fs.readFileSync(path.join(popupDir, 'popup.html')));
outputs.set('popup.css', fs.readFileSync(path.join(popupDir, 'popup.css')));

// Bundle each MV3 entrypoint as a self-contained script
const bundles = await Promise.all([
  build({
    entryPoints: [path.join(rootDir, 'src', 'background', 'index.ts')],
    outfile: path.join(distDir, 'background.js'),
    bundle: true,
    format: 'esm',
    target: 'chrome120',
    platform: 'browser',
    minify: false,
    sourcemap: false,
    write: false,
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
    write: false,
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
    write: false,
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
    write: false,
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
    write: false,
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
    write: false,
  }),
]);
for (const result of bundles) {
  for (const file of result.outputFiles) outputs.set(path.relative(distDir, file.path).split(path.sep).join('/'), Buffer.from(file.contents));
}

/** Writes a file only when its bytes changed, through a temporary file and a rename, so no reader sees half of it. */
function writeIfChanged(rel, data) {
  const target = path.join(distDir, rel);
  const existing = fs.statSync(target, { throwIfNoEntry: false });
  if (existing?.isFile() && existing.size === data.length && fs.readFileSync(target).equals(data)) return false;
  if (existing?.isDirectory()) fs.rmSync(target, { recursive: true, force: true });
  // A file left where this build now needs a folder (an asset that became a directory) goes, below dist/ only.
  let folder = distDir;
  for (const part of path.relative(distDir, path.dirname(target)).split(path.sep).filter(Boolean)) {
    folder = path.join(folder, part);
    if (fs.statSync(folder, { throwIfNoEntry: false })?.isFile()) fs.rmSync(folder, { force: true });
  }
  fs.mkdirSync(path.dirname(target), { recursive: true });
  const temp = path.join(path.dirname(target), `.${path.basename(target)}.${process.pid}.tmp`);
  fs.writeFileSync(temp, data);
  fs.renameSync(temp, target);
  return true;
}

/** Removes what the build no longer makes, below dist/ only. Empty folders go too; dist/ itself always stays. */
function prune(dir, prefix = '') {
  let removed = 0;
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const rel = prefix ? `${prefix}/${entry.name}` : entry.name;
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      removed += prune(full, rel);
      if (fs.readdirSync(full).length === 0) fs.rmdirSync(full);
    } else if (!outputs.has(rel)) {
      fs.rmSync(full, { force: true });
      removed += 1;
    }
  }
  return removed;
}

fs.mkdirSync(distDir, { recursive: true });
let changed = 0;
for (const [rel, data] of outputs) if (writeIfChanged(rel, data)) changed += 1;
const removed = prune(distDir);

console.log(`Built Chrome extension into packages/extension/dist (${changed} updated, ${removed} removed)`);
