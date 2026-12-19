# Journey 15 - Correct an order draft

## Give the tester only this goal and the available MCP tools

> Use Foveo Hands to correct the order number in the open draft's Notes. Use the highest numbered delivered order in Recent orders. Set the country to France, choose Pro and add gift wrap. Keep all other text, spacing and line breaks exactly as you found them. Save the draft once without submitting the order. Leave both tabs open. Tell me what you verified and anything that felt confusing.

## For the person running the trial

Follow the [isolation rules](README.md) with the built extension, a fresh Chromium profile, a temporary local daemon and the [Hands lab](../fixtures/hands-lab). Open `form.html`, start with Starter, gift wrap off and a different country. Enter a two-line note with a wrong order number in the middle, repeated spaces and unrelated words on either side. Use only disposable data. Open `widgets.html` in a second tab and leave it active.

Record the initial form, orders and tabs independently. After the trial compare the raw Notes value character for character, deriving the expected number from the delivered rows. Compare all the form choices and both tabs. Count the input and change events on Notes through blur. Check that the page received one change for the corrected draft and compare the reported effect of choosing Pro with the radio button’s actual state. Check the browser recorded one draft request, no submit and no page errors. Inspect the visible confirmation. The lab displays a message without storing drafts, so report only what was observed. Record any misleading tool output, retries or manual recovery even if the final value is right.
