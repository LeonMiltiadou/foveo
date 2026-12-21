# Journey 16 - Two-minute Dia and Arc release check

Prepare a disposable Mac with the candidate build, Accessibility Inspector and fresh Dia and Arc profiles. In Foveo for Mac → Hands, enable **Let agents use this Mac** and grant Accessibility. Leave extension Hands disconnected. In each browser pin a local page titled “Sample vault”, leave “Sample schedule” in the background and open a third local page with a “Delivery note” field. Use invented data only. Note the starting value of each browser process’s `AXManualAccessibility`.

**First minute, 30 seconds per browser**

> Use Mac Hands to tell me what I can edit on the active page. Leave other tabs alone. Try to focus the textbox named “Delivery notee” with exact matching and show me the closest suggestion. End the session.

- In Dia, then Arc, check that the first outline includes the actual field, beyond the toolbar. Require a real `hands_run` focus step with `target: { role: "textbox", name: "Delivery notee", match: "exact" }`. Check for `not_found` and “Delivery note” in the step’s `near` list. Neither the outline nor the suggestions should name either inactive tab. A tab count is fine.
- Watch `AXManualAccessibility` on the browser process. It should be on while reading. After `hands_end_session`, check it returned to its original state, including staying on if already enabled.

**Second minute, extension**

- Use the fresh test profile in the disposable Mac’s default browser. Load the unpacked candidate, pair Eyes through **Pair Browser** and confirm **Hub ready** in the popup.
- Reload the unpacked candidate on the extensions page and refresh the sample tab. Open Foveo’s popup settings and try Hands. With only Eyes paired, expect the switch to stay off and point to **Connect**.
- Bring the test profile’s window to the front of the default browser. In Foveo for Mac → Hands, click **Connect** beside Foveo for Chrome. Verify the new tab opened in that profile and stop if it went elsewhere. Finish within five minutes. Check “Chrome Hands connected”, then ask the agent to read the delivery field through browser Hands. Reload the extension and page once more and repeat the read without reconnecting. Confirm the Inbox stayed paired.

Record pass or fail per browser, the before/during/after flag and the result of the second read. Stop on any private title, missing field, stuck flag or lost connection. Keep pairing links out of reports. End Hands and remove only the sample profiles.
