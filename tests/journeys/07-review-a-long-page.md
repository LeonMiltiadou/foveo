# Journey 07 - Review a long page

You are checking a billing page with cramped heading spacing and a hard-to-read footer button. Report both problems in one batch. Follow the [isolation and visual checks](README.md) with the built extension and a temporary local daemon.

1. Pair Chrome, stop the test daemon and open the toolbar popup on the billing page. Look for the **Hub offline** chip, the offline row with **Retry**, and the footer line that opening an agent connects automatically. Check the last row is fully visible without scrolling. Restart the same daemon and confirm **Hub ready**.
2. Use a page over 2,200 pixels tall with a heading and subtitle at the top and a test key at the bottom. The tall billing fixture in the extension E2E suite provides this page. Start Pin Mode.
3. Trigger a real GET to `/api/broken?token=super-secret-value` returning 500, a POST via XMLHttpRequest returning 403, and a disconnected request. Confirm the page still receives the two responses and the rejected fetch.
4. Drag across the heading and subtitle, then press Esc before releasing. Verify no badge appears. Drag again from bottom right to top left. Check the coral region outline, corner pin and focused note. Save a spacing note, reopen the badge and cancel an edit. Check the original note survives.
5. Scroll to the footer. Click the button to pin it, save a contrast note, switch to Redact and cover the test key. Send once. Read the batch via Streamable HTTP MCP with `get_pins`.
6. Inspect both PNGs. The heading region belongs in the first, the footer badge and unreadable key in the second. Check for stray badges, the editor or toolbar. Match each caption to its image. Check the region dimensions, page position and two element excerpts.
7. Confirm the failed requests show methods, paths and statuses, including the network failure. Search the full response for the test token, query, fragment, headers and body values. Fail the journey if any appear.
8. Clear the batch, then clear the pins from the pins menu (**Clear all**, then the red **Clear N marks**). Repeat with two nearby pins followed by four more widely spaced views. Confirm the warning, four images and all six notes.
