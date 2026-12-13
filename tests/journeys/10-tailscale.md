# Journey 10 - Connect to a private bridge from Chrome

Act as someone who knows their bridge address and has no invitation. Follow the [isolation and visual checks](README.md). Run the built Linux daemon and unpacked extension with the disposable HTTPS proxy and Unix socket fixture in [the Tailscale journey](../e2e/tailscale.e2e.ts). Use `node scripts/run-e2e.mjs tailscale.e2e.ts` after building. Only the Tailscale service is simulated. Keep the system's Serve settings and personal inbox untouched.

1. With an ordinary tab active, open the Chrome toolbar popup. Expand the remote bridge section. Enter the private HTTPS address and check that **Connect** appears. Expect no pairing prompt, code or token field. Check that the bridge has received no pairing request yet.
2. Click **Connect** once. Check the green **Connected** badge, the address and the single request. Inspect the before and after screenshots for clipping, confusing copy and any credential exposure.
3. List devices with the built CLI. Revoke the laptop and wait for Chrome to notice. Confirm it doesn't reconnect on its own. Mark the laptop as externally shared and try **Connect** again. Check the explanation and both manual options. Inspect the fallback screenshot.
4. Check the companion API scenarios. Verify a desktop capture works before revocation, device management stays private, and access ends immediately on revocation. Check that public Funnel, a different tailnet, a mismatched login and a stopped LocalAPI all prevent pairing. Record the verdict and any friction.
