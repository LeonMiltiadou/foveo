#!/usr/bin/env bash
# Disposable Tart macOS VM runner for Foveo Mac Hands blind-agent eval & 5-second HUD clips.
# Clones a clean base image (default: foveo-test-base), copies built Foveo + test fixtures over SSH,
# executes the requested mode inside the VM, pulls back scorecards & clips, and deletes the clone.
#
# Zero personal paths, zero host desktop interference. Configure via standard env vars:
#   FOVEO_TART_BASE      Base VM name (default: foveo-test-base)
#   FOVEO_TART_USER      SSH username inside VM (default: admin)
#   FOVEO_TART_PASSWORD  SSH password inside VM if sshpass/expect needed (optional if SSH key is used)
#   FOVEO_TART_SSH_KEY   Path to SSH private key for VM access (optional)
#   FOVEO_TART_CLONE     Disposable clone name (default: foveo-eval-<timestamp>-<pid>)
#   FOVEO_TART_MODE      gauntlet | clips | both (default: both)
#   FOVEO_TART_OUT       Local output directory for scorecards & clips (default: ./test-results/mac-eval-<ts>)
#   FOVEO_TART_HEADLESS  1 to pass --no-graphics to tart run (default: 0 for HUD screen recordings)
#   FOVEO_TART_AGENT_CMD Blind agent CLI command to run inside VM against tests/eval/mac/agent.mjs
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
OUT_DIR="${FOVEO_TART_OUT:-${REPO_ROOT}/test-results/mac-eval-${STAMP}}"
HEADLESS="${FOVEO_TART_HEADLESS:-0}"
AGENT_CMD="${FOVEO_TART_AGENT_CMD:-}"
BUILD_FIRST=0
DRY_RUN=0

usage() {
  cat <<'EOF'
Usage: scripts/tart-mac-eval.sh [options]

Options:
  --base <name>       Tart base VM image (default: $FOVEO_TART_BASE or foveo-test-base)
  --user <name>       VM SSH user (default: $FOVEO_TART_USER or admin)
  --mode <mode>       gauntlet | clips | both (default: both)
  --out <dir>         Output directory for scorecards and clips
  --headless          Boot VM with --no-graphics (no video display)
  --build             Build apps/mac and extension before syncing to VM
  --agent-cmd <cmd>   Blind agent CLI command to execute inside the VM
  --dry-run           Validate configuration and print planned actions without booting a VM
  -h, --help          Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --base) BASE_VM="$2"; shift 2 ;;
    --user) VM_USER="$2"; shift 2 ;;
    --mode) MODE="$2"; shift 2 ;;
    --out) OUT_DIR="$2"; shift 2 ;;
    --headless) HEADLESS=1; shift ;;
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

if [[ "$DRY_RUN" == "1" ]]; then
  cat <<EOF
[dry-run] Foveo Tart macOS VM runner configuration:
  repo_root:   $REPO_ROOT
  base_vm:     $BASE_VM
  clone_vm:    $CLONE_VM
  vm_user:     $VM_USER
  mode:        $MODE
  headless:    $HEADLESS
  build_first: $BUILD_FIRST
  out_dir:     $OUT_DIR
  agent_cmd:   ${AGENT_CMD:-<interactive/default>}
[dry-run] Would clone '$BASE_VM' -> '$CLONE_VM', sync Foveo artifacts, run '$MODE', collect artifacts, and delete '$CLONE_VM' via trap.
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

if ! tart list --quiet | grep -Fxq "$BASE_VM"; then
  echo "ERROR: Tart base VM '$BASE_VM' not found. Pull or create it first (e.g. tart clone ghcr.io/cirruslabs/macos-tahoe-vanilla:26.5 $BASE_VM)." >&2
  exit 1
fi

if [[ "$BUILD_FIRST" == "1" ]]; then
  echo "==> Building Foveo workspace and Mac app..."
  (cd "$REPO_ROOT" && npm run build:all)
  (cd "$REPO_ROOT/apps/mac" && swift build -c release)
fi

mkdir -p "$OUT_DIR"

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
  exit "$exit_code"
}
trap cleanup EXIT INT TERM

echo "==> Cloning '$BASE_VM' -> '$CLONE_VM'..."
tart clone "$BASE_VM" "$CLONE_VM"
CLONE_CREATED=1

RUN_ARGS=()
if [[ "$HEADLESS" == "1" ]]; then
  RUN_ARGS+=(--no-graphics)
fi

echo "==> Booting '$CLONE_VM'..."
tart run "$CLONE_VM" ${RUN_ARGS[@]+"${RUN_ARGS[@]}"} >/dev/null 2>&1 &
TART_RUN_PID=$!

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
  SSH_OPTS+=(-i "$SSH_KEY")
fi

vm_ssh() {
  if [[ -n "$VM_PASS" ]] && command -v sshpass >/dev/null 2>&1; then
    SSHPASS="$VM_PASS" sshpass -e ssh "${SSH_OPTS[@]}" "${VM_USER}@${VM_IP}" "$@"
  else
    ssh "${SSH_OPTS[@]}" "${VM_USER}@${VM_IP}" "$@"
  fi
}

vm_scp_from() {
  if [[ -n "$VM_PASS" ]] && command -v sshpass >/dev/null 2>&1; then
    SSHPASS="$VM_PASS" sshpass -e scp -r "${SSH_OPTS[@]}" "${VM_USER}@${VM_IP}:$1" "$2"
  else
    scp -r "${SSH_OPTS[@]}" "${VM_USER}@${VM_IP}:$1" "$2"
  fi
}

echo "==> Waiting for SSH on ${VM_USER}@${VM_IP}..."
for _ in $(seq 1 45); do
  if vm_ssh "true" >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
vm_ssh "true"

REMOTE_DIR="/tmp/foveo-eval-work"
echo "==> Syncing Foveo test harness and built artifacts into VM..."
vm_ssh "rm -rf '$REMOTE_DIR' && mkdir -p '$REMOTE_DIR/out'"

SYNC_ITEMS=(
  package.json
  package-lock.json
  tests/eval
  scripts/record-mac-hud-clips.sh
)
[[ -d "$REPO_ROOT/packages/extension/dist" ]] && SYNC_ITEMS+=(packages/extension/dist)
[[ -d "$REPO_ROOT/packages/mcp/dist" ]] && SYNC_ITEMS+=(packages/mcp/dist)

tar -C "$REPO_ROOT" -czf - "${SYNC_ITEMS[@]}" | vm_ssh "tar -C '$REMOTE_DIR' -xzf -"
if [[ -d "$REPO_ROOT/apps/mac/.build/release" ]]; then
  RELEASE_REAL="$(cd "$REPO_ROOT/apps/mac/.build/release" && pwd -P)"
  vm_ssh "mkdir -p '$REMOTE_DIR/apps/mac/.build/release'"
  tar -C "$RELEASE_REAL" -czf - . | vm_ssh "tar -C '$REMOTE_DIR/apps/mac/.build/release' -xzf -"
fi
vm_ssh "cd '$REMOTE_DIR' && if command -v npm >/dev/null 2>&1 && [[ ! -d node_modules/@modelcontextprotocol ]]; then npm ci --omit=dev --ignore-scripts >/dev/null 2>&1 || true; fi"

RUN_STATUS=0
echo "==> Running Mac verification mode '$MODE' inside '$CLONE_VM'..."
if [[ "$MODE" == "gauntlet" || "$MODE" == "both" ]]; then
  if [[ -n "$AGENT_CMD" ]]; then
    vm_ssh "cd '$REMOTE_DIR' && FOVEO_MAC_EVAL_OUT='$REMOTE_DIR/out' $AGENT_CMD" || RUN_STATUS=$?
  else
    echo "    No --agent-cmd supplied; running Mac gauntlet schema & environment preflight inside VM..."
    vm_ssh "cd '$REMOTE_DIR' && node tests/eval/mac/verify-schema.mjs" || RUN_STATUS=$?
  fi
fi

if [[ "$MODE" == "clips" || "$MODE" == "both" ]]; then
  vm_ssh "cd '$REMOTE_DIR' && bash scripts/record-mac-hud-clips.sh --out '$REMOTE_DIR/out/clips'" || RUN_STATUS=$?
fi

echo "==> Pulling results back to '$OUT_DIR'..."
if ! vm_scp_from "${REMOTE_DIR}/out/." "$OUT_DIR/"; then
  echo "ERROR: Failed to retrieve artifacts from VM '$CLONE_VM'." >&2
  exit 1
fi
if [[ "$RUN_STATUS" != "0" ]]; then
  echo "ERROR: VM verification exited with status $RUN_STATUS (partial artifacts saved in: $OUT_DIR)" >&2
  exit "$RUN_STATUS"
fi
echo "==> Done! Artifacts saved in: $OUT_DIR"
