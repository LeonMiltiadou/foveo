// MCP clients report raw handshake names. People see the product name.
const KNOWN: Array<[RegExp, string]> = [
  [/^claude[-_ ]?code/i, 'Claude Code'],
  [/^claude[-_ ]?(ai|desktop)/i, 'Claude Desktop'],
  [/cursor/i, 'Cursor'],
  [/codex/i, 'Codex'],
  [/gemini/i, 'Gemini CLI'],
  [/antigravity/i, 'Antigravity'],
  [/windsurf/i, 'Windsurf'],
  [/(visual studio code|vscode|copilot)/i, 'VS Code'],
  [/^pi\b/i, 'Pi'],
];

export function agentName(raw?: string): string {
  const name = raw?.trim();
  if (!name) return 'your agent';
  return KNOWN.find(([pattern]) => pattern.test(name))?.[1] ?? name;
}
