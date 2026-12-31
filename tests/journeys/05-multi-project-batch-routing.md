# Journey 05 - Multi-Project Batch Routing & Opt-In Targets Webhook

## Persona & Goal
You work on two local web apps at once (for example, a billing dashboard and an analytics studio) with separate AI coding sessions open. You want every **Send to agent** click to stay cleanly isolated as its own numbered batch (`#1`, `#2`, ...), auto-copy a short `Check Foveo batch #<n> (get_pins).` pointer for zero-clutter standard use, and optionally unlock target routing in the Send chevron when `--targets-url` is configured for an external IDE or orchestrator webhook.

## Environment Setup (Isolated)
1. Ensure the repo is freshly built: `npm run build:all`.
2. Allocate ephemeral ports (never `47832`) and isolated temporary `FOVEO_DIR` and `HOME` directories.
3. Launch two local sample pages on separate localhost ports (`http://127.0.0.1:<PORT_A>/billing` and `http://127.0.0.1:<PORT_B>/analytics`).
4. Launch real Chromium with `--load-extension=<abs>/packages/extension/dist`.

## Steps to Execute

### Part A - Default Zero-Clutter Multi-Project Batch Isolation (No Webhook)
1. Start the built daemon **without** `--targets-url`:
   `node packages/mcp/dist/cli.js --daemon --port <PORT>`
2. Pair the unpacked extension via `node packages/mcp/dist/cli.js pair --no-open --port <PORT>`.
3. Open Site A, enable Pin Mode, and visually confirm the floating dock has **no** Send chevron or extra controls.
4. Drop a pin on Site A, click **Send to agent**, and confirm:
   - The toast shows `Sent #1 · Prompt copied`.
   - Clipboard contains `Check Foveo batch #1 (get_pins).`.
   - Capture a screenshot of the default dock + `#1` toast.
5. Open Site B in a second tab, enable Pin Mode, drop a pin, click **Send to agent**, and confirm `Sent #2 · Prompt copied` plus clipboard `Check Foveo batch #2 (get_pins).`.
6. Connect a real Streamable HTTP MCP client to `http://127.0.0.1:<PORT>/mcp`:
   - Call unfiltered `get_pins()` -> confirm it returns a compact **open batches directory** listing `#1` and `#2` with **no** mixed screenshots attached.
   - Call `get_pins({ batchId: "#1" })` -> confirm it returns ONLY Site A's pin details + Site A's annotated PNG.
   - Call `resolve_pins({ batchId: "#1", resolution: "..." })` -> confirm Site A's pin turns green resolved while Site B's pin stays open.
   - Call unfiltered `get_pins()` again -> now that only `#2` is open, confirm it returns `#2` directly with its screenshot in one call.

### Part B - Opt-In Generic Targets & Dispatch Webhook (`--targets-url`)
7. Stop the Part A daemon cleanly (`SIGTERM`) so the same isolated `--port <PORT>` and `FOVEO_DIR` can be reused.
8. Start a local webhook HTTP server implementing `GET /targets` and `POST /dispatch` (requiring `Authorization: Bearer <SECRET>`).
9. Restart the built daemon on the same isolated `--port <PORT>` and `FOVEO_DIR` with `--targets-url http://127.0.0.1:<WEBHOOK_PORT> --targets-token <SECRET>`:
   `node packages/mcp/dist/cli.js --daemon --port <PORT> --targets-url http://127.0.0.1:<WEBHOOK_PORT> --targets-token <SECRET>`
10. Open Site A, activate Pin Mode, and confirm a chevron appears on the right of the Send button (**Choose where to send**), with Send reading **Send to agent** for the local inbox.
11. Click the chevron to open the dropdown menu:
    - Confirm **Local inbox (copy #id)** and the live targets from `GET /targets` render cleanly with readable contrast and subtitles.
    - Capture a screenshot of the open target picker dropdown over the live page.
12. Pick a live target, drop a pin, click **Send**, and confirm:
    - The toast shows `Sent #<n> → <Target Name>`.
    - The webhook received `POST /dispatch` with `{ batchId, targetId, targetName, url, origin, title, createdAt, pinCount, pins }`, plus `pictures` when `GET /targets` says it accepts them.
    - The batch is also stored in `PinStore` and readable via `get_pins({ batchId })`.
13. Reload Site A and reopen Pin Mode -> confirm Send reads **Send to <Target Name>**, remembering the last-selected target for that origin. On a site with no pick of its own, it reads the same target.
14. Simulate a `/dispatch` HTTP 503 failure and click **Send** -> confirm the warning toast says `Saved #<n>`, the webhook's own `error` (or `Target failed`) and `Copied`, the batch is still saved safely and the clipboard holds `Check Foveo batch #<n> (get_pins).`.

15. Stop the isolated daemon, keep the page open and wait for Send to read **Connect agent**. Restart the daemon with the same store and port while the webhook returns HTTP 500 for `/targets`. Click Send. Confirm the saved target is unavailable, Send reads **Choose target** and `status` shows no new batch. Choose **Local inbox** and send again. Check the copied batch number and confirm there was no new dispatch.

## Visual & UX Inspection Checklist
- Inspect the Part A screenshot: verify the default dock looks completely uncluttered with no Send chevron and the `#1` toast is crisp and unobstructed.
- Inspect the Part B screenshot: verify the Send chevron and upward-opening dropdown menu align neatly with the dock, text does not clip awkwardly, status dots and subtitles are legible, and the menu never obscures the dock buttons.

## Picker placement and keyboard check

With routing enabled, open the picker and check that the selected item, project and status are legible. Use the arrow keys to reach a target and Escape to dismiss the menu without adding a pin. Drag the dock by its background to the upper right, reopen the picker and narrow the window. Verify the list flips below the dock, stays onscreen and still selects the correct destination. With routing disabled, check that there is no chevron or empty space for it.
