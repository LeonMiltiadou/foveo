# Foveo

One local MCP inbox for desktop screenshots and Chrome pins.

Paste the copied prompt, such as `Check Foveo batch #1 (get_pins).`, into your chat. Use the notes to ask a question, request a design review, describe a feature or report a bug.

## Quick setup

For Chrome feedback without an agent, use **Copy Prompt**. To pair, follow the [extension and source download steps](https://github.com/LeonMiltiadou/foveo#local-setup). Use Node.js 22 with npm from the source root and keep this folder in place.

```sh
npm ci
npm run build:mcp
node packages/mcp/dist/cli.js init --local --no-open
```

Setup adds a local MCP entry for detected agents (Claude Code, Codex, Gemini, Antigravity, Cursor, Windsurf, Claude Desktop and Pi). Open the printed link in the Chrome profile with the extension within 60 seconds, then open or reload your agent. If the link expires, run `node packages/mcp/dist/cli.js pair --no-open`.

Add flags to the last command as needed.

- `--dry-run` previews planned edits.
- `--only claude-code,codex,cursor` limits setup to specific agents.
- `--no-skill` skips the companion skill for Claude Code, Codex, Gemini, Antigravity, Cursor and Pi.
- `--local` registers this build (the default in a source checkout).
- `--no-open` prints the pairing link without launching the default browser.
- `--no-pair` configures agents only.
- `--port <port>` selects another local port. Use the same port for pairing and status.

## Commands

| Command from the source root | What it does |
| --- | --- |
| `node packages/mcp/dist/cli.js` | Start the stdio MCP server and localhost bridge (`127.0.0.1:47832`) |
| `node packages/mcp/dist/cli.js init --local --no-open` | Configure detected agents and print the pairing link |
| `node packages/mcp/dist/cli.js status` | Check bridge health, configured agents, installed skills and open batches |
| `node packages/mcp/dist/cli.js pair --no-open` | Print a short code, Mac link and local Chrome link |
| `node packages/mcp/dist/cli.js devices` | List devices paired through Tailscale or chat, with creation and last use times |
| `node packages/mcp/dist/cli.js revoke <deviceId>` | Disconnect one of those devices |
| `node packages/mcp/dist/cli.js --daemon` | Run an HTTP-only bridge with Streamable HTTP MCP at `/mcp` |
| `node packages/mcp/dist/cli.js --setup` | Print the private pairing token and manual configuration |
| `node packages/mcp/dist/cli.js --print-token` | Print only the private pairing token |

## Pair another device

### Through Tailscale Serve

- **Mac** - choose **Remote Machine** and click **Connect** next to your computer under **Nearby & Tailscale Machines**.
- **Chrome** - open **Manual / Remote HTTPS bridge** (or **Connection settings**), enter your Serve HTTPS URL and click **Connect**.

Foveo checks the address first. Only the click pairs a device. If Foveo can't verify Tailscale, use the code or token option.

**Who gets access?** By default, any user on your tailnet who can reach that Serve listener from a personal device can pair and use the shared inbox, including reading and deleting screenshots. Restrict access to the listener with your tailnet policy or set `FOVEO_TRUST_TAILSCALE_LOGIN` on the bridge to allow a single login. Shared-in devices, tagged clients and public Funnel requests can't pair this way. Run `foveo devices` and `foveo revoke <deviceId>` to remove a token. To prevent pairing again, restrict access first.

Run the bridge on Linux with Tailscale Serve proxying HTTPS directly to its loopback HTTP port. The bridge checks Serve's private listener and looks up the peer with the local Tailscale daemon. It also checks the connecting socket's owner in Linux procfs. The machine and the account running Tailscale (normally root) must be trusted. Don't run other proxies to the bridge under that account. The default LocalAPI socket is `/var/run/tailscale/tailscaled.sock`. Set `FOVEO_TAILSCALE_SOCKET` if yours is elsewhere.

### From chat

In an agent connected to the Node bridge as its owner, ask “Pair my Studio Mac with Foveo”. The agent can call `pair_device({ label: "Studio Mac" })`. Keep the reply private. Open either the Mac link or the Chrome link, or enter the bridge address and code in the extension. The invitation expires after 60 seconds. Using it once invalidates both links. Confirm the address in Chrome before connecting to an HTTPS bridge.

For another computer, set `--public-url https://bridge.example.com` on the daemon or set `FOVEO_PUBLIC_URL`. A tool call can override this with `publicUrl`. The bridge defaults to loopback. These settings only change the advertised address. You supply the HTTPS proxy.

Each invitation gives one device access to the shared inbox, including screenshots and deletion. The bridge keeps a SHA-256 hash in `devices.json` with owner-only permissions. It never gives that device the admin token. Run `devices` and `revoke <deviceId>` on the bridge computer with the bridge running. Use the same `--port` if you changed it. Only the owner can issue invitations or manage devices.

### From the command line

The older CLI setup and pairing links share the admin token. Use them only on trusted devices. Choose chat pairing if you need to revoke access individually.

Run this in the source folder on the computer running the bridge. Replace the example address with the HTTPS address you already use to reach that bridge.

```sh
node packages/mcp/dist/cli.js pair --url https://bridge.example.com --no-open
```

If you installed the CLI, use `foveo pair` with the same flags. For a local connection, leave out `--url` or use HTTP with `127.0.0.1` or `localhost`. Use `--port` if your bridge runs on a different local port.

- **Chrome** - open Foveo, expand **Manual / Remote HTTPS bridge** (or **Connection settings**), enter the bridge URL and the six-character code, then click **Pair & Connect**. Spaces, the dash and letter case are optional. **Use token instead** still accepts an existing token.
- **Mac** - on a version that supports pairing links, open the printed `foveo://pair` link on your Mac. It contains the bridge URL and the same single-use code.
- **Chrome on the bridge computer** - the separate local link works for 60 seconds. The CLI opens this link automatically unless you pass `--no-open` or `--url`.

Keep the code and links private. A code works once for five minutes. Run the command again for each device. Five failed attempts in five minutes temporarily pause code pairing across the bridge. Existing connections and local Chrome links keep working.

The CLI contacts the local bridge to create the code. `--url` sets the address the Mac will use. It doesn't expose the bridge or set up HTTPS. Without a running bridge, the command serves a temporary one until pairing succeeds or the code expires. Open your agent or start the daemon afterwards. Chrome shows **Paired · Waiting** while the bridge is offline.

## Persistent Daemon & Streamable HTTP `/mcp`

Run the bridge independently of an agent session with the daemon flag.

```bash
node packages/mcp/dist/cli.js --daemon
```

- Serves Streamable HTTP MCP at `POST /mcp` (authenticate with `Authorization: Bearer <token>` or `X-Foveo-Token: <token>`).
- Serves the Chrome extension bridge on the same port (`/health`, `/pins`, `/pins/resolve`, `/targets`, `/pair`).
- Shares the same disk store (`~/.foveo`) and MCP tools (`get_pins`, `resolve_pins`, `clear_pins`) with numbered batch isolation (`#1`, `#2`, ...).

### Recent AI Inbox

Chrome shows the last three batches and lets you copy their prompts again. Authenticated `GET /batches?limit=20` returns the newest first (default 20, maximum 100). Each entry includes `batchId`, `status`, `readBy`, `readAt`, `prompt`, `pinCount`, `createdAt`, `title`, `source`, `sourceLabel`, `hasThumbnail`, `pins` (sorted by `number` ascending), and optional `pageUrl`, `note`, `targetName`, and `resolvedAt`.

Paired devices and the bridge owner can also call `GET /batches/thumbnail?batchId=%231` (returns `image/png`), `POST /batches/resolve` (`{ "batchId": "#1" }`), `POST /batches/reopen` (`{ "batchId": "#1" }`), and `POST /batches/clear-resolved` (removes resolved batches and prunes unreferenced PNG captures from disk). Resolved batches older than 7 days (`FOVEO_RETENTION_DAYS`, `0` to disable) are pruned automatically, and open batches untouched past 7 days auto-archive to `resolved`.

A batch starts as `queued`. The first `get_pins` that returns open feedback records `readAt` and `readBy` and changes it to `read`. A directory listing and HTTP polling leave it alone. Resolving the last open pin or a desktop shot without pins changes it to `resolved`.

The `connectedClients` array on authenticated `GET /health` shows MCP clients active in the last 30 minutes. Return the `Mcp-Session-Id` header from `initialize` on later requests so the receipt can show the client name. Without it, the receipt says “AI agent”. Client names are self-reported.

### Pairing API

As the owner, send `POST /pair/code` with `X-Foveo-Token` or a Bearer token. The optional JSON field `ttlMs` defaults to 300000 and is limited to 30000 through 600000. The response includes `code`, `expiresAt` (Unix milliseconds) and `expiresInMs`. The bridge keeps the 32 newest pending codes in memory.

Send `POST /pair/redeem` with JSON `{ "code": "<short code>" }` to exchange the code for the token. Keep the address you used to connect, as a proxy may forward requests to a different internal address. Native clients can omit Origin for codes. Browser clients must use the extension or exact bridge origin. An invalid, expired or used code returns 401. A paused exchange returns 429 with `rate_limited`.

## Desktop and browser submissions

Post JSON to `/captures` or `/pins`. Use `X-Foveo-Token` or Bearer authentication. Older clients can send `X-Pin-Token`. Native clients can omit Origin. Treat pairing links and the token as private.

For a desktop stack, replace the two example image values with base64 PNGs. Each image can also include the `data:image/png;base64,` prefix.

```json
{
  "source": "desktop",
  "appName": "Preview",
  "windowTitle": "Cover designs",
  "batchNote": "Compare the two layouts",
  "captures": [
    { "screenshotDataUrl": "<first PNG>" },
    { "screenshotDataUrl": "<second PNG>" }
  ],
  "pins": [
    { "number": 1, "note": "Centre this title", "captureIndex": 1, "x": 180, "y": 42 }
  ]
}
```

Only `source` and a non-empty `captures` array are required for desktop. For a quick shot, send one image and omit `pins`. Pin numbers are unique positive integers. The optional `captureIndex` starts at zero and defaults to the first image. A pin can also include `bounds` with `x`, `y`, `width` and `height`. The bridge keeps the PNGs in submission order. Draw any markup before submitting. Without a URL, the bridge uses `desktop://` plus the encoded app name, falling back to `desktop://mac`.

Omit `source` or use `browser` for the [Chrome format](src/types.ts). Chrome supplies a URL, viewport, pins with element context and up to four annotated views. The request size limit across both formats is 24 MiB including base64, with a limit of 18 MiB per decoded PNG.

The response includes `batchId` and a `prompt` for the clipboard. Fetch the exact batch with `get_pins({ batchId: "#1" })`. Set `includeScreenshot: false` for text and structured data only. Call `resolve_pins` with the batch ID only when every question and request is addressed, including the batch note. This also works for screenshots without pins. For partial progress, pass only the completed `pinIds`. Use `clear_pins` with the same ID to delete that batch. Omitting the ID from `clear_pins` deletes all batches.

## Optional Targets & Dispatch Webhook

Pass `--targets-url <base-url>` (or `FOVEO_TARGETS_URL`) and optional `--targets-token <token>` (`FOVEO_TARGETS_TOKEN`) to unlock a live target selector pill in the Chrome extension dock:

- `GET <targets-url>/targets` -> `{ "targets": [{ "id": "...", "name": "...", "subtitle": "...", "status": "active" }] }`
- `POST <targets-url>/dispatch` -> receives `{ batchId, targetId, targetName, url, origin, title, pinCount, pins }` after saving the batch to `PinStore`.

## Environment Variables

- `FOVEO_PUBLIC_URL` sets the address advertised in chat invitations.
- `FOVEO_PORT`: localhost bridge port (default: `47832`)
- `FOVEO_DIR` or `FOVEO_HOME` (in that order): store and config directory (default: `~/.foveo`)
- `FOVEO_TARGETS_URL`: optional targets/dispatch webhook base URL
- `FOVEO_TARGETS_TOKEN`: optional Bearer token sent to the targets webhook
- `FOVEO_RETENTION_DAYS`: automatic inbox retention window in days (default: `7`, `0` disables auto-pruning)
