# PVE PCIe 直通通用指南(显卡 / 整盘 / SATA 控制器)

> 通用性:与客户机系统无关(Windows / Linux 发行版均适用)
> **脚本化**:显卡挂载/回退用 [scripts/attach-gpu.sh](scripts/attach-gpu.sh)(attach|detach;`--yes`/`--expect-name`,自动检测 vfio 显示设备,音频优先同总线 `.1`(非 .1 布局用 `--audio-id`/`--audio-addr`),**同卡同槽自动合并为一条不带 `.function` 的整卡 `hostpci`** 并清理旧独立音频行,保留 `romfile=` 等旧选项,detach 按 PCI 地址且设备缺失可回退);整盘挂载/移除用 [scripts/attach-disk.sh](scripts/attach-disk.sh)(attach|detach;`--yes`/`--expect-name`,自动把 `/dev/sdX` 解析为 by-id,`--dry-run` 不提问,挂载/holder/系统盘守卫;设备缺失可 `--scsi-index` detach)
> 示例环境:见 [README.md](README.md)(作者实测,仅参考);命令中的 GPU/音频 ID、PCI 地址与磁盘 by-id 请按 `lspci -nn` / `lsblk` 替换
> 关联:USB 设备直通见 [Xbox直通.md](Xbox直通.md)
>
> **前置条件**:显卡直通前必须先完成 §1.2 的 VFIO/IOMMU 宿主配置,使 `lspci -nnk` 中目标显卡显示 `Kernel driver in use: vfio-pci`;否则 `attach-gpu.sh` 会报“未检测到 vfio-pci 显示设备”(可先用 `--skip-gpu` 验证其他组件)。

---

## 一、显卡直通

### 1.1 原理与前提

- 显卡通过 **VFIO** 从宿主剥离、整体交给虚拟机独占
- 虚拟机必须 **q35 机型**(PCIe 直通必需),Windows 11 另需 OVMF(UEFI)+ TPM(见 Windows 部署指南)
- `x-vga=1` + 显示置 none 时,显卡成为虚拟机唯一显示输出,画面走物理接口(HDMI/DP)

### 1.2 前置准备:宿主机一次性配置(必须先完成)

> 这一步是直通的**前置条件**,必须在运行 `attach-gpu.sh` / `attach-all.sh` 之前完成。判断标准:`lspci -nnk` 中目标显卡显示 `Kernel driver in use: vfio-pci`。

```bash
# 1) BIOS:开启 IOMMU(VT-d / SVM)、Above 4G Decoding(大显存卡常见前提);可选 ErP

# 2) 内核参数(/etc/default/grub → update-grub → 重启)
#    GRUB_CMDLINE_LINUX_DEFAULT 追加(按 CPU 平台二选一):
#    Intel: intel_iommu=on iommu=pt initcall_blacklists=sysfb_init nomodeset
#    AMD:   amd_iommu=on   iommu=pt initcall_blacklists=sysfb_init nomodeset

# 3) 查 PCI 地址与 ID(以实测为准,别抄示例)
lspci -nnk | grep -iE 'VGA|Audio'
#    - PCI 地址:行首(如 03:00.0 / 03:00.1),给 --gpu / hostpci 用
#    - GPU ID / 音频 ID:行尾的 `[vendor:device]`(形如 `[vvvv:dddd]`),给 `vfio-pci ids=` 用
#    - 不要取中间的 [0300]/[0403]:那是设备类码,不是 ID
#    - 显卡与音频通常同地址前缀、功能 .0/.1;按地址对应,别误用主板音频
#    示例(仅为格式说明,ID 用占位符):
#      03:00.0 VGA compatible controller [0300]: ... [<GPU ID>]
#      03:00.1 Audio device [0403]: ... [<音频 ID>]
#      → GPU ID=<GPU ID>,音频 ID=<音频 ID>,PCI 地址=03:00.0
#    - 多块显卡时先按地址/型号确定目标,再用 lspci -nnk -s <地址> 单独核对
#    - 并非所有显卡都有音频功能:没有对应音频就只填 GPU ID

# 4) VFIO 绑定(把上一步查到的 ID 填进来;GPU ID 必填,音频 ID 按实际存在与否)
echo "options vfio-pci ids=<GPU ID>[,<音频 ID>]" > /etc/modprobe.d/vfio.conf
echo -e "vfio\nvfio_iommu_type1\nvfio_pci" >> /etc/modules
update-initramfs -u -k all && reboot

# 5) 验证
dmesg | grep -i -e DMAR -e IOMMU | head -3      # IOMMU enabled(Intel DMAR;AMD 亦会有 AMD-Vi)
ls /sys/kernel/iommu_groups/ | wc -l
lspci -nnk -s <GPU 地址>                          # Kernel driver in use: vfio-pci
```

**逐项就绪检查(全部通过再运行 `attach-gpu.sh` / `attach-all.sh`)**

> 尖括号 `<...>` 是占位符,执行前替换为实际值(如 `03:00.0`);原样粘贴会被 bash 当成重定向符。

```bash
# 1) IOMMU 参数与分组
cat /proc/cmdline | grep -oE 'intel_iommu=on|amd_iommu=on|iommu=pt'
ls /sys/kernel/iommu_groups/ | wc -l              # 期望 >0

# 2) 显卡/音频的当前驱动(关键;行尾 [vendor:device] 即 GPU/音频 ID)
lspci -nnk | grep -A3 -iE 'VGA|Display|Audio'
#    目标设备应为 Kernel driver in use: vfio-pci;若为 amdgpu/nvidia/i915,回到上面的绑定步骤

# 3) vfio 模块与绑定
lsmod | grep vfio
ls -l /sys/bus/pci/drivers/vfio-pci/              # 应有目标设备的 0000:xx:xx.x 链接

# 4) 目标显卡的 IOMMU 组(把地址换成实际值)
GROUP=$(basename "$(readlink /sys/bus/pci/devices/0000:<GPU 地址>/iommu_group)")
echo "group=$GROUP"
ls /sys/kernel/iommu_groups/$GROUP/devices/

# 5) 是否被其他 VM 占用(无输出=未占用)
grep -rn 'hostpci' /etc/pve/qemu-server/

# 6) VM 配置
qm config <vmid> | grep -E '^(hostpci|vga|machine|bios|scsihw)'
```

判读:

- **1**:`intel_iommu=on` / `amd_iommu=on` 与 `iommu=pt` 都在;IOMMU 分组数 > 0。
- **2/3**:目标 GPU(及音频,若有)为 `vfio-pci`,且 `/sys/bus/pci/drivers/vfio-pci/` 有对应链接。
- **4**:组内只有目标设备(可含 PCIe 根端口);混入 NVMe/网卡等宿主关键设备时,换插槽或评估 ACS。
- **5/6**:没有其他 VM 占用;`machine: q35`、`hostpciN` 存在、主显卡时 `vga: none`(Windows 另需 `bios: ovmf`)。

脚本自检:

```bash
bash attach-all.sh --vmid <vmid> --dry-run
# GPU 尚未就绪时可先跳过:--skip-gpu
# 若 lspci 已是 vfio-pci 但脚本仍报未检测到:
bash -x scripts/attach-gpu.sh --vmid <vmid> --dry-run 2>&1 | tail -40
```

### 1.3 IOMMU 分组核对

```bash
ls -l /sys/kernel/iommu_groups/*/devices/ | grep '<GPU 地址前缀>'
```

- **同组设备必须整体直通**(否则无法启动或设备异常)
- 显卡 + 音频同卡常分属相邻独立组(如 10/11)——各自单设备时**可分别直通**,互不牵连;但挂给**同一 VM** 时仍应写成一条不带 `.function` 的整卡 `hostpci`(见下节,Linux 客机 HDMI 音频需要二者处于同一虚拟 PCI 总线)
- 并非所有显卡都有音频功能,音频也不一定在同总线 `.1`;以 `lspci -nn` 实际输出为准,没有音频就只直通显卡
- 组内混入宿主设备(网卡等)时需 `pcie_acs_override=downstream`(不推荐,先换插槽)

### 1.4 挂载到虚拟机(关机状态)

```bash
# hostpciN 用空闲槽位(attach-gpu.sh 会自动选);下面以 hostpci0 为例
# 注意:hostpci 填的是 PCI 地址(如 03:00.0 或整卡槽位 03:00),不是 [vendor:device] ID
# 同卡音频与 GPU 同槽(如 03:00.0 GPU + 03:00.1 音频)时用“整卡”条目:地址不带 .function
# (= GUI 的 All Functions;QEMU 把整卡放进同一虚拟 PCI 总线,Linux 客机 HDMI 音频绑定/ELD 必须如此)
qm set <vmid> -hostpci0 <GPU 同槽地址,如 0000:03:00>,pcie=1,x-vga=1
# 只有音频位于另一个槽位(不是该 GPU 的同槽功能)时才单独加一条,地址以 lspci 为准:
# qm set <vmid> -hostpci1 <音频地址>,pcie=1
# 画面完全交给直通卡
qm set <vmid> -vga none
```

> **⚠️ 不要把同卡 GPU/音频拆成两条 `hostpci`**:PVE 会把它们放入不同的虚拟 PCI 总线,Bazzite 等 Linux 客机内 `snd_hda_intel` 的 HDMI 驱动要求 HDA 与显卡同一 bus 才绑定,拆开后 ELD 全 0、HDMI 只剩不可用 profile 与虚拟输出(Windows 客机不受此限制,但统一整卡即可)。已有分离配置的合并与验证见 [Bazzite部署指南](Bazzite部署指南.md) §8.6、§12。

GUI 等价:硬件 → 添加 → PCI 设备(勾选 PCI-Express / Primary GPU / All Functions)。**⚠️ GUI 编辑框没有「启用」勾选项**,禁用设备 = 移除/重新添加。

### 1.5 客机内驱动与点亮顺序

- **推荐先装驱动再挂卡**:先用标准 VGA 完成系统与驱动安装 → 关机挂卡 → 首次点亮成功率最高
- Windows:装对应厂商驱动(AMD / NVIDIA / Intel);Linux:内核自带(AMD amdgpu / NVIDIA nvidia)
- 挂卡后 **PVE 控制台(noVNC)黑屏 = 正常**,画面在物理输出上

### 1.6 回退维护法(需要 noVNC/虚拟显示时)

```bash
# 回退(等效"临时禁用显卡";hostpciN 以 qm config 实际槽位为准,也可直接用 attach-gpu.sh detach)
qm stop <vmid> && qm set <vmid> -delete <hostpciN> && qm set <vmid> -vga std && qm start <vmid>
# 恢复(同卡音频一起:用同槽地址、不带 .function)
qm stop <vmid> && qm set <vmid> -<hostpciN> <GPU 同槽地址>,pcie=1,x-vga=1 && qm set <vmid> -vga none && qm start <vmid>
```

仅摘显卡保留音频时,QEMU 报 `Cannot reset device ... depends on group N` 警告——**无害,忽略**(复位依赖同卡另一功能,不阻塞运行)。

### 1.7 排错速查

| 现象 | 处理 |
| --- | --- |
| 直通后无画面 | 线插在直通卡物理口(非核显口);电视/显示器输入源;先装驱动再挂卡(§1.5) |
| Linux 客机 HDMI 无声/ELD 全 0 | GPU 与同槽音频被拆成两条 `hostpci`;关机后合并为整卡条目(不带 `.function`,如 `0000:03:00,pcie=1,x-vga=1`)并 `-delete` 旧音频行,冷启动(见 Bazzite 指南 §8.6、§12) |
| 需要回控制台 | 回退法(§1.6) |
| 脚本报“未检测到 vfio-pci 显示设备” | 前置准备未完成,见 §1.2;或先用 `--skip-gpu` 验证其他组件 |
| Windows 显卡 Code 43 | 驱动重装;宿主整机重启一次清复位状态;确认 Above 4G 已开 |
| 二次启动报 vfio reset 失败 | 警告无害;设备异常时宿主重启 |
| 核显/宿主显示异常 | 无头使用,参数中 nomodeset 保留即可 |
| IOMMU 组混杂无法分离 | 换 PCIe 插槽优先;万不得已才试 acs 补丁 |

### 1.8 命令速查

```bash
lspci -nnk | grep -A3 -iE 'VGA|Display'      # 确认 vfio-pci 接管
qm config <vmid> | grep hostpci              # 确认挂载
qm stop <vmid> && qm set <vmid> -<hostpciN> <GPU 同槽地址>,pcie=1,x-vga=1 && qm start <vmid>
```

---

## 二、硬盘直通

### 2.1 两种方式与选型

| 方式 | 适用 | 注意 |
| --- | --- | --- |
| **整盘直通(推荐,常用)** | 数据盘/游戏库盘,宿主不再使用该盘 | 盘以块设备形式直接交给 VM,性能接近原生 |
| SATA 控制器直通 | 盘挂独立控制器(PCIe 扩展卡/HBA)时 | 控制器**不能同时挂宿主系统盘**;一旦直通宿主即失去该控制器全部盘 |

### 2.2 整盘直通步骤

```bash
# 1) 识别目标盘(按型号/容量核对,别选错)
ls -l /dev/disk/by-id/ | grep -v -E 'part|nvme'
lsblk

# 2) 确认盘未被宿主使用(无挂载点、不在宿主存储里)
lsblk -o NAME,MOUNTPOINTS /dev/disk/by-id/<盘>     # MOUNTPOINTS 应为空

# 3) 挂给虚拟机(VM 关机状态)
qm set <vmid> -scsiN /dev/disk/by-id/<盘>           # scsiN 用空闲槽位(attach-disk.sh 自动选)

# 4) 验证
qm config <vmid> | grep scsiN
```

- 用 **by-id 路径**而非 /dev/sdX(盘符会漂移)
- scsiN 编号按序递增,不影响系统盘引导(boot 顺序不含它即可)

### 2.3 SATA 控制器直通(备选)

```bash
lspci -nnk | grep -A3 -i 'SATA'        # 确认控制器地址
qm set <vmid> -<hostpciN> <控制器地址>,pcie=1    # hostpciN 用空闲槽位
```

前提:该控制器只接数据盘、不接宿主系统/引导盘;直通后其下所有盘归 VM。

### 2.4 客户机侧使用

**Windows**:
1. `Win+X` → 磁盘管理 → 新盘若"脱机"先右键**联机**;未初始化 → **初始化 GPT**
2. 未分配空间 → 新建简单卷 → **NTFS** → 分配盘符
3. 若磁盘管理里连盘都不显示 → VM 冷启动一次(重启无效的场合)

**Linux**:
```bash
lsblk                    # 盘以 /dev/vdb 或 sdX 出现
sudo mkfs.ext4 /dev/vdb  # 视需要格式化
sudo mount /dev/vdb /mnt/data
```

### 2.5 ⚠️ 安全要点

1. **数据清空发生在客户机内格式化那一步**——宿主侧操作全程不触碰数据
2. **系统安装/重装时选盘认容量**:直通盘(无分区表)在 Windows 安装器里显示为"未分配",容量明显大于虚拟盘——**别把系统装上去**(区分:虚拟盘容量 vs 直通盘实际容量)
3. 直通盘**宿主不要再挂载/使用**(双写风险)
4. 需回收盘时:VM 关机 → `qm set <vmid> -delete <scsiN>` → 盘回到宿主可用

### 2.6 常见问题

| 现象 | 处理 |
| --- | --- |
| 客户机看不到盘 | VM 冷启动(非重启);确认 scsiN 在 conf;确认盘未被宿主占用 |
| Windows 显示"脱机" | 磁盘管理 → 右键 → 联机 |
| Windows 显示未初始化 | GPT 初始化后新建卷(见 §2.4) |
| 盘符每次变化 | 磁盘管理里固定盘符 |
| 直通 NVMe/SSD 的 TRIM | 直通盘上 Windows 自动处理;整盘直通不影响 |

### 2.7 命令速查

```bash
# 挂载 / 卸载直通盘(scsiN 用空闲槽位)
qm set <vmid> -scsiN /dev/disk/by-id/<盘>
qm set <vmid> -delete <scsiN>

# 控制器直通
qm set <vmid> -<hostpciN> <控制器地址>,pcie=1    # hostpciN 用空闲槽位
```

## 关联文档

- [Windows10-11虚拟机部署指南.md](Windows10-11虚拟机部署指南.md) — 完整 Windows 部署流程
- [Xbox直通.md](Xbox直通.md) — USB 设备直通通用指南
- [Bazzite部署指南.md](Bazzite部署指南.md) — 直通后客户机内使用案例(Steam 额外存储 §10)
