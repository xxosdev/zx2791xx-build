#!/usr/bin/env bash
# Build cache helper for ZX2791xx (adapted from rtl9617c-build + Actions-ZWRT-ZX2791XX).
#
# Build cache object: staging_dir/host*, staging_dir/tool* (never target-*).
#   key    = zwrt-<source>-<branch>-<subtarget>-<host_mode>-<toolchain fingerprint>
#   prefix = zwrt-<source>-<branch>-<subtarget>-<host_mode>
# The fingerprint is the git tree hash of tools/ toolchain/ include/ scripts/
# rules.mk Makefile feeds.conf.default, so upstream changes under target/ or
# package/ do NOT change the key.
#
# ccache uses a separate rolling cache:
#   zwrt-ccache-<source>-<branch>-<subtarget>-<host_mode>-<run_id>-<attempt>
#
# Subcommands:
#   key <root> | prepare <root> | fix-info <root> | freeze <root>
#   pack <root> <out> | unpack <root> <in>
#   restore-backup <root> | backup <root>
#   keepalive-list | rollover | clean | stats <root>
set -uo pipefail
source "$(dirname "$0")/lib.sh"

CMD="${1:-}"
shift || true
ROOT="${1:-${WRT_DIR:-/workdir/openwrt}}"

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------
# Print an output line to stdout and GITHUB_OUTPUT (also set via GITHUB_ENV).
cache_out() {
  local k="$1" v="$2"
  printf '%s=%s\n' "$k" "$v"
  [ -n "${GITHUB_OUTPUT:-}" ] && printf '%s=%s\n' "$k" "$v" >> "$GITHUB_OUTPUT"
  [ -n "${GITHUB_ENV:-}" ] && printf '%s=%s\n' "$k" "$v" >> "$GITHUB_ENV"
  return 0
}

cache_prefix() {
  local src branch st mode
  src=$(slug "${SOURCE_REPO:-${SOURCE:-unknown}}")
  branch=$(slug "${SOURCE_REF:-${REPO_BRANCH:-unknown}}")
  st=$(slug "${SUBTARGET:-zx279133}")
  mode=$(slug "${HOST_MODE:-prebuilt}")
  printf 'zwrt-%s-%s-%s-%s' "$src" "$branch" "$st" "$mode"
}

# Toolchain fingerprint: hash of the tree ids that determine tools/toolchain output.
toolchain_fingerprint() {
  local p tree h="" found=0
  for p in tools toolchain include scripts rules.mk Makefile feeds.conf.default; do
    if tree=$(git rev-parse "HEAD:$p" 2>/dev/null); then
      found=$((found + 1))
    else
      tree="missing"
    fi
    h="${h}${p}:${tree}"$'\n'
  done
  [ "$found" -gt 0 ] || { echo unknown; return 0; }
  printf '%s' "$h" | sha1sum | awk '{print $1}'
}

cmd_key() {
  cd "$ROOT" || die "cannot enter $ROOT"
  local commit tc_hash prefix key cc_prefix cc_key dl_key dl_prefix week src_slug
  commit=$(git rev-parse HEAD 2>/dev/null) || commit=unknown
  tc_hash=$(toolchain_fingerprint 2>/dev/null) || tc_hash=""
  [ -n "$tc_hash" ] || { warn "toolchain fingerprint failed, falling back to unknown"; tc_hash=unknown; }
  prefix=$(cache_prefix)
  key="${prefix}-${tc_hash}"
  cc_prefix="zwrt-ccache-${prefix#zwrt-}"
  cc_key="${cc_prefix}-${GITHUB_RUN_ID:-0}-${GITHUB_RUN_ATTEMPT:-1}"
  week=$(date -u +%Y%W)
  src_slug=$(slug "${SOURCE_REPO:-${SOURCE:-unknown}}")
  dl_key="zwrt-dl-${src_slug}-$(slug "${SOURCE_REF:-${REPO_BRANCH:-unknown}}")-${week}"
  dl_prefix="zwrt-dl-${src_slug}-$(slug "${SOURCE_REF:-${REPO_BRANCH:-unknown}}")-"

  cache_out COMMIT "$commit"
  cache_out TOOLCHAIN_HASH "$tc_hash"
  cache_out PREFIX "$prefix"
  cache_out KEY "$key"
  cache_out CC_PREFIX "$cc_prefix"
  cache_out CC_KEY "$cc_key"
  cache_out DL_KEY "$dl_key"
  cache_out DL_PREFIX "$dl_prefix"
  cache_out WEEK "$week"
  # Never use CCACHE_* names here: ccache reads CCACHE_PREFIX as a compiler prefix.
  cache_out ZWRT_CCACHE_PREFIX "$cc_prefix"
  cache_out ZWRT_CCACHE_KEY "$cc_key"

  echo "========================================"
  echo "source      : ${SOURCE_REPO:-?}@${SOURCE_REF:-?}"
  echo "subtarget   : ${SUBTARGET:-?}"
  echo "host mode   : ${HOST_MODE:-prebuilt}"
  echo "commit      : $commit"
  echo "fingerprint : $tc_hash"
  echo "prefix      : $prefix"
  echo "key         : $key"
  echo "ccache key  : $cc_key"
  echo "dl key      : $dl_key"
  echo "========================================"
}

# ---------------------------------------------------------------------------
# host stamp freeze / thaw (source mode avoids re-bootstrapping go/rust)
# ---------------------------------------------------------------------------
HOST_STAMP_MIRROR="staging_dir/host/.builddir-stamps"

thaw_host_stamps() {
  [ -d "$HOST_STAMP_MIRROR" ] || return 0
  if [ "${HOST_MODE:-prebuilt}" != "source" ]; then
    echo "prebuilt mode: ignoring build_dir stamp mirror"
    return 0
  fi
  local n=0 rel
  while IFS= read -r -d '' f; do
    rel="${f#./}"
    mkdir -p "$(dirname "$rel")"
    cp -a "$HOST_STAMP_MIRROR/$rel" "$rel" 2>/dev/null || continue
    n=$((n + 1))
  done < <(cd "$HOST_STAMP_MIRROR" && find . -type f -print0)
  [ "$n" -gt 0 ] && echo "restored $n build_dir host stamps"
  return 0
}

cmd_freeze() {
  cd "$ROOT" || die "cannot enter $ROOT"
  if [ "${HOST_MODE:-prebuilt}" != "source" ]; then
    rm -rf "$HOST_STAMP_MIRROR"
    echo "prebuilt mode: not freezing build_dir stamps"
    return 0
  fi
  rm -rf "$HOST_STAMP_MIRROR"
  mkdir -p "$HOST_STAMP_MIRROR"
  local n=0 rel
  while IFS= read -r -d '' f; do
    rel="${f#./}"
    mkdir -p "$HOST_STAMP_MIRROR/$(dirname "$rel")"
    cp -a "$f" "$HOST_STAMP_MIRROR/$rel" 2>/dev/null || continue
    n=$((n + 1))
  done < <(find build_dir/host build_dir/hostpkg \
             -maxdepth 2 -type f \
             \( -name '.prepared*' -o -name '.configured' -o -name '.built' \) \
             -print0 2>/dev/null)
  echo "froze $n build_dir host stamps -> $HOST_STAMP_MIRROR"
  [ "$n" -gt 0 ] || warn "no build_dir host stamps found to freeze"
  return 0
}

# ---------------------------------------------------------------------------
# prepare: make restored cache accepted by make
# ---------------------------------------------------------------------------
cmd_prepare() {
  cd "$ROOT" || die "cannot enter $ROOT"
  mkdir -p "$ROOT/.ccache" "$ROOT/staging_dir/host" "$ROOT/staging_dir/hostpkg" "$ROOT/tmp"

  # Drop a toolchain cache without musl headers (left by an interrupted run).
  local hdr_ok=0 d
  for d in "$ROOT"/staging_dir/toolchain-*/aarch64-openwrt-linux-musl/include \
           "$ROOT"/staging_dir/toolchain-*/aarch64-openwrt-linux-musl/sys-include; do
    [ -f "$d/stdio.h" ] && hdr_ok=1
  done
  if [ "$hdr_ok" -eq 0 ] && compgen -G "$ROOT/staging_dir/toolchain-*" >/dev/null; then
    warn "cached toolchain has no musl headers; dropping toolchain dirs"
    rm -rf "$ROOT"/build_dir/toolchain-* "$ROOT"/staging_dir/toolchain-*
  fi

  thaw_host_stamps

  local nstamp=0
  while IFS= read -r d; do
    [ -d "$d" ] || continue
    find "$d" -type f -exec touch {} + 2>/dev/null || true
    nstamp=$(( nstamp + $(find "$d" -type f 2>/dev/null | wc -l) ))
  done <<< "$(find staging_dir -type d -name stamp -not -path '*target*' 2>/dev/null)"

  if [ "${CACHE_EXACT:-false}" = "true" ]; then
    echo "exact cache hit: keeping tools/toolchain compile stamps"
  else
    rm -f staging_dir/host/stamp/.tools_compile* 2>/dev/null || true
    for d in staging_dir/toolchain-*/stamp; do
      [ -d "$d" ] || continue
      rm -f "$d"/.toolchain_compile 2>/dev/null || true
    done
    echo "non-exact cache hit: cleared tools/toolchain compile stamps"
  fi

  mkdir -p tmp
  echo 1 > tmp/.build
  find staging_dir -maxdepth 1 -type d -exec touch {} + 2>/dev/null || true
  echo "refreshed $nstamp staging stamps (excluding target)"
  return 0
}

cmd_fix_info() {
  [ -f "$ROOT/.config" ] || { warn "no .config; skipping toolchain info.mk fix"; return 0; }
  local gccv imk
  gccv=$(sed -n 's/^CONFIG_GCC_VERSION="\([^"]*\)".*/\1/p' "$ROOT/.config" | head -n1 || true)
  if [ -z "$gccv" ]; then
    warn "CONFIG_GCC_VERSION not found; leaving toolchain info.mk as-is"
    return 0
  fi
  for imk in "$ROOT"/staging_dir/toolchain-*/info.mk; do
    [ -f "$imk" ] || continue
    sed -i "s|^GCC_VERSION=.*|GCC_VERSION=$gccv|" "$imk"
    log "fixed GCC_VERSION=$gccv in $imk"
  done
  return 0
}

# ---------------------------------------------------------------------------
# pack / unpack (Release backup channel)
# ---------------------------------------------------------------------------
cmd_pack() {
  local out="${2:-}"
  cd "$ROOT" || die "cannot enter $ROOT"
  [ -n "$out" ] || die "usage: $0 pack <root> <outfile>"

  local list; list=$(mktemp)
  ls -d staging_dir/host staging_dir/hostpkg staging_dir/toolchain* 2>/dev/null > "$list" || true
  if [ ! -s "$list" ]; then
    warn "nothing to pack (staging_dir is empty?)"
    rm -f "$list"; return 1
  fi
  mkdir -p "$(dirname "$out")"
  rm -f "$out"
  if tar -I zstdmt -cf "$out" -T "$list" 2>/dev/null \
     || tar -I zstd -cf "$out" -T "$list" 2>/dev/null \
     || tar -cf "$out" -T "$list"; then
    echo "packed: $out ($(du -h "$out" | cut -f1))"
  else
    warn "pack failed"
    rm -f "$out" "$list"; return 1
  fi
  rm -f "$list"
  return 0
}

cmd_unpack() {
  local in="${2:-}"
  cd "$ROOT" || die "cannot enter $ROOT"
  [ -n "$in" ] || die "usage: $0 unpack <root> <infile>"
  [ -f "$in" ] || { warn "$in not found"; return 1; }
  if tar -I unzstd -xf "$in" 2>/dev/null \
     || tar -I zstd -xf "$in" 2>/dev/null \
     || tar -xf "$in"; then
    echo "unpacked: $in"
  else
    warn "unpack failed: $in"
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Release backup
# ---------------------------------------------------------------------------
cmd_restore_backup() {
  require_env GH_TOKEN GITHUB_REPOSITORY PREFIX
  local release="${CACHE_RELEASE:-cache-backup}"
  local asset tmp
  tmp=$(mktemp -d)
  emit restored false
  emit restored_key ''

  if ! gh release view "$release" --repo "$GITHUB_REPOSITORY" >/dev/null 2>&1; then
    warn "release ${release} not found; cold build"
    rm -rf "$tmp"; return 0
  fi

  asset=$(gh release view "$release" --repo "$GITHUB_REPOSITORY" --json assets -q "
    [.assets[] | select(.name | startswith(\"${PREFIX}-\") and endswith(\".tzst\"))]
    | sort_by(.createdAt) | reverse
    | ((map(select(.name | endswith(\"-early.tzst\") | not)) | first) // first)
    | .name // empty
  " 2>/dev/null || true)

  if [ -z "$asset" ]; then
    warn "no Release backup for prefix ${PREFIX}"
    rm -rf "$tmp"; return 0
  fi

  log "downloading Release backup: ${asset}"
  if gh release download "$release" --repo "$GITHUB_REPOSITORY" -p "$asset" -D "$tmp" \
     && bash "$0" unpack "$ROOT" "$tmp/$asset"; then
    emit restored true
    emit restored_key "${asset%.tzst}"
    log "restored from Release backup: ${asset}"
  else
    warn "failed to restore Release backup: ${asset}"
  fi
  rm -rf "$tmp"
  return 0
}

cmd_backup() {
  require_env GH_TOKEN GITHUB_REPOSITORY KEY PREFIX
  local release="${CACHE_RELEASE:-cache-backup}"
  # Always named after the full key: backup only runs after a successful step
  # (toolchain or firmware), so restored_key == KEY and the cache is exact.
  local tarball="${KEY}.tar.zst"

  local out="$ROOT/$tarball"
  bash "$0" pack "$ROOT" "$out" || { warn "pack failed; skipping Release backup"; return 0; }

  local sz
  sz=$(stat -c%s "$out")
  if [ "$sz" -gt 2000000000 ]; then
    warn "backup is $((sz / 1048576)) MB, over GitHub Release 2 GiB limit; skipping"
    rm -f "$out"; return 0
  fi

  if ! gh release view "$release" --repo "$GITHUB_REPOSITORY" >/dev/null 2>&1; then
    gh release create "$release" --repo "$GITHUB_REPOSITORY" \
      --title "Build Cache Backup" \
      --notes "Toolchain cache backups (staging_dir/host* + tool*). Maintained automatically; do not delete manually." \
      --latest=false || true
  fi

  log "uploading $tarball ($((sz / 1048576)) MB)"
  gh release upload "$release" "$out" --repo "$GITHUB_REPOSITORY" --clobber || {
    warn "upload failed"; rm -f "$out"; return 0
  }

  # Keep only the newest backup for this cache family.
  while IFS= read -r old; do
    [ -n "$old" ] || continue
    [ "$old" = "$tarball" ] && continue
    case "$old" in
      "${PREFIX}-"*.tzst)
        log "removing old backup: $old"
        gh release delete-asset "$release" "$old" --repo "$GITHUB_REPOSITORY" -y 2>/dev/null || true
        ;;
    esac
  done < <(gh release view "$release" --repo "$GITHUB_REPOSITORY" --json assets \
             -q '.assets[].name' 2>/dev/null || true)
  rm -f "$out"
  return 0
}

# ---------------------------------------------------------------------------
# Cache listing / rollover / keepalive
# ---------------------------------------------------------------------------
list_caches_json() {
  require_env GH_TOKEN GITHUB_REPOSITORY
  gh cache list -R "$GITHUB_REPOSITORY" --limit 200 --json id,key,createdAt,sizeInBytes
}

# Python helper: reads cache JSON on stdin, prints keep keys (one per line).
# mode=keepalive -> newest key per family
# mode=rollover  -> print "KEEP<TAB>key" lines for every kept key (deletes the rest)
cache_select_python() {
  python3 -c '
import json, re, sys

mode = sys.argv[1]
data = json.load(sys.stdin)

def family(key):
    if key.startswith("zwrt-ccache-"):
        return ("ccache", re.sub(r"-[0-9]+-[0-9]+$", "", key))
    if key.startswith("zwrt-dl-"):
        return ("dl", re.sub(r"-[0-9]{6}$", "", key))
    if key.startswith("zwrt-"):
        base = re.sub(r"-early$", "", key)
        base = re.sub(r"-[0-9a-f]{40}$", "", base)
        return ("build", base)
    return (None, None)

groups = {}
for item in data:
    kind, fam = family(item["key"])
    if not kind:
        continue
    groups.setdefault((kind, fam), []).append(item)

def pick(items):
    # Prefer newest non-early build key; otherwise newest.
    non_early = [i for i in items if not i["key"].endswith("-early")]
    pool = non_early or items
    return sorted(pool, key=lambda i: i["createdAt"], reverse=True)[0]

if mode == "keepalive":
    out = []
    for k, items in sorted(groups.items()):
        out.append(pick(items)["key"])
    print(json.dumps(out))
else:
    for k, items in sorted(groups.items()):
        keep = pick(items)
        print("KEEP\t" + keep["key"])
        for i in items:
            if i["key"] != keep["key"]:
                print("DEL\t%s\t%s" % (i["id"], i["key"]))
' "$1"
}

keepalive_list() {
  local json keys count
  json=$(mktemp)
  list_caches_json > "$json"
  keys=$(cache_select_python keepalive < "$json")
  count=$(printf '%s' "$keys" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')
  rm -f "$json"
  if [ "$count" -eq 0 ]; then
    warn "no zwrt-* caches found"
    emit keys '[]'
    emit count 0
    return 0
  fi
  log "cache families: $count"
  emit keys "$keys"
  emit count "$count"
  return 0
}

rollover_all() {
  require_env GH_TOKEN GITHUB_REPOSITORY
  local json plan deleted=0
  json=$(mktemp)
  list_caches_json > "$json"
  plan=$(cache_select_python rollover < "$json")
  rm -f "$json"
  while IFS=$'\t' read -r action a b; do
    [ -n "${action:-}" ] || continue
    if [ "$action" = "KEEP" ]; then
      log "keep: $a"
    elif [ "$action" = "DEL" ]; then
      log "delete: $b (id=$a)"
      gh cache delete "$a" -R "$GITHUB_REPOSITORY" 2>/dev/null && deleted=$((deleted + 1)) || true
    fi
  done <<< "$plan"
  log "rollover done: deleted $deleted caches"
  return 0
}

cmd_clean() {
  require_env GH_TOKEN GITHUB_REPOSITORY
  local mode="${MODE:-rollover}"
  case "$mode" in
    rollover)
      rollover_all
      ;;
    prefix)
      [ -n "${PREFIX:-}" ] || die "mode=prefix requires PREFIX"
      gh cache list -R "$GITHUB_REPOSITORY" --limit 200 --json id,key \
        | python3 -c '
import json, sys
p = sys.argv[1]
for c in json.load(sys.stdin):
    if c["key"].startswith(p):
        print("%s\t%s" % (c["id"], c["key"]))
' "$PREFIX" \
        | while IFS=$'\t' read -r id key; do
            log "delete: $key"
            gh cache delete "$id" -R "$GITHUB_REPOSITORY" 2>/dev/null || true
          done
      ;;
    all)
      gh cache list -R "$GITHUB_REPOSITORY" --limit 200 --json id,key \
        | python3 -c '
import json, sys
for c in json.load(sys.stdin):
    print("%s\t%s" % (c["id"], c["key"]))
' \
        | while IFS=$'\t' read -r id key; do
            log "delete: $key"
            gh cache delete "$id" -R "$GITHUB_REPOSITORY" 2>/dev/null || true
          done
      if gh release view "${CACHE_RELEASE:-cache-backup}" --repo "$GITHUB_REPOSITORY" >/dev/null 2>&1; then
        log "delete release: ${CACHE_RELEASE:-cache-backup}"
        gh release delete "${CACHE_RELEASE:-cache-backup}" --repo "$GITHUB_REPOSITORY" -y --cleanup-tag 2>/dev/null || true
      fi
      ;;
    runs)
      local keep="${KEEP_RUNS:-5}"
      gh run list -R "$GITHUB_REPOSITORY" --limit 200 \
        --json databaseId,status,createdAt \
        | python3 -c '
import json, sys
keep = int(sys.argv[1])
runs = [r for r in json.load(sys.stdin) if r.get("status") == "completed"]
runs.sort(key=lambda r: r["createdAt"], reverse=True)
for r in runs[keep:]:
    print(r["databaseId"])
' "$keep" \
        | while IFS= read -r id; do
            [ -n "$id" ] || continue
            log "delete run: $id"
            gh run delete "$id" -R "$GITHUB_REPOSITORY" 2>/dev/null || true
          done
      ;;
    *)
      die "unknown clean mode: $mode (rollover/prefix/all/runs)"
      ;;
  esac
  return 0
}

cmd_stats() {
  cd "$ROOT" 2>/dev/null || { warn "cannot enter $ROOT"; return 0; }
  for d in .ccache dl build_dir staging_dir staging_dir/host staging_dir/hostpkg staging_dir/toolchain*; do
    [ -e "$d" ] || continue
    printf '%-40s %s\n' "$d" "$(du -sh "$d" 2>/dev/null | cut -f1)"
  done
  if command -v ccache >/dev/null 2>&1; then
    CCACHE_DIR="$ROOT/.ccache" ccache -s 2>/dev/null | head -12 || true
  fi
  return 0
}

case "$CMD" in
  key)             cmd_key ;;
  prepare)         cmd_prepare ;;
  fix-info)        cmd_fix_info ;;
  freeze)          cmd_freeze ;;
  pack)            cmd_pack "$ROOT" "${2:-}" ;;
  unpack)          cmd_unpack "$ROOT" "${2:-}" ;;
  restore-backup)  cmd_restore_backup ;;
  backup)          cmd_backup ;;
  keepalive-list)  keepalive_list ;;
  rollover)        rollover_all ;;
  clean)           cmd_clean ;;
  stats)           cmd_stats ;;
  *)               die "unknown command: ${CMD:-<empty>}" ;;
esac
