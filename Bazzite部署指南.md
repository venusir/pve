# PVE 部署 Bazzite Deck 游戏虚拟机(显卡/硬盘/手柄直通)

> 存档日期:2026-11-28(三阶段脚本重构版;原 Bazzite 游戏机 2026-06 部署、2026-09 退役)
> 适用:Proxmox VE 8.x/9.x;**KVM 全虚拟化**(非 LXC——Bazzite 是完整桌面 OS,共享宿主内核的容器无法承载,显卡独占直通亦仅 KVM 支持)
> 示例环境:见 [README.md](README.md)(作者实测,仅参考);命令中的 GPU/音频 ID、PCI 地址与磁盘 by-id 请用 `lspci -nn` / `lsblk` 替换
> 版本:Bazzite **Deck 游戏版**(`bazzite-deck-stable-live-amd64.iso`,gamescope 手柄优先)
> 关联:[README.md](README.md) · [PCIe直通](PCIe直通.md) · [Xbox直通](Xbox直通.md)

```text
下载镜像(§2)→ 校验与放置(§3)→ 宿主前置(§4)→ 建机(§5)
  → noVNC 安装(§6)→ 首启/SSH(§7)→ 直通接入(§8)
  → 客机初始化(§9)→ Steam 额外存储(§10)→ 日常/排错(§11-§13)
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
| [attach-all.sh](scripts/attach-all.sh) | PVE 宿主机 | 显卡/音频/USB/直通盘组合接入 + `vga none` + 自启 |

## 2. 下载镜像

### 2.1 在 PVE 宿主机直接下载(推荐)

```bash
mkdir -p /root/scripts && cd /root/scripts
curl -fL --retry 5 --retry-delay 3 --connect-timeout 15 --max-time 300 \
  -o bazzite-download.sh.tmp \
  "https://raw.githubusercontent.com/venusir/pve/main/scripts/bazzite-download.sh" \
  && bash -n bazzite-download.sh.tmp \
  && mv -f bazzite-download.sh.tmp bazzite-download.sh \
  && chmod +x bazzite-download.sh

bash bazzite-download.sh --dry-run    # 看 URL/校验源/活动存储/空间
bash bazzite-download.sh              # 输 Y 开始下载
```

默认源(2026-11-28 验证可访问):

- ISO:`https://download.bazzite.gg/bazzite-deck-stable-live-amd64.iso`(约 9.2GB,支持 Range)
- 校验:`<ISO-URL>-CHECKSUM`(单行 `<sha256>  <文件名>`;脚本运行时现取,**不硬编码**;stable 更新后哈希会变)

脚本行为:

- 只使用**活动且已启用**的 ISO 存储(`pvesm status --content iso --enabled 1`,NFS/CIFS 还要求已挂载);多存储时:目标已存在于唯一存储就用它,否则只有一个活动存储才自动选,多个则要求 `--iso-store`
- 下载到 `.part`,中断后重跑自动续传;**SHA256 是唯一接受标准**,HEAD 的 Content-Length 只用于空间/进度,不会因大小不符删除校验正确的分片
- 目标已存在且校验通过 → 直接跳过;**`--force` 现在总是重新下载**(旧文件保留到新文件通过校验)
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

### 4.1 直通状态核对

IOMMU/VFIO 的宿主配置沿用旧配置,不重复展开;异常时回查 [PCIe直通](PCIe直通.md) §1.2。

```bash
# 显卡/音频应已被 vfio-pci 接管(地址与 ID 以实际 lspci 为准)
lspci -nnk | grep -A3 -iE 'VGA|Display|Audio'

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

若被占用:先停用对应 VM,再用 `qm set <vmid> -delete hostpci0` / `-delete usb0` / `-delete scsi1` 移除,或使用 `scripts/attach-*.sh ... detach`。设备具体被谁占用由读者自行判断。

接入脚本也会在改动前扫描其他 VM 的配置;发现同一 GPU/音频、USB VID:PID 或直通盘已被其他 VM 引用时会直接拒绝。

### 4.2 拉取脚本

```bash
mkdir -p /root/scripts && cd /root/scripts
for s in bazzite-download bazzite-deploy bazzite-init attach-gpu attach-usb attach-disk attach-all; do
  curl -fL --retry 5 --retry-delay 3 --connect-timeout 15 --max-time 300 \
    -o "$s.sh.tmp" "https://raw.githubusercontent.com/venusir/pve/main/scripts/$s.sh" \
    || { echo "下载失败: $s"; break; }
  bash -n "$s.sh.tmp" || { echo "脚本语法错误: $s"; break; }
  mv -f "$s.sh.tmp" "$s.sh"
done
chmod +x *.sh
```

`bazzite-init.sh` 是客机内脚本;§7 会在客机内重新获取,也可从宿主 `/root/scripts/` scp 过去。

## 5. 建机

```bash
cd /root/scripts
bash bazzite-deploy.sh --list-isos  # 可选:先看活动存储里的候选(TSV)
bash bazzite-deploy.sh --dry-run    # 核对 ISO/存储/VMID/资源
bash bazzite-deploy.sh              # 输 Y 创建
```

创建内容:q35 + OVMF(UEFI,不预置 Secure Boot 密钥)+ host CPU 4 核 + 16G + 128G VirtIO SCSI(IO Thread)+ VirtIO 网卡 + ISO 光驱 + `ostype l26` + QEMU agent;**不挂直通设备、不用 TPM**。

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
2. **安装目标 (Installation Destination)**:只勾选那块 **128G 虚拟盘**(`scsi0`)。此时直通盘还没接入,不存在选错数据盘的风险;分区方式用**自动 (Automatic)**,安装会清空该虚拟盘。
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
| 安装器看不到磁盘 | 确认 VM 配置有 `scsi0` 且 SCSI 控制器为 VirtIO SCSI;必要时重开安装器 |
| 分辨率低/鼠标偏移 | noVNC 的正常现象,不影响安装;装完进桌面后可调显示 |
| 安装耗时很长 | 9GB 级镜像解压 + 首次部署,耐心等待;看 Anaconda 进度与安装详情 |

## 7. 首启与 SSH

### 7.1 首次启动与桌面模式

- Deck 镜像首次启动会自动进入 **Steam 游戏模式 (gamescope)**;游戏模式需要 Steam 账户,没有账户时先切桌面模式。
- 切桌面模式:游戏模式电源菜单 → **切换到桌面模式**;或 `Ctrl+Alt+F3` 进 TTY(noVNC 下可用控制台菜单的「发送组合键」),登录后执行:
  ```bash
  steamos-session-select plasma
  ```
  > Bazzite 的会话名以 `steamos-session-select` 无参数输出为准:KDE 用 `plasma`,GNOME 镜像用 `gnome`;`desktop` 是 SteamOS 写法,在 Bazzite 会报 `Unrecognized session`。
  >
  > **不要加 `sudo`**:该命令要连当前桌面用户的 D-Bus;`sudo` 会去找 `/run/user/0/bus` 而报 `failed to connect to ... /run/user/0/bus`。需要提权时它内部走 polkit。
- noVNC 分辨率低属正常;切回图形会话用 `Ctrl+Alt+F1` / `F2`(以实际会话为准)。

### 7.2 确认网络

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

### 7.3 启用 SSH

Bazzite 内置了 SSH 配方,优先用它(在**宿主终端/桌面模式**执行,不要在 Distrobox/Toolbox 里执行):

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

> 可选更新系统:`sudo ujust update`(或 `sudo rpm-ostree update`)。首次联网更新可能较慢,可稍后再做。

### 7.4 防火墙与首次连接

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

### 7.5 在客机内获取初始化脚本

脚本是 ASCII 路径,可直接在客机内下载:

```bash
curl -fLO "https://raw.githubusercontent.com/venusir/pve/main/scripts/bazzite-init.sh"
chmod +x bazzite-init.sh
```

或从宿主机传:`scp /root/scripts/bazzite-init.sh <用户>@<VM-IP>:~/`

> **此处只下载,不要现在执行**:直通盘要到 §8 才接入,`--disk` 要用 §9.2 在客机内查到的路径;§9.3 才运行 `sudo ./bazzite-init.sh ...`。现在把脚本放好即可,也可以留到 §9.3 再下载。

此后管理以 SSH 为主,游戏画面只走电视。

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
| GPU + 音频 | 自动检测 vfio-pci 显示设备,音频优先取同总线 `.1` | 否 | `--gpu` / `--audio-addr` / `--audio-id`(非 .1 布局) |
| USB | 默认 Xbox 示例 `045e:02fe`,不列设备菜单 | 否 | `--vidpid`;设备不在时预检直接失败;`--skip-usb` 跳过 |
| 直通盘 | 无默认 | **是**(未给 `--disk` 且不是 `--dry-run`/`--yes`):列出候选后输入编号 | `--disk`;`--dry-run` 只列候选;`--yes` 时必须给 `--disk` |
| 最终确认 | 一次 `Y` | 是(除非 `--yes`) | `--yes --expect-name <VM名>` |

- 自动检测到**多块** vfio 显卡/音频时,脚本会列出并要求 `--gpu` / `--audio-addr` 指定;找不到音频时只警告并仅接显卡。
- USB **不按设备名选择**,只按 VID:PID;要接其他设备必须显式 `--vidpid`。
- 磁盘选择发生在最终确认之前,「选择不算确认」;输入非编号会取消。

### 8.3 推荐流程

**① 干跑(必做,只读)**

```bash
qm stop <vmid>      # 运行中先关机
cd /root/scripts
bash attach-all.sh --vmid <vmid> --dry-run
```

会逐组件预检,并列出可直通的磁盘候选;不提问、不备份、不修改。

**② 交互接入**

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

- `attach-gpu.sh`:显卡 + 音频(自动检测 vfio-pci 显示设备与同总线 `.1` 音频,选空闲 `hostpciN`,默认 `x-vga=1`)
- `attach-usb.sh`:Xbox 适配器(默认 VID:PID `045e:02fe`,`usb3=0`;已直通时显式 `--usb3` 会更新现有行)
- `attach-disk.sh`:直通数据盘(自动选空闲 `scsiN`,整盘直通,不格式化;`/dev/sdX` 会解析为 by-id)
- `qm set -vga none`、`qm set -startup order=1`
- 最后用 `qm config` 核对 `hostpci*`、`usb*`、`scsi*`、`vga: none`、`startup: order=1`

conf 备份位置:`/root/backup/vm-<vmid>-attach-<时间戳>-<pid>.conf`。

### 8.5 参数速查

| 参数 | 说明 |
| --- | --- |
| `--disk PATH` | 直通盘;不给则交互选盘(`--yes` 时必须给) |
| `--scsi-index N` | 指定直通盘的 scsi 索引(默认自动找空闲) |
| `--gpu ADDR` / `--audio-addr ADDR` / `--audio-id ID` | 非默认硬件时指定;音频默认由 GPU 同总线 `.1` 推导 |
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

### 8.6 成功标志

`qm config <vmid>` 应出现(新 VM 通常为):

```text
hostpci0: <GPU 地址>,pcie=1,x-vga=1
hostpci1: <音频地址>,pcie=1
vga: none
usb0: host=<VID:PID>,usb3=0
scsi1: /dev/disk/by-id/<盘>
startup: order=1
```

> 索引可能因已有设备顺延(如 `hostpci2`、`usb1`、`scsi2`),地址可能带 `0000:` 前缀,以实际 `qm config` 为准。手动硬改过 `romfile=` 等 hostpci 选项时,重跑默认保留;要清掉用 `--replace-pci-options`。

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
- 需要桌面或 TTY:`Ctrl+Alt+F3` 进 TTY(输用户名/密码),或 `steamos-session-select plasma`(会话名以无参数运行 `steamos-session-select` 的输出为准)。

### 9.2 在客机内找直通盘

**不要照抄宿主机的 by-id(ata-… / nvme-…)**——那是宿主视角。客机内看到的是 QEMU virtio-scsi 设备:

```bash
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS,MODEL,SERIAL
ls -l /dev/disk/by-id/ | grep -v part
```

- 常见名称:`/dev/sdb`、`/dev/vdb`,或 `/dev/disk/by-id/<客机内盘>`。
- 按**容量/型号**认准直通盘,不要选系统盘(`scsi0`);具体 `scsiN` 与 by-id 的对应关系用 `lsblk` 确认。
- 此时盘一般**没有文件系统**(FSTYPE 为空),属正常——下一步脚本会格式化。
- 记下完整路径,后面 `--disk` 直接用它;如果盘上已有数据,先确认可以清空。

### 9.3 运行初始化脚本

前置:已在 Bazzite 客机内,脚本在 `~/`,知道直通盘路径(§9.2),安装时创建的用户有 `sudo` 权限。

**① 干跑(只读,先看计划)**

```bash
chmod +x bazzite-init.sh
sudo ./bazzite-init.sh --dry-run \
  --disk /dev/disk/by-id/<客机内盘>
```

计划会列出:设备/父盘/容量、文件系统与是否将格式化、挂载点、属主、SteamLibrary、fstab 状态、sshd 状态、Steam 形态。**dry-run 不做任何修改。**

**② 正式执行**

```bash
sudo ./bazzite-init.sh \
  --disk /dev/disk/by-id/<客机内盘>
```

执行顺序:

1. **安全预检**(只读):必须是块设备;拒绝系统/根盘;拒绝已挂载、swap、LVM/RAID/加密/ZFS/bcache 占用的盘;检查挂载点是否被其他设备占用;`--mount` 先 `realpath` 规范化并拒绝系统关键路径。
2. **检测桌面用户**:默认取 `SUDO_USER`;`sudo -i`/root shell 下自动枚举 UID 1000–59999 的桌面用户,多于一个时要求 `--user`。
3. **sshd 尽早启用**:镜像含 `sshd.service` 就 `enable --now`;没有则打印 `rpm-ostree install openssh-server` → 重启 → 重跑的顺序,不自动重启。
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
| `目标盘包含系统/根文件系统` | 选错盘了;按容量/型号重选,别选 128G 系统盘 |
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

> 不同 xone 版本路径不同:可能在 `/sys/class/xone/`(`dongle0`),也可能在 `/sys/bus/usb/drivers/xone-dongle/`。`lsusb` 能看到设备但两处都没有,查 `sudo dmesg` 的固件加载错误(见 [Xbox直通](Xbox直通.md) §3)。

配对:按住适配器侧面的圆键至闪烁 → 按住手柄**顶部 USB 口旁的小圆钮**(不是 logo 键)至闪烁 → 等待灯常亮。

- 手柄不识别:确认 VM 配置有 `usb*: host=045e:02fe`;冷启动 VM;宿主 `lsusb` 确认适配器在位;换碱性电池/查固件。
- Linux 链路(xone/SELinux)深度排错见 [Xbox直通](Xbox直通.md) §3。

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

若 `steamapps` 属主不是你的桌面用户,Steam 能创建库却无法写入游戏;按 §10.4 的 `chown -R` 修正。

### 10.2 进入桌面模式

游戏模式下 Steam 大屏 UI 可能隐藏"手动浏览路径"入口,添加库在桌面模式完成:

- Steam 电源菜单 → 切换到桌面模式;或
- `Ctrl+Alt+F3` 进 TTY → `steamos-session-select plasma`

桌面画面走直通显卡(电视);noVNC 仍是黑屏,属正常。

### 10.3 添加游戏库

1. 打开 Steam 客户端
2. 左上角 **Steam → 设置 → 存储**
3. 当前盘旁点击 **+** → **"让我在另一个位置选择"**(英文界面 Add Drive / Let me choose another location)
4. 浏览到 `/var/mnt/games/SteamLibrary`,点击 **添加**
5. 存储列表出现新盘符即成功

> **没有键鼠 / 不方便切桌面**:Steam 运行中,在客机 SSH(以 `venusir`,不要 `sudo`)执行:
> ```bash
> mkdir -p /var/mnt/games/SteamLibrary/steamapps
> path=/var/mnt/games/SteamLibrary
> enc=$(printf %s "$path" | od -An -tx1 | tr -d ' \n' | sed 's/../%&/g')
> steam "steam://addlibraryfolder/$enc"
> ```
> 路径必须**完整百分号编码**(未编码的绝对路径会被 Steam 静默忽略);Steam 异步更新,等 30–60 秒后验证:
> ```bash
> grep -n 'var/mnt/games' ~/.local/share/Steam/steamapps/libraryfolders.vdf
> ls -ld /var/mnt/games/SteamLibrary/steamapps
> ```
> 实测(2026-11-28):Game Mode + 仅手柄环境下该方案成功——VDF 出现该路径、`steamapps` 创建,Game Mode 存储页可见新盘。若仍不行,用 `steam "steam://open/console"` 后在 Console 输入 `library_folder_add /var/mnt/games/SteamLibrary`。

### 10.4 回游戏模式验证

Steam 电源菜单 → 切换回游戏模式;库中应能看到新存储。若库不显示:

```bash
mountpoint -q /var/mnt/games && echo mounted
ls -ld /var/mnt/games/SteamLibrary
grep -A2 'BEGIN bazzite-init' /etc/fstab
```

- 未挂载 → `sudo mount /var/mnt/games`(检查 fstab/UUID)
- 属主不对 → `sudo chown -R <用户>:<组> /var/mnt/games`(接管已有库时手动执行;脚本默认不递归,避免误改大目录)
- 仍不显示 → 重启 Steam 或注销重登

### 10.5 仅当 Steam 是 Flatpak 时

先确认:

```bash
flatpak list --app | grep com.valvesoftware.Steam
```

若确实安装的是 Flatpak 版,以**桌面用户**执行(不要加 sudo):

```bash
flatpak override --user --filesystem=/var/mnt/games com.valvesoftware.Steam
```

然后重启 Steam。原生 Steam 不需要这一步。

### 10.6 没有电视/键鼠时的回退

- 手柄可当键鼠:右摇杆移动、RT 左键、LT 右键、A 回车;Steam 设置 → 控制器 → 桌面配置
- 必须用 noVNC 时:关机 → `bash attach-gpu.sh --vmid <vmid> detach` → 开机进桌面(std VGA)→ 加完库后再 `attach-all.sh` 恢复。这是旧版无电视场景的回退法,**不是常规步骤**
- 旧文档里的 `startx` 不再是主方案;`steamos-session-select plasma` 即可

## 11. 收尾与日常

- **开机自启**:attach 已设 `startup order=1`(宿主开机自动启动本 VM)
- **遥控开关机**:接入宿主侧 Flirc 方案 → 通用脚本 toggle,见 [Flirc遥控开关机](Flirc遥控开关机.md)(VMID 按实际改)
- **日常管理**:SSH 为主;游戏/画面操作在电视上(手柄)进行
- **关机**:日常用 `qm shutdown <vmid>`;改直通配置前用 `qm stop <vmid>` 冷停
- **串流**:Sunshine/Moonlight 需电视开着或插假负载
- **盘不在位**:fstab 的 `nofail` 只保证客机启动不被卡住;QEMU 启动时若直通盘缺失可能直接失败,开机前确认盘在位
- **更新**:`sudo ujust update` 或 `sudo rpm-ostree update`;大版本更新后若 Steam 库/驱动异常,先重启再查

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
| 直通预检失败 | 未做任何修改;按预检输出修设备/挂载/VM 状态后重跑 |
| 直通中途失败 | attach-all 会自动恢复 conf 备份;若恢复失败退出 4,按提示 `cp -a <备份> <conf>` |
| 设备已拔掉但要去掉直通行 | 用 conf 中原始 by-id 路径 detach,或 `attach-disk.sh --scsi-index N detach`;拒绝删除系统盘卷 |
| 给 `/dev/sdX` 报不稳定路径 | 改用 `/dev/disk/by-id/...`;确需 sdX 时加 `--allow-unstable-devpath` |
| GPU 已有 romfile 被保留/要去掉 | 默认保留;要清空用 `--replace-pci-options` |
| 音频未 vfio | 按 [PCIe直通](PCIe直通.md) §1.2 让 GPU 与音频功能都绑定 `vfio-pci` |
| noVNC 黑屏 | 直通后正常!画面在电视;需要控制台时用回退法([PCIe直通](PCIe直通.md) §1.6) |
| 电视无画面 | 线/输入源 → 回退法进系统查驱动/会话日志;驱动核对见 §9.6 |
| 客机 `lspci` 看不到直通显卡 | 宿主 `qm config` 核对 `hostpci`;冷启动 VM |
| `glxinfo` 显示 llvmpipe / 游戏卡顿 | 软件渲染:查对应驱动(`amdgpu`/`nvidia`)、`dmesg`、客机 `nomodeset`;更新后重启 |
| Vulkan/OpenGL 初始化失败 | 确认 Mesa/RADV 生效;`vulkaninfo` 查看详情;更新 Bazzite |
| 游戏模式黑屏卡住 | `Ctrl+Alt+F3` 进 TTY;`steamos-session-select plasma` |
| 手柄不识别 | 宿主 `lsusb -d 045e:02fe` → 客机 `lsmod`/`sudo dmesg` 确认 xone 绑定 → [Xbox直通](Xbox直通.md);旧款试 `045e:02e6` |
| 游戏盘不显示 | 宿主 `qm config` 看 `scsiN`;客机 `lsblk`;重跑 `bazzite-init.sh`(已幂等,`--skip-format`) |
| init 拒绝挂载点 | `--mount` 不能含空白/`#`/关键路径;先 `realpath` 看实际路径;`$MOUNT` 被旧盘占用先 `umount` |
| init 检测到多个桌面用户 | 加 `--user <名称>`;`sudo -i` 下尤其要注意 |
| init 格式化后 fstab/挂载失败 | fstab 会自动回滚;盘已是 ext4,修复后重跑加 `--skip-format` |
| init 不想再格式化 | 盘带 `label=bazzite-games` 时默认跳过;要重来用 `--force-format` |
| Steam 库添加不了 | 确认 `findmnt /var/mnt/games`、属主;Game Mode/无键鼠时用 §10.3 的 `steam://addlibraryfolder`(**路径需百分号编码**);Flatpak Steam 才需要 override |
| 权限不足/无法写入 | `ls -ld /var/mnt/games /var/mnt/games/SteamLibrary/steamapps`;必要时手动 `chown -R` |
| 分辨率不对 | 电视 EDID;gamescope `-W/-H` 参数(§9.5) |
| SSH 连不上 | `systemctl status sshd`;firewalld 放行;确认 IP |
| 脚本下载失败/语法错误 | 用 §4.2 的 `.tmp` + `bash -n` 循环重下;不要直接执行半截文件 |
| 关机变重启/挂起异常 | 直通机勿用睡眠;彻底关机走宿主 `qm shutdown` |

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
# Steam 库(Game Mode/无键鼠;Steam 需在运行,勿 sudo;路径需百分号编码)
path=/var/mnt/games/SteamLibrary
enc=$(printf %s "$path" | od -An -tx1 | tr -d ' \n' | sed 's/../%&/g')
steam "steam://addlibraryfolder/$enc"
systemctl --user status gamescope-session-plus@steam.service
ls /sys/class/xone/ 2>/dev/null || ls /sys/bus/usb/drivers/xone-dongle/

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
- Proxmox GPU 直通排错:<https://forum.proxmox.com/threads/issues-passing-through-gpu-to-remote-gaming-vm.167641/>
- Gamescope 参数与会话:<https://botmonster.com/self-hosting/gamescope-desktop-linux-hdr-vrr-fps-limiting-steam/>
