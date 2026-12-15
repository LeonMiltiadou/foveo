# Foveo

Visual context for humans and AI agents. Try the live interactive demo in your browser at **[usefoveo.com](https://usefoveo.com)** (no install or sign-up required).

![Foveo Pin Mode showing numbered visual pins and note popover on a live web page](release/chrome-web-store/screenshots/01-pin-mode.png)
![Foveo irreversible pixel redaction masking API secrets alongside a pin note](release/chrome-web-store/screenshots/02-redaction.png)

**How the pieces fit together:** **Foveo for Mac** is a standalone desktop capture app with a built-in MCP hub; **Foveo for Chrome** pins live web pages and works standalone via **Copy** or paired with Foveo for Mac / `npx foveo init`.

Share a screenshot from your Mac or pin part of a page in Chrome. Use your notes to ask a question, get design feedback, request a feature, or report a bug. Paste the copied prompt (for example, `Check Foveo batch #1 (get_pins).`) into chat and your agent reads the annotated screenshot and notes straight from your local inbox.

- **[Foveo for Mac](apps/mac)** freezes the screen, stacks screenshots, and picks up macOS screen recordings. Mark up a shot, cover sensitive pixels, add numbered notes, and send one image or a whole stack to your agent.
- **[Foveo for Chrome](packages/extension)** captures elements and regions across scrolls with CSS selectors, framework component hints, computed styles, console errors, and failed requests. Copy a prompt without pairing, or send annotated PNGs over MCP.
- **[Local MCP bridge & CLI](packages/mcp)** accepts both desktop shots/stacks and Chrome batches in one local `~/.foveo` inbox, and configures detected AI agents in one command.
- **Foveo Hands (opt-in preview)** lets your agent click and type in a Chrome tab or a Mac app window while you watch. It is off until you turn it on in the Chrome popup's settings or in Foveo for Mac's Settings > Hands, any move you make pauses it, and passwords and card fields are always left to you. See [SECURITY.md](SECURITY.md).
- **[Interactive demo](https://usefoveo.com)** ([source](apps/web)) plays itself once, then hands you a checkout page with three real bugs and a live API key: pin what's wrong, black out the key, **Copy** the prompt or choose **Send to agent** and watch a simulated agent read the pins, fix the code and resolve them.

## Install

**Copy works without an agent or Node.js.**

1. Choose **Get the Chrome extension** on [usefoveo.com](https://usefoveo.com/#install) and unzip the download. In Chrome, open `chrome://extensions`, turn on **Developer mode**, choose **Load unpacked**, and select the folder containing `manifest.json`.
2. On a regular web page, open Foveo and click **Start Pin Mode**. Click an element or drag a box, type a note, and press Enter. Choose **Copy** and paste the prompt and screenshot into any chat.

To build the extension yourself, use Node.js 20+ with npm. From the repository root, run `npm ci` and `npm run build:extension`, then load `packages/extension/dist` unpacked.

### Local setup

**Already have Foveo for Mac in Applications?** Open **Pair an agent** in the Chrome popup to add Foveo to Cursor or VS Code. For a Node bridge configured in your editor, [ask your agent to pair a device](packages/mcp/README.md#from-chat). **Recent AI Inbox** shows when your agent reads or resolves each batch and lets you copy the prompt again.

**Pair an AI agent (MCP).** Install Node.js 20+ and load the Chrome extension first. Run the [`foveo` package on npm](https://www.npmjs.com/package/foveo) to configure detected agents and start pairing (add `--dry-run` to preview changes):

```sh
npx foveo init
```

1. Open the private link printed in the terminal in the Chrome profile with Foveo installed. It expires in 60 seconds. For a fresh link, run `npx foveo pair`.
2. Open or reload your agent. If setup found no agents, add the printed MCP configuration to your client first.
3. Save a pin, choose **Send to agent**, and paste the copied batch prompt into chat. A small receipt follows the batch, and the pins turn green when your agent calls `resolve_pins`. If the hub is offline, **Copy** still works.

<details>
<summary>From source (contributors)</summary>

Download the [Foveo source ZIP](https://github.com/LeonMiltiadou/foveo/archive/refs/heads/main.zip) and unzip it, or use your checkout. Keep the folder in place because your agent runs the local build, and open a terminal in the source root (containing `package.json`):

```sh
npm ci
npm run build:mcp
node packages/mcp/dist/cli.js init --local --no-open
```

For a fresh pairing link from the same folder, run `node packages/mcp/dist/cli.js pair --no-open`.

</details>

**Using a remote bridge?** Open **Connection settings** in Chrome and enter its HTTPS address. Over [Tailscale Serve](packages/mcp/README.md#through-tailscale-serve), choose **Connect** to pair in one click. Otherwise [get a one-time code](packages/mcp/README.md#pair-another-device) on the bridge computer, enter it, and choose **Pair & Connect**.

Setup supports Claude Code, Codex, Gemini, Cursor, VS Code, Windsurf, Claude Desktop, Antigravity, and Pi. See the [CLI guide](packages/mcp/README.md) for skill installation, pairing, the desktop payload, and optional webhooks.

### Mac

**[Download Foveo-0.1.2.dmg](https://github.com/LeonMiltiadou/foveo/releases/download/v0.1.2/Foveo-0.1.2.dmg)** (macOS 14+ · Universal · Signed & Notarized · 7 MB)

Open the DMG, drag **Foveo.app** to **Applications**, launch Foveo, and grant Screen Recording permission when prompted. Foveo for Mac keeps your library in `~/Pictures/Foveo` by default. You can capture and annotate without connecting an agent.

**Video-to-Agent:** record your screen and Foveo picks smart keyframes you can pin and redact, with an optional voice note transcribed on your Mac.

<details>
<summary>Build from source</summary>

On macOS 14 or newer with Xcode installed, run the following from the repository root:

```sh
npm ci
npm run build:mcp
cd apps/mac
swift build
swift build -c release
swift test
scripts/build.sh
```

Then open `build/Foveo.app`.

</details>

In Foveo for Mac, open **AI & Chrome** and choose where your agent runs.

- **This Mac** lets you toggle on each installed agent. Restart the agent to load Foveo. To send from the Chrome extension too, click **Pair Browser**.
- **Remote Machine** lists **Nearby & Tailscale Machines**. If your bridge uses [Tailscale Serve](packages/mcp/README.md#through-tailscale-serve), click **Connect** beside the computer to pair in one click.

1. Press **⌃⇧A** for **Capture & Pin** and select an area. The editor opens with Pin active.
2. Click a spot, type a question or note, and press Return. Click the badge to edit or delete it, or Command-drag to move it. Press **X** to cover sensitive pixels with a solid block.
3. Click **Send to AI** on a card or in the editor. **Send All to AI** sends the expanded stack's stills oldest first, numbering pins across the batch. Add an optional note, choose a target if available, and press Return. Paste the copied prompt into your agent.

Foveo sends rendered PNGs, the first shot's app and window title when available, and your notes and pin positions. Redaction only covers pixels - review window titles and notes separately. Editable markup and pin instructions stay beside the original in hidden `.foveo` files. **Save Edits Into Image** permanently changes the image and keeps the pin instructions for later sends.

## What gets shared

The default bridge listens on loopback (`127.0.0.1`) and keeps batches under `~/.foveo`. An agent with access to the inbox can read screenshots and notes. Multiple open batches produce a directory first so the agent can choose the right project. Use `clear_pins` with a batch ID to delete its saved screenshots and notes. Resolving a batch keeps it on disk.

Chrome paints opaque blocks over redacted pixels before sending images. This only covers the image - review page URLs, DOM text, console messages, and notes separately before sharing. Failed request entries omit query strings, fragments, credentials, headers, and bodies. An optional target webhook receives feedback only when configured and selected. See [SECURITY.md](SECURITY.md) for the full threat model and vulnerability reporting instructions.

## Development

See [CONTRIBUTING.md](CONTRIBUTING.md) for the repository layout and pull request guidelines.

- `npm run dev` starts the web app. Its build packages the extension download. On Vercel, use the repository root with Node.js 22.x. Run `npm ci` and `npm run build` so both workspaces are available. Serve only `apps/web/dist`. Deploy the tested commit explicitly (automatic Git deployments are disabled in `vercel.json`).
- `npm test` builds the TypeScript projects and runs the [end-to-end suite](tests/e2e). Install Chromium first with `npx playwright install --with-deps chromium`. Headless Linux also needs Xvfb.
- In `apps/mac`, `swift test` runs against the built Node bridge on an ephemeral loopback port with a temporary store. The release build enables a hidden Dev app check that leaves the desktop and clipboard alone. Tests that must open a real window or the Hands pill are skipped locally so `swift test` stays silent; they run on CI, or with `FOVEO_VISIBLE_TESTS=1 swift test`.
- Follow the [QA journeys](tests/journeys) with a temporary home and a fresh Chromium profile.
- Edit the [SVG mark](packages/extension/public/icons/foveo.svg) and run `node scripts/brand.mjs` to regenerate the PNG icons, favicon, and social preview.

[MIT](LICENSE)
