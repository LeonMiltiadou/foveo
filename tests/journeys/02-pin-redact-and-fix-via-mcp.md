# Journey 02 - Pin, Redact, Send & Resolve via Live MCP

## Persona & Goal
You are a developer reviewing a local web app that has both light and dark UI sections, a sensitive API key on screen, and a live console error. You want to drop 2 numbered pins with fix notes, cancel an accidental click with `Esc`, irreversibly blur the secret before sending, send everything to your coding agent via MCP, verify the agent receives an accurate annotated screenshot + DOM context, and watch Chrome flip the pins to green resolved checkmarks once the agent finishes.

## Environment Setup (Isolated)
1. Start from a paired Chromium session from Journey 01 (built unpacked extension + live built `packages/mcp/dist/cli.js --daemon --port <PORT>` on an isolated temp `FOVEO_DIR`).
2. Serve a real local sample web app containing:
   - A light section with a heading, subtitle, and primary CTA button.
   - A dark section with a low-contrast button and a visible fake secret string (e.g. `HIDDEN_SAMPLE_TEXT`).
   - A live `console.error(...)` triggered once Pin Mode is active.

## Steps to Execute
1. **Activate Pin Mode on the app tab:**
   - Open the sample web app and toggle Pin Mode via the extension.
   - Confirm the floating bottom dock reads `[● No pins] [Pin | Redact] · [Copy] [Send to agent] ×`. Hover a few elements and check the neutral outline and `<Component />` label.
   - Trigger the live console error on the page.
2. **Drop Pin #1 on the light section:**
   - Click the primary CTA button.
   - Verify the note popover opens immediately with cursor focus inside the textarea.
   - Type a concise fix note (e.g. `"Align CTA button vertically with billing heading"`) and press `Enter`.
   - Confirm the coral numbered pin `1` and its element ring appear cleanly.
3. **Test accidental-click `Esc` cancellation:**
   - Click an unrelated paragraph/element by mistake.
   - Immediately press `Esc` without typing a note.
   - Verify the popover closes and **no stray pin** is left behind (dock still shows `1 pin`).
4. **Drop Pin #2 on the dark section:**
   - Click the dark-card button, enter `"Increase text contrast on the dark webhook button"`, and click **Save**.
   - Take a screenshot of the page showing both pins on light & dark surfaces plus the floating dock.
5. **Redact the sensitive secret region:**
   - Click **Redact** in the floating dock or press `R` (confirm active highlight + crosshair cursor).
   - Drag a rectangle covering the fake API key string and release.
   - Confirm the black `"Redacted"` box covers the key cleanly, then press `P` to return to Pin and take a screenshot.
6. **Send to agent:**
   - Click **Send to agent** in the floating dock (or press Cmd/Ctrl+Enter).
   - Confirm **Sent** and a short toast such as `Sent #1 · Prompt copied` appear, and check the returned PNG for any trace of the dock or note editor.
   - Exit Pin Mode and check the small receipt pill reads `#1 sent · Waiting for agent`.
7. **Act as the AI coding agent via live Streamable HTTP MCP:**
   - Connect a real MCP client to `http://127.0.0.1:<PORT>/mcp` with `Authorization: Bearer <token>`.
   - Call `get_pins` (`status: "open"`, `includeScreenshot: true`).
   - Save the returned base64 PNG to disk and **visually inspect it**!
   - Verify:
     - Both fix notes, exact CSS selectors, element text excerpts, computed styles, and the captured `console.error` are present in the text response, and the fake key shows only as `[REDACTED]`.
     - In the returned PNG: numbered pins `1` and `2` are crisp and legible on both light and dark backgrounds, dashed target rings align with the clicked elements, the floating dock is NOT captured in the screenshot, and the fake API key is **irreversibly covered with a solid mask and unreadable**.
8. **Resolve pins and verify Chrome live sync:**
   - Call `resolve_pins` (`all: true`, `resolution: "Centered CTA and increased dark webhook button contrast"`).
   - Return to the live Chrome tab and wait for the overlay's bridge sync (~4 seconds).
   - Take a screenshot of the resolved overlay state.
   - Verify the receipt pill reads `#1 resolved`, **View** restores both pins as **green with `✓`**, and the pins button reads `2 resolved`.
   - Call `clear_pins` and verify the daemon's `/health` counts return to `0` open / `0` resolved.

## Edge and editing checks
- Hover controls on white and black backgrounds. Compare the inspector dimensions with their bounding rectangles and check both ends of a long selector.
- Click a saved pin, add a second line with Shift+Enter, then press Esc. Reopen it and verify the original note and pin count.
- Shrink the window to phone width. Place a pin near each corner, type enough text to grow the note, and verify Save and Delete stay visible. Cancel each draft with Esc.
- Compare the two marker rings with the actual PNG returned by the agent. Confirm the dock and editor are absent from the capture.

## Visual & UX Inspection Checklist
- Open the captured **overlay screenshot**, **composited MCP PNG**, and **resolved-pins screenshot**.
- Is the secret key genuinely unreadable in the composited PNG?
- Are pins `1` and `2` positioned accurately relative to their elements (no DPR or scroll offset drift)?
- Do green resolved badges stand out clearly on both light and dark sections?
- Flag any subtle UI polish or interaction bugs you experienced along the way.
