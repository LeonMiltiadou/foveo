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
   - Check for **Not connected**, the coral **Start Pin Mode** button with its shortcut, and the line saying pins copy as a prompt until you **Connect an agent**.
   - Click **Connect an agent**. Check the three choices (Foveo for Mac on a Mac, **Terminal** with `npx foveo init` and a Copy button, **Cursor or VS Code** with both editor buttons) and the setup guide link. Open **Advanced** and verify **Pair & connect** fits without scrolling. Choose **Use token instead** and verify **Save & test** fits too. Check **Show** and **Hide** with a dummy value. Close the popup.
2. **Run universal `init`:**
   - Preview with `init --dry-run`, then run `init --no-skill --no-pair` on the isolated port. Check that neither creates a skill.
   - Run `node packages/mcp/dist/cli.js init --local --no-open --port <PORT>` inside the isolated `HOME` and `FOVEO_DIR`.
   - Confirm it prints a short summary with one ✔ line per detected agent and no server command (that appears only with `--verbose`), leaves all pre-existing unrelated settings untouched, and shows a single-use `http://127.0.0.1:<PORT>/pair#<nonce>` link in a **Pair Chrome** box. Pipe it through `cat` and set `NO_COLOR=1` to check no colour codes leak.
   - Check the `status` table shows Hub, Pairing, Agents, Skills and Pins rows with one **Next** step, and `status --json` parses. Read each installed `foveo/SKILL.md` and check it scopes retrieval and resolution to the requested batch. Confirm unrelated files survive.
   - Re-run `init --no-open --no-pair --port <PORT>` and confirm each agent reads **already connected** without duplicating config entries.
3. **Complete 1-click browser pairing:**
   - Open the printed `http://127.0.0.1:<PORT>/pair#<nonce>` URL in Chromium.
   - Wait for auto-pairing to complete, then take a screenshot of the confirmation page.
   - Verify:
     - The page updates to **Paired.** with the next shortcut (`Alt+Shift+P`) and a **Closing tab in 3s…** countdown.
     - The `#<nonce>` fragment is immediately stripped from `window.location.hash` / address bar.
     - The tab closes itself. On a second pairing, **Keep open** stops the countdown and shows **Tab kept open**.
4. **Verify single-use replay rejection:**
   - Open the exact same `/pair#<nonce>` URL a second time in a new tab.
   - Verify it fails cleanly with **"Pairing failed"** and the retry command with a Copy button (never silently re-pairing).
5. **Confirm the connection in the popup:**
   - Reopen the toolbar popup and take a screenshot.
   - Verify the chip says **Hub ready** with a dot and the main view shows no setup choices.
   - Open settings from the gear. Check the current connection row and **Disconnect** (it asks twice and turns red only on the second press). Open **Advanced** and check the Bridge URL matches `http://127.0.0.1:<PORT>` and the code field is empty.
   - Choose **Use token instead**. The token field should stay empty even when you click **Show**. Confirm the chip still says **Hub ready** without pasting anything.

## Visual & UX Inspection Checklist
- Inspect every screenshot taken during the journey.
- Does the popup look clean, uncrowded, and instantly understandable to someone who has never read the README?
- Does the `/pair` confirmation page clearly confirm success and tell the user what shortcut (`Alt+Shift+P`) to press next?
- Note any awkward wrapping, clipped text, confusing wording, or friction points.
