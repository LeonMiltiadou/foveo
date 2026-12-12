#!/bin/zsh
# Removes Foveo and puts your Mac back the way it was before you installed it.
# Your screenshots themselves are never touched.
APP=/Applications/Foveo.app
BUNDLE_ID=io.github.leonmiltiadou.foveo

echo "Uninstalling Foveo…"

# Use a local build for recovery if the installed app has already been removed.
helper="$APP/Contents/MacOS/Foveo"
if [ ! -x "$helper" ]; then
  helper="${0:A:h:h}/build/Foveo.app/Contents/MacOS/Foveo"
fi
if [ ! -x "$helper" ]; then
  # Restore the thumbnail only if Foveo changed it. Keep all backups for full recovery.
  if original=$(defaults read "$BUNDLE_ID" original.show-thumbnail 2>/dev/null); then
    case "$original" in
      __unset__) defaults delete com.apple.screencapture show-thumbnail 2>/dev/null ;;
      0|1) defaults write com.apple.screencapture show-thumbnail -bool "$original" ;;
    esac
  fi
  echo "Foveo is missing. Settings backups were kept. Run scripts/build.sh then scripts/uninstall.sh from apps/mac to finish." >&2
  exit 1
fi

# Quit the installed app, then restore settings before removing the backups.
pkill -f "Foveo.app/Contents/MacOS/Foveo" 2>/dev/null && sleep 0.5
"$helper" --uninstall || exit 1

# Take it out of the Dock
if defaults read com.apple.dock persistent-apps 2>/dev/null | grep -q "Foveo.app"; then
  defaults export com.apple.dock - | python3 -c '
import plistlib, sys
d = plistlib.loads(sys.stdin.buffer.read())
d["persistent-apps"] = [a for a in d.get("persistent-apps", [])
    if "Foveo.app" not in a.get("tile-data", {}).get("file-data", {}).get("_CFURLString", "")]
sys.stdout.buffer.write(plistlib.dumps(d))' | defaults import com.apple.dock -
  killall Dock
  echo "• Removed it from the Dock"
fi

# Keep the library and edits intact, including any redactions.
rm -rf "$APP"
for id in $BUNDLE_ID; do
  defaults delete $id 2>/dev/null
  rm -rf ~/Library/Caches/$id ~/Library/HTTPStorages/$id "$HOME/Library/Saved Application State/$id.savedState"
done
echo "• Deleted the app and its settings"

# Forget the permissions you gave it (Screen Recording, Accessibility, folders)
tccutil reset All $BUNDLE_ID >/dev/null 2>&1
echo "• Cleared its privacy permissions"

echo "Done. Foveo is gone. Your screenshots are still where they were."
