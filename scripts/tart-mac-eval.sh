#!/usr/bin/env bash
# Disposable Tart macOS VM runner for Foveo Mac Hands blind-agent eval & 5-second HUD clips.
# Clones a clean base image (default: foveo-test-base), copies built Foveo + test fixtures over SSH,
# launches Foveo.app, executes the requested mode inside the VM, pulls back scorecards & clips,
# and deletes the clone.
#
# Bash 3.2-safe (macOS /bin/bash). Zero personal paths, zero host desktop interference.
# Configure via standard env vars:
#   FOVEO_TART_BASE       Base VM name (default: foveo-test-base)
#   FOVEO_TART_USER       SSH username inside VM (default: admin)
#   FOVEO_TART_PASSWORD   SSH password inside VM (uses sshpass or non-interactive expect fallback)
#   FOVEO_TART_SSH_KEY    Path to SSH private key for VM access (optional)
#   FOVEO_TART_CLONE      Disposable clone name (default: foveo-eval-<timestamp>-<pid>)
#   FOVEO_TART_MODE       gauntlet | clips | both (default: both)
#   FOVEO_TART_SUITE      core | dec22 | all (default: all)
#   FOVEO_TART_OUT        Local output directory for scorecards & clips (default: ./test-results/mac-eval-<ts>)
#   FOVEO_TART_HEADLESS   1 to pass --no-graphics to tart run (default: 0 for HUD screen recordings)
#   FOVEO_TART_VNC_CLIPS  auto | 1 | 0 host-side Tart --vnc-experimental clip recording (default: auto)
#   FOVEO_TART_NODE_BIN   Explicit path to node binary inside the VM (optional; auto-detected if unset)
#   FOVEO_APP_BUNDLE      Path to built Foveo.app bundle (default: apps/mac/build/Foveo.app)
#   FOVEO_CLIP_SECONDS    Duration in seconds for 5s HUD clips (default: 5)
#   FOVEO_TART_AGENT_CMD  Blind agent CLI command to run inside VM against tests/eval/mac/agent.mjs
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

BASE_VM="${FOVEO_TART_BASE:-foveo-test-base}"
VM_USER="${FOVEO_TART_USER:-admin}"
VM_PASS="${FOVEO_TART_PASSWORD:-}"
SSH_KEY="${FOVEO_TART_SSH_KEY:-}"
STAMP="$(date -u +%Y%m%d-%H%M%S)"
CLONE_VM="${FOVEO_TART_CLONE:-foveo-eval-${STAMP}-$$}"
MODE="${FOVEO_TART_MODE:-both}"
SUITE="${FOVEO_TART_SUITE:-all}"
OUT_DIR="${FOVEO_TART_OUT:-${REPO_ROOT}/test-results/mac-eval-${STAMP}}"
HEADLESS="${FOVEO_TART_HEADLESS:-0}"
VNC_CLIPS="${FOVEO_TART_VNC_CLIPS:-auto}"
NODE_BIN_HINT="${FOVEO_TART_NODE_BIN:-}"
APP_BUNDLE="${FOVEO_APP_BUNDLE:-${REPO_ROOT}/apps/mac/build/Foveo.app}"
CLIP_SECONDS="${FOVEO_CLIP_SECONDS:-5}"
AGENT_CMD="${FOVEO_TART_AGENT_CMD:-}"
BUILD_FIRST=0
DRY_RUN=0

usage() {
  cat <<'EOF'
Usage: scripts/tart-mac-eval.sh [options]

Options:
  --base <name>         Tart base VM image (default: $FOVEO_TART_BASE or foveo-test-base)
  --user <name>         VM SSH user (default: $FOVEO_TART_USER or admin)
  --mode <mode>         gauntlet | clips | both (default: both)
  --suite <suite>       core (10) | dec22 (7) | all (17) Mac gauntlet tasks (default: all)
  --out <dir>           Output directory for scorecards and clips
  --headless            Boot VM with --no-graphics (no video display; disables VNC clips)
  --vnc-clips           Record 5s clips host-side via Tart --vnc-experimental (bypasses guest SSH TCC)
  --no-vnc-clips        Use guest screencapture only (disable host-side VNC fallback)
  --clip-seconds <n>    HUD clip duration in seconds (default: 5)
  --app-bundle <path>   Path to Foveo.app bundle to sync & launch (default: apps/mac/build/Foveo.app)
  --node-bin <path>     Explicit path to node binary inside the VM (optional)
  --build               Build workspace and Foveo.app before syncing to VM
  --agent-cmd <cmd>     Blind agent CLI command to execute inside the VM
  --dry-run             Validate configuration and print planned actions without booting a VM
  -h, --help            Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --base) BASE_VM="$2"; shift 2 ;;
    --user) VM_USER="$2"; shift 2 ;;
    --mode) MODE="$2"; shift 2 ;;
    --suite) SUITE="$2"; shift 2 ;;
    --out) OUT_DIR="$2"; shift 2 ;;
    --headless) HEADLESS=1; shift ;;
    --vnc-clips) VNC_CLIPS=1; shift ;;
    --no-vnc-clips) VNC_CLIPS=0; shift ;;
    --clip-seconds) CLIP_SECONDS="$2"; shift 2 ;;
    --app-bundle) APP_BUNDLE="$2"; shift 2 ;;
    --node-bin) NODE_BIN_HINT="$2"; shift 2 ;;
    --build) BUILD_FIRST=1; shift ;;
    --agent-cmd) AGENT_CMD="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

case "$MODE" in
  gauntlet|clips|both) ;;
  *) echo "Invalid --mode '$MODE' (expected gauntlet, clips, or both)" >&2; exit 2 ;;
esac

case "$SUITE" in
  core|dec22|all) ;;
  *) echo "Invalid --suite '$SUITE' (expected core, dec22, or all)" >&2; exit 2 ;;
esac

case "$VNC_CLIPS" in
  auto|1|0) ;;
  *) echo "Invalid FOVEO_TART_VNC_CLIPS '$VNC_CLIPS' (expected auto, 1, or 0)" >&2; exit 2 ;;
esac

if [[ "$HEADLESS" == "1" && "$VNC_CLIPS" == "1" ]]; then
  echo "ERROR: --headless (--no-graphics) cannot be combined with --vnc-clips (Tart --vnc-experimental already runs without a host UI window while keeping a virtual display for VNC capture)." >&2
  exit 2
fi

USE_VNC_BOOT=0
if [[ "$HEADLESS" == "0" ]]; then
  if [[ "$VNC_CLIPS" == "1" ]]; then
    USE_VNC_BOOT=1
  elif [[ "$VNC_CLIPS" == "auto" ]] && [[ "$MODE" == "clips" || "$MODE" == "both" ]]; then
    USE_VNC_BOOT=1
  fi
fi

resolve_auth_mode() {
  if [[ -n "$SSH_KEY" ]]; then
    echo "ssh-key"
  elif [[ -n "$VM_PASS" ]]; then
    if command -v sshpass >/dev/null 2>&1; then
      echo "sshpass"
    elif command -v expect >/dev/null 2>&1; then
      echo "expect"
    else
      echo "password-missing-helper"
    fi
  else
    echo "ssh-default"
  fi
}

AUTH_MODE="$(resolve_auth_mode)"

if [[ "$DRY_RUN" == "1" ]]; then
  cat <<EOF
[dry-run] Foveo Tart macOS VM runner configuration:
  repo_root:     $REPO_ROOT
  base_vm:       $BASE_VM
  clone_vm:      $CLONE_VM
  vm_user:       $VM_USER
  ssh_auth:      $AUTH_MODE
  mode:          $MODE
  suite:         $SUITE
  headless:      $HEADLESS
  vnc_clips:     $VNC_CLIPS (boot --vnc-experimental: $USE_VNC_BOOT)
  clip_seconds:  $CLIP_SECONDS
  app_bundle:    $APP_BUNDLE
  vm_node_bin:   ${NODE_BIN_HINT:-<auto-detect>}
  build_first:   $BUILD_FIRST
  out_dir:       $OUT_DIR
  agent_cmd:     ${AGENT_CMD:-<interactive/default>}
[dry-run] Would clone '$BASE_VM' -> '$CLONE_VM', sync workspace manifests + built Foveo.app, verify node, launch Foveo.app, run '$MODE', collect artifacts, and delete '$CLONE_VM' via trap.
EOF
  exit 0
fi

if [[ "$(uname -s)" != "Darwin" ]] || [[ "$(uname -m)" != "arm64" ]]; then
  echo "ERROR: Tart macOS VMs require an Apple Silicon Mac (Darwin arm64)." >&2
  exit 1
fi

if ! command -v tart >/dev/null 2>&1; then
  echo "ERROR: 'tart' not found in PATH. Install with: brew install cirruslabs/cli/tart" >&2
  exit 1
fi

if [[ "$AUTH_MODE" == "password-missing-helper" ]]; then
  echo "ERROR: FOVEO_TART_PASSWORD is set, but neither 'sshpass' nor 'expect' is installed." >&2
  echo "       Install sshpass (brew install hudochenkov/sshpass/sshpass), ensure /usr/bin/expect is available, or pass FOVEO_TART_SSH_KEY." >&2
  exit 1
fi

if ! tart list --quiet | grep -Fxq "$BASE_VM"; then
  echo "ERROR: Tart base VM '$BASE_VM' not found. Pull or create it first (e.g. tart clone ghcr.io/cirruslabs/macos-tahoe-vanilla:26.5 $BASE_VM)." >&2
  exit 1
fi

if [[ "$BUILD_FIRST" == "1" ]]; then
  echo "==> Building Foveo workspace and Mac app..."
  (cd "$REPO_ROOT" && npm run build:all)
  if [[ -x "$REPO_ROOT/apps/mac/scripts/build.sh" ]]; then
    (cd "$REPO_ROOT/apps/mac" && ./scripts/build.sh)
  else
    (cd "$REPO_ROOT/apps/mac" && swift build -c release)
  fi
fi

mkdir -p "$OUT_DIR"
WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/foveo-tart-eval.XXXXXX")"
TART_LOG="${WORK_TMP}/tart-run.log"

TART_RUN_PID=""
CLONE_CREATED=0

cleanup() {
  local exit_code=$?
  echo "==> Cleaning up disposable Tart VM '$CLONE_VM'..."
  if [[ -n "$TART_RUN_PID" ]] && kill -0 "$TART_RUN_PID" 2>/dev/null; then
    tart stop "$CLONE_VM" >/dev/null 2>&1 || true
    kill "$TART_RUN_PID" >/dev/null 2>&1 || true
    wait "$TART_RUN_PID" 2>/dev/null || true
  fi
  if [[ "$CLONE_CREATED" == "1" ]]; then
    tart delete "$CLONE_VM" >/dev/null 2>&1 || true
  fi
  if [[ -n "${WORK_TMP:-}" ]] && [[ -d "$WORK_TMP" ]]; then
    rm -rf "$WORK_TMP"
  fi
  exit "$exit_code"
}
trap cleanup EXIT INT TERM

echo "==> Cloning '$BASE_VM' -> '$CLONE_VM'..."
tart clone "$BASE_VM" "$CLONE_VM"
CLONE_CREATED=1

RUN_ARGS=()
if [[ "$HEADLESS" == "1" ]]; then
  RUN_ARGS+=(--no-graphics)
elif [[ "$USE_VNC_BOOT" == "1" ]]; then
  RUN_ARGS+=(--vnc-experimental)
fi

echo "==> Booting '$CLONE_VM'..."
tart run "$CLONE_VM" ${RUN_ARGS[@]+"${RUN_ARGS[@]}"} >"$TART_LOG" 2>&1 &
TART_RUN_PID=$!

VNC_URL=""
if [[ "$USE_VNC_BOOT" == "1" ]]; then
  for _ in $(seq 1 30); do
    VNC_URL="$(grep -Eo 'vnc://[^[:space:]]+' "$TART_LOG" 2>/dev/null | head -n 1 || true)"
    if [[ -n "$VNC_URL" ]]; then
      break
    fi
    sleep 1
  done
  if [[ -n "$VNC_URL" ]]; then
    VNC_HOST_PORT="${VNC_URL##*@}"
    echo "    Tart VNC ready on ${VNC_HOST_PORT}"
  else
    echo "    WARN: Tart did not emit a vnc:// URL; host-side VNC clip fallback unavailable." >&2
  fi
fi

echo "==> Waiting for VM IP..."
VM_IP="$(tart ip "$CLONE_VM" --wait 120)"
echo "    VM IP: $VM_IP"

SSH_OPTS=(
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o ConnectTimeout=5
  -o LogLevel=ERROR
)
if [[ -n "$SSH_KEY" ]]; then
  SSH_OPTS+=(-i "$SSH_KEY" -o BatchMode=yes)
elif [[ "$AUTH_MODE" == "expect" ]]; then
  SSH_OPTS+=(-o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive)
elif [[ -z "$VM_PASS" ]]; then
  SSH_OPTS+=(-o BatchMode=yes)
fi

run_with_expect() {
  # Runs ssh/scp non-interactively via macOS built-in expect.
  # Password travels only in FOVEO_EXPECT_PASS env var (never argv).
  FOVEO_EXPECT_PASS="$VM_PASS" expect -f - -- "$@" <<'EXPECT_EOF'
set timeout -1
log_user 0
set sent_pass 0
spawn -noecho {*}$argv
expect {
  -re "(?i)are you sure you want to continue connecting" {
    send -- "yes\r"
    exp_continue
  }
  -re "(?i)password:" {
    if {$sent_pass >= 1} {
      send_user "ERROR: SSH password rejected.\n"
      exit 255
    }
    set sent_pass 1
    send -- "$env(FOVEO_EXPECT_PASS)\r"
    expect -re "\r?\n" {}
    log_user 1
    exp_continue
  }
  eof
}
catch wait result
set os_err [lindex $result 2]
set exit_status [lindex $result 3]
if {$os_err != 0} {
  exit 1
}
exit $exit_status
EXPECT_EOF
}

vm_ssh() {
  if [[ "$AUTH_MODE" == "sshpass" ]]; then
    SSHPASS="$VM_PASS" sshpass -e ssh "${SSH_OPTS[@]}" "${VM_USER}@${VM_IP}" "$@"
  elif [[ "$AUTH_MODE" == "expect" ]]; then
    run_with_expect ssh "${SSH_OPTS[@]}" "${VM_USER}@${VM_IP}" "$@"
  else
    ssh "${SSH_OPTS[@]}" "${VM_USER}@${VM_IP}" "$@"
  fi
}

vm_scp_to() {
  if [[ "$AUTH_MODE" == "sshpass" ]]; then
    SSHPASS="$VM_PASS" sshpass -e scp "${SSH_OPTS[@]}" "$1" "${VM_USER}@${VM_IP}:$2"
  elif [[ "$AUTH_MODE" == "expect" ]]; then
    run_with_expect scp "${SSH_OPTS[@]}" "$1" "${VM_USER}@${VM_IP}:$2"
  else
    scp "${SSH_OPTS[@]}" "$1" "${VM_USER}@${VM_IP}:$2"
  fi
}

vm_scp_from() {
  if [[ "$AUTH_MODE" == "sshpass" ]]; then
    SSHPASS="$VM_PASS" sshpass -e scp -r "${SSH_OPTS[@]}" "${VM_USER}@${VM_IP}:$1" "$2"
  elif [[ "$AUTH_MODE" == "expect" ]]; then
    run_with_expect scp -r "${SSH_OPTS[@]}" "${VM_USER}@${VM_IP}:$1" "$2"
  else
    scp -r "${SSH_OPTS[@]}" "${VM_USER}@${VM_IP}:$1" "$2"
  fi
}

echo "==> Waiting for SSH on ${VM_USER}@${VM_IP} (auth: ${AUTH_MODE})..."
for _ in $(seq 1 45); do
  if vm_ssh "true" >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
vm_ssh "true"

echo "==> Checking Node.js availability inside VM..."
NODE_HINT_Q="$(printf '%q' "$NODE_BIN_HINT")"
VM_NODE_BIN="$(vm_ssh "
  if [[ -n ${NODE_HINT_Q} ]]; then
    [[ -x ${NODE_HINT_Q} ]] && printf '%s\n' ${NODE_HINT_Q} && exit 0
    exit 1
  fi
  for candidate in \"\$(command -v node 2>/dev/null || true)\" /opt/homebrew/bin/node /usr/local/bin/node; do
    if [[ -n \"\$candidate\" ]] && [[ -x \"\$candidate\" ]]; then
      printf '%s\n' \"\$candidate\"
      exit 0
    fi
  done
  FOUND=''
  for candidate in \"\$HOME\"/.nvm/versions/node/*/bin/node; do
    if [[ -x \"\$candidate\" ]]; then
      FOUND=\"\$candidate\"
    fi
  done
  [[ -n \"\$FOUND\" ]] && printf '%s\n' \"\$FOUND\"
" | tr -d '\r' | tail -n 1 || true)"

if [[ -z "$VM_NODE_BIN" ]]; then
  echo "ERROR: 'node' not found inside Tart VM '$BASE_VM'." >&2
  echo "       Install Node 22+ in '$BASE_VM' (e.g. 'brew install node@22' or 'brew install node')," >&2
  echo "       or pass --node-bin / FOVEO_TART_NODE_BIN=/path/to/node. See tests/eval/README.md." >&2
  exit 1
fi
VM_NODE_DIR="$(dirname "$VM_NODE_BIN")"
VM_NODE_VER="$(vm_ssh "PATH='${VM_NODE_DIR}':\"\$PATH\" '${VM_NODE_BIN}' -v" | tr -d '\r' | tail -n 1 || true)"
echo "    VM Node: ${VM_NODE_BIN} (${VM_NODE_VER:-unknown})"

REMOTE_DIR="/tmp/foveo-eval-work"
echo "==> Syncing Foveo test harness and built artifacts into VM..."
vm_ssh "rm -rf '$REMOTE_DIR' && mkdir -p '$REMOTE_DIR/out'"

SYNC_ITEMS=(
  package.json
  package-lock.json
  packages/mcp/package.json
  packages/extension/package.json
  tests/eval
  scripts/record-mac-hud-clips.sh
)
[[ -d "$REPO_ROOT/packages/extension/dist" ]] && SYNC_ITEMS+=(packages/extension/dist)
[[ -d "$REPO_ROOT/packages/mcp/dist" ]] && SYNC_ITEMS+=(packages/mcp/dist)

HARNESS_TGZ="${WORK_TMP}/harness.tgz"
tar -C "$REPO_ROOT" -czf "$HARNESS_TGZ" "${SYNC_ITEMS[@]}"
vm_scp_to "$HARNESS_TGZ" "${REMOTE_DIR}/harness.tgz"
vm_ssh "tar -C '$REMOTE_DIR' -xzf '${REMOTE_DIR}/harness.tgz' && rm -f '${REMOTE_DIR}/harness.tgz'"

APP_LAUNCHED=0
if [[ -d "$APP_BUNDLE" ]]; then
  APP_BUNDLE_PARENT="$(cd "$(dirname "$APP_BUNDLE")" && pwd -P)"
  APP_BUNDLE_NAME="$(basename "$APP_BUNDLE")"
  APP_TGZ="${WORK_TMP}/foveo-app.tgz"
  echo "==> Syncing signed app bundle '${APP_BUNDLE_NAME}'..."
  tar -C "$APP_BUNDLE_PARENT" -czf "$APP_TGZ" "$APP_BUNDLE_NAME"
  vm_scp_to "$APP_TGZ" "${REMOTE_DIR}/foveo-app.tgz"
  vm_ssh "mkdir -p '$REMOTE_DIR/apps/mac/build' && tar -C '$REMOTE_DIR/apps/mac/build' -xzf '${REMOTE_DIR}/foveo-app.tgz' && rm -f '${REMOTE_DIR}/foveo-app.tgz' && xattr -dr com.apple.quarantine '$REMOTE_DIR/apps/mac/build/$APP_BUNDLE_NAME' >/dev/null 2>&1 || true"

  echo "==> Launching '${APP_BUNDLE_NAME}' inside VM..."
  vm_ssh "open '$REMOTE_DIR/apps/mac/build/$APP_BUNDLE_NAME'"
  APP_LAUNCHED=1
  if vm_ssh "for _ in \$(seq 1 20); do curl -sf http://127.0.0.1:47832/health >/dev/null 2>&1 && exit 0; sleep 0.5; done; exit 1"; then
    echo "    Foveo LocalHub healthy on 127.0.0.1:47832"
  else
    echo "    WARN: Foveo.app launched, but 127.0.0.1:47832/health did not respond within 10s." >&2
  fi
  EVAL_HELPER_LOCAL=""
  for candidate in \
    "$REPO_ROOT/apps/mac/.build/release/foveo-eval-helper" \
    "$REPO_ROOT/apps/mac/.build/apple/Products/Release/foveo-eval-helper" \
    "$REPO_ROOT/apps/mac/.build/debug/foveo-eval-helper"; do
    if [[ -f "$candidate" ]]; then
      EVAL_HELPER_LOCAL="$candidate"
      break
    fi
  done
  if [[ -n "$EVAL_HELPER_LOCAL" ]]; then
    echo "==> Syncing zero-CLT eval helper 'foveo-eval-helper'..."
    vm_ssh "mkdir -p '$REMOTE_DIR/apps/mac/.build/release'"
    vm_scp_to "$EVAL_HELPER_LOCAL" "${REMOTE_DIR}/apps/mac/.build/release/foveo-eval-helper"
    vm_ssh "chmod +x '$REMOTE_DIR/apps/mac/.build/release/foveo-eval-helper' && xattr -dr com.apple.quarantine '$REMOTE_DIR/apps/mac/.build/release/foveo-eval-helper' >/dev/null 2>&1 || true"
  fi
elif [[ -d "$REPO_ROOT/apps/mac/.build/release" ]]; then
  RELEASE_REAL="$(cd "$REPO_ROOT/apps/mac/.build/release" && pwd -P)"
  CLEAN_BINS=()
  for bin in Foveo foveo-mcp foveo-hands-lab foveo-eval-helper; do
    if [[ -f "$RELEASE_REAL/$bin" ]]; then
      CLEAN_BINS+=("$bin")
    fi
  done
  if [[ ${#CLEAN_BINS[@]} -gt 0 ]]; then
    if [[ -d "$RELEASE_REAL/Sparkle.framework" ]]; then
      CLEAN_BINS+=(Sparkle.framework)
    fi
    echo "==> Foveo.app not found at '$APP_BUNDLE'; syncing clean release binaries (${CLEAN_BINS[*]})..."
    BINS_TGZ="${WORK_TMP}/release-bins.tgz"
    tar -C "$RELEASE_REAL" -czf "$BINS_TGZ" "${CLEAN_BINS[@]}"
    vm_scp_to "$BINS_TGZ" "${REMOTE_DIR}/release-bins.tgz"
    vm_ssh "mkdir -p '$REMOTE_DIR/apps/mac/.build/release' && tar -C '$REMOTE_DIR/apps/mac/.build/release' -xzf '${REMOTE_DIR}/release-bins.tgz' && rm -f '${REMOTE_DIR}/release-bins.tgz'"
  fi
else
  echo "    WARN: Neither '$APP_BUNDLE' nor release binaries found; pass --build to build Foveo.app first." >&2
fi

echo "==> Installing workspace runtime dependencies inside VM..."
vm_ssh "
  export PATH='${VM_NODE_DIR}':\"\$PATH\"
  cd '$REMOTE_DIR'
  if [[ ! -d node_modules/@modelcontextprotocol/sdk ]]; then
    npm ci --omit=dev --ignore-scripts
  fi
  if [[ ! -d node_modules/@modelcontextprotocol/sdk ]]; then
    echo 'ERROR: @modelcontextprotocol/sdk missing after npm ci.' >&2
    exit 1
  fi
"

record_vnc_clips_host() {
  local clips_out="${OUT_DIR}/clips"
  mkdir -p "$clips_out"
  if [[ -z "$VNC_URL" ]]; then
    echo "ERROR: Host-side VNC clip recording requested, but no Tart vnc:// URL was captured." >&2
    return 1
  fi
  if ! command -v node >/dev/null 2>&1; then
    echo "ERROR: Host 'node' is required for scripts/record-vnc-clip.mjs." >&2
    return 1
  fi
  if ! command -v ffmpeg >/dev/null 2>&1; then
    echo "ERROR: Host 'ffmpeg' is required to encode host-side VNC video clips (install with: brew install ffmpeg)." >&2
    return 1
  fi
  echo "==> Recording ${CLIP_SECONDS}s Retina clip host-side via Tart --vnc-experimental..."
  FOVEO_VNC_URL="$VNC_URL" node "$REPO_ROOT/scripts/record-vnc-clip.mjs" \
    --out "$clips_out" \
    --seconds "$CLIP_SECONDS" \
    --name mac-live-hud
  if [[ ! -s "${clips_out}/mac-live-hud.mp4" ]]; then
    echo "ERROR: Host-side VNC clip recording did not produce a non-empty '${clips_out}/mac-live-hud.mp4'." >&2
    return 1
  fi
}

RUN_STATUS=0
echo "==> Running Mac verification mode '$MODE' inside '$CLONE_VM' (app launched: $APP_LAUNCHED)..."
if [[ "$MODE" == "gauntlet" || "$MODE" == "both" ]]; then
  if [[ -n "$AGENT_CMD" ]]; then
    vm_ssh "export PATH='${VM_NODE_DIR}':\"\$PATH\"; cd '$REMOTE_DIR' && FOVEO_MAC_EVAL_SUITE='$SUITE' FOVEO_MAC_EVAL_OUT='$REMOTE_DIR/out' FOVEO_EVAL_HELPER_BIN='$REMOTE_DIR/apps/mac/.build/release/foveo-eval-helper' $AGENT_CMD" || RUN_STATUS=$?
  else
    echo "    No --agent-cmd supplied; running Mac gauntlet schema & environment preflight inside VM (suite: $SUITE)..."
    vm_ssh "export PATH='${VM_NODE_DIR}':\"\$PATH\"; cd '$REMOTE_DIR' && node tests/eval/mac/verify-schema.mjs --suite '$SUITE'" || RUN_STATUS=$?
  fi
fi

if [[ "$MODE" == "clips" || "$MODE" == "both" ]]; then
  if [[ "$VNC_CLIPS" == "1" ]]; then
    record_vnc_clips_host || RUN_STATUS=$?
  else
    GUEST_CLIP_OK=0
    if vm_ssh "export PATH='${VM_NODE_DIR}':\"\$PATH\"; cd '$REMOTE_DIR' && bash scripts/record-mac-hud-clips.sh --out '$REMOTE_DIR/out/clips' --seconds '$CLIP_SECONDS'" && \
       vm_ssh "test -s '$REMOTE_DIR/out/clips/mac-live-hud.mov' || test -s '$REMOTE_DIR/out/clips/mac-live-hud.mp4'"; then
      GUEST_CLIP_OK=1
    fi
    if [[ "$GUEST_CLIP_OK" != "1" ]]; then
      if [[ "$VNC_CLIPS" == "auto" ]] && [[ -n "$VNC_URL" ]]; then
        echo "    Guest screencapture failed (SSH sessions are typically denied kTCCServiceScreenCapture); falling back to host-side Tart VNC capture..."
        record_vnc_clips_host || RUN_STATUS=$?
      else
        echo "ERROR: Guest screencapture failed and host-side VNC fallback is disabled or unavailable." >&2
        RUN_STATUS=1
      fi
    fi
  fi
fi

echo "==> Pulling results back to '$OUT_DIR'..."
OUT_ENTRIES=""
if ! OUT_ENTRIES="$(vm_ssh "ls -A '$REMOTE_DIR/out'" | tr -d '\r')"; then
  echo "ERROR: Failed to inspect remote output directory in VM '$CLONE_VM'." >&2
  exit 1
fi
if [[ -n "$OUT_ENTRIES" ]]; then
  if ! vm_scp_from "${REMOTE_DIR}/out/." "$OUT_DIR/"; then
    echo "ERROR: Failed to retrieve artifacts from VM '$CLONE_VM'." >&2
    exit 1
  fi
fi
if [[ "$RUN_STATUS" != "0" ]]; then
  echo "ERROR: VM verification exited with status $RUN_STATUS (partial artifacts saved in: $OUT_DIR)" >&2
  exit "$RUN_STATUS"
fi
echo "==> Done! Artifacts saved in: $OUT_DIR"
