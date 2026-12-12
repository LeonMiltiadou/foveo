# Foveo

Visual context for humans and AI agents.

Pin a button in Chrome, add a note and send it to your agent. Foveo copies a short prompt like `Check Foveo batch #1 (get_pins) and fix the items.` The agent can pull the screenshot and the code context from your local inbox.

- [Chrome](packages/extension) captures elements and regions across scrolls, with selectors, component hints, computed styles, console errors and failed requests. Copy a prompt without pairing, or send annotated PNGs through MCP.
- [Mac](apps/mac) freezes the screen, keeps a floating stack of screenshots, records video and supports markup and solid redaction. The native app still builds as Stackling. Numbered pins and Send to AI in the app are coming next.
- [The local bridge](packages/mcp) already accepts desktop shots and stacks alongside Chrome batches. A desktop client can send just an annotated image and a note.
- [The website](apps/web) has a playable record shop. Click the clipped Checkout button, save a note and try Send to Agent. The demo simulates the fix locally.

## Install

Build from source until the npm and Chrome Web Store releases are available. The planned npm command is `npx -y foveo init`.

### Local setup

Use Node.js 22 and npm from the repository root.

```sh
npm ci
npm run build:all
npm run preview
```

1. In Chrome, open `chrome://extensions`, enable Developer mode and load `packages/extension/dist` unpacked. You can also download the ZIP from the preview site and unzip it first.
2. On any regular web page, press **Alt+Shift+P** (**Option+Shift+P** on Mac). Click an element or drag a box. Enter saves a note and Esc cancels. **Copy Prompt** works straight away.
3. For MCP, run `node packages/mcp/dist/cli.js init --local --dry-run` to preview the changes. Remove `--dry-run` to configure the detected agents and pair Chrome. Keep the checkout in place as the agent runs this build.
4. Reload your agent. Use **Send to Agent** and paste the copied batch prompt. The pins turn green when your agent calls `resolve_pins`.

Setup supports Claude Code, Codex, Gemini, Cursor, Windsurf, Claude Desktop and Pi. See the [CLI guide](packages/mcp/README.md) for skill installation, pairing, the desktop payload and optional webhooks.

### Mac

On macOS 14 or newer with Xcode installed, run the following from the repository root.

```sh
cd apps/mac
swift build
swift test
scripts/build.sh
```

Open `build/Stackling.app`. This build shares the existing Stackling app identity and settings.

## What gets shared

The default bridge listens on loopback and keeps batches under `~/.foveo`. An agent with access to the inbox can read screenshots and notes. Multiple open batches produce a directory first so the agent can choose the right project. Use `clear_pins` with a batch ID to delete its saved screenshots and notes. Resolving a batch keeps it on disk.

Chrome paints opaque blocks over redacted pixels before sending images. This only covers the image. Review page URLs, DOM text, console messages and notes separately before sharing. Failed request entries omit query strings, fragments, credentials, headers and bodies. An optional target webhook receives feedback only when configured and selected.

## Development

- `npm run dev` starts the web app. Its build packages the extension download. For Vercel, use the `apps/web` root and include workspace files outside that directory.
- `npm test` builds the TypeScript projects and runs the [end-to-end suite](tests/e2e). Install Chromium first with `npx playwright install --with-deps chromium`. Headless Linux also needs Xvfb.
- Follow the [QA journeys](tests/journeys) with a temporary home and a fresh Chromium profile.
- Edit the [SVG mark](packages/extension/public/icons/foveo.svg) and run `node scripts/brand.mjs` to regenerate the PNG icons, favicon and social preview.

[MIT](LICENSE)
