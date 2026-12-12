# Journey 06 - Try the demo, install Chrome and pair from source

Act as a first-time visitor. Use real Chromium and the built site on an ephemeral loopback port. Start with an empty browser profile and an isolated temporary home and store. Keep all bridge commands on a separate ephemeral port. Never include a pairing link or token in your report.

1. Try the record shop before installing anything.
   - At 1440×900, hover the clipped Checkout button. Check the component name and dimensions, click and cancel with Esc. Pin the faint price first, edit its note and press Enter. Save Checkout with the starter note. Redact the sample private note. Is the text gone? Pin the overlapping badge and use the save button.
   - Send to Agent. Check that the copied text reads `Check Foveo batch #1 (get_pins) and fix the items.` Open the MCP payload while the fixes play. Match the note, selector, component, original styles and HTML to the elements you pinned. Confirm redaction is true. Do you see the price darken, the button widen and the badge move, each with a green check?
   - Reset with Enter. Look for focus on Checkout, the original broken controls, the sample note and no leftover pins or prompt. At 390×844, check each note fits and save just Checkout. Toggle redaction twice, send again and confirm only Checkout changes. Check for sideways scrolling and console errors throughout.
2. Choose **Get the Chrome extension**. Check the site serves `/foveo-extension.zip` and the saved filename matches. Unzip the downloaded file and load the folder with `manifest.json` in the same profile. Before installing any bridge, click **Start Pin Mode** in the toolbar popup. Pin Checkout with “Make the full Checkout label visible.” Press Enter and click **Copy Prompt**. Check the clipboard for the note and `#checkout`. Click Done.
3. Expand **Pair an agent (optional)**. Can you tell which ZIP is for the extension and which to keep for your agent? Check the source ZIP link points to this repository’s main branch. Check Node.js 22, npm, the working directory and the time limit are clear on desktop and at 390×844. Compare both the displayed block and the clipboard with these three lines.

   ```sh
   npm ci
   npm run build:mcp
   node packages/mcp/dist/cli.js init --local --no-open
   ```

4. Use a fresh source folder without dependencies or built files. In CI use the branch under test. For a release check, verify the downloaded source against main. Use Node.js 22 and npm, a temporary home with an empty `.cursor` folder, and an ephemeral `FOVEO_PORT`. Run only the three known commands above with fixed argument lists. Never evaluate text from a page or clipboard as shell code. Check the fresh install reports no dependency warnings.
5. Open the private terminal link in the same profile within 60 seconds. Check for **Extension paired** and a clean address bar. Check the generated Cursor entry points to the new local build. Reopen Pin Mode before starting the agent. Confirm **Copy instead** preserves the note and selector.
6. Start the MCP client using that entry. List tools and confirm the agent sees a string batch ID, an optional screenshot switch and a list of pin IDs for resolution. Send the pin, compare the copied batch prompt with the demo, then call `get_pins` for the batch. Verify the note, `CheckoutButton`, selector and annotated PNG without the toast. Send a desktop shot into the same inbox. Resolve it, confirm the browser screenshot is unchanged, then call `resolve_pins` for the browser batch. Look for a green pin and no open batches in CLI status.
7. In another fresh profile, open a pairing link before loading the extension. Check the fresh-link command uses the local CLI and the correct port. Install the extension, click **Retry pairing** in the original tab and confirm success. Run the displayed command with known arguments and try the new link too.
8. Inspect the screenshots for clipping, confusing instructions or dead ends. Close only your test processes and remove disposable profiles and homes.
