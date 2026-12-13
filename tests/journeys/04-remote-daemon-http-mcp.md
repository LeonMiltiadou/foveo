# Journey 04 - Pair Chrome with a code from a running bridge

Act as someone whose coding agent runs on a different computer. Pair without reading or pasting the saved token. Follow the [isolation and visual checks](README.md). Never show a live code, pairing link or token in the report or screenshots.

## Get a code

1. Start the built CLI with `--daemon --port <PORT>` and closed stdin. Use an ephemeral port, temporary home and store. Keep the daemon running. Read its config in memory only for the API checks.
2. Run `node packages/mcp/dist/cli.js pair --url https://bridge.example.test/team --port <PORT> --no-open` with that same environment. Expect an immediate exit and no second listener. Check for a six-character code in two groups of three, the five-minute lifetime, a local Chrome link and a Mac link. Parse the Mac link locally. Check its URL and code match and the long-lived token is absent from both output streams. No connection to the example domain is needed.
3. On the local daemon, verify a web Origin cannot redeem the code. Redeem it with no Origin as a native app would, using lowercase and a space instead of the dash. Check the returned token matches the config in memory. Replay must return 401. Count that replay as the first failure. Expect 429 on the fifth failure and the next attempt. Verify the separate local Chrome link still works with a trusted Origin.
4. Stop the test daemon and start a fresh one. Repeat the command with `http://localhost:<PORT>` as the target so the test uses a real reachable address that differs from the daemon's internal loopback URL.

## Connect in the toolbar

1. With an ordinary page active, open the unpacked extension from the toolbar. Expand **Manual / Remote HTTPS bridge**. Check **Pair & Connect** is visible and the token field is hidden. Enter the target URL. Capture the empty code form.
2. Try a wrong code. Check for useful feedback and **Not paired**. Type the fresh code in lowercase without its dash and choose **Pair & Connect**. Confirm **Connected**, the entered URL and an empty code field. Capture the popup.
3. Collapse the settings and stop the daemon. Confirm **Paired · Waiting** and the Copy Prompt hint. Capture the popup. Restart the daemon on the same port and store. Confirm automatic reconnection.
4. In a separate profile check **Use token instead**, **Show** and **Hide** with a dummy value. **Save & Test** should show **Token mismatch** for a wrong token and **Connected** for the test token.

## Send and resolve

1. Check that unauthenticated and wrong-token requests to `/mcp` return 401 and an arbitrary web Origin returns 403 even with valid authentication.
2. Start Pin Mode, click a button, add a note and choose **Send to Agent**. Connect two Streamable HTTP MCP clients, one with Bearer authentication and one with X-Foveo-Token.
3. Use the first client's `get_pins` to check the note, selector and annotated PNG. Inspect the image. Use the second client's `resolve_pins` and check both the green pin and the resolved count on `/health`.
4. Inspect the toolbar captures for clipped labels, scrollbars, contrast and any visible credentials. Shut down the test processes and remove the temporary profile and store.
