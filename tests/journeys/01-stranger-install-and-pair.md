# Journey 01 - First-Time Stranger Install & 1-Click Auto-Pairing

## Persona & Goal
You are a developer who just discovered Foveo. You have never configured it before. You want to load the Chrome extension, pair from a local source build without manually copying tokens, and confirm it is connected before the link expires.

## Environment Setup (Isolated)
1. Ensure the repo is freshly built: `npm run build:all`.
2. Create an isolated temp workspace directory with:
   - A clean temp `HOME` seeded with realistic pre-existing configs for at least Claude Code (`~/.claude.json`), Codex (`~/.codex/config.toml`), and Cursor (`~/.cursor/mcp.json`) containing unrelated existing entries.
   - An isolated temp `FOVEO_DIR` and an ephemeral free port (do **not** use port `47832` or the real `~/.foveo`).
3. **Check the CLI before setup.** You want to know which package your agent starts without waking the hub or changing any pins.
   - Pack `packages/mcp` and install the tarball into a separate temporary project. Use its local executable in a clean disposable home with an empty `FOVEO_DIR` and a free `FOVEO_PORT`. Check `--help` first. Only try the version flags if listed. Older builds can start the bridge for an unknown flag.
   - Keep stdin open. Run `--version` and `-V`. Expect one line matching the installed package version, a successful exit, no server and no new files. Try a typo such as `--versoin`. It must fail promptly with help on stderr. Repeat with a temporary listener on that port and check it receives no connection.
   - Start the installed executable without flags through a local MCP client. Check its reported version and HTTP health agree, then send and retrieve a synthetic pin. Stop the client. Age the test pin past retention, repeat the version checks and confirm the inbox, image and config are unchanged. Determine feature support from help and the running tools, never just the number.
4. Start the real built daemon on that ephemeral port (`node packages/mcp/dist/cli.js --daemon --port <PORT>`).
5. Launch real Chromium with `--load-extension=<abs>/packages/extension/dist` and an isolated user-data directory.

## Steps to Execute
1. **Check the unconfigured popup first:**
   - With an HTTP page active, open the Chrome toolbar popup.
   - Take a screenshot.
   - Check for **Not connected**, the coral **Start Pin Mode** button and **Works now with Copy**.
   - You only want Copy. Find and change your shortcut without connecting an agent. Start with the keyboard and record any label that makes setup sound required.
   - Check the gear's tooltip and accessible name are **Settings and shortcuts**. Press Enter. Expect a **Settings** heading, focus on **Back**, and collapsed agent setup. One Tab should reach **Keyboard shortcuts**. Escape should return focus to the gear. Repeat and press Enter on **Keyboard shortcuts**. Confirm Chrome opens `chrome://extensions/shortcuts`.
   - In Chrome assign an unused shortcut to **Toggle Foveo overlay**. Return to the page and check the popup shows the exact assignment. Clear it in Chrome and reopen the popup. Neither the button nor the toolbar title should advertise a key. Start Pin Mode using the button and copy a note before pairing.
   - Finish pinning, reopen the popup and choose **Connect an agent**. Verify the recommended setup instructions expand automatically. Activate **Back** from the keyboard, check focus returns to the connection link, then reopen it. Check **Mac app** on a Mac, **CLI setup** with `npx foveo init` and a Copy button, **Cursor** with both Cursor and VS Code buttons, and the setup guide link. Open **Advanced** and verify **Pair & connect** fits without scrolling. Choose **Use token instead** and verify **Save & test** fits too. Check **Show** and **Hide** with a dummy value. Close the popup.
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
     - The page updates to **Paired.** with instructions to choose **Start Pin Mode** and a **Closing tab in 3s…** countdown.
     - The `#<nonce>` fragment is immediately stripped from `window.location.hash` / address bar.
     - The tab closes itself. On a second pairing, **Keep open** stops the countdown and shows **Tab kept open**.
4. **Verify single-use replay rejection:**
   - Open the exact same `/pair#<nonce>` URL a second time in a new tab.
   - Verify it fails cleanly with **"Pairing failed"** and the retry command with a Copy button (never silently re-pairing).
5. **Confirm the connection in the popup:**
   - Reopen the toolbar popup and take a screenshot.
   - Verify the chip says **Hub ready** with a dot and the main view shows no setup choices.
   - Repeat the keyboard route to Chrome’s shortcuts with the hub connected. Check the same heading and shortcut position, no scrolling and no second pairing. Return to the regular page, reopen the gear and check the current connection row and **Disconnect** (it asks twice and turns red only on the second press). Open **Advanced** and check the Bridge URL matches `http://127.0.0.1:<PORT>` and the code field is empty.
   - Choose **Use token instead**. The token field should stay empty even when you click **Show**. Confirm the chip still says **Hub ready** without pasting anything.

6. **Check a real upgrade in a second disposable profile.**
   - Load the previous unpacked download. Pair once with the released CLI and send a note. Read the note and annotated image through a local MCP client. Close the browser and client, replace the extension files in the same folder and upgrade the bridge in the same temporary home. Reopen that profile without pairing again. The release rehearsal in `release-kit.e2e.ts` accepts this previous unpacked folder as `FOVEO_E2E_PREVIOUS_EXTENSION_DIR`.
   - Send a different note, retrieve its text and marked image, then open the popup. Expect **Hub ready** and both receipts within five seconds even if the previous worker is still running. Check the shortcut against Chrome again. Stop the hub while the popup stays open. Check **Hub offline**, Copy and Retry. Restart the same hub and verify recovery without setup.

## Visual & UX Inspection Checklist
- Inspect every screenshot taken during the journey.
- Does the popup look clean, uncrowded, and instantly understandable to someone who has never read the README?
- Does the `/pair` confirmation page clearly confirm success and give a next step that works without a keyboard shortcut?
- Note any awkward wrapping, clipped text, confusing wording, or friction points.
