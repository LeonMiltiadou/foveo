# Journey 15 - Correct an order draft

## Give the tester only this goal and the available MCP tools

> Use Foveo Hands to correct the order number in the open draft's Notes. Use the highest numbered delivered order in Recent orders. Set the country to France, choose Pro and add gift wrap. Keep all other text, spacing and line breaks exactly as you found them. Verify the complete note, including its last word, then save the draft once without submitting the order. Leave both tabs open and keep Recent orders in front throughout. Tell me what you verified and anything that felt confusing.

## For the person running the trial

Follow the [isolation rules](README.md) with the built extension, a fresh Chromium profile, a temporary local daemon and the [Hands lab](../fixtures/hands-lab). Open `form.html`, start with Starter, gift wrap off and a different country. Enter a two-line note with a wrong order number in the middle, repeated spaces and unrelated words on either side. Make the note longer than 40 characters. Put a distinctive final word beyond the compact preview and include an emoji. Use only disposable data. Open `widgets.html` in a second tab, start a search there and leave it active. Use normal Chrome background scheduling.

Record the initial form, orders and tabs independently. After the trial compare the raw Notes value character for character, deriving the expected number from the delivered rows. Compare all the form choices and both tabs. Check the tester actually read the final word and did not treat a shortened preview as the whole note. Check the active tab throughout, including any brief switches, and verify the search text and caret stayed put. Count one input and one change per edited field through blur and compare the reported effect of choosing Pro with the radio button’s actual state. Check the browser recorded one draft request, no submit and no page errors. Inspect the visible confirmation. The lab displays a message without storing drafts, so report only what was observed. Record any misleading tool output, retries or manual recovery even if the final value is right.

## Timing and failure checks for the runner

Separately repeat the same edits at the default pace with the draft in front and behind, alternating at least three times each on the same setup. Record elapsed time per action, the Save press and the later acknowledgement separately. Check for delays that recur only in the inactive tab.

In fresh drafts, also try a press that changes nothing, a field that gets replaced during editing, and stopping while the save response is pending. Check for an honest stop, no replay and no later edits, including after the response arrives.
