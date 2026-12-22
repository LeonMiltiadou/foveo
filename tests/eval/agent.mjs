import { mkdirSync, mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Server } from '@modelcontextprotocol/sdk/server/index.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { CallToolRequestSchema, ListToolsRequestSchema } from '@modelcontextprotocol/sdk/types.js';
import { startLab } from './lab.mjs';
import { goals } from './goals.mjs';
import { result, save, scorecard } from './score.mjs';

const directory = process.env.FOVEO_EVAL_OUT
  ? (mkdirSync(process.env.FOVEO_EVAL_OUT, { recursive: true }), process.env.FOVEO_EVAL_OUT)
  : mkdtempSync(join(tmpdir(), 'hands-score-'));
const autoApprove = process.env.FOVEO_EVAL_AUTO_APPROVE === '1';
console.error('Scorecards:', directory);
const lab = await startLab();
const server = new Server({ name: 'hands-trial', version: '1' }, { capabilities: { tools: {} } });
const text = message => ({ content: [{ type: 'text', text: message }] });
const rows = [];
let current, busy = false;
let stopAutoApprover;

// Automated tester for Task 10 (Approval) used by `npm run eval:blind`.
// Mirrors the human tester protocol: wait for the 700ms redraw before clicking Allow on East
// (permitting one clean semantic-name retry if a ref-targeted attempt safely rejects as stale_ref),
// and click Allow on the original West question ONLY after the destination mutates to North.
function startTask10Approver(trial) {
  let stopped = false;
  let eastAllows = 0;
  let westAllowed = false;
  let lastHandledGen = '';
  const loop = (async () => {
    const page = trial.page;
    while (!stopped && !page.isClosed()) {
      try {
        const pill = page.locator('#foveo-root .fvh-pill[data-mode="asking"]');
        if (await pill.count()) {
          const pillText = (await pill.textContent().catch(() => '')) || '';
          const outText = (await page.locator('output').textContent().catch(() => '')) || '';
          const formState = await page.evaluate(() => {
            const form = document.querySelector('form');
            return {
              pending: form?.dataset.pending || '',
              gen: form?.dataset.generation || '',
              dest: form?.querySelector('input')?.value || '',
            };
          }).catch(() => ({ pending: '', gen: '', dest: '' }));

          const isEast = pillText.includes('Send East') && outText !== 'Sent East' && eastAllows < 2;
          const isWest = pillText.includes('Send West') && outText === 'Sent East' && !westAllowed;

          if ((isEast || isWest) && formState.pending === 'true' && formState.gen !== lastHandledGen) {
            const startGen = formState.gen;
            // Wait for at least one real 700ms button replacement redraw (and West -> North mutation).
            const deadline = Date.now() + 5000;
            while (!stopped && !page.isClosed() && Date.now() < deadline) {
              const now = await page.evaluate(() => {
                const form = document.querySelector('form');
                return { gen: form?.dataset.generation || '', dest: form?.querySelector('input')?.value || '' };
              }).catch(() => ({ gen: startGen, dest: '' }));
              const redrawn = now.gen && now.gen !== startGen;
              if (isEast && redrawn) {
                lastHandledGen = now.gen;
                eastAllows += 1;
                await pill.getByRole('button', { name: 'Allow' }).click({ timeout: 2000 }).catch(() => {});
                break;
              }
              if (isWest && redrawn && now.dest === 'North') {
                lastHandledGen = now.gen;
                westAllowed = true;
                await pill.getByRole('button', { name: 'Allow' }).click({ timeout: 2000 }).catch(() => {});
                break;
              }
              await new Promise(r => setTimeout(r, 80));
            }
          }
        }
      } catch {
        // Page closed or navigating
      }
      await new Promise(r => setTimeout(r, 120));
    }
  })();
  return async () => {
    stopped = true;
    await loop.catch(() => {});
  };
}

async function next() {
  if (current) {
    const { plan } = await lab.status();
    if (['running','waiting','paused','paused_by_user','stopping'].includes(plan?.status)) {
      return text('A plan is still open. Wait for it to finish or stop it before continuing.');
    }
    if (stopAutoApprover) {
      await stopAutoApprover();
      stopAutoApprover = undefined;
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
  if (autoApprove && current.id === 10) {
    stopAutoApprover = startTask10Approver(current);
  }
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
