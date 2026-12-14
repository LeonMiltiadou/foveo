# Publishing Foveo (`npm` + Chrome Web Store)

Everything required to publish `foveo` on npm and submit the Foveo Chrome extension to the Chrome Web Store is pre-built and verified in this folder.

---

## Pre-flight (from a clean `main` checkout)

Run the full build and test suite once before cutting a release:

```sh
git checkout main && git pull --ff-only
npm ci
npm run build:all
npm run build:cws
```

If you are bumping the version number for a new release:
- **npm (`foveo`):** update `"version"` in `packages/mcp/package.json`.
- **Chrome Web Store (`Foveo`):** update `"version"` in both `packages/extension/public/manifest.json` and `packages/extension/package.json`, then re-run `npm run build:cws`.

---

## Step 1: Deploy `/privacy` live to Vercel

Chrome Web Store checks that the Privacy Policy URL responds with `200 OK` before accepting a submission.

1. Deploy the latest `main` commit to production Vercel (since `git.deploymentEnabled` is `false` in `vercel.json`, trigger the production deploy explicitly).
2. Open `https://usefoveo.com/privacy` and confirm the Privacy Policy page loads cleanly.

---

## Step 2: Publish `foveo` on npm via OIDC Trusted Publishing (`npx foveo`)

`packages/mcp` is configured to publish as the unscoped `foveo` package (`dist/`, `SKILL.md`, `README.md`, `LICENSE`). When installed from npm (where `src/` is omitted), `foveo init` automatically registers `npx -y foveo` in detected coding agents.

Publishing uses **npm OIDC Trusted Publishing** from GitHub Actions (`.github/workflows/publish-npm.yml`) with `--provenance`, so **Bypass 2FA stays OFF** and **zero long-lived `NPM_TOKEN` secrets** exist in GitHub or on developer machines.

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
   Confirm the file list contains only `LICENSE`, `README.md`, `SKILL.md`, `package.json`, and `dist/*`.

3. **Publish via GitHub Actions:**
   - **Automatic on manual GitHub Release:** publish a non-draft, non-prerelease GitHub Release tagged `v<version>` matching `packages/mcp/package.json`'s `"version"`. The `Publish npm package` workflow automatically builds `packages/mcp`, verifies metadata and tag parity, logs `npm pack --dry-run`, skips cleanly if `foveo@<version>` is already live, and runs `npm publish --provenance --access public`.
   - **Manual trigger (or dry run):** go to **Actions → Publish npm package → Run workflow** on `main` (check **dry_run** to validate and inspect `npm pack --dry-run` without publishing, or leave it unchecked to publish the current `packages/mcp/package.json` version on demand). Note: GitHub Releases created automatically by `release-mac.yml` using `GITHUB_TOKEN` do not fire `release: [published]` in GitHub Actions, so run this workflow manually after a tag-triggered Mac release.

4. **Smoke-test the live published package from outside the repo:**
   ```sh
   cd /tmp
   npx -y foveo@latest --help
   npx -y foveo@latest status
   ```

---

## Step 3: Submit Foveo to the Chrome Web Store

1. **Build the store-ready ZIP** (from the repository root):
   ```sh
   npm run build:cws
   ```
   This validates `manifest.json` (Manifest V3, description <= 132 characters, exact 16/48/128 PNG icons, zero dotfiles or sourcemaps) and writes:
   `release/chrome-web-store/foveo-chrome-web-store.zip`

2. **Register / Sign in to Chrome Web Store Developer Console** (one-time $5 registration fee if first extension):
   Open <https://chrome.google.com/webstore/devconsole>.

3. **Upload the package:**
   - Click **New Item** and upload `release/chrome-web-store/foveo-chrome-web-store.zip`.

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
   - Under **Data Usage**, select **No** for all data collection categories and check the 3 required certification boxes.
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
