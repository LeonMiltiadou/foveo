import type { McpServer, RegisteredTool } from '@modelcontextprotocol/sdk/server/mcp.js';
import type { CallToolResult } from '@modelcontextprotocol/sdk/types.js';
import { HANDS_TOOL_DESCRIPTORS, HANDS_TOOLS, type Policy } from './generated.js';

/** `agent`: the calling MCP client's name, for the Mac's session bar. */
export type HandsToolCall = (name: string, args: unknown, agent?: string) => Promise<CallToolResult>;

/** Hands tools appear only while Hands is on and MCP clients may drive it. */
export function handsToolsVisible(policy: Policy, local: boolean): boolean {
  return policy.enabled && policy.clients === 'mcp' && (local || policy.allowRemote);
}

/**
 * Registers the generated Hands tools. Hidden tools are left out of tools/list entirely, so
 * with Hands off (the default) or in driver-only mode an agent sees only the Eyes tools.
 */
export function registerHandsTools(server: McpServer, call: HandsToolCall, visible: () => boolean, agent: () => string | undefined = () => undefined): { sync: () => void } {
  const tools: RegisteredTool[] = HANDS_TOOLS.map((tool, index) =>
    server.registerTool(
      tool.name,
      {
        title: tool.title, description: tool.description,
        // Publish local references like the Mac while retaining the original strict runtime parser.
        inputSchema: tool.input.meta(HANDS_TOOL_DESCRIPTORS[index].inputSchema),
      },
      // Re-check at call time: the policy may have changed since this list was built.
      async (args: unknown) => (tool.name === 'hands_stop' || tool.name === 'hands_end_session' || visible()
        ? call(tool.name, args, agent())
        : { isError: true, content: [{ type: 'text' as const, text: JSON.stringify({ ok: false, error: 'hands_unavailable' }) }] }),
    ));
  const sync = () => {
    const show = visible();
    for (const tool of tools) {
      if (show && !tool.enabled) tool.enable();
      else if (!show && tool.enabled) tool.disable();
    }
  };
  sync();
  return { sync };
}
