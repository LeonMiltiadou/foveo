// Run by BridgeTests in a temporary FOVEO_DIR. Only the listening port goes to stdout.
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import { loadOrCreateConfig, PinStore, startBridge } from '../../../packages/mcp/dist/index.js';

assert(process.env.FOVEO_DIR);
const { config, paths } = loadOrCreateConfig();
// Exercise optional dispatch entirely on loopback.
const target = { id: 'review', name: 'Review' };
const deliveries = [];
const webhook = createServer(async (req, res) => {
  if (req.url === '/targets') return res.end(JSON.stringify({ targets: [target] }));
  assert.equal(req.url, '/dispatch');
  let data = '';
  for await (const chunk of req) data += chunk;
  deliveries.push(JSON.parse(data));
  res.end('{}');
});
webhook.listen(0, '127.0.0.1');
await once(webhook, 'listening');
const bridge = await startBridge({
  store: new PinStore(paths.baseDir), token: config.token, port: 0,
  targetsUrl: 'http://127.0.0.1:' + webhook.address().port,
});
assert.equal(bridge.mode, 'owner');
const client = new Client({ name: 'mac-integration', version: '1' });
const call = async (name, batchId) => {
  const reply = await client.callTool({ name, arguments: { batchId } });
  assert(!reply.isError);
  return reply;
};
try {
  await client.connect(new StreamableHTTPClientTransport(new URL('http://127.0.0.1:' + bridge.port + '/mcp'), {
    requestInit: { headers: { Authorization: 'Bearer ' + config.token } },
  }));
  console.log(bridge.port);
  const lines = createInterface({ input: process.stdin });
  let count = 0;
  for await (const line of lines) {
    const expected = JSON.parse(line);
    const id = '#' + ++count;
    const result = await call('get_pins', id);
    const { pins, batches } = result.structuredContent;
    assert.equal(batches.length, 1);
    assert.equal(batches[0].appName, 'Preview');
    assert.equal(batches[0].windowTitle, 'Layout');
    assert.equal(batches[0].batchNote, expected.batchNote);
    assert.deepEqual(pins.map(({ number, note, x, y, captureIndex }) => ({ number, note, x, y, captureIndex })), expected.pins);
    const images = result.content.filter(item => item.type === 'image');
    assert.equal(images.length, count);
    images.forEach((image, i) => {
      assert.equal(image.mimeType, 'image/png');
      assert('data:image/png;base64,' + image.data === expected.captures[i].screenshotDataUrl);
    });
    await call('resolve_pins', id);
    assert(!(await call('get_pins', id)).content.some(item => item.type === 'image'));
  }
  assert.equal(count, 2);
  assert.equal(deliveries.length, 1);
  assert.equal(deliveries[0].batchId, '#2');
  assert.equal(deliveries[0].targetId, target.id);
  assert.equal(deliveries[0].targetName, target.name);
} finally {
  await client.close();
  await bridge.close();
  webhook.close();
}
