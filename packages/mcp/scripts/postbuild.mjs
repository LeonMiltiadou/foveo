import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const pkgRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const repoRoot = path.resolve(pkgRoot, '../..');
const distDir = path.join(pkgRoot, 'dist');
const cliPath = path.join(distDir, 'cli.js');
const buildInfoPath = path.join(distDir, 'build-info.json');

fs.chmodSync(cliPath, 0o755);

function readGitCommit(root) {
  try {
    const dotGit = path.join(root, '.git');
    if (!fs.existsSync(dotGit)) return undefined;
    let gitDir = dotGit;
    if (fs.statSync(dotGit).isFile()) {
      const pointer = fs.readFileSync(dotGit, 'utf8').trim();
      const match = /^gitdir:\s*(.+)$/i.exec(pointer);
      if (!match) return undefined;
      gitDir = path.resolve(root, match[1].trim());
    }
    const head = fs.readFileSync(path.join(gitDir, 'HEAD'), 'utf8').trim();
    let sha;
    if (/^[a-f0-9]{40}$/i.test(head)) {
      sha = head;
    } else if (head.startsWith('ref:')) {
      const refName = head.slice(4).trim();
      if (/^[A-Za-z0-9._/-]+$/.test(refName) && !refName.startsWith('/') && !refName.includes('..')) {
        const candidateDirs = [gitDir];
        const commonDirFile = path.join(gitDir, 'commondir');
        if (fs.existsSync(commonDirFile)) {
          const commonRel = fs.readFileSync(commonDirFile, 'utf8').trim();
          if (commonRel) candidateDirs.push(path.resolve(gitDir, commonRel));
        }
        for (const dir of candidateDirs) {
          const refFile = path.join(dir, refName);
          if (fs.existsSync(refFile)) {
            const refVal = fs.readFileSync(refFile, 'utf8').trim();
            if (/^[a-f0-9]{40}$/i.test(refVal)) {
              sha = refVal;
              break;
            }
          }
        }
        if (!sha) {
          for (const dir of candidateDirs) {
            const packedPath = path.join(dir, 'packed-refs');
            if (!fs.existsSync(packedPath)) continue;
            const packed = fs.readFileSync(packedPath, 'utf8');
            for (const line of packed.split(/\r?\n/)) {
              if (!line || line.startsWith('#') || line.startsWith('^')) continue;
              const [hash, name] = line.split(' ');
              if (name === refName && /^[a-f0-9]{40}$/i.test(hash)) {
                sha = hash;
                break;
              }
            }
            if (sha) break;
          }
        }
      }
    }
    return sha ? sha.slice(0, 7).toLowerCase() : undefined;
  } catch {
    return undefined;
  }
}

const commit = readGitCommit(repoRoot);
const buildInfo = commit ? { commit } : {};
fs.writeFileSync(buildInfoPath, JSON.stringify(buildInfo, null, 2) + '\n', 'utf8');
