#!/usr/bin/env bash
# Single entry point for `make defconfig`.
# On failure: keep the full log, print the tail and exit 1 (never swallow the
# exit code through a pipe). On success: print the last lines and summarize
# WARNINGs (hints for packages silently dropped by defconfig).
set -uo pipefail

OW="${1:-$PWD}"
cd "$OW" || { echo "::error::defconfig.sh: cannot enter $OW"; exit 1; }

LOG="${DEFCONFIG_LOG:-/tmp/defconfig.log}"
TAIL_N="${DEFCONFIG_TAIL:-5}"
FAIL_TAIL_N="${DEFCONFIG_FAIL_TAIL:-60}"
WARN_MAX="${DEFCONFIG_WARN_MAX:-25}"

echo "===== make defconfig ====="

rc=0
make defconfig >"$LOG" 2>&1 || rc=$?

if [ "$rc" -ne 0 ]; then
  echo "===== defconfig failed (exit $rc), last $FAIL_TAIL_N lines ====="
  tail -n "$FAIL_TAIL_N" "$LOG"
  echo "::error::make defconfig failed (exit $rc)"
  echo "::error::common causes:"
  echo "::error::  1) feeds not updated/installed, or tmp/.config-package.in generation failed"
  echo "::error::  2) duplicate package definition (feeds vs package/custom)"
  echo "::error::  3) Kconfig syntax error (search 'Kconfig:' or 'syntax error' in the log)"
  echo "::error::  4) disk full"
  echo "::error::full log: $LOG"
  exit 1
fi

tail -n "$TAIL_N" "$LOG"

WARN_TOTAL="$(grep -c '^WARNING:' "$LOG" 2>/dev/null || true)"
WARN_TOTAL="${WARN_TOTAL:-0}"

if [ "$WARN_TOTAL" -gt 0 ]; then
  echo "------------------------------------------"
  echo "defconfig reported $WARN_TOTAL WARNING(s) (packages may have been dropped)"
  REST="$(head -n "-$TAIL_N" "$LOG" 2>/dev/null | grep '^WARNING:' | head -n "$WARN_MAX" || true)"
  if [ -n "$REST" ]; then
    printf '%s\n' "$REST" | sed 's/^/  /'
    SHOWN=$(printf '%s\n' "$REST" | wc -l)
    [ "$WARN_TOTAL" -gt "$SHOWN" ] && \
      echo "  ... and $((WARN_TOTAL - SHOWN)) more"
  else
    echo "  (all within the last $TAIL_N lines above)"
  fi
  echo "------------------------------------------"
  echo "::warning::defconfig reported $WARN_TOTAL WARNING(s); packages with missing deps are dropped"
else
  echo "defconfig finished with no WARNING"
fi

echo "make defconfig OK"
exit 0
