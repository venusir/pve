# PVE + Flirc 遥控开关机(宿主侧电源管理)

> 方案状态:原方案 2026-06-28(DeepSeek 对话存档);2026-09-05 重构通用化;2026-11-28 按 Bazzite 虚拟机实施重新整理并完成实机验证(修正 Token 权限分离、triggerhappy 执行用户、API 返回判断)
> 适用:Proxmox VE 8.x/9.x(单节点为主);任意虚拟机,本文以 **Bazzite VMID 100** 为例
> 链路:Flirc(红外→按键)→ triggerhappy(宿主监听)→ PVE API Token(开关机)

> 关系说明:本文是**宿主侧电源管理**,与客机系统无关,长期有效。客机内用遥控操作媒体/应用的方案已随客厅 HTPC 方案放弃(桌面网页不支持 d-pad 遥控),详见 [Windows10-11虚拟机部署指南.md](Windows10-11虚拟机部署指南.md) §11。

---

## 1. 原理与边界

### 1.1 链路

将遥控器按键(如红色键)经 Flirc 映射为键盘键 `KEY_F12`。triggerhappy 在宿主机监听该键,调用开关机脚本;脚本查询 VM 当前状态后,自动执行**启动**或**ACPI 优雅关机**——同一颗键即 toggle。

```
遥控按键 → Flirc(KEY_F12)→ triggerhappy → flirc-remote-power.sh → PVE API
                                                                      ├─ stopped → start(启动)
                                                                      └─ running → shutdown(ACPI 优雅关机)
```

### 1.2 前提与边界

- **宿主机常开**:脚本和 Flirc 都跑在 PVE 宿主上;宿主断电后遥控无法工作。
- **Flirc 必须插宿主 USB**:不要直通给虚拟机,否则宿主无法监听。
- **与客机系统无关**:Bazzite、Windows 或其它客机都按同一套宿主侧配置。
- **一颗键控制一台 VM**:换目标只改脚本里的 `VM_ID`;要分别控制多台,给每台分配不同按键和脚本(或不同参数)。
- **只做电源开关**:不负责遥控器操作客机桌面/游戏 UI;客机输入仍靠键鼠/手柄。
- **单节点**:节点名取 `hostname -s`;集群环境请把 `NODE_NAME` 改成 VM 实际所在节点。

### 1.3 方案优势

- 无需网络、红外延迟低、宿主机 24h 运行不受影响
- Flirc 键位存于设备内部,即插即用
- 单键 toggle,避免"重复按出多次启动请求"

---

## 2. 实施总览

| 步骤 | 内容 | 位置 | 说明 |
| --- | --- | --- | --- |
| 1 | 确认 VMID / 节点名 | 宿主 | `qm list`、`hostname -s` |
| 2 | Flirc 映射 + triggerhappy | Windows / 宿主 | 一次性准备 |
| 3 | 创建最小权限 Token | 宿主 / Web UI | 用户与 Token **都要授权** |
| 4 | 部署开关机脚本 | 宿主 | 改 `VM_ID`、`SECRET` |
| 5 | 配置按键规则 | 宿主 | 单键 toggle |
| 6 | 分层验证 | 宿主 / 遥控器 | 键码 → thd 冒烟 → API → 脚本 → 遥控 |

---

## 3. 确认目标 VM(以 Bazzite 为例)

```bash
qm list
# 例:100  bazzite   stopped   ...

qm config 100 | grep -E '^(name|ostype|startup|hostpci)'
# startup: order=1  表示宿主开机自启(若有)

hostname -s
# PVE 节点名,脚本会自动取用
```

- README 约定:Bazzite = **100**,Windows = **200**;实际以 `qm list` 为准,后文命令中的 `100` 都替换成你的 VMID。
- `startup order=1` 与遥控不冲突:宿主重启时 VM 自启,宿主已运行时用遥控开关。

---

## 4. 一次性准备:Flirc 与 triggerhappy

### 4.1 映射 Flirc 按键(桌面 GUI,一次完成)

> Flirc 的映射保存在接收器内部,换机器即插即用;只需在任意一台有图形界面的电脑上配置一次。Windows/macOS/Linux 均有 Flirc GUI,以下以 Windows 为例。
>
> Flirc 只负责把遥控键翻译成键盘键;真正的开关机动作由宿主上的 triggerhappy 调用脚本完成(§6–§7)。

**准备**

1. 从 <https://flirc.tv/software> 下载安装 Flirc GUI。
2. 将 Flirc 接收器插到这台电脑的 USB 口;GUI 应能识别到设备(未识别先换 USB 口/线)。
3. 遥控器装好电池,正对 Flirc(红外需要直线可视,距离 1–3 m)。

**选择控制器**

4. 菜单栏 **Controllers → Full Keyboard**(旧版显示为 **Keyboard**)。
   - 该控制器支持"任意一个遥控键 → 任意一个键盘键",可加 Ctrl/Alt/Shift/Win 修饰键;本方案只需要一个 F12。
   - 不要选 Kodi / Media Keys 等预设:它们面向媒体中心场景,不一定包含 F12,还会带入大量不需要的映射。

**录制电源键**

5. 单击虚拟键盘上的 **F12**。该键开始闪烁绿色,界面提示区提示按下遥控器按键。
6. 遥控器对准 Flirc,短按选定键(如红色键/Favorites/Apps,**不要长按**)。
7. 提示区出现成功提示(`recorded successfully`)后,F12 停止闪烁。
   - 失败会显示错误码:检查对准、距离、电池;重新点 F12 再按一次。

**保存与转移**

8. **File → Save Configuration** → 保存 `.fcfg` 备份(可选)。
   - **重要**:配对成功时配置已写入 Flirc 设备;Save 只是备份/迁移用,不是生效前提。
9. 关闭 GUI,从电脑拔出 Flirc,插到 **PVE 宿主** USB 口(不要直通给虚拟机)。
10. 到宿主执行 §4.2 的 `evtest`,确认按键码为 88(KEY_F12);这是最终验收。

**选键建议**

- 优先选电视不用的键:红色键、Favorites、Apps、Options;避开 Power、Volume、Input、方向/OK(电视会同时响应)。
- 若某个键在电视上也有功能,按下去会"电视动作 + Flirc 按键"同时发生;换一个不冲突的键最省事。

**重映射 / 删除**

- 重映射:再点同一个虚拟键,按新的遥控键即可覆盖。
- 删除单个:点界面左下角 **erase**(橡皮擦)按钮 → 按要删除的遥控键;新版也可右键虚拟键 → **Clear**。
- 全部重来:自动配对中的 **Start Over** 会格式化设备并删除所有键,谨慎使用。

**可选:让遥控器同时操作客机 UI**

| 遥控键 | 键盘键 | 用途 |
| --- | --- | --- |
| 红色键/Favorites | **F12** | 电源 toggle(本方案必需) |
| 方向键 | Up / Down / Left / Right | Steam 大屏/媒体中心导航 |
| OK | Enter | 确认 |
| 返回 | Esc / Backspace | 返回 |
| 播放/暂停 | Space | 播放控制 |

> 电源方案只依赖 F12。Bazzite 的游戏/桌面导航建议用手柄;通用桌面网页不支持纯 d-pad(见 [Windows10-11虚拟机部署指南.md](Windows10-11虚拟机部署指南.md) §11)。

**Flirc GUI 常见问题**

| 现象 | 处理 |
| --- | --- |
| GUI 显示 `please connect flirc` / 找不到设备 | 先换 **直连 USB 口**(优先主板后置 USB 2.0,避开 hub/前面板);仍不行再查设备管理器(Gen1 需 GUI 3.25.2 自带驱动,Gen2 免驱),并尝试以管理员运行 |
| 点键后一直闪,按遥控无反应 | 正对 Flirc、距离 1–3 m、换电池;确认是红外遥控(不是蓝牙/射频) |
| 某个键总是录制失败 | 换一个不常用键;避开电视特殊功能键 |
| 插到宿主后 evtest 无事件 | 回 GUI 确认同一按键能录;换宿主 USB 口;`lsusb \| grep -i flirc` |

### 4.2 宿主安装并确认键名

```bash
apt update && apt install -y triggerhappy evtest

lsusb | grep -i -E 'flirc|20a0'
# 实测 Gen2:20a0:0006 Clay Logic flirc
ls /dev/input/by-id/ | grep -i flirc
# 例:/dev/input/by-id/usb-flirc.tv_flirc_xxxx-if01-event-kbd

evtest /dev/input/by-id/usb-flirc.tv_flirc_xxxx-if01-event-kbd
# 按遥控键,预期 code 88 (KEY_F12);记录键名,Ctrl+C 退出
```

- 已装过 triggerhappy 可跳过安装。
- `evtest` 输出的键名就是规则第一列,必须一致;若 Flirc 之前学的是别的键(如 F11),沿用即可。
- Gen2(常见 `20a0:0006`)免驱;若 Windows GUI 提示连接失败,优先换 USB 口(§4.1 排错表)。

### 4.3 关键修正:triggerhappy 必须以 root 执行命令

Debian/PVE 的 `triggerhappy.service` 默认带 `--user nobody`:**触发命令由 nobody 执行**。而开关机脚本含 API Secret,必须是 root 700;不改这一步,遥控能识别按键但脚本会静默失败(Permission denied)。

```bash
systemctl cat triggerhappy | grep ExecStart
# 默认可见 ... --user nobody ...

mkdir -p /etc/systemd/system/triggerhappy.service.d
cat > /etc/systemd/system/triggerhappy.service.d/override.conf <<'EOF'
[Service]
ExecStart=
ExecStart=/usr/sbin/thd --triggers /etc/triggerhappy/triggers.d/ --socket /run/thd.socket --deviceglob /dev/input/event*
EOF

systemctl daemon-reload
systemctl restart triggerhappy
ps -o user=,cmd= -C thd
# 预期第一列是 root
```

> 启动日志出现 `Device /dev/input/eventN not suitable.` 是正常现象:thd 会跳过非键盘设备。判断 Flirc 是否被监听,以 §8.2 的按键冒烟测试为准。

> 想保留 nobody(更保守)也可用 sudo 只放行这一个脚本,见 §10.4。

---

## 5. 创建最小权限 API Token

### 5.1 先理解:权限分离是"交集"

创建 Token 时默认勾选 **Privilege Separation(权限分离)**。此时 Token 的有效权限 =
**用户 ACL ∩ Token 自身 ACL**;只给用户授权,Token 仍然没有权限(表现为 403)。
所以下面**同一路径、同一角色要授权两次**:一次给用户,一次给 Token。

### 5.2 CLI 一次完成(推荐)

```bash
# 1) 创建专用用户(已存在会报错,可忽略)
pveum user add flirc@pve --comment "Flirc remote power"

# 2) 只允许读状态 + 电源操作的专用角色(已存在会报错,可忽略)
pveum role add PVEVMPower --privs "VM.Audit VM.PowerMgmt"

# 3) 用户侧授权(只到这一台 VM)
pveum acl modify /vms/100 --users flirc@pve --roles PVEVMPower

# 4) 创建 Token(ID=remote,开启权限分离);Secret 只显示一次,立即保存
pveum user token add flirc@pve remote --privsep 1

# 5) Token 侧授权(与第 3 步同一路径/角色,缺一不可)
pveum acl modify /vms/100 --tokens 'flirc@pve!remote' --roles PVEVMPower

# 6) 核对有效权限
pveum user token permissions flirc@pve remote
```

记录:

- Token ID:`flirc@pve!remote`
- Secret:第 4 步屏幕输出的 UUID(只显示一次;丢失只能重新生成)

### 5.3 GUI 等价操作

1. **Datacenter → Permissions → Users → Add**:用户 `flirc@pve`(密码随意,API 用不到)。
2. **Datacenter → Permissions → API Tokens → Add**:用户 `flirc@pve`,Token ID `remote`,勾选 **Privilege Separation** → Add;**立即复制 Secret**。
3. **Datacenter → Permissions → Add → User Permission**:Path `/vms/100`,用户 `flirc@pve`,角色 `PVEVMUser`(或 CLI 建的 `PVEVMPower`)。
4. **Datacenter → Permissions → Add → API Token Permission**:Path `/vms/100`,Token `flirc@pve!remote`,同一角色。
5. 两处授权缺一不可;`PVEVMUser` 是内置角色,未建自定义角色就用它。旧版本若无 "API Token Permission" 菜单项,改用 §5.2 的 CLI。

### 5.4 先用 curl 验证 Token

```bash
curl -sS -k \
  -H 'Authorization: PVEAPIToken=flirc@pve!remote=你的Secret' \
  "https://127.0.0.1:8006/api2/json/nodes/$(hostname -s)/qemu/100/status/current"
```

- 期望:`{"data":{"status":"stopped",...}}`(运行中为 `running`)。
- `401`:Token ID/Secret 写错,或 Secret 复制不全。
- `403`:ACL 没配对——检查"用户 + Token"两边是否都授权了 `/vms/100`。

---

## 6. 部署开关机脚本

```bash
nano /usr/local/bin/flirc-remote-power.sh
```

粘贴(只改 `SECRET`;VMID 不是 100 时一并改 `VM_ID`):

```bash
#!/usr/bin/env bash
# flirc-remote-power.sh —— PVE 遥控开关机(triggerhappy 调用)
# 用法:flirc-remote-power.sh [start|stop|toggle|status]   默认 toggle
# 动作:start=启动,stop=ACPI 优雅关机,toggle=按当前状态切换,status=打印状态
# ===== 配置区(按实际修改) =====
VM_ID="100"                                    # 目标虚拟机 ID(qm list)
PVE_HOST="127.0.0.1"                           # API 地址(脚本在宿主上运行)
NODE_NAME="$(hostname -s)"                     # PVE 节点名(单节点=主机名)
TOKEN_ID="flirc@pve!remote"                    # API Token ID
SECRET="xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"  # API Token Secret
LOG_FILE="/var/log/flirc-power.log"
# ==============================

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
API_URL="https://$PVE_HOST:8006/api2/json/nodes/$NODE_NAME/qemu/$VM_ID"
AUTH="PVEAPIToken=$TOKEN_ID=$SECRET"

log() { echo "$(date '+%F %T') [$1] $2" >> "$LOG_FILE"; }

# 调用 API:结果放在全局 API_CODE / API_BODY
api() {   # $1=GET|POST  $2=status/current 等相对路径
    local method="$1" path="$2" tmp
    tmp=$(mktemp) || { API_CODE="000"; API_BODY="mktemp 失败"; return; }
    API_CODE=$(curl --silent --show-error --insecure \
        --connect-timeout 5 --max-time 20 \
        --request "$method" \
        --header "Authorization: $AUTH" \
        --output "$tmp" --write-out '%{http_code}' \
        "$API_URL/$path")
    API_BODY=$(cat "$tmp")
    rm -f "$tmp"
}

current_state() {
    local state
    api GET status/current
    if [ "$API_CODE" != "200" ]; then
        log ERROR "查询状态失败 HTTP $API_CODE:$API_BODY"
        echo "未知"
        return
    fi
    state=$(printf '%s' "$API_BODY" | grep -o '"status":"[a-z]*"' | head -n1 | cut -d'"' -f4)
    echo "${state:-未知}"
}

do_action() {   # $1=start|shutdown  $2=中文动作名
    api POST "status/$1"
    if [ "$API_CODE" = "200" ]; then
        log INFO "$2 已提交:$API_BODY"
    else
        log ERROR "$2 失败 HTTP $API_CODE:$API_BODY"
        return 1
    fi
}

ACTION="${1:-toggle}"
case "$ACTION" in
    start|stop|toggle|status) ;;
    *) echo "用法:$0 [start|stop|toggle|status]"; exit 1;;
esac

# 同一时间只允许一个动作实例,避免连按并发
if [ "$ACTION" != "status" ]; then
    exec 9>/run/flirc-remote-power.lock
    if ! flock -n 9; then
        log WARN "已有实例在运行,忽略本次触发"
        exit 0
    fi
fi

STATE=$(current_state)

case "$ACTION" in
    status)
        echo "VM $VM_ID 状态: $STATE";;
    start)
        if [ "$STATE" = "running" ]; then log INFO "已在运行,忽略"; else do_action start 启动; fi;;
    stop)
        if [ "$STATE" = "stopped" ]; then log INFO "已停止,忽略"; else do_action shutdown 关机; fi;;
    toggle)
        if [ "$STATE" = "running" ]; then do_action shutdown 关机
        elif [ "$STATE" = "stopped" ]; then do_action start 启动
        else log ERROR "VM $VM_ID 状态异常($STATE),未动作"; fi;;
esac
```

赋予执行权限(含 Secret,仅 root 可读):

```bash
chmod 700 /usr/local/bin/flirc-remote-power.sh
```

### 6.1 手动验证脚本

```bash
/usr/local/bin/flirc-remote-power.sh status
# 输出:VM 100 状态: stopped

/usr/local/bin/flirc-remote-power.sh toggle
sleep 5
qm status 100
cat /var/log/flirc-power.log
```

- `HTTP 200` 只表示 PVE **已受理**任务;启动/关机是异步的,等几秒再看 `qm status`。
- 第一次测试建议在 VM 关机状态下 `toggle`(启动),确认无误后再测关机。

---

## 7. 配置 triggerhappy 规则

**单键 toggle(推荐)**:

```bash
echo 'KEY_F12 1 /usr/local/bin/flirc-remote-power.sh toggle' \
  > /etc/triggerhappy/triggers.d/flirc-power.conf

systemctl restart triggerhappy
systemctl enable triggerhappy
```

- 目录里已有旧规则时先 `ls -l /etc/triggerhappy/triggers.d/` 检查;一颗键不要同时指向旧 VM 的脚本。
- 键名必须与 §4.2 `evtest` 输出一致。

**双键拆分(可选)**:F12 启动 + F11 关机(两个文件):

```bash
echo 'KEY_F12 1 /usr/local/bin/flirc-remote-power.sh start' > /etc/triggerhappy/triggers.d/flirc-start.conf
echo 'KEY_F11 1 /usr/local/bin/flirc-remote-power.sh stop'  > /etc/triggerhappy/triggers.d/flirc-stop.conf
```

---

## 8. 分层验证与 Bazzite 验收

### 8.1 三层验证(按顺序做)

| 层 | 操作 | 通过标准 |
| --- | --- | --- |
| API | §5.4 的 curl | 返回 `"status"` |
| 脚本 | `flirc-remote-power.sh status` / `toggle` | 状态正确;日志有记录;VM 状态变化 |
| 遥控 | 对 Flirc 按目标键 | 同脚本效果;`/var/log/flirc-power.log` 新增记录 |

### 8.2 triggerhappy 冒烟测试(推荐先做)

> 在部署 Token/脚本前,先用 `logger` 确认"按键 → thd → 执行命令"这一段是通的;失败时不用排查 API。

```bash
cat > /etc/triggerhappy/triggers.d/00-flirc-test.conf <<'EOF'
KEY_F12 1 /usr/bin/logger -t flirc-test KEY_F12_received
EOF
systemctl restart triggerhappy

# 按一下遥控键,然后执行:
journalctl -t flirc-test -n 5 --no-pager
# 预期:... flirc-test[...]: KEY_F12_received

# 通过后删除测试规则,避免和正式规则同时响应
rm -f /etc/triggerhappy/triggers.d/00-flirc-test.conf
systemctl restart triggerhappy
```

- 没有日志:查 `systemctl status triggerhappy`、`journalctl -u triggerhappy -e`;确认 §4.3 的 root 覆盖已生效。
- 测试规则必须删除,正式规则见 §7。

### 8.3 Bazzite(VMID 100)验收清单

1. `qm status 100` 为 `stopped`;电视切到 Bazzite 的输出接口。
2. 按遥控键一次:`qm status 100` 变 `running`,电视出现 Bazzite 画面(直通 GPU 时由宿主 API 启动即可,无需先启宿主)。
3. 再按一次:触发 ACPI 优雅关机;数秒到数十秒后 `qm status 100` 变 `stopped`。
4. 若请求已受理但长时间不关机:Bazzite 可能卡在游戏/更新;SSH 进客机执行关机,或宿主 `qm shutdown 100`,最后才 `qm stop 100`。
5. Bazzite 客机内的「关机」只关这台 VM,不会关 PVE 宿主;宿主侧遥控是同一效果的入口。

> 连按两次会按"当前状态"再次切换;按一次后等状态变化再按。需要"只启动不关机"或"只关机不启动"的独立键,用 §7 的双键拆分。

---

## 9. 排错

| 现象 | 可能原因 | 排查 |
| --- | --- | --- |
| 按遥控无反应,宿主无日志 | Flirc 未识别/键未学到 | `lsusb \| grep -i flirc`;`ls /dev/input/by-id/*flirc*`;回 Flirc GUI 重学 |
| evtest 有键,脚本不动 | triggerhappy 未运行/规则未加载 | `systemctl status triggerhappy`;`cat /etc/triggerhappy/triggers.d/flirc-power.conf` |
| evtest 有键,日志 Permission denied | thd 仍以 nobody 运行 | 执行 §4.3 覆盖,`ps -o user= -C thd` 确认 root |
| 日志 401 | Token ID/Secret 错 | 重新复制;必要时重新生成 Secret 并改脚本 |
| 日志 403 | ACL 只授权了一边 | 用户和 Token 都要有 `/vms/100` 的 `PVEVMPower`(§5.1) |
| 日志 HTTP 000 | API 不通 | `systemctl status pveproxy`;`curl -k https://127.0.0.1:8006` |
| 状态"未知" | API 不可达/JSON 异常 | 手动跑 §5.4 curl;看日志里的响应体 |
| 日志 200 但 VM 没起来 | 任务失败(直通盘缺失/配置错) | Web UI 任务日志;`qm start 100` 手动看报错 |
| 关机请求无效果 | 客机未响应 ACPI | 等待;SSH 进客机 `poweroff`;宿主 `qm shutdown 100`;兜底 `qm stop 100` |
| 开机时 PCI reset 警告 | 直通设备正常现象 | 忽略,不影响启动 |

---

## 10. 安全与维护

1. **Secret 不入版本库**:文档只放占位符;脚本留在宿主,`chmod 700`,仅 root 可读。
2. **Token 最小权限**:路径限定 `/vms/100`,角色只含 `VM.Audit VM.PowerMgmt`;不要用 root@pam Token 图省事。
3. **权限分离是交集**:用户和 Token 的 ACL 必须同时存在(§5.1);换 VMID/新增 VM 时,两边都要加路径。
4. **保留 nobody 的加固方案(可选)**:不使用 §4.3 的 root 覆盖,改用 sudo 只放行这一个脚本。

   ```bash
   # 先撤销 §4.3 的 override(若做过)
   rm -f /etc/systemd/system/triggerhappy.service.d/override.conf
   systemctl daemon-reload && systemctl restart triggerhappy

   # 只允许 nobody 以 root 执行该脚本
   echo 'nobody ALL=(root) NOPASSWD: /usr/local/bin/flirc-remote-power.sh' \
     > /etc/sudoers.d/flirc-power
   chmod 440 /etc/sudoers.d/flirc-power
   visudo -cf /etc/sudoers.d/flirc-power

   # 规则改为:
   echo 'KEY_F12 1 sudo -n /usr/local/bin/flirc-remote-power.sh toggle' \
     > /etc/triggerhappy/triggers.d/flirc-power.conf
   systemctl restart triggerhappy
   ```

5. **`--insecure` 说明**:本机 `127.0.0.1` 直连、自签证书场景可接受;API 对外暴露时改用有效证书并去掉该参数。
6. **日志轮转(可选)**:`/etc/logrotate.d/flirc-power`

   ```
   /var/log/flirc-power.log {
       weekly
       rotate 8
       compress
       missingok
       notifempty
   }
   ```

7. **Token 轮换**:`pveum user token modify flirc@pve remote --regenerate 1` 生成新 Secret,更新脚本中的 `SECRET` 即可(脚本每次调用都会重新读取)。

---

## 11. 附录:探索历程与修正

- 演进:BIOS USB 唤醒(需关机宿主)→ PCIe USB 控制器直通(宿主失联)→ SPICE USB 重定向(宿主无法监听)→ evsieve(参数语法兼容性差)→ triggerhappy(qm/pvesh 无会话认证上下文,exit 255)→ **triggerhappy + API Token** ✅
- 关键教训:服务环境下无 PVE 会话票证,qm/pvesh 不可用,curl REST API + Token 彻底绕过会话依赖
- 2026-11-28 实施前修正:
  1. triggerhappy 默认 `--user nobody`,原脚本 root-only 会 Permission denied → §4.3 覆盖为 root(或 §10.4 sudo 放行)。
  2. 权限分离 Token 的有效权限是"用户 ACL ∩ Token ACL",原流程只给用户授权会 403 → §5 两边都授权。
  3. `status/start|shutdown` 成功返回 `{"data":"UPID:..."}` 而非 `null`,原脚本按 `"data":null` 判成功会误报失败 → 改为按 HTTP 状态码判断。
  4. 节点名改用 `hostname -s`,不依赖 `localhost` 别名(单节点可用,但部分 API 端点上历史兼容性不佳)。
- 原方案全文(含逐版本脚本与详细调试)见 git 历史:commit `c7ac0ba` 之前的 `Flirc遥控启动虚拟机.md`

---

## 12. 实机实施记录(2026-11-28)

> 一次完整落地的复盘。主机名、设备序列号以本机实际输出为准,本文用占位符。

| 项目 | 实测结果 |
| --- | --- |
| 宿主 | Proxmox VE 单节点,节点名 `$(hostname -s)` |
| 目标 VM | Bazzite,VMID 100 |
| Flirc | Gen2,`lsusb`:`20a0:0006 Clay Logic flirc`,免驱 |
| 设备节点 | `/dev/input/by-id/usb-flirc.tv_flirc_xxxx-if01-event-kbd` |
| 映射 | Full Keyboard → F12;`evtest`:`code 88 (KEY_F12)` |
| triggerhappy | 默认 `--user nobody` → drop-in 去掉;`ps` 确认 root |
| Token | 用户 + Token 双边 ACL `/vms/100` `PVEVMPower` |
| 结果 | 遥控单键 toggle:启动 / ACPI 关机验收通过 |

### 12.1 实际踩到的坑

1. **Windows Flirc GUI 报 `please connect flirc`** —— 换到主板后置直连 USB 口后解决;Gen2 免驱,不是驱动问题。前面板/hub 是常见诱因(§4.1 排错表)。
2. **triggerhappy 默认以 nobody 执行** —— 脚本 root 700 会 Permission denied;必须做 §4.3 的 drop-in。日志中的 `Device /dev/input/eventN not suitable.` 是正常跳过非键盘设备。
3. **权限分离 Token 只授权用户会 403** —— 有效权限是用户 ACL 与 Token ACL 的交集,两边都要加 `/vms/100`(§5.1)。
4. **`HTTP 200` 不等于 VM 已启动/已停止** —— 启动/关机是异步任务;验收看 `qm status 100` 和 `/var/log/flirc-power.log`,不要只看脚本返回。
5. **连按会来回切换** —— 单键 toggle 按一次后等状态变化;需要独立开/关就用双键(§7)。

### 12.2 本次验证顺序

`evtest`(确认键码)→ triggerhappy `logger` 冒烟(确认 thd 执行命令)→ curl(确认 Token/ACL)→ 脚本 `status`/`toggle`(确认 API 调用)→ 遥控实按(确认全链路)
