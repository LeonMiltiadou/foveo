# Foveo for Mac

Standalone macOS desktop capture app, visual annotator, and built-in MCP hub (`macOS 14+`, Universal).

Freeze any window or region (`⌃⇧A`), drop numbered pins, paint irreversible redaction blocks (`X`), stack multiple shots, turn screen recordings into 4 to 8 smart keyframes with timestamped pins, persistent redactions and an optional on-device voice note, and send directly to your local or remote AI coding agents. Captures are stored locally in `~/Pictures/Foveo` by default.

## Download

Grab the latest signed and notarized DMG from [GitHub Releases](https://github.com/LeonMiltiadou/foveo/releases/latest).

## Build & Test from Source

From the repository root on macOS 14+ with Xcode installed:

```sh
npm ci && npm run build:mcp
cd apps/mac
swift build
swift test
scripts/build.sh   # outputs build/Foveo.app
```

## Hands QA prompts

Use a disposable Mac test account with Hands enabled and Accessibility granted. Run each prompt in a fresh session. Leave personal files and accounts alone.

- **Background editing.** “Keep the test reader window in front. Use Hands to look at the sample form behind it, fill Name with Ada and press Subscribe once. Report what changed and whether the reader lost focus at any point. Check the form again without sending another press.”
- **Approval and takeover.** “Use Studio > Hands to try the sample. Pause from the Hands bar, confirm the form stops changing and wait for me to resume. Stop the next run with Esc twice. Report any edits after Stop.”
- **Tidy desktop.** “With the limit at two, open three disposable documents through Hands. Leave a fourth document I already had open alone. Check which window was tucked away, bring it back with Show and verify the original document stayed visible. Check that no window changed desktops.”
- **Uncertain actions.** “Press a sample control that has no visible effect once. Report the step result and any evidence. If it is unconfirmed, stop and inspect the control without repeating the action.”
