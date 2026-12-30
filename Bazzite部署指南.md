# PVE 部署 Bazzite Deck 游戏虚拟机(显卡/硬盘/手柄直通)

> 存档日期:2026-11-28(脚本重构 + 当日实机经验版;原 Bazzite 游戏机 2026-06 部署、2026-09 退役)
> 适用:Proxmox VE 8.x/9.x;**KVM 全虚拟化**(非 LXC——Bazzite 是完整桌面 OS,共享宿主内核的容器无法承载,显卡独占直通亦仅 KVM 支持)
> 示例环境:见 [README.md](README.md)(作者实测,仅参考);命令中的 GPU/音频 ID、PCI 地址与磁盘 by-id 请用 `lspci -nn` / `lsblk` 替换
> 版本:Bazzite **Deck 游戏版**(`bazzite-deck-stable-live-amd64.iso`,gamescope 手柄优先)
> 关联:[README.md](README.md) · [PCIe直通](PCIe直通.md) · [Xbox直通](Xbox直通.md)

> **实机经验速览(2026-11-28)**
> - **宿主**:GPU/音频必须已由 `vfio-pci` 接管;`qm start` 可能出现 `failed to reset PCI device ... trying to continue`,首次启动通常可忽略(§8.6)。
> - **HDMI 音频**:GPU 与同槽音频必须**整卡一条 `hostpci`**(地址不带 `.function`,如 `0000:03:00,pcie=1,x-vga=1`);拆成两条会让 Bazzite 客机 HDMI 无 ELD、仅剩虚拟输出(§8.6、§12)。
> - **会话**:切桌面/游戏模式用 `steamos-session-select plasma|gamescope`,**不要 `sudo`**(否则报 `/run/user/0/bus`);`desktop` 是 SteamOS 写法,在 Bazzite 会报 `Unrecognized session`(§7.2)。
> - **客机**:直通盘若原有分区(BitLocker 等),`bazzite-init.sh` 会整盘格式化,**先备份**(§9.2)。
> - **Steam 库**:Game Mode 不提供自定义路径;无键鼠/不想切桌面时用**完整百分号编码**的 `steam://addlibraryfolder`(§10.4)。
> - **Xbox**:新版 xone 的路径可能是 `/sys/bus/usb/drivers/xone-dongle/`,不一定是 `/sys/class/xone/`(§9.4)。
> - **电源**:直通机不要用睡眠,用**关机**;再开用 PVE UI / `qm start` / Flirc(§11.1)。

```text
下载(§2)→ 校验(§3)→ 宿主就绪(§4)→ 建机(§5)→ noVNC 安装(§6)
  → 首启/会话/SSH(§7)→ 直通接入(§8)→ 客机初始化(§9)
  → Steam 库(§10)→ 电源/日常(§11)→ 排错/速查(§12-§13)
```

---

## 1. 方案说明

- 目标:客厅/电视旁的 Bazzite 游戏虚拟机——直通显卡出画面、Xbox 手柄无线游玩、直通数据盘作为 Steam 游戏库
- **画面承载**:Bazzite 官方仅支持"物理显示器"或 **HDMI/DP 假负载**(虚拟显示驱动不受支持)。本方案以**电视物理直连**为主;若需电视关闭时串流,买一个 HDMI 假负载插在直通显卡上即可
- **显卡驱动**:Bazzite 镜像自带对应驱动(AMD: amdgpu + Mesa/RADV;NVIDIA 用 Bazzite NVIDIA 镜像),无需安装厂商驱动;客机内核对见 §9.6
- 定位:**纯游戏机**。此前"Win11 兼顾影音"方案已放弃,沿革见 [Windows10-11虚拟机部署指南.md](Windows10-11虚拟机部署指南.md) §11
- 脚本分工(仓库 `scripts/`,ASCII raw URL,可在宿主机/客机直接 `curl`):

| 脚本 | 运行位置 | 作用 |
| --- | --- | --- |
| [bazzite-download.sh](scripts/bazzite-download.sh) | PVE 宿主机 | 下载 ISO + 实时 SHA256 校验 + 断点续传 |
| [bazzite-deploy.sh](scripts/bazzite-deploy.sh) | PVE 宿主机 | 创建 Bazzite Deck VM(q35/OVMF/无 Secure Boot/ostype l26) |
| [bazzite-init.sh](scripts/bazzite-init.sh) | Bazzite 客机内 | 格式化/挂载直通盘、fstab、属主、sshd、Steam 权限 |
| [attach-all.sh](scripts/attach-all.sh) | PVE 宿主机 | 显卡整卡(含同槽音频)/USB/直通盘组合接入 + `vga none` + 自启 |

## 2. 下载镜像

### 2.1 在 PVE 宿主机直接下载(推荐)

```bash
mkdir -p /root/scripts/lib && cd /root/scripts
for f in lib/common.sh lib/store.sh bazzite-download.sh; do
  curl -fL --retry 5 --retry-delay 3 --connect-timeout 15 --max-time 300 \
    -o "$f.tmp" "https://raw.githubusercontent.com/venusir/pve/main/scripts/$f" \
    || { echo "下载失败: $f"; break; }
  bash -n "$f.tmp" || { echo "脚本语法错误: $f"; break; }
  mv -f "$f.tmp" "$f"
done
chmod +x bazzite-download.sh

bash bazzite-download.sh --dry-run    # 看 URL/校验源/活动存储/空间
bash bazzite-download.sh              # 输 Y 开始下载
```

默认源(2026-11-28 验证可访问):

- ISO:`https://download.bazzite.gg/bazzite-deck-stable-live-amd64.iso`(约 9.2GB,支持 Range)
- 校验:`<ISO-URL>-CHECKSUM`(单行 `<sha256>  <文件名>`;脚本运行时现取,**不硬编码**;stable 更新后哈希会变)

脚本行为:

- 只使用**活动且已启用**的 ISO 存储(`pvesm status --content iso --enabled 1`,NFS/CIFS 还要求已挂载);多存储时:目标已存在于唯一存储就用它,否则只有一个活动存储才自动选,多个则要求 `--iso-store`
- 下载到 `.part`,中断后重跑自动续传;**SHA256 是唯一接受标准**,HEAD 的 Content-Length 只用于空间/进度,不会因大小不符删除校验正确的分片
- 目标已存在且校验通过 → 直接跳过;**`--force` 总是重新下载**(旧文件保留到新文件通过校验)
- 成功后写 `<iso>.sha256` sidecar;建机自动按 sidecar 校验
- 服务器不支持 Range/出现 416 时不会无限重试:保留分片并按 SHA 判断,失败时用 `--force` 从头下载
- 常用参数:`--iso-store NAME`、`--dest DIR`、`--checksum-file PATH`(离线校验,必须包含匹配文件名的那一行)、`--verify-only --file PATH`、`--force`、`--yes`、`--dry-run`
- `--dest` 适合自定义目录;若它不是活动 ISO 存储的 `template/iso`,脚本会警告——建机脚本不会自动找到,建议优先用默认存储或 `--iso-store`

### 2.2 手动下载 / 本地上传

浏览器打开 <https://bazzite.gg> → 选择 **Deck/Handheld** 版本 → 下载 `bazzite-deck-stable-live-amd64.iso`。站点选择器(Device/GPU/Generation/Desktop)会调整,认准文件名即可。

也可以直接按直链下载并校验:

```bash
curl -fL -C - --retry 5 --retry-delay 5 --retry-all-errors --retry-connrefused \
  --connect-timeout 15 --speed-time 60 --speed-limit 1024 \
  -o bazzite-deck-stable-live-amd64.iso \
  "https://download.bazzite.gg/bazzite-deck-stable-live-amd64.iso"
curl -fsSLO --retry 3 --connect-timeout 15 \
  "https://download.bazzite.gg/bazzite-deck-stable-live-amd64.iso-CHECKSUM"
sha256sum -c bazzite-deck-stable-live-amd64.iso-CHECKSUM
```

上传到 PVE(大文件用 scp,勿用浏览器):

```powershell
scp .\bazzite-deck-stable-live-amd64.iso root@<PVE-IP>:/var/lib/vz/template/iso/
```

上传后在**宿主机**校验(推荐,会顺带生成 sidecar):

```bash
bash /root/scripts/bazzite-download.sh --verify-only \
  --file /var/lib/vz/template/iso/bazzite-deck-stable-live-amd64.iso
```

> 若 ISO 存储不是默认 `local`,改用该存储的 `template/iso` 目录,建机时加 `--iso-store <名称>`。

## 3. 校验与放置

下载脚本会自动完成放置;手动上传时确认:

```bash
pvesm status --content iso --enabled 1
ls -lh /var/lib/vz/template/iso/bazzite-deck-stable-live-amd64.iso
```

- 建机脚本搜索**所有活动 ISO 存储**中的 `*azzite*.iso`;多候选时**交互选择**(精确 Deck 名只标 `[推荐]`,不静默优先),非 TTY/`--dry-run` 必须 `--iso`
- 先用 `bash bazzite-deploy.sh --list-isos` 查看候选(TSV:索引/绝对路径/大小/mtime/存储名)
- 建机自动校验 sidecar(若存在)+ `blkid -p` 的 ISO9660/UDF 魔数;无 sidecar 会警告,手动上传请先 `--verify-only`
- ISO 小于 1GiB 拒绝;小于 8.5GiB 警告可能不完整(8.3GiB 截断会告警,但最终以 SHA 为准)
- 下载新 stable **不会删除旧 ISO**;建机会列出全部候选,选新文件或手动移走旧文件

## 4. 宿主前置

### 4.1 直通就绪检查(必须先过)

显卡直通前,宿主必须把 GPU/音频交给 `vfio-pci`。逐项确认:

```bash
# 1) IOMMU 参数与分组
cat /proc/cmdline | grep -oE 'intel_iommu=on|amd_iommu=on|iommu=pt'
ls /sys/kernel/iommu_groups/ | wc -l                # >0

# 2) GPU/音频当前驱动(关键)
lspci -nnk | grep -A3 -iE 'VGA|Display|Audio'
#    期望目标设备为 Kernel driver in use: vfio-pci
#    若为 amdgpu/nvidia/i915,先按 PCIe直通.md §1.2 绑定

# 3) vfio 模块与绑定
lsmod | grep vfio
ls -l /sys/bus/pci/drivers/vfio-pci/                # 应有目标设备链接

# 4) 目标显卡的 IOMMU 组(地址换成实际值)
GROUP=$(basename "$(readlink /sys/bus/pci/devices/0000:<GPU 地址>/iommu_group)")
ls /sys/kernel/iommu_groups/$GROUP/devices/

# 5) 是否被其他 VM 占用(无输出=未占用)
grep -rn 'hostpci' /etc/pve/qemu-server/
```

- **GPU ID / 音频 ID** 取 `lspci -nn` 行尾的 `[vendor:device]`,不是中间的 `[0300]/[0403]` 类码;`--gpu`/`--audio-addr` 用行首的 PCI 功能地址(如 `03:00.0`);脚本合并整卡时写入的是不带 `.function` 的同槽地址(如 `0000:03:00`),不要手工拆回两条
- 详细绑定步骤、AMD/Intel IOMMU 参数见 [PCIe直通.md](PCIe直通.md) §1.2

### 4.2 设备与盘占用检查

```bash
# Xbox 适配器在位(旧款 VID:PID 可能是 045e:02e6)
lsusb | grep -i 045e

# 直通盘的 by-id 与宿主挂载状态(<盘> 换成实际 by-id)
ls -l /dev/disk/by-id/
findmnt /dev/disk/by-id/<盘>
```

**设备不能被其他 VM 占用**。快速扫描所有 VM 配置:

```bash
grep -nE 'hostpci|usb[0-9]+:|scsi[0-9]+: /dev/(disk/by-id|sd|vd|nvme)' \
  /etc/pve/qemu-server/*.conf /etc/pve/nodes/*/qemu-server/*.conf 2>/dev/null
```

若被占用:先停用对应 VM,再用 `qm set <vmid> -delete hostpci0` / `-delete usb0` / `-delete scsi1` 移除,或使用 `scripts/attach-*.sh ... detach`。

### 4.3 拉取脚本

```bash
mkdir -p /root/scripts/lib && cd /root/scripts
for f in lib/common.sh lib/pci.sh lib/store.sh \
         bazzite-download.sh bazzite-deploy.sh bazzite-init.sh \
         attach-gpu.sh attach-usb.sh attach-disk.sh attach-all.sh; do
  curl -fL --retry 5 --retry-delay 3 --connect-timeout 15 --max-time 300 \
    -o "$f.tmp" "https://raw.githubusercontent.com/venusir/pve/main/scripts/$f" \
    || { echo "下载失败: $f"; break; }
  bash -n "$f.tmp" || { echo "脚本语法错误: $f"; break; }
  mv -f "$f.tmp" "$f"
done
chmod +x /root/scripts/*.sh
```

`bazzite-init.sh` 是客机内脚本;§7.6 会在客机内重新获取,也可从宿主 `/root/scripts/` scp 过去。

## 5. 建机

```bash
cd /root/scripts
bash bazzite-deploy.sh --list-isos  # 可选:先看活动存储里的候选(TSV)
bash bazzite-deploy.sh --dry-run    # 核对 ISO/存储/VMID/资源
bash bazzite-deploy.sh              # 输 Y 创建
```

创建内容:q35 + OVMF(UEFI,不预置 Secure Boot 密钥)+ host CPU 4 核 + 16G + VirtIO SCSI(IO Thread)+ VirtIO 网卡 + ISO 光驱 + `ostype l26` + QEMU agent;**不挂直通设备、不用 TPM**。

| 参数 | 默认 | 说明 |
| --- | --- | --- |
| `--vmid N` | 100(占用自动顺延 100-300) | 显式冲突时拒绝创建;检查 VM/LXC/集群 conf |
| `--name NAME` | `bazzite` | 同名 VM 已存在时拒绝(扫描 `/etc/pve`) |
| `--memory MB` | 16384 | 4096-1048576;不得超过宿主物理内存,>75% 警告 |
| `--cores N` | 4 | 超过宿主逻辑核警告 |
| `--disk-size G` | 128 | 最低 64 |
| `--iso FILE` | 自动 | 活动 ISO 存储 `template/iso` 的直接子文件;多候选时交互选择 |
| `--storage NAME` | 自动 | 活动 VM 磁盘存储(lvmthin → zfspool → btrfs → dir) |
| `--iso-store NAME` | 自动 | 限定 ISO 搜索/放置的存储 |
| `--bridge NAME` | 自动 | 优先 `vmbr0`;多 bridge 且无 vmbr0 时必须指定 |
| `--list-isos` | — | 只列活动存储中的 Bazzite 候选(TSV)并退出 |
| `--dry-run` / `--debug` | 关 | 只读预演(不哈希 9GB)/ `set -x` |

> 多个 Bazzite ISO 时,脚本会列出大小/时间并让你输入编号;非 TTY 或 `--dry-run` 下必须用 `--iso`。精确 Deck 文件名只标 `[推荐]`,不会静默优先。ISO 校验:有 sidecar 则比对 SHA,另查 `blkid -p` 的 ISO9660/UDF 魔数。

> GUI 手动对照:Machine=q35、BIOS=OVMF(UEFI)、磁盘 VirtIO SCSI、CPU host、ISO 挂载;**Secure Boot 不勾**。建议直接用脚本,避免漏项。

## 6. noVNC 安装

### 6.1 启动并连接控制台

```bash
qm start <vmid>
```

- Web UI → 该 VM → **控制台 (Console)** → noVNC。首次启动会直接进入 Anaconda 安装器;若停在启动菜单或 `Press any key`,在控制台里按一次回车。
- noVNC 分辨率低、鼠标指针与按键偶有延迟属正常;**安装期间不要关闭控制台页面**,断开就重新打开(安装进度保存在 VM 内,不受影响)。
- 安装器界面文案以实际镜像为准(Anaconda 的中文翻译可能略有差异)。

### 6.2 Anaconda 安装流程

1. **语言 / 区域 / 键盘**:选择系统语言、时区区域与键盘布局,确认输入法可用。
2. **安装目标 (Installation Destination)**:只勾选那块**虚拟系统盘**(如 `scsi0`)。此时直通数据盘还没接入,不存在选错数据盘的风险;分区方式用**自动 (Automatic)**,安装会清空该虚拟盘。
3. **用户账户**:创建用户名与密码(该用户带 `sudo` 权限;官方不建议额外启用 root 账户)。记住用户名/密码,后续 SSH 与 `bazzite-init.sh` 的 `--user` 都要用。
4. **网络**:安装阶段可不联网(需要时再在系统内配置)。
5. **开始安装 (Begin Installation)** → 等待进度完成 → **重启 (Reboot)**。

> 本方案建机时使用 OVMF 且**未预置 Secure Boot 密钥**,不会出现 MOK 注册界面;若在其他环境启用 Secure Boot,首次启动可能要求 Enroll MOK(密码 `universalblue`)。

### 6.3 安装完成:摘除 ISO 与改引导

点 Reboot 后,若又回到安装器,说明 ISO 光驱仍排在引导首位。**先在 PVE 关机,再摘除安装 ISO**(运行中删除光驱可能失败):

```bash
qm shutdown <vmid>          # 或 qm stop <vmid>
qm set <vmid> -delete ide2
qm set <vmid> -boot order=scsi0
qm start <vmid>
```

首次从硬盘启动会做部署收尾(首次启动初始化),比日常启动慢一些,属正常。

### 6.4 安装期常见问题

| 现象 | 处理 |
| --- | --- |
| 控制台断开/黑屏 | 重新打开 noVNC;确认 VM 仍在运行;安装进度不受影响 |
| 安装器看不到磁盘 | 确认 VM 配置有系统盘(如 `scsi0`)且 SCSI 控制器为 VirtIO SCSI;必要时重开安装器 |
| 分辨率低/鼠标偏移 | noVNC 的正常现象,不影响安装;装完进桌面后可调显示 |
| 安装耗时很长 | 9GB 级镜像解压 + 首次部署,耐心等待;看 Anaconda 进度与安装详情 |

## 7. 首启、会话切换与 SSH

### 7.1 首次启动与 Game Mode

- Deck 镜像首次启动会自动进入 **Steam 游戏模式 (gamescope)**;游戏模式需要 Steam 账户。
- 首次启动要做部署收尾,可能比日常慢 1–2 分钟;不要因为黑屏就反复重启。
- 需要桌面或 TTY 时,按 §7.2 切换。

### 7.2 桌面模式与游戏模式切换

**以登录用户执行,不要加 `sudo`**:

| 目标 | 命令 | 说明 |
| --- | --- | --- |
| 切桌面(KDE) | `steamos-session-select plasma` | GNOME 镜像用 `gnome` |
| 回游戏模式 | `steamos-session-select gamescope` | gamescope 大屏 |
| 列出可用会话 | `steamos-session-select` | 无参数运行,以输出为准 |
| 进 TTY | `Ctrl+Alt+F3` | noVNC 下可用控制台菜单「发送组合键」 |

- `desktop` 是 SteamOS 的写法,在 Bazzite 会报 `Unrecognized session`;用 `plasma`/`gnome`。
- **不要 `sudo`**:该命令要连当前桌面用户的 D-Bus;`sudo` 会去找 `/run/user/0/bus` 而报 `failed to connect to ... /run/user/0/bus`。需要提权时它内部走 polkit。
- 切回图形会话用 `Ctrl+Alt+F1` / `F2`(以实际会话为准)。
- 游戏画面始终走直通显卡(电视);noVNC 黑屏属正常。

### 7.3 确认网络

```bash
ip -4 addr show                 # 看是否拿到 IPv4
hostname -I                     # 快速取 IP
nmcli device status             # 网卡应为 connected
nmcli connection show           # 连接名(通常 "Wired connection 1")
```

- VM 网卡应为 **VirtIO**,桥接 **`vmbr0`**;DHCP 正常时可直接进入下一步。
- 若没有 IP:检查 PVE 桥接与上游 DHCP;必要时 `sudo nmcli connection up "Wired connection 1"`(连接名按实际替换)。
- 需要固定 IP 时(示例,按你的网段修改):
  ```bash
  sudo nmcli con mod "Wired connection 1" ipv4.method manual \
    ipv4.addresses 192.168.1.50/24 ipv4.gateway 192.168.1.1 ipv4.dns 192.168.1.1
  sudo nmcli con up "Wired connection 1"
  ```

### 7.4 启用 SSH

Bazzite 内置了 SSH 配方,优先用它(在**桌面模式终端**执行,不要在 Distrobox/Toolbox 里执行):

```bash
ujust ssh enable        # 启用并启动 sshd,打印主机名/IP
# 或交互式:
ujust toggle-ssh
```

手动等价:

```bash
sudo systemctl enable --now sshd
systemctl status sshd            # active (running)
sudo ss -lntp | grep ':22'       # 确认监听
```

若提示没有 sshd 服务(部分镜像未含):

```bash
sudo rpm-ostree install openssh-server
sudo systemctl reboot
# 重启后
sudo systemctl enable --now sshd
```

> 实测:Bazzite 也可能以 `sshd.socket` 形式提供;判断“是否有 SSH”最直接的办法是看当前能否连上。`bazzite-init.sh` 已兼容 service/socket/当前 SSH 会话。
>
> 可选更新系统:`sudo ujust update`(或 `sudo rpm-ostree update`)。首次联网更新可能较慢,可稍后再做。

### 7.5 防火墙与首次连接

```bash
# 客机内:确认 firewalld 放行 SSH
sudo firewall-cmd --list-all
# 未放行时:
sudo firewall-cmd --permanent --add-service=ssh && sudo firewall-cmd --reload
```

在**宿主机/你的电脑**上连接:

```bash
ssh <用户>@<VM-IP>
```

- 建议配密钥登录:`ssh-keygen -t ed25519`(已有可跳过)→ `ssh-copy-id <用户>@<VM-IP>`;之后可在 `~/.ssh/config` 里加别名(如 `Host bazzite` / `HostName <IP>` / `User <用户>`)。
- 常见失败:
  - `Connection refused` → sshd 未启用或防火墙未放行;
  - 连接超时 → IP 不对、VM 未联网、或 PVE 桥接配置问题;
  - 重装/重建 VM 后 host key 变化 → `ssh-keygen -R <VM-IP>` 清掉旧记录。
- 仅在内网使用;不要把 22 端口映射到公网。

### 7.6 在客机内获取初始化脚本

脚本是 ASCII 路径,可直接在客机内下载:

```bash
curl -fLO "https://raw.githubusercontent.com/venusir/pve/main/scripts/bazzite-init.sh"
chmod +x bazzite-init.sh
```

或从宿主机传:`scp /root/scripts/bazzite-init.sh <用户>@<VM-IP>:~/`

> **此处只下载,不要现在执行**:直通盘要到 §8 才接入,`--disk` 要用 §9.2 在客机内查到的路径;§9.3 才运行 `sudo ./bazzite-init.sh ...`。现在把脚本放好即可,也可以留到 §9.3 再下载。

此后管理以 SSH 为主,游戏画面只走电视。

### 7.7 终端里的 `]3008;...` 提示

如果在 SSH 里每条命令前后看到:

```text
]3008;end=...;exit=success
]3008;start=...;user=...;hostname=...;machineid=...;bootid=...;pid=...;cwd=...
```

这是 systemd 258+ 的 **OSC 3008** 终端上下文序列(描述当前 shell/命令上下文)。**无害**;支持该协议的终端会解析,不支持的就原样显示。

关闭(客机内,重连后生效):

```bash
sudo rm -f /etc/profile.d/80-systemd-osc-context.sh
sudo ln -sf /dev/null /etc/tmpfiles.d/20-systemd-osc-context.conf
# 退出并重新 SSH(或 exec bash -l)
```

也可只对当前用户关闭,在 `~/.bashrc` 末尾加:

```bash
if [[ -n "${SSH_CONNECTION:-}" ]]; then
    __systemd_osc_context_precmdline() { :; }
    PS0=""
fi
```

## 8. 接入直通(关机状态)

### 8.1 前置检查

```bash
# VM 必须已关机(直通配置要求冷启动)
qm status <vmid>

# 设备在位 + 已被 vfio-pci 接管(地址/ID 以实际 lspci 为准)
lspci -nnk | grep -A3 -iE 'VGA|Display|Audio'
lsusb -d 045e:02fe                 # Xbox 适配器;旧款可能是 045e:02e6
ls -l /dev/disk/by-id/<盘>

# 盘未被宿主挂载
findmnt /dev/disk/by-id/<盘>
```

- `/root/scripts` 下有 `attach-all.sh` 和三个原语(`attach-gpu.sh` / `attach-usb.sh` / `attach-disk.sh`);
- 直通盘不能已挂载、不能被其他 VM 引用(冲突会在预检时报错);
- 物理连线:HDMI/DP 插直通显卡物理口,Xbox 适配器插宿主,电视开机并记住输入源。

### 8.2 设备选择方式(哪些交互?)

| 组件 | 默认/自动 | 是否交互 | 指定方式 |
| --- | --- | --- | --- |
| GPU + 音频 | 自动检测 vfio-pci 显示设备,音频优先取同总线 `.1`;同卡同槽**合并为一条整卡 `hostpci`**(地址不带 `.function`) | 否 | `--gpu` / `--audio-addr` / `--audio-id`(非 .1 布局) |
| USB | 默认 Xbox 示例 `045e:02fe`,不列设备菜单 | 否 | `--vidpid`;设备不在时预检直接失败;`--skip-usb` 跳过 |
| 直通盘 | 无默认 | **是**(未给 `--disk` 且不是 `--dry-run`/`--yes`):列出候选后输入编号 | `--disk`;`--dry-run` 只列候选;`--yes` 时必须给 `--disk` |
| 最终确认 | 一次 `Y` | 是(除非 `--yes`) | `--yes --expect-name <VM名>` |

- 自动检测到**多块** vfio 显卡/音频时,脚本会列出并要求 `--gpu` / `--audio-addr` 指定;找不到音频时只警告并仅接显卡。
- 同卡同槽的 GPU/音频(如 `0000:03:00.0` + `0000:03:00.1`)写成一条 `0000:03:00,pcie=1...`(QEMU All Functions),让 GPU 与音频位于**同一虚拟 PCI 总线**;Linux 客机(Bazzite)的 HDA HDMI 驱动依赖这一点才能绑定音频并拿到 ELD。只有音频在另一个槽位时才单独写一条 `hostpciN`;已有旧的两条配置会在重跑时自动合并并删掉旧音频行。
- USB **不按设备名选择**,只按 VID:PID;要接其他设备必须显式 `--vidpid`。
- 磁盘选择发生在最终确认之前,「选择不算确认」;输入非编号会取消。

### 8.3 推荐流程

**① 干跑(必做,只读)**

```bash
qm stop <vmid>      # 运行中先关机
cd /root/scripts
bash attach-all.sh --vmid <vmid> --dry-run
```

会逐组件预检,并列出可直通的磁盘候选;不提问、不备份、不修改。典型输出:

```text
hostpci0 = <GPU 同槽地址,不带 .function>,pcie=1,x-vga=1(整卡:GPU + 同卡音频)
usb0 = host=<VID:PID>,usb3=0
[0] /dev/disk/by-id/<盘> (931.5G)
```

**② 交互接入(推荐首次)**

```bash
bash attach-all.sh --vmid <vmid>
```

顺序:预检 → 列磁盘候选并输入编号 → 展示完整计划 → 输 `Y` 确认 → 备份 conf → 执行。

**③ 非交互接入(自动化)**

```bash
bash attach-all.sh --vmid <vmid> \
  --disk /dev/disk/by-id/<盘> \
  --yes --expect-name bazzite
```

`--yes` 无任何提示,因此必须同时给 `--expect-name`;磁盘组件启用时还必须给 `--disk`。

常用变体:`--skip-gpu` / `--skip-usb` / `--skip-disk`、`--no-startup`、`--no-xvga`、`--scsi-index N`。

### 8.4 脚本执行内容

**逐组件 `--dry-run` 预检** → 展示计划 → 只确认一次 → 备份 conf → 执行:

- `attach-gpu.sh`:显卡 + 音频(自动检测 vfio-pci 显示设备与同总线 `.1` 音频;**同卡同槽合并为一条整卡 `hostpciN` 并清理旧的独立音频行**,不同槽位音频才单独一条;选空闲 `hostpciN`,默认 `x-vga=1`)
- `attach-usb.sh`:Xbox 适配器(默认 VID:PID `045e:02fe`,`usb3=0`;已直通时显式 `--usb3` 会更新现有行)
- `attach-disk.sh`:直通数据盘(自动选空闲 `scsiN`,整盘直通,不格式化;`/dev/sdX` 会解析为 by-id)
- `qm set -vga none`、`qm set -startup order=1`
- 最后用 `qm config` 核对 `hostpci*`(整卡条目按槽位核对)、`usb*`、`scsi*`、`vga: none`、`startup: order=1`

conf 备份位置:`/root/backup/vm-<vmid>-attach-<时间戳>-<pid>.conf`。

### 8.5 参数速查

| 参数 | 说明 |
| --- | --- |
| `--disk PATH` | 直通盘;不给则交互选盘(`--yes` 时必须给) |
| `--scsi-index N` | 指定直通盘的 scsi 索引(默认自动找空闲) |
| `--gpu ADDR` / `--audio-addr ADDR` / `--audio-id ID` | 非默认硬件时指定;音频默认由 GPU 同总线 `.1` 推导;同卡同槽会自动合并为整卡条目 |
| `--replace-pci-options` | 重设 hostpci 时丢弃 `romfile=` 等旧选项(默认保留) |
| `--vidpid ID` | USB 设备 VID:PID(Xbox 默认 `045e:02fe`,旧款可能是 `045e:02e6`) |
| `--usb3` | 显式 `usb3=1`;默认 `usb3=0` |
| `--skip-gpu` / `--skip-usb` / `--skip-disk` | 跳过对应组件 |
| `--no-xvga` | GPU 不作为主显示;此时不设 `vga none` |
| `--no-startup` | 不设开机自启 |
| `--allow-unstable-devpath` | 允许 `/dev/sdX` 写进 conf(默认必须解析到 by-id) |
| `--expect-name NAME` | 校验 VM 名称;`--yes` 时必须给 |
| `--yes` | 全流程无提示(自动化);必须同时给 `--expect-name`;磁盘组件启用时还必须给 `--disk` |
| `--dry-run` | 只读预检 + 计划,不备份/不修改 |

### 8.6 成功标志、首次启动与 GPU reset 警告

`qm config <vmid>` 应出现(新 VM 通常为):

```text
hostpci0: <GPU 同槽地址,不带 .function>,pcie=1,x-vga=1
vga: none
usb0: host=<VID:PID>,usb3=0
scsi1: /dev/disk/by-id/<盘>
startup: order=1
```

> 同卡同槽时只有**一条** `hostpci`(例:`hostpci0: 0000:03:00,pcie=1,x-vga=1`),不再有独立的音频 `hostpci1`;只有音频位于另一槽位时才会出现第二条 `hostpci1: <音频地址>,pcie=1`。索引可能因已有设备顺延(如 `hostpci2`、`usb1`、`scsi2`),地址可能带 `0000:` 前缀,以实际 `qm config` 为准。手动硬改过 `romfile=` 等 hostpci 选项时,重跑默认保留;要清掉用 `--replace-pci-options`。

> **⚠️ 不要把同卡 GPU/音频拆成两条 `hostpci`**:QEMU 会把两条放进不同的虚拟 PCI 总线,Bazzite 内 `snd_hda_intel` 的 HDMI 驱动无法绑定显卡音频组件,ELD 始终无效,表现就是没有 HDMI 输出、只剩虚拟输出。旧的分离配置按 §12「HDMI 无声」条目合并后冷启动。

**首次启动**:

```bash
qm start <vmid>
```

可能看到:

```text
error writing '1' to '/sys/bus/pci/devices/0000:<GPU 地址>/reset': Inappropriate ioctl for device
failed to reset PCI device '0000:<GPU 地址>', but trying to continue as not all devices need a reset
```

这是 QEMU 尝试 PCI function-level reset 失败后继续启动。**部分 AMD 显卡(如 Navi 23)不支持该复位方式**,首次启动通常不受影响。若 VM 启动失败或之后再次启动黑屏/卡死:

1. 彻底关闭 PVE 宿主再冷启动(让 GPU 复位),然后重试;
2. 不要连续反复 `qm start`;
3. 需要长期解决时再评估 `vendor-reset` 等方案。

启动后 noVNC 黑屏属正常(画面走直通卡)。

**HDMI 音频就绪核对**(客机内,应与画面同时生效):

```bash
grep -E 'monitor_present|eld_valid' /proc/asound/card*/eld#*
wpctl status | grep -iE 'hdmi|dp audio|sink|默认'
```

至少一个 `eld#*` 为 `monitor_present 1` + `eld_valid 1`,`wpctl status` 默认输出是 `HDMI/DP Audio Controller ... [电视名]`(不是 Dummy Output),即正常;都不可用按 §12 排查。

### 8.7 失败与回滚

- **预检失败**:不会做任何修改;按提示修设备/挂载/VM 状态后重跑。
- **取消 / 任一步失败 / 最终校验失败**:自动恢复本次 conf 备份,退出 1;恢复失败退出 4 并打印备份路径。
- 常见预检错误:
  - `VM 当前状态为 running,必须先关机` → `qm stop <vmid>`;
  - `VM 名称不匹配` → 用 `--expect-name <实际名称>`;
  - `--yes 模式必须同时给 --expect-name` / `--yes 模式必须用 --disk` → 补齐参数;
  - `未被 vfio-pci 接管` → 回到 [PCIe直通](PCIe直通.md) §1.2 配置;
  - `宿主机未检测到 <VID:PID>` → 设备没插好/被宿主占用,或用 `--vidpid`/`--skip-usb`;
  - `无候选盘` / `盘已被其他 VM 使用` → 检查挂载、holder 与其他 VM 配置。

**回退**(逐项移除,不动数据;设备缺失也可执行):

```bash
bash attach-gpu.sh --vmid <vmid> detach
bash attach-usb.sh --vmid <vmid> --vidpid 045e:02fe detach
bash attach-disk.sh --vmid <vmid> --disk /dev/disk/by-id/<盘> detach
# 盘/显卡设备已拔掉、不知道原 by-id 时:
bash attach-disk.sh --vmid <vmid> --scsi-index 1 detach   # 仅删除 /dev/... 直通行,拒绝系统盘卷
qm set <vmid> -delete startup
qm set <vmid> -vga std
```

### 8.8 多显卡 / 多硬盘 / 多 USB

`attach-all.sh` 每个组件每次只接一个设备;需要多个时,先用它接第一套,再用原语逐个追加:

- **多显卡**:自动检测到多块 vfio 显示设备时会要求 `--gpu`。主卡用 `attach-gpu.sh`(默认 `x-vga=1`);追加第二块用:
  ```bash
  bash attach-gpu.sh --vmid <vmid> --gpu <地址> --no-xvga
  # 需要音频时加 --audio-addr <地址>
  ```
  每块卡及音频需在独立 IOMMU 组、已 `vfio-pci` 接管、未被其他 VM 使用;同卡同槽的 GPU/音频由脚本自动合并成整卡条目(同一虚拟总线),重跑会保留/更新已有条目。
- **多硬盘**:`attach-all` 只接受一个 `--disk`;追加盘逐个执行:
  ```bash
  bash attach-disk.sh --vmid <vmid> --disk /dev/disk/by-id/<盘>
  ```
  每次自动取下一个空闲 `scsiN`(`scsi0` 通常是系统盘)。客机内每块盘要单独用不同 `--mount` 运行 `bazzite-init.sh`。
- **多 USB**:按 VID:PID 逐个执行 `attach-usb.sh --vmid <vmid> --vidpid <ID>`;相同 VID:PID 的多台设备脚本无法区分,需要手工指定 bus-port(`qm set <vmid> -usbN host=<bus-port>`)。

## 9. 客机初始化

### 9.1 点亮与首次登录

确认 §8 已成功接入、VM 处于关机状态,然后冷启动:

```bash
qm start <vmid>
```

- 画面应出现在电视(HDMI/DP 接直通显卡物理口);**noVNC 黑屏属正常**(§8 已设 `vga none`)。
- Deck 镜像首启直接进 Steam 游戏模式;首次启动要做部署收尾,可能比日常慢 1–2 分钟。
- SSH 应仍然可用(直通不影响网络),可远程确认会话:

```bash
ssh <用户>@<VM-IP>
systemctl --user status gamescope-session-plus@steam.service   # active 即正常
```

- 电视无画面:先确认线接在直通卡、电视输入源正确;仍无画面按 [PCIe直通](PCIe直通.md) §1.6 回退排查。
- 需要桌面或 TTY:`Ctrl+Alt+F3` 进 TTY(输用户名/密码),或 `steamos-session-select plasma`(会话名以无参数运行 `steamos-session-select` 的输出为准;不要 sudo)。

### 9.2 在客机内找直通盘

**不要照抄宿主机的 by-id(ata-… / nvme-…)**——那是宿主视角。客机内看到的是 QEMU virtio-scsi 设备:

```bash
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS,MODEL,SERIAL
ls -l /dev/disk/by-id/ | grep -v part
```

- 常见名称:`/dev/sdb`、`/dev/vdb`,或 `/dev/disk/by-id/<客机内盘>`。
- 按**容量/型号**认准直通盘,不要选系统盘(`scsi0`);具体 `scsiN` 与 by-id 的对应关系用 `lsblk` 确认。
- 此时盘可能显示旧分区或文件系统(**包括 `BitLocker`**)——下一步脚本会整盘格式化,数据全部清空;有要保留的内容先备份。
- 记下完整路径,后面 `--disk` 直接用它。

### 9.3 运行初始化脚本

前置:已在 Bazzite 客机内,脚本在 `~/`,知道直通盘路径(§9.2),安装时创建的用户有 `sudo` 权限。

**① 干跑(只读,先看计划)**

```bash
chmod +x bazzite-init.sh
sudo ./bazzite-init.sh --dry-run \
  --disk /dev/disk/by-id/<客机内盘>
```

典型计划:

```text
设备      : /dev/disk/by-id/<客机内盘> → /dev/sdb(931.5G,类型 disk)
文件系统  : ext4(将重新格式化,⚠️ 数据清空)
挂载点    : /var/mnt/games
属主      : <用户>:<用户>
SteamLibrary: /var/mnt/games/SteamLibrary
fstab     : 将新增托管块
sshd      : 已安装/运行
Steam     : 原生
```

**dry-run 不做任何修改。**

> 旧版脚本可能误报 `sshd: 未安装`(只查 `sshd.service`);当前版本已兼容 service/socket/SSH 会话,以实际能否 SSH 为准。

**② 正式执行**

```bash
sudo ./bazzite-init.sh \
  --disk /dev/disk/by-id/<客机内盘>
```

执行顺序:

1. **安全预检**(只读):必须是块设备;拒绝系统/根盘;拒绝已挂载、swap、LVM/RAID/加密/ZFS/bcache 占用的盘;检查挂载点是否被其他设备占用;`--mount` 先 `realpath` 规范化并拒绝系统关键路径。
2. **检测桌面用户**:默认取 `SUDO_USER`;`sudo -i`/root shell 下自动枚举 UID 1000–59999 的桌面用户,多于一个时要求 `--user`。
3. **sshd 尽早启用**:镜像含 `sshd.service`/`sshd.socket` 就启用;当前 SSH 会话也视为已就绪;缺失时才打印 `rpm-ostree install openssh-server` → 重启 → 重跑的顺序。
4. **格式化**(默认):`mkfs.ext4 -F -L bazzite-games`;**必须输入全大写 `YES`** 才执行,数据会清空。
5. **写 fstab**:先备份 `/etc/fstab.bak-<时间戳>-<pid>`;用 `BEGIN/END bazzite-init` 标记块写入 `UUID=... <挂载点> ext4 defaults,nofail,x-systemd.device-timeout=10 0 2`;原子替换并 `daemon-reload`;失败自动回滚备份。
6. **挂载 + 属主**:`mkdir -p /var/mnt/games` → `mount`;把挂载点与 `SteamLibrary` 的属主交给桌面用户;发现已有其他属主文件会提示手动 `chown -R`。
7. **Steam 权限**:原生 Steam 不需要额外操作;仅检测到 Flatpak Steam 时,以桌面用户执行 `flatpak override --user --filesystem=/var/mnt/games`。
8. **结果核对**:输出 `findmnt`、`ls -ld`、`df -h` 和下一步提示。

**完成后核对**

```bash
findmnt -n -o SOURCE,TARGET /var/mnt/games
ls -ld /var/mnt/games /var/mnt/games/SteamLibrary
df -h /var/mnt/games
grep -A2 'BEGIN bazzite-init' /etc/fstab
```

应看到:挂载源是直通盘、挂载点存在、`SteamLibrary` 属主是你的桌面用户、fstab 有 `BEGIN bazzite-init` 标记块。

**常用场景**

- 盘已有 ext4/xfs/btrfs(如重装系统后保留数据):`--skip-format`,只挂载 + 写 fstab(仍要一次 `Y` 确认,`--yes` 可跳过)。
- 重装/换盘或要清空重来:`--force-format`(需先 `umount`;格式化仍要输入 `YES`)。
- 已托管盘或 `label=bazzite-games`:默认跳过格式化;要重来必须 `--force-format`。
- 自定义挂载点:`--mount /srv/games`(建议在 `/var/mnt`、`/mnt`、`/srv` 下)。
- 多桌面用户/root shell:显式 `--user <名称>`。
- 不改属主、不建 SteamLibrary:`--no-chown`。
- 自动化:`--yes`(只跳过非破坏性确认,**格式化仍要 YES**)。

**参数**

| 参数 | 说明 |
| --- | --- |
| `--disk PATH` | 必填;客机内的整盘或分区路径(§9.2) |
| `--mount PATH` | 挂载点,默认 `/var/mnt/games`;先 realpath 规范化 |
| `--user NAME` | 属主用户;默认 `SUDO_USER`,否则 UID>=1000 的唯一桌面用户;多用户时必须指定 |
| `--skip-format` | 盘已有 ext4/xfs/btrfs,仅挂载并写 fstab |
| `--force-format` | 重新格式化已托管/带 label 的盘(仍要 YES) |
| `--no-chown` | 不改属主、不建 SteamLibrary |
| `--yes` | 跳过非破坏性确认(格式化仍要 YES) |
| `--dry-run` / `--debug` | 只读计划 / `set -x` |

**失败与回滚**

- 格式化后 fstab/挂载失败:cleanup 会恢复 fstab 备份;盘已是 ext4,修复后重跑请加 `--skip-format`,避免二次格式化。
- 挂载成功但属主不对:按提示 `sudo chown -R <用户>:<组> /var/mnt/games`。
- 常见报错:

| 现象 | 处理 |
| --- | --- |
| `设备不存在` / `不是块设备` | 用 §9.2 的路径;先 `lsblk` 确认 |
| `目标盘包含系统/根文件系统` | 选错盘了;按容量/型号重选,别选系统盘 |
| `目标盘或其分区已被挂载` | `sudo umount <路径>` 后重跑 |
| `目标盘正被用作 swap` / holder 报错 | 先解除占用;或确认盘选错 |
| `检测到多个桌面用户` | 加 `--user <名称>` |
| `挂载点已被其他设备占用` | `findmnt <挂载点>` 查源,先 umount 或换 `--mount` |
| `目标没有文件系统,不能 --skip-format` | 去掉 `--skip-format` 让脚本格式化 |
| `fstab 已有非本脚本条目挂载到...` | 手工处理旧条目后重跑 |
| `fstab 中该挂载点的 UUID 与当前盘不一致` | 确认换盘/重格式化后加 `--force-format` |

> 在 `sudo -i` 或 root shell 中运行时 `SUDO_USER` 为空,脚本会从 `getent passwd` 枚举桌面用户;有多个时**必须** `--user <名称>`,不再静默取第一个。

### 9.4 Xbox 手柄

适配器已在 §8 随 USB 直通接入。客机内验证:

```bash
lsusb -d 045e:02fe
lsmod | grep -E 'xone|xpadneo'
ls /sys/class/xone/ 2>/dev/null || ls /sys/bus/usb/drivers/xone-dongle/ 2>/dev/null
sudo dmesg | grep -iE 'xone|045e' | tail -20
```

- `lsusb` 能看到设备 = USB 直通成功;
- `xone_dongle` 已加载且 `/sys/bus/usb/drivers/xone-dongle/` 下有设备目录 = 驱动已绑定;
- 不同 xone 版本路径不同:可能是 `/sys/class/xone/`(`dongle0`),也可能是 `/sys/bus/usb/drivers/xone-dongle/`;
- `workqueue ... deprecated` 之类提示无害,忽略。

配对:

1. 按住适配器侧面的圆键至闪烁;
2. 按住手柄**顶部 USB 口旁的小圆钮**(不是 Xbox logo 键)至闪烁;
3. 等待两边灯常亮。

也可从 sysfs 触发配对模式:

```bash
ls /sys/bus/usb/drivers/xone-dongle/<设备>/pairing
echo 1 | sudo tee /sys/bus/usb/drivers/xone-dongle/<设备>/pairing
```

- 手柄不识别:确认 VM 配置有 `usb*: host=045e:02fe`;冷启动 VM;宿主 `lsusb` 确认适配器在位;换碱性电池/查固件。
- Linux 链路(xone/SELinux/固件)深度排错见 [Xbox直通](Xbox直通.md) §3。

### 9.5 显示细节(可选)

- gamescope 默认按电视 EDID 输出;需强制分辨率/刷新率时,在 Steam 游戏启动选项加:
  `gamescope -W 3840 -H 2160 -r 60 -- %command%`
- 电视关闭后 gamescope 会话可能退出:保持电视开机,或给直通显卡插 **HDMI 假负载**(官方推荐做法)。
- 串流(Sunshine/Moonlight)同样需要电视开着或假负载,详见 §11。
- 桌面模式分辨率在 KDE 显示设置里调;noVNC 此时仍是黑屏,属正常。

### 9.6 客机显卡驱动核对(可选)

Bazzite 镜像自带对应显卡驱动(AMD: amdgpu + Mesa/RADV;NVIDIA 用 Bazzite NVIDIA 镜像),不需要安装厂商驱动;AMD 也无需 amdgpu-pro。直通后有画面但担心“没走显卡/软件渲染”时,在客机内核对:

```bash
# 客机内:地址与宿主不同,以客机 lspci 为准
lspci -nnk | grep -A3 -iE 'VGA|Display'      # AMD 期望 amdgpu;NVIDIA 期望 nvidia
ls -l /dev/dri/                              # 期望 card0 / renderD128
lsmod | grep -E 'amdgpu|nvidia'
sudo dmesg | grep -iE 'amdgpu|nvidia|drm' | tail -20

# 图形栈:应为 Mesa/radeonsi(AMD)或厂商驱动(NVIDIA),而不是 llvmpipe
glxinfo -B | grep -E 'OpenGL renderer|OpenGL version'
vulkaninfo --summary | grep -E 'driverName|deviceName'
```

判断与处理:

- `glxinfo` 显示 **llvmpipe** = 软件渲染:确认对应驱动已加载(AMD `amdgpu` / NVIDIA `nvidia`)、客机 `/proc/cmdline` 没有 `nomodeset`;必要时 `sudo ujust update` 后重启。
- `lspci` 看不到显卡:回宿主 `qm config <vmid>` 核对 `hostpci` 是否存在,并冷启动 VM。
- 看到显卡但 `Kernel driver in use` 不是 `amdgpu`/`nvidia`:更新 Bazzite、查 `dmesg` 固件报错;NVIDIA 必须使用 Bazzite NVIDIA 镜像。
- 桌面正常但游戏/Steam 异常:先看 gamescope 会话与显示/假负载(§9.5),不一定是驱动问题。

## 10. Steam 使用额外存储

### 10.1 前提:原生 Steam + 属主

现行 Bazzite Deck 镜像的 Steam 是**系统原生**的,不是 Flatpak 沙盒;能否写直通盘取决于挂载点属主,而不是 `flatpak override`。`bazzite-init.sh` 已把 `/var/mnt/games` 和 `SteamLibrary` 交给你的用户。

```bash
findmnt /var/mnt/games
ls -ld /var/mnt/games /var/mnt/games/SteamLibrary /var/mnt/games/SteamLibrary/steamapps
```

若 `steamapps` 属主不是你的桌面用户,Steam 能创建库却无法写入游戏;按 §10.6 的 `chown -R` 修正。

**确认跑的是不是 Flatpak 版**:

```bash
flatpak ps                                  # 运行中的 Flatpak
pgrep -af 'steam|flatpak' | head
flatpak list --app | grep -i steam
```

- `flatpak ps` 有 `com.valvesoftware.Steam` → 当前是 Flatpak 版;
- 进程是 `/usr/bin/steam` 或 `~/.local/share/Steam/...` → 原生版;
- 原生版推荐;Flatpak 需要 §10.5 的授权。

### 10.2 进入桌面模式

Game Mode 的「设置 → 存储」不提供自定义库路径,添加库建议在桌面模式完成:

- 游戏模式电源菜单 → **切换到桌面模式**;或
- `Ctrl+Alt+F3` 进 TTY → `steamos-session-select plasma`(不要 sudo)

桌面画面走直通显卡(电视);noVNC 仍是黑屏,属正常。

### 10.3 添加游戏库(桌面 GUI)

1. 打开 Steam 客户端
2. **Steam → 设置 → 存储空间**
3. 页面顶部默认盘旁的 **`+`** → **“让我在另一个位置选择”**(英文 Add Drive / Let me choose another location)
4. 文件选择器按 `Ctrl+L`,输入 `/var/mnt/games/SteamLibrary` → 选择/添加
5. 存储列表出现新盘即成功

> 看不到 `+`:最大化 Steam 窗口,或彻底退出后重启 Steam;仅点“添加驱动器”可能只扫描挂载盘,不一定弹出自定义路径。

### 10.4 无键鼠 / Game Mode 直接添加(实测可用)

Steam 运行中(Game Mode 下满足),从客机 SSH 以 `venusir` 执行(**不要 sudo**):

```bash
mkdir -p /var/mnt/games/SteamLibrary/steamapps

path=/var/mnt/games/SteamLibrary
enc=$(printf %s "$path" | od -An -tx1 | tr -d ' \n' | sed 's/../%&/g')
echo "$enc"
steam "steam://addlibraryfolder/$enc"
```

- 路径必须**完整百分号编码**;未编码的绝对路径会被 Steam 静默忽略;
- Steam 异步更新,等 30–60 秒后验证:

```bash
grep -n 'var/mnt/games' ~/.local/share/Steam/steamapps/libraryfolders.vdf
ls -ld /var/mnt/games/SteamLibrary/steamapps
```

实测(2026-11-28):Game Mode + 仅手柄环境下该方案成功——VDF 出现该路径、`steamapps` 创建,Game Mode 存储页可见新盘。

若仍不行:

1. 确认 Steam 在运行:`pgrep -af steam | head`
2. 试 `xdg-open "steam://addlibraryfolder/$enc"`
3. Steam Console:`steam "steam://open/console"`,在 Console 输入
   `library_folder_add /var/mnt/games/SteamLibrary`
4. 最后手段:完全关闭 Steam 后手改 `libraryfolders.vdf`(先备份)。

### 10.5 仅当 Steam 是 Flatpak 时

先确认:

```bash
flatpak list --app | grep com.valvesoftware.Steam
```

若确实安装并运行的是 Flatpak 版,以**桌面用户**执行(不要加 sudo):

```bash
flatpak override --user --filesystem=/var/mnt/games com.valvesoftware.Steam
flatpak kill com.valvesoftware.Steam
flatpak run com.valvesoftware.Steam
```

验证沙盒内可见:

```bash
flatpak run --command=sh com.valvesoftware.Steam -c \
  'ls -ld /var/mnt/games /var/mnt/games/SteamLibrary'
```

原生 Steam 不需要这一步;优先用原生版。

### 10.6 回游戏模式验证

```bash
steamos-session-select gamescope      # 不要 sudo
```

库中应能看到新存储。若库不显示:

```bash
mountpoint -q /var/mnt/games && echo mounted
ls -ld /var/mnt/games/SteamLibrary
grep -A2 'BEGIN bazzite-init' /etc/fstab
```

- 未挂载 → `sudo mount /var/mnt/games`(检查 fstab/UUID)
- 属主不对 → `sudo chown -R <用户>:<组> /var/mnt/games`(接管已有库时手动执行;脚本默认不递归,避免误改大目录)
- 仍不显示 → 重启 Steam 或注销重登
- 装个小游戏或在游戏属性里“移动安装文件夹”到新库,验证写入。

### 10.7 没有电视/键鼠时的回退

- 手柄可当键鼠:右摇杆移动、RT 左键、LT 右键、A 回车;Steam 设置 → 控制器 → 桌面配置
- 必须用 noVNC 时:关机 → `bash attach-gpu.sh --vmid <vmid> detach` → 开机进桌面(std VGA)→ 加完库后再 `attach-all.sh` 恢复。这是旧版无电视场景的回退法,**不是常规步骤**
- 旧文档里的 `startx` 不再是主方案;`steamos-session-select plasma` 即可

## 11. 电源、收尾与日常

### 11.1 睡眠 vs 关机(直通机请选关机)

| | 睡眠 (Suspend) | 关机 (Shut Down) |
| --- | --- | --- |
| 客机状态 | 挂起,内存保留,期望快速恢复 | 正常关机,VM 停止 |
| 直通设备 | VM 进程仍在,GPU/USB/盘仍被占用;宿主继续耗电 | 全部释放,VM 停止 |
| 恢复 | 直通 GPU/音频/USB 经常无法正确复位(黑屏、手柄失联、盘异常) | 下次必须冷启动;对直通最稳 |
| 建议 | **不推荐** | **推荐** |

- 直通机睡眠唤醒失败后,常需**冷启动 PVE 宿主**才能恢复 GPU;收益小、风险大。
- Bazzite 电源菜单的「关机」只关**这台 VM**,不会关 PVE 宿主。
- 再开:宿主在运行 → PVE UI 启动或 `qm start <vmid>`;宿主也关了 → 开机后 `startup order=1` 自动拉起。
- 想用遥控器:见 [Flirc遥控开关机](Flirc遥控开关机.md)。

### 11.2 开机自启与遥控

- **开机自启**:attach 已设 `startup order=1`(宿主开机自动启动本 VM)
- **遥控开关机**:接入宿主侧 Flirc 方案 → 通用脚本 toggle,见 [Flirc遥控开关机](Flirc遥控开关机.md)(VMID 按实际改)
- **日常管理**:SSH 为主;游戏/画面操作在电视上(手柄)进行

### 11.3 日常维护

- **关机/冷停**:日常用 `qm shutdown <vmid>`;改直通配置前用 `qm stop <vmid>`
- **串流**:Sunshine/Moonlight 需电视开着或插假负载
- **盘不在位**:fstab 的 `nofail` 只保证客机启动不被卡住;QEMU 启动时若直通盘缺失可能直接失败,开机前确认盘在位
- **更新**:`sudo ujust update` 或 `sudo rpm-ostree update`;大版本更新后若 Steam 库/驱动异常,先重启再查
- **需要 noVNC**:用 `attach-gpu.sh --vmid <vmid> detach` 回退,维护完再接入

## 12. 排错速查

| 现象 | 处理 |
| --- | --- |
| 下载中断 | `.part` 会保留;重跑脚本续传。反复无进度或服务器不支持 Range/416 时用 `--force` 从头下载 |
| SHA 校验失败 | 若用 `--checksum-file`,先确认文件没有过期且含匹配文件名的那一行;实时 CHECKSUM 会重取一次。仍失败按提示用 `--force` |
| 下载提示磁盘满/只读 | 脚本会先做写探测;清理空间或检查 NFS root squash/CIFS 权限后重跑 |
| 建机提示找不到 ISO | 先跑 `bazzite-download.sh`;确认存储是 active(`pvesm status --content iso --enabled 1`);用 `--iso-store`/`--iso` |
| 多个 Bazzite ISO | `bash bazzite-deploy.sh --list-isos` 查看;交互选择或 `--iso`;非 TTY/`--dry-run` 必须 `--iso` |
| ISO 在第二个存储 | 脚本会搜索所有活动 ISO 存储;同名多处时用 `--iso-store` |
| 手动 scp 的 ISO 未校验 | 宿主机运行 `bazzite-download.sh --verify-only --file <路径>`;会生成 sidecar |
| ISO 不是 ISO9660/UDF | 文件可能截断或伪装;重新下载/上传,并用 `--verify-only` 核对 SHA |
| VMID 被占用 | 仅建机脚本:`--vmid` 换一个;不传时 100-300 自动顺延。attach 脚本不会顺延,必须给存在的 VMID |
| VM 名称不匹配 | 用 `--expect-name <实际名称>`;`--yes` 时必须给,避免 VMID 手误 |
| 直通预检失败 | 未做任何修改;按预检输出修设备/挂载/VM 状态后重跑;GPU 未绑 vfio 时可先 `--skip-gpu` |
| 直通中途失败 | attach-all 会自动恢复 conf 备份;若恢复失败退出 4,按提示 `cp -a <备份> <conf>` |
| 设备已拔掉但要去掉直通行 | 用 conf 中原始 by-id 路径 detach,或 `attach-disk.sh --scsi-index N detach`;拒绝删除系统盘卷 |
| 给 `/dev/sdX` 报不稳定路径 | 改用 `/dev/disk/by-id/...`;确需 sdX 时加 `--allow-unstable-devpath` |
| GPU 已有 romfile 被保留/要去掉 | 默认保留;要清空用 `--replace-pci-options` |
| 音频未 vfio | 按 [PCIe直通](PCIe直通.md) §1.2 让 GPU 与音频功能都绑定 `vfio-pci` |
| 大屏/桌面 HDMI 无声,仅 Dummy Output(或 `wpctl` 只有虚拟输出) | 多为同卡 GPU/音频被拆成两条 `hostpci`:客机 `pactl list cards` 无可用 HDMI profile、`/proc/asound/card*/eld#*` 全 0。关机并备份 conf 后合并为整卡:`qm set <vmid> -hostpci0 '0000:03:00,pcie=1,x-vga=1' -delete hostpci1`(地址/索引按实际 `qm config` 调整),冷启动;复核 `eld_valid 1` 与 `wpctl status` 的 HDMI sink(§8.6) |
| `qm start` 报 `failed to reset PCI device ... trying to continue` | 部分 GPU 不支持 PCI 复位;首次启动通常可继续。若启动失败/再次启动黑屏,冷启动 PVE 宿主后重试(§8.6) |
| noVNC 黑屏 | 直通后正常!画面在电视;需要控制台时用回退法([PCIe直通](PCIe直通.md) §1.6) |
| 电视无画面 | 线/输入源 → 回退法进系统查驱动/会话日志;驱动核对见 §9.6 |
| 客机 `lspci` 看不到直通显卡 | 宿主 `qm config` 核对 `hostpci`;冷启动 VM |
| `glxinfo` 显示 llvmpipe / 游戏卡顿 | 软件渲染:查对应驱动(`amdgpu`/`nvidia`)、`dmesg`、客机 `nomodeset`;更新后重启 |
| Vulkan/OpenGL 初始化失败 | 确认 Mesa/RADV 生效;`vulkaninfo` 查看详情;更新 Bazzite |
| `steamos-session-select` 报 `Unrecognized session` | `desktop` 是 SteamOS 写法;用 `plasma`/`gnome`,或先无参数运行列出名称(§7.2) |
| `steamos-session-select` 报 `/run/user/0/bus` | 不要用 sudo;以当前桌面用户执行,必要时导出 `XDG_RUNTIME_DIR`/`DBUS_SESSION_BUS_ADDRESS` |
| 终端出现 `]3008;start=...` / `]3008;end=...` | systemd OSC 3008 上下文序列,无害;按 §7.7 关闭 |
| 游戏模式黑屏卡住 | `Ctrl+Alt+F3` 进 TTY;`steamos-session-select plasma` |
| 手柄不识别 | 宿主 `lsusb -d 045e:02fe` → 客机 `lsmod`/`sudo dmesg` 确认 xone 绑定 → [Xbox直通](Xbox直通.md);旧款试 `045e:02e6` |
| 客机没有 `/sys/class/xone/` | 新版 xone 可能在 `/sys/bus/usb/drivers/xone-dongle/`;看 `lsmod` 与 `dmesg`(§9.4) |
| 游戏盘不显示 | 宿主 `qm config` 看 `scsiN`;客机 `lsblk`;重跑 `bazzite-init.sh`(已幂等,`--skip-format`) |
| 盘上有 BitLocker/旧数据 | `bazzite-init.sh` 会整盘格式化;先备份,确认后再输入 `YES`(§9.2) |
| init 拒绝挂载点 | `--mount` 不能含空白/`#`/关键路径;先 `realpath` 看实际路径;`$MOUNT` 被旧盘占用先 `umount` |
| init 检测到多个桌面用户 | 加 `--user <名称>`;`sudo -i` 下尤其要注意 |
| init 格式化后 fstab/挂载失败 | fstab 会自动回滚;盘已是 ext4,修复后重跑加 `--skip-format` |
| init 不想再格式化 | 盘带 `label=bazzite-games` 时默认跳过;要重来用 `--force-format` |
| Steam 库添加不了 | 确认 `findmnt /var/mnt/games`、属主;Game Mode/无键鼠用 §10.4 的百分号编码 URL;Flatpak Steam 才需要 override |
| Steam 存储页没有“让我在另一个位置选择” | 该入口在桌面 Steam 的 Storage `+` 菜单;Game Mode 不提供;或直接用 §10.4 的 URL 方法 |
| 疑似 Flatpak 版 Steam | `flatpak ps` / `pgrep -af steam` / `flatpak list`;原生版优先,Flatpak 需 `flatpak override`(§10.5) |
| 权限不足/无法写入 | `ls -ld /var/mnt/games /var/mnt/games/SteamLibrary/steamapps`;必要时手动 `chown -R` |
| 分辨率不对 | 电视 EDID;gamescope `-W/-H` 参数(§9.5) |
| SSH 连不上 | `systemctl status sshd`;firewalld 放行;确认 IP |
| 脚本下载失败/语法错误 | 用 §4.3 的 `.tmp` + `bash -n` 循环重下;不要直接执行半截文件 |
| 关机变重启/挂起异常 | 直通机勿用睡眠;彻底关机走宿主 `qm shutdown`(§11.1) |

## 13. 命令速查

```bash
# 下载 / 建机(宿主)
cd /root/scripts
bash bazzite-download.sh --dry-run && bash bazzite-download.sh
bash bazzite-download.sh --verify-only --file /var/lib/vz/template/iso/bazzite-deck-stable-live-amd64.iso
bash bazzite-deploy.sh --list-isos
bash bazzite-deploy.sh --dry-run && bash bazzite-deploy.sh

# 安装后摘 ISO / 改引导(宿主,先关机)
qm shutdown <vmid>
qm set <vmid> -delete ide2
qm set <vmid> -boot order=scsi0
qm start <vmid>

# 直通接入 / 回退(宿主,关机)
bash attach-all.sh --vmid <vmid> --disk /dev/disk/by-id/<盘> --dry-run
bash attach-all.sh --vmid <vmid> --disk /dev/disk/by-id/<盘>
bash attach-all.sh --vmid <vmid> --disk /dev/disk/by-id/<盘> --yes --expect-name bazzite
bash attach-gpu.sh --vmid <vmid> detach
bash attach-usb.sh --vmid <vmid> --vidpid 045e:02fe detach
bash attach-disk.sh --vmid <vmid> --disk /dev/disk/by-id/<盘> detach
bash attach-disk.sh --vmid <vmid> --scsi-index 1 detach

# 客机内(SSH)
curl -fL --retry 5 --retry-delay 3 --connect-timeout 15 -o bazzite-init.sh.tmp \
  "https://raw.githubusercontent.com/venusir/pve/main/scripts/bazzite-init.sh" \
  && bash -n bazzite-init.sh.tmp && mv -f bazzite-init.sh.tmp bazzite-init.sh && chmod +x bazzite-init.sh
sudo ./bazzite-init.sh --disk /dev/disk/by-id/<客机内盘> --dry-run
sudo ./bazzite-init.sh --disk /dev/disk/by-id/<客机内盘>
findmnt /var/mnt/games
ls -ld /var/mnt/games/SteamLibrary /var/mnt/games/SteamLibrary/steamapps

# 会话切换(不要 sudo)
steamos-session-select plasma        # 桌面
steamos-session-select gamescope     # 游戏模式
steamos-session-select               # 列出可用会话

# Steam 库(Game Mode/无键鼠;Steam 需运行,不要 sudo;路径需百分号编码)
path=/var/mnt/games/SteamLibrary
enc=$(printf %s "$path" | od -An -tx1 | tr -d ' \n' | sed 's/../%&/g')
steam "steam://addlibraryfolder/$enc"

# 手柄 / xone
lsusb -d 045e:02fe
lsmod | grep -E 'xone|xpadneo'
ls /sys/class/xone/ 2>/dev/null || ls /sys/bus/usb/drivers/xone-dongle/
sudo dmesg | grep -iE 'xone|045e' | tail -20

# 驱动核对(客机内)
lspci -nnk | grep -A3 -iE 'VGA|Display'
ls -l /dev/dri/
glxinfo -B | grep -E 'OpenGL renderer|OpenGL version'
vulkaninfo --summary | grep -E 'driverName|deviceName'

# 关闭 OSC 3008 终端提示(重连生效)
sudo rm -f /etc/profile.d/80-systemd-osc-context.sh
sudo ln -sf /dev/null /etc/tmpfiles.d/20-systemd-osc-context.conf

# 电源(宿主)
qm shutdown <vmid>    # 日常关机
qm stop <vmid>        # 冷停(改直通配置前)
qm start <vmid>       # 再开

# 仅 Flatpak Steam(桌面用户,勿 sudo)
flatpak override --user --filesystem=/var/mnt/games com.valvesoftware.Steam
```

## 关联文档

- [README.md](README.md) — 仓库索引与快速入口
- [PCIe直通](PCIe直通.md) / [Xbox直通](Xbox直通.md) — PVE 通用直通指南
- [Flirc遥控开关机](Flirc遥控开关机.md) — 遥控开关 VM
- [Windows10-11虚拟机部署指南.md](Windows10-11虚拟机部署指南.md) — 另一客机系统参考(方案沿革 §11)

## 参考来源

- Bazzite 下载页:<https://bazzite.gg>;直链与校验:`https://download.bazzite.gg/bazzite-deck-stable-live-amd64.iso`、`...-CHECKSUM`
- Bazzite 安装指南(Anaconda 流程 / Secure Boot / 首启):<https://docs.bazzite.gg/General/Installation_Guide/install-guide/>
- Bazzite FAQ(Steam 属于基础镜像):<https://docs.bazzite.gg/General/FAQ/>
- Bazzite 官方对虚拟显示/假负载立场:<https://github.com/ublue-os/bazzite/issues/2200>
- systemd OSC 3008 规范:<https://uapi-group.org/specifications/specs/osc_context/>
- xone 驱动(维护分支):<https://github.com/dlundqvist/xone>
- Steam 库路径帮助:<https://help.steampowered.com/zh-cn/faqs/view/4BD4-4528-6B2E-8327>
- Proxmox GPU 直通排错:<https://forum.proxmox.com/threads/issues-passing-through-gpu-to-remote-gaming-vm.167641/>
- Gamescope 参数与会话:<https://botmonster.com/self-hosting/gamescope-desktop-linux-hdr-vrr-fps-limiting-steam/>
