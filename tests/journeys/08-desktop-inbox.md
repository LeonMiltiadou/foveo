# Review desktop screenshots alongside a Chrome batch

Act as a reviewer working on a Mac app and a website in the same chat. Use the built CLI and Chromium with the isolation in [the QA guide](README.md). Drive the [desktop](../e2e/desktop.e2e.ts) and [first visit](../e2e/first-run.e2e.ts) journeys against a live daemon. Use the HTTP capture interface while the native Send to AI control is in development.

1. With no browser Origin header, post a PNG from Chromium, app and window names and a batch note to `/captures` using `X-Foveo-Token`. Leave out the URL and all pins. Confirm the response gives a batch prompt. Check `status` with `FOVEO_HOME` and inspect the image and note with `get_pins`. There should be no invented pin.
2. Submit five different frames to `/pins`. Add a point to the first and a bounding box to the last. List the pins in reverse order without DOM fields. Check all five image blocks are byte-identical to their source PNGs and appear in frame order. Verify the app, window and notes. Request text only and check there are no image blocks.
3. Resolve the first batch. Ask for resolved work, check the resolution and clear just that batch. The stack should still be intact. Resolve and clear it. Confirm the empty inbox. Try an empty stack and an invalid frame index, expecting rejection before storage.
4. Send a real pin with the unpacked extension, then post a desktop image to the same daemon. Confirm that an unfiltered request lists both batches without mixing images. Resolve only the desktop batch. Check the original browser image and selector are still available.
5. Close the clients and dispose of the temporary profile and store. Report any lost frame, context mismatch or change to the wrong batch.
