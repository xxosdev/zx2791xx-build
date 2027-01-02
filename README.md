# ZX2791xx Firmware Build

基于 [rtl9617c-build](https://github.com/xxosdev/rtl9617c-build) 的分层结构，移植到 ZTE ZX279133 / ZX279132（ZWRT）平台。
源码默认取 [xxosdev/ZWRT](https://github.com/xxosdev/ZWRT)（fork 自 [fxfall/ZWRT](https://github.com/fxfall/ZWRT)）。

## 快速开始

1. Fork 本仓库并启用 Actions。
2. 先跑 **Warm Build Cache**（`mode=toolchain`，默认同时预热 `zx279133` + `zx279132` 两个 subtarget）。
3. 跑 **Build ZX2791xx Firmware**：先用 `mode=validate` 验证配置，再 `mode=firmware` 编译。
4. 固件发布到 Releases，tag 形如 `<device>-<source>-<YYYYMMDD-HHMMSS>`，同时打包 `firmware-all-<run_id>.zip`。

首次冷编译约 2 小时以上；缓存命中后明显加快。

## 输入参数

| 输入 | 默认 | 说明 |
| --- | --- | --- |
| `source` | `fork` | `fork` = xxosdev/ZWRT；`upstream` = fxfall/ZWRT；`custom` 配 `source_repo` |
| `source_ref` | `master` | 分支 / tag / commit |
| `device` | `zte_g7615av5` | `all` / 分组（`zx279133` `zx279132` `wifi6` `wifi7` `nowifi` `wifi`）/ 机型 id / 逗号列表 |
| `mode` | `firmware` | `firmware` / `validate` / `toolchain` |
| `theme` | `argon` | `argon` / `design` / `aerowrt` / `bootstrap` / `none` |
| `auto_extra_config` | `auto` | 按机型分组套用 `configs/groups/*.config` |
| `extra_config` | 空 | 自定义 diffconfig，优先于自动分组 |
| `package_config` | `configs/optional-packages.config` | 可选包 diffconfig；`none` 跳过 |
| `optional_packages` | 空 | `pkg` 开 / `-pkg` 关，白名单见 `configs/optional-packages.txt` |
| `plugins_mode` | `manifest` | `manifest` / `none` |
| `extra_packages` | 空 | 额外包，空格分隔，`-pkg` 关闭 |
| `feeds_conf` | 空 | 覆盖源码 `feeds.conf.default`（相对本仓库路径） |
| `prebuilt_host` | `true` | 用 runner 的 Go / Rust / LLVM 加速 host 工具；失败自动回退源码编译 |
| `fw_author` | `Xx` | 固件版本后缀：`Build R<yymmdd> By <author>`（北京时间，构建开始时固定） |
| `fw_ts_name` | `true` | sysupgrade 文件名追加构建时间戳，同步 `profiles.json` / `sha256sums` |
| `use_ccache` | `true` | ccache 滚动缓存（上限 2G） |
| `ignore_cache` / `release_backup` / `upload_release` | `false` / `true` / `true` | 强制重编 / Release 缓存备份 / 发布固件 |
| `max_parallel` | `3` | 矩阵并发数 |
| `ssh` | `false` | owner 调试会话 |

`warm-cache.yml` 用 `ignore_cache` 强制重编；`cache-clean.yml` 用 `mode`（`rollover` / `prefix` / `all` / `runs`）清理。

## 机型

37 个常用机型全部在 `devices/<profile>.conf`（唯一数据源），按芯片和无线分组：

- `zx279133`（32 个）/ `zx279132`（5 个）
- `wifi6`（18）/ `wifi7`（4，ath12k 2 + mt7996e 2）/ `nowifi`（15）

新增机型只需添加 `devices/<id>.conf`（可选 `configs/devices/<id>.config`、`boards/<id>/`）。

## 插件

`plugins/plugins.conf`（`name|repo|branch|subdir|enabled|devices`），默认注入：

- PassWall2、EasyTier、ddns-go、luci-app-lumen（xxosdev 优化版，替换源码内建同名包）
- XxStyle 主题四件套
- ZMesh：`xxxpush/xxmesh` + `xxxpush/xxmesh-agent`（替换源码内建 `package/fxfall/zmesh*`）
- luci-app-natmode（`qwe-qaq/luci-app` 子目录，当前已注释关闭）

源码树里已有的同名内建包会在注入前自动删除；本地包放 `packages/`。

## 目录

```text
devices/                 机型元数据（唯一数据源）
configs/                 公共 / 分组 / 可选包 diffconfig、关键包断言
boards/<id>/             机型专属 files / patches / hooks
files/common/            公共 rootfs overlay（时区、主题默认值）
hooks/<phase>/           公共钩子（时区、固件版本构建戳）
plugins/                 插件清单与插件脚本
patches/common/          公共源码补丁
scripts/                 wf-*.sh 流程实现、缓存、host 工具链加速
.github/workflows/       build / warm-cache / cache-keepalive / cache-clean
```

## 缓存

- 构建缓存：`zwrt-<source>-<branch>-<subtarget>-<prebuilt|source>-<工具链指纹>`（只存 `staging_dir/host*` + `tool*`，上游改 target/package 不换 key）
- ccache 滚动缓存：`zwrt-ccache-...-<run_id>-<attempt>`
- dl 缓存：`zwrt-dl-<source>-<branch>-<week>`
- Release `cache-backup` 下的 `.tzst`（≤ 2 GiB）兜底；`cache-keepalive` 每 3 天刷新；`cache-clean` 每周轮换
