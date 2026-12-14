#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MAC_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

VERSION="${FOVEO_VERSION:-${VERSION:-}}"
BUILD_NUMBER="${BUILD_NUMBER:-${GITHUB_RUN_NUMBER:-}}"
ARCH="${FOVEO_ARCH:-universal}"
SIGN_IDENTITY="${FOVEO_SIGN_IDENTITY:-}"
NOTARY_PROFILE="${FOVEO_NOTARY_PROFILE:-}"
NOTARY_KEYCHAIN="${FOVEO_NOTARY_KEYCHAIN:-}"
SKIP_NOTARIZE=0

usage() {
  cat <<'EOF'
Usage: apps/mac/scripts/package-dmg.sh [options]

Builds Foveo.app + bundled foveo-mcp, signs with Hardened Runtime when a
Developer ID identity is configured, packages a drag-to-Applications UDZO DMG,
optionally notarizes + staples with Apple notarytool, and writes a SHA-256 file.

Options:
  --version <ver>              Release version (defaults to Info.plist or 0.1.0)
  --build-number <num>         CFBundleVersion (defaults to GITHUB_RUN_NUMBER or commit count)
  --arch <native|universal>    Target architecture (default: universal)
  --sign <identity>            Signing identity (or FOVEO_SIGN_IDENTITY env var)
  --notarize-profile <name>    notarytool keychain profile (or FOVEO_NOTARY_PROFILE env var)
  --notary-keychain <path>     Optional keychain file for notarytool (or FOVEO_NOTARY_KEYCHAIN)
  --skip-notarize              Skip Apple notarization and stapling (local dry-run)
  -h, --help                   Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      [[ $# -ge 2 ]] || { echo "Error: --version requires a value" >&2; exit 1; }
      VERSION="$2"
      shift 2
      ;;
    --build-number)
      [[ $# -ge 2 ]] || { echo "Error: --build-number requires a value" >&2; exit 1; }
      BUILD_NUMBER="$2"
      shift 2
      ;;
    --arch)
      [[ $# -ge 2 ]] || { echo "Error: --arch requires native or universal" >&2; exit 1; }
      ARCH="$2"
      shift 2
      ;;
    --sign)
      [[ $# -ge 2 ]] || { echo "Error: --sign requires a certificate identity" >&2; exit 1; }
      SIGN_IDENTITY="$2"
      shift 2
      ;;
    --notarize-profile)
      [[ $# -ge 2 ]] || { echo "Error: --notarize-profile requires a profile name" >&2; exit 1; }
      NOTARY_PROFILE="$2"
      shift 2
      ;;
    --notary-keychain)
      [[ $# -ge 2 ]] || { echo "Error: --notary-keychain requires a keychain path" >&2; exit 1; }
      NOTARY_KEYCHAIN="$2"
      shift 2
      ;;
    --skip-notarize)
      SKIP_NOTARIZE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: unknown argument '$1'" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ "$ARCH" != "native" && "$ARCH" != "universal" ]]; then
  echo "Error: --arch must be 'native' or 'universal' (got '$ARCH')" >&2
  exit 1
fi

if [[ -z "$VERSION" ]]; then
  VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$MAC_DIR/Resources/Info.plist" 2>/dev/null || true)"
  VERSION="${VERSION:-0.1.0}"
fi
VERSION="${VERSION#v}"

if [[ ! "$VERSION" =~ ^[0-9A-Za-z._+-]+$ ]]; then
  echo "Error: invalid version '$VERSION'" >&2
  exit 1
fi

if [[ -z "$BUILD_NUMBER" ]]; then
  BUILD_NUMBER="$(git -C "$MAC_DIR" rev-list --count HEAD 2>/dev/null || echo 1)"
fi

if [[ "$SIGN_IDENTITY" == "-" ]]; then
  echo "Error: --sign requires a real Developer ID certificate identity, not ad-hoc '-'" >&2
  exit 1
fi

if [[ -z "$SIGN_IDENTITY" && -n "$NOTARY_PROFILE" && "$SKIP_NOTARIZE" -eq 0 ]]; then
  echo "Error: notarization requires --sign (or FOVEO_SIGN_IDENTITY) with a Developer ID Application certificate" >&2
  exit 1
fi

if [[ -n "$SIGN_IDENTITY" && -z "$NOTARY_PROFILE" && "$SKIP_NOTARIZE" -eq 0 ]]; then
  echo "Error: --sign was set without --notarize-profile (or FOVEO_NOTARY_PROFILE). Pass --notarize-profile to notarize, or --skip-notarize for a signed local test build." >&2
  exit 1
fi

OUT_DIR="$MAC_DIR/.build/release-dmg"
mkdir -p "$OUT_DIR"

STAGE_ROOT="$(mktemp -d "$OUT_DIR/stage.XXXXXX")"
NOTARY_LOG="$STAGE_ROOT/notarytool.log"
STAGE_DIR="$STAGE_ROOT/dmg"
STAGE_APP="$STAGE_DIR/Foveo.app"

cleanup() {
  rm -rf "$STAGE_ROOT"
}
trap cleanup EXIT

mkdir -p "$STAGE_DIR"

echo "==> Building Foveo.app (version=$VERSION, build=$BUILD_NUMBER, arch=$ARCH)"
APP_OUT="$STAGE_APP" \
BUILD_ARCH="$ARCH" \
VERSION="$VERSION" \
BUILD_NUMBER="$BUILD_NUMBER" \
SKIP_SIGN=1 \
"$SCRIPT_DIR/build.sh"

for bin_name in Foveo foveo-mcp; do
  bin_path="$STAGE_APP/Contents/MacOS/$bin_name"
  if [[ ! -x "$bin_path" ]]; then
    echo "Error: expected executable missing at $bin_path" >&2
    exit 1
  fi
  if [[ "$ARCH" == "universal" ]]; then
    bin_archs="$(lipo -archs "$bin_path")"
    if [[ "$bin_archs" != *"arm64"* || "$bin_archs" != *"x86_64"* ]]; then
      echo "Error: expected universal binary for $bin_name, got architectures: $bin_archs" >&2
      exit 1
    fi
  fi
done

if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "==> Signing Foveo.app with Hardened Runtime ($SIGN_IDENTITY)"
  # Inner Mach-O executables must be signed individually before the outer bundle so notarization accepts nested code.
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$STAGE_APP/Contents/MacOS/foveo-mcp"
  codesign --force --options runtime --timestamp --deep --sign "$SIGN_IDENTITY" "$STAGE_APP"
  codesign --verify --deep --strict --verbose=2 "$STAGE_APP"

  sign_details="$(codesign -dv --verbose=4 "$STAGE_APP" 2>&1)"
  if grep -q "Signature=adhoc" <<<"$sign_details"; then
    echo "Error: expected certificate signature on Foveo.app, found ad-hoc signature" >&2
    exit 1
  fi
  if ! grep -Eq "flags=.*\(.*runtime.*\)" <<<"$sign_details"; then
    echo "Error: Hardened Runtime flag missing on Foveo.app signature" >&2
    exit 1
  fi
else
  echo "==> Dry-run mode: applying local ad-hoc signature without accessing Keychain"
  # Apple Silicon refuses to execute Mach-O binaries whose bundle Info.plist changed after linker signing unless re-signed.
  codesign --force --sign - "$STAGE_APP/Contents/MacOS/foveo-mcp"
  codesign --force --sign - "$STAGE_APP"
  codesign --verify --deep --strict "$STAGE_APP"
fi

ln -s /Applications "$STAGE_DIR/Applications"

DMG_NAME="Foveo-${VERSION}.dmg"
DMG_PATH="$OUT_DIR/$DMG_NAME"
SHA_PATH="${DMG_PATH}.sha256"
rm -f "$DMG_PATH" "$SHA_PATH"

echo "==> Creating compressed UDZO disk image: $DMG_PATH"
hdiutil create \
  -volname "Foveo" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "==> Signing disk image container"
  codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"
  codesign --verify --verbose=2 "$DMG_PATH"
fi

if [[ "$SKIP_NOTARIZE" -eq 0 && -n "$NOTARY_PROFILE" ]]; then
  echo "==> Submitting $DMG_NAME to Apple Notary Service (profile: $NOTARY_PROFILE)"
  notary_args=(submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait)
  if [[ -n "$NOTARY_KEYCHAIN" ]]; then
    notary_args+=(--keychain "$NOTARY_KEYCHAIN")
  fi

  notary_ok=1
  if ! xcrun notarytool "${notary_args[@]}" 2>&1 | tee "$NOTARY_LOG"; then
    notary_ok=0
  elif ! grep -q "status: Accepted" "$NOTARY_LOG"; then
    notary_ok=0
  fi

  if [[ "$notary_ok" -ne 1 ]]; then
    submission_id="$(awk '/id:/ {print $2; exit}' "$NOTARY_LOG" || true)"
    if [[ -n "$submission_id" ]]; then
      echo "==> Fetching Apple notarization failure log for submission $submission_id" >&2
      log_args=(log "$submission_id" --keychain-profile "$NOTARY_PROFILE")
      if [[ -n "$NOTARY_KEYCHAIN" ]]; then
        log_args+=(--keychain "$NOTARY_KEYCHAIN")
      fi
      xcrun notarytool "${log_args[@]}" >&2 || true
    fi
    exit 1
  fi

  echo "==> Stapling notarization ticket and verifying Gatekeeper assessment"
  xcrun stapler staple "$DMG_PATH"
  xcrun stapler validate "$DMG_PATH"
  spctl --assess -vv --type open --context context:primary-signature "$DMG_PATH"
else
  echo "==> Skipping notarization and Gatekeeper assessment (unsigned or --skip-notarize)"
fi

# Checksum must be computed after stapling because attaching the notarization ticket mutates the DMG trailer.
(
  cd "$OUT_DIR"
  shasum -a 256 "$DMG_NAME" > "${DMG_NAME}.sha256"
  shasum -a 256 -c "${DMG_NAME}.sha256" >/dev/null
)

SHA_VALUE="$(awk '{print $1}' "$SHA_PATH")"
echo "==> Done"
echo "    DMG:    $DMG_PATH"
echo "    SHA256: $SHA_VALUE ($SHA_PATH)"
