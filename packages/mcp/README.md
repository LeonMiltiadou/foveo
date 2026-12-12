# Foveo

One local MCP inbox for desktop screenshots and Chrome feedback.

## Quick setup

Use the [local setup](https://github.com/LeonMiltiadou/foveo#local-setup) until the npm release. Once published, run the command below and reload your coding agent.

```bash
npx -y foveo init
```

Setup handles both steps.
1. Auto-detects installed coding agents (**Claude Code**, **Codex CLI**, **Gemini CLI / Antigravity**, **Cursor**, **Windsurf**, **Claude Desktop**, and **Pi**) and registers `foveo` idempotently without clobbering existing settings.
2. Opens a short-lived `http://127.0.0.1:47832/pair#<nonce>` link so the Foveo Chrome extension pairs automatically with no manual token copy-paste.

Useful flags:
- `--no-skill`: skip the companion skill that `init` installs for Claude Code, Codex CLI, Gemini CLI / Antigravity, Cursor and Pi. Run `foveo status` to see installed skills.
- `--dry-run`: preview detected agents and planned edits without writing files
- `--only claude-code,codex,cursor`: configure specific agents only
- `--local`: register the local `node <cli-path>` binary instead of `npx -y foveo`
- `--no-open`: print the pairing link without opening the default browser
- `--no-pair`: configure agents only and skip browser pairing

## Commands

| Command | What it does |
| --- | --- |
| `foveo` | Default stdio MCP server + localhost bridge (`127.0.0.1:47832`) |
| `foveo init` | Configure all detected coding agents and pair the Chrome extension |
| `foveo status` | Check bridge health, token initialization, configured agents, installed skills and open batches |
| `foveo pair` | Generate and open a fresh 60-second 1-click pairing link |
| `foveo --daemon` | Run persistent HTTP-only bridge + Streamable HTTP MCP at `/mcp` (no stdio) |
| `foveo --setup` | Print pairing token and manual config snippets |
| `foveo --print-token` | Print only the local pairing token |

## Persistent Daemon & Streamable HTTP `/mcp`

Run the bridge independently of an agent session with the daemon flag.

```bash
npx -y foveo --daemon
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
