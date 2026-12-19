// The hands-lab fixture site: a real local HTTP server for the Hands end-to-end suites. A second
// server on another port serves the help frame, so the frame is truly cross-origin.
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const dir = path.dirname(fileURLToPath(import.meta.url));

export interface LabRecord {
  route: string;
  at: number;
  body: unknown;
}

export interface HandsLab {
  origin: string;
  frameOrigin: string;
  url: (page: string) => string;
  /** Every POST the pages made, in order. */
  records: LabRecord[];
  close: () => Promise<void>;
}

function listen(server: http.Server): Promise<number> {
  return new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', () => {
      const addr = server.address();
      if (!addr || typeof addr === 'string') reject(new Error('no port'));
      else resolve(addr.port);
    });
  });
}

export async function startHandsLab(canary: string, onRecord?: (record: LabRecord) => void): Promise<HandsLab> {
  const records: LabRecord[] = [];
  let frameOrigin = '';
  const serve = (req: http.IncomingMessage, res: http.ServerResponse) => {
    const url = new URL(req.url ?? '/', 'http://lab');
    if (url.pathname === '/favicon.ico') {
      res.writeHead(204);
      res.end();
      return;
    }
    if (url.pathname === '/api/slow') {
      setTimeout(() => {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true}');
      }, 1200);
      return;
    }
    if (req.method === 'POST' && url.pathname.startsWith('/api/')) {
      const chunks: Buffer[] = [];
      req.on('data', (c: Buffer) => chunks.push(c));
      req.on('end', () => {
        const text = Buffer.concat(chunks).toString('utf8');
        let body: unknown = text;
        try {
          body = text ? JSON.parse(text) : null;
        } catch {
          // keep raw text
        }
        const record = { route: url.pathname, at: Date.now(), body };
        records.push(record);
        onRecord?.(record);
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end('{"ok":true}');
      });
      return;
    }
    const page = url.pathname === '/' ? 'form.html'
      : url.pathname.startsWith('/form') ? 'form.html'
        : url.pathname.startsWith('/widgets') ? 'widgets.html'
          : url.pathname.replace(/^\//, '');
    if (!/^[a-z-]+\.(html|css)$/.test(page) || !fs.existsSync(path.join(dir, page))) {
      res.writeHead(404);
      res.end('not found');
      return;
    }
    const text = fs.readFileSync(path.join(dir, page), 'utf8')
      .replaceAll('{{CANARY}}', canary)
      .replaceAll('{{FRAME_ORIGIN}}', frameOrigin);
    res.writeHead(200, { 'Content-Type': page.endsWith('.css') ? 'text/css' : 'text/html; charset=utf-8', 'Cache-Control': 'no-store' });
    res.end(text);
  };
  const main = http.createServer(serve);
  const frame = http.createServer(serve);
  const port = await listen(main);
  let framePort: number;
  try {
    framePort = await listen(frame);
  } catch (error) {
    main.closeAllConnections();
    await new Promise((r) => main.close(r));
    throw error;
  }
  // localhost vs 127.0.0.1: different origins, so the help frame is cross-origin.
  frameOrigin = `http://localhost:${framePort}`;
  const origin = `http://127.0.0.1:${port}`;
  return {
    origin,
    frameOrigin,
    url: (page) => `${origin}/${page.replace(/^\//, '')}`,
    records,
    close: async () => {
      main.closeAllConnections();
      frame.closeAllConnections();
      await Promise.all([new Promise((r) => main.close(r)), new Promise((r) => frame.close(r))]);
    },
  };
}
