// Both surfaces use the installed Mac app's stdio relay. No token belongs in a URL.
const relay = { command: '/Applications/Foveo.app/Contents/MacOS/Foveo', args: ['--mcp-stdio'] };
export const cursorInstall = 'cursor://anysphere.cursor-deeplink/mcp/install?name=Foveo&config=' +
  encodeURIComponent(btoa(JSON.stringify(relay)));
export const vscodeInstall = 'vscode:mcp/install?' +
  encodeURIComponent(JSON.stringify({ name: 'Foveo', type: 'stdio', ...relay }));
