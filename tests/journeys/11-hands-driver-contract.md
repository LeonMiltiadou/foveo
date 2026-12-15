# Journey 11 - Drive Hands from a wrapper

Act as a developer who wants their own approval tool in front of Foveo Hands. Follow the [isolation rules](README.md): build first, then run the built daemon with a temporary `HOME`, `FOVEO_DIR` and port. The browser executor ships separately, so start a small loopback executor of your own that speaks the long-poll channel the way [the driver contract test](../e2e/hands-driver-contract.e2e.ts) does. Never point anything at a real `~/.foveo` or port `47832`.

1. Start the daemon and connect an MCP client. Confirm only the Eyes tools are listed and `foveo hands status` says Hands is off. Read the `foveo hands --help` text as a first-timer and note anything unclear.
2. Run `foveo hands config --enable --clients driver-only`. Mint an executor token, a `hands:read,hands:run` token and a `hands:decide` token with `foveo hands token create`. Check each is printed once and that `~/.foveo/hands/tokens.json` holds no token text. Confirm the MCP client still lists no `hands_*` tool.
3. Connect your executor, then preview a two-step plan (fill a field, press **Send**) with the run token. Check the verdict, the tiers and that nothing ran. Preview it again with the keys in another order and confirm the same `plan_hash`.
4. Switch to `--approval external`. Run the plan with no decider listening and confirm it is denied at once with `no_decider`. Open the event stream with the decide token, run it again and answer the `decision.needed` event: first with the run token (expect 403), then with a wrong hash (expect 409), then allow it. Confirm the plan finishes and the executor saw exactly one run.
5. Search the event stream text and `~/.foveo/hands/log.jsonl` for the text you typed. It must appear only as a length. Check both files are private to your user.
6. Send a request with an `Origin` header and one with `X-Forwarded-For`, and confirm both are refused before any work happens. Record the verdict and any friction for a wrapper author.
