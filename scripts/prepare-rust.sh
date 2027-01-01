#!/usr/bin/env bash
# prepare-rust.sh —— 用 runner 的 rustup 替代 rustc 源码自举（省 30~60 分钟）
#   target triple 必须向 feed 的 rust-values.mk 要，不能自己拼；★ 全部软失败，失败退回源码自举。
#   用法: bash prepare-rust.sh <openwrt_dir>

set -uo pipefail

OW="${1:-$PWD}"
cd "$OW" || { echo "::error::无法进入 $OW"; exit 1; }

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPORT_DIR="${GITHUB_WORKSPACE:-$OW}/build-reports"
mkdir -p "$REPORT_DIR"
REPORT="$REPORT_DIR/rust-toolchain.txt"

log() { echo "$1" | tee -a "$REPORT"; }
warn() { echo "::warning::$1"; echo "跳过: $1" >> "$REPORT"; }

# 退回源码自举必须真的清掉 .rust_installed 戳，否则 package/compile 认为 rust 已就绪，
# 拿着缺目标 std 的旧 rustc 去编 Rust 包 → error[E0463]: can't find crate for `std`。
clear_rust_stamps() {
  # 新布局（tools/rust）用 .rust_files / .rust_dirs 记录预编译组件清单，清戳会让 world 重做
  # Host/Install 并触发组件下载；此处清戳只对旧布局有意义，新布局不清。
  [ "${RUST_NEW_LAYOUT:-0}" = "1" ] && return 0
  for d in "$PWD"/staging_dir/host/stamp "$PWD"/staging_dir/hostpkg/stamp; do
    [ -d "$d" ] && rm -f "$d"/.rust_* 2>/dev/null
  done
  return 0
}
# 报告落到 build-logs（成功 / 退回都写），失败时随 artifact 上传
save_report() {
  local d="${GITHUB_WORKSPACE:-$PWD}/build-logs"
  mkdir -p "$d" 2>/dev/null && cp -f "$REPORT" "$d/rust-toolchain.txt" 2>/dev/null
  return 0
}
# ⚠ bail 是软失败（exit 0），所以必须在 bail 之前就补好 cargo/rustc 入口：
#   否则 make 展开 $(CARGO) 报 Error 127。
bail() {
  warn "$1"
  clear_rust_stamps
  [ "${RUST_NEW_LAYOUT:-0}" = "1" ] && bash "$SCRIPT_DIR/ensure-rust-links.sh" "$PWD" || true
  save_report
  exit 0
}

: > "$REPORT"
log "===== Rust 预编译工具链 ====="

# 0. 前置检查 —— 新布局（immortalwrt 主仓自带 tools/rust 与 include/rust-*.mk）不再注入 ci-prebuilt.mk，
# ⚠ 但仍要装目标 std、补 staging_dir 的 cargo/rustc 软链接（缓存命中时 tools/install 被跳过）。
RUST_NEW_LAYOUT=0
RUST_VALUES_MK="feeds/packages/lang/rust/rust-values.mk"
if [ -f "$PWD/include/rust-package.mk" ] && [ -d "$PWD/tools/rust" ]; then
  RUST_NEW_LAYOUT=1
  RUST_VALUES_MK="include/rust-values.mk"
  log "Rust: 新布局（include/rust-package.mk + tools/rust）—— 仍由 CI 补齐 cargo/rustc 与目标 std，但不注入 ci-prebuilt.mk"
fi

RUST_FEED="$PWD/feeds/packages/lang/rust"
if [ "$RUST_NEW_LAYOUT" != "1" ]; then
  if [ ! -f "$RUST_FEED/Makefile" ]; then
    warn "Rust: 树里没有 feeds/packages/lang/rust，跳过"
    exit 0
  fi
  if [ ! -f "$RUST_FEED/rust-values.mk" ]; then
    bail "Rust: 缺 rust-values.mk（拿不到 RUSTC_TARGET_ARCH），退回源码自举"
  fi
fi

# 1. 向 feed 要 target triple（必须带 BOARD/SUBTARGET：ARCH 来自 target.mk，不在 .config；
#    拿不到就直接读 target.mk 的 ARCH 兜底）。
BOARD=""
for b in $(sed -n 's/^CONFIG_TARGET_\([a-zA-Z0-9_]*\)=y$/\1/p' .config 2>/dev/null); do
  [ -f "target/linux/$b/Makefile" ] && { BOARD="$b"; break; }
done

SUBTARGET=""
if [ -n "$BOARD" ]; then
  SUBTARGET=$(sed -n 's/^CONFIG_TARGET_SUBTARGET="\(.*\)"$/\1/p' .config 2>/dev/null | head -1)
  if [ -z "$SUBTARGET" ]; then
    for s in $(sed -n "s/^CONFIG_TARGET_${BOARD}_\([a-zA-Z0-9_]*\)=y$/\1/p" .config 2>/dev/null); do
      [ -f "target/linux/$BOARD/$s/target.mk" ] && { SUBTARGET="$s"; break; }
    done
  fi
fi

# 本步骤在 defconfig 之前，种子 .config 通常没有 CONFIG_USE_MUSL；默认按 gnu 装会与 musl 实际不符 → E0463。
LIBC=musl
grep -q '^CONFIG_USE_GLIBC=y' .config 2>/dev/null && LIBC=gnu
grep -q '^CONFIG_USE_UCLIBC=y' .config 2>/dev/null && LIBC=uclibc
grep -q '^CONFIG_USE_MUSL=y' .config 2>/dev/null && LIBC=musl
# 缓存恢复出来的 target-* 目录名是 OpenWrt 上一轮实际用的 libc，优先级最高
for d in "$PWD"/staging_dir/target-* "$PWD"/build_dir/target-*; do
  case "$d" in
    *_musl)        LIBC=musl ;;
    *_glibc|*_gnu) LIBC=gnu ;;
    *_uclibc)      LIBC=uclibc ;;
  esac
done
log "libc 判定: $LIBC"

RUST_TARGET=""
if [ -n "$BOARD" ]; then
  RUST_TARGET=$(make --no-print-directory -s -f - \
    TOPDIR="$PWD" BOARD="$BOARD" SUBTARGET="$SUBTARGET" \
    RUST_VALUES_MK="$RUST_VALUES_MK" ci-rust-target 2>/dev/null <<'MAKE'
include $(TOPDIR)/rules.mk
include $(INCLUDE_DIR)/target.mk
include $(TOPDIR)/$(RUST_VALUES_MK)
.PHONY: ci-rust-target
ci-rust-target:
	@printf '%s\n' '$(RUSTC_TARGET_ARCH)'
MAKE
)
  RUST_TARGET=$(printf '%s' "$RUST_TARGET" | tr -d '\r' | head -1)
fi
RUST_TARGET_RAW="$RUST_TARGET"

# 部分树 TARGET_SUFFIX 为空，结果停在 <arch>-unknown-linux，需补上 libc 段
case "$RUST_TARGET" in
  *-linux) RUST_TARGET="${RUST_TARGET}-${LIBC}" ;;
esac

if ! printf '%s' "$RUST_TARGET" | grep -qE '^[a-z0-9_]+-[a-z0-9_]+-linux-[a-z]+$'; then
  ARCH_SRC="target/linux/$BOARD/$SUBTARGET/target.mk"
  [ -f "$ARCH_SRC" ] || ARCH_SRC="target/linux/$BOARD/Makefile"
  A=$(sed -n 's/^ARCH[[:space:]]*:*=[[:space:]]*\([a-zA-Z0-9_]*\).*/\1/p' "$ARCH_SRC" 2>/dev/null | tail -1)
  case "$A" in
    "")      RUST_TARGET="" ;;
    riscv64) RUST_TARGET="riscv64gc-unknown-linux-${LIBC}" ;;
    i386)    RUST_TARGET="i586-unknown-linux-${LIBC}" ;;
    *)       RUST_TARGET="${A}-unknown-linux-${LIBC}" ;;
  esac
  [ -n "$RUST_TARGET" ] && log "Rust: make 没给出 triple，按 $ARCH_SRC 的 ARCH 推导: $RUST_TARGET"
fi

if [ -z "$RUST_TARGET" ]; then
  bail "Rust: 拿不到 target triple（BOARD='$BOARD' SUBTARGET='$SUBTARGET'），退回源码自举"
fi
log "Rust target: $RUST_TARGET（make 原始值: ${RUST_TARGET_RAW:-空}）"

# 探测上下文与真实构建的 libc 可能不同：两个都装（多 20 MB），保证 cargo 用哪个都有 std。
ARCH_PART=$(printf '%s' "$RUST_TARGET" | cut -d- -f1)
RUST_TARGETS="$RUST_TARGET"
for lc in musl gnu; do
  t="${ARCH_PART}-unknown-linux-${lc}"
  case " $RUST_TARGETS " in
    *" $t "*) ;;
    *) RUST_TARGETS="$RUST_TARGETS $t" ;;
  esac
done
log "Rust targets（主 + 兜底）: $RUST_TARGETS"

# 2. 找 rustup（runner 预装，但 PATH 未必包含 ~/.cargo/bin）
RUSTUP_BIN=$(command -v rustup || true)
if [ -z "$RUSTUP_BIN" ]; then
  for c in "$HOME/.cargo/bin/rustup" /usr/bin/rustup /usr/local/bin/rustup; do
    [ -x "$c" ] && { RUSTUP_BIN=$c; break; }
  done
fi
if [ -z "$RUSTUP_BIN" ]; then
  bail "Rust: runner 没有 rustup（需 apt 安装 rustup），退回源码自举"
fi
PATH="$(dirname "$RUSTUP_BIN"):$PATH"; export PATH

RUST_TOOLCHAIN=$(rustup show active-toolchain 2>/dev/null | awk '{print $1}')
[ -n "$RUST_TOOLCHAIN" ] || RUST_TOOLCHAIN=stable
log "Rust toolchain: $RUST_TOOLCHAIN"

# 3. 装对应的 target
for t in $RUST_TARGETS; do
  if rustup target add --toolchain "$RUST_TOOLCHAIN" "$t" >>"$REPORT" 2>&1; then
    log "已安装 std: $t"
  else
    warn "Rust: rustup target add $t 失败（主 target 由下面的 std 检查兜住）"
  fi
done

RUST_ROOT=$(rustup run "$RUST_TOOLCHAIN" rustc --print sysroot 2>/dev/null)
if [ -z "$RUST_ROOT" ] || [ ! -d "$RUST_ROOT" ]; then
  bail "Rust: rustc --print sysroot 失败，退回源码自举"
fi

# 4. 校验：target std 与三个工具必须真的在，否则立刻退回源码自举
if [ ! -d "$RUST_ROOT/lib/rustlib/$RUST_TARGET/lib" ]; then
  bail "Rust: 缺 $RUST_TARGET 的 std（$RUST_ROOT/lib/rustlib/$RUST_TARGET/lib），退回源码自举"
fi
for t in cargo rustc rustdoc; do
  if [ ! -x "$RUST_ROOT/bin/$t" ]; then
    bail "Rust: 缺 $RUST_ROOT/bin/$t，退回源码自举"
  fi
done

# 4.4 可选 RUST_PIN_FEED=1：按 feed 的 PKG_VERSION 另装同版本 toolchain（默认用 runner stable，0 秒）
if [ "${RUST_PIN_FEED:-0}" = "1" ]; then
  if [ "$RUST_NEW_LAYOUT" = "1" ]; then
    FEED_VER=$(sed -n 's/^RUST_VERSION:=//p' include/rust-values.mk 2>/dev/null | head -1 | tr -d ' \r')
  else
    FEED_VER=$(sed -n 's/^PKG_VERSION:=//p' "$RUST_FEED/Makefile" 2>/dev/null | head -1 | tr -d ' \r')
  fi
  PIN_OK=0
  if [ -z "$FEED_VER" ]; then
    warn "Rust: 读不到 feed 的 PKG_VERSION，继续用 runner 的 $RUST_TOOLCHAIN"
  else
    if ! rustup run "$FEED_VER" rustc --version >/dev/null 2>&1; then
      log "按 feed 版本安装 toolchain: $FEED_VER"
      rustup toolchain install "$FEED_VER" --profile minimal >>"$REPORT" 2>&1 || true
    fi
    # 无论是不是刚装的，都要确认这个 toolchain 上有目标平台的 std
    for t in $RUST_TARGETS; do
      rustup target add --toolchain "$FEED_VER" "$t" >>"$REPORT" 2>&1 || true
    done
    PIN_ROOT=$(rustup run "$FEED_VER" rustc --print sysroot 2>/dev/null || true)
    if [ -n "$PIN_ROOT" ] && [ -d "$PIN_ROOT/lib/rustlib/$RUST_TARGET/lib" ] \
       && [ -x "$PIN_ROOT/bin/rustc" ]; then
      RUST_TOOLCHAIN=$FEED_VER
      RUST_ROOT=$PIN_ROOT
      PIN_OK=1
      log "已切到 feed 版本: rustc $("$RUST_ROOT/bin/rustc" --version 2>&1)"
    fi
    [ "$PIN_OK" = 1 ] || warn "Rust: $FEED_VER 不可用（或没有 $RUST_TARGET 的 std），继续用 runner 的 $RUST_TOOLCHAIN"
  fi
fi

# 4.5 把 cargo / rustc / rustdoc 无条件指向刚验证的 toolchain（缓存里可能是指向旧 toolchain 的链接或自举的真二进制），
#     并清旧布局的 .rust_installed 戳让 OpenWrt 认这个新链接。
HOSTBIN="$PWD/staging_dir/host/bin"
mkdir -p "$HOSTBIN"
for t in cargo rustc rustdoc; do
  ln -sfn "$RUST_ROOT/bin/$t" "$HOSTBIN/$t"
done

# ⚠ 新布局下 CARGO 可能是 staging_dir/target-*/host/bin/，所有 target-* 也补一份，覆盖两种定义。
for d in "$PWD"/staging_dir/target-*; do
  [ -d "$d" ] || continue
  TB="$d/host/bin"
  mkdir -p "$TB"
  for t in cargo rustc rustdoc; do
    ln -sfn "$RUST_ROOT/bin/$t" "$TB/$t"
  done
  log "已补齐: ${TB#$PWD/}/{cargo,rustc,rustdoc} → $RUST_ROOT/bin/"
done

# 旧布局要清戳让 Host/Install 重跑；新布局清戳会让 world 重做整个 Host/Install（触发组件下载），不清。
if [ "$RUST_NEW_LAYOUT" != "1" ]; then
  rm -f "$PWD"/staging_dir/host/stamp/.rust_installed "$PWD"/staging_dir/hostpkg/stamp/.rust_installed 2>/dev/null
fi

EFF="$HOSTBIN/rustc"
SYSROOT=$("$EFF" --print sysroot 2>/dev/null || true)
log "实际使用的 rustc: $("$EFF" --version 2>&1 | head -1)"
log "其 sysroot: ${SYSROOT:-未知}"

# 冒烟测试：--emit=metadata 不链接，缺 std 立刻暴露
if printf 'pub fn ci_probe() {}\n' > "$REPORT_DIR/stdprobe.rs" 2>/dev/null; then
  SMOKE_OK=0
  for t in $RUST_TARGETS; do
    [ -d "$RUST_ROOT/lib/rustlib/$t/lib" ] || continue
    if "$EFF" --target "$t" --crate-type lib --emit=metadata \
         -o "$REPORT_DIR/stdprobe.rmeta" "$REPORT_DIR/stdprobe.rs" >>"$REPORT" 2>&1; then
      log "✅ std 冒烟通过：$t 可编译"
      [ "$t" = "$RUST_TARGET" ] && SMOKE_OK=1
    elif [ "$t" = "$RUST_TARGET" ]; then
      bail "Rust: 主 target $t 冒烟失败（$SYSROOT 里没有可用的 std），退回源码自举"
    else
      warn "Rust: 兜底 target $t 冒烟失败（不影响主 target）"
    fi
  done
  [ "$SMOKE_OK" = 1 ] || bail "Rust: 主 target $RUST_TARGET 没通过冒烟，退回源码自举"
fi

# 4.6 并排打印 feed 期望的 rustc 版本与 runner 实际版本（版本不同 codegen 不同，便于定位）
if [ "$RUST_NEW_LAYOUT" = "1" ]; then
  FEED_RUST_VER=$(sed -n 's/^RUST_VERSION:=//p' include/rust-values.mk 2>/dev/null | head -1 | tr -d ' \r')
else
  FEED_RUST_VER=$(sed -n 's/^PKG_VERSION:=//p' "$RUST_FEED/Makefile" 2>/dev/null | head -1 | tr -d ' \r')
fi
RUNNER_RUST_VER=$("$RUST_ROOT/bin/rustc" --version 2>/dev/null | awk '{print $2}')
log "rustc 版本：树期望 ${FEED_RUST_VER:-未知} ｜ 实际使用 ${RUNNER_RUST_VER:-未知}"
if [ -n "${FEED_RUST_VER:-}" ] && [ -n "${RUNNER_RUST_VER:-}" ] \
   && [ "$FEED_RUST_VER" != "$RUNNER_RUST_VER" ]; then
  log "  两者不同属正常（这就是省下 30~60 分钟的原因）；若 rust 包编译报版本相关错误，"
  log "  把 workflow 的 RUST_PIN_FEED 设为 1，会按 feed 的版本另装一个 toolchain。"
fi

# 5. 注入 ci-prebuilt.mk 替换源码自举（必须插在 $(eval $(call HostBuild)) 之前）
if [ "$RUST_NEW_LAYOUT" != "1" ]; then
{
  printf 'CI_RUST_ROOT:=%s\n' "$RUST_ROOT"
  cat "$SCRIPT_DIR/rust-prebuilt.mk"
} > "$RUST_FEED/ci-prebuilt.mk"

RUST_MAKEFILE="$RUST_FEED/Makefile"
# perl 需要字面量，避免 shell 转义吃掉 $
export CI_MARKER='include ./ci-prebuilt.mk'
export CI_HOSTBUILD='$(eval $(call HostBuild))'

# ⚠ 必须用 perl：GNU sed -i 对含 $(...) 的 i\ 模式静默失效
MARKER='include ./ci-prebuilt.mk'
HOSTBUILD='$(eval $(call HostBuild))'

perl -i -pe '
  BEGIN { $m = quotemeta($ENV{"CI_MARKER"}); $h = quotemeta($ENV{"CI_HOSTBUILD"}); }
  if ($_ =~ /^$m$/) { $_ = ""; }                 # 先删掉旧的（幂等）
  elsif ($_ =~ /^$h$/) { $_ = "$ENV{CI_MARKER}\n" . $_; }   # 再插到 HostBuild 之前
' "$RUST_MAKEFILE"

if ! grep -Fxq "$MARKER" "$RUST_MAKEFILE"; then
  bail "Rust: 注入 ci-prebuilt.mk 失败，退回源码自举"
fi
# ⚠ $HOSTBUILD 是字面量 $(eval $(call HostBuild))，放进双引号会被当命令替换
log "注入: $MARKER（在 HostBuild 求值之前）"
else
  log "新布局：不注入 ci-prebuilt.mk（feeds/packages/lang/rust/Makefile 已不存在）；cargo/rustc 由上面 4.5 的软链接提供"
fi

"$RUST_ROOT/bin/rustc" --version | tee -a "$REPORT"
log "✅ 使用 runner 的 Rust（$RUST_TOOLCHAIN），跳过源码自举（省 30~60 分钟）"
[ "$RUST_NEW_LAYOUT" != "1" ] && sha256sum "$RUST_MAKEFILE" >> "$REPORT"

# 新布局：再复核一次 $(CARGO) 两种可能路径（幂等）
[ "$RUST_NEW_LAYOUT" = "1" ] && bash "$SCRIPT_DIR/ensure-rust-links.sh" "$PWD" >> "$REPORT" 2>&1 || true

save_report
exit 0
