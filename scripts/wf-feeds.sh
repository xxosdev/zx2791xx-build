#!/usr/bin/env bash
# Update and install feeds, then normalise permissions.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

ROOT="${1:-${WRT_DIR:?}}"
cd "$ROOT"

# Optional override of the source's feeds.conf.default (pinned feed commits).
if [ -n "${FEEDS_CONF:-}" ]; then
  [ -f "$GITHUB_WORKSPACE/$FEEDS_CONF" ] || die "feeds_conf not found: $FEEDS_CONF"
  cp "$GITHUB_WORKSPACE/$FEEDS_CONF" feeds.conf.default
  log "feeds.conf.default overridden from $FEEDS_CONF"
fi

log "feeds.conf.default:"
grep -E '^src-' feeds.conf.default || true

log "feeds update -a"
./scripts/feeds update -a

# OpenWrt's feed script does not always initialise submodules.
for feed in feeds/*; do
  [ -d "$feed/.git" ] || continue
  [ -f "$feed/.gitmodules" ] || continue
  log "submodules: $feed"
  git -C "$feed" submodule update --init --recursive --depth=1 \
    || warn "submodule update failed for $feed"
done

log "feeds install -a"
./scripts/feeds install -a

# Record feed commits for release metadata.
FEEDS_COMMITS=""
for feed in feeds/*; do
  [ -d "$feed/.git" ] || continue
  FEEDS_COMMITS="${FEEDS_COMMITS}$(basename "$feed")=$(git -C "$feed" rev-parse --short HEAD) "
done
[ -n "$FEEDS_COMMITS" ] && env_emit FEEDS_COMMITS "$FEEDS_COMMITS"
[ -n "$FEEDS_COMMITS" ] && log "feeds: $FEEDS_COMMITS"

# rpcd exec plugins and ucode files must be executable.
chmod -R go-w feeds/luci feeds/packages 2>/dev/null || true
find feeds/luci -path '*/root/usr/share/rpcd/ucode/*' -type f -exec chmod 0755 {} + 2>/dev/null || true
find feeds/luci -path '*/root/usr/share/rpcd/acl.d/*.json' -type f -exec chmod 0644 {} + 2>/dev/null || true
find feeds -path '*/root/usr/libexec/rpcd/*' -type f -print 2>/dev/null | while IFS= read -r f; do
  [ "$(head -c 2 "$f" 2>/dev/null)" = '#!' ] || continue
  tr -d '\r' < "$f" > "$f.lf" && cat "$f.lf" > "$f" && rm -f "$f.lf"
  chmod 0755 "$f"
done || true

log "feeds ready"
