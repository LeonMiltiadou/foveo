#!/bin/zsh
# Builds Foveo.app.
#   scripts/build.sh           build to build/Foveo.app
#   scripts/build.sh install   also copy it into /Applications and launch it
#   scripts/build.sh package   build for Apple Silicon + Intel and zip it for sharing
#
# Set VERSION (and optionally BUILD_NUMBER) to stamp a release version into the app.
set -e
cd "$(dirname "$0")/.."

if [ "$1" = "package" ] || [ "${BUILD_ARCH:-}" = "universal" ]; then
  swift build -c release --arch arm64 --arch x86_64
  BIN=.build/apple/Products/Release/Foveo
else
  swift build -c release
  BIN=.build/release/Foveo
fi
[ -f Resources/AppIcon.icns ] || scripts/make-icon.sh

APP=${APP_OUT:-build/Foveo.app}
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/Foveo"
cp "${BIN:h}/foveo-mcp" "$APP/Contents/MacOS/foveo-mcp"

SPARKLE_FRAMEWORK=.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework
if [ ! -d "$SPARKLE_FRAMEWORK" ]; then
  SPARKLE_FRAMEWORK=$(find .build/artifacts -name Sparkle.framework -type d | head -n 1)
fi
if [ ! -d "$SPARKLE_FRAMEWORK" ]; then
  echo "Error: Sparkle.framework not found in .build/artifacts" >&2
  exit 1
fi
ditto "$SPARKLE_FRAMEWORK" "$APP/Contents/Frameworks/Sparkle.framework"
if ! otool -l "$APP/Contents/MacOS/Foveo" | grep -q '@executable_path/../Frameworks'; then
  install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/Foveo"
fi
cp Resources/Info.plist "$APP/Contents/Info.plist"
# Release builds stamp the version from the tag (VERSION=v0.2.0 or 0.2.0) and the CI run number.
# Local source builds keep Info.plist's CFBundleShortVersionString (e.g. 0.2.0) rather than downgrading
# to the last published git tag, and automatically stamp the monotonic git commit count into
# CFBundleVersion plus the short commit hash into FoveoGitCommit so every build is distinct.
if [ -n "$VERSION" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VERSION#v}" "$APP/Contents/Info.plist"
fi
RESOLVED_BUILD_NUMBER="$BUILD_NUMBER"
if [ -z "$RESOLVED_BUILD_NUMBER" ]; then
  GIT_COUNT=$(git rev-list --count HEAD 2>/dev/null || true)
  if [[ "$GIT_COUNT" =~ ^[0-9]+$ ]] && [ "$GIT_COUNT" -gt 4 ]; then
    RESOLVED_BUILD_NUMBER="$GIT_COUNT"
  elif [ -n "$VERSION" ]; then
    RESOLVED_BUILD_NUMBER="1"
  fi
fi
if [ -n "$RESOLVED_BUILD_NUMBER" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${RESOLVED_BUILD_NUMBER}" "$APP/Contents/Info.plist"
fi
GIT_COMMIT=$(git rev-parse --short HEAD 2>/dev/null || true)
if [ -n "$GIT_COMMIT" ]; then
  if [ -n "$(git status --porcelain 2>/dev/null || true)" ]; then
    GIT_COMMIT="${GIT_COMMIT}-dirty"
  fi
  /usr/libexec/PlistBuddy -c "Delete :FoveoGitCommit" "$APP/Contents/Info.plist" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :FoveoGitCommit string ${GIT_COMMIT}" "$APP/Contents/Info.plist"
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Package the extension's existing page without a Node dependency.
sed -n '/<!doctype html>/,/<\/html>/p' ../../packages/mcp/src/pairing.ts | sed '1s/^.*<!doctype/<!doctype/' > "$APP/Contents/Resources/pair.html"
grep -q 'data-foveo-pair="1"' "$APP/Contents/Resources/pair.html"
cp ../../packages/mcp/SKILL.md "$APP/Contents/Resources/SKILL.md"
cp Resources/MenuBarTemplate*.png "$APP/Contents/Resources/"
# Shipped inside the app so Settings › Advanced › Uninstall Foveo… works without this folder.
cp scripts/uninstall.sh "$APP/Contents/Resources/uninstall.sh"

# Signing:
# - SIGN_IDENTITY, when set, always wins (e.g. "Developer ID Application: Your Name (TEAMID)").
# - Builds you share (package) only ever use a Developer ID certificate, the kind that opens cleanly on
#   other Macs. A personal or work "Apple Development" certificate carries your email and team, so it
#   stays off anything you hand to someone else; without a Developer ID the zip is ad-hoc signed.
# - Local builds use any development certificate, so macOS keeps your permissions between builds.
if [ "${SKIP_SIGN:-0}" != "1" ]; then
  if [ -n "$SIGN_IDENTITY" ]; then
    IDENTITY=$SIGN_IDENTITY
  elif [ "$1" = "package" ]; then
    IDENTITY=$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/ {print $2; exit}')
  else
    IDENTITY=$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development|Developer ID/ {print $2; exit}')
  fi
  if [[ "$IDENTITY" == Developer\ ID* ]]; then
    # Hardened runtime, secure timestamp, and inside-out signing of Sparkle XPCs are required for Apple notarization.
    SIGN_FLAGS=(--force --options runtime --timestamp --sign "$IDENTITY")
  else
    SIGN_FLAGS=(--force --sign "${IDENTITY:--}")
  fi
  SPARKLE_B="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
  codesign "${SIGN_FLAGS[@]}" "$SPARKLE_B/XPCServices/Downloader.xpc"
  codesign "${SIGN_FLAGS[@]}" "$SPARKLE_B/XPCServices/Installer.xpc"
  codesign "${SIGN_FLAGS[@]}" "$SPARKLE_B/Autoupdate"
  codesign "${SIGN_FLAGS[@]}" "$SPARKLE_B/Updater.app"
  codesign "${SIGN_FLAGS[@]}" "$APP/Contents/Frameworks/Sparkle.framework"
  codesign "${SIGN_FLAGS[@]}" "$APP/Contents/MacOS/foveo-mcp"
  # The app's own entitlements (mic for the optional on-device voice note) go on the app alone.
  codesign "${SIGN_FLAGS[@]}" --entitlements Resources/Foveo.entitlements "$APP"
  codesign --verify --deep --strict --verbose=2 "$APP"
  if [ -n "$IDENTITY" ]; then echo "Built $APP (signed with a certificate)"; else echo "Built $APP (ad-hoc signed)"; fi
fi

if [ "$1" = "install" ]; then
  pkill -f "Foveo.app/Contents/MacOS/Foveo" 2>/dev/null && sleep 0.5 || true
  rm -rf /Applications/Foveo.app
  cp -R $APP /Applications/
  # Nudge LaunchServices so Spotlight, Raycast and the Dock pick up a changed icon instead of a cached one.
  # Both calls are quiet and non-disruptive: no Finder or Dock restart, and failures never stop the install.
  touch /Applications/Foveo.app 2>/dev/null || true
  LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  [ -x "$LSREGISTER" ] && "$LSREGISTER" -f /Applications/Foveo.app >/dev/null 2>&1 || true
  open /Applications/Foveo.app
  echo "Installed to /Applications and launched"
fi

if [ "$1" = "package" ]; then
  rm -f build/Foveo.zip
  ditto -c -k --keepParent $APP build/Foveo.zip
  echo "Packaged build/Foveo.zip ($(du -h build/Foveo.zip | cut -f1)), ready to send"
fi
