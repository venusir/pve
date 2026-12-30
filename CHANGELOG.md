# 更新日志

## 2026-12-30

### 新增

- `scripts/lib/` 公共函数库:
  - `common.sh`:日志、root/正整数校验、VM 上下文与 `--expect-name` 校验、关机检查、conf 备份、其他 VM 枚举
  - `pci.sh`:PCI BDF 归一化、整卡/功能号匹配、hostpci 选项保留与去重追加
  - `store.sh`:存储根路径解析(`pvesm path` 优先,回退 `storage.cfg`/默认路径)、活动存储查询
- `scripts/doctor.sh`:PVE 宿主直通环境只读体检(命令/IOMMU/vfio/存储/VM 配置/备份),支持 `--vmid`、`--backup-dir`
- `scripts/flirc-remote-power.sh`:从 Flirc 指南中独立出来的遥控电源脚本;凭据改由 root `600` 的 `/etc/flirc-remote-power.conf` 提供,增加参数校验、`flock` 防并发、状态未知时不动作
- `tests/run-tests.sh`:无 PVE 依赖的纯函数单测、CLI/参数校验测试,以及 root 下基于 mock `qm`/`lspci`/`lsusb`/`pvesm`/`curl` 与隔离 conf 目录的 dry-run 集成测试
- `.github/workflows/ci.yml`:push/PR 自动执行 bash 语法检查、ShellCheck(warning 级别)、测试
- `CHANGELOG.md`

### 变更

- `attach-all.sh` / `attach-gpu.sh` / `attach-usb.sh` / `attach-disk.sh` / `bazzite-deploy.sh` / `bazzite-download.sh` / `win10-11-deploy.sh` / `win11-htpc-deploy.sh` 统一 `source scripts/lib/common.sh`,删除重复的 `die`/`log`/`info`/`warn`、root 检查、conf 备份、VM 枚举等实现
- `win11-htpc-deploy.sh` 的 `--help` 改为读取脚本头部注释到 `set -euo pipefail` 为止,避免打印代码行
- 指南中的 curl 下载命令补充 `scripts/lib/` 相对结构(建机/下载脚本需 `store.sh`,直通脚本需 `pci.sh`)
- README 更新仓库结构、脚本表、Flirc 新部署方式、测试与公共库说明;Flirc 指南 §6/§10 同步新凭据管理方式

### 修复

- `bazzite-download.sh` 删除未使用的 `ISO_PATH` 变量
- `win10-11-deploy.sh` 去除 `*win*|*windows*` 中永远被覆盖的重复模式,删除未使用的 `WIN_ISO_URL`
- `doctor.sh` 的活动存储检查改用 `pvesm status --content iso/images`(此前误按 TYPE 列过滤,会把正常存储误报为失败);避免使用 bash 只读变量名 `GROUPS`
