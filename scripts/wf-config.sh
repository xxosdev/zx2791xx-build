#!/usr/bin/env bash
# Assemble .config and validate it after defconfig.
#
#   wf-config.sh assemble <root>   build the seed .config (before defconfig)
#   wf-config.sh apply    <root>   defconfig + fix-info + validation + snapshot
#
# Seed .config layout:
#   3-line minimal target/subtarget/device selection
#   + configs/common.config
#   + group diffconfig (COMMON_CONFIG from devices/<id>.conf, or EXTRA_CONFIG)
#   + configs/devices/<id>.config (optional)
#   + configs/optional-packages.config (unless package_config=none)
#   + theme selection + optional_packages overrides
#   + WIFI_FORCE symbols from the group diffconfig
#   + extra_packages + ccache
set -euo pipefail
source "$(dirname "$0")/lib.sh"

CMD="${1:?usage: wf-config.sh <assemble|apply> <root>}"
ROOT="${2:-${WRT_DIR:?}}"
META="$GITHUB_WORKSPACE/devices/${DEVICE_ID}.conf"
[ -f "$META" ] || die "device metadata not found: $META"
# shellcheck disable=SC1090
source "$META"
: "${PROFILE:?}" "${TARGET:?}" "${WIFI_GROUP:?}" "${WIFI_STACK:?}"
SUBTARGET="${SUBTARGET:?SUBTARGET must be resolved before configuring}"
COMMON_DEV_CFG="${COMMON_CONFIG:-}"

set_sym() {
  local sym="$1" val="$2"
  sed -i -E '/^#? ?'"${sym}"'([[:space:]]|=|$)/d' .config
  if [ "$val" = 'y' ]; then
    echo "${sym}=y" >> .config
  else
    echo "# ${sym} is not set" >> .config
  fi
}

assemble() {
  cd "$ROOT"
  rm -f .config

  # 3-line minimal config: target + subtarget + device profile.
  cat > .config <<EOF
CONFIG_TARGET_zte=y
CONFIG_TARGET_zte_${SUBTARGET}=y
CONFIG_TARGET_zte_${SUBTARGET}_DEVICE_${PROFILE}=y
EOF
  log "minimal .config: zte / ${SUBTARGET} / DEVICE_${PROFILE}"

  # common
  [ -f "$GITHUB_WORKSPACE/configs/common.config" ] || die "missing configs/common.config"
  cat "$GITHUB_WORKSPACE/configs/common.config" >> .config

  # group config: explicit extra_config wins, then auto group config.
  local cfg=""
  if [ -n "${EXTRA_CONFIG:-}" ]; then
    cfg="$EXTRA_CONFIG"
  elif [ "${AUTO_EXTRA_CONFIG:-auto}" != "off" ]; then
    cfg="$COMMON_DEV_CFG"
  fi
  if [ -n "$cfg" ]; then
    [ -f "$GITHUB_WORKSPACE/$cfg" ] || die "extra config not found: $cfg"
    cat "$GITHUB_WORKSPACE/$cfg" >> .config
    log "appended config: $cfg"
  else
    log "no group/extra config appended"
  fi

  # per-device config
  if [ -f "$GITHUB_WORKSPACE/configs/devices/${DEVICE_ID}.config" ]; then
    cat "$GITHUB_WORKSPACE/configs/devices/${DEVICE_ID}.config" >> .config
    log "appended config: configs/devices/${DEVICE_ID}.config"
  fi

  # optional packages diffconfig
  local pkg_cfg="${PACKAGE_CONFIG:-configs/optional-packages.config}"
  if [ "$pkg_cfg" != "none" ]; then
    [ -f "$GITHUB_WORKSPACE/$pkg_cfg" ] || die "package_config not found: $pkg_cfg"
    cat "$GITHUB_WORKSPACE/$pkg_cfg" >> .config
    log "appended optional packages: $pkg_cfg"
  else
    log "package_config=none, skipping optional packages"
  fi
  env_emit PACKAGE_CONFIG_FILE "$pkg_cfg"

  # theme switch
  local theme="${THEME:-argon}"
  case "$theme" in
    argon|design|aerowrt|bootstrap|none) ;;
    *) warn "unknown theme=$theme, using argon"; theme=argon ;;
  esac
  local t
  for t in argon design aerowrt; do
    if [ "$theme" = "$t" ]; then
      set_sym "CONFIG_PACKAGE_luci-theme-${t}" y
    else
      set_sym "CONFIG_PACKAGE_luci-theme-${t}" n
    fi
  done
  [ "$theme" = "bootstrap" ] && set_sym CONFIG_PACKAGE_luci-theme-bootstrap y
  env_emit THEME "$theme"
  log "theme: $theme"

  # optional_packages overrides with whitelist
  local opt_list="$GITHUB_WORKSPACE/configs/optional-packages.txt"
  [ -f "$opt_list" ] || die "missing configs/optional-packages.txt"
  declare -A ALLOW=()
  local line name
  while IFS= read -r line; do
    line="${line%%#*}"
    name="$(printf '%s' "$line" | tr -d '[:space:]')"
    [ -n "$name" ] && ALLOW["$name"]=1
  done < "$opt_list"
  if [ -d "$GITHUB_WORKSPACE/packages" ]; then
    local d p
    for d in "$GITHUB_WORKSPACE"/packages/*/; do
      [ -f "${d}Makefile" ] || continue
      p="$(basename "$d")"
      ALLOW["$p"]=1
    done
  fi
  if [ -n "${OPTIONAL_PACKAGES:-}" ]; then
    local on=0 off=0 item val sym
    local req
    req="$(printf '%s' "$OPTIONAL_PACKAGES" | tr ',;[:space:]' '\n' | sed '/^$/d')"
    while IFS= read -r item; do
      [ -n "$item" ] || continue
      val=y
      case "$item" in
        -*) item="${item#-}"; val=n ;;
        +*) item="${item#+}" ;;
      esac
      case "$item" in
        *=[yY]) item="${item%=*}"; val=y ;;
        *=[nN]) item="${item%=*}"; val=n ;;
      esac
      if [ -z "${ALLOW[$item]:-}" ]; then
        die "unknown optional package '$item' (see configs/optional-packages.txt)"
      fi
      if [[ "$item" == CONFIG_* ]]; then sym="$item"; else sym="CONFIG_PACKAGE_${item}"; fi
      set_sym "$sym" "$val"
      [ "$val" = "y" ] && on=$((on + 1)) || off=$((off + 1))
      log "optional ${val}: ${sym}"
    done <<< "$req"
    log "optional_packages: $on on / $off off"
  fi

  # WIFI_FORCE block from the group config for wifi6/wifi7 profiles
  if [ "$WIFI_GROUP" = "wifi6" ] || [ "$WIFI_GROUP" = "wifi7" ]; then
    local force_cfg
    case "${WIFI_GROUP}/${WIFI_STACK}" in
      wifi6/mt76)         force_cfg="configs/groups/wifi6.config" ;;
      wifi7/ath12k)       force_cfg="configs/groups/wifi7-ath12k.config" ;;
      wifi7/mt7996e)      force_cfg="configs/groups/wifi7-mt7996.config" ;;
      *)                  force_cfg="$COMMON_DEV_CFG" ;;
    esac
    [ -f "$GITHUB_WORKSPACE/$force_cfg" ] || die "missing group config for WIFI_FORCE: $force_cfg"
    local sym total=0 added=0
    while IFS= read -r sym; do
      [ -n "$sym" ] || continue
      total=$((total + 1))
      if ! grep -qE "^${sym}=y([[:space:]]|$)" .config; then
        set_sym "$sym" y
        added=$((added + 1))
      fi
    done < <(awk '/^# WIFI_FORCE_BEGIN/{f=1;next} /^# WIFI_FORCE_END/{f=0} f && /^CONFIG_[A-Za-z0-9_-]+=/{split($1,a,"="); print a[1]}' \
             "$GITHUB_WORKSPACE/$force_cfg")
    [ "$total" -gt 0 ] || die "WIFI_FORCE block is empty in $force_cfg"
    log "${WIFI_GROUP}/${WIFI_STACK}: WIFI_FORCE symbols ${total} (added ${added})"
  fi

  # extra packages (one-off input)
  if [ -n "${EXTRA_PACKAGES:-}" ]; then
    local p sym val
    for p in $EXTRA_PACKAGES; do
      val=y
      case "$p" in
        -*) p="${p#-}"; val=n ;;
        +*) p="${p#+}" ;;
      esac
      if [[ "$p" == CONFIG_* ]]; then sym="$p"; else sym="CONFIG_PACKAGE_${p}"; fi
      set_sym "$sym" "$val"
      log "extra package ${val}: ${sym}"
    done
  fi

  # ccache
  if is_true "${USE_CCACHE:-false}"; then
    set_sym CONFIG_CCACHE y
  else
    sed -i '/^CONFIG_CCACHE=/d; /^# CONFIG_CCACHE is not set$/d' .config
  fi

  log "seed .config ready ($(wc -l < .config) lines)"
}

apply() {
  cd "$ROOT"
  [ -f .config ] || die "missing .config; run wf-config.sh assemble first"

  local out="$GITHUB_WORKSPACE/out"
  mkdir -p "$out"
  DEFCONFIG_LOG="$out/defconfig.log" bash "$GITHUB_WORKSPACE/scripts/defconfig.sh" "$ROOT"
  bash "$GITHUB_WORKSPACE/scripts/wf-cache.sh" fix-info "$ROOT"

  # Device KEY_PACKAGES are read by validate-config.sh from the environment.
  export KEY_PACKAGES="${KEY_PACKAGES:-}"
  bash "$GITHUB_WORKSPACE/scripts/validate-config.sh" \
    "$ROOT" "$PROFILE" "${CHIP:-auto}" "$WIFI_GROUP" "${THEME:-argon}" "$WIFI_STACK" "${PACKAGE_CONFIG:-configs/optional-packages.config}"

  # Verify extra_packages survived defconfig.
  if [ -n "${EXTRA_PACKAGES:-}" ]; then
    local p sym
    for p in $EXTRA_PACKAGES; do
      case "$p" in
        -*)
          p="${p#-}"
          if [[ "$p" == CONFIG_* ]]; then sym="$p"; else sym="CONFIG_PACKAGE_${p}"; fi
          grep -qx "# ${sym} is not set" .config || die "failed to disable ${sym}"
          ;;
        *)
          p="${p#+}"
          if [[ "$p" == CONFIG_* ]]; then sym="$p"; else sym="CONFIG_PACKAGE_${p}"; fi
          grep -qx "${sym}=y" .config || die "failed to enable ${sym}"
          ;;
      esac
    done
    log "extra_packages verified"
  fi

  cp -f .config "$out/Config-${DEVICE_ID}.txt"
  [ -f tmp/.targetinfo ] && cp -f tmp/.targetinfo "$out/targetinfo.txt"
  [ -f tmp/.packageinfo ] && cp -f tmp/.packageinfo "$out/packageinfo.txt"

  log "config OK: ${DEVICE_ID} / ${PROFILE} / ${SUBTARGET}"
  grep -E '^CONFIG_TARGET_(BOARD|SUBTARGET|.*DEVICE_)' .config | head -10 || true
}

case "$CMD" in
  assemble) assemble ;;
  apply)    apply ;;
  *)        die "unknown command: $CMD (assemble/apply)" ;;
esac
