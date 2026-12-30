# PVE 笔记与常用脚本

PVE(Proxmox VE)平台相关的个人笔记与一键脚本:宿主直通(PCIe 显卡 / 硬盘 / USB)、Windows 10/11 与 Bazzite Deck 虚拟机部署、宿主侧遥控开关机。多数内容基于作者家用主机实测,硬件 ID 与命令以「实测环境」为准。

- **文档**:平铺在仓库根目录,一篇对应一个主题(见[文档](#文档))。
- **脚本**:统一放在 [scripts/](scripts/),公共函数在 [scripts/lib/](scripts/lib/),全部带 `--dry-run` 与确认闸门(见[脚本](#脚本))。
- **质量保障**:[tests/run-tests.sh](tests/run-tests.sh) + GitHub Actions CI(bash -n / ShellCheck / 隔离 mock 测试)。
- **平台无关**:直通指南适用于任意客户机;部署指南按客户机系统区分。

## 快速开始

| 我想… | 入口 |
| --- | --- |
| 配置显卡 / 硬盘直通 | [PCIe直通.md](PCIe直通.md)(宿主准备 → IOMMU 核对 → 挂载 → 回退) |
| 直通 USB 设备 / Xbox 手柄 | [Xbox直通.md](Xbox直通.md)(通用姿势 + Xbox 适配器案例) |
| 部署 Windows 10/11 | [Windows10-11虚拟机部署指南.md](Windows10-11虚拟机部署指南.md)(脚本建机 / Web 界面建机) |
| 部署 Bazzite Deck 游戏机 | [Bazzite部署指南.md](Bazzite部署指南.md)(下载 → 校验 → 建机 → 安装 → 直通 → Steam 库) |
| 遥控开关虚拟机 | [Flirc遥控开关机.md](Flirc遥控开关机.md)(Flirc → triggerhappy → PVE API) |
| 组合接入直通设备 | [scripts/attach-all.sh](scripts/attach-all.sh)(显卡整卡含同槽音频 + USB + 盘 + 自启) |

通用流程:**宿主机准备 → 建机脚本(不挂直通)→ noVNC 安装系统 → 关机后 `attach-all.sh` 接入 → 冷启动生效**。

## 仓库结构

```text
.
├── README.md
├── PCIe直通.md                      # 显卡 + 整盘/SATA 控制器直通
├── Xbox直通.md                      # USB 直通 + Xbox 适配器案例
├── Flirc遥控开关机.md                # 宿主侧遥控电源管理
├── Bazzite部署指南.md                # Bazzite Deck 游戏虚拟机
├── Windows10-11虚拟机部署指南.md      # Windows 部署(脚本 + Web 界面)
├── scripts/
│   ├── *.sh                         # 建机/直通/体检/Flirc 脚本,见「脚本」表
│   └── lib/                         # 公共函数:common.sh / pci.sh / store.sh
├── tests/run-tests.sh               # 无 PVE 依赖的纯函数与 mock 集成测试
└── .github/workflows/ci.yml         # CI:语法检查 + ShellCheck + 测试
```

## 文档

| 文档 | 说明 |
| --- | --- |
| [PCIe直通.md](PCIe直通.md) | 显卡 GPU / 整盘 / SATA 控制器直通:宿主一次性准备、IOMMU 核对、挂载、**回退维护法**、排错 |
| [Xbox直通.md](Xbox直通.md) | USB 设备直通通用姿势(Xbox 无线适配器完整案例,含 Linux xone 驱动深度排错) |
| [Flirc遥控开关机.md](Flirc遥控开关机.md) | 宿主侧遥控开关虚拟机:电视遥控器 → Flirc → triggerhappy → PVE API(单键 toggle) |
| [Bazzite部署指南.md](Bazzite部署指南.md) | Bazzite Deck 游戏虚拟机全流程:下载 → 校验 → 建机 → 安装 → 直通 → 客机初始化 → Steam 库 |
| [Windows10-11虚拟机部署指南.md](Windows10-11虚拟机部署指南.md) | Windows 10/11 部署全流程:脚本建机 + Web 界面建机(§12)+ 直通 + 收尾排错 |

## 脚本

| 脚本 | 用途 |
| --- | --- |
| [attach-all.sh](scripts/attach-all.sh) | 直通组合接入:显卡整卡(同槽音频自动合并)+ USB + 直通盘 + `vga none` + 开机自启;预检 + 失败自动回滚 |
| [attach-gpu.sh](scripts/attach-gpu.sh) | GPU / 音频 attach / detach 原语;同卡同槽合并为整卡 `hostpci`(不带 `.function`),detach 兼容整卡条目 |
| [attach-usb.sh](scripts/attach-usb.sh) | USB 设备(VID:PID)attach / detach 原语 |
| [attach-disk.sh](scripts/attach-disk.sh) | 整盘(by-id)attach / detach 原语 |
| [bazzite-download.sh](scripts/bazzite-download.sh) | Bazzite Deck ISO 下载 + 实时 SHA256 校验(断点续传) |
| [bazzite-deploy.sh](scripts/bazzite-deploy.sh) | 创建 Bazzite Deck VM(q35 / OVMF / ostype l26) |
| [bazzite-init.sh](scripts/bazzite-init.sh) | Bazzite 客机内初始化:直通盘格式化/挂载、fstab、sshd、Steam 权限 |
| [win11-htpc-deploy.sh](scripts/win11-htpc-deploy.sh) | Windows 建机(OVMF / Secure Boot / TPM 2.0),用于直通/HTPC |
| [win10-11-deploy.sh](scripts/win10-11-deploy.sh) | Windows 10/11/LTSC RDP 建机(无直通) |
| [doctor.sh](scripts/doctor.sh) | PVE 宿主机直通环境只读体检(IOMMU/vfio/存储/VM 配置/备份;`--vmid N`) |
| [flirc-remote-power.sh](scripts/flirc-remote-power.sh) | 宿主侧遥控开关机(Flirc → triggerhappy → PVE API;凭据从 `/etc/flirc-remote-power.conf` 读取) |
| [lib/common.sh](scripts/lib/common.sh) | 公共函数:日志/root 校验/VM 上下文/conf 备份/其他 VM 枚举 |
| [lib/pci.sh](scripts/lib/pci.sh) | PCI BDF 归一化、整卡/功能号匹配、hostpci 选项保留 |
| [lib/store.sh](scripts/lib/store.sh) | 存储根路径解析、活动存储行查询 |

## 示例环境(作者实测,仅参考)

下表是作者个人主机的实测环境,**不是部署要求**;各文档中的硬件 ID、PCI 地址、磁盘 by-id 与参数请用本机 `lspci -nn` / `lsblk` 实测替换,勿照抄。

| 项目 | 配置 |
| --- | --- |
| 虚拟化平台 | Proxmox VE 9.2(单节点) |
| CPU | Intel Core i3-12100(Intel IOMMU) |
| 显卡(直通) | AMD Radeon RX 6650 XT(`1002:73ef`,PCIe 03:00.0;同卡音频 `1002:ab28` 03:00.1) |
| 数据盘(直通) | WD Blue 1TB(`ata-WDC_WD10EZEX-08WN4A0`)整盘直通 |
| USB(直通) | Xbox 无线适配器 `045e:02fe`;Flirc 红外接收器(宿主侧遥控开关机) |
| BIOS | VT-d、Above 4G Decoding、ErP Ready |
| VMID 约定 | Bazzite = **100**,Windows = **200** |

## 约定

- **冷启动**:USB / PCI 直通配置改动后必须**完全关机再开机**,重启不生效。
- **干跑**:所有脚本支持 `--dry-run`;自动化 `--yes` 需同时给 `--expect-name` 防止 VMID 手误。
- **按实测替换**:文档中的硬件 ID、PCI 地址、`by-id` 盘符以本机 `lspci` / `lsblk` 为准。
- **脚本位置**:可 `curl` 到宿主 `/root/scripts/` 使用;脚本会 `source` 同目录 `lib/common.sh`(GPU 还需 `lib/pci.sh`,建机/下载还需 `lib/store.sh`),**必须保持 `scripts/lib/` 相对结构**。例如:
  ```bash
  mkdir -p /root/scripts/lib && cd /root/scripts
  for f in lib/common.sh lib/pci.sh lib/store.sh attach-all.sh attach-gpu.sh attach-usb.sh attach-disk.sh doctor.sh; do
    curl -fL --retry 3 --connect-timeout 15 -o "$f.tmp" "https://raw.githubusercontent.com/venusir/pve/main/scripts/$f" \
      && bash -n "$f.tmp" && mv -f "$f.tmp" "$f"
  done
  chmod +x /root/scripts/*.sh
  ```
- **测试**:`bash tests/run-tests.sh`(非 root 会跳过 3 个需要隔离 conf 目录的 mock 集成用例;root 下全量运行)。CI 见 [.github/workflows/ci.yml](.github/workflows/ci.yml)。
- **Flirc 凭据**:不再写入脚本或文档,只放在宿主 `/etc/flirc-remote-power.conf`(root `600`),详见 [Flirc遥控开关机.md](Flirc遥控开关机.md) §6。
