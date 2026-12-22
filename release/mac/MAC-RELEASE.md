# Foveo for Mac Release Checklist

Ship a signed and notarized `Foveo-<version>.dmg` that opens on any Mac running macOS 14 Sonoma or newer without Gatekeeper warnings.

## 1. Install a `Developer ID Application` certificate

Requires an active Apple Developer Program membership.

1. Open **Xcode > Settings > Accounts**, select your team, click **Manage Certificates**, and choose **+ > Developer ID Application** (not *Apple Development* or *Mac App Distribution*).
2. Confirm the certificate and private key are in your login keychain:

```sh
security find-identity -v -p codesigning
```

Copy the quoted string matching `"Developer ID Application: Your Name (TEAMID)"`.

> For GitHub Actions releases, open **Keychain Access**, right-click the **Developer ID Application** certificate (with its private key expanded), export it as `DeveloperID.p12` with a strong export password, and base64-encode it:
>
> ```sh
> base64 -i DeveloperID.p12 | pbcopy
> ```

## 2. Store a one-time `notarytool` profile

1. Generate an app-specific password at [account.apple.com](https://account.apple.com) under **Sign-In and Security > App-Specific Passwords**.
2. Save the credentials in Keychain under the profile name `foveo-notary`:

```sh
xcrun notarytool store-credentials "foveo-notary" \
  --apple-id "<your-apple-id-email>" \
  --team-id "<your-10-char-team-id>"
```

Paste the app-specific password when prompted. You only need to run this once per Mac.

## 3. Build, sign, notarize, and staple the DMG

From the repository root, build the universal (`arm64` + `x86_64`) app bundle and disk image:

```sh
./apps/mac/scripts/package-dmg.sh \
  --version 0.2.0 \
  --sign "Developer ID Application: Your Name (TEAMID)" \
  --notarize-profile "foveo-notary" \
  --sign-appcast
```

This builds `Foveo.app` with embedded `Sparkle.framework` and bundled `foveo-mcp`, signs Sparkle's XPC services, helpers, framework, and app inside-out with Hardened Runtime and a secure timestamp, creates a compressed drag-to-Applications disk image, waits for Apple notarization, staples the ticket, verifies Gatekeeper acceptance via `spctl`, EdDSA-signs the stapled DMG into `apps/web/public/appcast.xml`, and writes:

- `apps/mac/.build/release-dmg/Foveo-0.2.0.dmg`
- `apps/mac/.build/release-dmg/Foveo-0.2.0.dmg.sha256`
- `apps/web/public/appcast.xml`

For a fast local dry-run without Keychain signing or notarization:

```sh
./apps/mac/scripts/package-dmg.sh --arch native --skip-notarize
```

## 4. Publish the GitHub Release

Read the [release and npm trigger checklist](../RELEASE.md#coordinate-the-release) first. Publishing a stable GitHub Release manually can also publish the CLI. Keep the release, tag and signed assets on the same tested commit.

### Option A - From your Mac

Attach the notarized DMG and its matching SHA-256 file to the release for that exact commit, tagged `v<version>`. Verify the downloaded bytes before updating any links.

### Option B - Automated via GitHub Actions

Configure these five repository secrets in **Settings > Secrets and variables > Actions**:

| Secret | Value |
| --- | --- |
| `MACOS_CERT_P12` | Base64-encoded `Developer ID Application` `.p12` archive |
| `MACOS_CERT_PASSWORD` | Export password for the `.p12` archive |
| `APPLE_ID` | Apple ID email for `notarytool` |
| `APPLE_TEAM_ID` | 10-character Apple Developer Team ID |
| `APPLE_APP_PASSWORD` | App-specific password generated at `account.apple.com` |
| `SPARKLE_EDDSA_KEY` | Optional private EdDSA key from Sparkle's `generate_keys -x` for signing `appcast.xml` in CI (never commit this key) |

Once those secrets exist, either push the intended new `v<version>` tag or run the **Release Mac DMG** workflow manually from the **Actions** tab with `version` set and `publish_release` enabled (leaving `publish_release` off builds, notarizes, and uploads workflow artifacts without creating or updating a GitHub Release).

## 5. Update the Homebrew Cask

Update `version` and `sha256` in `release/mac/foveo.rb` (and in your Homebrew tap's `Casks/foveo.rb`) using the checksum of the exact published DMG:

- **Option A (local build):** set `VERSION` to the release version without its leading `v`.

```sh
cat "apps/mac/.build/release-dmg/Foveo-${VERSION}.dmg.sha256"
```

- **Option B (GitHub Actions build):** copy the pre-rendered `foveo.rb` from the workflow run's `Foveo-<version>-macos` artifact (or read the `.dmg.sha256` asset attached to the GitHub Release), since CI stamps `github.run_number` as `CFBundleVersion` and produces its own DMG digest.

Users can then install with `brew install --cask <your-tap>/foveo` or download `Foveo-<version>.dmg` straight from GitHub Releases.

## 6. Update Sparkle Appcast and DMG Download Links

Whenever you publish a new Mac release version:

1. Commit the signed `apps/web/public/appcast.xml` (generated locally via `--sign-appcast` or copied from the GitHub Actions `Foveo-<version>-macos` workflow artifact when `SPARKLE_EDDSA_KEY` is configured).
   Add the release notes as a `<description>` on the new item first; signing the same version again keeps them.
2. Update the direct DMG download URLs (and file size if changed) in:
   - `README.md` (`### Mac` download link)
   - `apps/web/src/links.ts` (`macDownload` and `macMeta`), the hero in `apps/web/src/App.tsx` and the first-run checks
3. Confirm the feed points to the exact published DMG with the right byte length, Sparkle signature and a higher build number. After the site deployment, verify the served feed and test the actual update from a previous installation on an isolated Mac.
