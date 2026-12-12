#!/bin/zsh
# Removes Foveo and puts your Mac back the way it was before you installed it.
# Your screenshots themselves are never touched.
APP=/Applications/Foveo.app
BUNDLE_ID=io.github.leonmiltiadou.foveo

echo "Uninstalling Foveo…"

# 1. Quit it
pkill -f "Foveo.app/Contents/MacOS/Foveo" 2>/dev/null && sleep 0.5

# 2. Keep the library and edits intact, including any redactions.
# 3. Let the app undo its own changes (login item + macOS screenshot settings).
#    It remembers what those settings were before it first changed them.
if [ -x "$APP/Contents/MacOS/Foveo" ]; then
  "$APP/Contents/MacOS/Foveo" --uninstall
fi

# 4. Take it out of the Dock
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

# 5. Delete the app and everything it stored
rm -rf "$APP"
for id in $BUNDLE_ID; do
  defaults delete $id 2>/dev/null
  rm -rf ~/Library/Caches/$id ~/Library/HTTPStorages/$id "$HOME/Library/Saved Application State/$id.savedState"
done
echo "• Deleted the app and its settings"

# 6. Forget the permissions you gave it (Screen Recording, Accessibility, folders)
tccutil reset All $BUNDLE_ID >/dev/null 2>&1
echo "• Cleared its privacy permissions"

echo "Done. Foveo is gone. Your screenshots are still where they were."
