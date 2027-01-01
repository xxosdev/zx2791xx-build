#!/usr/bin/env bash
# Resolve source repository and the device build matrix from devices/*.conf.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

: "${GITHUB_WORKSPACE:?}"

SOURCE_CHOICE="${INPUT_SOURCE:-fork}"
SOURCE_REPO_IN="${INPUT_SOURCE_REPO:-}"
SOURCE_REF="${INPUT_SOURCE_REF:-master}"
SELECTION="${INPUT_DEVICE:-zte_g7615av5}"

case "$SOURCE_CHOICE" in
  fork)     SOURCE_REPO="${SOURCE_FORK:?}" ;;
  upstream) SOURCE_REPO="${SOURCE_UPSTREAM:?}" ;;
  custom)   SOURCE_REPO="$SOURCE_REPO_IN" ;;
  *)        die "unknown source: $SOURCE_CHOICE (expected fork/upstream/custom)" ;;
esac
[[ "$SOURCE_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] \
  || die "invalid source repo '$SOURCE_REPO' (expected owner/repo)"
case "$SOURCE_REF" in
  ''|-*|*..*|*//*|*' '*)
    die "invalid source_ref: '$SOURCE_REF'" ;;
esac
printf '%s' "$SOURCE_REF" | grep -qE '^[A-Za-z0-9._/-]+$' \
  || die "source_ref only allows [A-Za-z0-9._/-]: '$SOURCE_REF'"

# ---------------------------------------------------------------------------
# Build the device index from devices/*.conf.
# ---------------------------------------------------------------------------
cd "$GITHUB_WORKSPACE"
shopt -s nullglob
CONF_FILES=(devices/*.conf)
shopt -u nullglob
[ "${#CONF_FILES[@]}" -gt 0 ] || die "no devices/*.conf found"

declare -A DEVICE_GROUPS
ALL_DEVICES=()

for f in "${CONF_FILES[@]}"; do
  unset DEVICE_ID DEVICE_LABEL PROFILE TARGET CHIP WIFI_GROUP WIFI_STACK GROUPS KEY_PACKAGES FORBIDDEN_PACKAGES COMMON_CONFIG DTS
  # shellcheck disable=SC1090
  source "$f"
  for v in DEVICE_ID DEVICE_LABEL PROFILE TARGET CHIP WIFI_GROUP WIFI_STACK GROUPS; do
    [ -n "${!v:-}" ] || die "$f is missing $v"
  done
  [ "$TARGET" = "zte" ] || die "$f: TARGET must be zte (got $TARGET)"
  case "$CHIP" in
    zx279133|zx279132) ;;
    *) die "$f: CHIP must be zx279133 or zx279132 (got $CHIP)" ;;
  esac
  case "$WIFI_GROUP" in
    wifi6|wifi7|nowifi) ;;
    *) die "$f: WIFI_GROUP must be wifi6/wifi7/nowifi (got $WIFI_GROUP)" ;;
  esac
  [ -z "${DEVICE_GROUPS[$DEVICE_ID]:-}" ] || die "duplicate DEVICE_ID: $DEVICE_ID"
  DEVICE_GROUPS[$DEVICE_ID]="$GROUPS"
  ALL_DEVICES+=("$DEVICE_ID")
done

# ---------------------------------------------------------------------------
# Expand the selection: all / group / device id / comma-or-space list.
# ---------------------------------------------------------------------------
SELECTED=()
add_device() {
  local d="$1" x
  for x in "${SELECTED[@]:-}"; do
    [ "$x" = "$d" ] && return 0
  done
  SELECTED+=("$d")
}

TOKENS=$(printf '%s' "$SELECTION" | tr '+,' '  ')
for token in $TOKENS; do
  case "$token" in
    all)
      for d in "${ALL_DEVICES[@]}"; do add_device "$d"; done
      ;;
    *)
      if [ -n "${DEVICE_GROUPS[$token]:-}" ] && [ "$token" != "all" ]; then
        # Exact device id wins over group matching.
        add_device "$token"
      else
        found=0
        for d in "${ALL_DEVICES[@]}"; do
          case " ${DEVICE_GROUPS[$d]} " in
            *" $token "*) add_device "$d"; found=1 ;;
          esac
        done
        [ "$found" -eq 1 ] || die "unknown device or group: $token"
      fi
      ;;
  esac
done
[ "${#SELECTED[@]}" -gt 0 ] || die "device selection is empty"

DEVICES_JSON=$(printf '%s\n' "${SELECTED[@]}" | python3 -c \
  'import json, sys; print(json.dumps([line.strip() for line in sys.stdin if line.strip()]))')

log "source: ${SOURCE_REPO}@${SOURCE_REF}"
log "devices (${#SELECTED[@]}): ${SELECTED[*]}"

emit source_repo "$SOURCE_REPO"
emit source_ref "$SOURCE_REF"
emit devices "$DEVICES_JSON"
emit count "${#SELECTED[@]}"

env_emit SOURCE_REPO "$SOURCE_REPO"
env_emit SOURCE_REF "$SOURCE_REF"
