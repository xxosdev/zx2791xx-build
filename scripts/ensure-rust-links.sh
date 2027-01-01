#!/usr/bin/env bash
# ensure-rust-links.sh —— 编译前复核 / 补齐 $(CARGO) $(RUSTC) 入口
#   缓存命中时 tools/install 被跳过，新旧 Rust 布局的 host/bin 入口都可能缺失，编到 Rust 包才报 Error 127。
#   把 runner rustup 的 cargo/rustc/rustdoc 软链接到 staging_dir/host/bin 与 target-*/host/bin 并硬校验。
#   用法: bash ensure-rust-links.sh <openwrt_dir>

set -uo pipefail

OW="${1:-$PWD}"
cd "$OW" || { echo "::error::无法进入 $OW"; exit 1; }

# 1. 定位一个真实可用的 Rust sysroot（不放过 rustup 不在 PATH 的情况）
ROOT=""
RUSTUP=$(command -v rustup || true)
if [ -z "$RUSTUP" ]; then
  for c in "$HOME/.cargo/bin/rustup" /usr/bin/rustup /usr/local/bin/rustup; do
    [ -x "$c" ] && { RUSTUP="$c"; break; }
  done
fi
if [ -n "$RUSTUP" ]; then
  TC=$("$RUSTUP" show active-toolchain 2>/dev/null | awk '{print $1}')
  [ -n "$TC" ] || TC=stable
  ROOT=$("$RUSTUP" run "$TC" rustc --print sysroot 2>/dev/null || true)
fi
if [ -z "$ROOT" ]; then
  RC=$(command -v rustc || true)
  [ -n "$RC" ] && ROOT=$(cd -- "$(dirname -- "$RC")/.." && pwd 2>/dev/null || true)
fi

if [ -z "$ROOT" ] || [ ! -x "$ROOT/bin/rustc" ] || [ ! -x "$ROOT/bin/cargo" ]; then
  echo "::error::找不到可用的 rustc/cargo（rustup=${RUSTUP:-无}, sysroot=${ROOT:-无}），无法补齐 \$(CARGO) 入口"
  echo "       新布局由主仓预编译 Rust 机制接管，但缓存命中时 tools/install 被跳过；"
  echo "       请确认 runner 上 rustup 可用，或把 prebuilt_host 设为 false 走源码自举"
  exit 1
fi
echo "Rust sysroot: $ROOT"
echo "rustc: $("$ROOT/bin/rustc" --version 2>&1 | head -1)"

# 2. 两套可能路径都补齐（ln -sfn 会覆盖缓存里的悬空链接）
DIRS="$PWD/staging_dir/host/bin"
for d in "$PWD"/staging_dir/target-*; do
  [ -d "$d" ] && DIRS="$DIRS $d/host/bin"
done

for d in $DIRS; do
  mkdir -p "$d"
  for t in cargo rustc rustdoc; do
    [ -x "$ROOT/bin/$t" ] && ln -sfn "$ROOT/bin/$t" "$d/$t"
  done
  printf '  %s: ' "${d#$PWD/}"
  for t in cargo rustc rustdoc; do
    printf '%s→%s ' "$t" "$(readlink "$d/$t" 2>/dev/null || echo 缺失)"
  done
  printf '\n'
done

# 3. 硬校验：cargo/rustc 必须真的可执行，否则提前 2 秒失败
BAD=""
for d in $DIRS; do
  for t in cargo rustc; do
    [ -x "$d/$t" ] || BAD="$BAD ${d#$PWD/}/$t"
  done
done
if [ -n "$BAD" ]; then
  echo "::error::以下 Rust 入口仍不可执行:$BAD"
  exit 1
fi
# 4. 硬检查旧 include 残留：仍写着 feeds/packages/lang/rust/rust-package.mk 的 Makefile 会让 make
#    在解析阶段才报 No rule to make target
OLD_RUST_MK='$(TOPDIR)/feeds/packages/lang/rust/rust-package.mk'
INC_SCAN=""
# 本地包在 package/zwrt-custom（老名字 package/custom 也扫）
for d in "$PWD/package/zwrt-custom" "$PWD/package/custom" "$PWD/feeds"; do [ -d "$d" ] && INC_SCAN="$INC_SCAN $d"; done
if [ -n "$INC_SCAN" ]; then
  STALE=$(find -L $INC_SCAN -type f \( -name Makefile -o -name '*.mk' \) \
            -exec grep -lF "$OLD_RUST_MK" {} + 2>/dev/null | sort -u || true)
  if [ -n "$STALE" ]; then
    echo "::error::以下 Makefile 仍 include 旧 rust 路径（make 会报 No rule to make target）:"
    printf '%s\n' "$STALE" | sed "s|^$PWD/|  |"
    echo "       wf-plugins.sh 末尾的『Rust include 全树改写』应对所有 PROFILE 生效，检查它是否被条件块包住"
    exit 1
  fi
fi

echo "✅ Rust 入口复核通过：\$(CARGO) 两种可能路径均已覆盖，旧 include 无残留"

# 顺带把结论写进报告，随 build-logs artifact 上传
if [ -n "${GITHUB_WORKSPACE:-}" ] && [ -d "$GITHUB_WORKSPACE/build-logs" ]; then
  {
    echo "===== Rust 入口复核（编译前）====="
    echo "sysroot: $ROOT"
    echo "rustc: $("$ROOT/bin/rustc" --version 2>&1 | head -1)"
    echo "目录: $DIRS"
  } >> "$GITHUB_WORKSPACE/build-logs/rust-toolchain.txt" 2>/dev/null || true
fi

exit 0
