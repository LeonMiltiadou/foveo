# Journey 11 - Drive Hands from a wrapper

Act as a developer who wants their own approval tool in front of Foveo Hands. Follow the [isolation rules](README.md): build first, then run the built daemon with a temporary `HOME`, `FOVEO_DIR` and port. This journey checks the hub on its own, so instead of Chrome start a small loopback executor of your own that speaks the long-poll channel the way [the driver contract test](../e2e/hands-driver-contract.e2e.ts) does. Never point anything at a real `~/.foveo` or port `47832`.

1. Start the daemon and connect an MCP client. Confirm only the Eyes tools are listed and `foveo hands status` says Hands is off. Read the `foveo hands --help` text as a first-timer and note anything unclear.
2. Run `foveo hands config --enable --clients driver-only`. Mint an executor token with `--surface mac`, a `hands:read,hands:run` token and a `hands:decide` token with `foveo hands token create`. Check each is printed once and that `~/.foveo/hands/tokens.json` holds no token text. Confirm the MCP client still lists no `hands_*` tool.
3. Connect your executor as `surface=mac` (tabs are refused with `browser_unavailable` in this mode), then preview a two-step plan (fill a field, press **Send**) with the run token. Check the verdict, the tiers and that nothing ran. Preview it again with the keys in another order and confirm the same `plan_hash`. Every call needs `?caller=<id>&caller_name=<name>` now. Leave it out once and check the refusal says what to add. Run a long plan, call as a second caller and check it is told whose the Mac is, then stop reading the plan and confirm it ends about 5 seconds later with `caller_gone`. Try an executor token made without `--surface` as `surface=mac` and confirm it is refused.
4. Switch to `--approval external`. Run the plan with no decider listening and confirm it is denied at once with `no_decider`. Open the event stream with the decide token, run it again and answer the `decision.needed` event: first with the run token (expect 403), then with a wrong hash (expect 409), then allow it. Confirm the plan finishes and the executor saw exactly one run.
5. Search the event stream text and `~/.foveo/hands/log.jsonl` for the text you typed. It must appear only as a length. Check both files are private to your user.
6. Send a request with an `Origin` header and one with `X-Forwarded-For`, and confirm both are refused before any work happens. Record the verdict and any friction for a wrapper author.
7. Run `foveo hands config --clients mcp --approval builtin --extension-id <id>` with a test extension ID. Connect a second executor with a separate token and `Origin: chrome-extension://<id>`. Advertise a different tab, call `look` on that tab and check the returned tab matches. Give the next poll a fresh label. Once that label appears in `hands status --json`, cancel the poll and confirm only the original executor remains connected. Run a fresh plan without a target and check that it finishes on the original executor with a matching `plan.finished` event.

Repeat on both hubs. Change only the picture identity between preview and run and require a hash mismatch before dispatch. Inspect `tools/list` for shared local target references, compare normal status with `include_hidden: true`, and send an overlong intent. Simulate a takeover during a plan, then try ending the session before and after the takeover event. Neither request may send Stop. Repeat with a handback after the plan finishes. Check a guarded app preview against its first-use prompt.

On each hub, ask the wrapper to check a stopped plan both in the wait response and by plan ID. Require `ok: false` and preserve the stop reason. Preview a Mac Format menu path and check the full path and approval tier. Reject it on a tab. A password refusal must say `secure_field` without running the plan.

Preview Save and Undo using both upper and lower case on each hub. Check the effective shortcut in each preview. Repeat with explicit Shift. Confirm both forms of Quit require approval.

## Approval deadlines

Use a disposable hub with an external approver and a short decision limit. Leave one request unanswered and stop another. After each, try the old decision again. Check that both late replies are rejected, the executor ran neither action and the next plan can start. Check the recorded route and outcome.

## Application menus and pending decisions

While the Mac is waiting for a decision, inspect a separate tab and preview a plan for it. Verify both reads work and the same decision remains pending. A second run must return the waiting plan ID and explain the available read operations. Exercise both hubs. Check a TextEdit wrap preview against an unresolved path, a different app and explicit ask and deny lists. Pass a mixed wrapping and Quit plan from the external approver to the pill. With TextEdit on the ask list, require both questions. Without that rule only Quit needs to ask. Decline before dispatch.

## Background approval and older executors

Run the shared hub journey against both hosts. Connect the older fixture and ask for marks and a delta. Check that the normal outline comes back with an explanation for each missing feature. Preview and run a background-only edit. Require a refusal and zero input at the fixture. With the current peer, preview the same edit, replace the field with an identical one and present the old approval. Verify the replacement stays untouched. Preview again, approve once, then resend the identical request. Check the original receipt, the route and one write in the app. Change only the background requirement with the same request ID and check for a conflict. Inspect exported events for leaked labels, receiver handles and pixels.
