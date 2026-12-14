import { join } from 'node:path';
import { expect, test } from '@playwright/test';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import { getFreePort, makeTempDir, removeDirSafe, runBuiltCli, startBuiltDaemon } from './helpers.js';

test('desktop shots and numbered stacks keep their own images, notes and lifecycle in the shared inbox', async ({ page }) => {
  const home = makeTempDir('foveo-desktop-');
  const storeDir = join(home, 'store');
  const port = await getFreePort();
  const daemon = await startBuiltDaemon({ homeDir: home, storeDir, port });
  const client = new Client({ name: 'desktop-review', version: '1' });
  const post = (path: string, data: object, header = 'X-Foveo-Token') => fetch(daemon.baseUrl + path, {
    method: 'POST', headers: { [header]: daemon.token, 'Content-Type': 'application/json' },
    body: JSON.stringify({ source: 'desktop', ...data }),
  });
  const call = async (name: string, args: object) => {
    const reply = await client.callTool({ name, arguments: args });
    expect(reply.isError).toBeFalsy();
    const [report, ...images] = reply.content as [{ text: string }, ...{ mimeType: string; data: string }[]];
    return { text: report.text, images, context: reply.structuredContent };
  };
  try {
    await client.connect(new StreamableHTTPClientTransport(new URL(daemon.baseUrl + '/mcp'), {
      requestInit: { headers: { Authorization: 'Bearer ' + daemon.token } },
    }));
    await page.setViewportSize({ width: 420, height: 220 });
    const captures = [];
    for (let i = 0; i < 5; i++) {
      await page.setContent(`<body style="background:#0f172a;color:#38bdf8"><h1>Storyboard · Frame ${i+1}</h1>
        <p style="border:2px solid;padding:16px">${i === 0 ? '①' : i === 4 ? '②' : ''} Scene ${i+1}</p></body>`);
      captures.push({ screenshotDataUrl: 'data:image/png;base64,' + (await page.screenshot()).toString('base64') });
    }
    const compare = (images: { mimeType: string; data: string }[], expected: typeof captures) => {
      expect(images.map(image => 'data:' + image.mimeType + ';base64,' + image.data)).toEqual(expected.map(c => c.screenshotDataUrl));
    };
    const shot = { appName: 'Story Board', windowTitle: 'Overview', batchNote: 'What title do you see?', captures: captures.slice(0, 1) };
    expect((await post('/pins', { captures: [] })).status).toBe(400);
    expect((await post('/captures', { ...shot, pins: [{ number: 1, note: 'Bad frame', captureIndex: 1 }] })).status).toBe(400);
    const first = await post('/captures', shot);
    expect(first.status).toBe(201);
    expect(await first.json()).toMatchObject({
      batchId: '#1', count: 0, pins: [], origin: 'desktop://Story%20Board',
      prompt: 'Check Foveo batch #1 (get_pins).',
    });
    const quick = await call('get_pins', {});
    compare(quick.images, shot.captures);
    expect(quick.text).toContain(shot.batchNote);
    expect(quick.text).toContain('resolve_pins');
    expect(quick.context).toMatchObject({ pins: [], batches: [{ appName: shot.appName, windowTitle: shot.windowTitle }] });
    const status = await runBuiltCli(['status'], { HOME: home, USERPROFILE: home, FOVEO_DIR: '', FOVEO_HOME: storeDir, FOVEO_PORT: String(port) });
    expect(status.stdout).toContain('1 batch waiting for your agent');

    const pins = [
      { number: 2, note: 'Raise contrast', captureIndex: 4, bounds: { x: 8, y: 80, width: 380, height: 40 } },
      { number: 1, note: 'Align the first scene', x: 10, y: 80, captureIndex: 0 },
    ];
    const stack = await post('/pins', { ...shot, captures, pins, windowTitle: 'Timeline', batchNote: 'Review spacing' });
    expect(stack.status).toBe(201);
    expect(await stack.json()).toMatchObject({ batchId: '#2', count: 2 });
    const directory = await call('get_pins', {});
    expect(directory.images).toHaveLength(0);
    expect(directory.text).toContain('2 open pin batches');
    const review = await call('get_pins', { batchId: '#2' });
    compare(review.images, captures);
    expect(review.context).toMatchObject({ pins, batches: [{ appName: 'Story Board', windowTitle: 'Timeline' }] });
    for (const label of ['Story Board', 'Timeline', 'Review spacing', 'Frame 5', ...pins.map(p => p.note)]) {
      expect(review.text).toContain(label);
    }
    expect(review.text).not.toContain('Selector');
    expect((await call('get_pins', { batchId: '#2', includeScreenshot: false })).images).toHaveLength(0);
    await call('resolve_pins', { batchId: '#1', resolution: 'The title is Storyboard · Frame 1' });
    expect((await call('get_pins', { batchId: '#1' })).images).toHaveLength(0);
    expect((await call('get_pins', { batchId: '1', status: 'resolved' })).text).toContain('The title is Storyboard · Frame 1');
    await call('clear_pins', { batchId: '1' });
    compare((await call('get_pins', {})).images, captures);
    await call('resolve_pins', { batchId: '#2', resolution: 'Spacing fixed' });
    expect((await call('get_pins', {})).images).toHaveLength(0);
    compare((await call('get_pins', { status: 'resolved' })).images, captures);
    await call('clear_pins', { batchId: '#2' });
    expect((await call('get_pins', { status: 'all' })).images).toHaveLength(0);
    const legacy = await post('/pins', { captures: shot.captures, pins: [] }, 'X-Pin-Token');
    expect(await legacy.json()).toMatchObject({ origin: 'desktop://mac', batchId: '#3' });
  } finally {
    await client.close();
    await daemon.stop();
    removeDirSafe(home);
  }
});
