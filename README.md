# Foveo

**[Get the Chrome ZIP](https://usefoveo.com/#install)** to copy an annotated screenshot without an account, Node.js or an agent. The [interactive demo](https://usefoveo.com/#demo) lets you try pinning and copy a text prompt before installing anything.

![Foveo Pin Mode showing numbered visual pins and note popover on a live web page](release/chrome-web-store/screenshots/01-pin-mode.png)
![Foveo irreversible pixel redaction masking API secrets alongside a pin note](release/chrome-web-store/screenshots/02-redaction.png)

Use **Copy** for a chat or document. With **Send to agent**, Foveo saves your screenshot and notes in a paired inbox. Paste the short batch prompt into your connected agent to retrieve them.

- **[Foveo for Mac](apps/mac)** freezes the screen, stacks screenshots, and picks up macOS screen recordings. Mark up a shot, cover sensitive pixels, add numbered notes, and send one image or a whole stack to your agent.
- **[Foveo for Chrome](packages/extension)** captures elements and regions across scrolls with CSS selectors, framework component hints, computed styles, console errors, and failed requests. Copy a prompt without pairing, or send annotated PNGs over MCP.
- **[Local MCP bridge & CLI](packages/mcp)** accepts both desktop shots/stacks and Chrome batches in one local `~/.foveo` inbox, and sets up detected AI agents in one command (`npx foveo init`).
- **[Foveo Hands (`v0.2.0`)](#foveo-hands)** lets your connected agent drive Chrome tabs and native Mac apps directly — **Promptless** by default, quietly in background tabs and native AX controls, with a frosted coral Live HUD (expandable 6-step drawer + inline Pause/Skip steering), Apple Vision OCR label hints for unnamed Mac controls, and **Unified Connect** with one-click `/sample` verification. Silent secret redaction and **Esc ×2** takeover are built in with zero friction.

## Install

### Copy your first screenshot

1. Choose **Get the Chrome extension** on [usefoveo.com](https://usefoveo.com/#install) and unzip it into a folder you can keep. In Chrome, open `chrome://extensions`, turn on **Developer mode**, choose **Load unpacked**, and select the folder containing `manifest.json`.
2. On a regular web page, open Foveo and click **Start Pin Mode**. Click an element or drag a box, type a note, and press Enter. Cover sensitive details with **Redact**, then choose **Copy**.
3. Look for **Copied prompt + screenshot**. Paste into a chat or document that accepts images. **Copied prompt** alone means text only. Try an HTTPS page, check clipboard access and copy the new pin before scrolling away. Some apps paste only one format.

To build the extension yourself, use Node.js 20+ with npm. From the repository root, run `npm ci` and `npm run build:extension`, then load `packages/extension/dist` unpacked.

### Local setup

**Using Foveo for Mac?** In **Settings → Connections**, enable your agent, restart it and choose **Pair Browser** for Chrome. The Mac app includes the hub. Skip the Node setup below.

**Pair an AI agent (MCP).** Install Node.js 20+ and load the Chrome extension first. Run the [`foveo` package on npm](https://www.npmjs.com/package/foveo) to configure detected agents and start pairing (add `--dry-run` to preview changes):

```sh
npx foveo init
```

1. Open the private link printed in the terminal in the Chrome profile with Foveo installed. The local setup link lasts 5 minutes. For a fresh link, run `npx foveo pair`.
2. Open or reload your agent. If setup found no agents, add the printed server entry in your client’s MCP settings first. The temporary pairing server closes after setup. Run your configured agent to start the hub and check it with `npx foveo status`.
3. Save a pin, choose **Send to agent**, and paste the copied batch prompt into chat. A small receipt follows the batch, and the pins turn green when your agent calls `resolve_pins`. If the hub is offline, **Copy** still works.

### Foveo Hands

Turn on **Hands** in Foveo Studio on Mac or in the Chrome popup once you want your agent to click, fill, scroll, and draw directly alongside your visual pins.

- **Fast, effortless driving by default:** Hands runs **Promptless** out of the box (with opt-in **Confirm risky** for destructive/external actions and **Strict** for submits, non-allowlisted menus, and built-in ask-first apps in Studio > Hands).
- **Quiet background tabs & native AX:** standard text inputs, checkboxes, radios, native selects, and verified AX controls update quietly without stealing your active tab or window. Controls that still need foreground access include keystroke-sensitive or rich-text editors, keyboard shortcuts, canvas/drag/pixel gestures, browser controls that require trusted user activation, and native controls without writable AX actions.
- **Unified Connect:** `foveo pair --connect` (or **Connect** in Mac Studio) pairs Eyes (captures) and Hands (control) with independent grants and verifies readiness on a harmless local `/sample` page. Revoking one grant keeps the other working.
- **Frosted coral Live HUD & Vision hints:** a click-through active-window halo and compact frosted coral pill show live progress, expand to a 6-step drawer, and let you send an inline steer note on Pause or Skip. On Mac, local Apple Vision OCR supplies candidate hints for unnamed buttons.
- **Built-in bonuses, zero friction:** recognized password, one-time code, and payment card fields are masked and left to you based on field metadata (input type, autocomplete hints, and recognized English labels — always review sensitive or custom-labeled content before sharing), and pressing **Esc twice** (or moving/clicking into the target) hands control straight back.

### Compatibility

`v0.2.0` aligns the [Mac app](#mac), Chrome extension, and [npm package](https://www.npmjs.com/package/foveo) across Eyes pins, Unified Connect, and Hands. Existing `0.1.2` pairings stay intact on upgrade. See [SECURITY.md](SECURITY.md) for the full local-first architecture.

- Check **About Foveo** on Mac, `chrome://extensions` in the profile you use, and `npx foveo --version` (or `foveo status --json`) for the CLI.
- For Hands, turn on **Hands** in Chrome’s Foveo settings or in Foveo Studio on Mac, or connect both grants together with `foveo pair --connect`.
- To update an unpacked extension, replace the files **in the same folder**, click **Reload** in `chrome://extensions`, then refresh your page. Keep the same Chrome profile and hub data — existing Eyes pairing and Hands opt-in stay intact.

<details>
<summary>From source (contributors)</summary>

Download the [Foveo source ZIP](https://github.com/LeonMiltiadou/foveo/archive/refs/heads/main.zip) and unzip it, or use your checkout. Keep the folder in place because your agent runs the local build, and open a terminal in the source root (containing `package.json`):

```sh
npm ci
npm run build:all
node packages/mcp/dist/cli.js --help
node packages/mcp/dist/cli.js init --local --no-open
```

Load `packages/extension/dist` from that checkout and use the same revision for any [Mac build](#mac). Check your agent’s actual server command points to the built CLI. Existing Mac and HTTP entries can keep using their original hub. With the local hub running, `node packages/mcp/dist/cli.js hands status` checks support without enabling Hands.

For a fresh pairing link from the same folder, run `node packages/mcp/dist/cli.js pair --no-open`.

</details>

**Using a remote bridge?** Open **Connections → Advanced** in Chrome and enter its HTTPS address. Over [Tailscale Serve](packages/mcp/README.md#through-tailscale-serve), choose **Connect** to pair in one click. Otherwise [get a one-time code](packages/mcp/README.md#pair-another-device) on the bridge computer, enter it, and choose **Pair & Connect**.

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

In Foveo for Mac, open **Settings → Connections** and choose where your agent runs.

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
