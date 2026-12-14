# Journey 03 - Standalone 1-Click Copy (Zero MCP Setup)

## Persona & Goal
You are a curious visitor who loaded the Chrome extension first without installing or running the MCP server. You want to try pinning elements on a page right away and copy a clean, ready-to-paste prompt for ChatGPT, Claude, or any AI chat window - with zero format-tab clutter or confusing setup blockers.

## Environment Setup (Isolated)
1. Ensure the extension is freshly built (`npm run build:extension`).
2. Launch real Chromium with `--load-extension=<abs>/packages/extension/dist` and an isolated user-data directory.
3. Do **not** start any MCP server or daemon.
4. Serve a real local web page with at least two interactive elements and grant clipboard permissions if running automated Chromium.

## Steps to Execute
1. **Verify offline/unpaired UX is graceful:**
   - With an HTTP page active, open the Chrome toolbar popup and confirm **Start Pin Mode** is still immediately clickable even while the chip shows **Not connected** (no hard gate forcing MCP setup first).
2. **Drop 2 pins on the page:**
   - Open the sample web page and start Pin Mode.
   - Confirm the hint says **Click to pin · drag for a region · Esc to exit**. Press Esc, start again and confirm **Copy** sits beside **Connect agent** where Send would be. The hint should disappear on the first click.
   - Click **Connect agent**. Check it opens the toolbar popup on the connect choices and leaves your clipboard alone. Return to the original page.
   - Ask “What does this button say?” on one pin and “Is the label clear?” on the other.
   - Confirm there are no format tabs or cluttered chrome in the floating dock - just **Pin | Redact**, **Copy** and **Connect agent**.
3. **Click 1-click Copy:**
   - Click **Copy** in the floating dock.
   - Verify the **Copied prompt + screenshot** toast appears and the buttons stay in place. Check the clipboard holds both the text and a PNG with the numbered pins.
4. **Inspect the copied clipboard text:**
   - Check for `# Foveo Pins` and `## Pin Notes`. Answer both questions from the copied context without changing the app.
   - Read the exact clipboard text.
   - Verify it includes:
     - Page URL, title, and viewport metadata
     - Numbered pin list (`1.`, `2.`) with exact notes
     - Real CSS selectors, text excerpts, and key computed styles
     - Clean, scannable Markdown ready to paste straight into any LLM chat with zero noise or JSON dumps.

## Visual & UX Inspection Checklist
- Take a screenshot of the floating dock while unpaired with 2 pins dropped.
- Is it immediately obvious that **Copy** works standalone without MCP?
- Is the copied Markdown concise enough that a human developer would actually paste it into an AI chat?
