// The Node hub must accept a device token the Swift hub issued, and keep the scopes field when it rewrites the file.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { PinStore } from '../../../packages/mcp/dist/index.js';
import { Devices } from '../../../packages/mcp/dist/devices.js';

assert(process.env.FOVEO_DIR);
const token = process.argv[2];
assert.match(token, /^[a-f0-9]{64}$/);
const store = new PinStore(process.env.FOVEO_DIR);
const devices = new Devices(store);
assert.equal(devices.authenticate(token), true);
assert.equal(devices.authenticate('0'.repeat(64)), false);
const [listed] = devices.list();
assert.equal(listed.label, 'Paired device');
const [stored] = JSON.parse(readFileSync(process.env.FOVEO_DIR + '/devices.json', 'utf8'));
assert.deepEqual(stored.scopes, ['eyes']);
assert.equal(devices.revoke(listed.id), true);
assert.equal(devices.authenticate(token), false);
