# PVE 笔记与常用脚本

管理**一切与 Proxmox VE(PVE)平台相关的笔记与常用脚本**的个人知识库——收录平台教程、实测经验、踩坑记录与运维方案,以及配套的一键脚本,不绑定某一特定用途。

当前收录的内容以**虚拟化直通与虚拟机部署**为主干:宿主机 **PCIe 显卡 / 硬盘 / USB 直通**的通用指南、**Windows 10/11 与 Bazzite Deck** 虚拟机从建机到接入直通设备的完整部署流程、宿主侧遥控开关机等,其中多数以作者家用主机实测为准。组织方式:**平台与方案文档平铺在仓库根目录,共享脚本统一放 [scripts/](scripts/)**——后续新增主题按同一结构追加即可。

所有脚本均带 `--dry-run` 干跑与确认闸门。

## 实测环境(笔记的参考环境)

下表是作者个人主机,各文档中的命令、硬件 ID 与参数均以此环境**实测为准**;环境不同时按实际情况调整,勿照抄。

| 项目 | 配置 |
| --- | --- |
| 虚拟化平台 | Proxmox VE 9.2(单节点) |
| CPU | Intel Core i3-12100(Intel IOMMU) |
| 显卡(直通) | AMD Radeon RX 6650 XT(`1002:73ef`,PCIe 03:00.0;同卡音频 `1002:ab28` 03:00.1) |
| 数据盘(直通) | WD Blue 1TB(`ata-WDC_WD10EZEX-08WN4A0`)整盘直通 |
| USB(直通) | Xbox 无线适配器 `045e:02fe`;Flirc 红外接收器(宿主侧遥控开关机) |
| BIOS | VT-d、Above 4G Decoding、ErP Ready |
| VMID 约定 | Bazzite = **100**,Windows = **200** |

## 通用基础(平台级文档,与客户机无关)

首次接触直通先读这三份——所有客户机部署指南均以此为前置:

| 文件 | 说明 |
| --- | --- |
| [PCIe直通.md](PCIe直通.md) | 显卡 GPU 与整盘/SATA 控制器直通通用指南:宿主一次性准备 / IOMMU 核对 / 挂载 / **回退维护法** / 排错 |
| [Xbox直通.md](Xbox直通.md) | USB 设备直通通用姿势(Xbox 无线适配器完整案例,含 Linux xone 驱动深度排错) |
| [Flirc遥控开关机.md](Flirc遥控开关机.md) | 宿主侧遥控开关虚拟机通用方案:电视遥控器 → Flirc → triggerhappy → PVE API(单键 toggle) |

## 目录结构

**约定**:平台/方案文档平铺根目录;跨文档共享的脚本统一放 [scripts/](scripts/) 并保持 ASCII 文件名,便于 raw URL 直接 `curl`。

| 文件 | 说明 |
| --- | --- |
| [README.md](README.md) | 本索引:实测环境、文档结构、两阶段部署模型 |
| [PCIe直通.md](PCIe直通.md) | 显卡 + 整盘/SATA 控制器直通通用指南 |
| [Xbox直通.md](Xbox直通.md) | USB 设备直通通用指南 + Xbox 适配器案例(Linux xone 排错) |
| [Flirc遥控开关机.md](Flirc遥控开关机.md) | 宿主侧遥控开关虚拟机(Flirc + triggerhappy + PVE API) |
| [Bazzite部署指南.md](Bazzite部署指南.md) | Bazzite Deck 游戏虚拟机全流程:下载 → 校验 → 建机 → 安装 → 直通 → 客机初始化 → Steam 库 |
| [Windows10-11虚拟机部署指南.md](Windows10-11虚拟机部署指南.md) | Windows 10/11 部署全流程:脚本建机 + Web 界面建机(附录)+ 直通 + 收尾排错 |
| [scripts/](scripts/) | 共享脚本:`attach-*` 直通原语与组合;`bazzite-download/deploy/init`;`win11-htpc-deploy` / `win10-11-deploy` 建机 |

## 两阶段部署模型

已收录的虚拟机部署统一走同一套可复用流水线:

1. **阶段 A(宿主,一键脚本建机)**——[scripts/win11-htpc-deploy.sh](scripts/win11-htpc-deploy.sh) 或 [scripts/win10-11-deploy.sh](scripts/win10-11-deploy.sh)(RDP 无直通)/ [scripts/bazzite-deploy.sh](scripts/bazzite-deploy.sh)(Bazzite 先跑 [scripts/bazzite-download.sh](scripts/bazzite-download.sh) 下载并校验 ISO):q35/OVMF/VirtIO 全参数创建 VM(Windows 另含 Secure Boot + TPM 2.0),**不挂任何直通**;
2. **noVNC 安装系统**(指南对应章节;Windows 需在安装器里加载 `vioscsi` 驱动);
3. **阶段 B(宿主,VM 关机后)**——[scripts/attach-all.sh](scripts/attach-all.sh) 一次接入显卡/音频/USB/直通盘并设开机自启。PCIe 直通**必须冷启动**生效;需要 noVNC 维护时用原语 `detach` **回退摘卡**即可。

> 完整命令见各指南的「快速开始」/「命令速查」章节,不在顶层重复。
