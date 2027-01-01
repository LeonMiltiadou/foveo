# Foveo

One local MCP inbox for desktop screenshots and Chrome pins.

Paste the copied prompt, such as `Check Foveo batch #1 (get_pins).`, into your chat. Use the notes to ask a question, request a design review, describe a feature or report a bug.

## Quick setup

Requires **Node.js 20+**. For Chrome feedback without an agent, use **Copy**. To pair Chrome with your coding agents, install the extension from [usefoveo.com/#install](https://usefoveo.com/#install) and run:

```sh
npx foveo init
```

Setup adds a local MCP entry for detected agents (Claude Code, Codex, Gemini, Antigravity, Cursor, VS Code, Windsurf, Claude Desktop and Pi). Open the printed link in the Chrome profile with the extension within 5 minutes, then reload your agent. The hub starts by itself whenever your agent runs; check it any time with `npx foveo status`. If no agents were detected, add the printed server entry in your client’s MCP settings first.

If the link expires, run `npx foveo pair`.

Add flags as needed:

- `--dry-run` previews planned edits.
- `--only claude-code,codex,cursor,vscode` limits setup to specific agents.
- `--no-skill` skips the companion skill for Claude Code, Codex, Gemini, Antigravity, Cursor and Pi.
- `--no-open` prints the pairing link without launching the default browser.
- `--no-pair` configures agents only.
- `--port <port>` selects another local port. Use the same port for pairing and status.

<details>
<summary>Building from source</summary>

From the Foveo source root (Node.js 20+):

```sh
npm ci
npm run build:mcp
node packages/mcp/dist/cli.js init --local --no-open
```

`--local` registers the local build (default in a source checkout). Keep the source folder in place.

</details>

## Commands

Check the CLI version with `foveo --version` (or `-V`), which prints the package version and exits cleanly without starting the bridge or touching `~/.foveo` or `~/.config/foveo`. Check available commands with `foveo --help`.

| Command | What it does |
| --- | --- |
| `npx foveo` | Start the stdio MCP server and localhost bridge (`127.0.0.1:47832`) |
| `npx foveo init` | Configure detected agents and open/print the Chrome pairing link |
| `npx foveo status [--json]` | Check bridge health, readiness, configured agents, installed skills and open batches |
| `npx foveo pair [--connect]` | Print a short code, Mac link, and local Chrome link (`--connect` pairs Eyes + Hands with separate grants) |
| `npx foveo devices` | List devices paired through Tailscale or chat, with creation and last use times |
| `npx foveo revoke <deviceId>` | Disconnect one of those devices |
| `npx foveo hands ...` | Configure and drive Foveo Hands (off by default, see below) |
| `npx foveo --daemon` | Run an HTTP-only bridge with Streamable HTTP MCP at `/mcp` |
| `npx foveo --setup` | Print the private pairing token and manual configuration |
| `npx foveo --print-token` | Print only the private pairing token |
| `npx foveo --version` | Print the CLI package version and exit |

## Pair another device

### Through Tailscale Serve

- **Mac** - choose **Remote Machine** and click **Connect** next to your computer under **Nearby & Tailscale Machines**.
- **Chrome** - open **Connection settings**, enter your Serve HTTPS URL and click **Connect**.

Foveo checks the address first. Only the click pairs a device. If Foveo can't verify Tailscale, use the code or token option.

**Who gets access?** By default, any user on your tailnet who can reach that Serve listener from a personal device can pair and use the shared inbox, including reading and deleting screenshots. Restrict access to the listener with your tailnet policy or set `FOVEO_TRUST_TAILSCALE_LOGIN` on the bridge to allow a single login. Shared-in devices, tagged clients and public Funnel requests can't pair this way. Run `npx foveo devices` and `npx foveo revoke <deviceId>` to remove a token. To prevent pairing again, restrict access first.

Run the bridge on Linux with Tailscale Serve proxying HTTPS directly to its loopback HTTP port. The bridge checks Serve's private listener and looks up the peer with the local Tailscale daemon. It also checks the connecting socket's owner in Linux procfs. The machine and the account running Tailscale (normally root) must be trusted. Don't run other proxies to the bridge under that account. The default LocalAPI socket is `/var/run/tailscale/tailscaled.sock`. Set `FOVEO_TAILSCALE_SOCKET` if yours is elsewhere.

### From chat

In an agent connected to the Node bridge as its owner, ask "Pair my Studio Mac with Foveo". The agent can call `pair_device({ label: "Studio Mac" })`. Keep the reply private. Open either the Mac link or the Chrome link, or enter the bridge address and code in the extension. The invitation expires after 60 seconds. Using it once invalidates both links. Confirm the address in Chrome before connecting to an HTTPS bridge.

For another computer, set `--public-url https://bridge.example.com` on the daemon or set `FOVEO_PUBLIC_URL`. A tool call can override this with `publicUrl`. The bridge defaults to loopback. These settings only change the advertised address. You supply the HTTPS proxy.

Each invitation gives one device access to the shared inbox, including screenshots and deletion. The bridge keeps a SHA-256 hash in `devices.json` with owner-only permissions. It never gives that device the admin token. Run `npx foveo devices` and `npx foveo revoke <deviceId>` on the bridge computer with the bridge running. Use the same `--port` if you changed it. Only the owner can issue invitations or manage devices.

### From the command line

The CLI setup and pairing links share the admin token. Use them only on trusted devices. Choose chat pairing if you need to revoke access individually.

Run this on the computer running the bridge. Replace the example address with the HTTPS address you already use to reach that bridge:

```sh
npx foveo pair --url https://bridge.example.com --no-open
```

For a local connection, leave out `--url` or use HTTP with `127.0.0.1` or `localhost`. Use `--port` if your bridge runs on a different local port.

- **Chrome** - open Foveo, expand **Connection settings**, enter the bridge URL and the six-character code, then click **Pair & Connect**. Spaces, the dash and letter case are optional. **Use token instead** still accepts an existing token.
- **Mac** - open the printed `foveo://pair` link on your Mac. It contains the bridge URL and the same single-use code.
- **Chrome on the bridge computer** - the separate local link works for 5 minutes. The CLI opens this link automatically unless you pass `--no-open` or `--url`.

Keep the code and links private. A code works once for five minutes. Run the command again for each device. Five failed attempts in five minutes temporarily pause code pairing across the bridge. Existing connections and local Chrome links keep working.

The CLI contacts the local bridge to create the code. `--url` sets the address the Mac will use. It doesn't expose the bridge or set up HTTPS. Without a running bridge, the command serves a temporary one until pairing succeeds or the code expires. Open your agent or start the daemon afterwards. Chrome shows **Offline** while the bridge is offline and reconnects automatically once your agent starts.

## Persistent Daemon & Streamable HTTP `/mcp`

Run the bridge independently of an agent session with the daemon flag:

```bash
npx foveo --daemon
```

- Serves Streamable HTTP MCP at `POST /mcp` (authenticate with `Authorization: Bearer <token>` or `X-Foveo-Token: <token>`).
- Serves the Chrome extension bridge on the same port (`/health`, `/pins`, `/pins/resolve`, `/targets`, `/pair`).
- Has first claim on its port. Agent sessions serve the bridge themselves whenever none answers, and hand the port back when a daemon starts, unless a Hands plan is running there or ended in the last minute. For Hands, a hand-back is a hub restart.
- Shares the same disk store (`~/.foveo`) and MCP tools (`get_pins`, `resolve_pins`, `clear_pins`) with numbered batch isolation (`#1`, `#2`, ...).

### Recent AI Inbox

Chrome shows the last three batches and lets you copy their prompts again. Authenticated `GET /batches?limit=20` returns the newest first (default 20, maximum 100). Each entry includes `batchId`, `status`, `readBy`, `readAt`, `prompt`, `pinCount`, `createdAt`, `title`, `source`, `sourceLabel`, `hasThumbnail`, `pins` (sorted by `number` ascending), and optional `pageUrl`, `note`, `targetName`, and `resolvedAt`.

Paired devices and the bridge owner can also call `GET /batches/thumbnail?batchId=%231` (returns `image/png`), `POST /batches/resolve` (`{ "batchId": "#1" }`), `POST /batches/reopen` (`{ "batchId": "#1" }`), and `POST /batches/clear-resolved` (removes resolved batches and prunes unreferenced PNG captures from disk). Resolved batches older than 7 days (`FOVEO_RETENTION_DAYS`, `0` to disable) are pruned automatically, and open batches untouched past 7 days auto-archive to `resolved`.

A batch starts as `queued`. The first `get_pins` that returns open feedback records `readAt` and `readBy` and changes it to `read`. A directory listing and HTTP polling leave it alone. Resolving the last open pin or a desktop shot without pins changes it to `resolved`.

The `connectedClients` array on authenticated `GET /health` shows MCP clients active in the last 30 minutes. Return the `Mcp-Session-Id` header from `initialize` on later requests so the receipt can show the client name. Without it, the receipt says "AI agent". Client names are self-reported.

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

Omit `source` or use `browser` for the [Chrome format](https://github.com/LeonMiltiadou/foveo/blob/main/packages/mcp/src/types.ts). Chrome supplies a URL, viewport, pins with element context and up to four annotated views. The request size limit across both formats is 24 MiB including base64, with a limit of 18 MiB per decoded PNG.

The response includes `batchId` and a `prompt` for the clipboard. Fetch the exact batch with `get_pins({ batchId: "#1" })`. Set `includeScreenshot: false` for text and structured data only. Call `resolve_pins` with the batch ID only when every question and request is addressed, including the batch note. This also works for screenshots without pins. For partial progress, pass only the completed `pinIds`. Use `clear_pins` with the same ID to delete that batch. Omitting the ID from `clear_pins` deletes all batches.

## Optional Targets & Dispatch Webhook

Pass `--targets-url <base-url>` (or `FOVEO_TARGETS_URL`) and optional `--targets-token <token>` (`FOVEO_TARGETS_TOKEN`) to unlock a live target selector pill in the Chrome extension dock:

- `GET <targets-url>/targets` -> `{ "targets": [{ "id": "...", "name": "...", "subtitle": "...", "status": "active" }] }`
- `POST <targets-url>/dispatch` -> receives `{ batchId, targetId, targetName, url, origin, title, createdAt, note, pinCount, pins }` after saving the batch to `PinStore`. Any 2xx counts as delivered. For anything else, `{ "error": "..." }` is shown to the person in place of "Target failed".

To get the pictures too, add `"accepts": ["pictures"]` to the `GET /targets` response. They are only sent over HTTPS or to a webhook on the same machine. The dispatch then has `pictures`, the annotated and redacted PNGs as data URLs, and each pin says which `picture` it is on (from 0) and its `place` there: `{ x, y, width, height }` as fractions of that picture. A batch can be up to 24 MiB.

## Hands (opt-in, off by default)

Hands ships in `v0.2.0` across the CLI, Chrome extension, and Foveo for Mac. To drive Chrome tabs on a fresh install, pair both grants with `foveo pair --connect` (independent Eyes + Hands grants plus instant `/sample` verification), or run `foveo hands config --enable` to turn on hub policy and then enable the **Hands** switch in the Chrome extension settings.

Hands lets an agent drive Chrome tabs and native Mac apps directly: it reads one compact outline (with optional `since_revision` deltas and local Apple Vision OCR hints on Mac), sends one batched plan of up to 15 steps, and runs locally with a frosted coral Live HUD. **Promptless** is the default trust mode for smooth, uninterrupted driving; **Confirm risky** and **Strict** modes are available in Studio or `hands.json`. Quiet `background_only` steps run without stealing focus on supported inputs, selects, checkboxes, radios, and native AX controls (keystroke-sensitive editors, shortcuts, canvas/drag gestures, and controls requiring trusted clicks still use foreground access). Recognized password, one-time code, and card fields are masked and left untouched based on field metadata (input type, autocomplete hints, and English labels — review sensitive or custom-labeled content separately), and **Esc ×2** hands control straight back. Everything here is generated from one file, [`hands/hands.schema.json`](hands/hands.schema.json).

```bash
npx foveo pair --connect                                     # pair Eyes + Hands with separate grants
npx foveo hands config --enable                              # writes ~/.foveo/hands.json (0600)
npx foveo hands status
npx foveo hands token create --scopes hands:read,hands:run --ttl 12h
```

While Hands is on and `clients` is `mcp`, agents can call `hands_status`, `hands_look`, `hands_run`, `hands_stop` and `hands_end_session`. Only the person at the screen can resume a plan after taking over. Agents cannot approve their own plans. With Hands off, or with `clients: "driver-only"`, agents see only the Eyes tools.

`hands_status` summarizes the current or last plan, including any pending question, pause or stop reason. Call `hands_status({ detail: "full" })` for the previous detailed format with steps, context and policy. Both views support `include_hidden: true`. The HTTP endpoint and `foveo hands status --json` still return full details.

### Local driver API

A wrapper can drive Hands itself over `http://127.0.0.1:47832/v1/hands/` with a scoped token (`Authorization: Bearer <token>`).

| Route | Scope | Purpose |
| --- | --- | --- |
| `GET /v1/hands/status` | `hands:read` | Protocol version, capabilities, executors, targets, the current plan and the policy in force |
| `POST /v1/hands/look` | `hands:read` | Compact outline with refs such as `g4:e12` |
| `POST /v1/hands/plans` | `hands:run` | `mode: "preview"` returns `plan_hash`, a `verdict` (`runnable`, `needs_decision`, `blocked`, or `incomplete` when a step's target is not there and no earlier step opens, navigates or opens a menu that could bring it) and `missing_steps`, and changes nothing. `mode: "run"` needs `request_id`; add `expected_plan_hash` to run exactly what was previewed (`409 plan_hash_mismatch` otherwise) and `?wait=1` to wait up to 20 seconds |
| `GET /v1/hands/plans/:id` | `hands:run` or `hands:read` | Current state and result |
| `POST /v1/hands/plans/:id/stop` | `hands:run` | `{"action": "pause" \| "stop"}`, idempotent and never queued. A stop reads `stopping` until the executor confirms, and frees the slot after 5 seconds if it never does |
| `POST /v1/hands/decisions/:id` | `hands:decide` | `{"decision": "allow" \| "deny" \| "ask_human", "plan_hash"}` |
| `POST /v1/hands/session/resume` | `hands:decide` | `{"hold": "h_example"}`, with the value of `session.hold.id`: gives the Mac back to the agent after the person took over. `409` with `not_held`, `screen_locked`, `busy` (the last plan is still stopping) or `takeover_unavailable` (Foveo cannot see the person use the Mac) when it cannot |
| `POST /v1/hands/session/press` | `hands:decide` | `{"button": "pause" \| "end"}`: the bar's own Pause or End, for an app where the person presses it. An End stops what runs, ends the session and holds new work for two minutes, from before the answer. Pause works with `"clients": "driver-only"`, where Resume can be pressed from an app too. `409 not_pressed` when nothing on the Mac took it |
| `POST /v1/hands/session/end` | `hands:run` | Ends a finished session. `{"tidy": "hide" \| "close_opened"}` clears up its windows |
| `GET /v1/hands/events` | `hands:read` | Server-sent events with a monotonic `seq`, resumable with `Last-Event-ID` |

With `clients: "driver-only"`, a wrapper says whose each call is by adding `?caller=<id>&caller_name=<name>` to `look`, `plans`, `plans/:id` and `session/end`, URL-encoded. The id is 1 to 128 letters, digits or `_ . : -`, for example one of your chats. The name shows in the bar on the Mac.

- Without an id and a name, `look`, `plans` and `session/end` answer `400 caller_required`. Reading a plan needs neither, and the id alone counts as its caller asking.
- From a caller's first move until the session ends, the Mac is theirs. Anyone else gets `409 busy` with `held_by`, and `session.caller` in the status says who has it. If the link to the Mac drops during a run, it stays theirs until the Mac is back and that run is over. The run itself then reads `needs_check`: look again before you go on.
- `session.last_takeover_at` in the status changes each time the person takes the Mac, and when the Mac comes back after being away. If it changed since your last look, look again before you act.
- `session.last_hold_id` in the status is the last hold during the session `session.caller` has. It stays there after the person's Resume, until that session ends, so an app that missed both can still tell that caller it may go on.
- The hub asks a plan to stop 5 seconds after its caller last asked about it. Read `plans/:id` every second or so while it runs or waits. `?wait=1` answers within 3 seconds of the plan starting in this mode, so you can ask again in time. It ends with `reason: "caller_gone"` once the Mac confirms the stop, and may still be running until then. Without the Mac's word it ends as `stop_unconfirmed` or `executor_lost`. If you hang up while the Mac is still checking the plan, it never starts, also with `caller_gone`.

Only a token made for the Mac can connect as the Mac: `foveo hands token create --scopes hands:executor --surface mac`. Foveo for Mac makes its own. One too old to do so cannot use Hands here until it is updated, and `surfaces.mac.reason` says so. Its screenshots and pins still work.

`plan_hash` is the SHA-256 of the RFC 8785 canonical JSON of the protocol version, the binding (tab and origin), the look generation, the steps and the fingerprint of every target resolved at preview. The same `request_id` with the same body returns the earlier result without running again; with a different body it returns `409 conflict`. `finish` and `failure_context` only shape the reply, so they are left out of that comparison: a retry that changes only them gets the earlier result with `note: "finish_ignored_on_replay"`. A step whose target is resolved only when it runs is classified at preview by the words of its label (so `{role: "button", name: "Delete"}` reads as submit before it is found); only a pointer step on a point Foveo cannot read previews as `unknown`. The hub remembers request ids for 24 hours while it runs; once a result is no longer kept the id returns `410 expired`, and a hub restart ends any running plan without replaying it. One plan runs at a time; a second gets `409 busy`.

### Policy

`~/.foveo/hands.json`, edited with `foveo hands config`:

| Key | Default | Meaning |
| --- | --- | --- |
| `enabled` | `false` | Hands is off until you turn it on |
| `trust_mode` | `"promptless"` | `"promptless"` runs smoothly without routine prompts; `"confirm_risky"` asks before destructive/external actions and sensitive apps; `"strict"` asks before every submit, non-allowlisted menu, and built-in ask-first app |
| `clients` | `"mcp"` | `"driver-only"` hides the tools from every MCP client. It also makes a takeover last: from the moment a session's first plan starts, using the Mac for anything ends the plan, as do a password field, a lock and sleep. Nothing looks or runs until the person resumes, in the bar or through your wrapper, even if Foveo restarts. A takeover does not reach Chrome yet, so tabs are refused with `browser_unavailable` |
| `approval` | `"builtin"` | `"external"`: emit `decision.needed` and wait for a `hands:decide` holder. No decider listening, or no answer within `decision_timeout_ms`, means deny |
| `decision_timeout_ms` | `120000` | Each approval has one deadline. Time spent waiting for an external decision counts toward the pill's limit when the decider asks the person. Expiry denies the action. Pause has its own limit. |
| `decide_on` | `"sensitive"` | `"every_plan"` asks for every plan under external approval |
| `deny_origins`, `ask_origins` | `[]` | Sites Hands refuses, or always asks about |
| `allowRemote` | `false` | Allow Hands from paired devices and public bridge URLs |
| `pinnedExtensionId` | `null` | The only browser extension accepted on the executor channel |

## Environment Variables

- `FOVEO_PUBLIC_URL` sets the address advertised in chat invitations.
- `FOVEO_PORT`: localhost bridge port (default: `47832`)
- `FOVEO_DIR` or `FOVEO_HOME` (in that order): store and config directory (default: `~/.foveo`)
- `FOVEO_TARGETS_URL`: optional targets/dispatch webhook base URL
- `FOVEO_TARGETS_TOKEN`: optional Bearer token sent to the targets webhook
- `FOVEO_RETENTION_DAYS`: automatic inbox retention window in days (default: `7`, `0` disables auto-pruning)
- `FOVEO_LOG_LEVEL`: minimum diagnostic log level written to `logs/bridge.log` (`debug`, `info`, `warn`, `error`; default: `info`, which suppresses routine probe traffic such as successful `/identify`, `/health`, `OPTIONS`, and `204 /v1/hands/executor/poll` requests)
- `FOVEO_FAILOVER_POLL_MS`: background owner-probe interval in milliseconds for idle shared stdio MCP clients (default: `10000`, non-positive or invalid values revert to the default, positive values are clamped to `200`–`60000`; jitter is added at `2000` ms and above, while tool calls still reprobe immediately on demand)
