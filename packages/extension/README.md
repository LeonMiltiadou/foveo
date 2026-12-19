# Foveo for Chrome

Manifest V3 Chrome extension for live webpage pinning, irreversible pixel redaction, and DOM/component inspection.

Use **Copy** standalone with zero setup, or pair with **Foveo for Mac** or `npx foveo init` to send annotated PNG screenshots directly to your AI coding agent over MCP.

## Build & Load Unpacked

From the repository root with Node.js 20+:

```sh
npm ci
npm run build:extension
```

1. Open `chrome://extensions` and enable **Developer mode**.
2. Click **Load unpacked** and select `packages/extension/dist`.
3. Open any regular web page, click the Foveo toolbar icon, and choose **Start Pin Mode**. The popup shows your assigned keys if you have a shortcut. Set or change it in `chrome://extensions/shortcuts`.
