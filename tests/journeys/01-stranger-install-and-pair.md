# Journey 01 - First-Time Stranger Install & 1-Click Auto-Pairing

## Persona & Goal
You are a developer who just discovered Foveo. You have never configured it before. You want to load the Chrome extension, pair from a local source build without manually copying tokens, and confirm it is connected before the link expires.

## Environment Setup (Isolated)
1. Ensure the repo is freshly built: `npm run build:all`.
2. Create an isolated temp workspace directory with:
   - A clean temp `HOME` seeded with realistic pre-existing configs for at least Claude Code (`~/.claude.json`), Codex (`~/.codex/config.toml`), and Cursor (`~/.cursor/mcp.json`) containing unrelated existing entries.
   - An isolated temp `FOVEO_DIR` and an ephemeral free port (do **not** use port `47832` or the real `~/.foveo`).
3. Start the real built daemon on that ephemeral port (`node packages/mcp/dist/cli.js --daemon --port <PORT>`).
4. Launch real Chromium with `--load-extension=<abs>/packages/extension/dist` and an isolated user-data directory.

## Steps to Execute
1. **Check the unconfigured popup first:**
   - With an HTTP page active, open the Chrome toolbar popup.
   - Take a screenshot.
   - Check for **Not paired**, **Start Pin Mode** and the explanation that **Copy Prompt** works without pairing.
   - Check that optional pairing mentions Node.js 22 and npm and links to the repository’s local setup section. Open **Manual / Remote HTTPS bridge** and verify **Pair & Connect** fits without scrolling. Choose **Use token instead** and verify **Save & Test** fits too. Check **Show** and **Hide** with a dummy value. Close the popup.
2. **Run universal `init`:**
   - Preview with `init --dry-run`, then run `init --no-skill --no-pair` on the isolated port. Check that neither creates a skill.
   - Run `node packages/mcp/dist/cli.js init --local --no-open --port <PORT>` inside the isolated `HOME` and `FOVEO_DIR`.
   - Confirm it prints a clean summary configuring the detected agents, leaves all pre-existing unrelated settings untouched, and outputs a single-use `http://127.0.0.1:<PORT>/pair#<nonce>` link.
   - Check `status` lists the skill for supported agents. Read each installed `foveo/SKILL.md` and check it scopes retrieval and resolution to the requested batch. Confirm unrelated files survive.
   - Re-run `init --no-open --no-pair --port <PORT>` and confirm it reports `[up to date]` without duplicating config entries.
3. **Complete 1-click browser pairing:**
   - Open the printed `http://127.0.0.1:<PORT>/pair#<nonce>` URL in Chromium.
   - Wait for auto-pairing to complete, then take a screenshot of the confirmation page.
   - Verify:
     - The page updates to **Extension paired** and **You can close this tab.** with a green checkmark state.
     - The `#<nonce>` fragment is immediately stripped from `window.location.hash` / address bar.
4. **Verify single-use replay rejection:**
   - Open the exact same `/pair#<nonce>` URL a second time in a new tab.
   - Verify it fails cleanly with **"Pairing failed"** and an actionable recovery hint (never silently re-pairing).
5. **Confirm green Connected badge in popup:**
   - Reopen the toolbar popup and take a screenshot.
   - Verify the badge is green **Connected** and both disclosure rows are closed.
   - Open **Connection settings**. Check that the Bridge URL matches `http://127.0.0.1:<PORT>` and the code field is empty.
   - Choose **Use token instead**. The token field should stay empty even when you click **Show**. Confirm the badge still says **Connected** without pasting anything.

## Visual & UX Inspection Checklist
- Inspect every screenshot taken during the journey.
- Does the popup look clean, uncrowded, and instantly understandable to someone who has never read the README?
- Does the `/pair` confirmation page clearly confirm success and tell the user what shortcut (`Alt+Shift+P`) to press next?
- Note any awkward wrapping, clipped text, confusing wording, or friction points.
