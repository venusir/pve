# PVE 下部署 Windows 10/11 虚拟机

> 本目录收录在 Proxmox VE 上部署 Windows 虚拟机(10/11)的**图形界面/脚本建机流程、一键脚本与实测经验**。
>
> 存档日期:2026-09-05 | 实测环境:PVE 9.2 + Intel i3-12100 + RX 6650 XT

## 目录内容

| 文件 | 说明 |
| --- | --- |
| [Windows10-11虚拟机部署指南.md](Windows10-11虚拟机部署指南.md) | ⭐ 脚本主流程:主流程 + 踩坑表 + 命令速查 + 决策档案附录(脚本建机从这篇开始) |
| [Web界面创建Win11虚拟机.md](Web界面创建Win11虚拟机.md) | 中文 Web 界面逐步建机:向导逐页 + 创建后补光驱/代理/引导 + 核对/易错点(RDP 专用,不依赖脚本) |
| [win11-htpc-deploy.sh](win11-htpc-deploy.sh) | 阶段 A:一键建机脚本(OVMF/TPM2.0/VirtIO 全参数),配合直通/HTPC |
| [win10-11-deploy.sh](win10-11-deploy.sh) | RDP 专用建机脚本:Win10/11/LTSC 通用,`--iso` 支持宿主本地路径(自动复制进 ISO 存储),无直通 |
| [attach-all.sh](../scripts/attach-all.sh) | 阶段 B:一键接入直通设备(显卡/音频/USB/盘/自启;预检+失败自动回滚;单次确认,`--yes` 需配 `--expect-name`;调用 gpu/usb/disk 原语) |

## 快速开始

```bash
# 1. 上传系统 ISO 到 PVE(大文件用 scp,别用浏览器)
scp .\Win11.iso root@<PVE-IP>:/var/lib/vz/template/iso/

# 2. 阶段 A:一键建机(先 dry-run 审阅)
bash win11-htpc-deploy.sh --dry-run
bash win11-htpc-deploy.sh

# 3. noVNC 安装系统(按指南第 5 节,磁盘不可见时加载 vioscsi 驱动)

# 4. 拉取直通脚本并接入(系统装好、关机后)
mkdir -p /root/scripts && cd /root/scripts
for s in attach-gpu attach-usb attach-disk attach-all; do curl -fLO "https://raw.githubusercontent.com/venusir/wiki/main/PVE/scripts/$s.sh"; done
bash /root/scripts/attach-all.sh --vmid 200 --dry-run
bash /root/scripts/attach-all.sh --vmid 200
```

### RDP 专用(无直通)

只需要远程桌面、不需要物理显示或显卡直通时,用通用建机脚本:

```bash
# --iso 可给宿主机任意路径(脚本会复制进 ISO 存储),也可只给已上传的文件名
bash win10-11-deploy.sh --iso /root/iso/Win11_LTSC_2024.iso --dry-run
bash win10-11-deploy.sh --iso /root/iso/Win11_LTSC_2024.iso

# Win10 同理;文件名无法判断版本时用 --ostype 显式指定
bash win10-11-deploy.sh --iso /root/iso/Win10_22H2.iso --ostype win10 --name win10-rdp
```

安装完成后按指南 §6.5 开启 RDP,用 `mstsc` 连接。该脚本不挂 `hostpci`,无需显卡驱动。

> 不想用脚本、想按界面逐项建机:看 [Web界面创建Win11虚拟机.md](Web界面创建Win11虚拟机.md)。

## 整理记录

- 2026-11-04 新增中文 Web 界面建机文档(向导逐页 + 创建后 GUI 配置),脚本指南定位改为脚本主流程。
- 2026-09-05 单文档化:原「Win11客厅HTPC方案存档.md」「Win11重装部署存档.md」内容合并进指南(重装/企业版细节入正文,客厅方案结论入 §11 决策档案附录),原版保留于 git 历史。

## 关联文档(上层目录)

- [显卡直通](../显卡直通.md) — 通用:显卡 PCIe 直通(宿主准备/挂载/回退/排错)
- [硬盘直通](../硬盘直通.md) — 通用:整盘/控制器直通与客户机侧使用
- [Xbox直通](../Xbox直通.md) — 通用:USB 直通姿势 + Xbox 适配器完整案例(含 Linux xone 深度排错)
- [Bazzite虚拟机部署/Bazzite部署指南.md](../Bazzite虚拟机部署/Bazzite部署指南.md) — Linux 客户机直通盘 + Steam 库案例(§10)
- [Flirc遥控开关机](../Flirc遥控开关机.md) — PVE API 遥控开机/关机方案
