#!/usr/bin/env node
// Host-side RFB/VNC clip recorder for Tart macOS VMs booted with `--vnc-experimental`.
// Zero external dependencies: uses Node built-ins (net, crypto, zlib, child_process).
// Captures a short Retina clip (.mp4 when ffmpeg is available) plus a crisp keyframe PNG.

import { spawn, spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import zlib from 'node:zlib';

function parseArgs(argv) {
  const opts = {
    url: process.env.FOVEO_VNC_URL || '',
    out: process.env.FOVEO_MAC_CLIPS_DIR || './test-results/mac-hud-clips',
    seconds: Number(process.env.FOVEO_CLIP_SECONDS || 5),
    fps: Number(process.env.FOVEO_CLIP_FPS || 10),
    name: process.env.FOVEO_CLIP_NAME || 'mac-live-hud',
    dryRun: false,
  };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--url') opts.url = argv[++i] || '';
    else if (arg === '--out') opts.out = argv[++i] || opts.out;
    else if (arg === '--seconds') opts.seconds = Number(argv[++i]);
    else if (arg === '--fps') opts.fps = Number(argv[++i]);
    else if (arg === '--name') opts.name = argv[++i] || opts.name;
    else if (arg === '--dry-run') opts.dryRun = true;
    else if (arg === '-h' || arg === '--help') {
      console.log('Usage: node scripts/record-vnc-clip.mjs [--url <vnc://...>] --out <dir> [--seconds 5] [--fps 10] [--name mac-live-hud] [--dry-run]');
      process.exit(0);
    } else {
      throw new Error(`Unknown option: ${arg}`);
    }
  }
  if (!Number.isFinite(opts.seconds) || opts.seconds <= 0) {
    throw new Error(`Invalid --seconds value: ${opts.seconds}`);
  }
  if (!Number.isFinite(opts.fps) || opts.fps <= 0 || opts.fps > 60) {
    throw new Error(`Invalid --fps value: ${opts.fps}`);
  }
  return opts;
}

function parseVncUrl(rawUrl) {
  let parsed;
  try {
    parsed = new URL(rawUrl);
  } catch {
    throw new Error('Invalid VNC URL (expected vnc://[:password]@host:port)');
  }
  if (parsed.protocol !== 'vnc:') {
    throw new Error(`Unsupported VNC protocol: ${parsed.protocol}`);
  }
  const host = parsed.hostname || '127.0.0.1';
  const port = Number(parsed.port || 5900);
  const password = decodeURIComponent(parsed.password || '');
  return { host, port, password };
}

function reverseBits(byte) {
  let out = 0;
  for (let i = 0; i < 8; i += 1) {
    out = (out << 1) | ((byte >> i) & 1);
  }
  return out;
}

// RFC 6143 §7.2.2 VNC Authentication: DES-ECB over the 16-byte challenge with bit-reversed 8-byte key.
// Uses des-ede3-ecb with [K, K, K] (E_K(D_K(E_K(x))) === E_K(x)) so it works on OpenSSL 3 without legacy flags.
function encryptVncChallenge(password, challenge) {
  const raw = Buffer.alloc(8, 0);
  Buffer.from(password, 'utf8').copy(raw, 0, 0, 8);
  const key8 = Buffer.alloc(8);
  for (let i = 0; i < 8; i += 1) key8[i] = reverseBits(raw[i]);
  const key24 = Buffer.concat([key8, key8, key8]);
  const cipher = crypto.createCipheriv('des-ede3-ecb', key24, null);
  cipher.setAutoPadding(false);
  return Buffer.concat([cipher.update(challenge), cipher.final()]);
}

const CRC_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let n = 0; n < 256; n += 1) {
    let c = n;
    for (let k = 0; k < 8; k += 1) {
      c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
    }
    table[n] = c >>> 0;
  }
  return table;
})();

function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i += 1) {
    c = CRC_TABLE[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  }
  return (c ^ 0xffffffff) >>> 0;
}

function pngChunk(type, data) {
  const len = Buffer.alloc(4);
  len.writeUInt32BE(data.length, 0);
  const typeBuf = Buffer.from(type, 'ascii');
  const crcBuf = Buffer.alloc(4);
  crcBuf.writeUInt32BE(crc32(Buffer.concat([typeBuf, data])), 0);
  return Buffer.concat([len, typeBuf, data, crcBuf]);
}

function encodePngRgba(width, height, rgba) {
  const sig = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr[8] = 8; // bit depth
  ihdr[9] = 6; // color type RGBA
  ihdr[10] = 0;
  ihdr[11] = 0;
  ihdr[12] = 0;

  const stride = width * 4;
  const raw = Buffer.alloc((stride + 1) * height);
  for (let y = 0; y < height; y += 1) {
    const rowOff = y * (stride + 1);
    raw[rowOff] = 0; // filter None
    rgba.copy(raw, rowOff + 1, y * stride, (y + 1) * stride);
  }
  const idat = zlib.deflateSync(raw, { level: 6 });
  return Buffer.concat([sig, pngChunk('IHDR', ihdr), pngChunk('IDAT', idat), pngChunk('IEND', Buffer.alloc(0))]);
}

class SocketReader {
  constructor(socket) {
    this.socket = socket;
    this.chunks = [];
    this.available = 0;
    this.waiters = [];
    this.closedError = null;

    socket.on('data', (chunk) => {
      this.chunks.push(chunk);
      this.available += chunk.length;
      this.flush();
    });
    socket.on('error', (err) => this.fail(err));
    socket.on('close', () => this.fail(new Error('VNC socket closed unexpectedly')));
  }

  fail(err) {
    if (this.closedError) return;
    this.closedError = err;
    while (this.waiters.length > 0) {
      this.waiters.shift().reject(err);
    }
  }

  flush() {
    while (this.waiters.length > 0 && this.available >= this.waiters[0].length) {
      const waiter = this.waiters.shift();
      waiter.resolve(this.consume(waiter.length));
    }
  }

  consume(length) {
    if (length === 0) return Buffer.alloc(0);
    const out = Buffer.allocUnsafe(length);
    let offset = 0;
    while (offset < length) {
      const head = this.chunks[0];
      const take = Math.min(head.length, length - offset);
      head.copy(out, offset, 0, take);
      offset += take;
      if (take === head.length) this.chunks.shift();
      else this.chunks[0] = head.subarray(take);
    }
    this.available -= length;
    return out;
  }

  readExact(length, timeoutMs = 15000) {
    if (this.available >= length) return Promise.resolve(this.consume(length));
    if (this.closedError) return Promise.reject(this.closedError);
    return new Promise((resolve, reject) => {
      const entry = {
        length,
        resolve: (buf) => {
          clearTimeout(timer);
          resolve(buf);
        },
        reject: (err) => {
          clearTimeout(timer);
          reject(err);
        },
      };
      const timer = setTimeout(() => {
        const idx = this.waiters.indexOf(entry);
        if (idx >= 0) this.waiters.splice(idx, 1);
        reject(new Error(`Timed out waiting for ${length} bytes from VNC server`));
      }, timeoutMs);
      this.waiters.push(entry);
    });
  }
}

function sendFramebufferUpdateRequest(socket, incremental, x, y, w, h) {
  const msg = Buffer.alloc(10);
  msg[0] = 3;
  msg[1] = incremental ? 1 : 0;
  msg.writeUInt16BE(x, 2);
  msg.writeUInt16BE(y, 4);
  msg.writeUInt16BE(w, 6);
  msg.writeUInt16BE(h, 8);
  socket.write(msg);
}

function hasFfmpeg() {
  const res = spawnSync('ffmpeg', ['-version'], { stdio: 'ignore' });
  return res.status === 0;
}

async function recordClip(opts) {
  const { host, port, password } = parseVncUrl(opts.url);
  fs.mkdirSync(opts.out, { recursive: true });
  const mp4Path = path.join(opts.out, `${opts.name}.mp4`);
  const pngPath = path.join(opts.out, `${opts.name}-keyframe.png`);

  const socket = await new Promise((resolve, reject) => {
    const s = net.createConnection({ host, port });
    const onErr = (err) => reject(new Error(`Failed to connect to VNC ${host}:${port}: ${err.message}`));
    s.once('error', onErr);
    s.once('connect', () => {
      s.off('error', onErr);
      resolve(s);
    });
  });

  const reader = new SocketReader(socket);
  let ffmpegProc = null;
  let ffmpegClosed = Promise.resolve();

  try {
    // 1. ProtocolVersion handshake
    const serverVer = (await reader.readExact(12)).toString('ascii');
    const match = /^RFB (\d{3})\.(\d{3})\n$/.exec(serverVer);
    if (!match) throw new Error(`Unexpected RFB version banner: ${JSON.stringify(serverVer)}`);
    const serverMinor = Number(match[2]);
    const clientMinor = serverMinor >= 8 ? 8 : serverMinor >= 7 ? 7 : 3;
    socket.write(`RFB 003.00${clientMinor}\n`);

    // 2. Security negotiation
    let chosenType = 0;
    if (clientMinor >= 7) {
      const numTypes = (await reader.readExact(1))[0];
      if (numTypes === 0) {
        const reasonLen = (await reader.readExact(4)).readUInt32BE(0);
        const reason = (await reader.readExact(reasonLen)).toString('utf8');
        throw new Error(`VNC server rejected handshake: ${reason}`);
      }
      const types = Array.from(await reader.readExact(numTypes));
      if (!password && types.includes(1)) chosenType = 1;
      else if (types.includes(2)) chosenType = 2;
      else if (types.includes(1)) chosenType = 1;
      else throw new Error(`Unsupported VNC security types offered by server: [${types.join(', ')}]`);
      socket.write(Buffer.from([chosenType]));
    } else {
      chosenType = (await reader.readExact(4)).readUInt32BE(0);
      if (chosenType === 0) {
        const reasonLen = (await reader.readExact(4)).readUInt32BE(0);
        const reason = (await reader.readExact(reasonLen)).toString('utf8');
        throw new Error(`VNC server rejected RFB 3.3 handshake: ${reason}`);
      }
      if (chosenType !== 1 && chosenType !== 2) {
        throw new Error(`Unsupported RFB 3.3 security type: ${chosenType}`);
      }
    }

    if (chosenType === 2) {
      const challenge = await reader.readExact(16);
      socket.write(encryptVncChallenge(password, challenge));
    }

    if (clientMinor >= 8 || chosenType === 2) {
      const secResult = (await reader.readExact(4)).readUInt32BE(0);
      if (secResult !== 0) {
        let reason = `status ${secResult}`;
        if (clientMinor >= 8) {
          const reasonLen = (await reader.readExact(4)).readUInt32BE(0);
          reason = (await reader.readExact(reasonLen)).toString('utf8');
        }
        throw new Error(`VNC authentication failed: ${reason}`);
      }
    }

    // 3. ClientInit (shared = 1) + ServerInit
    socket.write(Buffer.from([1]));
    const initHeader = await reader.readExact(24);
    let width = initHeader.readUInt16BE(0);
    let height = initHeader.readUInt16BE(2);
    const nameLen = initHeader.readUInt32BE(20);
    await reader.readExact(nameLen);
    if (width === 0 || height === 0) throw new Error(`Invalid VNC framebuffer dimensions: ${width}x${height}`);

    // 4. SetPixelFormat: 32bpp little-endian RGBX (redShift=0, greenShift=8, blueShift=16)
    const setPf = Buffer.alloc(20, 0);
    setPf[0] = 0; // SetPixelFormat
    setPf[4] = 32; // bits-per-pixel
    setPf[5] = 24; // depth
    setPf[6] = 0; // little-endian
    setPf[7] = 1; // true-color
    setPf.writeUInt16BE(255, 8); // red-max
    setPf.writeUInt16BE(255, 10); // green-max
    setPf.writeUInt16BE(255, 12); // blue-max
    setPf[14] = 0; // red-shift
    setPf[15] = 8; // green-shift
    setPf[16] = 16; // blue-shift
    socket.write(setPf);

    // 5. SetEncodings: Raw (0), CopyRect (1), DesktopSize (-223)
    const setEnc = Buffer.alloc(4 + 3 * 4, 0);
    setEnc[0] = 2;
    setEnc.writeUInt16BE(3, 2);
    setEnc.writeInt32BE(0, 4);
    setEnc.writeInt32BE(1, 8);
    setEnc.writeInt32BE(-223, 12);
    socket.write(setEnc);

    let framebuffer = Buffer.alloc(width * height * 4, 0);
    for (let i = 3; i < framebuffer.length; i += 4) framebuffer[i] = 255;

    let gotFirstFrame = false;
    let recordingWidth = 0;
    let recordingHeight = 0;
    let readLoopError = null;
    let stopReading = false;
    let updatePending = false;

    const readLoop = (async () => {
      try {
      while (!stopReading) {
        let msgTypeBuf;
        try {
          msgTypeBuf = await reader.readExact(1, 30000);
        } catch (err) {
          if (stopReading) break;
          throw err;
        }
        const msgType = msgTypeBuf[0];
        if (msgType === 0) {
          const hdr = await reader.readExact(3);
          const numRects = hdr.readUInt16BE(1);
          for (let r = 0; r < numRects; r += 1) {
            const rect = await reader.readExact(12);
            const rx = rect.readUInt16BE(0);
            const ry = rect.readUInt16BE(2);
            const rw = rect.readUInt16BE(4);
            const rh = rect.readUInt16BE(6);
            const enc = rect.readInt32BE(8);
            if (enc === 0) {
              const data = await reader.readExact(rw * rh * 4);
              for (let row = 0; row < rh; row += 1) {
                const dy = ry + row;
                if (dy >= height) continue;
                const copyCols = Math.min(rw, width - rx);
                if (copyCols <= 0) continue;
                const srcOff = row * rw * 4;
                const dstOff = (dy * width + rx) * 4;
                data.copy(framebuffer, dstOff, srcOff, srcOff + copyCols * 4);
                for (let c = 0; c < copyCols; c += 1) framebuffer[dstOff + c * 4 + 3] = 255;
              }
            } else if (enc === 1) {
              const srcPos = await reader.readExact(4);
              const sx = srcPos.readUInt16BE(0);
              const sy = srcPos.readUInt16BE(2);
              const tmp = Buffer.allocUnsafe(rw * rh * 4);
              for (let row = 0; row < rh; row += 1) {
                const srcOff = ((sy + row) * width + sx) * 4;
                framebuffer.copy(tmp, row * rw * 4, srcOff, srcOff + rw * 4);
              }
              for (let row = 0; row < rh; row += 1) {
                const dstOff = ((ry + row) * width + rx) * 4;
                tmp.copy(framebuffer, dstOff, row * rw * 4, (row + 1) * rw * 4);
              }
            } else if (enc === -223) {
              if (recordingWidth > 0 && (rw !== recordingWidth || rh !== recordingHeight)) {
                throw new Error(`VNC framebuffer resized during recording (${recordingWidth}x${recordingHeight} -> ${rw}x${rh})`);
              }
              width = rw;
              height = rh;
              framebuffer = Buffer.alloc(width * height * 4, 0);
              for (let i = 3; i < framebuffer.length; i += 4) framebuffer[i] = 255;
            } else {
              throw new Error(`Unsupported RFB rectangle encoding: ${enc}`);
            }
          }
          gotFirstFrame = true;
          updatePending = false;
        } else if (msgType === 1) {
          const hdr = await reader.readExact(5);
          const count = hdr.readUInt16BE(3);
          await reader.readExact(count * 6);
        } else if (msgType === 2) {
          // Bell: no payload
        } else if (msgType === 3) {
          const hdr = await reader.readExact(7);
          const len = hdr.readUInt32BE(3);
          await reader.readExact(len);
        } else {
          throw new Error(`Unsupported RFB server message type: ${msgType}`);
        }
      }
      } catch (err) {
        if (!stopReading) readLoopError = err;
      }
    })();

    // Request initial full framebuffer
    updatePending = true;
    sendFramebufferUpdateRequest(socket, false, 0, 0, width, height);
    const firstDeadline = Date.now() + 15000;
    while (!gotFirstFrame && !readLoopError && Date.now() < firstDeadline) {
      await new Promise((r) => setTimeout(r, 25));
    }
    if (readLoopError) throw readLoopError;
    if (!gotFirstFrame) throw new Error('Timed out waiting for initial VNC framebuffer');

    const recordWidth = width;
    const recordHeight = height;
    recordingWidth = recordWidth;
    recordingHeight = recordHeight;
    const useFfmpeg = hasFfmpeg();
    if (useFfmpeg) {
      ffmpegProc = spawn(
        'ffmpeg',
        [
          '-y',
          '-loglevel', 'error',
          '-f', 'rawvideo',
          '-pix_fmt', 'rgba',
          '-s', `${recordWidth}x${recordHeight}`,
          '-r', String(opts.fps),
          '-i', 'pipe:0',
          '-vf', 'scale=trunc(iw/2)*2:trunc(ih/2)*2',
          '-movflags', '+faststart',
          '-pix_fmt', 'yuv420p',
          '-c:v', 'libx264',
          '-crf', '23',
          mp4Path,
        ],
        { stdio: ['pipe', 'ignore', 'pipe'] }
      );
      let ffmpegErr = '';
      ffmpegProc.stderr.on('data', (d) => { ffmpegErr += d.toString('utf8'); });
      ffmpegClosed = new Promise((resolve, reject) => {
        ffmpegProc.once('error', reject);
        ffmpegProc.once('close', (code) => {
          if (code === 0) resolve();
          else reject(new Error(`ffmpeg exited with ${code}: ${ffmpegErr.trim()}`));
        });
      });
    }

    const totalFrames = Math.max(1, Math.round(opts.seconds * opts.fps));
    const keyframeIdx = Math.min(totalFrames - 1, Math.floor(totalFrames * 0.4));
    const intervalMs = 1000 / opts.fps;
    let keyframeCopy = null;

    for (let f = 0; f < totalFrames; f += 1) {
      if (readLoopError) throw readLoopError;
      const frameStart = Date.now();
      if (!updatePending) {
        updatePending = true;
        sendFramebufferUpdateRequest(socket, true, 0, 0, recordWidth, recordHeight);
      }
      const frameSnapshot = Buffer.from(framebuffer);
      if (ffmpegProc && !ffmpegProc.stdin.destroyed) {
        if (!ffmpegProc.stdin.write(frameSnapshot)) {
          await new Promise((r) => ffmpegProc.stdin.once('drain', r));
        }
      }
      if (f === keyframeIdx) {
        keyframeCopy = frameSnapshot;
      }
      const sleepMs = Math.max(0, Math.round(intervalMs - (Date.now() - frameStart)));
      if (f + 1 < totalFrames && sleepMs > 0) {
        await new Promise((r) => setTimeout(r, sleepMs));
      }
    }

    if (readLoopError) throw readLoopError;
    stopReading = true;
    socket.destroy();
    await readLoop;
    if (readLoopError) throw readLoopError;

    if (ffmpegProc) {
      ffmpegProc.stdin.end();
      await ffmpegClosed;
    }

    const pngBuf = encodePngRgba(recordWidth, recordHeight, keyframeCopy || framebuffer);
    fs.writeFileSync(pngPath, pngBuf);

    if (useFfmpeg && fs.existsSync(mp4Path) && fs.statSync(mp4Path).size > 0) {
      console.log(`==> Saved VNC clip: ${mp4Path} (${recordWidth}x${recordHeight}, ${opts.seconds}s @ ${opts.fps}fps)`);
    } else {
      console.log(`==> Saved VNC keyframe (ffmpeg unavailable): ${pngPath} (${recordWidth}x${recordHeight})`);
    }
    console.log(`==> Saved VNC keyframe: ${pngPath}`);
  } finally {
    if (!socket.destroyed) socket.destroy();
    if (ffmpegProc && ffmpegProc.exitCode === null) {
      ffmpegProc.kill('SIGKILL');
    }
  }
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (opts.dryRun) {
    console.log(`[dry-run] Would record ${opts.seconds}s (${opts.fps}fps) host-side VNC clip -> ${path.join(opts.out, `${opts.name}.mp4`)} + ${path.join(opts.out, `${opts.name}-keyframe.png`)}`);
    return;
  }
  if (!opts.url) {
    throw new Error('Missing VNC URL (pass --url or set FOVEO_VNC_URL)');
  }
  await recordClip(opts);
}

main().catch((err) => {
  console.error(`ERROR: ${err.message}`);
  process.exit(1);
});
