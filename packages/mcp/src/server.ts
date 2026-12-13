import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import type { CallToolResult } from '@modelcontextprotocol/sdk/types.js';
import { z } from 'zod';
import { pairingTarget, type PairingManager } from './pairing.js';
import { SERVER_VERSION } from './config.js';
import { normalizeBatchId, type PinStore } from './store.js';
import type { BatchRecord, BatchSummary, PinRecord } from './types.js';

export function formatOpenBatchesDirectory(batches: BatchSummary[]): string {
  const lines: string[] = [
    `Found ${batches.length} open pin batches. Call \`get_pins({ batchId: "#<n>" })\` for the batch matching your current project (or ask the user which \`#id\` to work on if ambiguous).`,
    '',
  ];

  for (const batch of batches) {
    const titlePart = batch.title ? `${batch.title} ` : '';
    const targetPart = batch.targetName ? ` · Target: \`${batch.targetName}\`` : '';
    const countPart = batch.shotStatus ? "desktop capture" : `${batch.openCount} open pin${batch.openCount === 1 ? '' : 's'}`;
    lines.push(
      `- **${batch.id}** - ${titlePart}(\`${batch.origin}\` · ${batch.url}) · ${countPart}${targetPart} · Preview: ${JSON.stringify(batch.previewNote)}`,
    );
  }

  lines.push(
    '',
    'Screenshots are omitted from this directory so projects stay isolated. Fetch a single batch with `get_pins({ batchId: "#<n>" })` to inspect its context and annotated screenshots.',
  );

  return lines.join('\n');
}

export function formatPinsForAgent(pins: PinRecord[], batches: Record<string, BatchRecord> = {}): string {
  const desktop = Object.values(batches).filter(b => b.source === 'desktop');
  if (pins.length === 0 && !desktop.length) {
    return 'No matching pins found. Send a desktop capture or pin a page in Foveo for Chrome.';
  }

  // Group pins by batchId (or URL for legacy pins) so every batch stays cleanly labeled
  const groups = new Map<string, { batchId?: string; url: string; pins: PinRecord[] }>();
  for (const pin of pins) {
    const normalizedBatch = normalizeBatchId(pin.batchId);
    const key = normalizedBatch ? `batch:${normalizedBatch}` : `url:${pin.url}`;
    let group = groups.get(key);
    if (!group) {
      group = { batchId: normalizedBatch, url: pin.url, pins: [] };
      groups.set(key, group);
    }
    group.pins.push(pin);
  }

  const distinctBatchIds = Array.from(
    new Set([...Object.keys(batches), ...pins.map((p) => normalizeBatchId(p.batchId)).filter((id): id is string => Boolean(id))]),
  );
  const singleBatchId = distinctBatchIds.length === 1 ? distinctBatchIds[0] : undefined;

  const sections: string[] = [];
  sections.push(
    !pins.length
      ? 'Desktop feedback without numbered pins.'
      : singleBatchId
      ? `Found ${pins.length} pin${pins.length === 1 ? '' : 's'} in Batch ${singleBatchId}.`
      : `Found ${pins.length} pin${pins.length === 1 ? '' : 's'}.`,
  );

  for (const batch of desktop) {
    const lines = [
      `## Batch ${batch.id} - Desktop (${batch.url})`,
      `App: ${batch.appName || 'Mac'}`,
      batch.windowTitle && `Window: ${batch.windowTitle}`,
      batch.batchNote && `Batch note: ${batch.batchNote}`,
      batch.shotStatus && `Status: ${batch.shotStatus} ${batch.resolution ?? ''}`,
      batch.targetName && `Target: ${batch.targetName}`,
    ];
    sections.push(lines.filter(Boolean).join('\n'));
    for (const pin of groups.get('batch:' + batch.id)?.pins ?? []) {
      const details = [
        `### Pin #${pin.number} (${pin.id}) · Frame ${(pin.captureIndex ?? 0) + 1} · ${pin.status}`,
        pin.note, pin.resolution,
        pin.x !== undefined && `x=${pin.x}`, pin.y !== undefined && `y=${pin.y}`,
        pin.bounds && `Bounds: ${JSON.stringify(pin.bounds)}`,
      ];
      sections.push(details.filter(Boolean).join('\n'));
    }
  }

  for (const group of groups.values()) {
    if (group.batchId && batches[group.batchId]?.source === 'desktop') continue;
    const pagePins = group.pins;
    const sample = pagePins[0];
    const batchMeta = group.batchId ? batches[group.batchId] : undefined;
    const headingPrefix = group.batchId ? `Batch ${group.batchId} - ` : 'Page: ';
    const headerLines: string[] = [
      `## ${headingPrefix}${sample.title ? `${sample.title} (${group.url})` : group.url}`,
      `Viewport: ${sample.viewport.width}x${sample.viewport.height} @ ${sample.viewport.dpr}x DPR`,
    ];
    if (batchMeta?.targetName) {
      headerLines.push(`Target: ${batchMeta.targetName}`);
    }

    // Deduplicate console errors across pins from the same group
    const seenErrors = new Set<string>();
    const uniqueErrors: string[] = [];
    for (const pin of pagePins) {
      for (const err of pin.consoleErrors || []) {
        const key = `${err.type}:${err.message}`;
        if (!seenErrors.has(key)) {
          seenErrors.add(key);
          uniqueErrors.push(`[${err.type}] ${err.message}`);
        }
      }
    }
    if (uniqueErrors.length > 0) {
      headerLines.push('Console errors:');
      for (const errLine of uniqueErrors.slice(0, 10)) {
        headerLines.push(`- ${errLine}`);
      }
    }

    if (sample.networkErrors?.length) {
      headerLines.push('Failed network requests:');
      for (const { method, urlPath, status } of sample.networkErrors) {
        headerLines.push(`- ${method} ${urlPath} (${status || 'network failure'})`);
      }
    }

    sections.push(headerLines.join('\n'));

    const sorted = [...pagePins].sort((a, b) => a.number - b.number || a.createdAt.localeCompare(b.createdAt));
    for (const pin of sorted) {
      const el = pin.element;
      if (!el) continue;
      const lines: string[] = [];
      const statusSuffix = pin.status === 'resolved' ? ` [RESOLVED${pin.resolution ? `: ${pin.resolution}` : ''}]` : '';
      lines.push(`### Pin #${pin.number} (${pin.id})${statusSuffix}`);
      lines.push(`- **Note:** ${pin.note || '(no note provided)'}`);
      if (pin.kind === 'region') {
        const { x, y, width, height } = el.boundingBox;
        lines.push(`- **Region:** ${width} × ${height} px at viewport (${x}, ${y}), page (${x + (pin.scrollX ?? 0)}, ${y + (pin.scrollY ?? 0)})`);
        for (const item of el.elements?.slice(0, 5) ?? []) {
          const component = item.componentName ? ` · ${item.componentName}` : '';
          lines.push(`  - \`${item.selector}\`${component}${item.text ? ' · ' + JSON.stringify(item.text) : ''}`);
        }
        sections.push(lines.join('\n'));
        continue;
      }
      lines.push(`- **Selector:** \`${el.selector}\``);

      if (el.componentName) {
        const sourceLoc = el.debugSource?.fileName
          ? ` (${el.debugSource.fileName}${el.debugSource.lineNumber ? `:${el.debugSource.lineNumber}` : ''})`
          : '';
        lines.push(`- **Component:** \`${el.componentName}\`${sourceLoc}`);
      }

      const classList = el.classes.length > 0 ? `.${el.classes.join('.')}` : '';
      lines.push(`- **Element:** \`<${el.tag}${el.id ? `#${el.id}` : ''}${classList}>\``);
      lines.push(
        `- **Bounding box:** x=${Math.round(el.boundingBox.x)}, y=${Math.round(el.boundingBox.y)}, w=${Math.round(el.boundingBox.width)}, h=${Math.round(el.boundingBox.height)}`,
      );

      if (el.text) {
        lines.push(`- **Text:** ${JSON.stringify(el.text)}`);
      }

      const styleEntries = Object.entries(el.computedStyles || {}).filter(([, val]) => Boolean(val));
      if (styleEntries.length > 0) {
        const styleStr = styleEntries.map(([k, v]) => `${k}: ${v}`).join('; ');
        lines.push(`- **Computed styles:** ${styleStr}`);
      }

      if (el.outerHtml) {
        lines.push(`- **HTML snippet:**\n\`\`\`html\n${el.outerHtml}\n\`\`\``);
      }

      sections.push(lines.join('\n'));
    }
  }

  if (singleBatchId) {
    sections.push(
      `After answering the question or completing the request, call \`resolve_pins({ batchId: ${JSON.stringify(singleBatchId)}, resolution: "..." })\` (or pass specific \`pinIds\`) to mark the batch resolved without touching other projects' batches.`,
    );
  } else {
    sections.push(
      'After answering the question or completing the request, call `resolve_pins` with the matching `batchId` (e.g. `batchId: "#1"`) or specific `pinIds` and a short `resolution` note so other projects\' batches stay untouched.',
    );
  }

  return sections.join('\n\n');
}

export function createToolHandlers(store: PinStore, reader: () => string = () => 'AI agent') {
  return {
    getPins(args: {
      batchId?: string;
      status?: 'open' | 'resolved' | 'all';
      url?: string;
      includeScreenshot?: boolean;
    }): CallToolResult {
      const status = args.status ?? 'open';
      const includeScreenshot = args.includeScreenshot ?? true;
      let batchId = normalizeBatchId(args.batchId);
      const urlFilter = args.url?.trim() || undefined;
      const hasFilter = Boolean(batchId || urlFilter);

      // Multi-project protection: when unfiltered on open pins, return a directory if 2+ batches are open
      if (!hasFilter && status === 'open') {
        const openBatches = store.getBatchSummaries('open');
        if (openBatches.length === 0) {
          return {
            content: [{ type: 'text', text: formatPinsForAgent([]) }],
          };
        }
        if (openBatches.length >= 2) {
          return {
            content: [{ type: 'text', text: formatOpenBatchesDirectory(openBatches) }],
          };
        }
        batchId = openBatches[0].id;
      }

      const { pins, captures, batches } = store.getPins({ status, url: urlFilter, batchId });

      const report = { type: 'text' as const, text: formatPinsForAgent(pins, batches) };
      const content: CallToolResult['content'] = [report];
      if (includeScreenshot) {
        for (const capture of captures) {
          const data = store.readCaptureBase64(capture);
          if (!data) continue;
          const matching = pins.filter(pin => pin.captureIds?.includes(capture.id) || pin.captureId === capture.id);
          const numbers = capture.pinNumbers ?? matching.map(p => p.number);
          const batch = capture.batchId ?? matching[0]?.batchId;
          const label = numbers.length ? ': ' + numbers.map(n => 'Pin #' + n).join(', ') : '';
          report.text += `\n\nScreenshot ${content.length}${batch ? ' (Batch ' + batch + ')' : ''}${label}`;
          content.push({ type: 'image', data, mimeType: capture.mimeType });
        }
      }

      const open = new Set(pins.filter(pin => pin.status === 'open' && pin.batchId).map(pin => pin.batchId!));
      for (const batch of Object.values(batches)) {
        if (batch.shotStatus === 'open') open.add(batch.id);
      }
      store.markRead(open, reader());
      return { content, structuredContent: {
        batches: Object.values(batches), pins,
        captures: captures.map(({ id, batchId, pinNumbers }) => ({ id, batchId, pinNumbers })),
      } };
    },

    resolvePins(args: {
      batchId?: string;
      pinIds?: string[];
      all?: boolean;
      resolution?: string;
    }): CallToolResult {
      const batchId = normalizeBatchId(args.batchId);
      const hasPinIds = Boolean(args.pinIds && args.pinIds.length > 0);
      if (args.all && (batchId || hasPinIds)) {
        return {
          isError: true,
          content: [
            {
              type: 'text',
              text: 'Do not combine `all: true` with `batchId` or `pinIds`. Pass only one scope.',
            },
          ],
        };
      }
      if (!args.all && !batchId && !hasPinIds) {
        return {
          isError: true,
          content: [
            {
              type: 'text',
              text: 'Provide `batchId` (e.g. "#4"), `pinIds` (array of pin IDs), or set `all: true`.',
            },
          ],
        };
      }

      const result = store.resolvePins({
        batchId,
        pinIds: args.pinIds,
        all: args.all,
        resolution: args.resolution,
      });

      const batchSuffix = !args.all && result.batchId ? ` in batch ${result.batchId}` : '';
      const summary = result.resolvedShots
        ? `Resolved ${result.resolvedShots} desktop submission${result.resolvedShots === 1 ? '' : 's'}${batchSuffix}.` +
          (result.resolvedIds.length ? ` Resolved ${result.resolvedIds.length} pins.` : '')
        : result.resolvedIds.length === 0
          ? `No open pins matched${batchSuffix}. Remaining open pins: ${result.remainingOpen}.`
          : `Resolved ${result.resolvedIds.length} pin${result.resolvedIds.length === 1 ? '' : 's'}${batchSuffix} (${result.resolvedIds.join(', ')}). Remaining open pins: ${result.remainingOpen}.`;

      return {
        content: [{ type: 'text', text: summary }],
      };
    },

    clearPins(args: { batchId?: string } = {}): CallToolResult {
      if (args.batchId !== undefined && !normalizeBatchId(args.batchId)) {
        return {
          isError: true,
          content: [
            {
              type: 'text',
              text: '`batchId` must not be empty. Pass a batch ID like "#4", or omit `batchId` to clear all stored pins.',
            },
          ],
        };
      }
      const batchId = normalizeBatchId(args.batchId);
      const result = store.clearPins({ batchId });
      const scope = result.batchId ? ` from batch ${result.batchId}` : '';
      return {
        content: [
          {
            type: 'text',
            text: `Cleared ${result.clearedPins} pin${result.clearedPins === 1 ? '' : 's'} and ${result.clearedCaptures} screenshot capture${result.clearedCaptures === 1 ? '' : 's'}${scope}.`,
          },
        ],
      };
    },
  };
}

export type PairDevice = (args: { label?: string; publicUrl?: string }) => Promise<CallToolResult>;

export function devicePairing(pairing: PairingManager, defaultUrl: string): PairDevice {
  return async ({ label, publicUrl }) => {
    const url = pairingTarget(publicUrl ?? defaultUrl);
    const { code, nonce } = pairing.inviteDevice(label?.trim() || 'New device', url);
    return { content: [{ type: 'text', text: [
      'Choose one option within 60 seconds. This invitation works once. Keep it private.',
      `Mac: foveo://pair?url=${encodeURIComponent(url)}&code=${code}`,
      `Code: ${code} (bridge: ${url})`,
      `Chrome: ${url}/pair#${nonce}`,
    ].join('\n') }] };
  };
}

export function createPinMcpServer(store: PinStore, options: {
  pairDevice?: PairDevice;
  reader?: () => string | undefined;
} = {}): McpServer {
  const server = new McpServer({
    name: 'foveo',
    version: SERVER_VERSION,
  });

  const handlers = createToolHandlers(store, () =>
    options.reader?.() || server.server.getClientVersion()?.name.trim().slice(0, 100) || 'AI agent');

  if (options.pairDevice) server.registerTool(
    'pair_device',
    {
      title: 'Pair a device with Foveo',
      description: 'Only when the user asks to pair a device, create one private invitation valid for 60 seconds.',
      inputSchema: {
        label: z.string().trim().max(80).regex(/^[^\p{Cc}\p{Cf}]*$/u).optional(),
        publicUrl: z.string().max(2048).optional().describe('Trusted HTTPS or loopback bridge URL'),
      },
    },
    options.pairDevice,
  );

  server.registerTool(
    'get_pins',
    {
      title: 'Get Foveo UI pins',
      description:
        'Retrieve Foveo desktop stacks (including shots without pins), app, window and notes, or Chrome feedback with DOM selectors, React/Vue/Svelte component hints, computed styles, regions, console errors, failed requests, and annotated screenshots. Use the notes to distinguish questions, design reviews, feature requests and bug fixes. Pass batchId (e.g. "#4" or "4") when working across multiple projects or chats.',
      inputSchema: {
        batchId: z
          .string()
          .optional()
          .describe('Optional batch ID filter (e.g. "#4" or "4"). Recommended when multiple batches are open.'),
        status: z.enum(['open', 'resolved', 'all']).optional().describe('Filter pins by status (default: "open")'),
        url: z.string().optional().describe('Optional page URL substring filter'),
        includeScreenshot: z
          .boolean()
          .optional()
          .describe('Include annotated PNG screenshots as image blocks (default: true)'),
      },
    },
    async (args) => handlers.getPins(args),
  );

  server.registerTool(
    'resolve_pins',
    {
      title: 'Resolve UI pins',
      description:
        'Mark a desktop capture or batch of pins (recommended via batchId), specific pinIds, or all open pins as resolved after answering the question or completing the request, with a short resolution note reflected in the Chrome extension.',
      inputSchema: {
        batchId: z
          .string()
          .optional()
          .describe('Batch ID to mark resolved (e.g. "#4" or "4"). Resolves only open pins in that batch.'),
        pinIds: z.array(z.string()).optional().describe('Specific pin IDs to mark resolved'),
        all: z.boolean().optional().describe('Mark all open pins across all batches as resolved'),
        resolution: z.string().optional().describe('Short summary of what was fixed'),
      },
    },
    async (args) => handlers.resolvePins(args),
  );

  server.registerTool(
    'clear_pins',
    {
      title: 'Clear stored pins',
      description:
        'Remove a specific batch (by batchId) or all stored pins and cached screenshot captures from the local Foveo store.',
      inputSchema: {
        batchId: z
          .string()
          .optional()
          .describe('Optional batch ID to clear (e.g. "#4" or "4"). Omit to clear all stored pins and screenshots.'),
      },
    },
    async (args) => handlers.clearPins(args),
  );

  return server;
}
