#!/usr/bin/env bash
# =============================================================================
# attach-usb.sh —— USB 设备直通原语脚本(attach|detach)
#
# attach: 按 VID:PID 挂载到空闲 usbN 口
#         默认写 usb3=0;--usb3 显式写 usb3=1;已直通时显式 --usb3 会更新现有行
# detach: 移除指定 VID:PID 的所有直通行(设备缺失也可用)
# 通用 USB 直通细节见 PVE/Xbox直通.md
#
# 用法:
#   ./attach-usb.sh --vmid 200 --vidpid 045e:02fe
#   ./attach-usb.sh --vmid 200 --vidpid 045e:02fe --usb3
#   ./attach-usb.sh --vmid 200 --vidpid 045e:02fe detach
#   ./attach-usb.sh --vmid 200 --vidpid 045e:02fe --yes --expect-name bazzite
#   ./attach-usb.sh --vmid 200 --vidpid 045e:02fe --dry-run
#
# 退出码:0 成功/幂等;1 失败;2 取消
# =============================================================================
set -euo pipefail
export LC_ALL=C
umask 022

ORIG_ARGS=("$@")

VMID=""
VIDPID=""
ACTION="attach"
USB3=0
USB3_EXPLICIT=0
EXPECT_NAME=""
ASSUME_YES=0
DRY_RUN=0
DEBUG=0
rc=0
BACKUP=""

usage() {
    awk 'NR > 1 && /^set -euo pipefail$/{exit} NR > 1 {sub(/^# ?/, ""); print}' "$0"
    exit 0
}

die() { echo "[错误] $*" >&2; exit 1; }
log() { echo "[步骤] $*"; }
info() { echo "[信息] $*"; }
warn() { echo "[警告] $*" >&2; }

confirm() {
    [[ $ASSUME_YES -eq 1 ]] && return 0
    local ans
    read -r -p "$1 (输入 Y 继续,其他键退出): " ans || die "读取确认输入失败"
    [[ "$ans" == "Y" || "$ans" == "y" ]]
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --vmid)        [[ $# -ge 2 ]] || die "--vmid 需要参数值"; VMID="$2"; shift 2 ;;
        --vidpid)      [[ $# -ge 2 ]] || die "--vidpid 需要参数值"; VIDPID="$2"; shift 2 ;;
        --usb3)        USB3=1; USB3_EXPLICIT=1; shift ;;
        --expect-name) [[ $# -ge 2 ]] || die "--expect-name 需要参数值"; EXPECT_NAME="$2"; shift 2 ;;
        --yes)         ASSUME_YES=1; shift ;;
        --dry-run)     DRY_RUN=1; shift ;;
        --debug)       DEBUG=1; shift ;;
        -h|--help)     usage ;;
        attach|detach) ACTION="$1"; shift ;;
        *) die "未知参数: $1" ;;
    esac
done

echo "[启动] $(date '+%F %T') | $(basename "$0") $ACTION | 参数: ${ORIG_ARGS[*]:-<无>} | VMID=${VMID:-<未指定>} | VID:PID=${VIDPID:-<未指定>}"
if [[ $DEBUG -eq 1 ]]; then PS4='+[${LINENO}] '; set -x; fi
trap 'echo "[失败] 终止于第 $LINENO 行: $BASH_COMMAND(状态 $?)" >&2' ERR
trap 'rc=$?; echo "[退出] $(date "+%F %T") 状态 $rc"' EXIT

[[ -z "$VMID" || "$VMID" =~ ^[1-9][0-9]*$ ]] || die "--vmid 必须是正整数: $VMID"
[[ -n "$VIDPID" ]] || die "缺少 --vidpid(如 045e:02fe);宿主机先 lsusb 确认设备在"
[[ "$VIDPID" =~ ^[0-9a-fA-F]{4}:[0-9a-fA-F]{4}$ ]] || die "--vidpid 格式应为 XXXX:XXXX: $VIDPID"
VIDPID=$(printf '%s' "$VIDPID" | tr 'A-F' 'a-f')
[[ $EUID -eq 0 ]] || die "请以 root 运行"
[[ -n "$VMID" ]] || die "缺少 --vmid"
CONF="/etc/pve/qemu-server/$VMID.conf"
[[ -e "$CONF" ]] || die "VMID $VMID 配置文件不存在"
VM_NAME=$(sed -n 's/^name: //p' "$CONF" | head -n 1)
[[ -n "$VM_NAME" ]] || die "无法从 $CONF 读取 VM 名称"
info "VM: $VMID / $VM_NAME"
[[ -z "$EXPECT_NAME" || "$EXPECT_NAME" == "$VM_NAME" ]] || die "VM 名称不匹配: 实际 $VM_NAME,期望 $EXPECT_NAME"
if [[ $ASSUME_YES -eq 1 && -z "$EXPECT_NAME" ]]; then
    warn "使用 --yes 但未给 --expect-name;当前 VM 是 $VM_NAME / $VMID,请确认没有写错 VMID"
fi
STATUS=$(qm status "$VMID" 2>/dev/null | awk '{print $2}' || true)
if [[ $DRY_RUN -eq 0 && "$STATUS" != "stopped" ]]; then
    die "VM 当前状态为 ${STATUS:-未知},必须先关机(直通配置要求冷启动)"
fi

find_usb_lines() {
    grep -E "^usb[0-9]+:.*host=${VIDPID}(,|$)" "$CONF" 2>/dev/null || true
}

check_other_vms() {
    local other line
    local -A seen=()
    for other in /etc/pve/qemu-server/*.conf /etc/pve/nodes/*/qemu-server/*.conf; do
        [[ ! -e "$other" || "$other" == "$CONF" ]] && continue
        local other_real
        other_real=$(readlink -f "$other" 2>/dev/null || echo "$other")
        [[ -n "${seen[$other_real]:-}" ]] && continue
        seen[$other_real]=1
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            die "USB $VIDPID 已被其他 VM 使用: $other(先停用并移除其直通行)"
        done < <(grep -E "^usb[0-9]+:.*host=${VIDPID}(,|$)" "$other" 2>/dev/null || true)
    done
}

backup_conf() {
    mkdir -p /root/backup
    BACKUP="/root/backup/vm-$VMID-usb-$(date +%Y%m%d-%H%M%S)-$$.conf"
    cp -a "$CONF" "$BACKUP" || die "无法备份 conf"
    cmp -s "$CONF" "$BACKUP" || die "conf 备份校验失败: $BACKUP"
    info "conf 已备份:$BACKUP"
}

# ---- detach -----------------------------------------------------------------
if [[ "$ACTION" == "detach" ]]; then
    MATCHES=$(find_usb_lines)
    if [[ -z "$MATCHES" ]]; then
        info "conf 中未找到 host=$VIDPID 的直通行,无需移除"
        exit 0
    fi
    echo "将移除:"
    printf '  %s\n' "$MATCHES"
    [[ $DRY_RUN -eq 1 ]] && { info "dry-run 结束。"; exit 0; }
    confirm "确认移除?" || { echo "已取消。"; exit 2; }
    backup_conf
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        key=${line%%:*}
        qm set "$VMID" -delete "$key" || { echo "恢复: cp -a $BACKUP $CONF" >&2; exit 1; }
        log "已移除 $key"
    done <<< "$MATCHES"
    exit 0
fi

# ---- attach -----------------------------------------------------------------
check_other_vms
EXISTING=$(find_usb_lines)
if [[ -n "$EXISTING" ]]; then
    if [[ $USB3_EXPLICIT -eq 1 ]]; then
        LINE=$(printf '%s\n' "$EXISTING" | head -n 1)
        KEY=${LINE%%:*}
        VALUE=${LINE#*: }
        if [[ ",$VALUE," == *",usb3=1,"* ]]; then
            info "该 VID:PID 已直通且已是 usb3=1,无需更新: $EXISTING"
            exit 0
        fi
        NEW_VALUE=""
        IFS=',' read -ra parts <<< "$VALUE"
        for p in "${parts[@]}"; do
            [[ "$p" == usb3=* ]] && continue
            NEW_VALUE+="${NEW_VALUE:+,}$p"
        done
        NEW_VALUE+=",usb3=1"
        echo "将更新: $KEY = $NEW_VALUE"
        [[ $DRY_RUN -eq 1 ]] && { info "dry-run 结束。"; exit 0; }
        confirm "确认把现有条目更新为 usb3=1?" || { echo "已取消。"; exit 2; }
        backup_conf
        qm set "$VMID" "-$KEY" "$NEW_VALUE" || { echo "恢复: cp -a $BACKUP $CONF" >&2; exit 1; }
        log "已更新 $KEY 为 usb3=1"
        exit 0
    fi
    info "该 VID:PID 已在直通中,保持现状: $EXISTING"
    exit 0
fi

lsusb -d "$VIDPID" >/dev/null 2>&1 || die "宿主机未检测到 $VIDPID(lsusb -d 确认)"

IDX=0
while grep -qE "^usb${IDX}:" "$CONF"; do
    IDX=$((IDX + 1))
    [[ $IDX -gt 14 ]] && die "没有空闲 usbN 槽位(0-14);请清理未使用的 USB 直通"
done
SUFFIX=",usb3=0"
[[ $USB3 -eq 1 ]] && SUFFIX=",usb3=1"
echo "将执行: usb${IDX} = host=${VIDPID}${SUFFIX}"
[[ $DRY_RUN -eq 1 ]] && { info "dry-run 结束。"; exit 0; }
confirm "确认接入?" || { echo "已取消。"; exit 2; }
backup_conf
qm set "$VMID" "-usb${IDX}" "host=${VIDPID}${SUFFIX}" || { echo "恢复: cp -a $BACKUP $CONF" >&2; exit 1; }
log "已挂载 usb${IDX}(配置改动需完全关机再开机生效)"
