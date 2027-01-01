#!/usr/bin/env bash
# Resolve the real subtarget from upstream target/linux/zte/Makefile SUBTARGETS
# and the device chip (zx279133 / zx279132).
#
# Upstream master splits the two SoC generations into separate subtargets.
# Usage: bash scripts/resolve-subtarget.sh <openwrt-dir> <chip|auto>
# stdout: one line SUBTARGET=<name>  (diagnostics on stderr)
set -euo pipefail

OW="${1:-$PWD}"
CHIP="${2:-auto}"
MK="$OW/target/linux/zte/Makefile"

[ -f "$MK" ] || { echo "::error::missing $MK, cannot resolve SUBTARGETS" >&2; exit 1; }

LIST="$(sed -n 's/^[[:space:]]*SUBTARGETS[[:space:]]*[:?+]*=[[:space:]]*//p' "$MK" | tail -1 | tr '\t' ' ')"
[ -n "$LIST" ] || { echo "::error::$MK has no SUBTARGETS definition" >&2; exit 1; }

FIRST="$(printf '%s' "$LIST" | awk '{print $1}')"
ST="$FIRST"

if [ "$CHIP" != "auto" ]; then
  for s in $LIST; do
    if [ "$s" = "$CHIP" ]; then ST="$CHIP"; break; fi
  done
fi

[ -f "$OW/target/linux/zte/${ST}/target.mk" ] || {
  echo "::error::subtarget ${ST} has no target.mk (SUBTARGETS=${LIST})" >&2; exit 1
}

echo "SUBTARGETS=${LIST} / chip=${CHIP} -> subtarget=${ST}" >&2
if [ "$CHIP" != "auto" ] && [ "$ST" != "$CHIP" ]; then
  echo "::warning::upstream has no ${CHIP} subtarget, using ${ST}" >&2
fi
printf 'SUBTARGET=%s\n' "$ST"
