#!/usr/bin/env bash
# Build toolchain or firmware, with failure diagnostics.
#   wf-build.sh toolchain <root>   download + build tools/toolchain (+ host go/rust in source mode)
#   wf-build.sh download  <root>   make download (3 attempts, hard fail)
#   wf-build.sh firmware  <root>   compile world with failure diagnostics
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MODE="${1:-firmware}"
ROOT="${2:-${WRT_DIR:?}}"
OUT="$GITHUB_WORKSPACE/out"
LOGDIR="$GITHUB_WORKSPACE/build-logs"
mkdir -p "$OUT" "$LOGDIR"
cd "$ROOT"

META="$GITHUB_WORKSPACE/devices/${DEVICE_ID:-}.conf"
if [ -f "$META" ]; then
  # shellcheck disable=SC1090
  source "$META"
fi

JOBS=$(awk -v p="$(nproc)" '/^MemAvailable:/{m=int($2/2097152)+1} END{print (m<p?m:p)}' /proc/meminfo)
[ "${JOBS:-0}" -ge 1 ] 2>/dev/null || JOBS=1

clean_small_dl() {
  find dl -size -1024c -type f -exec rm -f {} + 2>/dev/null || true
}

build_toolchain() {
  log "mode=toolchain jobs=${JOBS}"
  local ok=0 i
  for i in 1 2 3; do
    log "tools/toolchain download (attempt ${i})"
    if make tools/download toolchain/download -j8; then ok=1; break; fi
    warn "tools/toolchain download attempt ${i} failed"
    sleep 5
  done
  [ "$ok" -eq 1 ] || die "tools/toolchain download failed after 3 attempts"

  clean_small_dl
  echo "dl files: $(find dl -type f 2>/dev/null | wc -l)"

  local miss="" pat
  for pat in 'musl-*.tar.gz' 'gcc-*' 'binutils-*'; do
    ls dl/$pat >/dev/null 2>&1 || miss="$miss $pat"
  done
  [ -z "$miss" ] || die "toolchain sources missing in dl:$miss"

  if ! make tools/install -j"$JOBS"; then
    warn "parallel tools/install failed; retrying with -j1 V=s"
    make tools/install -j1 V=s || die "tools/install failed"
  fi
  if ! make toolchain/install -j"$JOBS"; then
    warn "parallel toolchain/install failed; retrying with -j1 V=s"
    make toolchain/install -j1 V=s || die "toolchain/install failed"
  fi
  mkdir -p tmp && echo 1 > tmp/.build

  if ! is_true "${PREBUILT_HOST:-true}"; then
    log "prebuilt_host=false: building host go/rust from source"
    local p rel bin hits
    for p in golang-bootstrap golang rust; do
      rel=$(find -L package -maxdepth 4 -type d -name "$p" 2>/dev/null | head -1 || true)
      [ -n "$rel" ] || { warn "no $p package in tree, skipped"; continue; }
      log "make ${rel}/host/compile"
      make "$rel/download" >/dev/null 2>&1 || true
      make "$rel/host/compile" -j"$JOBS" || make "$rel/host/compile" -j1 V=s \
        || warn "$p host compile failed (continuing)"
      case "$p" in rust) bin=rustc ;; *) bin=go ;; esac
      hits=$(find staging_dir -path "*/bin/$bin" \( -type f -o -type l \) 2>/dev/null | head -1 || true)
      if [ -n "$hits" ]; then
        log "$p artifact present: $hits"
      else
        warn "$p: make returned 0 but staging_dir has no $bin"
      fi
    done
  fi

  bash "$GITHUB_WORKSPACE/scripts/wf-cache.sh" freeze "$ROOT" || true
  env_emit BUILD_STATUS toolchain
  log "toolchain ready"
}

build_download() {
  log "mode=download jobs=${JOBS}"
  local ok=0 i
  for i in 1 2 3; do
    log "make download (attempt ${i})"
    if make download -j8; then ok=1; break; fi
    warn "make download attempt ${i} failed"
    sleep 5
  done
  clean_small_dl
  echo "dl files: $(find dl -type f 2>/dev/null | wc -l)"
  [ "$ok" -eq 1 ] || die "make download failed after 3 attempts; fix downloads before compiling"
  env_emit BUILD_STATUS downloaded
  log "download complete"
}

build_firmware() {
  log "mode=firmware jobs=${JOBS}"
  if [ -f include/rust-package.mk ] && [ -f "$GITHUB_WORKSPACE/scripts/ensure-rust-links.sh" ]; then
    bash "$GITHUB_WORKSPACE/scripts/ensure-rust-links.sh" "$ROOT" \
      || die "Rust toolchain link check failed (would fail later with Error 127)"
  fi

  local LOG="$LOGDIR/build.log"
  : > "$LOG"
  log "building ${PROFILE:-?} / chip ${CHIP:-?} / wifi ${WIFI_GROUP:-?}/${WIFI_STACK:-?}"

  try_build() {
    local tag="$1"; shift
    echo "::group::make $* [$tag]"
    set -o pipefail
    make "$@" 2>&1 | tee -a "$LOG"
    local rc=${PIPESTATUS[0]}
    echo "::endgroup::"
    echo "[$tag] make $* -> rc=${rc}"
    return "$rc"
  }

  local ok=0 FAILED_SUBS="" FAILED_SUB="" VERBOSE_TARGET=""
  if try_build "j${JOBS}" -j"${JOBS}"; then
    ok=1
  else
    # Handles both "ERROR: package/foo failed to build." and
    # "ERROR: package/foo [host] failed to build."
    FAILED_SUBS=$(grep -oE 'ERROR: [^ ]+( \[[^]]+\])? failed to build' "$LOG" \
      | sed -E 's/^ERROR: //; s/ \[[^]]+\]//; s/ failed to build$//' | awk '!seen[$0]++' || true)
    if [ -n "$FAILED_SUBS" ]; then
      echo "failed subdirectories (in order):"
      printf '  %s\n' "$FAILED_SUBS"
    fi
    FAILED_SUB=$(printf '%s\n' "$FAILED_SUBS" | grep -v '^$' | head -1 || true)
    case "$FAILED_SUB" in
      target/linux) VERBOSE_TARGET="target/linux/install" ;;
      package/*)    VERBOSE_TARGET="$FAILED_SUB/compile" ;;
      *)            VERBOSE_TARGET="" ;;
    esac
    if [ "$VERBOSE_TARGET" = "target/linux/install" ]; then
      echo "::group::rerun $VERBOSE_TARGET (V=s)"
      make -j1 V=s "$VERBOSE_TARGET" >> "$LOG" 2>&1 || true
      tail -60 "$LOG" || true
      echo "::endgroup::"
    elif [ -n "$VERBOSE_TARGET" ]; then
      # A failed package may leave partial stamps behind; clean it and rebuild
      # verbosely so the real error is visible. If the clean rebuild succeeds,
      # retry the full build instead of giving up.
      echo "::group::clean + verbose rebuild of $FAILED_SUB"
      make -j1 V=s "$FAILED_SUB/clean" >> "$LOG" 2>&1 || true
      if make -j1 V=s "$VERBOSE_TARGET" >> "$LOG" 2>&1; then
        echo "clean rebuild of $FAILED_SUB succeeded"
        echo "::endgroup::"
        log "retrying full build after clean rebuild of $FAILED_SUB"
        if try_build "retry-j${JOBS}" -j"${JOBS}"; then
          ok=1
        fi
      else
        tail -60 "$LOG" || true
        echo "::endgroup::"
      fi
    else
      warn "no failed subdir parsed ('$FAILED_SUB'); retrying -j1 / V=s"
      if try_build "j1" -j1; then
        ok=1
      elif try_build "verbose" -j1 V=s; then
        ok=1
      fi
    fi
  fi

  if [ "$ok" -ne 1 ]; then
    cp -f "$LOG" "$LOGDIR/failure.log" 2>/dev/null || true

    local FIRST_FAIL WLOGS WLOG_DEST wf wrel
    FIRST_FAIL=$(printf '%s\n' "${FAILED_SUBS:-}" | grep -v '^$' | head -1 || true)
    WLOGS="$ROOT/logs"
    if [ -d "$WLOGS" ]; then
      WLOG_DEST="$LOGDIR/openwrt-logs"
      mkdir -p "$WLOG_DEST" 2>/dev/null || true
      while IFS= read -r wf; do
        [ -n "$wf" ] || continue
        wrel="${wf#"$WLOGS"/}"
        mkdir -p "$WLOG_DEST/$(dirname "$wrel")" 2>/dev/null || true
        cp -f "$wf" "$WLOG_DEST/$wrel" 2>/dev/null || true
      done <<< "$(find "$WLOGS" -name error.txt -type f 2>/dev/null || true)"
      if [ -n "$FIRST_FAIL" ] && [ -d "$WLOGS/$FIRST_FAIL" ]; then
        mkdir -p "$WLOG_DEST/$FIRST_FAIL" 2>/dev/null || true
        cp -f "$WLOGS/$FIRST_FAIL/"*.txt "$WLOG_DEST/$FIRST_FAIL/" 2>/dev/null || true
      fi
    fi

    echo "::group::failure localization -- first error lines"
    grep -nE "(^|[[:space:]])(ERROR:|error:|\*\*\* .*Error [0-9]+|make(\[[0-9]+\])?: \*\*\*)|unable to select packages|no such package|Image too big|not found|apk|Collected errors" \
      "$LOG" | head -40 || echo "(no ERROR lines matched)"
    echo "::endgroup::"

    local ROOTDIR PKG_OUT
    ROOTDIR="$(ls -d build_dir/target-*/root-* 2>/dev/null | head -1 || true)"
    PKG_OUT="$(ls -d bin/packages/*/* 2>/dev/null | head -1 || true)"
    if [ -z "$ROOTDIR" ] || [ ! -d "$ROOTDIR" ] || [ -z "$PKG_OUT" ]; then
      if [ "$FIRST_FAIL" = "target/linux" ]; then
        echo "::error::first failed subdir is target/linux (kernel); package stage never ran"
      else
        echo "::group::retry package/compile + package/install"
        make -j1 V=s package/compile package/install > "$LOGDIR/package-install.log" 2>&1 || true
        grep -nE -B2 -A20 "ERROR|error:|\*\*\* |unable to select|no such package|Collected errors|apk " \
          "$LOGDIR/package-install.log" | head -150 || true
        tail -60 "$LOGDIR/package-install.log" || true
        echo "::endgroup::"
      fi
    fi

    # DEVICE_PACKAGES <-> built .apk reconciliation
    echo "::group::DEVICE_PACKAGES <-> .apk check"
    local DEVPKGS p MISSING="" N=0
    DEVPKGS=$(awk -v p="DEVICE_${PROFILE}" '
      $0 == "Target-Profile: " p { f = 1; next }
      f && /^Target-Profile-Packages:/ { sub(/^Target-Profile-Packages:[ \t]*/, ""); print; exit }
    ' tmp/.targetinfo 2>/dev/null || true)
    if [ -z "$DEVPKGS" ]; then
      echo "no Target-Profile-Packages in tmp/.targetinfo"
    elif [ -z "$ROOTDIR" ] || [ ! -d "$ROOTDIR" ] || [ -z "$PKG_OUT" ]; then
      echo "::error::package stage produced no output; see package-install.log above"
    else
      for p in $DEVPKGS; do
        case "$p" in -*) continue ;; esac
        p=${p%%:*}
        N=$((N + 1))
        if ! ls bin/packages/*/*/"$p"-*.apk >/dev/null 2>&1 && \
           ! ls bin/targets/*/*/packages/"$p"-*.apk >/dev/null 2>&1; then
          MISSING="$MISSING $p"
        fi
      done
      if [ -n "$MISSING" ]; then
        echo "::error::DEVICE_PACKAGES (${N}) without built .apk:$MISSING"
      else
        echo "all ${N} DEVICE_PACKAGES produced .apk"
      fi
    fi
    echo "::endgroup::"

    echo "::error::build failed; see annotations / summary; full log artifact build-logs-${DEVICE_NAME:-$DEVICE_ID}-${GITHUB_RUN_ID}"
    exit 1
  fi

  bash "$GITHUB_WORKSPACE/scripts/wf-cache.sh" freeze "$ROOT" || true
  env_emit BUILD_STATUS success
  log "build success"
}

case "$MODE" in
  toolchain) build_toolchain ;;
  download)  build_download ;;
  firmware)  build_firmware ;;
  *)         die "unknown mode: $MODE (toolchain/download/firmware)" ;;
esac
