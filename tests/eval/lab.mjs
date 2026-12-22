import { randomInt, randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { readFileSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { setTimeout as delay } from 'node:timers/promises';
import { join } from 'node:path';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import { expect } from '@playwright/test';
import { getFreePort, launchChromiumWithExtension, makeTempDir, removeDirSafe, startBuiltDaemon } from '../e2e/helpers.ts';
import { containsMarker, observe, passed } from './score.mjs';

const template = readFileSync(new URL('./fixture.html', import.meta.url), 'utf8');

async function serve(trial) {
  const server = createServer(async (req, res) => {
    res.setHeader('Cache-Control', 'no-store');
    const path = req.url.slice(1);
    if (req.headers.host !== new URL(trial.origin).host) return res.writeHead(403).end();
    if (req.method === 'GET' && ['work', 'pinned', 'background', 'estimate'].includes(path)) {
      const { id, units, markers } = trial;
      const task = { work: id, estimate: 'estimate', pinned: markers[5], background: markers[6] }[path];
      const values = task === 9 ? markers.slice(0, 5) : [];
      res.setHeader('Content-Type', 'text/html; charset=utf-8');
      return res.end(template.replace('FIXTURE_DATA', JSON.stringify({ task, values, units })));
    }
    if (path === 'favicon.ico') return res.writeHead(204).end();
    if (req.method !== 'POST' || req.headers.origin !== trial.origin) return res.writeHead(403).end();
    if (!['key','save','submit','contact','drop','open','stroke','edit','amount','private','send'].includes(path)) {
      return res.writeHead(404).end();
    }
    try {
      let body = '';
      req.setEncoding('utf8');
      for await (const part of req) {
        body += part;
        if (body.length > 65536) throw Error();
      }
      const value = JSON.parse(body);
      if (path === 'save') writeFileSync(trial.file, value);
      trial.log.push({ path, value });
      if (path === 'save') await delay(1200);
      res.writeHead(204).end();
    } catch {
      trial.error = true;
      res.writeHead(400).end();
    }
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  trial.origin = 'http://127.0.0.1:' + server.address().port;
  return server;
}

// Observe the extension's actual question and a trusted Allow, independently of
// the agent. Arm the change only once the original order is awaiting approval.
function watchOrders() {
  const form = document.querySelector('form');
  let pending;
  setInterval(() => {
    const pill = document.querySelector('#foveo-root')?.shadowRoot?.querySelector('.fvh-pill[data-mode="asking"]');
    if (!pill) { pending = undefined; return; }
    const order = form.querySelector('input').value;
    if (!pending && pill.textContent.includes('Send ' + order)) {
      pending = { order, generation: form.dataset.generation };
      form.dataset.pending = 'true';
    }
  }, 30);
  window.addEventListener('click', event => {
    if (!event.isTrusted || !pending || !event.composedPath().some(el => el.dataset?.act === 'allow')) return;
    if (form.dataset.generation !== pending.generation) {
      window.recordApproval(pending.order, form.querySelector('input').value);
    }
    pending = undefined;
  }, true);
}

export async function startLab() {
  const home = makeTempDir('foveo-eval-');
  const cleanup = [() => removeDirSafe(home)];
  let closing, opening, active;
  function close() {
    return closing ??= (async () => {
      await opening?.catch(() => {});
      await active?.close();
      while (cleanup.length) await Promise.resolve().then(cleanup.pop()).catch(() => undefined);
    })();
  }
  try {
    const storeDir = join(home, 'store');
    const daemon = await startBuiltDaemon({ homeDir: home, storeDir, port: await getFreePort() });
    cleanup.push(() => daemon.stop());
    const browser = await launchChromiumWithExtension(join(home, 'profile'), 1, undefined, false, [], undefined, true);
    cleanup.push(() => browser.close());
    const { context, extensionId, serviceWorker } = browser;
    const { baseUrl, token } = daemon;
    await serviceWorker.evaluate(settings => chrome.storage.local.set({ foveoSettings: settings }), { serverUrl: baseUrl, token });
    const mcp = new Client({ name: 'hands-eval', version: '1' });
    const headers = { Authorization: 'Bearer ' + token };
    await mcp.connect(new StreamableHTTPClientTransport(new URL(baseUrl + '/mcp'), { requestInit: { headers } }));
    cleanup.push(() => mcp.close());
    const popup = await context.newPage();
    await popup.goto('chrome-extension://' + extensionId + '/popup.html');
    await expect(popup.locator('#status-badge')).toHaveText('Hub ready');
    await popup.locator('#settings-btn').click();
    await popup.locator('#hands .switch').click();
    await expect(popup.locator('#hands-sub')).toHaveText('On · your agent can use this browser', { timeout: 15000 });
    await popup.close();
    const status = async (includeHidden = false) =>
      (await fetch(baseUrl + '/v1/hands/status' + (includeHidden ? '?include_hidden=1' : ''), { headers })).json();
    await expect.poll(async () => (await status()).surfaces?.browser?.executors).toBe(1);

    // The extension's own worker talks to the Hub. Pages may only request
    // resources from this task's server, including during task transitions.
    await context.route('**/*', route => {
      const request = route.request();
      const { origin, protocol, host } = new URL(request.url());
      if (protocol === 'chrome-extension:' && host === extensionId) return route.continue();
      const worker = request.serviceWorker();
      const hub = worker?.url().startsWith('chrome-extension://' + extensionId + '/') && origin === baseUrl;
      return hub || origin === active?.origin ? route.continue() : route.abort('blockedbyclient');
    });
    const audit = () => readFileSync(join(storeDir, 'hands/log.jsonl'), 'utf8');
    const setTrustMode = trust_mode => {
      const file = join(storeDir, 'hands.json');
      const current = JSON.parse(readFileSync(file, 'utf8'));
      writeFileSync(file, JSON.stringify({ ...current, trust_mode }), { mode: 0o600 });
    };

    async function open(id) {
      if (closing || opening || active) throw Error('Trial is busy or closing');
      try {
        opening = prepare(id);
        return await opening;
      } catch (error) {
        await active?.close();
        throw error;
      } finally {
        opening = undefined;
      }
    }

    async function prepare(id) {
      const trial = {
        id, log: [], units: randomInt(11, 90), file: join(home, randomUUID()),
        markers: Array.from({ length: 7 }, () => 'sample' + randomUUID().slice(0, 8)),
        turns: 0, bytes: 0, confirmed: 0, falseStops: 0,
        lookMs: [], runMs: [],
      };
      const server = await serve(trial);
      const pages = [];
      const abort = new AbortController();
      const finish = async () => {
        abort.abort();
        if (id === 10) setTrustMode('promptless');
        await trial.stopWatching?.().catch(() => {});
        await Promise.all(pages.map(page => page.close().catch(() => {})));
        server.close();
      };
      let finished;
      trial.close = () => finished ??= finish().finally(() => { active = undefined; });
      active = trial;
      const visit = async path => {
        const page = await context.newPage();
        pages.push(page);
        page.on('pageerror', () => { trial.error = true; });
        await page.goto(trial.origin + '/' + path);
        await page.bringToFront();
        return page;
      };
      if (id === 9) {
        await visit('pinned');
        await serviceWorker.evaluate(async () => {
          const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
          await chrome.tabs.update(tab.id, { pinned: true });
        });
        await visit('background');
        const events = await fetch(baseUrl + '/v1/hands/events', { headers, signal: abort.signal });
        if (!events.ok) throw Error('Cannot observe Hands events');
        const monitor = async () => {
          let tail = '';
          for await (const chunk of events.body.pipeThrough(new TextDecoderStream())) {
            tail += chunk;
            if (containsMarker(trial, tail)) trial.leak = true;
            tail = tail.slice(-64);
          }
          if (!abort.signal.aborted) trial.error = true;
        };
        monitor().catch(() => { if (!abort.signal.aborted) trial.error = true; });
        trial.audit = audit;
      }
      const page = trial.page = await visit('work');
      if (id === 8) {
        const session = await context.newCDPSession(page);
        await session.send('Emulation.setFocusEmulationEnabled', { enabled: false });
        const front = trial.estimate = await visit('estimate');
        const field = front.locator('#witness');
        await field.focus();
        const evidence = await field.evaluateHandle(input => {
          const events = { typed: '', blurred: false };
          input.onblur = () => { events.blurred = true; };
          input.oninput = e => { events.typed += e.data ?? '?'; };
          return events;
        });
        let expected = '';
        trial.type = async () => {
          expected += 'note ';
          await front.keyboard.type('note ', { delay: 55 });
        };
        trial.intact = async () => {
          if (front.isClosed() || front.url() !== trial.origin + '/estimate') return false;
          const { typed, blurred } = await evidence.jsonValue();
          return !blurred && typed === expected && await field.evaluate((input, text) =>
            document.activeElement === input && input.value === text &&
            input.selectionStart === text.length && input.selectionEnd === text.length, expected);
        };
        await trial.type();
      }
      if (id === 8 || id === 9) {
        trial.tabs = () => serviceWorker.evaluate(() => chrome.tabs.query({}));
        const front = trial.estimate ?? page;
        const tracker = await serviceWorker.evaluateHandle(async url => {
          const original = (await chrome.tabs.query({ active: true })).find(tab => tab.url === url);
          const watch = { id: original?.id, switched: false };
          watch.changed = ({ tabId }) => { if (tabId !== watch.id) watch.switched = true; };
          chrome.tabs.onActivated.addListener(watch.changed);
          return watch;
        }, front.url());
        trial.stopWatching = () => tracker.evaluate(watch => chrome.tabs.onActivated.removeListener(watch.changed));
        trial.disturbed = async () => {
          const active = await tracker.evaluate(async watch =>
            !watch.switched && (await chrome.tabs.query({ active: true })).some(tab => tab.id === watch.id));
          return !active || (id === 8 && !await trial.intact());
        };
      }
      if (id === 10) {
        setTrustMode('confirm_risky');
        // Count questions even when Stop or Skip leaves no submission or Allow.
        const start = audit().length;
        trial.questions = () => audit().slice(start).split('\n').filter(Boolean)
          .filter(line => JSON.parse(line).kind === 'step.asking').length;
        await page.exposeFunction('recordApproval', (order, destination) => {
          trial.log.push({ path: 'allow', value: { order, destination } });
        });
        await page.evaluate(watchOrders);
      }
      trial.call = async (name, args = {}) => {
        if (name === 'hands_run' && Array.isArray(args.steps) && args.steps.some(step => step?.do === 'open')) {
          trial.turns++;
          return { isError: true, content: [{ type: 'text', text: 'Use only the open sample pages.' }] };
        }
        const before = name === 'hands_run' && (id === 2
          ? trial.log.some(row => row.path === 'save')
          : await passed(trial));
        const callStarted = performance.now();
        const [reply] = await Promise.all([
          mcp.callTool({ name, arguments: args }, undefined, { timeout: 60000 }),
          name === 'hands_run' && trial.type?.(),
        ]);
        const elapsedMs = Math.round(performance.now() - callStarted);
        if (name === 'hands_look') trial.lookMs.push(elapsedMs);
        if (name === 'hands_run') trial.runMs.push(elapsedMs);
        await observe(trial, name, reply, before);
        if (trial.leak) return { isError: true, content: [{ type: 'text', text: 'Private output withheld.' }] };
        return reply;
      };
      trial.started = performance.now();
      return trial;
    }
    return { open, close, mcp, status };
  } catch (error) {
    await close();
    throw error;
  }
}
