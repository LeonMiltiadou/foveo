# Foveo

One local MCP inbox for desktop screenshots and Chrome feedback.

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
| `node packages/mcp/dist/cli.js pair --no-open` | Print a fresh pairing link |
| `node packages/mcp/dist/cli.js --daemon` | Run an HTTP-only bridge with Streamable HTTP MCP at `/mcp` |
| `node packages/mcp/dist/cli.js --setup` | Print the private pairing token and manual configuration |
| `node packages/mcp/dist/cli.js --print-token` | Print only the private pairing token |

## Persistent Daemon & Streamable HTTP `/mcp`

Run the bridge independently of an agent session with the daemon flag.

```bash
node packages/mcp/dist/cli.js --daemon
```

- Serves Streamable HTTP MCP at `POST /mcp` (authenticate with `Authorization: Bearer <token>` or `X-Foveo-Token: <token>`).
- Serves the Chrome extension bridge on the same port (`/health`, `/pins`, `/pins/resolve`, `/targets`, `/pair`).
- Shares the same disk store (`~/.foveo`) and MCP tools (`get_pins`, `resolve_pins`, `clear_pins`) with numbered batch isolation (`#1`, `#2`, ...).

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

The response includes `batchId` and a `prompt` for the clipboard. Fetch the exact batch with `get_pins({ batchId: "#1" })`. Set `includeScreenshot: false` for text and structured data only. Call `resolve_pins` with the batch ID even when there are no numbered pins. Use `clear_pins` with the same ID to delete that batch. Omitting the ID from `clear_pins` deletes all batches.

## Optional Targets & Dispatch Webhook

Pass `--targets-url <base-url>` (or `FOVEO_TARGETS_URL`) and optional `--targets-token <token>` (`FOVEO_TARGETS_TOKEN`) to unlock a live target selector pill in the Chrome extension dock:

- `GET <targets-url>/targets` -> `{ "targets": [{ "id": "...", "name": "...", "subtitle": "...", "status": "active" }] }`
- `POST <targets-url>/dispatch` -> receives `{ batchId, targetId, targetName, url, origin, title, pinCount, pins }` after saving the batch to `PinStore`.

## Environment Variables

- `FOVEO_PORT`: localhost bridge port (default: `47832`)
- `FOVEO_DIR` or `FOVEO_HOME` (in that order): store and config directory (default: `~/.foveo`)
- `FOVEO_TARGETS_URL`: optional targets/dispatch webhook base URL
- `FOVEO_TARGETS_TOKEN`: optional Bearer token sent to the targets webhook
