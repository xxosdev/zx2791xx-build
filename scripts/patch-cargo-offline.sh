#!/usr/bin/env bash
# patch-cargo-offline.sh —— 摘掉 rust 包 Makefile 里的 --frozen / --offline（保留 --locked）
#   dl/cargo 缓存只增不减，上游加新依赖时会报 "attempting to make an HTTP request, but --frozen was specified"。
#   ⚠ 必须同时扫 include/（新布局核心仓的 rust-package.mk 自带 --offline）。
#   用法: bash patch-cargo-offline.sh <openwrt_dir>

set -u

OW="${1:-$PWD}"
cd "$OW" || { echo "::error::无法进入 $OW"; exit 1; }

# 只看构建脚本本身：build_dir / staging_dir 里是解压出来的副本，改了没用
SCAN_DIRS="package feeds include"
LIST=$(grep -rlE -- '--frozen|--offline' \
         --include=Makefile --include='*.mk' \
         $SCAN_DIRS 2>/dev/null \
       | grep -v -e '/build_dir/' -e '/staging_dir/' || true)

if [ -z "$LIST" ]; then
  echo "树里没有 Makefile 使用 --frozen / --offline，跳过"
  exit 0
fi

echo "===== 以下文件包含离线参数 ====="
printf '%s\n' "$LIST" | sed 's/^/  /'

CHANGED=0
while IFS= read -r f; do
  [ -n "$f" ] || continue
  [ -f "$f" ] || continue
  # 只有真的改了才计数：sed 后比对一下
  BEFORE=$(md5sum "$f" | cut -d' ' -f1)
  sed -i 's/--frozen//g; s/--offline//g' "$f"
  AFTER=$(md5sum "$f" | cut -d' ' -f1)
  if [ "$BEFORE" != "$AFTER" ]; then
    CHANGED=$((CHANGED + 1))
    echo "已放宽: $f"
    # 把改完的那几行打出来，方便核对没把别的参数一起吃掉
    grep -nE 'cargo (install|build|fetch)' "$f" | head -3 | sed 's/^/    /'
  fi
done <<< "$LIST"

echo "共处理 $CHANGED 个文件（--locked 保留，仅去掉禁止联网的部分）"

LEFT=$(grep -rlE -- '--frozen|--offline' \
         --include=Makefile --include='*.mk' \
         $SCAN_DIRS 2>/dev/null \
       | grep -v -e '/build_dir/' -e '/staging_dir/' || true)
if [ -n "$LEFT" ]; then
  echo "::warning::仍有文件包含离线参数（可能是跨行拼接，需人工确认）："
  printf '%s\n' "$LEFT" | sed 's/^/  /'
fi

exit 0
