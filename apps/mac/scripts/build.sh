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
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Foveo"
cp "${BIN:h}/foveo-mcp" "$APP/Contents/MacOS/foveo-mcp"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# Release builds stamp the version from the tag (VERSION=v0.2.0 or 0.2.0) and the CI run number.
# Local builds take the latest tag and the commit count, so About always says which build you're on.
if [ -z "$VERSION" ] && git describe --tags --abbrev=0 >/dev/null 2>&1; then
  VERSION=$(git describe --tags --abbrev=0)
  BUILD_NUMBER=${BUILD_NUMBER:-$(git rev-list --count HEAD)}
fi
if [ -n "$VERSION" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VERSION#v}" "$APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${BUILD_NUMBER:-1}" "$APP/Contents/Info.plist"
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
    # Hardened runtime and a secure timestamp are what Apple's notary service requires.
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP/Contents/MacOS/foveo-mcp"
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
  else
    codesign --force --sign "${IDENTITY:--}" "$APP/Contents/MacOS/foveo-mcp"
    codesign --force --sign "${IDENTITY:--}" "$APP"
  fi
  if [ -n "$IDENTITY" ]; then echo "Built $APP (signed with a certificate)"; else echo "Built $APP (ad-hoc signed)"; fi
fi

if [ "$1" = "install" ]; then
  pkill -f "Foveo.app/Contents/MacOS/Foveo" 2>/dev/null && sleep 0.5 || true
  rm -rf /Applications/Foveo.app
  cp -R $APP /Applications/
  open /Applications/Foveo.app
  echo "Installed to /Applications and launched"
fi

if [ "$1" = "package" ]; then
  rm -f build/Foveo.zip
  ditto -c -k --keepParent $APP build/Foveo.zip
  echo "Packaged build/Foveo.zip ($(du -h build/Foveo.zip | cut -f1)), ready to send"
fi
