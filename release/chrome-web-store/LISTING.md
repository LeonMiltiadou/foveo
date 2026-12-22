# Chrome Web Store Listing Kit - Foveo (`v0.2.0`)

Copy and paste the fields below directly into the [Chrome Web Store Developer Dashboard](https://chrome.google.com/webstore/devconsole).

Generate the upload archive right before submitting:

```sh
npm run build:cws
# Outputs: release/chrome-web-store/foveo-chrome-web-store.zip
```

---

## 1. Store Listing Tab

### Package & Title

- **Extension Name:** `Foveo`
- **Manifest Summary / Short Description** *(111 / 132 characters, already set in `manifest.json`)*:
  ```text
  Pin notes to elements or regions on a web page. Copy a prompt or send an annotated screenshot to your AI agent.
  ```
- **Category:** `Developer Tools`
- **Language:** `English`

### Detailed Description *(copy-paste ready)*

```text
Point at any web page, drop numbered pins or drag a region box, redact secrets before they leave the tab, and hand structured visual context to a teammate or an AI coding agent.

Foveo works in two modes out of the box:

1. Standalone Copy (zero setup, no server required)
Open Foveo from the toolbar and choose Start Pin Mode, or use your assigned shortcut. Click any UI element or drag across a section, write a short note, and click Copy. Foveo copies the annotated screenshot and clean Markdown containing your numbered notes alongside the page URL, viewport dimensions, CSS selectors, computed styles, framework component hints (React, Vue, and Svelte), recent console errors, and failed request paths. Paste straight into Claude, ChatGPT, Cursor, Codex, Gemini, or a GitHub pull request.

2. Live MCP Inbox (optional local or private bridge)
Pair Chrome in one click with Foveo's open-source local MCP server (`npx foveo init`) or Foveo for Mac. Clicking Send composites your numbered pins and opaque redaction blocks onto PNG screenshots, saves an isolated batch (`#1`, `#2`, ...) to your local `~/.foveo` inbox, and copies a short pointer (`Check Foveo batch #1 (get_pins).`) to your clipboard. Your AI coding agent (Claude Code, Cursor, Codex, Gemini CLI, Windsurf, Claude Desktop, and more) reads the annotated PNGs and DOM diagnostics over MCP and turns your pins green as each item is resolved.

Key capabilities:
- Element & region pinning across multi-scroll pages (up to four distinct annotated viewport captures per batch).
- Automatic DOM context: CSS selectors, bounding boxes, key computed styles, React/Vue/Svelte component names, console errors, and sanitized failed request statuses.
- Irreversible pixel redaction: solid redaction blocks paint permanently over sensitive pixels on an offscreen bitmap before any screenshot is exported or posted.
- Recent AI Inbox in the toolbar popup: see whether your latest batches are Queued, being read by your agent, or Resolved, and re-copy any batch prompt in one click.
- Foveo Hands (opt-in, off by default): let your paired AI agent click, fill, scroll, and draw directly in Chrome tabs — Promptless by default for smooth driving (with opt-in Confirm risky and Strict modes in Studio), quiet background-tab edits that leave your active tab undisturbed, Unified Connect with independent Eyes & Hands grants and instant sample verification, and a frosted coral Live HUD with an expandable 6-step drawer and inline Pause/Skip steering. Recognized password, one-time code, and payment card fields are masked and left to you based on field metadata (always review custom-labeled sensitive fields separately), and Esc ×2 hands control straight back.
- Remote & Tailscale Serve support: pair securely with a development machine on `127.0.0.1` or over your private HTTPS Tailscale Serve listener using single-use pairing codes.

100% local-first & open source (MIT):
Foveo operates zero cloud servers, zero user accounts, and zero analytics or tracking scripts. Captures stay in your clipboard or go solely to the local or private bridge URL you explicitly pair.

Source code & documentation: https://github.com/LeonMiltiadou/foveo
```

### Graphic Assets (`release/chrome-web-store/`)

Upload these exact-dimension 24-bit RGB PNGs from `release/chrome-web-store/`:

1. **Store Icon (`128x128`):** `packages/extension/public/icons/icon-128.png`
2. **Screenshots (`1280x800`, upload in order 1-4):**
   - `release/chrome-web-store/screenshots/01-pin-mode.png` - Live Pin Mode on a web app with numbered coral pins, element popover, and floating dock
   - `release/chrome-web-store/screenshots/02-redaction.png` - Irreversible pixel redaction covering API secrets alongside a structured pin note
   - `release/chrome-web-store/screenshots/03-popup-inbox.png` - Connected toolbar popup showing `Start Pin Mode` and `Recent AI Inbox` batch receipts
   - `release/chrome-web-store/screenshots/04-website-demo.png` - Foveo tactile landing page and interactive browser demo
3. **Small Promo Tile (`440x280`):**
   - `release/chrome-web-store/promo-small-440x280.png`

### Additional URLs

- **Official URL / Homepage:** `https://usefoveo.com`
- **Support URL:** `https://github.com/LeonMiltiadou/foveo/issues`

---

## 2. Privacy Practices Tab

> **Prepared for `v0.2.0`.** The permission list is unchanged from `v0.1.x`. Review the Hands wording below before submitting.

### Single Purpose Description

```text
Allow developers and designers to pin visual notes and redact sensitive regions on web pages, then copy a structured prompt or send annotated screenshots and page diagnostics to their own paired AI coding agent (MCP bridge). When the user turns on Foveo Hands, the same paired agent can also click and type on the page the user is reviewing, with the user watching and able to take over at any time.
```

### Permission Justifications *(matches `packages/extension/public/manifest.json` 1:1)*

#### `activeTab`
```text
Used only when the user explicitly clicks the Foveo toolbar action or uses their assigned Pin Mode shortcut to inspect the current tab and capture visible viewport screenshots (`chrome.tabs.captureVisibleTab`) for the user's annotated feedback batch. With Foveo Hands turned on, a screenshot is also taken when the user's paired agent asks to see the page; password and card fields are blacked out first. No passive background captures ever occur.
```

#### `scripting`
```text
Used to inject Foveo's Pin Mode overlay (`content.js`) and framework component/console error inspector (`main-bridge.js`) on demand when the user toggles Pin Mode on the active tab, avoiding persistent content scripts on every page load. With Foveo Hands turned on by the user, `hands.js` is injected only into the tab the user's paired agent is acting on, when it acts.
```

#### `storage`
```text
Used (`chrome.storage.local`) solely to store the user's paired local or private MCP bridge URL, authentication token, and per-origin dispatch target preference on their own device, plus whether Foveo Hands is on and its local executor token.
```

#### `tabs`
```text
Used to identify the active tab when toggling Pin Mode via keyboard shortcut or popup button, exchange Pin Mode state messages between the toolbar popup and active tab overlay, and confirm tab focus before capturing visible viewport bitmaps. With Foveo Hands turned on, the titles and addresses of open tabs are shared only with the user's local hub so their agent can choose which tab to act on.
```

#### Host Permission (`<all_urls>`) & `/pair*` Content Script
```text
Developers use Foveo to review UI bugs and layouts across arbitrary production domains, preview deployments, custom staging hosts, and local development ports (`localhost` / `127.0.0.1`). `<all_urls>` allows on-demand Pin Mode injection and viewport compositing on whichever web app the user is testing, allows the service worker to send paired batches to the user's chosen localhost port or private HTTPS bridge host (such as a custom Tailscale Serve machine), and allows `pair-bridge.js` to complete one-click pairing exclusively on `/pair*` pages carrying Foveo's `data-foveo-pair="1"` marker (with mandatory user confirmation on HTTPS hosts). Foveo operates zero cloud servers and transmits nothing unless the user explicitly pairs a bridge and clicks Send.
```

#### Are you using remote code?
- Select: **No, I am not using remote code.**
  *(All TypeScript entrypoints are bundled cleanly at build time into self-contained local scripts with zero external `<script>` imports, zero `eval`, and zero sourcemaps.)*

---

### Data Usage Disclosures

- **Does this extension collect or transmit user data to developer-operated servers?**
  Select **No** for every data category (Personally identifiable information, Health information, Financial and payment information, Authentication information, Personal communications, Location, Web history, User activity, Website content).
  *(Note for reviewer box if requested: Foveo has no developer-operated servers, analytics, or accounts. Annotated screenshots and page diagnostics stay in the user's clipboard or are sent solely to a user-operated local `127.0.0.1` or user-configured private HTTPS MCP bridge when the user clicks Send.)*

- **Required Certifications (check all 3 boxes):**
  - [x] I do not sell or transfer user data to third parties, outside of the approved use cases
  - [x] I do not use or transfer user data for purposes that are unrelated to my item's single purpose
  - [x] I do not use or transfer user data to determine creditworthiness or for lending purposes

### Privacy Policy URL

```text
https://usefoveo.com/privacy
```
*(Note: confirm `https://usefoveo.com/privacy` returns `200 OK` on the latest deployed build before clicking Submit for Review.)*
