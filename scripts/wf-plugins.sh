#!/usr/bin/env bash
# Install optional plugins from plugins/plugins.conf and local packages/.
# If the source tree already carries a built-in package directory with the same
# name (e.g. package/fxfall/zmesh, package/fxfall/zmesh-agent,
# package/fxfall/luci-app-lumen), the built-in copy is removed so the plugin
# replaces it instead of duplicating the package definition.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

ROOT="${1:-${WRT_DIR:?}}"
cd "$ROOT"
DEST="package/custom"
mkdir -p "$DEST"

trim() { sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'; }

INJECTED=0

copy_local_packages() {
  local src="$GITHUB_WORKSPACE/packages" p
  [ -d "$src" ] || return 0
  for p in "$src"/*; do
    [ -d "$p" ] || continue
    [ -f "$p/Makefile" ] || { warn "local package $(basename "$p") has no Makefile, skipped"; continue; }
    rm -rf "$DEST/$(basename "$p")"
    cp -a "$p" "$DEST/"
    rm -rf "$DEST/$(basename "$p")/.git"
    log "local package: $(basename "$p")"
    INJECTED=$((INJECTED + 1))
  done
}
copy_local_packages

remove_builtin() {
  local name="$1" d
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    log "removing built-in package replaced by plugin: $d"
    rm -rf "$d"
  done < <(find package -mindepth 2 -maxdepth 2 -type d -name "$name" \
             ! -path 'package/custom/*' ! -path 'package/feeds/*' 2>/dev/null)
}

if [ "${PLUGINS_MODE:-manifest}" = "none" ]; then
  log "plugin manifest disabled"
else
  CONF="$GITHUB_WORKSPACE/plugins/plugins.conf"
  if [ ! -f "$CONF" ]; then
    warn "plugins.conf not found"
  else
    while IFS='|' read -r name repo branch subdir enabled devices; do
      name=$(printf '%s' "$name" | trim)
      [ -n "$name" ] || continue
      case "$name" in \#*) continue ;; esac

      repo=$(printf '%s' "$repo" | trim)
      branch=$(printf '%s' "$branch" | trim)
      subdir=$(printf '%s' "$subdir" | trim)
      enabled=$(printf '%s' "$enabled" | trim | tr '[:upper:]' '[:lower:]')
      devices=$(printf '%s' "$devices" | trim)

      case "$enabled" in
        true|1|yes|on) ;;
        *) continue ;;
      esac

      if [ -n "$devices" ] && [ "$devices" != "all" ]; then
        case ",${devices}," in
          *",${DEVICE_ID},"*) ;;
          *) log "skip $name (not for ${DEVICE_ID})"; continue ;;
        esac
      fi

      [ -n "$repo" ] || die "plugin $name is missing repo"
      [ -n "$branch" ] || branch=main

      log "plugin: $name ($repo@$branch)"
      tmp=$(mktemp -d)
      if [[ "$branch" =~ ^[0-9a-fA-F]{40}$ ]]; then
        if ! { git -C "$tmp" init -q src \
          && git -C "$tmp/src" remote add origin "$repo" \
          && git -C "$tmp/src" fetch --depth=1 origin "$branch" \
          && git -C "$tmp/src" checkout -q FETCH_HEAD; }; then
          rm -rf "$tmp"
          die "failed to fetch plugin: $repo@$branch"
        fi
      elif ! git clone --depth=1 -b "$branch" "$repo" "$tmp/src"; then
        rm -rf "$tmp"
        die "failed to clone plugin: $repo@$branch"
      fi
      if [ -f "$tmp/src/.gitmodules" ]; then
        git -C "$tmp/src" submodule update --init --recursive --depth=1 \
          || warn "submodule update failed for plugin $name"
      fi

      remove_builtin "$name"
      rm -rf "$DEST/$name"
      if [ -n "$subdir" ]; then
        [ -d "$tmp/src/$subdir" ] || { rm -rf "$tmp"; die "plugin $name subdir not found: $subdir"; }
        cp -a "$tmp/src/$subdir" "$DEST/$name"
      else
        cp -a "$tmp/src" "$DEST/$name"
        rm -rf "$DEST/$name/.git"
      fi
      rm -rf "$tmp"

      [ -f "$DEST/$name/Makefile" ] || die "plugin $name has no Makefile"
      if [ -f "$GITHUB_WORKSPACE/plugins/$name.sh" ]; then
        log "plugin hook: $name.sh"
        PLUGIN_DIR="$DEST/$name" WRT_DIR="$ROOT" DEVICE_ID="$DEVICE_ID" \
          bash "$GITHUB_WORKSPACE/plugins/$name.sh"
      fi
      INJECTED=$((INJECTED + 1))
    done < "$CONF"
  fi
fi

# Rebuild the package index after injection so the new packages are visible.
if [ "$INJECTED" -gt 0 ]; then
  log "rebuilding package index (make prepare-tmpinfo)"
  if ! make prepare-tmpinfo V=s > /tmp/prepare-tmpinfo.log 2>&1; then
    warn "make prepare-tmpinfo failed; injected packages may not be visible"
    tail -30 /tmp/prepare-tmpinfo.log || true
  else
    log "package index rebuilt"
  fi
fi

log "plugins ready (${INJECTED} injected)"
