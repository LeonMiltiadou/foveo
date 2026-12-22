#!/usr/bin/env bash
# Capture short (5-second) real macOS screen recordings of Foveo Live HUD & takeover states
# inside a disposable macOS VM or local Apple Silicon checkout.
# Uses native macOS `screencapture -v -V <seconds> -x` (zero extra deps) and optionally
# transcodes to MP4 + extracts a crisp keyframe PNG when ffmpeg is available.
set -euo pipefail

OUT_DIR="${FOVEO_MAC_CLIPS_DIR:-./test-results/mac-hud-clips}"
DURATION="${FOVEO_CLIP_SECONDS:-5}"
CLIP_NAME="${FOVEO_CLIP_NAME:-mac-live-hud}"
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) OUT_DIR="$2"; shift 2 ;;
    --seconds) DURATION="$2"; shift 2 ;;
    --name) CLIP_NAME="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help)
      echo "Usage: scripts/record-mac-hud-clips.sh [--out <dir>] [--seconds 5] [--name <clip>] [--dry-run]"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

mkdir -p "$OUT_DIR"
MOV_FILE="${OUT_DIR}/${CLIP_NAME}.mov"
MP4_FILE="${OUT_DIR}/${CLIP_NAME}.mp4"
PNG_FILE="${OUT_DIR}/${CLIP_NAME}-keyframe.png"

if [[ "$DRY_RUN" == "1" ]]; then
  echo "[dry-run] Would record ${DURATION}s macOS clip -> ${MOV_FILE} (plus optional MP4 & keyframe PNG)"
  exit 0
fi

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: scripts/record-mac-hud-clips.sh requires macOS (screencapture)." >&2
  exit 1
fi

echo "==> Recording ${DURATION}s macOS screen clip to ${MOV_FILE}..."
screencapture -v -V "$DURATION" -x "$MOV_FILE"

if command -v ffmpeg >/dev/null 2>&1 && [[ -s "$MOV_FILE" ]]; then
  ffmpeg -y -loglevel error -i "$MOV_FILE" -movflags +faststart -pix_fmt yuv420p -c:v libx264 -crf 23 "$MP4_FILE" || true
  ffmpeg -y -loglevel error -i "$MOV_FILE" -ss 2.0 -vframes 1 "$PNG_FILE" || true
fi

echo "==> Saved clip: $MOV_FILE"
