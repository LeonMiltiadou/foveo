# Journey 04 - Always-On Daemon & Streamable HTTP `/mcp` with Custom Bridge URL

## Persona & Goal
You run your coding agents on a persistent dev box or across multiple concurrent sessions and want one always-on `--daemon` bridge serving Streamable HTTP `/mcp`, paired manually via the popup's **Bridge URL** and **Pairing token** fields.

## Environment Setup (Isolated)
1. Ensure the repo is freshly built: `npm run build:all`.
2. Allocate an ephemeral free port (not `47832`) and isolated temp `FOVEO_DIR` and `HOME`.
3. Spawn the real built daemon with stdin closed (`/dev/null` / `stdio: 'ignore'`):
   `node packages/mcp/dist/cli.js --daemon --port <PORT>`
4. Retrieve the generated token via `node packages/mcp/dist/cli.js --print-token`.
5. Launch real Chromium with `--load-extension=<abs>/packages/extension/dist`.

## Steps to Execute
1. **Verify daemon stays alive without stdin and enforces strict auth:**
   - Send an unauthenticated `POST http://127.0.0.1:<PORT>/mcp` -> expect `401`.
   - Send a wrong `Authorization: Bearer bad-token` request -> expect `401`.
   - Send a cross-origin `Origin: https://evil.example` request with a valid token -> expect `403`.
2. **Configure custom Bridge URL in the extension popup:**
   - With an HTTP page active, open the Chrome toolbar popup.
   - Expand **Manual / Remote HTTPS bridge**. Enter `http://127.0.0.1:<PORT>` into **Bridge URL** and an intentionally wrong token into **Pairing token**, then click **Save & Test**.
   - Verify the badge turns amber/red **Token mismatch** with clear feedback.
   - Replace the token with the real token from `--print-token`, click **Save & Test**, and verify the badge turns green **Connected**.
   - Take a screenshot of the connected popup showing the custom Bridge URL.
3. **Full pin -> Streamable HTTP `/mcp` -> resolve round-trip:**
   - Open a local web page, activate Pin Mode, drop a pin, and click **Send to Agent**.
   - Connect two concurrent `StreamableHTTPClientTransport` MCP clients (one authenticating via `Authorization: Bearer <token>`, the second via `X-Foveo-Token: <token>`).
   - Call `get_pins` from Client A and verify the pin note, DOM selector, and annotated PNG image block.
   - Call `resolve_pins` from Client B and verify Client A / `/health` and the browser overlay both reflect the resolved state.
   - Shut down the daemon cleanly with `SIGTERM` and confirm exit code `0`.

## Visual & UX Inspection Checklist
- Inspect the popup screenshot for both the **Token mismatch** error state and the **Connected** custom-URL state.
- Confirm the **Show/Hide** token button works cleanly and the form layout remains tidy without horizontal overflow.
