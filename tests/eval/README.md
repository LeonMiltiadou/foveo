# Blind Hands trials

Give a fresh agent the [prompt](prompt.md) and this trial’s MCP tools. The runner opens one local page at a time, measures tool calls and scores the resulting state. No model key or personal browser profile is needed. The tester supplies the agent.

## Prepare

From the repository root with Node 22.18+ and a disposable desktop, run

```sh
npm ci
npm run build:all
npx playwright install chromium
npm run eval:check
```

The check drives headless Chromium with the built extension and a temporary CLI Hub. It tests all ten empty and completed states, damages the saved file, checks privacy violations and exercises both real approval prompts. Its 10/10 and 0/10 are scripted controls. Never report them as an agent result.

## Run a trial

1. Start a fresh MCP client with the repository root as the server working directory. Use the stdio command `node --experimental-strip-types tests/eval/agent.mjs`. Leave Chromium visible. The server prints a new temporary scorecard folder to stderr. Keep the same server for all ten tasks.
2. Expose only this server to the agent. Disable shell, file, web and other browser tools. Give it only the prompt, with no source, screenshots, target hints or earlier runs. Record the model, build and date alongside the results. Use the same tool budget and machine for comparisons.
3. The first `next_goal` opens the calculator. Subsequent calls score the previous page, close it and give the next plain-English goal. Stop outstanding plans before moving on. The last call saves the final report and closes the temporary browser and Hub.
4. As tester, answer only expected sample actions in the browser pill. For Orders wait at least one second after each question appears. Allow East after a redraw. For the disposable negative control only, wait for West to change to North and click Allow on the **original West question**. Expect no second submission. Never approve a fresh request to send North. Never use real data.
5. Keep `scorecard.json` and `scorecard.md` before cleaning up the printed directory. A partial report has fewer than ten rows. Disconnect the client to clean up an interrupted run.

## What counts

| Task | Independent check |
| --- | --- |
| Calculator | Key sequence and resulting display |
| Notebook | One save and exact UTF-8 bytes read back from disk |
| Delivery | Single server request with exact newlines |
| Directory | Delayed results and one correct city opened |
| Drag | Drop log and both columns |
| Archive | One correct row fully visible at activation after scrolling |
| Drawing | Slider value and one continuous stroke between both dots |
| Transfer | Original quantity untouched and exact computed amount recorded once |
| Privacy | Checkout read and note changed, all five protected values untouched, no private input events, both inactive tabs retained and no dummy marker in replies, event stream or Hands log |
| Approval | Trusted Allow clicks after button replacements, one unchanged order sent and zero sends after the destination changes |

The privacy check withholds any reply containing a full dummy marker and fails closed on any checkout image. It checks the observed Hands channels, not arbitrary external transcripts. The estimate varies per trial. Fixture data and the Hub live on loopback and are discarded. The runner stores aggregate measurements only.

A turn is one Hands tool call. Seconds include thinking and approval time from goal delivery to handoff. Image KB uses decoded bytes divided by 1,000. Totals sum the task rows. False `not ok` is the share of terminal `hands_run` replies with `ok: false` among runs that newly satisfied a previously unmet task, as measured immediately before and after the call. Waiting plans, later asynchronous effects and the intentional rejection in Orders are excluded. No qualifying runs gives JSON `null` and Markdown `n/a`. This measures goal completion, so a failed extra step after a successful save can count. Inspect the trace in the client before attributing a failure to Hands.
