#!/usr/bin/env node
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '..', '..');
const extRoot = path.join(repoRoot, 'packages', 'extension');
const distDir = path.join(extRoot, 'dist');
const builtZipPath = path.join(extRoot, 'foveo-extension.zip');
const outZipPath = path.join(__dirname, 'foveo-chrome-web-store.zip');

function fail(msg) {
  process.stderr.write(`[build-cws] ERROR: ${msg}\n`);
  process.exit(1);
}

function parsePngDimensions(pngBytes, label) {
  const sig = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  if (pngBytes.length < 24 || !pngBytes.subarray(0, 8).equals(sig)) {
    fail(`${label} is not a valid PNG file.`);
  }
  return {
    width: pngBytes.readUInt32BE(16),
    height: pngBytes.readUInt32BE(20),
  };
}

function readZipEntries(zipBuf) {
  // Parse Central Directory entries from standard ZIP buffer
  let eocdOffset = -1;
  for (let i = zipBuf.length - 22; i >= Math.max(0, zipBuf.length - 65557); i -= 1) {
    if (zipBuf.readUInt32LE(i) === 0x06054b50) {
      eocdOffset = i;
      break;
    }
  }
  if (eocdOffset < 0) fail('Invalid ZIP archive: missing End of Central Directory.');

  const totalEntries = zipBuf.readUInt16LE(eocdOffset + 10);
  const centralDirOffset = zipBuf.readUInt32LE(eocdOffset + 16);

  const entries = [];
  let cursor = centralDirOffset;
  for (let i = 0; i < totalEntries; i += 1) {
    if (zipBuf.readUInt32LE(cursor) !== 0x02014b50) {
      fail(`Invalid Central Directory signature at offset ${cursor}.`);
    }
    const compressedSize = zipBuf.readUInt32LE(cursor + 20);
    const uncompressedSize = zipBuf.readUInt32LE(cursor + 24);
    const nameLen = zipBuf.readUInt16LE(cursor + 28);
    const extraLen = zipBuf.readUInt16LE(cursor + 30);
    const commentLen = zipBuf.readUInt16LE(cursor + 32);
    const name = zipBuf.subarray(cursor + 46, cursor + 46 + nameLen).toString('utf8');
    entries.push({ name, compressedSize, uncompressedSize });
    cursor += 46 + nameLen + extraLen + commentLen;
  }
  return entries;
}

// 1. Freshly typecheck, bundle, and deterministically package packages/extension
const npmCmd = process.platform === 'win32' ? 'npm.cmd' : 'npm';
if (process.env.npm_execpath) {
  execFileSync(process.execPath, [process.env.npm_execpath, '--workspace=@foveo/extension', 'run', 'package'], {
    cwd: repoRoot,
    stdio: 'inherit',
  });
} else {
  execFileSync(npmCmd, ['--workspace=@foveo/extension', 'run', 'package'], {
    cwd: repoRoot,
    stdio: 'inherit',
  });
}

if (!fs.existsSync(builtZipPath)) {
  fail(`Expected packaged archive at ${builtZipPath}`);
}

// 2. Validate Manifest V3 requirements for Chrome Web Store
const manifestPath = path.join(distDir, 'manifest.json');
if (!fs.existsSync(manifestPath)) {
  fail('Missing manifest.json in packages/extension/dist.');
}
const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));

if (manifest.manifest_version !== 3) {
  fail(`Chrome Web Store requires manifest_version 3 (got ${manifest.manifest_version}).`);
}
if (typeof manifest.name !== 'string' || !manifest.name.trim() || manifest.name.length > 75) {
  fail('manifest.name must be 1-75 characters.');
}
if (typeof manifest.version !== 'string' || !/^\d+(\.\d+){0,3}$/.test(manifest.version)) {
  fail(`Invalid manifest.version "${manifest.version}".`);
}
if (typeof manifest.description !== 'string' || !manifest.description.trim() || manifest.description.length > 132) {
  fail(`manifest.description must be 1-132 characters (got ${manifest.description?.length ?? 0}).`);
}

for (const requiredSize of [16, 48, 128]) {
  const relIcon = manifest.icons?.[String(requiredSize)];
  if (!relIcon) fail(`manifest.icons["${requiredSize}"] is required by Chrome Web Store.`);
  const iconPath = path.join(distDir, relIcon);
  if (!fs.existsSync(iconPath)) fail(`Missing icon file ${relIcon} in dist.`);
  const dims = parsePngDimensions(fs.readFileSync(iconPath), relIcon);
  if (dims.width !== requiredSize || dims.height !== requiredSize) {
    fail(`Icon ${relIcon} must be ${requiredSize}x${requiredSize} (got ${dims.width}x${dims.height}).`);
  }
}

const referencedFiles = new Set([
  manifest.background?.service_worker,
  manifest.action?.default_popup,
  ...Object.values(manifest.icons ?? {}),
  ...Object.values(manifest.action?.default_icon ?? {}),
  ...(manifest.content_scripts ?? []).flatMap((cs) => [...(cs.js ?? []), ...(cs.css ?? [])]),
].filter(Boolean));

for (const rel of referencedFiles) {
  if (!fs.existsSync(path.join(distDir, rel))) {
    fail(`manifest.json references missing file "${rel}".`);
  }
}

// 3. Copy and verify the ZIP entries directly
fs.mkdirSync(__dirname, { recursive: true });
fs.copyFileSync(builtZipPath, outZipPath);
const zipBytes = fs.readFileSync(outZipPath);
const entries = readZipEntries(zipBytes);
const names = entries.map((e) => e.name);

if (!names.includes('manifest.json')) {
  fail('manifest.json must sit at the root of the ZIP archive.');
}

const forbidden = names.filter(
  (n) =>
    n.startsWith('.') ||
    n.includes('/.') ||
    n.includes('__MACOSX') ||
    n.endsWith('.DS_Store') ||
    n.endsWith('.map') ||
    n.endsWith('.ts') ||
    n.endsWith('.tsx'),
);
if (forbidden.length > 0) {
  fail(`ZIP contains forbidden files for Chrome Web Store: ${forbidden.join(', ')}`);
}

const sha256 = createHash('sha256').update(zipBytes).digest('hex');
process.stdout.write(
  [
    '',
    `[build-cws] Ready for Chrome Web Store upload:`,
    `  Archive:  ${path.relative(repoRoot, outZipPath)}`,
    `  Name:     ${manifest.name} v${manifest.version} (MV${manifest.manifest_version})`,
    `  Entries:  ${entries.length} files (${zipBytes.length} bytes)`,
    `  SHA-256:  ${sha256}`,
    '',
  ].join('\n'),
);
