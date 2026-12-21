# Journey 17 - Unified Connect, Independent Grants & Harmless Sample Verification

## Persona & Goal
You are setting up Foveo on a fresh browser profile and local hub, then later switching Eyes (captures) to a remote machine while keeping Hands (browser control) strictly on your local computer. You want one clear Connect entry that tells the truth about what is configured vs connected vs verified, never collapses Eyes and Hands into one credential, and recovers cleanly if one leg fails or a Hub drifts.

## Environment Setup (Isolated)
1. Build everything cleanly: `npm run build:all`.
2. Start two isolated daemons on ephemeral free ports in a temporary `HOME` / `FOVEO_DIR` (one acting as the local Hub, one behind a local HTTPS proxy acting as a remote Hub).
3. Launch real Chromium with `--load-extension=<abs>/packages/extension/dist` and an isolated user-data directory.

## Steps to Execute
1. **Verify zero-setup standalone Copy first:**
   - Open `http://127.0.0.1:<LOCAL_PORT>/sample` (the built-in harmless local sample form).
   - Open the Foveo popup. Confirm **Not connected**, coral **Start Pin Mode**, and **Works now with Copy.**
   - Start Pin Mode, drop one pin on **Save sample**, click **Copy**, and verify prompt + screenshot reach the clipboard with zero setup.
2. **Run Unified Connect (`--connect`) with independent Eyes + Hands grants:**
   - Run `node packages/mcp/dist/cli.js pair --connect --no-open --port <LOCAL_PORT>` and open the printed `http://127.0.0.1:<LOCAL_PORT>/pair?mode=connect#eyes=...&hands=...` link in Chromium.
   - Verify both rows (**Sending captures (Eyes)** and **Allowing control (Hands)**) complete independently, the nonces vanish from the address bar, and the **Test on sample** button appears.
   - Inspect `chrome.storage.local` (`foveoSettings` vs `foveoHands`) and confirm two distinct tokens (Eyes hex device token vs `fvh_` Hands executor token).
3. **Verify truthful four-state readiness:**
   - Open popup -> **Settings**. Before connecting an MCP client, verify **Configured** and **Browser** are active while **Agent** and **Sample** are NOT marked complete.
   - Connect a real MCP client (`claude-code`) to `/mcp`, refresh popup, and verify **Agent** flips active.
   - Click **Test sample** in popup Settings: confirm `/sample` opens and **Sample** flips to green/passed.
   - Run `node packages/mcp/dist/cli.js status --json --port <LOCAL_PORT>` and confirm `readiness`, `connectedAgents`, and `hands.browserConnected` agree with the popup.
4. **Verify partial failure & retry-only-failed-leg:**
   - Open `/pair?mode=connect#eyes=<validEyes>&hands=<bogusHands>`. Confirm `data-state="partial"`, **Eyes paired; Hands needs retry**, and Eyes stays saved.
   - Retry ONLY Hands via `/pair?mode=hands#<validHands>` and confirm the Eyes token is unchanged.
5. **Verify independent revocation & remote Eyes + local Hands preservation:**
   - Disconnect Eyes from popup Settings. Confirm Hands stays connected and can still run `hands_look` on `/sample`.
   - Pair Eyes to the remote HTTPS Hub. Verify opening `https://<remote>/pair?mode=connect#...` is refused immediately ("only on this computer") without modifying Eyes or Hands.
   - Turn Hands off in popup Settings. Confirm Eyes still delivers a pin to the remote Hub and zero pins land on the local Hub.
6. **Verify non-destructive mismatch recovery:**
   - Point Eyes at a local proxy returning a mismatched `version` on `/health`. Confirm the version mismatch notice appears while Eyes stays usable.
   - Flip `/health` to `401`. Confirm Settings still displays the configured Hub host and explains that Eyes needs re-pairing while Hands stays separate.

## Visual & UX Inspection Checklist
- Check popup Settings screenshots across before-agent, all-ready, version-mismatch, and unauthorized states: zero clipping, zero horizontal scroll, clear visual separation between Eyes and Hands.
- Check `/pair` screenshots in unified full-success and partial-failure states: both legs are readable at a glance and clearly state which grant is already safe.
