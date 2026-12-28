#!/usr/bin/env bash
# =============================================================================
# attach-all.sh —— 直通设备组合接入(显卡+音频+USB+直通盘+自启)
#
# 调用同目录原语:attach-gpu.sh / attach-usb.sh / attach-disk.sh
# 真跑前先对每个启用组件做 --dry-run 预检;随后只确认一次。
# 任一步取消/失败/最终校验失败时,自动恢复本次 conf 备份(VM 必须 stopped)。
# USB 默认 VID:PID 为 Xbox 045e:02fe(示例);其他设备用 --vidpid,不需要则 --skip-usb。
#
# 交互模式只确认一次;磁盘选择在确认前完成(选择不算确认)。
# --dry-run 不提问、不备份、不修改。
# --yes 全流程无提示,且必须同时给 --expect-name(防止 VMID 手误)。
#
# 用法:
#   ./attach-all.sh --vmid 200 --dry-run
#   ./attach-all.sh --vmid 200 --disk /dev/disk/by-id/ata-XXXX
#   ./attach-all.sh --vmid 200 --disk /dev/disk/by-id/ata-XXXX --yes --expect-name bazzite
#   ./attach-all.sh --vmid 200 --skip-usb --skip-disk
#   ./attach-all.sh --vmid 200 --no-startup --no-xvga
#   ./attach-all.sh --vmid 200 --gpu <GPU 地址> --audio-addr <音频地址>
#   ./attach-all.sh --vmid 200 --audio-id <音频 PCI ID>   # 非 .1 布局时按 ID 搜索
#
# 说明:同卡同槽(GPU .0 + 音频 .1)由 attach-gpu.sh 合并为一条整卡 hostpci,
#      不带 .function,保证客机里 GPU 与 HDA 在同一虚拟 PCI 总线
#      (Linux 客机 HDMI 音频绑定与 ELD 需要;分开两条会导致 Bazzite 无声)。
#
# 回退用各原语 detach(本脚本只负责接入):
#   attach-gpu.sh --vmid 200 detach
#   attach-usb.sh --vmid 200 --vidpid 045e:02fe detach
#   attach-disk.sh --vmid 200 --disk /dev/disk/by-id/ata-XXXX detach
#
# 退出码:0 成功/干跑/用户取消;1 失败(已回滚);4 部分成功(已创建/回滚失败)
# =============================================================================
set -euo pipefail
export LC_ALL=C
umask 022

ORIG_ARGS=("$@")

VMID=""
GPU_ADDR=""
AUDIO_ADDR=""
AUDIO_ID=""
XVGA=1
REPLACE_OPTS=0
VIDPID="045e:02fe"   # Xbox 示例默认;其他设备用 --vidpid
VIDPID_GIVEN=0
USB3=0
DISK=""
SCSI_IDX=""
ALLOW_UNSTABLE=0
EXPECT_NAME=""
SKIP_GPU=0
SKIP_USB=0
SKIP_DISK=0
NO_STARTUP=0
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
state() { if [[ "$1" -eq 1 ]]; then echo "[跳过]"; else echo "[启用]"; fi; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --vmid)        [[ $# -ge 2 ]] || die "--vmid 需要参数值"; VMID="$2"; shift 2 ;;
        --gpu)         [[ $# -ge 2 ]] || die "--gpu 需要参数值"; GPU_ADDR="$2"; shift 2 ;;
        --audio-addr)  [[ $# -ge 2 ]] || die "--audio-addr 需要参数值"; AUDIO_ADDR="$2"; shift 2 ;;
        --audio-id)    [[ $# -ge 2 ]] || die "--audio-id 需要参数值"; AUDIO_ID="$2"; shift 2 ;;
        --no-xvga)     XVGA=0; shift ;;
        --replace-pci-options) REPLACE_OPTS=1; shift ;;
        --vidpid)      [[ $# -ge 2 ]] || die "--vidpid 需要参数值"; VIDPID="$2"; VIDPID_GIVEN=1; shift 2 ;;
        --usb3)        USB3=1; shift ;;
        --disk)        [[ $# -ge 2 ]] || die "--disk 需要参数值"; DISK="$2"; shift 2 ;;
        --scsi-index)  [[ $# -ge 2 ]] || die "--scsi-index 需要参数值"; SCSI_IDX="$2"; shift 2 ;;
        --allow-unstable-devpath) ALLOW_UNSTABLE=1; shift ;;
        --expect-name) [[ $# -ge 2 ]] || die "--expect-name 需要参数值"; EXPECT_NAME="$2"; shift 2 ;;
        --skip-gpu)    SKIP_GPU=1; shift ;;
        --skip-usb)    SKIP_USB=1; shift ;;
        --skip-disk)   SKIP_DISK=1; shift ;;
        --no-startup)  NO_STARTUP=1; shift ;;
        --yes)         ASSUME_YES=1; shift ;;
        --dry-run)     DRY_RUN=1; shift ;;
        --debug)       DEBUG=1; shift ;;
        -h|--help)     usage ;;
        *) die "未知参数: $1" ;;
    esac
done

echo "[启动] $(date '+%F %T') | $(basename "$0") | 参数: ${ORIG_ARGS[*]:-<无>} | VMID=${VMID:-<未指定>}"
echo "[启动] 组件: GPU$(state $SKIP_GPU) / USB$(state $SKIP_USB)(VID:PID=$VIDPID) / DISK$(state $SKIP_DISK) / vga none:$([ $SKIP_GPU -eq 0 ] && [ $XVGA -eq 1 ] && echo 启用 || echo 跳过) / startup:$([ $NO_STARTUP -eq 0 ] && echo 启用 || echo 跳过)"
if [[ $DEBUG -eq 1 ]]; then PS4='+[${LINENO}] '; set -x; fi
trap 'echo "[失败] 终止于第 $LINENO 行: $BASH_COMMAND(状态 $?)" >&2' ERR
trap 'rc=$?; echo "[退出] $(date "+%F %T") 状态 $rc"' EXIT

[[ -n "$VMID" ]] || die "缺少 --vmid"
[[ "$VMID" =~ ^[1-9][0-9]*$ && "$VMID" -ge 100 ]] || die "--vmid 必须是 >=100 的整数: $VMID"
[[ -z "$SCSI_IDX" || "$SCSI_IDX" =~ ^(0|[1-9][0-9]*)$ ]] || die "--scsi-index 必须是非负整数(不允许前导零): $SCSI_IDX"
[[ -z "$AUDIO_ID" || "$AUDIO_ID" =~ ^[0-9a-fA-F]{4}:[0-9a-fA-F]{4}$ ]] || die "--audio-id 格式应为 XXXX:XXXX: $AUDIO_ID"
[[ "$VIDPID" =~ ^[0-9a-fA-F]{4}:[0-9a-fA-F]{4}$ ]] || die "--vidpid 格式应为 XXXX:XXXX: $VIDPID"
[[ $EUID -eq 0 ]] || die "请以 root 运行"

CONF="/etc/pve/qemu-server/$VMID.conf"
[[ -e "$CONF" ]] || die "VMID $VMID 配置文件不存在"
VM_NAME=$(sed -n 's/^name: //p' "$CONF" | head -n 1)
[[ -n "$VM_NAME" ]] || die "无法从 $CONF 读取 VM 名称"
info "VM: $VMID / $VM_NAME"
[[ -z "$EXPECT_NAME" || "$EXPECT_NAME" == "$VM_NAME" ]] || die "VM 名称不匹配: 实际 $VM_NAME,期望 $EXPECT_NAME"
if [[ $ASSUME_YES -eq 1 && -z "$EXPECT_NAME" ]]; then
    die "--yes 模式必须同时给 --expect-name;当前 VM 是 $VM_NAME,例如: --expect-name $VM_NAME"
fi
STATUS=$(qm status "$VMID" 2>/dev/null | awk '{print $2}' || true)
if [[ $DRY_RUN -eq 0 && "$STATUS" != "stopped" ]]; then
    die "VM 当前状态为 ${STATUS:-未知},必须先关机(直通配置要求冷启动)"
fi

SELF_DIR=$(cd "$(dirname "$0")" && pwd)
for s in attach-gpu.sh attach-usb.sh attach-disk.sh; do
    [[ -f "$SELF_DIR/$s" ]] || die "缺少原语脚本: $SELF_DIR/$s"
done

# ---- 磁盘选择(确认前完成;选择不算确认)------------------------------------
mountpoints_of() { lsblk -rno MOUNTPOINTS "$1" 2>/dev/null | sed '/^$/d' || true; }
holder_of() {
    lsblk -rno NAME,TYPE "$1" 2>/dev/null | awk 'NR > 1 && $2 ~ /^(lvm|crypt|raid|md|mpath|bcache|integrity|isw_raid|ddf_raid)/ {print $1"("$2")"}' | paste -sd ', ' - || true
}
is_host_system_disk() {
    local target="$1" mp src name type
    for mp in / /boot /boot/efi /var; do
        src=$(findmnt -n -o SOURCE --target "$mp" 2>/dev/null || true)
        [[ -n "$src" ]] || continue
        src="${src%%\[*}"
        src=$(readlink -f "$src" 2>/dev/null || echo "$src")
        while read -r name type; do
            [[ "$type" == "disk" ]] || continue
            [[ "/dev/$name" == "$target" ]] && return 0
        done < <(lsblk -sno NAME,TYPE "$src" 2>/dev/null || true)
    done
    return 1
}
select_disk() {
    local d real i=0 sel sel_num
    candidates=()
    declare -A seen=()
    echo "[信息] 候选整盘(排除已挂载/占用/宿主系统盘):"
    for d in /dev/disk/by-id/ata-* /dev/disk/by-id/nvme-* /dev/disk/by-id/nvme-eui.* \
             /dev/disk/by-id/wwn-* /dev/disk/by-id/scsi-* /dev/disk/by-id/usb-*; do
        [[ -e "$d" ]] || continue
        case "$d" in *-part*) continue ;; esac
        real=$(readlink -f "$d" 2>/dev/null || echo "$d")
        [[ -n "${seen[$real]:-}" ]] && continue
        seen[$real]=1
        [[ "$(lsblk -dno TYPE "$real" 2>/dev/null | head -n 1)" == "disk" ]] || continue
        [[ -z "$(mountpoints_of "$real")" ]] || continue
        [[ -z "$(holder_of "$real")" ]] || continue
        case "$(blkid -s TYPE -o value "$real" 2>/dev/null | head -n 1)" in
            LVM2_member|linux_raid_member|crypto_LUKS|zfs_member|bcache|isw_raid_member|ddf_raid_member) continue ;;
        esac
        is_host_system_disk "$real" && continue
        candidates+=("$d")
        printf '  [%d] %s (%s)\n' "$i" "$d" "$(lsblk -dno SIZE "$d" 2>/dev/null || echo ?)"
        i=$((i + 1))
    done
    [[ ${#candidates[@]} -gt 0 ]] || die "无候选盘;请确认盘已在宿主、未挂载且未被占用"
    read -r -p "输入编号(其他键退出): " sel || die "读取选择输入失败"
    if [[ "$sel" =~ ^[0-9]+$ ]]; then
        sel_num=$((10#$sel))
        if (( sel_num >= 0 && sel_num < ${#candidates[@]} )); then
            DISK="${candidates[$sel_num]}"
        else
            echo "已取消。"; exit 0
        fi
    else
        echo "已取消。"; exit 0
    fi
}

if [[ $SKIP_DISK -eq 0 && -z "$DISK" ]]; then
    if [[ $ASSUME_YES -eq 1 && $DRY_RUN -eq 0 ]]; then
        die "--yes 模式必须用 --disk 指定直通盘(不能交互选盘)"
    fi
    if [[ $DRY_RUN -eq 0 ]]; then
        select_disk
    fi
fi

# 冲突提示
if [[ $SKIP_GPU -eq 1 && ( -n "$GPU_ADDR" || -n "$AUDIO_ADDR" || $XVGA -eq 0 ) ]]; then
    warn "--skip-gpu 已指定,忽略 GPU/音频/--no-xvga 相关参数"
fi
if [[ $SKIP_USB -eq 1 && ( $VIDPID_GIVEN -eq 1 || $USB3 -eq 1 ) ]]; then
    warn "--skip-usb 已指定,忽略 VIDPID/--usb3 相关参数"
fi
if [[ $SKIP_DISK -eq 1 && ( -n "$DISK" || -n "$SCSI_IDX" ) ]]; then
    warn "--skip-disk 已指定,忽略磁盘/--scsi-index 相关参数"
fi

GPU_ARGS=()
[[ -n "$GPU_ADDR" ]] && GPU_ARGS+=(--gpu "$GPU_ADDR")
[[ -n "$AUDIO_ADDR" ]] && GPU_ARGS+=(--audio-addr "$AUDIO_ADDR")
[[ -n "$AUDIO_ID" ]] && GPU_ARGS+=(--audio-id "$AUDIO_ID")
[[ $XVGA -eq 0 ]] && GPU_ARGS+=(--no-xvga)
[[ $REPLACE_OPTS -eq 1 ]] && GPU_ARGS+=(--replace-pci-options)

USB_ARGS=(--vidpid "$VIDPID")
[[ $USB3 -eq 1 ]] && USB_ARGS+=(--usb3)

DISK_ARGS=()
[[ -n "$DISK" ]] && DISK_ARGS+=(--disk "$DISK")
[[ -n "$SCSI_IDX" ]] && DISK_ARGS+=(--scsi-index "$SCSI_IDX")
[[ $ALLOW_UNSTABLE -eq 1 ]] && DISK_ARGS+=(--allow-unstable-devpath)

COMMON=(--expect-name "$VM_NAME")
[[ $DEBUG -eq 1 ]] && COMMON+=(--debug)

preflight() {
    echo "=== 预检(只读) ==="
    [[ $SKIP_GPU -eq 0 ]] && { bash "$SELF_DIR/attach-gpu.sh" --vmid "$VMID" "${GPU_ARGS[@]}" "${COMMON[@]}" --dry-run || return 1; }
    [[ $SKIP_USB -eq 0 ]] && { bash "$SELF_DIR/attach-usb.sh" --vmid "$VMID" "${USB_ARGS[@]}" "${COMMON[@]}" --dry-run || return 1; }
    [[ $SKIP_DISK -eq 0 ]] && { bash "$SELF_DIR/attach-disk.sh" --vmid "$VMID" "${DISK_ARGS[@]}" "${COMMON[@]}" --dry-run || return 1; }
    return 0
}
preflight || die "预检失败,未做任何修改(若 GPU 尚未绑定 vfio-pci,可先用 --skip-gpu 验证其他组件)"

if [[ $DRY_RUN -eq 1 ]]; then
    echo "=== 组合附加项 ==="
    if [[ $SKIP_GPU -eq 0 && $XVGA -eq 1 ]]; then
        echo "  vga none(画面走直通卡)"
    else
        echo "  保留现有显示设置(未接入主显卡或 --no-xvga)"
    fi
    echo "  startup order=1$([ $NO_STARTUP -eq 1 ] && echo '(跳过)')"
    info "attach-all dry-run 完成,未做修改。"
    exit 0
fi

# ---- 计划与确认 -------------------------------------------------------------
echo "============================================================"
echo "将接入 VM $VMID( $VM_NAME ):"
echo "  GPU      : $([ $SKIP_GPU -eq 0 ] && echo "${GPU_ADDR:-自动检测}(音频 ${AUDIO_ADDR:-自动/无},x-vga=$XVGA)" || echo 跳过)"
echo "  USB      : $([ $SKIP_USB -eq 0 ] && echo "$VIDPID(usb3=$USB3)" || echo 跳过)"
echo "  直通盘   : $([ $SKIP_DISK -eq 0 ] && echo "${DISK:-<未指定>}(scsi 索引 ${SCSI_IDX:-自动})" || echo 跳过)"
echo "  显示     : $([ $SKIP_GPU -eq 0 ] && [ $XVGA -eq 1 ] && echo "vga none" || echo "保留现有")"
echo "  开机自启 : $([ $NO_STARTUP -eq 0 ] && echo "startup order=1" || echo "不设置")"
echo "  失败回滚 : 自动恢复本次 conf 备份"
echo "============================================================"

if [[ $ASSUME_YES -eq 0 ]]; then
    read -r -p "确认接入以上组件?输入 Y 继续,其他键退出: " ans || die "读取确认输入失败"
    [[ "$ans" == "Y" || "$ans" == "y" ]] || { echo "已取消。"; exit 0; }
fi

# ---- 备份并执行 -------------------------------------------------------------
mkdir -p /root/backup
BACKUP="/root/backup/vm-$VMID-attach-$(date +%Y%m%d-%H%M%S)-$$.conf"
cp -a "$CONF" "$BACKUP" || die "无法备份 conf"
cmp -s "$CONF" "$BACKUP" || die "conf 备份校验失败: $BACKUP"
log "conf 已备份:$BACKUP"

restore_backup() {
    [[ -n "$BACKUP" && -e "$BACKUP" ]] || { echo "[错误] 没有可用备份" >&2; return 1; }
    local st
    st=$(qm status "$VMID" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$st" != "stopped" ]]; then
        echo "[错误] VM 状态为 ${st:-未知},未自动恢复;备份: $BACKUP" >&2
        return 1
    fi
    if cp -a "$BACKUP" "$CONF" && cmp -s "$BACKUP" "$CONF"; then
        log "已恢复 conf: $BACKUP"
        return 0
    fi
    echo "[错误] 自动恢复失败;请手工: cp -a $BACKUP $CONF" >&2
    return 1
}

run_step() {
    local name="$1"; shift
    local step_rc=0
    bash "$@" || step_rc=$?
    if [[ $step_rc -ne 0 ]]; then
        if [[ $step_rc -eq 2 ]]; then
            echo "[错误] $name 已取消,组合操作中止" >&2
        else
            echo "[错误] $name 失败(状态 $step_rc),组合操作中止" >&2
        fi
        if restore_backup; then exit 1; else exit 4; fi
    fi
}

run_qm() {
    local name="$1"; shift
    local step_rc=0
    qm "$@" || step_rc=$?
    if [[ $step_rc -ne 0 ]]; then
        echo "[错误] $name 失败(状态 $step_rc),组合操作中止" >&2
        if restore_backup; then exit 1; else exit 4; fi
    fi
}

[[ $SKIP_GPU -eq 0 ]] && run_step "GPU" "$SELF_DIR/attach-gpu.sh" --vmid "$VMID" "${GPU_ARGS[@]}" "${COMMON[@]}" --yes
[[ $SKIP_USB -eq 0 ]] && run_step "USB" "$SELF_DIR/attach-usb.sh" --vmid "$VMID" "${USB_ARGS[@]}" "${COMMON[@]}" --yes
[[ $SKIP_DISK -eq 0 ]] && run_step "直通盘" "$SELF_DIR/attach-disk.sh" --vmid "$VMID" "${DISK_ARGS[@]}" "${COMMON[@]}" --yes

if [[ $SKIP_GPU -eq 0 && $XVGA -eq 1 ]]; then
    run_qm "显示置 none" set "$VMID" -vga none
else
    info "保留现有显示设置(未接入主显卡或 --no-xvga)"
fi

if [[ $NO_STARTUP -eq 0 ]]; then
    run_qm "设置开机自启" set "$VMID" -startup order=1
fi

# ---- 最终校验 ---------------------------------------------------------------
CONFIG=$(qm config "$VMID" 2>/dev/null || true)
PROBLEMS=()
if [[ $SKIP_GPU -eq 0 ]]; then
    grep -qE '^hostpci[0-9]+:' <<< "$CONFIG" || PROBLEMS+=("没有 hostpci 直通行")
    if [[ -n "$GPU_ADDR" ]]; then
        # 整卡条目不带 .function(0000:03:00),按槽位比对,兼容旧的 function 条目
        GPU_SLOT_NORM=$(printf '%s' "$GPU_ADDR" | tr 'A-F' 'a-f')
        GPU_SLOT_NORM="${GPU_SLOT_NORM#0000:}"
        GPU_SLOT_NORM="${GPU_SLOT_NORM%.*}"
        FOUND_GPU=0
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            entry=${line#*: }
            entry=${entry%%,*}
            entry=$(printf '%s' "$entry" | tr 'A-F' 'a-f')
            entry="${entry#0000:}"
            entry="${entry%.*}"
            [[ "$entry" == "$GPU_SLOT_NORM" ]] && FOUND_GPU=1
        done < <(grep -E '^hostpci[0-9]+:' <<< "$CONFIG" || true)
        [[ $FOUND_GPU -eq 1 ]] || PROBLEMS+=("未找到 GPU $GPU_ADDR(或其整卡条目)")
    fi
    [[ $XVGA -eq 1 ]] && { grep -q 'x-vga=1' <<< "$CONFIG" || PROBLEMS+=("缺少 x-vga=1"); }
fi
if [[ $SKIP_USB -eq 0 ]]; then
    grep -qE "^usb[0-9]+:.*host=${VIDPID}(,|$)" <<< "$CONFIG" || PROBLEMS+=("未找到 USB $VIDPID")
fi
if [[ $SKIP_DISK -eq 0 && -n "$DISK" ]]; then
    DISK_REAL_CHECK=$(readlink -f "$DISK" 2>/dev/null || echo "$DISK")
    FOUND_DISK=0
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        path=${line#*: }
        path=${path%%,*}
        [[ "$(readlink -f "$path" 2>/dev/null || echo "$path")" == "$DISK_REAL_CHECK" ]] && FOUND_DISK=1
    done < <(grep -E '^scsi[0-9]+: /dev/' <<< "$CONFIG" || true)
    [[ $FOUND_DISK -eq 1 ]] || PROBLEMS+=("未找到直通盘 $DISK")
fi
if [[ $SKIP_GPU -eq 0 && $XVGA -eq 1 ]]; then
    grep -q '^vga: none' <<< "$CONFIG" || PROBLEMS+=("vga 不是 none")
fi
if [[ $NO_STARTUP -eq 0 ]]; then
    grep -q '^startup: order=1' <<< "$CONFIG" || PROBLEMS+=("startup 不是 order=1")
fi

if [[ ${#PROBLEMS[@]} -gt 0 ]]; then
    echo "[错误] 最终校验失败,准备回滚:" >&2
    printf '  - %s\n' "${PROBLEMS[@]}" >&2
    if restore_backup; then exit 1; else exit 4; fi
fi

echo
log "接入完成。核对:"
printf '%s\n' "$CONFIG" | grep -E '^(hostpci[0-9]+:|usb[0-9]+:|scsi[0-9]+:|vga:|startup:)' || true
echo "  启动 VM 后 noVNC 黑屏 = 正常;画面在直通卡物理输出。"
