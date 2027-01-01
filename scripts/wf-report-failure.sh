#!/usr/bin/env bash
# Write failure diagnostics (annotations + step summary) for a failed build.
set -uo pipefail

if [ -n "${GITHUB_WORKSPACE:-}" ] && [ -f "$GITHUB_WORKSPACE/devices/${DEVICE_ID:-}.conf" ]; then
  # shellcheck disable=SC1090
  source "$GITHUB_WORKSPACE/devices/${DEVICE_ID:-}.conf"
fi

LOG="${GITHUB_WORKSPACE:-$PWD}/build-logs/build.log"
if [ ! -f "$LOG" ]; then
  echo "::error::build failed before compilation; see the failed step output above"
  exit 0
fi

KLOG=$(find "${GITHUB_WORKSPACE:-$PWD}/build-logs/openwrt-logs" -name 'compile.txt' -size +0c -print 2>/dev/null | head -1 || true)
ERRS=$(grep -nE '(^|[[:space:]])(ERROR:|error:|\*\*\* .*Error [0-9]+|make(\[[0-9]+\])?: \*\*\*)|unable to select packages|no such package|Image too big' \
         "$LOG" | tail -20 | tr -d '\r' || true)
KROOT=""
if [ -n "${KLOG:-}" ] && [ -f "$KLOG" ]; then
  KROOT=$(grep -nE '(Error in reading or end of file|Restart config|No space left on device|Killed|Cannot open .*root-|undefined reference to)' \
            "$KLOG" | head -3 | tr -d '\r' || true)
  KGENERIC=$(grep -nE '(error:|Error [0-9]+|\*\*\* )' "$KLOG" | tail -3 | tr -d '\r' || true)
  [ -n "$KROOT$KGENERIC" ] && ERRS=$(printf '%s\n%s\n%s' "$ERRS" "$KGENERIC" "$KROOT")
fi

if [ -n "$ERRS" ]; then
  while IFS= read -r l; do
    [ -n "$l" ] || continue
    echo "::error::$(printf '%s' "$l" | sed 's/%/%25/g' | cut -c1-300)"
  done <<< "$(tail -4 <<< "$ERRS")"
else
  echo "::error::no ERROR line matched; see the log tail in the summary"
fi

{
  echo "## ❌ Build failed: \`${DEVICE_NAME:-$DEVICE_ID}\`"
  echo
  echo "| Item | Value |"
  echo "| --- | --- |"
  echo "| run | [${GITHUB_RUN_ID}](${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}) |"
  echo "| profile | \`${PROFILE:-}\` |"
  echo "| chip / subtarget | \`${CHIP:-}\` / \`${SUBTARGET:-}\` |"
  echo "| WiFi | \`${WIFI_GROUP:-}\` / \`${WIFI_STACK:-}\` |"
  echo "| artifact | \`build-logs-${DEVICE_NAME:-$DEVICE_ID}-${GITHUB_RUN_ID}\` |"
  echo
  echo "### Error lines"
  echo '```text'
  echo "${ERRS:-（no ERROR line matched）}"
  echo '```'
  echo
  echo "### build.log tail 40"
  echo '```text'
  tail -40 "$LOG" | tr -d '\r'
  echo '```'
  if [ -n "${KLOG:-}" ] && [ -f "${KLOG:-}" ]; then
    echo
    echo "### subdir compile log tail 40"
    echo '```text'
    tail -40 "$KLOG" | tr -d '\r'
    echo '```'
  fi
  if [ -f "${GITHUB_WORKSPACE:-$PWD}/build-logs/package-install.log" ]; then
    echo
    echo "### package-install.log tail 60"
    echo '```text'
    tail -60 "${GITHUB_WORKSPACE:-$PWD}/build-logs/package-install.log" | tr -d '\r'
    echo '```'
  fi
  if [ -f "${GITHUB_WORKSPACE:-$PWD}/build-logs/rust-toolchain.txt" ]; then
    echo
    echo "### Rust toolchain report"
    echo '```text'
    tail -30 "${GITHUB_WORKSPACE:-$PWD}/build-logs/rust-toolchain.txt" | tr -d '\r'
    echo '```'
  fi
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}" 2>/dev/null || true
exit 0
