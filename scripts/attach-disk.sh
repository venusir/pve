#!/usr/bin/env bash
# =============================================================================
# attach-disk.sh —— 整盘直通原语脚本(attach|detach)
#
# attach: 把物理盘以整盘方式挂到空闲 scsiN(需 --disk by-id 或交互选择)
#         /dev/sdX 会先解析为稳定 by-id;无法解析时必须 --allow-unstable-devpath
#         --yes 模式必须显式 --disk;--dry-run 未给盘时只列候选,不提问
# detach: 移除指定盘的直通行(不触碰数据);设备不存在时可按 conf 字面值
#         或 --scsi-index 删除(仅 /dev/... 直通行,拒绝系统盘卷)
# 安全守卫:拒绝分区、已挂载、swap、LVM/RAID/加密/ZFS/bcache 及宿主系统盘
# 通用直通细节见 PVE/硬盘直通.md;客户机内格式化/挂载另行处理
#
# 用法:
#   ./attach-disk.sh --vmid 200 --disk /dev/disk/by-id/ata-XXXX
#   ./attach-disk.sh --vmid 200 --disk /dev/disk/by-id/ata-XXXX --yes --expect-name win11
#   ./attach-disk.sh --vmid 200 --disk /dev/sdb --allow-unstable-devpath
#   ./attach-disk.sh --vmid 200 --dry-run
#   ./attach-disk.sh --vmid 200 --disk /dev/disk/by-id/ata-XXXX detach
#   ./attach-disk.sh --vmid 200 --scsi-index 1 detach
#
# 退出码:0 成功/幂等;1 失败;2 取消
# =============================================================================
set -euo pipefail
export LC_ALL=C
umask 022

ORIG_ARGS=("$@")

VMID=""
DISK=""
ACTION="attach"
SCSI_IDX=""
EXPECT_NAME=""
ALLOW_UNSTABLE=0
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
        --disk)        [[ $# -ge 2 ]] || die "--disk 需要参数值"; DISK="$2"; shift 2 ;;
        --scsi-index)  [[ $# -ge 2 ]] || die "--scsi-index 需要参数值"; SCSI_IDX="$2"; shift 2 ;;
        --expect-name) [[ $# -ge 2 ]] || die "--expect-name 需要参数值"; EXPECT_NAME="$2"; shift 2 ;;
        --allow-unstable-devpath) ALLOW_UNSTABLE=1; shift ;;
        --yes)         ASSUME_YES=1; shift ;;
        --dry-run)     DRY_RUN=1; shift ;;
        --debug)       DEBUG=1; shift ;;
        -h|--help)     usage ;;
        attach|detach) ACTION="$1"; shift ;;
        *) die "未知参数: $1" ;;
    esac
done

echo "[启动] $(date '+%F %T') | $(basename "$0") $ACTION | 参数: ${ORIG_ARGS[*]:-<无>} | VMID=${VMID:-<未指定>}"
if [[ $DEBUG -eq 1 ]]; then PS4='+[${LINENO}] '; set -x; fi
trap 'echo "[失败] 终止于第 $LINENO 行: $BASH_COMMAND(状态 $?)" >&2' ERR
trap 'rc=$?; echo "[退出] $(date "+%F %T") 状态 $rc"' EXIT

[[ -z "$DISK" || "$DISK" == /* ]] || die "--disk 必须是绝对路径: $DISK"
[[ -z "$SCSI_IDX" || "$SCSI_IDX" =~ ^(0|[1-9][0-9]*)$ ]] || die "--scsi-index 必须是非负整数(不允许前导零): $SCSI_IDX"
[[ -z "$VMID" || "$VMID" =~ ^[1-9][0-9]*$ ]] || die "--vmid 必须是正整数: $VMID"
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

# ---- 守卫函数 ---------------------------------------------------------------
mountpoints_of() { lsblk -rno MOUNTPOINTS "$1" 2>/dev/null | sed '/^$/d' || true; }

holder_of() {
    lsblk -rno NAME,TYPE "$1" 2>/dev/null | awk 'NR > 1 && $2 ~ /^(lvm|crypt|raid|md|mpath|bcache|integrity|isw_raid|ddf_raid)/ {print $1"("$2")"}' | paste -sd ', ' - || true
}

is_swap() {
    local target="$1" sw
    while read -r sw; do
        [[ -z "$sw" ]] && continue
        sw="${sw%%\[*}"
        sw=$(readlink -f "$sw" 2>/dev/null || echo "$sw")
        [[ "$sw" == "$target" ]] && return 0
    done < <(swapon --show=NAME --noheadings 2>/dev/null || true)
    return 1
}

is_host_system_disk() {
    local target="$1" mp src name type unresolved=0
    for mp in / /boot /boot/efi /var; do
        src=$(findmnt -n -o SOURCE --target "$mp" 2>/dev/null || true)
        [[ -n "$src" ]] || continue
        src="${src%%\[*}"
        if [[ "$src" == /dev/* ]]; then
            src=$(readlink -f "$src" 2>/dev/null || echo "$src")
            local mapped=0
            while read -r name type; do
                [[ "$type" == "disk" ]] || continue
                mapped=1
                [[ "/dev/$name" == "$target" ]] && return 0
            done < <(lsblk -sno NAME,TYPE "$src" 2>/dev/null || true)
            [[ $mapped -eq 1 ]] || unresolved=1
        elif [[ "$src" == *"/"* && "$src" != "overlay" && "$src" != "tmpfs" && "$src" != "none" ]]; then
            if command -v zpool >/dev/null 2>&1; then
                local pool="${src%%/*}" real
                while read -r name; do
                    [[ "$name" == /dev/* ]] || continue
                    real=$(readlink -f "$name" 2>/dev/null || echo "$name")
                    [[ "$real" == "$target" ]] && return 0
                done < <(zpool status -P "$pool" 2>/dev/null | awk '/\/dev\//{print $1}' || true)
            fi
            unresolved=1
        fi
    done
    if [[ $unresolved -eq 1 ]]; then
        warn "无法把系统挂载点完全解析到块设备;继续依赖 ZFS/holder 检查,请手动确认目标盘不是系统盘"
    fi
    return 1
}

candidate_ok() {
    local d="$1" real
    [[ -b "$d" ]] || return 1
    real=$(readlink -f "$d" 2>/dev/null || echo "$d")
    [[ "$(lsblk -dno TYPE "$real" 2>/dev/null | head -n 1)" == "disk" ]] || return 1
    [[ -z "$(mountpoints_of "$real")" ]] || return 1
    is_swap "$real" && return 1
    [[ -z "$(holder_of "$real")" ]] || return 1
    case "$(blkid -s TYPE -o value "$real" 2>/dev/null | head -n 1)" in
        LVM2_member|linux_raid_member|crypto_LUKS|zfs_member|bcache|isw_raid_member|ddf_raid_member) return 1 ;;
    esac
    is_host_system_disk "$real" && return 1
    return 0
}

find_disk_lines() {
    local line path target
    target=$(readlink -f "$DISK" 2>/dev/null || echo "$DISK")
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        path=$(echo "$line" | sed -E 's/^[a-z0-9]+[0-9]*: ([^,]+).*/\1/')
        [[ "$path" == /dev/* ]] || continue
        if [[ "$path" == "$DISK" ]]; then
            echo "$line"
            continue
        fi
        if [[ -e "$DISK" && "$(readlink -f "$path" 2>/dev/null || echo "$path")" == "$target" ]]; then
            echo "$line"
        fi
    done < <(grep -E '^(scsi|sata|ide|virtio)[0-9]+: /dev/' "$CONF" || true)
}

check_other_vms_disk() {
    local other line path target other_real other_parent
    target=$(readlink -f "$DISK" 2>/dev/null || echo "$DISK")
    local -A seen=()
    for other in /etc/pve/qemu-server/*.conf /etc/pve/nodes/*/qemu-server/*.conf; do
        [[ ! -e "$other" || "$other" == "$CONF" ]] && continue
        other_real=$(readlink -f "$other" 2>/dev/null || echo "$other")
        [[ -n "${seen[$other_real]:-}" ]] && continue
        seen[$other_real]=1
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            path=$(echo "$line" | sed -E 's/^[a-z0-9]+[0-9]*: ([^,]+).*/\1/')
            [[ "$path" == /dev/* ]] || continue
            other_real=$(readlink -f "$path" 2>/dev/null || echo "$path")
            other_parent=$(lsblk -no PKNAME "$other_real" 2>/dev/null | head -n 1 || true)
            if [[ "$other_real" == "$target" || ( -n "$other_parent" && "/dev/$other_parent" == "$target" ) ]]; then
                die "盘已被其他 VM 使用: $other(先停用并移除其直通行)"
            fi
        done < <(grep -E '^(scsi|sata|ide|virtio)[0-9]+: /dev/' "$other" 2>/dev/null || true)
    done
}

resolve_stable_disk() {
    local real alias pattern
    real=$(readlink -f "$DISK" 2>/dev/null || echo "$DISK")
    case "$DISK" in
        /dev/disk/by-id/*|/dev/disk/by-path/*) return 0 ;;
        /dev/sd*|/dev/vd*|/dev/hd*|/dev/nvme*) ;;
        *) return 0 ;;
    esac
    for pattern in ata- nvme- nvme-eui. wwn- scsi- usb-; do
        for alias in /dev/disk/by-id/"${pattern}"*; do
            [[ -L "$alias" ]] || continue
            case "$alias" in *-part*) continue ;; esac
            [[ "$(readlink -f "$alias" 2>/dev/null || echo "$alias")" == "$real" ]] || continue
            info "使用稳定路径: $DISK -> $alias"
            DISK="$alias"
            return 0
        done
    done
    if [[ $ALLOW_UNSTABLE -eq 1 ]]; then
        warn "找不到 $DISK 的 by-id 别名;按 --allow-unstable-devpath 继续使用不稳定路径"
        return 0
    fi
    die "找不到 $DISK 的稳定 /dev/disk/by-id 别名;请改用 by-id,或显式 --allow-unstable-devpath"
}

backup_conf() {
    mkdir -p /root/backup
    BACKUP="/root/backup/vm-$VMID-disk-$(date +%Y%m%d-%H%M%S)-$$.conf"
    cp -a "$CONF" "$BACKUP" || die "无法备份 conf"
    cmp -s "$CONF" "$BACKUP" || die "conf 备份校验失败: $BACKUP"
    info "conf 已备份:$BACKUP"
}

# ---- detach -----------------------------------------------------------------
if [[ "$ACTION" == "detach" ]]; then
    if [[ -n "$SCSI_IDX" ]]; then
        LINE=$(grep -E "^scsi${SCSI_IDX}:" "$CONF" 2>/dev/null | head -n 1 || true)
        [[ -n "$LINE" ]] || die "conf 中没有 scsi${SCSI_IDX}"
        VALUE=${LINE#*: }
        VALUE=${VALUE%%,*}
        [[ "$VALUE" == /dev/* ]] || die "scsi${SCSI_IDX} 是 VM 系统盘卷($VALUE),拒绝 detach"
        if [[ -n "$DISK" ]]; then
            VALUE_REAL=$(readlink -f "$VALUE" 2>/dev/null || echo "$VALUE")
            DISK_REAL_CHECK=$(readlink -f "$DISK" 2>/dev/null || echo "$DISK")
            [[ "$VALUE" == "$DISK" || "$VALUE_REAL" == "$DISK_REAL_CHECK" ]] \
                || die "--scsi-index 与 --disk 不匹配: $VALUE vs $DISK"
        fi
        echo "将移除: $LINE(仅移除引用,不触碰数据)"
        [[ $DRY_RUN -eq 1 ]] && { info "dry-run 结束。"; exit 0; }
        confirm "确认移除 scsi${SCSI_IDX}?" || { echo "已取消。"; exit 2; }
        backup_conf
        qm set "$VMID" -delete "scsi${SCSI_IDX}" || { echo "恢复: cp -a $BACKUP $CONF" >&2; exit 1; }
        log "已移除 scsi${SCSI_IDX}"
        exit 0
    fi
    [[ -n "$DISK" ]] || die "detach 需要 --disk 或 --scsi-index"
    LINES=$(find_disk_lines || true)
    if [[ -z "$LINES" ]]; then
        info "conf 中未找到该盘直通行;设备缺失时可改用 --scsi-index"
        exit 0
    fi
    echo "将移除:"
    printf '  %s\n' "$LINES"
    echo "  (仅移除引用,不触碰数据)"
    [[ $DRY_RUN -eq 1 ]] && { info "dry-run 结束。"; exit 0; }
    confirm "确认移除?" || { echo "已取消。"; exit 2; }
    backup_conf
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        key=${line%%:*}
        qm set "$VMID" -delete "$key" || { echo "恢复: cp -a $BACKUP $CONF" >&2; exit 1; }
        log "已移除 $key(盘回到宿主可用)"
    done <<< "$LINES"
    exit 0
fi

# ---- attach: 选盘 -----------------------------------------------------------
if [[ -z "$DISK" ]]; then
    if [[ $ASSUME_YES -eq 1 && $DRY_RUN -eq 0 ]]; then
        die "--yes 模式必须用 --disk 指定盘(不能交互选盘)"
    fi
    echo "[信息] 候选整盘(排除已挂载/占用/宿主系统盘):"
    candidates=()
    declare -A seen=()
    i=0
    for d in /dev/disk/by-id/ata-* /dev/disk/by-id/nvme-* /dev/disk/by-id/nvme-eui.* \
             /dev/disk/by-id/wwn-* /dev/disk/by-id/scsi-* /dev/disk/by-id/usb-*; do
        [[ -e "$d" ]] || continue
        case "$d" in *-part*) continue ;; esac
        real=$(readlink -f "$d" 2>/dev/null || echo "$d")
        [[ -n "${seen[$real]:-}" ]] && continue
        seen[$real]=1
        candidate_ok "$d" || continue
        candidates+=("$d")
        printf '  [%d] %s (%s)\n' "$i" "$d" "$(lsblk -dno SIZE "$d" 2>/dev/null || echo ?)"
        i=$((i + 1))
    done
    if [[ ${#candidates[@]} -eq 0 ]]; then
        info "无候选盘;请确认盘已在宿主、未挂载且未被占用"
        exit 0
    fi
    if [[ $DRY_RUN -eq 1 ]]; then
        info "dry-run:未指定 --disk;真实运行请加 --disk 或交互选择编号。"
        exit 0
    fi
    read -r -p "输入编号(其他键退出): " sel || die "读取选择输入失败"
    if [[ "$sel" =~ ^[0-9]+$ ]]; then
        sel_num=$((10#$sel))
        if (( sel_num >= 0 && sel_num < ${#candidates[@]} )); then
            DISK="${candidates[$sel_num]}"
        else
            echo "已取消。"; exit 2
        fi
    else
        echo "已取消。"; exit 2
    fi
fi

# ---- attach: 目标盘守卫 -----------------------------------------------------
[[ -e "$DISK" ]] || die "盘不存在: $DISK"
[[ -b "$DISK" ]] || die "不是块设备: $DISK"
DISK_REAL=$(readlink -f "$DISK" 2>/dev/null || echo "$DISK")
[[ "$(lsblk -dno TYPE "$DISK_REAL" 2>/dev/null | head -n 1)" == "disk" ]] || die "只支持整盘直通,请传整盘路径(不是分区): $DISK"
resolve_stable_disk
DISK_REAL=$(readlink -f "$DISK" 2>/dev/null || echo "$DISK")

MPS=$(mountpoints_of "$DISK_REAL")
[[ -z "$MPS" ]] || die "盘已被宿主挂载: $MPS(先 umount)"
is_swap "$DISK_REAL" && die "盘正被用作 swap,拒绝直通"
HOLDERS=$(holder_of "$DISK_REAL")
[[ -z "$HOLDERS" ]] || die "盘上存在 LVM/RAID/加密/ZFS/bcache 等 holder: $HOLDERS(请先解除)"
DISK_FSTYPE=$(blkid -s TYPE -o value "$DISK_REAL" 2>/dev/null | head -n 1 || true)
case "$DISK_FSTYPE" in
    LVM2_member|linux_raid_member|crypto_LUKS|zfs_member|bcache|isw_raid_member|ddf_raid_member)
        die "盘带有 $DISK_FSTYPE 元数据,拒绝直通" ;;
esac
is_host_system_disk "$DISK_REAL" && die "目标盘是宿主系统盘,拒绝直通"
check_other_vms_disk

LINES=$(find_disk_lines || true)
if [[ -n "$LINES" ]]; then
    info "该盘已在直通中,跳过: $LINES"
    exit 0
fi

if [[ -n "$SCSI_IDX" ]]; then
    grep -qE "^scsi${SCSI_IDX}:" "$CONF" && die "scsi${SCSI_IDX} 已被占用,拒绝覆盖"
else
    SCSI_IDX=0
    while grep -qE "^scsi${SCSI_IDX}:" "$CONF"; do SCSI_IDX=$((SCSI_IDX + 1)); done
fi

echo "将执行: scsi${SCSI_IDX} = $DISK(整盘直通,不格式化)"
[[ "$DISK" == /dev/disk/by-id/* ]] || warn "当前使用非 by-id 路径;建议改用 /dev/disk/by-id/ 避免漂移"
[[ $DRY_RUN -eq 1 ]] && { info "dry-run 结束。"; exit 0; }
confirm "确认接入?" || { echo "已取消。"; exit 2; }
backup_conf
qm set "$VMID" "-scsi${SCSI_IDX}" "$DISK" || { echo "恢复: cp -a $BACKUP $CONF" >&2; exit 1; }
log "已挂载 scsi${SCSI_IDX};客户机内初始化(格式化/挂载)见对应客机指南或 init 脚本"
