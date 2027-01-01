#!/usr/bin/env bash
# Run common and per-device hooks for a build phase.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

PHASE="${1:?usage: wf-hooks.sh <pre-feeds|post-feeds|post-config|post-build>}"
ROOT="${WRT_DIR:?}"

META="$GITHUB_WORKSPACE/devices/${DEVICE_ID:-}.conf"
if [ -f "$META" ]; then
  # shellcheck disable=SC1090
  source "$META"
fi

run_dir() {
  local dir="$1" hook
  [ -d "$dir" ] || return 0
  while IFS= read -r hook; do
    [ -n "$hook" ] || continue
    log "hook [$PHASE]: ${hook#"$GITHUB_WORKSPACE"/}"
    WRT_DIR="$ROOT" \
    DEVICE_ID="${DEVICE_ID:-}" \
    PROFILE="${PROFILE:-}" \
    TARGET="${TARGET:-zte}" \
    SUBTARGET="${SUBTARGET:-}" \
    CHIP="${CHIP:-}" \
    WIFI_GROUP="${WIFI_GROUP:-}" \
    WIFI_STACK="${WIFI_STACK:-}" \
    STAMP_DATE="${STAMP_DATE:-}" \
    BUILD_STAMP="${BUILD_STAMP:-}" \
    FW_AUTHOR="${FW_AUTHOR:-}" \
    CONFIG_FILE="$ROOT/.config" \
    GITHUB_WORKSPACE="$GITHUB_WORKSPACE" \
      bash "$hook"
  done < <(find "$dir" -maxdepth 1 -type f -name '*.sh' | sort)
}

run_dir "$GITHUB_WORKSPACE/hooks/$PHASE"
run_dir "$GITHUB_WORKSPACE/boards/${DEVICE_ID}/hooks/$PHASE"
