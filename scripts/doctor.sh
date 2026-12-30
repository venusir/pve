#!/usr/bin/env bash
# =============================================================================
# doctor.sh —— PVE 宿主机直通环境体检(只读)
#
# 检查项:
#   1. PVE 工具与内核/IOMMU 参数/vfio 模块
#   2. vfio-pci 当前接管的 PCI 设备与 IOMMU 组数量
#   3. 存储状态与 VM 列表
#   4. 可选 --vmid N:检查该 VM 的 hostpci / usb / 直通盘 / vga / startup 配置
#   5. 备份目录(/root/backup 或 PVE_BACKUP_DIR)中的 conf 备份
#
# 本脚本不修改任何配置,不启动/停止 VM。
# 退出码:0 未发现失败项;1 存在失败项;2 参数错误
#
# 用法:
#   ./doctor.sh
#   ./doctor.sh --vmid 200
#   ./doctor.sh --vmid 200 --backup-dir /root/backup
# =============================================================================
set -euo pipefail
export LC_ALL=C

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

TARGET_VMID=""
BACKUP_DIR="${PVE_BACKUP_DIR:-/root/backup}"
FAILS=0
WARNS=0
FAILS_LIST=()
WARNS_LIST=()

usage() {
    awk 'NR > 1 && /^set -euo pipefail$/{exit} NR > 1 {sub(/^# ?/, ""); print}' "$0"
    exit 0
}

pass() { echo "[通过] $*"; }
fail() { echo "[失败] $*" >&2; FAILS=$((FAILS + 1)); FAILS_LIST+=("$*"); }
warn_item() { echo "[警告] $*" >&2; WARNS=$((WARNS + 1)); WARNS_LIST+=("$*"); }
skip() { echo "[跳过] $*"; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --vmid)       [[ $# -ge 2 ]] || { echo "[错误] --vmid 需要参数值" >&2; exit 2; }
                      TARGET_VMID="$2"; shift 2 ;;
        --backup-dir) [[ $# -ge 2 ]] || { echo "[错误] --backup-dir 需要参数值" >&2; exit 2; }
                      BACKUP_DIR="$2"; shift 2 ;;
        -h|--help)    usage ;;
        *) echo "[错误] 未知参数: $1(用 -h 查看帮助)" >&2; exit 2 ;;
    esac
done

if [[ -n "$TARGET_VMID" ]]; then
    [[ "$TARGET_VMID" =~ ^[1-9][0-9]*$ ]] || { echo "[错误] --vmid 必须是正整数: $TARGET_VMID" >&2; exit 2; }
fi

echo "============================================================"
echo "PVE 直通环境体检 | $(date '+%F %T') | 宿主机: $(hostname)"
echo "============================================================"

# ---- 1. 基础环境 -------------------------------------------------------------
echo "--- 1. 基础环境 ---"
for cmd in qm pvesm lspci lsblk lsusb; do
    if command -v "$cmd" >/dev/null 2>&1; then
        pass "命令存在: $cmd"
    else
        fail "缺少命令: $cmd"
    fi
done
if command -v pveversion >/dev/null 2>&1; then
    pass "PVE 版本: $(pveversion 2>/dev/null || echo 未知)"
else
    warn_item "未找到 pveversion(确认这是 PVE 宿主机)"
fi
echo "  内核: $(uname -r)"
if [[ -r /proc/cmdline ]]; then
    CMDLINE=$(cat /proc/cmdline)
    if [[ "$CMDLINE" == *intel_iommu=on* || "$CMDLINE" == *amd_iommu=on* || "$CMDLINE" == *iommu=pt* ]]; then
        pass "内核命令行包含 IOMMU 参数"
    else
        warn_item "内核命令行未见 intel_iommu=on / amd_iommu=on / iommu=pt(新内核可能默认开启,按 CPU 厂商确认)"
    fi
    if [[ "$CMDLINE" == *"vfio-pci"* ]]; then
        pass "内核命令行预留了 vfio-pci"
    else
        skip "内核命令行未见 vfio-pci(可在 /etc/modules 或 driverctl 绑定)"
    fi
fi
if [[ -r /sys/module/vfio/parameters/enable_unsafe_noiommu_mode ]]; then
    if [[ "$(cat /sys/module/vfio/parameters/enable_unsafe_noiommu_mode 2>/dev/null || echo N)" == "Y" ]]; then
        warn_item "vfio enable_unsafe_noiommu_mode=Y(无 IOMMU 隔离,不建议生产使用)"
    fi
fi
for mod in vfio vfio_iommu_type1 vfio_pci; do
    if grep -qE "^${mod}[[:space:]]" /proc/modules 2>/dev/null; then
        pass "模块已加载: $mod"
    elif grep -qE "^${mod}$" /etc/modules 2>/dev/null; then
        skip "模块 $mod 写入 /etc/modules 但当前未加载(重启后生效?)"
    else
        warn_item "模块未加载且未写入 /etc/modules: $mod"
    fi
done

# ---- 2. vfio-pci 接管设备 ----------------------------------------------------
echo "--- 2. IOMMU / vfio-pci ---"
if [[ -d /sys/kernel/iommu_groups ]]; then
    IOMMU_GROUPS=$(find /sys/kernel/iommu_groups -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')
    pass "IOMMU 组数量: $IOMMU_GROUPS"
else
    warn_item "未找到 /sys/kernel/iommu_groups(IOMMU 可能未开启)"
fi
if command -v lspci >/dev/null 2>&1; then
    VFIO_LINES=$(lspci -Dnnk 2>/dev/null | awk '
        /^[0-9a-fA-F]{4}:/ { bdf=$1; line=$0; drv=""; next }
        /Kernel driver in use: vfio-pci/ { drv="vfio-pci" }
        /^$/ { if (bdf != "" && drv == "vfio-pci") print bdf "  " line; bdf=""; drv="" }
        END { if (bdf != "" && drv == "vfio-pci") print bdf "  " line }
    ' || true)
    if [[ -n "$VFIO_LINES" ]]; then
        echo "  vfio-pci 接管的设备:"
        printf '%s\n' "$VFIO_LINES" | sed 's/^/    /'
        pass "检测到 vfio-pci 设备 $(printf '%s\n' "$VFIO_LINES" | wc -l | tr -d ' ') 个"
    else
        warn_item "当前没有设备由 vfio-pci 接管(直通前需先绑定,见 PCIe直通.md §1.2)"
    fi
    ACS=$(lspci -vv 2>/dev/null | grep -c 'ACSCtl: SrcValid+' || true)
    echo "  带 ACS 能力的桥/设备行: ${ACS:-0}"
fi

# ---- 3. 存储与 VM ------------------------------------------------------------
echo "--- 3. 存储与 VM ---"
if command -v pvesm >/dev/null 2>&1; then
    # 注意:pvesm status 的 TYPE 列是存储类型(dir/nfs/lvmthin...),不是 content;
    # 必须用 --content 过滤才能判断某类存储是否可用。
    ISO_ROWS=$(pvesm status --content iso 2>/dev/null || true)
    IMG_ROWS=$(pvesm status --content images 2>/dev/null || true)
    ACTIVE_ISO=$(printf '%s\n' "$ISO_ROWS" | awk 'NR > 1 && $3 == "active" {print $1}' | tr '\n' ' ')
    ACTIVE_IMG=$(printf '%s\n' "$IMG_ROWS" | awk 'NR > 1 && $3 == "active" {print $1}' | tr '\n' ' ')
    pass "活动 ISO 存储: ${ACTIVE_ISO:-<无>}"
    pass "活动 VM 磁盘存储: ${ACTIVE_IMG:-<无>}"
    if [[ -z "$ACTIVE_ISO" ]]; then fail "没有活动的 ISO 存储"; fi
    if [[ -z "$ACTIVE_IMG" ]]; then fail "没有活动的 images 存储"; fi
fi
if command -v qm >/dev/null 2>&1; then
    VM_LIST=$(qm list 2>/dev/null || true)
    if [[ -n "$VM_LIST" ]]; then
        echo "  当前 VM:"
        printf '%s\n' "$VM_LIST" | sed 's/^/    /'
        pass "qm list 可读取"
    else
        warn_item "qm list 无输出(可能无 VM 或权限不足)"
    fi
fi

# ---- 4. 目标 VM 配置检查 -----------------------------------------------------
if [[ -n "$TARGET_VMID" ]]; then
    echo "--- 4. 目标 VM $TARGET_VMID 配置 ---"
    CONF_DIR="${PVE_QEMU_CONF_DIR:-/etc/pve/qemu-server}"
    VM_CONF="$CONF_DIR/$TARGET_VMID.conf"
    if [[ ! -e "$VM_CONF" ]]; then
        fail "VM $TARGET_VMID 配置文件不存在: $VM_CONF"
    else
        pass "配置文件存在: $VM_CONF"
        VM_NAME=$(sed -n 's/^name: //p' "$VM_CONF" | head -n 1)
        pass "VM 名称: ${VM_NAME:-<未设置>}"
        if grep -q '^vga: none' "$VM_CONF"; then
            pass "vga: none(画面走直通显卡)"
        else
            warn_item "未设置 vga: none(直通主显卡时建议设为 none)"
        fi
        if grep -q '^startup:.*order=' "$VM_CONF"; then
            pass "已设置开机自启: $(grep '^startup:' "$VM_CONF" | head -n 1)"
        else
            skip "未设置 startup order(可选)"
        fi
        PCI_LINES=$(grep -E '^hostpci[0-9]+:' "$VM_CONF" 2>/dev/null || true)
        if [[ -n "$PCI_LINES" ]]; then
            while IFS= read -r line; do
                [[ -z "$line" ]] && continue
                echo "  $line"
                addr="${line#*: }"; addr="${addr%%,*}"
                if command -v lspci >/dev/null 2>&1 && lspci -s "$addr" >/dev/null 2>&1; then
                    drv=$(lspci -nnk -s "$addr" 2>/dev/null | awk -F': ' '/Kernel driver in use:/{print $2; exit}' || true)
                    if [[ "$drv" == "vfio-pci" ]]; then
                        pass "hostpci 地址 $addr 当前由 vfio-pci 接管"
                    else
                        warn_item "hostpci 地址 $addr 当前驱动为 ${drv:-无},不是 vfio-pci"
                    fi
                else
                    warn_item "hostpci 地址 $addr 在宿主机上未找到"
                fi
                case "$line" in
                    *,x-vga=1*) echo "    x-vga=1(主显卡直通)" ;;
                esac
            done <<< "$PCI_LINES"
        else
            skip "未配置 hostpci(GPU 直通)"
        fi
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            vidpid=$(printf '%s' "$line" | sed -nE 's/.*host=([0-9a-fA-F]{4}:[0-9a-fA-F]{4}).*/\1/p')
            [[ -n "$vidpid" ]] || continue
            if command -v lsusb >/dev/null 2>&1 && lsusb -d "$vidpid" >/dev/null 2>&1; then
                pass "USB 设备 $vidpid 当前在线"
            else
                warn_item "USB 设备 $vidpid 当前未检测到(VM 启动时可能失败)"
            fi
        done < <(grep -E '^usb[0-9]+:' "$VM_CONF" 2>/dev/null || true)
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            dev=$(printf '%s' "$line" | sed -E 's/^[a-z0-9]+[0-9]*: ([^,]+).*/\1/')
            [[ "$dev" == /dev/* ]] || continue
            if [[ -e "$dev" ]]; then
                pass "直通盘路径存在: $dev"
            else
                fail "直通盘路径不存在: $dev(检查 by-id 是否变化)"
            fi
        done < <(grep -E '^(scsi|sata|ide|virtio)[0-9]+: /dev/' "$VM_CONF" 2>/dev/null || true)
    fi
else
    echo "--- 4. 目标 VM 配置 ---"
    skip "未指定 --vmid,跳过单 VM 配置检查"
fi

# ---- 5. 备份 -----------------------------------------------------------------
echo "--- 5. conf 备份 ---"
if [[ -d "$BACKUP_DIR" ]]; then
    COUNT=$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'vm-*.conf' 2>/dev/null | wc -l | tr -d ' ')
    if [[ "$COUNT" -gt 0 ]]; then
        pass "$BACKUP_DIR 下有 $COUNT 个 conf 备份"
        RECENT=$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'vm-*.conf' -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -n 3 || true)
        printf '%s\n' "$RECENT" | sed 's/^[^ ]* /    /'
    else
        skip "$BACKUP_DIR 存在但暂无 vm-*.conf 备份"
    fi
else
    skip "备份目录不存在: $BACKUP_DIR"
fi

# ---- 汇总 --------------------------------------------------------------------
echo "============================================================"
echo "体检结果: 失败 $FAILS 项, 警告 $WARNS 项"
if [[ $FAILS -gt 0 ]]; then
    echo "失败项:"
    printf '  - %s\n' "${FAILS_LIST[@]}"
fi
if [[ $WARNS -gt 0 ]]; then
    echo "警告项:"
    printf '  - %s\n' "${WARNS_LIST[@]}"
fi
echo "============================================================"
[[ $FAILS -eq 0 ]]
