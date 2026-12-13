# Foveo

Visual context for humans and AI agents.

Pin a button in Chrome, add a note and send it to your agent. Foveo copies a short prompt like `Check Foveo batch #1 (get_pins) and fix the items.` The agent can pull the screenshot and the code context from your local inbox.

- [Chrome](packages/extension) captures elements and regions across scrolls, with selectors, component hints, computed styles, console errors and failed requests. Copy a prompt without pairing, or send annotated PNGs through MCP.
- [Foveo for Mac](apps/mac) freezes the screen, stacks screenshots and picks up macOS screen recordings. Mark up a shot, cover sensitive pixels, add numbered notes and send one image or a whole stack to your agent.
- [The local bridge](packages/mcp) already accepts desktop shots and stacks alongside Chrome batches. A desktop client can send just an annotated image and a note.
- [The website](apps/web) has a playable record shop. Click the clipped Checkout button, save a note and try Send to Agent. The demo simulates the fix locally.

## Install

**Copy Prompt works without an agent or Node.js.**

1. Choose **Get the Chrome extension** on the Foveo site and unzip the download. In Chrome, open `chrome://extensions`, turn on **Developer mode**, choose **Load unpacked** and select the folder containing `manifest.json`.
2. On a regular web page, open Foveo and click **Start Pin Mode**. Click an element or drag a box, type a note and press Enter. Choose **Copy Prompt** and paste it into any chat.

To build the extension yourself, use Node.js 22 with npm. From the repository root, run `npm ci` and `npm run build:extension`, then load `packages/extension/dist` unpacked.

### Local setup

**Already have Foveo in Applications?** Open **Pair an agent** in the Chrome popup to add Foveo to Cursor or VS Code. For a Node bridge configured in your editor, [ask your agent to pair a device](packages/mcp/README.md#from-chat). **Recent AI Inbox** shows when your agent reads or resolves each batch and lets you copy the prompt again.

**Optional pairing from source.** Install Node.js 22 with npm and load the extension first. Download the [Foveo source ZIP](https://github.com/LeonMiltiadou/foveo/archive/refs/heads/main.zip) and unzip it, or use your checkout. Keep the source folder in place because your agent runs this build.

Open a terminal in the source folder containing the root `package.json` and `package-lock.json`. These commands build the local bridge and configure detected agents. To preview changes, add `--dry-run` to the last command.

```sh
npm ci
npm run build:mcp
node packages/mcp/dist/cli.js init --local --no-open
```

1. Open the private link printed in the terminal in the Chrome profile with Foveo installed. It expires in 60 seconds. For a fresh link, run `node packages/mcp/dist/cli.js pair --no-open` from the same folder.
2. Open or reload your agent. If setup found no agents, add the printed MCP configuration to your client first.
3. Save a pin, choose **Send to Agent** and paste the copied batch prompt into chat. The pins turn green when your agent calls `resolve_pins`. If the agent is offline, **Copy instead** still works.

**Using a remote bridge?** [Get a one-time code](packages/mcp/README.md#pair-another-device) on the bridge computer. In Chrome, open **Manual / Remote HTTPS bridge**, enter the HTTPS address and code, then choose **Pair & Connect**.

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

1. Open **Setup Guide…** from the menu bar to enable Screen Recording. AI setup is optional. In the guide or **Settings → Connect AI**, click **Copy Setup Command**. Run them from the source root and restart your agent. The Mac setup uses `--no-pair` to skip Chrome pairing. Foveo reads `~/.foveo/config.json` automatically. For a remote connection, expand **Remote machine (Advanced)**, enter its HTTPS address and access token, then click **Save & Connect**. Foveo checks the connection before saving the token in Keychain.
2. Hover over a still and click **Edit**. Press **N** for Pin, click a spot, type a note and press Return. Click the badge to edit or delete it, or Command-drag to move it. Press **X** to cover sensitive pixels with a solid block.
3. Click **Send to AI** on a card or in the editor. **Send All to AI** sends the expanded stack’s stills oldest first, numbering pins across the batch. Add an optional note, choose a target if available and press Return. Paste the copied prompt into your agent.

Foveo sends rendered PNGs, the first shot’s app and window title when available, and your notes and pin positions. Redaction only covers pixels. Review window titles and notes separately. Editable markup and pin instructions stay beside the original in hidden `.foveo` files. **Save Edits Into Image** permanently changes the image and keeps the pin instructions for later sends.

The Swift suite uses the built Node bridge on an ephemeral loopback port with a temporary store. The release build enables a hidden Dev app check that leaves the desktop and clipboard alone.

## What gets shared

The default bridge listens on loopback and keeps batches under `~/.foveo`. An agent with access to the inbox can read screenshots and notes. Multiple open batches produce a directory first so the agent can choose the right project. Use `clear_pins` with a batch ID to delete its saved screenshots and notes. Resolving a batch keeps it on disk.

Chrome paints opaque blocks over redacted pixels before sending images. This only covers the image. Review page URLs, DOM text, console messages and notes separately before sharing. Failed request entries omit query strings, fragments, credentials, headers and bodies. An optional target webhook receives feedback only when configured and selected.

## Development

- `npm run dev` starts the web app. Its build packages the extension download. On Vercel, use the repository root with Node.js 22.x. Run `npm ci` and `npm run build` so both workspaces are available. Serve only `apps/web/dist`. Deploy the tested commit explicitly. Automatic Git deployments are disabled in `vercel.json`.
- `npm test` builds the TypeScript projects and runs the [end-to-end suite](tests/e2e). Install Chromium first with `npx playwright install --with-deps chromium`. Headless Linux also needs Xvfb.
- Follow the [QA journeys](tests/journeys) with a temporary home and a fresh Chromium profile.
- Edit the [SVG mark](packages/extension/public/icons/foveo.svg) and run `node scripts/brand.mjs` to regenerate the PNG icons, favicon and social preview.

[MIT](LICENSE)
