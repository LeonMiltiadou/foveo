# Publishing Foveo (`npm` + Chrome Web Store)

## Rehearse without publishing

Use a clean checkout of the exact candidate. A successful build, a store ZIP and a published release are separate milestones. Record the commit and the digest of each archive you actually test.

```sh
npm ci
npm run hands:check
npx playwright install chromium
npm run test:e2e
npm run build:cws
npm pack --workspace=packages/mcp --dry-run
```

- The end-to-end suite builds all workspaces. On headless Linux install Xvfb. Run [the first visitor journey](../tests/journeys/06-try-before-setup.md) against the built site and its ZIP, including an older CLI, a missing client, a preserved pairing and a new MCP delivery. Check the **actual clipboard image** as well as the prompt.
- Compare the unpacked contents of `apps/web/dist/foveo-extension.zip` and the store ZIP. Check manifest and package versions. The web build bundles the extension from this checkout, so a site deployment also changes the ZIP.
- Verify the production DMG and its published SHA-256 against the [Mac release checklist](mac/MAC-RELEASE.md). Confirm the deployed appcast's version, build, enclosure URL and byte length. Verify signing, notarization and an update from the previous build separately on macOS. Reading XML or checking a hash cannot prove those.
- Check the [feature requirements](../README.md#compatibility) against the actual artifacts. A source build can still carry the previous version number. Keep old download links and source-preview labels until their replacements are available.

## Coordinate the release

Before cutting a new release, use a fresh version across `packages/mcp/package.json`, `packages/extension/package.json`, `packages/extension/public/manifest.json`, the workspace lockfile and Mac packaging. The Node bridge reads its version from its package. Verify the packed CLI’s `--version` matches the installed package, HTTP health and MCP initialization. Check Mac health and MCP initialization separately. Run the rehearsal again and confirm both CI jobs pass on the release commit.

**Publishing a stable GitHub Release can publish to npm automatically.** Decide on the npm release before publishing the GitHub Release. A tag push can also trigger a signed [Mac release](../.github/workflows/release-mac.yml). Neither is a dry run.

## Publish the bridge on npm

The [npm workflow](../.github/workflows/publish-npm.yml) uses OIDC Trusted Publishing with provenance. Confirm the trusted publisher configuration before the release.

1. **One-time setup on npmjs.com (Trusted Publisher):**
   Open the `foveo` package settings on <https://www.npmjs.com>, go to **Publishing access → Trusted Publishers → GitHub Actions**, and add:
   - **Organization or user:** `LeonMiltiadou`
   - **Repository:** `foveo`
   - **Workflow filename:** `publish-npm.yml`
   - **Environment name:** *(leave blank)*
   - **Allowed actions:** enable direct `npm publish` (npm defaults newer Trusted Publisher configs to `npm stage publish`, while this workflow runs direct `npm publish --provenance --access public`).

   Keep **Require two-factor authentication and disallow tokens** (Bypass 2FA OFF) enabled.

2. **Optional local sanity check before releasing:**
   ```sh
   npm run build:mcp
   cd packages/mcp
   npm pack --dry-run
   ```
   Confirm the file list contains only `LICENSE`, `README.md`, `SKILL.md`, `package.json`, `hands/hands.schema.json` and `dist/*`.

3. **Publish via GitHub Actions:**
   - **Automatic on manual GitHub Release:** publish a non-draft, non-prerelease GitHub Release tagged `v<version>` matching `packages/mcp/package.json`'s `"version"`. The `Publish npm package` workflow automatically builds `packages/mcp`, verifies metadata and tag parity, logs `npm pack --dry-run`, skips cleanly if `foveo@<version>` is already live, and runs `npm publish --provenance --access public`.
   - **Manual trigger (or dry run):** go to **Actions → Publish npm package → Run workflow** on the intended release ref (check **dry_run** to validate and inspect `npm pack --dry-run` without publishing, or leave it unchecked to publish the current `packages/mcp/package.json` version on demand). Note: GitHub Releases created automatically by `release-mac.yml` using `GITHUB_TOKEN` do not fire `release: [published]` in GitHub Actions, so check for an existing publish run and, if needed, dispatch on the exact release ref. Dispatch defaults to a real publish and skips the release-event tag check. A skipped existing version does not replace its contents.

4. **Smoke-test the live published package from outside the repo:**
   ```sh
   npm view foveo@latest version dist.integrity
   npx -y foveo@latest --help
   npx -y foveo@latest init --dry-run
   ```

---

## Update the site and check the store separately

After verifying the released downloads, update the signed feed, direct links, version labels and compatibility notes together. Deploy the tested site explicitly. Verify the served ZIP and `https://usefoveo.com/privacy` before submitting anything. Check the existing item and its status in the developer console. A local archive or listing draft provides no evidence of submission, review or approval.

### Submit Foveo to the Chrome Web Store

1. **Build the store-ready ZIP** (from the repository root):
   ```sh
   npm run build:cws
   ```
   This validates `manifest.json` (Manifest V3, description <= 132 characters, exact 16/48/128 PNG icons, zero dotfiles or sourcemaps) and writes:
   `release/chrome-web-store/foveo-chrome-web-store.zip`

2. **Register / Sign in to Chrome Web Store Developer Console** (one-time $5 registration fee if first extension):
   Open <https://chrome.google.com/webstore/devconsole>.

3. **Upload the package:**
   - Open the existing item (use **New Item** only for the first submission) and upload `release/chrome-web-store/foveo-chrome-web-store.zip`.

4. **Fill in the Store Listing tab** using [`release/chrome-web-store/LISTING.md`](chrome-web-store/LISTING.md):
   - Paste the **Detailed Description**, set **Category** to `Developer Tools`, and set **Language** to `English`.
   - Upload **Store Icon** (`128x128`): `packages/extension/public/icons/icon-128.png`
   - Upload **Screenshots** (`1280x800`, 24-bit RGB PNGs) in order:
     1. `release/chrome-web-store/screenshots/01-pin-mode.png`
     2. `release/chrome-web-store/screenshots/02-redaction.png`
     3. `release/chrome-web-store/screenshots/03-popup-inbox.png`
     4. `release/chrome-web-store/screenshots/04-website-demo.png`
   - Upload **Small Promo Tile** (`440x280`, 24-bit RGB PNG):
     `release/chrome-web-store/promo-small-440x280.png`
   - Set **Homepage URL** (`https://usefoveo.com`) and **Support URL** (`https://github.com/LeonMiltiadou/foveo/issues`).

5. **Fill in the Privacy Practices tab** using [`release/chrome-web-store/LISTING.md`](chrome-web-store/LISTING.md):
   - Paste the **Single Purpose Description**.
   - Paste the exact justifications for `activeTab`, `scripting`, `storage`, `tabs`, and host permissions (`<all_urls>`).
   - Select **No, I am not using remote code**.
   - Review the data usage disclosures and certifications against the exact package, including any optional Hands capabilities.
   - Set **Privacy Policy URL** to `https://usefoveo.com/privacy` in your Developer Account / Privacy tab.

6. **Submit for Review:**
   - Click **Save Draft**, verify there are zero yellow/red missing-field banners, and click **Submit for Review**.

---

## Regenerating Store Screenshots Later

Whenever Foveo's UI changes, regenerate all 4 screenshots (`1280x800`) and the small promo tile (`440x280`) directly from the real built extension, live MCP daemon, and built website:

```sh
npm run build:all
node release/chrome-web-store/generate-assets.mjs
```
