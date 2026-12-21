# AI User-Journey QA Prompts

These prompts are real end-to-end QA scripts designed for an AI agent to run against the **built Foveo website, Chrome extension and MCP server** in a real Chromium browser - never mocks, never stubbed bridges, and never synthetic DOM snapshots.

## Rules for Any AI QA Agent Running These Journeys

1. **Always test the real built artifacts:**
   - Run `npm run build:all` first so `packages/extension/dist` and `packages/mcp/dist/cli.js` match the current branch.
   - Launch real Chromium with `--load-extension=<abs>/packages/extension/dist` (under `xvfb-run -a` on headless Linux).
   - Spawn the real built `node packages/mcp/dist/cli.js` binary with an isolated temporary `FOVEO_DIR`, temporary `HOME`, and ephemeral `--port` (never disturb a developer's live `~/.foveo` store or port `47832`).
2. **Never stub or short-circuit failures:**
   - Do not fake `chrome.runtime` messages, do not mock `/pair/redeem` or `/pins`, and do not skip visual checks.
   - If a step behaves unexpectedly, feels confusing to a first-time stranger, or fails visually, record it honestly as a finding instead of working around it silently.
3. **Always inspect real screenshots with your own eyes:**
   - Capture screenshots of key UI states (the `/pair` confirmation page, the extension popup, the Pin Mode overlay on light & dark surfaces, the masked secret region, the composited PNG returned by `get_pins`, and the green resolved pin state).
   - Open and visually inspect every captured PNG before marking a journey passed. Look for contrast issues, clipped labels, overlapping popovers, unreadable numbers on light/dark backgrounds, or leaked unredacted text.
4. **Report structured findings:**
   - For each journey, report:
     - **Verdict:** PASS / PASS WITH FRICTION / FAIL
     - **Visual inspection notes:** what you actually saw in the screenshots (specifically calling out readability on light and dark backgrounds and whether redaction fully obscured the target text)
     - **UX friction / bugs found:** ranked by severity, written from a first-time stranger's perspective

## Journey Index

| # | Journey | Focus |
|---|---|---|
| 01 | [`01-stranger-install-and-pair.md`](01-stranger-install-and-pair.md) | First-time stranger installs unpacked extension, runs `init`, completes 1-click `/pair#<nonce>` pairing, verifies **Hub ready** in the popup without manual token copy-paste. |
| 02 | [`02-pin-redact-and-fix-via-mcp.md`](02-pin-redact-and-fix-via-mcp.md) | Developer enables Pin Mode on a light/dark app, pins 2 issues, tests `Esc` accidental-click cancel, masks a secret, sends to agent, calls `get_pins`, visually inspects the annotated PNG, calls `resolve_pins`, confirms green resolved badges in Chrome. |
| 03 | [`03-standalone-copy-no-mcp.md`](03-standalone-copy-no-mcp.md) | User tries Pin Mode before wiring MCP, drops pins, uses 1-click **Copy**, verifies clean structured Markdown prompt with DOM context and zero format-tab clutter. |
| 04 | [`04-remote-daemon-http-mcp.md`](04-remote-daemon-http-mcp.md) | Developer runs persistent `--daemon` with Streamable HTTP `/mcp`, pairs Chrome by short code, verifies the Mac link and native exchange, checks reconnection, and completes a full `get_pins` + `resolve_pins` round-trip. |
| 05 | [`05-multi-project-batch-routing.md`](05-multi-project-batch-routing.md) | Developer pins across two separate apps to verify isolated numbered batches (`#1`, `#2`), auto-copied `Check Foveo batch #<n> (get_pins).` pointers, multi-batch `get_pins` directory + `batchId` resolution, and the opt-in `--targets-url` Chrome target picker & dispatch webhook. |
| 06 | [Try before setup](06-try-before-setup.md) | Watch the self-playing demo, then pin, redact, copy and send in it yourself; switch the OS-aware install track, download the Chrome extension, copy a pin, run `npx foveo init`, pair and resolve a batch, then retry in reverse order. |
| 07 | [Review a long page](07-review-a-long-page.md) | Check pairing while the agent is closed, region editing, multi-scroll screenshots, redaction and failed request privacy. |
| 08 | [Review desktop captures](08-desktop-inbox.md) | Verify a note-only shot, a numbered stack and a mixed Chrome and desktop inbox. |
| 09 | [Pair in chat and follow a batch](09-chat-inbox.md) | Check device revocation, HTTPS pairing, first-reader receipts, editor links and prompt copying in the toolbar. |
| 10 | [Connect through Tailscale](10-tailscale.md) | Pair Chrome in one click, revoke the device and check the manual fallback. |
| 11 | [Drive Hands from a wrapper](11-hands-driver-contract.md) | Turn Hands on, mint scoped tokens, preview and run a plan, approve it from a decider, and check that nothing typed leaks into events or the log. |
| 12 | [Let an agent use Chrome](12-hands-in-chrome.md) | Turn Hands on from the popup, watch an agent fill a form, take over mid-plan, and check that passwords, payments and deletes stay with you. |
| 13 | [Let an agent use a Mac app](13-hands-on-the-mac.md) | Turn Hands on in the Foveo window, grant Accessibility, rehearse on the sample form, take over mid-plan, and check that passwords, terminals and Foveo's own windows stay with you. |
| 14 | [Keep the browser paired after an update](14-browser-update.md) | Upgrade the Mac Hub and unpacked extension with a persistent profile, send a new pin through MCP and check offline recovery, changed Hubs and revocation. |
| 15 | [Correct an order draft](15-correct-a-draft.md) | Give an agent a goal across two tabs and independently check the exact draft, formatting and requests. |
| 16 | [Pre-release Dia and Arc smoke](16-pre-release-dia-arc-smoke.md) | Check background tab privacy, page access and reset, then Connect and reload the extension. |
