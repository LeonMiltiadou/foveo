import { mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Server } from '@modelcontextprotocol/sdk/server/index.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { CallToolRequestSchema, ListToolsRequestSchema } from '@modelcontextprotocol/sdk/types.js';
import { startLab } from './lab.mjs';
import { goals } from './goals.mjs';
import { result, save, scorecard } from './score.mjs';

const directory = mkdtempSync(join(tmpdir(), 'hands-score-'));
console.error('Scorecards:', directory);
const lab = await startLab();
const server = new Server({ name: 'hands-trial', version: '1' }, { capabilities: { tools: {} } });
const text = message => ({ content: [{ type: 'text', text: message }] });
const rows = [];
let current, busy = false;

async function next() {
  if (current) {
    const { plan } = await lab.status();
    if (['running','waiting','paused','paused_by_user','stopping'].includes(plan?.status)) {
      return text('A plan is still open. Wait for it to finish or stop it before continuing.');
    }
    rows.push(await result(current));
    await current.close();
    current = undefined;
  }
  // Retry both writes before opening another goal or acknowledging completion.
  if (rows.length) save(directory, scorecard(rows));
  if (rows.length === goals.length) {
    await lab.close();
    return text('Trial complete.');
  }
  current = await lab.open(rows.length + 1);
  return text(goals[rows.length]);
}

try {
  const { tools } = await lab.mcp.listTools();
  const allowed = tools.filter(tool => ['hands_look','hands_run','hands_status','hands_stop'].includes(tool.name));
  if (allowed.length !== 4) throw Error('Hands tools unavailable');
  server.setRequestHandler(ListToolsRequestSchema, () => ({ tools: [...allowed, {
    name: 'next_goal', description: 'Finish the current task, if any, and open the next task.',
    inputSchema: { type: 'object', properties: {}, additionalProperties: false },
  }] }));
  server.setRequestHandler(CallToolRequestSchema, async ({ params }) => {
    if (busy) return text('Use one tool at a time.');
    busy = true;
    try {
      if (params.name === 'next_goal') return await next();
      if (!current || !allowed.some(tool => tool.name === params.name)) return text('No active task or unknown tool.');
      return await current.call(params.name, params.arguments);
    } catch (error) {
      if (current) current.error = true;
      console.error('Trial error:', error.name);
      return { ...text('Trial error. Tell the tester.'), isError: true };
    } finally {
      busy = false;
    }
  });
  const close = () => lab.close();
  process.stdin.once('end', close);
  process.once('SIGINT', close);
  process.once('SIGTERM', close);
  await server.connect(new StdioServerTransport());
} catch (error) {
  await lab.close();
  throw error;
}
