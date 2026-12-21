# Journey 16 - Two-minute Dia and Arc release check

Prepare a disposable Mac with the candidate build, Accessibility Inspector and fresh Dia and Arc profiles. Grant Foveo Accessibility. Start with the extension disconnected. In each browser pin a local page titled “Sample vault”, leave “Sample schedule” in the background and open a third local page with a “Delivery note” field. Use invented data only. Note the starting value of each browser process’s `AXManualAccessibility`.

**First minute, 30 seconds per browser**

> Use Mac Hands to tell me what I can edit on the active page. Leave other tabs alone. Find “Delivery notee” and show me the closest match. End the session.

- In Dia, then Arc, check that the first outline includes the actual field, beyond the toolbar. Neither the outline nor the suggestions should name either inactive tab. A tab count is fine.
- Watch `AXManualAccessibility` on the browser process. It should be on while reading. After `hands_end_session`, check it returned to its original state, including staying on if already enabled.

**Second minute, extension**

- Reload the unpacked candidate on the extensions page and refresh the sample tab. Open Foveo’s popup settings and try Hands. With only Eyes paired, expect the switch to stay off and point to **Connect**.
- In Foveo for Mac → Hands, click **Connect** beside Foveo for Chrome. Open the link in the test profile. Check “Chrome Hands connected”, then ask the agent to read the delivery field through browser Hands. Reload the extension and page once more and repeat the read without reconnecting. Confirm the Inbox stayed paired.

Record pass or fail per browser, the before/during/after flag and the result of the second read. Stop on any private title, missing field, stuck flag or lost connection. Keep pairing links out of reports. End Hands and remove only the sample profiles.
