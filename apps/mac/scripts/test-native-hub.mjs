// Use the CLI's real store and the SDK against a Swift listener on an ephemeral test port.
import assert from 'node:assert/strict';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import { loadOrCreateConfig, PinStore, probeExistingBridge } from '../../../packages/mcp/dist/index.js';

assert(process.env.FOVEO_DIR);
const port = Number(process.argv[2]);
assert(port > 0 && port !== 47832);
const { config, paths } = loadOrCreateConfig();
const store = new PinStore(paths.baseDir);
assert(await probeExistingBridge('127.0.0.1', port, config.token));
const client = new Client({ name: 'mac-integration', version: '1' });
try {
  await client.connect(new StreamableHTTPClientTransport(new URL('http://127.0.0.1:' + port + '/mcp'), {
    requestInit: { headers: { 'X-Foveo-Token': config.token } },
  }));
  const { tools } = await client.listTools();
  assert.deepEqual(tools.map(tool => tool.name), ['get_pins', 'resolve_pins', 'clear_pins', 'pair_device']);
  const { pins, captures } = store.getPins({ batchId: '#1' });
  assert.equal(pins[0].note, 'Check the layout');
  const result = await client.callTool({ name: 'get_pins', arguments: { batchId: '#1' } });
  assert.deepEqual(result.structuredContent.pins, pins);
  assert(result.content[1].data === store.readCaptureBase64(captures[0]));
  await client.callTool({ name: 'resolve_pins', arguments: { batchId: '#1', resolution: 'Done' } });
  assert.equal(store.getPins({ status: 'resolved' }).pins[0].resolution, 'Done');
  store.addSubmission({ url: 'https://example.org', pins: [{ note: 'From CLI', element: { selector: 'main' } }] });
  const reply = await client.callTool({ name: 'get_pins', arguments: { batchId: '#2' } });
  assert.equal(reply.structuredContent.pins[0].note, 'From CLI');
} finally {
  await client.close();
}
