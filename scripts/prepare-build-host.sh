#!/usr/bin/env bash
# prepare-build-host.sh —— 用 runner 预装的工具替代源码编译
#   Go external bootstrap / BPF 用 host LLVM / Python 关 host PGO / ccache 长期累计
#   ★ 全部软失败：源码树不支持某项就 warning 跳过，绝不让构建死在这里。
#   用法: bash prepare-build-host.sh <openwrt_dir>

set -uo pipefail

OW="${1:-$PWD}"
cd "$OW" || { echo "::error::无法进入 $OW"; exit 1; }

REPORT_DIR="${GITHUB_WORKSPACE:-$OW}/build-reports"
mkdir -p "$REPORT_DIR"
REPORT="$REPORT_DIR/host-toolchains.txt"

# 写入报告 + 控制台
log() { echo "$1" | tee -a "$REPORT"; }
warn() { echo "::warning::$1"; echo "跳过: $1" >> "$REPORT"; }

: > "$REPORT"
log "===== host 工具链加速（OpenWRT-CI 思路）====="

# .config 行操作：先删旧值再追加，保证幂等（脚本可能被调用多次）
set_cfg() { # $1=KEY  $2=值（空表示 is not set）
  local key="$1" val="$2"
  sed -i "/^${key}=/d; /^# ${key} is not set$/d" .config
  if [ -n "$val" ]; then
    printf '%s=%s\n' "$key" "$val" >> .config
  else
    printf '# %s is not set\n' "$key" >> .config
  fi
}

# 1. Go —— external bootstrap（默认 go1.4 起五段自举 40~70 分钟；feed 支持该符号就直接用 runner 的 Go）
GO_DONE=0
# Prefer the newest preinstalled Go in the runner toolcache (the apt golang-go
# package is too old for Go 1.24+ bootstraps: Ubuntu 24.04 ships 1.22.2).
GO_BIN=""
while IFS= read -r c; do
  [ -x "$c" ] || continue
  GO_BIN="$c"
  break
done <<< "$(ls -d /opt/hostedtoolcache/go/*/x64/bin/go /opt/hostedtoolcache/go/*/arm64/bin/go 2>/dev/null | sort -Vr)"
for c in /usr/local/go/bin/go /opt/go/bin/go "$HOME/go/bin/go" "$(command -v go 2>/dev/null || true)"; do
  [ -n "$GO_BIN" ] && break
  [ -n "$c" ] && [ -x "$c" ] && GO_BIN="$c"
done
GO_ROOT=$([ -n "$GO_BIN" ] && "$GO_BIN" env GOROOT 2>/dev/null || true)
GO_VER=$([ -n "$GO_BIN" ] && "$GO_BIN" version 2>/dev/null | sed -nE 's/.*go([0-9]+)\.([0-9]+).*/\1.\2/p' | head -1 || true)

if [ -z "$GO_ROOT" ] || [ ! -x "$GO_ROOT/bin/go" ]; then
  warn "Go: runner has no usable go (PATH and toolcache empty); skipping external bootstrap"
else
  # golang-bootstrap 1.24+ cannot be built by Go < 1.24 (Ubuntu apt ships 1.22).
  GO_MAJOR=${GO_VER%%.*}
  GO_MINOR=${GO_VER#*.}
  if [ -z "$GO_VER" ] || [ "${GO_MAJOR:-0}" -lt 1 ] || { [ "${GO_MAJOR:-0}" -eq 1 ] && [ "${GO_MINOR:-0}" -lt 24 ]; }; then
    warn "Go: $GO_BIN is go${GO_VER:-unknown} (< 1.24), too old for golang-bootstrap 1.24; falling back to source bootstrap"
  else
    # 能力检测：各版本 feed 的 Config.in 位置不同，不写死路径，全树搜含该符号的 Config.in
    GO_CFG=$(grep -rl 'GOLANG_BUILD_BOOTSTRAP' --include='Config.in' . 2>/dev/null | head -1)

    if [ -z "$GO_CFG" ]; then
      # 再退一步：Makefile 里定义也算（有些 feed 不用 Kconfig）
      GO_CFG=$(grep -rl 'GOLANG_EXTERNAL_BOOTSTRAP_ROOT' \
               --include='*.mk' --include='Makefile' . 2>/dev/null | head -1)
    fi

    if [ -z "$GO_CFG" ]; then
      warn "Go: 全树搜不到 GOLANG_BUILD_BOOTSTRAP 符号，跳过（将走源码自举）"
      echo "  提示: 可手动确认 ls feeds/packages/lang/golang/"
    elif ! grep -q 'GOLANG_EXTERNAL_BOOTSTRAP_ROOT' "$GO_CFG"; then
      warn "Go: $GO_CFG 有 BUILD_BOOTSTRAP 但没有 EXTERNAL_BOOTSTRAP_ROOT，仍会走五段自举"
    else
      log "Go     : 符号定义于 $GO_CFG"
      set_cfg CONFIG_GOLANG_BUILD_BOOTSTRAP ""
      set_cfg CONFIG_GOLANG_EXTERNAL_BOOTSTRAP_ROOT "\"$GO_ROOT\""
      GO_DONE=1
      log "Go     : ✅ external bootstrap → $GO_ROOT (go$GO_VER)"
      log "         $("$GO_ROOT/bin/go" version 2>&1 | head -1)"
      log "         省掉 go1.4→…→1.24 五段自举（约 40~70 分钟）"
    fi
  fi
fi
[ "$GO_DONE" = "0" ] && log "Go     : 未启用（将走源码自举）"

# 2. BPF —— 用 CONFIG_BPF_TOOLCHAIN_HOST 直接使 host LLVM（否则要单独编一份 LLVM）
BPF_DONE=0
if command -v llvm-config >/dev/null 2>&1; then
  LLVM_ROOT=$(llvm-config --prefix 2>/dev/null || true)
  if [ -n "$LLVM_ROOT" ] && [ -x "$LLVM_ROOT/bin/clang" ] \
     && [ -x "$LLVM_ROOT/bin/llc" ]; then
    if grep -rq 'BPF_TOOLCHAIN_HOST' include/ 2>/dev/null; then
      set_cfg CONFIG_BPF_TOOLCHAIN_HOST "y"
      set_cfg CONFIG_BPF_TOOLCHAIN_HOST_PATH "\"$LLVM_ROOT\""
      BPF_DONE=1
      log "BPF    : ✅ host LLVM → $LLVM_ROOT"
    else
      warn "BPF: 该源码树没有 CONFIG_BPF_TOOLCHAIN_HOST，跳过"
    fi
  else
    warn "BPF: llvm-config 给出的前缀不可用，跳过"
  fi
else
  warn "BPF: runner 没有 llvm-config，跳过（需 apt 安装 llvm）"
fi
[ "$BPF_DONE" = "0" ] && log "BPF    : 未启用"

# 3. Python —— 关掉 host 侧 PGO（--enable-optimizations 对 host 构建工具纯属浪费）
PY_DONE=0
PY_MK=""
for m in feeds/packages/lang/python/python3/Makefile \
         package/feeds/packages/python/python3/Makefile; do
  [ -f "$m" ] && { PY_MK="$m"; break; }
done

if [ -n "$PY_MK" ] && grep -q 'enable-optimizations' "$PY_MK"; then
  # 只改 HOST_CONFIGURE_ARGS 那一段，别动 target 侧的
  sed -i '/^HOST_CONFIGURE_ARGS[[:space:]]*+=/,/^$/s/--enable-optimizations/--disable-optimizations/' "$PY_MK"
  if grep -q 'disable-optimizations' "$PY_MK"; then
    PY_DONE=1
    log "Python : ✅ host 侧 PGO 已关闭"
  else
    warn "Python: 替换失败，保持原样"
  fi
else
  log "Python : 未启用（该树没有 --enable-optimizations）"
fi

# 4. ccache —— 长期累计
if grep -q 'CONFIG_CCACHE' .config 2>/dev/null; then
  set_cfg CONFIG_CCACHE "y"
  log "ccache : ✅ 已启用"
fi

log ""
log "===== 汇总 ====="
log "Go     : $([ "$GO_DONE" = 1 ] && echo 生效 || echo 未启用)"
log "BPF    : $([ "$BPF_DONE" = 1 ] && echo 生效 || echo 未启用)"
log "Python : $([ "$PY_DONE" = 1 ] && echo 生效 || echo 未启用)"

exit 0
