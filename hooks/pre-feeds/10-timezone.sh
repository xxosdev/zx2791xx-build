#!/usr/bin/env bash
# Set the default timezone (CST-8 / Asia/Shanghai) in base-files config_generate.
# The runtime uci-defaults script (files/common/etc/uci-defaults/99-timezone-cn)
# covers upgrades; this makes the first-boot generated config match.
set -euo pipefail

ROOT="${WRT_DIR:?}"
CFG="$ROOT/package/base-files/files/bin/config_generate"
[ -f "$CFG" ] || { echo "::warning::config_generate not found: $CFG"; exit 0; }

# Cover both uci batch forms used by different base-files revisions.
sed -i \
  -e "s/option timezone .*/option timezone 'CST-8'/" \
  -e "s/option zonename .*/option zonename 'Asia\/Shanghai'/" \
  -e "s/set system\.@system\[-1\]\.timezone='GMT0'/set system.@system[-1].timezone='CST-8'/" \
  -e "s/set system\.@system\[-1\]\.zonename='UTC'/set system.@system[-1].zonename='Asia\/Shanghai'/" \
  -e "s/set system@system\[-1\]\.timezone='GMT0'/set system.@system[-1].timezone='CST-8'/" \
  "$CFG"

if grep -q "CST-8" "$CFG"; then
  echo "config_generate default timezone -> CST-8 / Asia/Shanghai"
else
  echo "::warning::timezone line not matched in config_generate; runtime uci-defaults still applies"
fi
