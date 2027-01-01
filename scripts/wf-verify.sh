#!/usr/bin/env bash
# Verify the produced image, rootfs overlay, key packages and build stamp.
# Image naming/timestamping is done afterwards by scripts/stamp-firmware.sh.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

ROOT="${1:-${WRT_DIR:?}}"
META="$GITHUB_WORKSPACE/devices/${DEVICE_ID}.conf"
[ -f "$META" ] || die "device metadata not found: $META"
# shellcheck disable=SC1090
source "$META"
: "${PROFILE:?}" "${TARGET:?}"
SUBTARGET="${SUBTARGET:?}"
FORBIDDEN_PACKAGES="${FORBIDDEN_PACKAGES:-}"

COMMON_KEY_PACKAGES=""
KEY_PACKAGE_FILE="$GITHUB_WORKSPACE/configs/key-packages.conf"
if [ -f "$KEY_PACKAGE_FILE" ]; then
  # shellcheck disable=SC1090
  source "$KEY_PACKAGE_FILE"
fi

cd "$ROOT"
IMGDIR="bin/targets/${TARGET}/${SUBTARGET}"
[ -d "$IMGDIR" ] || die "image directory not found: $IMGDIR"

# ---------------------------------------------------------------------------
# Image files
# ---------------------------------------------------------------------------
IMG=""
for pat in '*-sysupgrade.bin' '*-sysupgrade.itb' '*-initramfs.itb' '*.itb'; do
  IMG=$(find "$IMGDIR" -maxdepth 1 -type f -name "$pat" -size +0c -print -quit 2>/dev/null || true)
  [ -n "$IMG" ] && break
done
[ -n "$IMG" ] || die "no non-empty firmware image found in $IMGDIR"
log "image: $IMG ($(du -h "$IMG" | cut -f1))"

if ! find "$IMGDIR" -maxdepth 1 -type f \( -name '*-sysupgrade.bin' -o -name '*-sysupgrade.itb' \) -size +0c | grep -q .; then
  warn "no sysupgrade image (initramfs only profile, e.g. SR7420 without external uboot/header)"
fi

# ---------------------------------------------------------------------------
# Rootfs checks
# ---------------------------------------------------------------------------
ROOTFS=$(find build_dir -maxdepth 2 -type d -name 'root-*' -print -quit 2>/dev/null || true)
[ -n "$ROOTFS" ] || die "rootfs directory not found under build_dir"
log "rootfs: $ROOTFS"

check_overlay() {
  local src="$1" f
  [ -d "$src" ] || return 0
  while IFS= read -r -d '' f; do
    [ -f "$ROOTFS/$f" ] || die "overlay file missing from rootfs: ${f#./}"
  done < <(cd "$src" && find . -type f ! -name '.gitkeep' ! -name '*.md' -print0)
}
check_overlay "$GITHUB_WORKSPACE/files/common"
check_overlay "$GITHUB_WORKSPACE/boards/${DEVICE_ID}/files"

if [ -d "$ROOTFS/lib/modules" ]; then
  count=$(find "$ROOTFS/lib/modules" -type f -name '*.ko*' 2>/dev/null | wc -l)
  log "kernel modules: ${count}"
  [ "$count" -gt 0 ] || die "no kernel modules found in rootfs"
else
  die "rootfs has no lib/modules"
fi

# ---------------------------------------------------------------------------
# Installed package database checks (apk or opkg)
# ---------------------------------------------------------------------------
PKG_DB=""
for db in "$ROOTFS/lib/apk/db/installed" "$ROOTFS/usr/lib/apk/db/installed" "$ROOTFS/usr/lib/opkg/status"; do
  [ -f "$db" ] && { PKG_DB="$db"; break; }
done

pkg_installed() {
  local p="$1"
  case "$PKG_DB" in
    *apk*)  grep -qx "P:${p}" "$PKG_DB" ;;
    *opkg*) grep -qx "Package: ${p}" "$PKG_DB" ;;
    *) return 1 ;;
  esac
}

if [ -n "$PKG_DB" ]; then
  log "package db: ${PKG_DB#$ROOTFS}"
  for p in ${COMMON_KEY_PACKAGES:-} ${KEY_PACKAGES:-}; do
    pkg_installed "$p" || die "key package missing from rootfs: ${p}"
  done
  for p in $FORBIDDEN_PACKAGES; do
    if pkg_installed "$p"; then die "forbidden package present in rootfs: ${p}"; fi
  done
  log "key/forbidden package checks OK"
else
  warn "no apk/opkg package database found in rootfs; skipping package checks"
fi

# ---------------------------------------------------------------------------
# Plugin asset checks (only when the package is enabled)
# ---------------------------------------------------------------------------
check_any_asset() {
  local label="$1"; shift
  local f
  for f in "$@"; do
    if [ -f "$ROOTFS/$f" ]; then
      log "${label} asset OK: $f"
      return 0
    fi
  done
  die "${label} asset missing from rootfs: $*"
}

if grep -qx 'CONFIG_PACKAGE_luci-app-passwall2=y' .config; then
  for f in usr/bin/xray usr/bin/geoview usr/share/v2ray/geoip.dat usr/share/v2ray/geosite.dat; do
    [ -f "$ROOTFS/$f" ] || die "PassWall2 asset missing from rootfs: $f"
  done
  log "PassWall2 assets OK"
fi
if grep -qx 'CONFIG_PACKAGE_luci-app-easytier=y' .config; then
  for f in usr/bin/easytier-core usr/bin/easytier-cli; do
    [ -f "$ROOTFS/$f" ] || die "EasyTier asset missing from rootfs: $f"
  done
  log "EasyTier assets OK"
fi
if grep -qx 'CONFIG_PACKAGE_luci-app-lumen=y' .config; then
  check_any_asset Lumen usr/sbin/lumend usr/bin/lumend
fi
if grep -qx 'CONFIG_PACKAGE_xxstyle-stun=y' .config; then
  check_any_asset XxStyle-STUN usr/libexec/xxstyle-stun
fi
if grep -qx 'CONFIG_PACKAGE_xxstyle-data=y' .config; then
  check_any_asset XxStyle-data usr/libexec/xxstyle-run etc/init.d/xxstyle-collector
fi
if grep -qx 'CONFIG_PACKAGE_ddns-go=y' .config; then
  check_any_asset ddns-go usr/bin/ddns-go usr/sbin/ddns-go
fi
if grep -qx 'CONFIG_PACKAGE_zmesh-agent=y' .config; then
  for f in usr/sbin/zmesh-agent etc/init.d/zmesh-agent; do
    [ -f "$ROOTFS/$f" ] || die "ZMesh agent asset missing from rootfs: $f"
  done
  log "ZMesh agent assets OK"
fi
if grep -qx 'CONFIG_PACKAGE_luci-app-zmesh=y' .config; then
  for f in usr/sbin/zmeshd usr/bin/zmesh-ctl etc/config/zmesh etc/init.d/zmeshd; do
    [ -f "$ROOTFS/$f" ] || die "ZMesh asset missing from rootfs: $f"
  done
  log "ZMesh assets OK"
fi

# ---------------------------------------------------------------------------
# Build stamp (computed once at job start; never compared with today's date,
# so a build crossing midnight still verifies cleanly)
# ---------------------------------------------------------------------------
STATUS_JS="www/luci-static/resources/view/status/include/10_system.js"
[ -f "$ROOTFS/$STATUS_JS" ] || die "missing rootfs file: $STATUS_JS"
if [ -n "${BUILD_STAMP:-}" ]; then
  grep -Fq "$BUILD_STAMP" "$ROOTFS/$STATUS_JS" \
    || die "build stamp missing from rootfs $STATUS_JS: ${BUILD_STAMP}"
  log "build stamp OK: ${BUILD_STAMP}"
else
  STAMP_RE='Build R[0-9]{2}\.[0-9]{2}\.[0-9]{2} By '
  grep -Eq "$STAMP_RE" "$ROOTFS/$STATUS_JS" \
    || die "build stamp missing from rootfs $STATUS_JS"
  log "build stamp OK: $(grep -Eo "${STAMP_RE}[^'\" ]*" "$ROOTFS/$STATUS_JS" | head -n1 || true)"
fi

# Drop the per-target package feed from the firmware directory (like upstream CI).
if [ -d "$IMGDIR/packages" ]; then
  rm -rf "$IMGDIR/packages"
  log "removed $IMGDIR/packages"
fi

log "verify OK"
