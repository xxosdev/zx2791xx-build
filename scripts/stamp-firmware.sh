#!/usr/bin/env bash
# stamp-firmware.sh —— 给 sysupgrade 主固件加构建时间戳，并同步 profiles.json / sha256sums
#   只改 *-squashfs-sysupgrade*.bin / *.itb，initramfs.itb 等其余文件保持原名；
#   时间戳 2026-12-26_101530（北京时间，无冒号/括号：GitHub Release 会把括号替换成 "."，
#   导致资产名与 profiles.json / sha256sums 里的文件名不一致）。
#   用法: bash scripts/stamp-firmware.sh <firmware_dir>；FW_TS 写 GITHUB_ENV

set -uo pipefail

FW="${1:-}"
[ -n "$FW" ] && [ -d "$FW" ] || { echo "::error::用法: $0 <firmware_dir>"; exit 1; }
cd "$FW" || exit 1

# 2026-12-26 10:15:30 (Asia/Shanghai) -> 2026-12-26_101530
NOW=$(date '+%Y-%m-%d %H:%M:%S')
DATE_PART=${NOW%% *}
TIME_PART=${NOW#* }
TS="${DATE_PART}_${TIME_PART//:/}"
echo "本次文件名时间戳: ${TS}"
[ -n "${GITHUB_ENV:-}" ] && echo "FW_TS=${TS}" >> "$GITHUB_ENV"

RENAMED=0
ALREADY=0
declare -a PAIRS=()

for f in *-squashfs-sysupgrade*.bin *-squashfs-sysupgrade*.itb; do
  [ -f "$f" ] || continue
  # 幂等护栏：已带时间戳的直接跳过，避免叠成 -TS-TS
  case "$f" in
    *-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9]*)
      ALREADY=$((ALREADY + 1)); continue ;;
  esac
  ext="${f##*.}"
  NEW="${f%.${ext}}-${TS}.${ext}"
  if [ -e "$NEW" ]; then
    echo "::warning::${NEW} 已存在，跳过改名"
    continue
  fi
  mv -f -- "$f" "$NEW"
  echo "  $f -> $NEW"
  PAIRS+=("$f" "$NEW")
  RENAMED=$((RENAMED + 1))
done

if [ "$RENAMED" -eq 0 ]; then
  if [ "$ALREADY" -gt 0 ]; then
    echo "文件名已带时间戳（${ALREADY} 个），跳过改名"
  else
    echo "::warning::目录里没有 *-squashfs-sysupgrade*.bin / .itb（可能该机型 IMAGES := 只出 initramfs），本次不改任何文件名"
    echo "目录内容: $(ls | tr '\n' ' ')"
  fi
  exit 0
fi

# profiles.json：递归把 old name 换成 new name 并更新 sha256，否则 owut / ASU 指向旧名 404
if [ -f profiles.json ]; then
  python3 - "${PAIRS[@]}" <<'PY' || echo "::warning::profiles.json 未更新，owut/ASU 可能取不到新固件"
import hashlib, json, sys

args = sys.argv[1:]
pairs = [(args[i], args[i + 1]) for i in range(0, len(args), 2)]
sha = {new: hashlib.sha256(open(new, 'rb').read()).hexdigest() for _, new in pairs}
rename = dict(pairs)

with open('profiles.json', encoding='utf-8') as fp:
    data = json.load(fp)


def walk(node):
    if isinstance(node, dict):
        if node.get('name') in rename:
            new = rename[node['name']]
            node['name'] = new
            if 'sha256' in node:
                node['sha256'] = sha[new]
        for v in node.values():
            walk(v)
    elif isinstance(node, list):
        for v in node:
            walk(v)


walk(data)
with open('profiles.json', 'w', encoding='utf-8') as fp:
    json.dump(data, fp, ensure_ascii=False, indent=2)
PY
fi

# 校验和最后再算：profiles.json 刚改过，先算会自相矛盾
rm -f sha256sums
sha256sum * > sha256sums 2>/dev/null || true

echo "✅ 已给 ${RENAMED} 个 sysupgrade 固件加时间戳 ${TS}，并同步 profiles.json / sha256sums"
# 给 workflow 的 Summary 留一行（GITHUB_ENV 只对后续步骤生效，这里直接写 summary）
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  echo "文件名时间戳（仅 sysupgrade 主固件）：\`${TS}\`" >> "$GITHUB_STEP_SUMMARY"
fi
exit 0
