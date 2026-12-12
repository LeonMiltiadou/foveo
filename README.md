# Foveo

Visual context for humans and AI agents.

Pin a button in Chrome, add a note and send it to your agent. Foveo copies a short prompt like `Check Foveo batch #1 (get_pins) and fix the items.` The agent can pull the screenshot and the code context from your local inbox.

- [Chrome](packages/extension) captures elements and regions across scrolls, with selectors, component hints, computed styles, console errors and failed requests. Copy a prompt without pairing, or send annotated PNGs through MCP.
- [Foveo for Mac](apps/mac) freezes the screen, stacks screenshots and picks up macOS screen recordings. Mark up a shot, cover sensitive pixels, add numbered notes and send one image or a whole stack to your agent.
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
npm ci
npm run build:mcp
cd apps/mac
swift build
swift build -c release
swift test
scripts/build.sh
```

Open `build/Foveo.app`. Foveo has its own preferences and library in `~/Pictures/Foveo`. It leaves Stackling’s library and preferences alone. macOS has one system screenshot destination and one set of global shortcuts. Quit other apps using those shortcuts before capturing. Use **Settings → Library** to choose where native captures and recordings land.

1. Start your configured agent or run `node packages/mcp/dist/cli.js --daemon` from the repository root. **Settings → AI Bridge** reads the local pairing from `~/.foveo/config.json` when the token field is blank. For a remote bridge, enter its HTTPS URL and token, test the connection and save. Manual tokens live in Keychain.
2. Hover over a still and click **Edit**. Press **N** for Pin, click a spot, type a note and press Return. Click the badge to edit or delete it, or Command-drag to move it. Press **X** to cover sensitive pixels with a solid block.
3. Click **Send to AI** on a card or in the editor. **Send All to AI** sends the expanded stack’s stills oldest first, numbering pins across the batch. Add an optional note, choose a target if available and press Return. Paste the copied prompt into your agent.

Foveo sends rendered PNGs, the first shot’s app and window title when available, and your notes and pin positions. Redaction only covers pixels. Review window titles and notes separately. Editable markup and pin instructions stay beside the original in hidden `.foveo` files. **Save Edits Into Image** permanently changes the image and keeps the pin instructions for later sends.

The Swift suite uses the built Node bridge on an ephemeral loopback port with a temporary store. The release build enables a hidden Dev app check that leaves the desktop and clipboard alone.

## What gets shared

The default bridge listens on loopback and keeps batches under `~/.foveo`. An agent with access to the inbox can read screenshots and notes. Multiple open batches produce a directory first so the agent can choose the right project. Use `clear_pins` with a batch ID to delete its saved screenshots and notes. Resolving a batch keeps it on disk.

Chrome paints opaque blocks over redacted pixels before sending images. This only covers the image. Review page URLs, DOM text, console messages and notes separately before sharing. Failed request entries omit query strings, fragments, credentials, headers and bodies. An optional target webhook receives feedback only when configured and selected.

## Development

- `npm run dev` starts the web app. Its build packages the extension download. For Vercel, use the `apps/web` root and include workspace files outside that directory.
- `npm test` builds the TypeScript projects and runs the [end-to-end suite](tests/e2e). Install Chromium first with `npx playwright install --with-deps chromium`. Headless Linux also needs Xvfb.
- Follow the [QA journeys](tests/journeys) with a temporary home and a fresh Chromium profile.
- Edit the [SVG mark](packages/extension/public/icons/foveo.svg) and run `node scripts/brand.mjs` to regenerate the PNG icons, favicon and social preview.

[MIT](LICENSE)
