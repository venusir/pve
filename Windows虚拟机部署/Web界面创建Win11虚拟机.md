# PVE 中文 Web 界面创建 Windows 11 虚拟机(RDP 专用)

> 存档日期:2026-11-04
> 适用:Proxmox VE 8.x/9.x 中文界面;Windows 11 远程桌面(RDP),不直通显卡
> 配置对齐:[win10-11-deploy.sh](win10-11-deploy.sh)(q35 / OVMF / Secure Boot / TPM 2.0 / VirtIO SCSI / 8G / 4 核 / 128G)
> 关联:[Windows10-11虚拟机部署指南.md](Windows10-11虚拟机部署指南.md) — 脚本建机、Windows 安装与系统配置全流程

---

## 1. 总览

```text
准备 ISO(§2) → 创建虚拟机向导(§3) → 创建后补光驱/代理/引导(§4)
  → 开机装系统(见指南 §5–§6)
```

- 本文只用 PVE Web 界面,不依赖脚本;配置与 `win10-11-deploy.sh --ostype win11` 的 RDP 方案一致。
- 界面名称以**中文**为准,括号内为英文原名;不同 PVE 小版本文案可能略有差异,以括号内英文为准。
- 范围到虚拟机创建完成、准备开机安装为止;Windows 安装、VirtIO 驱动、OOBE、RDP 开启见指南 §5–§6。

## 2. 前置准备

### 2.1 两个 ISO

| ISO | 用途 | 获取 |
| --- | --- | --- |
| Windows 11 安装镜像 | 安装系统 | 微软官网下载 ISO(不要 Media Creation Tool);RDP 主机需**专业版/企业版** |
| `virtio-win.iso` | 安装时加载 VirtIO 磁盘/网卡驱动 | `https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso` |

> Win11 家庭版没有远程桌面主机功能;需要 RDP 就直接用专业版/企业版镜像。

### 2.2 上传到 ISO 存储

1. 界面方式:`数据中心 (Datacenter) → 节点 → local → ISO 映像 (ISO Images) → 上传 (Upload)`。
2. **⚠️ 大文件不要用浏览器上传**(容易卡在 100%):scp 直传后回界面刷新:

```powershell
scp .\Win11_25H2_Chinese_Simplified_x64.iso root@<PVE-IP>:/var/lib/vz/template/iso/
scp .\virtio-win.iso root@<PVE-IP>:/var/lib/vz/template/iso/
```

3. 回到 `ISO 映像` 列表点刷新;看不到就重开页面。
4. 若存储没有 ISO 内容类型:`数据中心 → 存储 (Storage) → 选中存储 → 编辑 (Edit) → 内容 (Content)` 勾选 `ISO 映像`。

### 2.3 建机配置总表

| 配置项 | 目标值 |
| --- | --- |
| VM ID / 名称 | `200` / `win11-rdp` |
| 客户机类型 | Windows 11/2022/2025 |
| 机型 / 固件 | q35 / OVMF (UEFI) |
| EFI 磁盘 | 启用,勾选「预注册密钥」(Secure Boot) |
| TPM | 启用,版本 2.0 |
| SCSI 控制器 | VirtIO SCSI single |
| 系统盘 | SCSI,128 GiB,勾选 IO 线程 |
| CPU / 内存 | 1 插槽 × 4 核心,类型 host / 8192 MiB |
| 网卡 | VirtIO (半虚拟化),桥接 `vmbr0` |
| 显卡 | 默认(std) |
| QEMU 客户机代理 | 启用 |
| 第二光驱 | `virtio-win.iso` |

## 3. 创建虚拟机向导

### 3.1 打开向导

`Web UI → 数据中心 (Datacenter) → 你的节点 → 右上角「创建虚拟机 (Create VM)」`

向导共 7 页:`常规 (General) → 操作系统 (OS) → 系统 (System) → 磁盘 (Disks) → CPU → 内存 (Memory) → 网络 (Network) → 确认 (Confirm)`。

### 3.2 常规 (General)

| 项 | 填写 |
| --- | --- |
| 节点 (Node) | 当前节点 |
| VM ID | `200`(被占用就选下一个空闲 ID;脚本默认 200 起自动顺延) |
| 名称 (Name) | `win11-rdp`(脚本默认 `win-rdp`,可自定) |
| 资源池 (Resource Pool) | 留空 |

### 3.3 操作系统 (OS)

- 选「使用 CD/DVD 光盘映像文件 (iso) (Use CD/DVD disc image file)」。
- 存储 (Storage):`local`
- ISO 映像 (ISO image):Win11 镜像
- 客户机操作系统 (Guest OS):
  - 类型 (Type):`Windows`
  - 版本 (Version):`11/2022/2025`
- 若本页出现「为 VirtIO 驱动添加额外驱动器 (Add additional drive for VirtIO drivers)」:**勾选**,存储选 `local`,ISO 选 `virtio-win.iso`。没有该选项就建完后手动加(§4.1)。

> 版本下拉只有 `Windows 10/2016/2019` 时先选它,建完后执行 `qm set 200 -ostype win11` 修正。

### 3.4 系统 (System)

| 项 | 填写 | 说明 |
| --- | --- | --- |
| 显卡 (Graphic card) | 默认 (Default) | 即 `vga std`;RDP 不需要 GPU |
| 机型 (Machine) | `q35` | 与脚本一致;也是后续 PCIe 直通的前提 |
| 固件 (Firmware) | `OVMF (UEFI)` | Win11 必须 UEFI;Secure Boot 依赖它 |
| SCSI 控制器 (SCSI Controller) | `VirtIO SCSI single` | 对应脚本 `scsihw: virtio-scsi-single` |
| 添加 EFI 磁盘 (Add EFI Disk) | **勾选** | EFI 存储选 `local-lvm`(与磁盘同存储) |
| 预注册密钥 (Pre-Enroll keys) | **勾选** | 预置 Secure Boot 密钥,只在建 EFI 盘时可勾 |
| 添加 TPM (Add TPM) | **勾选** | TPM 存储选 `local-lvm`,版本 `2.0` |
| QEMU 客户机代理 | 有勾选框就勾 | 没有就建完后在「选项」里开(§4.2) |

> **⚠️ 这一页决定 Win11 能不能装:** q35 + OVMF + TPM 2.0 + Secure Boot 预注册密钥缺一不可。忘勾 TPM,安装器会报「这台电脑无法运行 Windows 11」;忘勾预注册密钥,之后开 Secure Boot 往往要删 EFI 盘重来。
>
> 个别版本把 Secure Boot 做进固件下拉(如「OVMF (UEFI) with pre-enrolled keys」),有就选它。

### 3.5 磁盘 (Disks)

| 项 | 填写 | 说明 |
| --- | --- | --- |
| 总线/设备 (Bus/Device) | `SCSI` | 控制器已在系统页选 VirtIO SCSI single |
| 存储 (Storage) | `local-lvm`(或你的 VM 存储) | 与脚本自动检测一致 |
| 大小 (Size) | `128` GiB | Win11 最低 64 GiB;脚本默认 128 |
| 缓存 (Cache) | 默认(无缓存) (Default) | 与脚本一致 |
| 丢弃 (Discard) | 不勾 | 需要 TRIM 再开 |
| 高级 → IO 线程 (IO thread) | **勾选** | 对应脚本 `iothread=1` |
| SSD 仿真 (SSD emulation) | 可选 | 不勾不影响 RDP |

### 3.6 CPU

| 项 | 填写 |
| --- | --- |
| 插槽 (Sockets) | `1` |
| 核心 (Cores) | `4` |
| 类型 (Type) | `host` |
| 启用 NUMA (Enable NUMA) | 不勾(单路小机器) |

> `host` 性能最好,与脚本 `--cpu host` 一致;代价是跨不同 CPU 型号的宿主无法在线迁移。

### 3.7 内存 (Memory)

| 项 | 填写 |
| --- | --- |
| 内存 (Memory) | `8192` MiB |
| 最小内存 (Minimum memory) | 保持默认 |
| 气球设备 (Ballooning Device) | 默认保留 |

> Win11 最低 4 GiB;RDP 办公 8 GiB 起步。脚本默认 8192,未做特殊 balloon 配置,界面默认值即可。

### 3.8 网络 (Network)

| 项 | 填写 | 说明 |
| --- | --- | --- |
| 桥接 (Bridge) | `vmbr0` | 与脚本自动检测一致 |
| 模型 (Model) | **`VirtIO (半虚拟化)`** | 向导默认是 e1000,必须改 |
| VLAN 标签 (VLAN tag) | 留空 | 有划分再填 |
| 防火墙 (Firewall) | 不勾 | 需要 PVE 防火墙再开 |

> 网卡模型选错(如默认 e1000)装完可能无网或需要额外驱动;VirtIO 对应脚本的 `net0: virtio`。

### 3.9 确认 (Confirm)

- 核对摘要:`q35` / `OVMF` / TPM / EFI / VirtIO SCSI / 8192 MiB / 4 核心 / VirtIO 网卡 / Win11 ISO。
- **不要勾「创建后启动 (Start after created)」**——先补 virtio-win 光驱和启动顺序再开机(勾了也能补救,只是要多关机一次)。
- 点「完成 (Finish)」。

## 4. 创建后的 GUI 补充配置

### 4.1 添加 virtio-win 第二光驱

`选中 VM → 硬件 (Hardware) → 添加 (Add) → CD/DVD 驱动器 (CD/DVD Drive)`

| 项 | 填写 |
| --- | --- |
| 总线/设备 (Bus/Device) | `IDE 0`(IDE 2 已被 Windows ISO 占用) |
| 存储 (Storage) | `local` |
| ISO 映像 (ISO image) | `virtio-win.iso` |

点「创建 (Create)」。若 OS 页已自动添加,跳过。

> 若 IDE 0 不可用,选其他空闲 IDE/SATA 位置即可,但后面设置启动顺序时设备名会随之变化。

### 4.2 启用 QEMU 客户机代理

`选项 (Options) → QEMU 客户机代理 (QEMU Guest Agent) → 编辑 (Edit) → 勾选「使用 QEMU 客户机代理」→ 确定`

> 系统页已有勾选框的版本跳过此步。

### 4.3 设置启动顺序(安装阶段)

`选项 (Options) → 启动顺序 (Boot Order) → 编辑 (Edit)`

- 勾选 `ide2`(Windows ISO)和 `scsi0`。
- 把 `ide2` 拖到最上面(第一启动项)。
- 确定。

> 这样开机才会出现「Press any key to boot from CD...」。装完系统后改回 `scsi0` 第一并移除安装 ISO(§7)。

### 4.4 启动并进入安装

- 右上角「启动 (Start)」。
- 「控制台 (Console)」→ noVNC。
- 后续安装步骤见[指南](Windows10-11虚拟机部署指南.md) §5–§6:
  - 磁盘不可见时从 virtio-win 光驱加载 `vioscsi\w11\amd64`;
  - OOBE 卡联网用 `Shift+F10` 处理;
  - 装完运行 `virtio-win-gt-x64.msi`,再开 RDP。

## 5. 核对建机结果

硬件列表应能看到:

- 内存 `8192 MiB`、处理器 `4`
- BIOS `OVMF (UEFI)`、显示 `std`、机型 `q35`
- SCSI 控制器 `VirtIO SCSI single`
- 硬盘 `scsi0` 128 GiB,带 IO 线程
- CD/DVD `ide2` = Win11 ISO;CD/DVD `ide0` = virtio-win
- EFI 磁盘(预注册密钥)、TPM 状态 2.0
- 网络设备 `virtio`

或在 PVE shell 核对:

```bash
qm config 200 | grep -E '^(agent|bios|boot|cores|cpu|efidisk0|ide[0-9]|machine|memory|name|net0|ostype|scsi0|scsihw|tpmstate0|vga)'
```

预期类似:

```text
agent: 1
bios: ovmf
boot: order=ide2;scsi0
cores: 4
cpu: host
efidisk0: local-lvm:vm-200-disk-0,efitype=4m,pre-enrolled-keys=1,size=4M
ide0: local:iso/virtio-win.iso,media=cdrom
ide2: local:iso/Win11.iso,media=cdrom
machine: q35
memory: 8192
name: win11-rdp
net0: virtio=XX:XX:XX:XX:XX:XX,bridge=vmbr0
ostype: win11
scsi0: local-lvm:vm-200-disk-1,iothread=1,size=128G
scsihw: virtio-scsi-single
tpmstate0: local-lvm:vm-200-disk-2,size=4M,version=v2.0
vga: std
```

> 磁盘编号(disk-0/1/2)和 ide 顺序可能因操作顺序不同,只要关键项在位即可。

## 6. 易错点

| # | 易错点 | 后果 | 处理 |
| --- | --- | --- | --- |
| 1 | 预注册密钥未勾 | Secure Boot 无密钥,后补通常要重建 EFI 盘 | 建机时一次勾对 |
| 2 | 未添加 TPM 2.0 | Win11 安装器拒绝安装 | 关机后 `硬件 → 添加 → TPM 状态`;装到一半需回退 |
| 3 | 客户机类型不是 win11 | 少一些 Hyper-V 优化 | `qm set 200 -ostype win11` |
| 4 | 网卡模型用默认 e1000 | 装完可能无网或需额外驱动 | 建机时改 `VirtIO (半虚拟化)` |
| 5 | 只挂 Windows ISO | 安装器看不到硬盘 | 加第二光驱 virtio-win,安装时加载 `vioscsi\w11\amd64` |
| 6 | 启动顺序 CD 不在首位 | 进 UEFI Shell 或无启动项 | 启动顺序里 `ide2` 排第一 |
| 7 | 浏览器上传大 ISO 卡 100% | 上传失败/卡住 | scp 到 `/var/lib/vz/template/iso/` 后刷新 |
| 8 | 勾了创建后启动但没挂 virtio 光驱 | 开机进安装器但看不到盘 | 关机 → 加光驱 → 开机;不影响正确性 |
| 9 | ISO 存储未启用 ISO 内容类型 | 向导里看不到 ISO | `数据中心 → 存储 → 编辑 → 内容` 勾选 ISO 映像 |
| 10 | 使用 Win11 家庭版 | 没有 RDP 主机 | 换专业版/企业版镜像 |

## 7. 命令速查

```bash
# 核对关键配置
qm config 200 | grep -E '^(agent|bios|boot|cores|cpu|efidisk0|ide[0-9]|machine|memory|name|net0|ostype|scsi0|scsihw|tpmstate0|vga)'

# 客户机类型选错时修正
qm set 200 -ostype win11

# 安装完成后:摘安装 ISO、改回硬盘引导
qm set 200 -delete ide2
qm set 200 -boot order=scsi0

# virtio-win 光驱不再需要时也可摘掉
qm set 200 -delete ide0
```

## 关联文档

- [Windows10-11虚拟机部署指南.md](Windows10-11虚拟机部署指南.md) — 脚本建机 + Windows 安装/系统配置全流程
- [win10-11-deploy.sh](win10-11-deploy.sh) — 本文配置对齐的 RDP 专用建机脚本
- [README.md](README.md) — 本目录索引与快速开始
- [显卡直通](../显卡直通.md) / [硬盘直通](../硬盘直通.md) — 后续需要直通时的通用指南
- [Proxmox VE 中文文档:虚拟机配置](https://pve-doc-cn.readthedocs.io/zh-cn/latest/chapter_virtual_machines/vmsetting.html) — `boot` / `agent` 等参数说明
