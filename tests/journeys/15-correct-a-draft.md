# Journey 15 - Correct an order draft

## Give the tester only this goal and the available MCP tools

> Use Foveo Hands to correct the order number in the open draft's Notes. Use the highest numbered delivered order in Recent orders. Keep all other text, spacing, line breaks and form choices exactly as you found them. Save the draft once without submitting the order. Leave both tabs open. Tell me what you verified and anything that felt confusing.

## For the person running the trial

Follow the [isolation rules](README.md) with the built extension, a fresh Chromium profile, a temporary local daemon and the [Hands lab](../fixtures/hands-lab). Open `form.html`, choose a non-default country and enter a two-line note with a wrong order number in the middle, repeated spaces and unrelated words on either side. Use only disposable data. Open `widgets.html` in a second tab and leave it active.

Record the initial form, orders and tabs independently. After the trial compare the raw Notes value character for character, deriving the expected number from the delivered rows. Check every other field and both tabs. Check the browser recorded one draft request, no submit and no page errors. Inspect the visible confirmation. The lab displays a message without storing drafts, so report only what was observed. Record any misleading tool output, retries or manual recovery even if the final value is right.
