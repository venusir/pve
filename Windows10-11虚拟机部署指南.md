# PVE 部署 Windows 10/11 虚拟机指南(单文档版)

> 存档日期:2026-09-05(全流程实测修订;单文档化合并重装、企业版与 Web 界面建机存档)
> 适用:Proxmox VE 8.x/9.x;Windows 10 / Windows 11
> 示例环境:见 [README.md](README.md)(作者实测,仅参考);硬件 ID/PCI 地址请按本机 `lspci`/`lsblk` 替换
> 关联(顶层 PVE 通用直通指南):[PCIe直通](PCIe直通.md) / [Xbox直通](Xbox直通.md)

---

## 1. 总览

```
宿主机前置(§2) → 镜像与版本选择(§3) → 阶段A 建机脚本(§4) → noVNC 装系统(§5)
  → 系统配置五连(§6) → 阶段B 接入直通(§7) → 点亮画面与收尾(§8)
  → 踩坑速查(§9) → 命令速查(§10) → 附录:客厅方案决策档案(§11,已放弃)
  → 附录:Web 界面建机(§12,可选)
```

- 建机脚本(仓库 `scripts/`):**win11-htpc-deploy.sh**(Windows 建机/直通)、**win10-11-deploy.sh**(RDP 专用,Win10/11/LTSC 通用);直通接入用 **[scripts/attach-all.sh](scripts/attach-all.sh)**(客机无关;另有 gpu/usb/disk 原语)——使用前拉 GitHub 最新版
- Windows 10 与 11 差异已内嵌标注;不想用脚本可按 §12 用 Web 界面创建(RDP 专用)

## 2. 宿主机前置(一次性)

```bash
# 内核参数生效 + IOMMU 启用(预期有 DMAR/IOMMU 输出)
dmesg | grep -i -e DMAR -e IOMMU | head -3
# 待直通显卡已被 vfio-pci 接管
lspci -nnk | grep -A3 -iE 'VGA|Display controller'
```

未配置过直通的机器按以下就位(Intel / AMD 平台;详见 [PCIe直通](PCIe直通.md)):
1. BIOS:开 **VT-d / SVM(IOMMU)**、**Above 4G Decoding**(大显存卡必需)、ErP(可选)
2. `/etc/default/grub` 的 `GRUB_CMDLINE_LINUX_DEFAULT` 追加(按平台二选一):Intel `intel_iommu=on iommu=pt initcall_blacklists=sysfb_init nomodeset`;AMD `amd_iommu=on iommu=pt initcall_blacklists=sysfb_init nomodeset` → `update-grub` → 重启
3. `/etc/modprobe.d/vfio.conf` 写 `options vfio-pci ids=<显卡ID>,<音频ID>`(以 `lspci -nn` 实测为准),`/etc/modules` 加 `vfio vfio_iommu_type1 vfio_pci` → `update-initramfs -u -k all` → 重启
4. 验证:`lspci -nnk` 显示 `Kernel driver in use: vfio-pci`

## 3. 镜像与版本选择

### 3.1 下载

- 微软官网下载 Win10/11 **ISO 磁盘映像**(不是 Media Creation Tool)
- 版本选择注意:
  - 微软消费者版镜像(如 `Win11_25H2_Chinese_Simplified...iso`)**只含家庭版/专业版系列,不含企业版**;企业版镜像走 Eval Center(90 天评估,到期非正版)或组织 VL 渠道
  - **远程桌面(RDP)主机功能仅专业版/企业版及以上**;家庭版装好也没有 RDP,只能第三方远程(RustDesk/ToDesk)——有远程需求直接装专业版

### 3.2 上传

- **⚠️ 大文件别用浏览器上传**(进度条卡 100% 的经典坑)——scp 直传:

```powershell
scp .\Win11.iso root@<PVE-IP>:/var/lib/vz/template/iso/
```

- **⚠️ ISO 目录里保留多个 Windows 镜像时,deploy 自动检测可能选错**——只留要用的那份,或用 `--win-iso` 显式指定

## 4. 阶段 A:一键建机

```bash
bash win11-htpc-deploy.sh --dry-run    # 核对 ISO/存储/VMID
bash win11-htpc-deploy.sh              # 输 Y 创建
```

> 建机脚本位于仓库 `scripts/`(`scripts/win11-htpc-deploy.sh`、`scripts/win10-11-deploy.sh`);上传到宿主后按上面的裸脚本名执行。

创建内容:q35 + OVMF(UEFI)+ Secure Boot 预置密钥 + TPM 2.0 + host CPU + VirtIO SCSI(IO Thread)+ VirtIO 网卡 + QEMU Agent + 双光驱(系统 ISO + virtio-win,后者缺失自动下载)。

**参数**:`--vmid`(默认 200 自动顺延)/ `--memory` / `--cores` / `--disk-size` / `--win-iso` / `--storage` / `--iso-store` / `--debug`。

**Windows 10 用户**:脚本 `ostype` 固定为 win11,建机后补一条 `qm set <vmid> -ostype win10` 即可,其余通用(Win10 建议同样 q35+OVMF+TPM 一套,便于以后直升 Win11)。

> **RDP 专用(无直通)**:只需要远程桌面、不接物理显示器时,改用 [scripts/win10-11-deploy.sh](scripts/win10-11-deploy.sh)。它支持 Win10/Win11/LTSC 自动识别、`--iso` 指定宿主机本地 ISO,建机后按 §6.5 开启 RDP 即可。不想用脚本可按 §12 走 Web 界面。

**⚠️ 脚本异常先核对版本**(历史 bug:静默退出/detect_iso 非零/pvesm path 传存储名返回空/名称正则漏空格,均已修复):

```bash
grep -c storage.cfg win11-htpc-deploy.sh        # ≥1 为新版(attach-all 家族为 scripts/ 新脚本,无需版本核对)
```

## 5. noVNC 安装系统

1. Web UI → VM → 控制台(noVNC)→ 启动
2. **磁盘不可见是正常的**(无 VirtIO 驱动):「加载驱动程序」→ virtio-win 光驱 → `vioscsi\w11\amd64`(Win10 用 `\w10\` 目录;旧版 ISO 为 `viostor\w11\amd64`)
3. **⚠️⚠️ 选盘警告(最易翻车)**:有直通盘时,安装程序会把无分区表的直通盘显示为**未分配空间**:

| 安装程序列出的盘 | 大小 | 处置 |
| --- | --- | --- |
| QEMU 虚拟盘 | 系统盘容量(如 128G) | ✅ 删除分区 → 新建 → 安装 |
| 直通盘(显示为未分配) | 实际容量(如 931G) | ❌ **绝不选中**——那是数据盘,留给装完后由磁盘管理处理 |

   → 判断只看容量。
4. OOBE 卡联网:`Shift+F10` → `OOBE\BYPASSNRO` → 回车自动重启 →「我没有 Internet 连接」→ 建**本地账户**(自动登录需要)。个别版本命令无效用注册表法:
   ```cmd
   reg add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\OOBE" /v BypassNRO /t REG_DWORD /d 1 /f
   shutdown /r /t 0
   ```
5. 装完自动重启时 **OVMF 可能再次进安装器**:进桌面后立即移除安装 ISO(§6.3);安装期间 noVNC 分辨率低属正常

## 6. 系统配置五连(noVNC 桌面)

1. **VirtIO 全量驱动**:virtio-win 光驱根目录 `virtio-win-gt-x64.msi` → 重启(含网卡 NetKVM/balloon/QEMU Agent)
2. **验证 QEMU Agent**:
   ```cmd
   sc query QEMU-GA
   ```
   - 服务缺失(实测 MSI 装完无报错仍可能缺)→ 光驱 `qemu-ga\` 目录找独立 MSI 补装:
     ```cmd
     dir D:\qemu-ga
     msiexec /i D:\qemu-ga\x86_64\qemu-ga-x86_64.msi
     ```
   - 仍缺**可跳过**(只影响面板 IP/优雅关机,不阻塞部署)
3. **摘安装 ISO + 引导顺序**(宿主):`qm set <vmid> -delete ide2` + `qm set <vmid> -boot order=scsi0`
4. **自动登录**(可选,常开场景推荐):
   - 解锁被 Win11 隐藏的 netplwiz 勾选框:
     ```cmd
     reg add "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\PasswordLess\Device" /v DevicePasswordLessBuildVersion /t REG_DWORD /d 0 /f
     ```
     → `netplwiz` 取消勾选「要使用本计算机,用户必须输入用户名和密码」→ 输密码两次
   - 失效则注册表三件套(**`DefaultUserName` 必须与 `net user` 账户名完全一致**,否则重启仍问密码):
     ```cmd
     reg add "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" /v AutoAdminLogon /t REG_SZ /d 1 /f
     reg add "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" /v DefaultUserName /t REG_SZ /d <账户名> /f
     reg add "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" /v DefaultPassword /t REG_SZ /d <密码> /f
     ```
   - 若仍回锁屏:**删除 Windows Hello PIN**(与自动登录冲突的已知问题);重启验证
5. **远程管理(RDP)**:
   - 专业版/企业版:设置 → 系统 → 远程桌面 → 开;或命令行:
     ```cmd
     reg add "HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server" /v fDenyTSConnections /t REG_DWORD /d 0 /f
     netsh advfirewall firewall set rule group="远程桌面" new enable=Yes
     ```
   - 远程连接用 **`mstsc /admin`**(附着控制台会话,管理直通机不黑屏;普通 RDP 会话无 GPU 加速且破坏 HDCP)
   - 家庭版:无 RDP 主机,用 RustDesk/ToDesk 等第三方

## 7. 阶段 B:接入直通设备(关机状态)

物理准备:HDMI/DP 接直通显卡口;USB 设备插宿主。

> 脚本获取(宿主 `/root/scripts`,原子替换 + 语法检查):

```bash
mkdir -p /root/scripts/lib && cd /root/scripts
for f in lib/common.sh lib/pci.sh \
         attach-gpu.sh attach-usb.sh attach-disk.sh attach-all.sh; do
  curl -fL --retry 5 --retry-delay 3 --connect-timeout 15 --max-time 300 \
    -o "$f.tmp" "https://raw.githubusercontent.com/venusir/pve/main/scripts/$f" \
    || { echo "下载失败: $f"; break; }
  bash -n "$f.tmp" || { echo "脚本语法错误: $f"; break; }
  mv -f "$f.tmp" "$f"
done
chmod +x /root/scripts/*.sh
```

```bash
bash /root/scripts/attach-all.sh --vmid <vmid> --dry-run    # 先审(不提问)
bash /root/scripts/attach-all.sh --vmid <vmid>              # 输 Y;未给 --disk 时先选盘
```

> `attach-all` 现在先做只读预检、只确认一次;自动化用 `--yes --expect-name <VM名>`(此时还必须配 `--disk`)。取消/失败/最终校验不通过会自动恢复本次 conf 备份,不会留下半配置。

自动完成:显卡整卡直通(x-vga=1,pcie=1;同卡同槽的 HDMI 音频合并进同一条 `hostpci`)+ 显示置 none + USB 设备 + 直通盘 + 开机自启。

**成功标志**(`qm config <vmid>`):

```text
hostpci0: <GPU 同槽地址,不带 .function>,pcie=1,x-vga=1
vga: none
usb0: host=<VID:PID>...
scsi1: /dev/disk/by-id/<盘>
startup: order=1
```

> 同卡音频与 GPU 同槽(如 `0000:03:00.0` + `0000:03:00.1`)合并为一条不带 `.function` 的整卡条目(如 `hostpci0: 0000:03:00,pcie=1,x-vga=1`),不再有独立的音频 `hostpci1`;只有音频位于另一槽位时才会出现第二条音频行。整卡直通让 GPU 与音频处于同一虚拟 PCI 总线,对 Windows 同样适用,也是 Linux 客机 HDMI 音频正常工作的前提。

**通用化适配**:
- 脚本自动检测 vfio 显示设备与同总线 `.1` 音频;同卡同槽自动合并为整卡条目;多块显卡或特殊布局用 `--gpu <地址>` / `--audio-addr <地址>` 指定
- 其他 USB 设备:`qm set <vmid> -usbN host=<VID:PID>`;整盘直通:`qm set <vmid> -scsiN /dev/disk/by-id/<盘>`(详见 [PCIe直通.md](PCIe直通.md) 与 [Xbox直通.md](Xbox直通.md))

**⚠️ 注意事项**:
- USB/PCI 配置改动**必须完全关机再开机**(重启不生效)
- 显示置 none 后 **noVNC 黑屏 = 正常**,画面走直通卡物理输出
- **PVE GUI 的 PCI 设备没有「启用」勾选**——回退 noVNC 用命令行(摘卡/恢复):
  ```bash
  qm stop <vmid> && qm set <vmid> -delete hostpci0 && qm set <vmid> -vga std && qm start <vmid>
  qm stop <vmid> && qm set <vmid> -hostpci0 '<GPU 同槽地址>,pcie=1,x-vga=1' && qm set <vmid> -vga none && qm start <vmid>
  ```
  - 若仍是旧的两条分离配置,删除显卡后还需 `-delete hostpci1` 删掉音频行;按脚本新装/重跑后只有一条整卡 `hostpci0`
- 旧式分离直通时,仅摘显卡保留音频会报 `Cannot reset device ... depends on group N` 警告,**无害,忽略**;整卡配置无此情况
- **显卡驱动先行再挂卡**:趁显卡未挂(noVNC 状态)先把对应厂商驱动(AMD / NVIDIA / Intel)装好,首次点亮容错最高

## 8. 点亮画面与 Windows 收尾

1. `qm start <vmid>` → 画面在物理显示器(noVNC 黑屏正常);RDP 可全程远程操作
2. 设备管理器确认:显卡 / HDMI 音频(名称随厂商)/ USB 设备三项在位
3. 显示设置:显示器原生分辨率;音量输出选 HDMI
4. **磁盘管理**(`Win+X`):直通盘显示"未初始化"或"脱机" → 右键**联机**(如脱机)→ 初始化 **GPT** → 新建卷 **NTFS** → 分配盘符(数据清空发生在此,确认无保留再动手)
5. 若画面异常:先确认线/输入源 → 回退法(§7)排查;驱动问题重装后恢复直通

## 9. 踩坑速查(全流程实测合并)

| # | 坑 | 现象 | 解决 |
| --- | --- | --- | --- |
| 1 | 浏览器上传大 ISO | 进度条卡 100% | scp 直传 `/var/lib/vz/template/iso/` |
| 2 | 脚本静默退出/路径报错 | 零输出直接消失 / pvesm path 失败 | 旧 bug 已修;`--debug` 跟踪;核对版本(§4) |
| 3 | attach 找不到 VM | 报"未找到 win11-htpc" | 旧 bug 已修(名称正则);或 `--vmid` 显式指定 |
| 4 | 安装器看不到磁盘 | 选择磁盘页空白 | virtio-win 光驱 `vioscsi\w11\amd64`(Win10 用 w10) |
| 5 | 选错安装盘 | 装到直通数据盘上 | 只看容量:虚拟盘 vs 直通盘(§5) |
| 6 | OOBE 卡联网 | 无法下一步 | `OOBE\BYPASSNRO` / 注册表 BypassNRO |
| 7 | 自动登录仍要密码 | 重启回到锁屏 | 解锁 netplwiz;DefaultUserName 与账户名一致;**删 Windows Hello PIN** |
| 8 | 转微软账户后密码失效 | 本地密码登不进 + BitLocker 恢复界面 | 本地账户 + 关闭设备加密;恢复密钥在 account.microsoft.com |
| 9 | Guest Agent 未运行 | PVE 面板不显示 IP | 补装光驱 `qemu-ga\` 下 MSI;非必需可跳过 |
| 10 | noVNC 无法连接 | 打开控制台报连不上服务器 | 关旧控制台页签;`systemctl restart pveproxy` |
| 11 | 直通后无画面 | 电视/显示器黑 | 回退法(§7)排查;驱动先行再挂卡 |
| 12 | 显示器一段时间后自动断开 | 画面丢失无法恢复 | Windows 电源:屏幕/睡眠设**从不**;PCIe ASPM 关闭 |
| 13 | USB 设备感叹号/失联 | 手柄等不见 | 冷启动 VM;宿主重插;必要时去掉 `usb3=0` |
| 14 | 重启又进安装界面 | OVMF 光驱优先引导 | 装完移除安装 ISO + `boot order=scsi0` |
| 15 | 无原生 RDP | 远程桌面不可用 | 需专业版/企业版;家庭版用第三方远程(§3.1) |
| 16 | 预注册密钥未勾 | Secure Boot 无密钥,后补通常要重建 EFI 盘 | 建机时一次勾对(§12) |
| 17 | 未添加 TPM 2.0 | Win11 安装器拒绝安装 | 关机后「硬件 → 添加 → TPM 状态」;装到一半需回退 |
| 18 | 客户机类型不是 win11 | 少一些 Hyper-V 优化 | `qm set <vmid> -ostype win11` |
| 19 | 网卡模型用默认 e1000 | 装完可能无网或需额外驱动 | 建机时改 `VirtIO (半虚拟化)` |
| 20 | 创建后自动启动但没挂 virtio 光驱 | 开机进安装器但看不到盘 | 关机 → 加光驱 → 开机;不影响正确性 |
| 21 | ISO 存储未启用 ISO 内容类型 | 向导里看不到 ISO | `数据中心 → 存储 → 编辑 → 内容` 勾选 ISO 映像 |
| 22 | 启动顺序 CD 不在首位 | 进 UEFI Shell 或无启动项 | 启动顺序里 `ide2` 排第一 |

## 10. 命令速查

```bash
# 阶段 A / B
bash win11-htpc-deploy.sh --dry-run && bash win11-htpc-deploy.sh
bash /root/scripts/attach-all.sh --vmid <vmid> --dry-run && bash /root/scripts/attach-all.sh --vmid <vmid>

# RDP 专用建机(无直通;--iso 可用宿主机任意路径)
bash win10-11-deploy.sh --iso /root/iso/Win11_LTSC_2024.iso --dry-run
bash win10-11-deploy.sh --iso /root/iso/Win11_LTSC_2024.iso

# GUI 建机补充(客户机类型 / virtio 光驱)
qm set <vmid> -ostype win11
qm set <vmid> -delete ide0

# 回退/恢复直通
qm stop <vmid> && qm set <vmid> -delete hostpci0 && qm set <vmid> -vga std && qm start <vmid>
qm stop <vmid> && qm set <vmid> -hostpci0 '<GPU 同槽地址>,pcie=1,x-vga=1' && qm set <vmid> -vga none && qm start <vmid>

# USB / 盘直通(关机状态)
qm set <vmid> -usb0 host=<VID:PID>
qm set <vmid> -scsi1 /dev/disk/by-id/<盘>

# 挂/摘安装 ISO、引导顺序
qm set <vmid> -ide2 local:iso/<镜像>,media=cdrom
qm set <vmid> -boot 'order=ide2;scsi0'
qm set <vmid> -delete ide2 && qm set <vmid> -boot order=scsi0

# conf 核对
qm config <vmid> | grep -E '^(hostpci|usb|vga|scsi|startup|boot|agent|ostype)'
```

---

## 11. 附录:客厅影音+游戏方案决策档案(已放弃)

> 2026-09-05 结论:**放弃**「PVE Win11 兼顾影音与游戏」客厅方案。完整过程原版见 git 历史(commit `84c1417` 之前的 `Win11客厅HTPC方案存档.md`),本文收录其不可再踩的结论。

### 缘起

在线流媒体(Netflix 4K 等)的 DRM 只认 Windows 的 Edge/PlayReady 且要求显卡物理输出——Linux 容器/虚拟机无解,故尝试用 Win11 VM + 独立显卡直通搭建客厅 HTPC(游戏 + 流媒体)。

### 已验证可行的部分(部署侧全部跑通)

- GPU 直通(独立显卡 + HDMI 音频)、USB/硬盘直通、厂商驱动、RDP(`mstsc /admin`)、自动登录、开机自启链
- Netflix 4K 链路要素:Edge(PlayReady)+ HEVC 视频扩展(`ms-windows-store://pdp/?ProductId=9n4wgh0z6vhq`)+ HDCP 2.2 物理直连;验证用正片播放时 `Ctrl+Alt+Shift+D` 看 2160p(测试片无 DRM 不能验证)
- **遥控/手柄控制边界**:Xbox 手柄在 RDP 会话无效;电视遥控(Flirc→键盘)d-pad 只对"客厅化 UI"(Netflix 网页、Steam 大屏、Kodi)有效;**通用桌面网页(YouTube/B 站等)不支持方向键选择框**,纯遥控不适用

### 放弃原因与结论

1. 桌面网页是鼠标世界——"手柄游戏 + 电视遥控器控制网页流媒体"在 Windows 生态**不成立**;纯 d-pad 只配客厅化 UI
2. Windows 网页的通用输入方案是**飞鼠**(空中鼠标/带触摸板迷你键盘),不是红外遥控
3. 务实架构:**流媒体回电视原生 App(遥控体验最好),PC/VM 专注游戏**(Steam 大屏/Playnite 按库取舍:纯 Steam 用大屏,多平台含 Epic 用 Playnite 聚合)
4. Netflix 4K+HDR 若为刚需才值得保留 Windows 侧流媒体(桌面形态 + 飞鼠),否则 1080p 交给电视 App 即可

### 不会再踩的速记

- Xbox 手柄配对键在**顶部 USB 口旁的小圆钮**(不是 logo 键);配对失败先换碱性电池/查固件(详见 [Xbox直通](Xbox直通.md))
- 显示器自动断连 = Windows 电源管理,设"从不";远程管理用 `mstsc /admin` 防止电视被踢回锁屏
- 别把 Windows 账户转微软账户(本地账户 + 关设备加密最省心,踩过 BitLocker 锁盘)
- 直通机 24h 常开的功耗远低于睡眠(VM 内睡眠不省电且唤醒黑屏风险高),要省电直接彻底关机

---

## 12. 附录:Web 界面创建 Windows 11 虚拟机(RDP 专用,可选)

> 适用:Proxmox VE 8.x/9.x 中文界面;只用 Web 界面,不依赖脚本。配置与 [scripts/win10-11-deploy.sh](scripts/win10-11-deploy.sh) 的 RDP 方案一致(q35 / OVMF / Secure Boot / TPM 2.0 / VirtIO SCSI / 8G / 4 核 / 128G)。
> 范围:到虚拟机创建完成、准备开机安装为止;Windows 安装、VirtIO 驱动、OOBE、RDP 开启见本文 §5–§6。

### 12.1 前置准备

| ISO | 用途 | 获取 |
| --- | --- | --- |
| Windows 11 安装镜像 | 安装系统 | 微软官网下载 ISO(不要 Media Creation Tool);RDP 主机需**专业版/企业版** |
| `virtio-win.iso` | 安装时加载 VirtIO 磁盘/网卡驱动 | `https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso` |

上传方式与「大文件别用浏览器上传」的坑见 §3.2;ISO 存储未启用 ISO 内容类型的处理见 §9。

### 12.2 建机配置总表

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

### 12.3 创建虚拟机向导

`Web UI → 数据中心 (Datacenter) → 你的节点 → 右上角「创建虚拟机 (Create VM)」`。向导共 7 页:常规 → 操作系统 → 系统 → 磁盘 → CPU → 内存 → 网络 → 确认。

- **常规 (General)**:节点为当前节点;VM ID `200`(被占用就选下一个空闲 ID;脚本默认 200 起自动顺延);名称 `win11-rdp`(脚本默认 `win-rdp`,可自定);资源池留空。
- **操作系统 (OS)**:选「使用 CD/DVD 光盘映像文件 (iso)」;存储 `local`;ISO 映像选 Win11 镜像;客户机操作系统类型 `Windows`,版本 `11/2022/2025`。若本页出现「为 VirtIO 驱动添加额外驱动器 (Add additional drive for VirtIO drivers)」:**勾选**,存储 `local`,ISO 选 `virtio-win.iso`;没有该选项就建完后手动加(见 §12.4)。版本下拉只有 `Windows 10/2016/2019` 时先选它,建完后执行 `qm set 200 -ostype win11` 修正。
- **系统 (System)**:显卡默认(std);机型 `q35`;固件 `OVMF (UEFI)`;SCSI 控制器 `VirtIO SCSI single`;勾选添加 EFI 磁盘(存储 `local-lvm`)、**预注册密钥**、**TPM 2.0**(存储 `local-lvm`);有 QEMU 客户机代理勾选框就勾,没有就建完后在「选项」里开(见 §12.4)。
  > **⚠️ 这一页决定 Win11 能不能装:** q35 + OVMF + TPM 2.0 + Secure Boot 预注册密钥缺一不可。忘勾 TPM,安装器会报「这台电脑无法运行 Windows 11」;忘勾预注册密钥,之后开 Secure Boot 往往要删 EFI 盘重来。个别版本把 Secure Boot 做进固件下拉(如「OVMF (UEFI) with pre-enrolled keys」),有就选它。
- **磁盘 (Disks)**:总线 `SCSI`;存储 `local-lvm`(或你的 VM 存储);大小 `128` GiB(Win11 最低 64 GiB);缓存默认;丢弃不勾;高级 → **IO 线程勾选**;SSD 仿真可选。
- **CPU**:1 插槽 × 4 核心,类型 `host`,不勾 NUMA(`host` 性能最好,代价是跨不同 CPU 型号的宿主无法在线迁移)。
- **内存 (Memory)**:`8192` MiB;最小内存默认;气球设备保留。Win11 最低 4 GiB,RDP 办公 8 GiB 起步。
- **网络 (Network)**:桥接 `vmbr0`;模型 **`VirtIO (半虚拟化)`**(向导默认是 e1000,必须改);VLAN 标签留空;防火墙不勾。
- **确认 (Confirm)**:核对摘要(`q35` / `OVMF` / TPM / EFI / VirtIO SCSI / 8192 MiB / 4 核心 / VirtIO 网卡 / Win11 ISO);**不要勾「创建后启动 (Start after created)」**——先补 virtio-win 光驱和启动顺序再开机(勾了也能补救,只是要多关机一次);点「完成 (Finish)」。

### 12.4 创建后的 GUI 补充配置

1. **添加 virtio-win 第二光驱**:选中 VM → 硬件 → 添加 → CD/DVD 驱动器;总线 `IDE 0`(IDE 2 已被 Windows ISO 占用);存储 `local`;ISO 映像选 `virtio-win.iso`。若 OS 页已自动添加,跳过。若 IDE 0 不可用,选其他空闲 IDE/SATA 位置即可,但后面设置启动顺序时设备名会随之变化。
2. **启用 QEMU 客户机代理**:选项 → QEMU 客户机代理 → 编辑 → 勾选「使用 QEMU 客户机代理」→ 确定。系统页已有勾选框的版本跳过。
3. **设置启动顺序(安装阶段)**:选项 → 启动顺序 → 编辑;勾选 `ide2`(Windows ISO)和 `scsi0`,把 `ide2` 拖到最上面;确定。这样开机才会出现「Press any key to boot from CD...」。装完系统后改回 `scsi0` 第一并移除安装 ISO(见 §6.3、§10)。

### 12.5 核对建机结果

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
> 参数说明参考:[Proxmox VE 中文文档:虚拟机配置](https://pve-doc-cn.readthedocs.io/zh-cn/latest/chapter_virtual_machines/vmsetting.html)。

### 12.6 启动并进入安装

- 右上角「启动 (Start)」。
- 「控制台 (Console)」→ noVNC。
- 后续安装步骤见本文 §5–§6:磁盘不可见时从 virtio-win 光驱加载 `vioscsi\w11\amd64`;OOBE 卡联网用 `Shift+F10` 处理;装完运行 `virtio-win-gt-x64.msi`,再开 RDP。
- GUI 建机特有易错点(预注册密钥、TPM、ostype、e1000、ISO 内容类型、启动顺序)见 §9 表格 #16–#22。

---

## 关联文档

- [README.md](README.md) — 仓库索引与快速入口
- [PCIe直通](PCIe直通.md) / [Xbox直通](Xbox直通.md) — PVE 通用直通指南(客户机无关)
- [Bazzite部署指南.md](Bazzite部署指南.md) — Linux 客户机直通盘 + Steam 库案例(§10)
- [Flirc遥控开关机](Flirc遥控开关机.md) — PVE API 遥控开机/关机方案
