#!/usr/bin/env bash
# Post-defconfig validation.
#   Hard failures (exit 1): profile symbol / .targetinfo missing, MUST key
#   packages dropped, DEVICE_PACKAGES closure broken.
#   Everything else (wifi group, theme, optional packages) is a warning.
#
# Usage: validate-config.sh <ow> <profile> <chip> <wifi_group> <theme> <wifi_stack> [package_config]
set -uo pipefail

OW="${1:-$PWD}"
PROFILE="${2:-}"
CHIP="${3:-auto}"
WIFI_GROUP="${4:-}"
THEME="${5:-argon}"
WIFI_STACK="${6:-}"
PACKAGE_CONFIG_FILE="${7:-${PACKAGE_CONFIG:-}}"

cd "$OW" || { echo "::error::cannot enter $OW"; exit 1; }

has_sym() { grep -qE "^${1}=${2}([[:space:]]|$)" .config; }
has_pkg() { has_sym "CONFIG_PACKAGE_${1}" "$2"; }

FAIL=0

if [ -z "$PROFILE" ]; then
  echo "::error::missing profile argument"; exit 1
fi
if [ ! -f .config ]; then
  echo "::error::missing .config -- defconfig did not run"; exit 1
fi

CFG_SUBTARGET="$(sed -n 's/^CONFIG_TARGET_SUBTARGET="\(.*\)"$/\1/p' .config 2>/dev/null | head -1)"
SUBTARGET="${CFG_SUBTARGET:-${SUBTARGET:-zx279133}}"
echo "subtarget=${SUBTARGET} (chip=${CHIP})"

# 1) profile symbol + .targetinfo
echo "===== profile check ====="
if ! has_sym "CONFIG_TARGET_zte_${SUBTARGET}_DEVICE_${PROFILE}" y; then
  echo "::error::profile symbol dropped by defconfig: ${PROFILE} (subtarget ${SUBTARGET})"
  grep -E "^CONFIG_TARGET_zte_${SUBTARGET}_DEVICE_" .config | head -10 || true
  exit 1
fi
if ! has_sym 'CONFIG_TARGET_zte' y || ! has_sym "CONFIG_TARGET_zte_${SUBTARGET}" y; then
  echo "::error::target is not zte/${SUBTARGET}"
  exit 1
fi

TI=tmp/.targetinfo
if [ ! -f "$TI" ]; then
  echo "::error::missing $TI -- defconfig did not complete"; exit 1
fi
if ! grep -qx "Target-Profile: DEVICE_${PROFILE}" "$TI"; then
  echo "::error::$TI has no DEVICE_${PROFILE} -- wrong profile name or branch"
  echo "--- available Target-Profile (first 30) ---"
  grep '^Target-Profile: ' "$TI" | head -30 || true
  exit 1
fi
echo "profile symbol and .targetinfo OK: ${PROFILE} (chip=${CHIP})"

# 2) key packages
echo "===== key package check ====="
if [ -f package/kernel/nnp/Makefile ]; then
  echo "detected NNP microcode stack (package/kernel/nnp)"
  MUST="kmod-nnp zte-core zx-sec-ctl"
  SHOULD="kmod-npu-tun kmod-nf-flow kmod-nft-offload kmod-tls libopenssl-devcrypto autocore luci-app-cpufreq"
else
  MUST="kmod-zte-npu kmod-zte-fnoffload zte-core zx-sec-ctl kmod-npu-tun kmod-nf-flow kmod-nft-offload"
  SHOULD="kmod-tls libopenssl-devcrypto autocore luci-app-cpufreq"
fi
# Common key packages from configs/key-packages.conf + device KEY_PACKAGES.
if [ -f "$GITHUB_WORKSPACE/configs/key-packages.conf" ]; then
  # shellcheck disable=SC1090
  source "$GITHUB_WORKSPACE/configs/key-packages.conf"
fi
for p in ${COMMON_KEY_PACKAGES:-} ${KEY_PACKAGES:-}; do
  case " $MUST " in *" $p "*) ;; *) MUST="$MUST $p" ;; esac
done

MISSING=""
for p in $MUST; do
  if ! has_pkg "$p" y; then
    MISSING="$MISSING $p"
    echo "::error::key package not enabled: ${p}"
    echo "  1) packageinfo entries: $(grep -c "^Package: ${p}\$" tmp/.packageinfo 2>/dev/null || echo 0)"
    echo "  2) .config line: $(grep -E "^(# )?CONFIG_PACKAGE_${p}[= ]" .config 2>/dev/null | head -1 || echo none)"
  fi
done
if [ -n "$MISSING" ]; then
  echo "::error::missing key packages:$MISSING -- usually feeds not installed or stale tmp/"
  FAIL=1
else
  echo "key packages OK (${MUST// /, })"
fi
for p in $SHOULD; do
  has_pkg "$p" y || echo "::warning::${p} not enabled (optional; UI/tuning features may be missing)"
done

# 3) DEVICE_PACKAGES closure (handles -pkg / pkg:variant / ~pkg)
echo "===== DEVICE_PACKAGES closure ====="
DEVPKGS=$(awk -v p="DEVICE_${PROFILE}" '
  $0 == "Target-Profile: " p { f = 1; next }
  f && /^Target-Profile:/ { f = 0 }
  f && /^Target-Profile-Packages:/ { sub(/^Target-Profile-Packages:[ \t]*/, ""); print; exit }
' "$TI")

if [ -z "$DEVPKGS" ]; then
  echo "::warning::no Target-Profile-Packages for DEVICE_${PROFILE} in $TI"
else
  REMOVED=" "
  for p in $DEVPKGS; do
    case "$p" in
      -*) rp="${p#-}"; rp="${rp%%:*}"; REMOVED="$REMOVED $rp " ;;
    esac
  done

  MISS_DEV=""; MOD_ONLY=""; SKIP_REMOVED=""; SKIP_DISABLED=""; CHK=0
  for p in $DEVPKGS; do
    case "$p" in -*) continue ;; esac
    p=${p%%:*}
    case "$p" in "~"*) p="${p#\~}" ;; esac
    if grep -qE "^# CONFIG_PACKAGE_${p} is not set" .config; then
      SKIP_DISABLED="$SKIP_DISABLED $p"
      continue
    fi
    case "$REMOVED" in
      *" $p "*) SKIP_REMOVED="$SKIP_REMOVED $p"; continue ;;
    esac
    CHK=$(( CHK + 1 ))
    if has_pkg "$p" y; then
      continue
    elif has_pkg "$p" m; then
      MOD_ONLY="$MOD_ONLY $p"
    else
      MISS_DEV="$MISS_DEV $p"
    fi
  done

  [ -n "$SKIP_REMOVED" ] && echo "removed by -pkg (skipped):$SKIP_REMOVED"
  [ -n "$SKIP_DISABLED" ] && echo "explicitly disabled (is not set), skipped:$SKIP_DISABLED"
  [ -n "$MOD_ONLY" ] && echo "::warning::built as =m (not installed by default):$MOD_ONLY"
  if [ -n "$MISS_DEV" ]; then
    echo "::error::DEVICE_PACKAGES not selected for ${PROFILE}:$MISS_DEV"
    for p in $MISS_DEV; do
      echo "  ${p}: packageinfo $(grep -c "^Package: ${p}\$" tmp/.packageinfo 2>/dev/null || true) / config symbol $(grep -c "^config PACKAGE_${p}\$" tmp/.config-package.in 2>/dev/null || true)"
    done
    echo "::error::fix: rm -rf tmp/ and rerun defconfig, or add the package via optional_packages"
    FAIL=1
  else
    echo "DEVICE_PACKAGES closure OK (${CHK} entries)"
  fi
fi

# 4) wifi group consistency (warnings only)
if [ -n "$WIFI_GROUP" ]; then
  echo "===== wifi group consistency (${WIFI_GROUP} / stack=${WIFI_STACK:-unknown}) ====="
  MT76="kmod-mt7915e kmod-mt7916-firmware"
  ATH12K="kmod-ath12k ath12k-firmware-qcn9274"
  MT7996="kmod-mt7996e kmod-mt7990-firmware"
  COMMON_WIFI="wpad-openssl zte-wlan-caldata kmod-mac80211 kmod-cfg80211 iw iwinfo"

  count_hit() { local n=0 q; for q in $1; do has_pkg "$q" y && n=$((n + 1)); done; echo "$n"; }
  list_hit()  { local out="" q; for q in $1; do has_pkg "$q" y && out="$out $q"; done; echo "$out"; }
  cross_check() {
    local n; n="$(count_hit "$1")"
    if [ "$n" -gt 0 ]; then
      echo "::warning::${WIFI_GROUP} config contains ${2} stack symbols (${n})"
    else
      echo "${WIFI_GROUP}: no ${2} symbols mixed in"
    fi
  }
  core_check() {
    local n; n="$(count_hit "$1")"
    if [ "$n" -eq 0 ]; then
      echo "::warning::no ${2} core driver symbols after defconfig"
    else
      echo "${WIFI_GROUP}: ${2} stack present (${n} core symbols)"
    fi
  }

  case "$WIFI_GROUP" in
    nowifi)
      HIT="$(list_hit "$MT76 $ATH12K $MT7996 $COMMON_WIFI")"
      if [ -n "$HIT" ]; then
        echo "::warning::nowifi profile contains wireless packages:$HIT"
      else
        echo "nowifi: no wireless packages"
      fi
      ;;
    wifi6)
      cross_check "$ATH12K $MT7996" "ath12k/mt7996e"
      core_check "kmod-mt7915e wpad-openssl" "mt76"
      ;;
    wifi7)
      cross_check "$MT76" "mt76"
      if [ "$WIFI_STACK" = "mt7996e" ]; then
        core_check "kmod-mt7996e wpad-openssl" "mt7996e"
      else
        core_check "kmod-ath12k wpad-openssl" "ath12k"
      fi
      ;;
    *)
      echo "::warning::unknown wifi group '$WIFI_GROUP', skipping"
      ;;
  esac
fi

# 5) theme consistency
echo "===== theme check (${THEME}) ====="
case "$THEME" in
  argon|design|aerowrt|bootstrap|none) ;;
  *) echo "::warning::unknown theme='${THEME}', validating as argon"; THEME=argon ;;
esac
for t in argon design aerowrt; do
  want=n
  [ "$THEME" = "$t" ] && want=y
  if [ "$want" = 'y' ]; then
    if has_pkg "luci-theme-${t}" y; then echo "luci-theme-${t}=y selected"
    else echo "::warning::theme=${t} but luci-theme-${t} is not enabled"; fi
  else
    if has_pkg "luci-theme-${t}" y; then
      echo "::warning::luci-theme-${t} is still =y (expected off); pulled back by upstream select"
    else
      echo "luci-theme-${t} disabled"
    fi
  fi
done
if [ "$THEME" = 'bootstrap' ] && ! has_pkg luci-theme-bootstrap y; then
  echo "::warning::theme=bootstrap but luci-theme-bootstrap is not enabled"
fi

# 6) optional packages recheck: name every =y symbol dropped by defconfig
if [ -n "$PACKAGE_CONFIG_FILE" ] && [ "$PACKAGE_CONFIG_FILE" != 'none' ]; then
  PCFG="${GITHUB_WORKSPACE:-}/$PACKAGE_CONFIG_FILE"
  [ -f "$PCFG" ] || PCFG="$PACKAGE_CONFIG_FILE"
  if [ -f "$PCFG" ]; then
    echo "===== optional packages recheck (${PACKAGE_CONFIG_FILE}) ====="
    HIT=0; MISS=0
    while IFS= read -r sym; do
      [ -n "$sym" ] || continue
      if has_sym "$sym" y; then
        HIT=$((HIT + 1))
      else
        echo "::warning::${PACKAGE_CONFIG_FILE}: ${sym}=y dropped by defconfig (missing package/dep or not applicable)"
        MISS=$((MISS + 1))
      fi
    done < <(grep -E '^CONFIG_[A-Za-z0-9_-]+=y' "$PCFG" | sed -E 's/=y.*//')
    echo "optional packages: ${HIT} enabled, ${MISS} dropped"
  else
    echo "::warning::optional package config not found: $PCFG"
  fi
fi

echo "CONFIG_TARGET_BOARD=$(grep '^CONFIG_TARGET_BOARD=' .config | cut -d'"' -f2)"
echo "CONFIG_TARGET_SUBTARGET=$(grep '^CONFIG_TARGET_SUBTARGET=' .config | cut -d'"' -f2)"

if [ "$FAIL" -ne 0 ]; then
  echo "::error::config validation failed, aborting before the long build"
  exit 1
fi
echo "config validation OK"
exit 0
