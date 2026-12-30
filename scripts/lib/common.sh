#!/usr/bin/env bash
# =============================================================================
# scripts/lib/common.sh —— 公共函数库(被同目录 ../*.sh source)
#
# 说明:
#   - 不设置 set -euo pipefail(由调用脚本自行设置,避免 source 库改变调用方行为)
#   - 不产生任何副作用,仅定义函数与读取环境变量
#   - 可配置环境变量:
#       PVE_BACKUP_DIR      conf 备份目录(默认 /root/backup)
#       PVE_QEMU_CONF_DIR   VM conf 目录(默认 /etc/pve/qemu-server,测试用)
#       PVE_NODES_DIR       节点目录(默认 /etc/pve/nodes,测试用)
# =============================================================================

die()  { echo "[错误] $*" >&2; exit 1; }
log()  { echo "[步骤] $*"; }
info() { echo "[信息] $*"; }
warn() { echo "[警告] $*" >&2; }

is_positive_int() { [[ "$1" =~ ^[1-9][0-9]*$ ]]; }

# confirm "提示语" —— ASSUME_YES=1 时直接通过;否则需输入 Y/y
confirm() {
    [[ "${ASSUME_YES:-0}" -eq 1 ]] && return 0
    local ans
    read -r -p "$1 (输入 Y 继续,其他键退出): " ans || die "读取确认输入失败"
    [[ "$ans" == "Y" || "$ans" == "y" ]]
}

require_root() {
    [[ $EUID -eq 0 ]] || die "请以 root 运行"
}

# 读取 VM 上下文:校验 conf 存在并解析 VM_NAME,设置全局 CONF / VM_NAME。
load_vm_context() {
    local vmid="${1:-$VMID}"
    local conf_dir="${PVE_QEMU_CONF_DIR:-/etc/pve/qemu-server}"
    CONF="$conf_dir/$vmid.conf"
    [[ -e "$CONF" ]] || die "VMID $vmid 配置文件不存在"
    VM_NAME=$(sed -n 's/^name: //p' "$CONF" | head -n 1)
    [[ -n "$VM_NAME" ]] || die "无法从 $CONF 读取 VM 名称"
    info "VM: $vmid / $VM_NAME"
}

# 校验 EXPECT_NAME(若给出)与当前 VM_NAME 一致。
check_expected_name() {
    [[ -z "${EXPECT_NAME:-}" || "$EXPECT_NAME" == "$VM_NAME" ]] \
        || die "VM 名称不匹配: 实际 $VM_NAME,期望 $EXPECT_NAME"
}

# 直通配置要求 VM 已关机;dry-run 不检查(只读预检)。
require_vm_stopped() {
    local status
    status=$(qm status "$VMID" 2>/dev/null | awk '{print $2}' || true)
    if [[ "${DRY_RUN:-0}" -eq 0 && "$status" != "stopped" ]]; then
        die "VM 当前状态为 ${status:-未知},必须先关机(直通配置要求冷启动)"
    fi
}

# 备份 conf 并校验;设置全局 BACKUP,文件位于 $PVE_BACKUP_DIR(默认 /root/backup)。
# 用法: backup_conf <标签>   例: backup_conf usb
backup_conf() {
    local tag="${1:-conf}"
    local dir="${PVE_BACKUP_DIR:-/root/backup}"
    mkdir -p "$dir" || die "无法创建备份目录: $dir"
    BACKUP="$dir/vm-$VMID-$tag-$(date +%Y%m%d-%H%M%S)-$$.conf"
    cp -a "$CONF" "$BACKUP" || die "无法备份 conf"
    cmp -s "$CONF" "$BACKUP" || die "conf 备份校验失败: $BACKUP"
    info "conf 已备份:$BACKUP"
}

# 输出恢复提示并在失败时以非 0 退出。用法: rollback_fail
rollback_fail() {
    echo "恢复: cp -a $BACKUP $CONF" >&2
    exit 1
}

# 列出其他 VM 的 conf(去重、排除当前 CONF)。用 while read 循环读取。
other_vm_confs() {
    local dir="${PVE_QEMU_CONF_DIR:-/etc/pve/qemu-server}"
    local nodes="${PVE_NODES_DIR:-/etc/pve/nodes}"
    local other real cur
    local -A seen=()
    cur=$(readlink -f "$CONF" 2>/dev/null || echo "$CONF")
    for other in "$dir"/*.conf "$nodes"/*/qemu-server/*.conf; do
        [[ -e "$other" ]] || continue
        real=$(readlink -f "$other" 2>/dev/null || echo "$other")
        [[ "$real" == "$cur" ]] && continue
        [[ -n "${seen[$real]:-}" ]] && continue
        seen[$real]=1
        printf '%s\n' "$other"
    done
}
