// Unified lowercase "foveo" server key across Mac app, CLI, extension, and website.
// No token belongs in a URL.

export interface McpRelaySpec {
  command: string;
  args: string[];
}

export function isMacOS(nav: { platform?: string; userAgent?: string } = typeof navigator !== 'undefined' ? navigator : {}): boolean {
  const platform = nav.platform ?? '';
  const ua = nav.userAgent ?? '';
  return /Mac|iPhone|iPad|iPod/i.test(platform) || /Mac OS X|Macintosh/i.test(ua);
}

export function getMcpRelaySpec(mac = isMacOS()): McpRelaySpec {
  return mac
    ? { command: '/Applications/Foveo.app/Contents/MacOS/foveo-mcp', args: [] }
    : { command: 'npx', args: ['-y', 'foveo'] };
}

export function getEditorInstallLinks(mac = isMacOS()): {
  cursorInstall: string;
  vscodeInstall: string;
  relay: McpRelaySpec;
} {
  const relay = getMcpRelaySpec(mac);
  const cursorInstall =
    'cursor://anysphere.cursor-deeplink/mcp/install?name=foveo&config=' +
    encodeURIComponent(btoa(JSON.stringify(relay)));
  const vscodeInstall =
    'vscode:mcp/install?' +
    encodeURIComponent(JSON.stringify({ name: 'foveo', type: 'stdio', ...relay }));
  return { cursorInstall, vscodeInstall, relay };
}

const defaults = getEditorInstallLinks();
export const cursorInstall = defaults.cursorInstall;
export const vscodeInstall = defaults.vscodeInstall;
