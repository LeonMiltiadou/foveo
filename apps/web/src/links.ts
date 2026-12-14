import extensionZip from '../../../packages/extension/foveo-extension.zip?url';

export const repo = 'https://github.com/LeonMiltiadou/foveo';
export const macDownload = 'https://github.com/LeonMiltiadou/foveo/releases/download/v0.1.2/Foveo-0.1.2.dmg';
export const macMeta = 'Foveo-0.1.2.dmg · 7 MB · Universal · Notarized';
export const npmPackage = 'https://www.npmjs.com/package/foveo';
export const setupCommand = 'npx foveo init';
export const siteUrl = 'https://usefoveo.com/';
export { extensionZip };

// The real shortcuts: Capture & Pin is registered in apps/mac/Sources/FoveoKit/HotKeys.swift,
// Pin Mode in the extension manifest's commands.
export const macShortcut = ['⌃', '⇧', 'A'];
export const chromeShortcut = { mac: '⌥⇧P', other: 'Alt+Shift+P' };
