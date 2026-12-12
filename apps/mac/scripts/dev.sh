#!/bin/zsh
# Stackling Dev: a hidden copy of Stackling that checks the stack by using it, while you keep working.
#   scripts/dev.sh build          build "Stackling Dev.app" into .build/dev
#   scripts/dev.sh check [dir]    build it, capture, wait, reach for "3 more", and check the stack opened
#
# It has its own bundle id, and a check runs it with its own throwaway home folder, so none of your
# settings, screenshots, clipboard or keys are touched. It never shows a window, a menu bar icon or a
# Dock icon (see DevCopy.swift). The pictures of its stack, drawn in memory, land in dir: a relative
# dir is from where you ran this, the default is .build/dev/check in the repo. Only its own three
# pictures there are replaced; nothing else in dir is touched. Never installs anything.
#
# STACKLING_DEV_BIN=path uses an app binary that's already built (the tests use the release build).
set -e
setopt no_bg_nice
PICTURES=(1-before-reach.png 2-at-the-pill.png 3-after-click.png)
[ -n "$2" ] && OUT=${2:a} || OUT=
cd "$(dirname "$0")/.."

if [ -n "$STACKLING_DEV_BIN" ]; then
  BIN=$STACKLING_DEV_BIN
else
  swift build
  BIN="$(swift build --show-bin-path)/Stackling"
fi
APP=".build/dev/Stackling Dev.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN" "$APP/Contents/MacOS/Stackling"
cp Resources/Info.plist "$APP/Contents/Info.plist"
plist() { /usr/libexec/PlistBuddy -c "$1" "$APP/Contents/Info.plist" }
plist "Set :CFBundleIdentifier io.github.leonmiltiadou.stackling.dev"
plist "Set :CFBundleName Stackling Dev"
plist "Set :CFBundleDisplayName Stackling Dev"
# Never in the Dock, even for the moment before it starts.
plist "Add :LSBackgroundOnly bool true"
# Ad-hoc only: a personal certificate would carry your name and team.
codesign --force --sign - "$APP" 2>/dev/null
echo "Built $APP"
[ "$1" = "check" ] || exit 0

OUT=${OUT:-$PWD/.build/dev/check}
mkdir -p "$OUT"
for picture in $PICTURES; do rm -f "$OUT/$picture"; done
HOME_DIR=$(mktemp -d -t stackling-dev)
CFFIXED_USER_HOME="$HOME_DIR" "$APP/Contents/MacOS/Stackling" --dev-check "$OUT" &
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
  echo "Stackling Dev still running after 60 s; stopping it"
  kill $pid 2>/dev/null
fi
rm -rf "$HOME_DIR"
echo "Pictures of the hidden stack: $OUT"
exit $code
