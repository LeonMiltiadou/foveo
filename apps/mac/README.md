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
