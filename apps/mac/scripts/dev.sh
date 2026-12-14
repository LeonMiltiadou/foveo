#!/bin/zsh
# Foveo Dev: a hidden copy of Foveo that checks the stack by using it, while you keep working.
#   scripts/dev.sh build          build "Foveo Dev.app" into .build/dev
#   scripts/dev.sh check [dir]    build it, capture, wait, reach for "3 more", and check the stack opened
#
# It has its own bundle id, and a check runs it with its own throwaway home folder, so none of your
# settings, screenshots, clipboard or keys are touched. It never shows a window, a menu bar icon or a
# Dock icon (see DevCopy.swift). The pictures of its stack, drawn in memory, land in dir: a relative
# dir is from where you ran this, the default is .build/dev/check in the repo. Only its own three
# pictures there are replaced; nothing else in dir is touched. Never installs anything.
#
# FOVEO_DEV_BIN=path uses an app binary that's already built (the tests use the release build).
set -e
setopt no_bg_nice
PICTURES=(1-before-reach.png 2-at-the-pill.png 3-after-click.png)
[ -n "$2" ] && OUT=${2:a} || OUT=
cd "$(dirname "$0")/.."

if [ -n "$FOVEO_DEV_BIN" ]; then
  BIN=$FOVEO_DEV_BIN
else
  swift build
  BIN="$(swift build --show-bin-path)/Foveo"
fi
APP=".build/dev/Foveo Dev.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/Foveo"
SPARKLE_FRAMEWORK=.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework
if [ ! -d "$SPARKLE_FRAMEWORK" ]; then
  SPARKLE_FRAMEWORK=$(find .build/artifacts -name Sparkle.framework -type d | head -n 1)
fi
if [ -d "$SPARKLE_FRAMEWORK" ]; then
  ditto "$SPARKLE_FRAMEWORK" "$APP/Contents/Frameworks/Sparkle.framework"
  if ! otool -l "$APP/Contents/MacOS/Foveo" | grep -q '@executable_path/../Frameworks'; then
    install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/Foveo"
  fi
fi
cp Resources/Info.plist "$APP/Contents/Info.plist"
plist() { /usr/libexec/PlistBuddy -c "$1" "$APP/Contents/Info.plist" }
plist "Set :CFBundleIdentifier io.github.leonmiltiadou.foveo.dev"
plist "Delete :CFBundleURLTypes"
plist "Set :CFBundleName Foveo Dev"
plist "Set :CFBundleDisplayName Foveo Dev"
# Never in the Dock, even for the moment before it starts.
plist "Add :LSBackgroundOnly bool true"
# Ad-hoc only: a personal certificate would carry your name and team.
if [ -d "$APP/Contents/Frameworks/Sparkle.framework" ]; then
  SPARKLE_B="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
  codesign --force --sign - "$SPARKLE_B/XPCServices/Downloader.xpc" 2>/dev/null
  codesign --force --sign - "$SPARKLE_B/XPCServices/Installer.xpc" 2>/dev/null
  codesign --force --sign - "$SPARKLE_B/Autoupdate" 2>/dev/null
  codesign --force --sign - "$SPARKLE_B/Updater.app" 2>/dev/null
  codesign --force --sign - "$APP/Contents/Frameworks/Sparkle.framework" 2>/dev/null
fi
codesign --force --sign - "$APP" 2>/dev/null
echo "Built $APP"
[ "$1" = "check" ] || exit 0

OUT=${OUT:-$PWD/.build/dev/check}
mkdir -p "$OUT"
for picture in $PICTURES; do rm -f "$OUT/$picture"; done
HOME_DIR=$(mktemp -d -t foveo-dev)
CFFIXED_USER_HOME="$HOME_DIR" "$APP/Contents/MacOS/Foveo" --dev-check "$OUT" &
pid=$!
code=124
for _ in $(seq 1 600); do
  if ! kill -0 $pid 2>/dev/null; then
    wait $pid && code=0 || code=$?
    break
  fi
  sleep 0.1
done
if [ $code = 124 ]; then
  echo "Foveo Dev still running after 60 s; stopping it"
  kill $pid 2>/dev/null
fi
rm -rf "$HOME_DIR"
echo "Pictures of the hidden stack: $OUT"
exit $code
