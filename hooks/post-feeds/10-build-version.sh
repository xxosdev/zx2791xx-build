#!/usr/bin/env bash
# Append the build stamp ("Build Ryy.mm.dd By <author>") to the LuCI status
# overview Firmware Version line.
#
# BUILD_STAMP is computed once at job start (Asia/Shanghai) and exported to
# GITHUB_ENV, so a build crossing midnight always carries a single consistent
# date. scripts/wf-verify.sh checks for this exact string in the rootfs and
# never compares it against the current date.
set -euo pipefail

ROOT="${WRT_DIR:?}"
STAMP="${BUILD_STAMP:?BUILD_STAMP is not set}"
STAMP="${STAMP//$'\r'/}"

SYS_JS=$(find "$ROOT/feeds" "$ROOT/package" -type f -path '*/status/include/10_system.js' 2>/dev/null | head -n 1 || true)
[ -n "$SYS_JS" ] || { echo "::error::10_system.js not found under feeds/ or package/" >&2; exit 1; }

python3 - "$SYS_JS" "$STAMP" <<'PY'
import re
import sys

path, stamp = sys.argv[1], sys.argv[2]
src = open(path, encoding='utf-8').read()

if stamp in src:
    print('build stamp already present, skipping')
    sys.exit(0)

# Matches both layouts:
#   _('Firmware Version'), (L.isObject(boardinfo.release) ? ...) + (luciversion || ''),
#   _('Firmware Version'), [firmware, luciversion.branch].filter(Boolean).join(' / '),
pat = re.compile(r"^(\s*_\((['\"])Firmware Version\2\)\s*,\s*)(.+?)(,?)\s*$")
esc = stamp.replace('\\', '\\\\').replace("'", "\\'")
lines = src.splitlines(keepends=True)
patched = False
for i, line in enumerate(lines):
    body = line.rstrip('\r\n')
    nl = line[len(body):]
    m = pat.match(body)
    if not m:
        continue
    expr = m.group(3).strip()
    lines[i] = "%s(%s) + ' %s'%s%s" % (m.group(1), expr, esc, m.group(4), nl)
    patched = True
    break

if not patched:
    print('Firmware Version line not found in %s' % path, file=sys.stderr)
    sys.exit(1)

open(path, 'w', encoding='utf-8').write(''.join(lines))
print('build stamp written: %s' % stamp)
PY

echo "build stamp: ${STAMP}"
