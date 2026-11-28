# PVE Bazzite 虚拟机部署

> **方案状态(2026-11-28)**:三阶段脚本重构完成。旧 Bazzite 游戏机 2026-09 退役,本文目录为重建版指南;KVM 全虚拟化 + Deck 游戏版(LXC 不可行:Bazzite 是完整桌面 OS,显卡独占直通仅 KVM 支持)。此前 Win11 客厅方案已放弃,沿革见 [Windows虚拟机部署/Windows10-11虚拟机部署指南.md](../Windows虚拟机部署/Windows10-11虚拟机部署指南.md) §11。
>
> **脚本位置**:`bazzite-download.sh` / `bazzite-deploy.sh` / `bazzite-init.sh` 已移到 [../scripts/](../scripts/),与 `attach-*` 同目录(ASCII raw URL,客机内可直接 curl)。

## 目录内容

| 文件 | 说明 |
| --- | --- |
| [Bazzite部署指南.md](Bazzite部署指南.md) | ⭐ 完整教程:下载 → 校验 → 建机 → 安装 → 直通 → 客机初始化 → Steam 额外存储 → 排错 |
| [../scripts/bazzite-download.sh](../scripts/bazzite-download.sh) | 宿主侧下载 Bazzite Deck ISO + 实时 SHA256 校验(断点续传) |
| [../scripts/bazzite-deploy.sh](../scripts/bazzite-deploy.sh) | 宿主侧创建 Bazzite Deck VM(q35/OVMF/无 Secure Boot/ostype l26) |
| [../scripts/bazzite-init.sh](../scripts/bazzite-init.sh) | 客机内格式化/挂载直通盘、fstab、sshd、Steam 权限 |
| [../scripts/attach-all.sh](../scripts/attach-all.sh) | 直通组合接入:GPU/音频/USB/盘/vga none/startup;预检+失败自动回滚;调用 gpu/usb/disk 原语 |

> 原 `Steam硬盘库.md` 已并入指南 §10 后删除;旧版脚本链接已失效,请使用上表新路径。

## 快速开始

```bash
# 0. 宿主拉取脚本(原子替换 + 语法检查)
mkdir -p /root/scripts && cd /root/scripts
for s in bazzite-download bazzite-deploy bazzite-init attach-gpu attach-usb attach-disk attach-all; do
  curl -fL --retry 5 --retry-delay 3 --connect-timeout 15 --max-time 300 \
    -o "$s.sh.tmp" "https://raw.githubusercontent.com/venusir/wiki/main/PVE/scripts/$s.sh" \
    || { echo "下载失败: $s"; break; }
  bash -n "$s.sh.tmp" || { echo "脚本语法错误: $s"; break; }
  mv -f "$s.sh.tmp" "$s.sh"
done
chmod +x *.sh

# 1. 下载并校验 ISO(自动放入活动 PVE ISO 存储;多存储用 --iso-store)
bash bazzite-download.sh --dry-run && bash bazzite-download.sh
# 手动 scp 上传后:bash bazzite-download.sh --verify-only --file <ISO 路径>

# 2. 建机(VMID 默认 100,被占用自动顺延;多 ISO 先 --list-isos)
bash bazzite-deploy.sh --list-isos
bash bazzite-deploy.sh --dry-run && bash bazzite-deploy.sh

# 3. noVNC 安装系统(指南 §6);启用 sshd 并记下 IP(§7)

# 4. 关机后接入直通(预检 + 只确认一次;失败自动回滚;盘用 WD 的宿主 by-id)
bash attach-all.sh --vmid <vmid> --disk /dev/disk/by-id/ata-WDC_WD10EZEX-08WN4A0_... --dry-run
bash attach-all.sh --vmid <vmid> --disk /dev/disk/by-id/ata-WDC_WD10EZEX-08WN4A0_...
# 自动化:bash attach-all.sh --vmid <vmid> --disk ... --yes --expect-name bazzite

# 5. 客机内初始化(SSH;盘用客机内 lsblk 看到的路径)
curl -fL --retry 5 --retry-delay 3 --connect-timeout 15 -o bazzite-init.sh.tmp \
  "https://raw.githubusercontent.com/venusir/wiki/main/PVE/scripts/bazzite-init.sh" \
  && bash -n bazzite-init.sh.tmp && mv -f bazzite-init.sh.tmp bazzite-init.sh && chmod +x bazzite-init.sh
sudo ./bazzite-init.sh --disk /dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi1 --dry-run
sudo ./bazzite-init.sh --disk /dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi1

# 6. 桌面模式:Steam → 设置 → 存储 → + → 选择 /var/mnt/games/SteamLibrary(§10)
```

## 整理记录

- 2026-11-28 健壮性加固:下载以 SHA 为唯一接受标准、sidecar/`--verify-only`、活动/多存储与多 ISO 交互选择;建机修正可用空间列、创建后断言与部分失败提示;客机 init 规范化 `--mount`、Bazzite 用户检测、fstab 原子写/回滚、label 防二次格式化;attach 预检+自动回滚、`--expect-name`、稳定 by-id、设备缺失 detach、GPU 选项保留/音频 vfio、USB3 更新;文档补恢复矩阵。
- 2026-11-28 三阶段脚本重构:新增 `bazzite-download.sh`;`bazzite-deploy.sh`/`bazzite-init.sh` 迁入 `PVE/scripts/` 并重写;`Steam硬盘库.md` 合并进指南 §10 后删除;`attach-*` 支持 `--yes`、参数透传、单次确认、dry-run 非交互与更严格的挂载/占用守卫。
- 2026-09-05 重建版:确定 KVM + Deck 游戏版方案,原 Bazzite 游戏机已退役。
- 2026-06 初版:首次在 PVE 上部署 Bazzite 并直通 WD 1TB 作为 Steam 库。

## 关联文档

- [显卡直通](../显卡直通.md) — GPU PCIe 直通/回退法
- [硬盘直通](../硬盘直通.md) — 整盘/控制器直通
- [Xbox直通](../Xbox直通.md) — USB 直通(含 Linux xone 深度排错)
- [Flirc遥控开关机](../Flirc遥控开关机.md) — 宿主侧遥控电源管理
- [Windows虚拟机部署/](../Windows虚拟机部署/) — Windows 客机完整流程(VM 创建/直通姿势互通)
