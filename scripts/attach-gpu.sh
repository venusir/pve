#!/usr/bin/env bash
# =============================================================================
# attach-gpu.sh —— GPU 直通原语脚本(attach|detach)
#
# attach: 自动检测 vfio-pci 接管的显示设备 + 同总线音频;
#         同卡同槽(如 GPU 03:00.0 + 音频 03:00.1)合并为一条“全部功能”
#         hostpciN(写成 0000:03:00,pcie=1,x-vga=1,不带 .function)。
#         原因:分开两条会让 QEMU 把 GPU 与音频放到不同虚拟 PCI 总线,
#         Linux 客机的 HDA HDMI 驱动(match_bound_vga)要求两者同一 bus
#         才能绑定并拿到 ELD;否则 Bazzite 等客机 HDMI 无声,仅剩虚拟输出。
#         不同槽位的音频才单独写 hostpciN。
#         保留已有行里的 romfile= 等未知选项(除非 --replace-pci-options)
# detach: 按 PCI 地址移除直通行(设备缺失时可用 conf 中 x-vga=1 回退)
# 通用直通细节与排错见 PCIe直通.md
#
# 用法:
#   ./attach-gpu.sh --vmid 200 attach
#   ./attach-gpu.sh --vmid 200 --gpu <GPU 地址> --audio-addr <音频地址>
#   ./attach-gpu.sh --vmid 200 --audio-id <音频 PCI ID>   # 非 .1 布局时按 ID 搜索
#   ./attach-gpu.sh --vmid 200 --yes --expect-name bazzite
#   ./attach-gpu.sh --vmid 200 --no-xvga --replace-pci-options --dry-run
#   ./attach-gpu.sh --vmid 200 detach
#
# 退出码:0 成功/幂等;1 失败;2 取消
# =============================================================================
set -euo pipefail
export LC_ALL=C
umask 022

ORIG_ARGS=("$@")

VMID=""
ACTION="attach"
GPU_ADDR=""
AUDIO_ADDR=""
AUDIO_ID=""
XVGA=1
REPLACE_OPTS=0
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
        --vmid)       [[ $# -ge 2 ]] || die "--vmid 需要参数值"; VMID="$2"; shift 2 ;;
        --gpu)        [[ $# -ge 2 ]] || die "--gpu 需要参数值"; GPU_ADDR="$2"; shift 2 ;;
        --audio-addr) [[ $# -ge 2 ]] || die "--audio-addr 需要参数值"; AUDIO_ADDR="$2"; shift 2 ;;
        --audio-id)   [[ $# -ge 2 ]] || die "--audio-id 需要参数值"; AUDIO_ID="$2"; shift 2 ;;
        --no-xvga)    XVGA=0; shift ;;
        --replace-pci-options) REPLACE_OPTS=1; shift ;;
        --expect-name) [[ $# -ge 2 ]] || die "--expect-name 需要参数值"; EXPECT_NAME="$2"; shift 2 ;;
        --yes)        ASSUME_YES=1; shift ;;
        --dry-run)    DRY_RUN=1; shift ;;
        --debug)      DEBUG=1; shift ;;
        -h|--help)    usage ;;
        attach|detach) ACTION="$1"; shift ;;
        *) die "未知参数: $1" ;;
    esac
done

echo "[启动] $(date '+%F %T') | $(basename "$0") $ACTION | 参数: ${ORIG_ARGS[*]:-<无>} | VMID=${VMID:-<未指定>}"
if [[ $DEBUG -eq 1 ]]; then PS4='+[${LINENO}] '; set -x; fi
trap 'echo "[失败] 终止于第 $LINENO 行: $BASH_COMMAND(状态 $?)" >&2' ERR
trap 'rc=$?; echo "[退出] $(date "+%F %T") 状态 $rc"' EXIT

[[ -z "$VMID" || "$VMID" =~ ^[1-9][0-9]*$ ]] || die "--vmid 必须是正整数: $VMID"
[[ -z "$AUDIO_ID" || "$AUDIO_ID" =~ ^[0-9a-fA-F]{4}:[0-9a-fA-F]{4}$ ]] || die "--audio-id 格式应为 XXXX:XXXX: $AUDIO_ID"
[[ -z "$AUDIO_ID" ]] || AUDIO_ID=$(printf '%s' "$AUDIO_ID" | tr 'A-F' 'a-f')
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

# ---- PCI 工具函数 -----------------------------------------------------------
norm_bdf() {
    local b
    b=$(printf '%s' "$1" | tr 'A-F' 'a-f')
    if [[ "$b" =~ ^[0-9a-f]{2}:[0-9a-f]{2}(\.[0-9a-f])?$ ]]; then
        printf '0000:%s' "$b"
    else
        printf '%s' "$b"
    fi
}

is_slot_only() {
    [[ "$1" =~ ^([0-9a-f]{4}:)?[0-9a-f]{2}:[0-9a-f]{2}$ ]]
}

slot_of() {
    local n
    n=$(norm_bdf "$1")
    printf '%s' "${n%.*}"
}

# 判断配置里的地址条目是否命中目标功能:
# 不带 .function 的整卡条目覆盖该槽位的所有功能。
addr_matches() {
    local entry target
    entry=$(norm_bdf "$1")
    target=$(norm_bdf "$2")
    if is_slot_only "$entry"; then
        [[ "$(slot_of "$target")" == "$entry" ]]
    else
        [[ "$entry" == "$target" ]]
    fi
}

line_entry_norm() {
    local v="${1#*: }"
    v="${v%%,*}"
    norm_bdf "$v"
}

is_vfio() {
    lspci -nnk -s "$1" 2>/dev/null | grep -q 'Kernel driver in use: vfio-pci'
}

is_audio_class() {
    lspci -nn -s "$1" 2>/dev/null | grep -qE '\[0403\]|Audio device'
}

detect_gpus() {
    lspci -Dnnk 2>/dev/null | awk '
        function flush() {
            if (bdf != "" && classline ~ /\[(0300|0302|0380)\]/ && driver == "vfio-pci") print bdf
        }
        /^[0-9a-fA-F]{4}:/ { flush(); bdf=$1; classline=$0; driver=""; next }
        /Kernel driver in use:/ { driver=$NF }
        END { flush() }
    '
}

detect_audio_by_id() {
    lspci -Dnnk 2>/dev/null | awk -v id="$AUDIO_ID" '
        function flush() {
            if (bdf != "" && index(classline, "[" id "]") > 0 && driver == "vfio-pci") print bdf
        }
        /^[0-9a-fA-F]{4}:/ { flush(); bdf=$1; classline=$0; driver=""; next }
        /Kernel driver in use:/ { driver=$NF }
        END { flush() }
    '
}

resolve_gpu() {
    local -a found=()
    if [[ -n "$GPU_ADDR" ]]; then
        is_vfio "$GPU_ADDR" || die "显卡 $GPU_ADDR 未被 vfio-pci 接管,请先配置(见 PCIe直通.md §1.2)"
        return 0
    fi
    mapfile -t found < <(detect_gpus)
    if [[ ${#found[@]} -eq 0 ]]; then
        die "未自动检测到 vfio-pci 接管的显示设备:请先按 PCIe直通.md §1.2 绑定 vfio-pci,或用 --gpu 指定已绑定的地址(可先 lspci -nnk 查看当前驱动)"
    elif [[ ${#found[@]} -gt 1 ]]; then
        echo "[错误] 检测到多个 vfio-pci 显示设备,请用 --gpu 指定:" >&2
        printf '  - %s\n' "${found[@]}" >&2
        exit 1
    fi
    GPU_ADDR="${found[0]}"
}

resolve_audio() {
    local -a found=() candidate
    if [[ -n "$AUDIO_ADDR" ]]; then
        is_audio_class "$AUDIO_ADDR" || die "音频地址不是 Audio device: $AUDIO_ADDR"
        is_vfio "$AUDIO_ADDR" || die "音频 $AUDIO_ADDR 未被 vfio-pci 接管"
        return 0
    fi
    candidate="${GPU_ADDR%.*}.1"
    if [[ "$candidate" != "$GPU_ADDR" ]] && lspci -s "$candidate" >/dev/null 2>&1 && is_audio_class "$candidate"; then
        if is_vfio "$candidate"; then
            AUDIO_ADDR="$candidate"
            return 0
        fi
        die "音频 $candidate 未被 vfio-pci 接管(见 PCIe直通.md §1.2)"
    fi
    if [[ -n "$AUDIO_ID" ]]; then
        mapfile -t found < <(detect_audio_by_id)
        if [[ ${#found[@]} -eq 1 ]]; then
            AUDIO_ADDR="${found[0]}"
            return 0
        elif [[ ${#found[@]} -gt 1 ]]; then
            echo "[错误] 检测到多个音频设备($AUDIO_ID),请用 --audio-addr 指定:" >&2
            printf '  - %s\n' "${found[@]}" >&2
            exit 1
        fi
        warn "未按 --audio-id 检测到 vfio-pci 音频功能,只接入显卡(可用 --audio-addr 指定)"
    else
        warn "未检测到同总线 .1 音频;如需另一条音频请用 --audio-addr/--audio-id,只接入显卡"
    fi
    AUDIO_ADDR=""
}

find_pci_line() {
    local addr="$1" line val
    local want
    want=$(norm_bdf "$addr")
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        val=$(line_entry_norm "$line")
        addr_matches "$val" "$want" && { echo "$line"; return 0; }
    done < <(grep -E '^hostpci[0-9]+:' "$CONF" 2>/dev/null || true)
    return 1
}

pci_lines_matching() {
    local line val
    local gpu_norm audio_norm
    gpu_norm=$(norm_bdf "$GPU_ADDR")
    audio_norm=""
    [[ -n "$AUDIO_ADDR" ]] && audio_norm=$(norm_bdf "$AUDIO_ADDR")
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        val=$(line_entry_norm "$line")
        if addr_matches "$val" "$gpu_norm"; then
            echo "$line"
            continue
        fi
        if [[ -n "$audio_norm" ]] && addr_matches "$val" "$audio_norm"; then
            echo "$line"
        fi
    done < <(grep -E '^hostpci[0-9]+:' "$CONF" 2>/dev/null || true)
}

# 输出使用同一 PCI 槽位的所有 hostpci 行(含不带 .function 的整卡条目)
slot_lines_matching() {
    local slot="$1" line val
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        val=$(line_entry_norm "$line")
        [[ "$(slot_of "$val")" == "$slot" ]] && echo "$line"
    done < <(grep -E '^hostpci[0-9]+:' "$CONF" 2>/dev/null || true)
}

next_free_pci_key() {
    local idx="${1:-0}"
    while grep -qE "^hostpci${idx}:" "$CONF"; do idx=$((idx + 1)); done
    printf 'hostpci%s' "$idx"
}

check_other_vms() {
    local other line val target_norm audio_norm
    target_norm=$(norm_bdf "$GPU_ADDR")
    audio_norm=""
    [[ -n "$AUDIO_ADDR" ]] && audio_norm=$(norm_bdf "$AUDIO_ADDR")
    local -A seen=()
    for other in /etc/pve/qemu-server/*.conf /etc/pve/nodes/*/qemu-server/*.conf; do
        [[ ! -e "$other" || "$other" == "$CONF" ]] && continue
        local other_real
        other_real=$(readlink -f "$other" 2>/dev/null || echo "$other")
        [[ -n "${seen[$other_real]:-}" ]] && continue
        seen[$other_real]=1
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            val=$(line_entry_norm "$line")
            if addr_matches "$val" "$target_norm"; then
                die "显卡/音频已被其他 VM 使用: $other(先停用并移除其 hostpci)"
            fi
            if [[ -n "$audio_norm" ]] && addr_matches "$val" "$audio_norm"; then
                die "显卡/音频已被其他 VM 使用: $other(先停用并移除其 hostpci)"
            fi
        done < <(grep -E '^hostpci[0-9]+:' "$other" 2>/dev/null || true)
    done
}

preserve_pci_opts() {
    local value="$1" out="" p
    IFS=',' read -ra parts <<< "$value"
    for p in "${parts[@]}"; do
        case "$p" in
            pcie=*|x-vga=*) ;;
            *=*) out+="${out:+,}$p" ;;
        esac
    done
    echo "$out"
}

append_preserved_opts() {
    local current="$1" extra="$2" p
    [[ -z "$extra" ]] && { printf '%s' "$current"; return 0; }
    IFS=',' read -ra parts <<< "$extra"
    for p in "${parts[@]}"; do
        [[ -z "$p" ]] && continue
        case ",$current," in
            *",$p,"*) ;;
            *) current+="${current:+,}$p" ;;
        esac
    done
    printf '%s' "$current"
}

backup_conf() {
    mkdir -p /root/backup
    BACKUP="/root/backup/vm-$VMID-gpu-$(date +%Y%m%d-%H%M%S)-$$.conf"
    cp -a "$CONF" "$BACKUP" || die "无法备份 conf"
    cmp -s "$CONF" "$BACKUP" || die "conf 备份校验失败: $BACKUP"
    info "conf 已备份:$BACKUP"
}

# ---- attach -----------------------------------------------------------------
if [[ "$ACTION" == "attach" ]]; then
    resolve_gpu
    resolve_audio
    check_other_vms

    XVGA_OPT=""
    [[ $XVGA -eq 1 ]] && XVGA_OPT=",x-vga=1"
    GPU_NORM=$(norm_bdf "$GPU_ADDR")
    AUDIO_NORM=""
    [[ -n "$AUDIO_ADDR" ]] && AUDIO_NORM=$(norm_bdf "$AUDIO_ADDR")
    MERGE_ALL=0
    if [[ -n "$AUDIO_NORM" && "$(slot_of "$GPU_NORM")" == "$(slot_of "$AUDIO_NORM")" ]]; then
        MERGE_ALL=1
    fi

    GPU_PRESERVED=""
    AUDIO_PRESERVED=""
    GPU_KEY=""
    AUDIO_KEY=""
    DELETE_KEYS=()

    if [[ $MERGE_ALL -eq 1 ]]; then
        # 同卡同槽:写一条不带 .function 的整卡 hostpci,并清理旧的独立功能行
        SLOT=$(slot_of "$GPU_NORM")
        CARD_LINES=()
        mapfile -t CARD_LINES < <(slot_lines_matching "$SLOT")
        if [[ ${#CARD_LINES[@]} -gt 0 ]]; then
            GPU_KEY=${CARD_LINES[0]%%:*}
            info "整卡已在 $GPU_KEY,按本次参数更新"
        else
            GPU_KEY=$(next_free_pci_key 0)
        fi
        if [[ ${#CARD_LINES[@]} -gt 0 ]]; then
            for line in "${CARD_LINES[@]}"; do
                key=${line%%:*}
                [[ "$key" == "$GPU_KEY" ]] && continue
                DELETE_KEYS+=("$key")
            done
            if [[ $REPLACE_OPTS -eq 0 ]]; then
                for line in "${CARD_LINES[@]}"; do
                    p=$(preserve_pci_opts "${line#*: }")
                    GPU_PRESERVED=$(append_preserved_opts "$GPU_PRESERVED" "$p")
                done
            fi
        fi
        GPU_VALUE="${SLOT},pcie=1${XVGA_OPT}${GPU_PRESERVED:+,$GPU_PRESERVED}"
    else
        GPU_LINE=$(find_pci_line "$GPU_ADDR" || true)
        if [[ -n "$GPU_LINE" ]]; then
            GPU_KEY=${GPU_LINE%%:*}
            [[ $REPLACE_OPTS -eq 0 ]] && GPU_PRESERVED=$(preserve_pci_opts "${GPU_LINE#*: }")
            info "显卡已在 $GPU_KEY,按本次参数更新"
        else
            GPU_KEY=$(next_free_pci_key 0)
        fi
        GPU_VALUE="${GPU_ADDR},pcie=1${XVGA_OPT}${GPU_PRESERVED:+,$GPU_PRESERVED}"

        if [[ -n "$AUDIO_ADDR" ]]; then
            AUDIO_LINE=$(find_pci_line "$AUDIO_ADDR" || true)
            if [[ -n "$AUDIO_LINE" ]]; then
                AUDIO_KEY=${AUDIO_LINE%%:*}
                [[ $REPLACE_OPTS -eq 0 ]] && AUDIO_PRESERVED=$(preserve_pci_opts "${AUDIO_LINE#*: }")
                info "音频已在 $AUDIO_KEY,按本次参数更新"
            else
                AUDIO_KEY=$(next_free_pci_key $(( ${GPU_KEY#hostpci} + 1 )))
            fi
            AUDIO_VALUE="${AUDIO_ADDR},pcie=1${AUDIO_PRESERVED:+,$AUDIO_PRESERVED}"
        fi
    fi

    echo "将执行:"
    if [[ $MERGE_ALL -eq 1 ]]; then
        echo "  $GPU_KEY = $GPU_VALUE(整卡:GPU + 同卡音频,同一虚拟 PCI 总线)"
        if [[ ${#DELETE_KEYS[@]} -gt 0 ]]; then
            for key in "${DELETE_KEYS[@]}"; do
                echo "  -delete $key(合并进整卡)"
            done
        fi
    else
        echo "  $GPU_KEY = $GPU_VALUE"
        if [[ -n "$AUDIO_KEY" ]]; then
            echo "  $AUDIO_KEY = $AUDIO_VALUE(音频)"
        else
            echo "  (未检测到音频功能,跳过)"
        fi
    fi
    [[ $DRY_RUN -eq 1 ]] && { info "dry-run 结束。"; exit 0; }
    confirm "确认接入显卡?" || { echo "已取消。"; exit 2; }
    backup_conf
    if [[ $MERGE_ALL -eq 1 ]]; then
        QM_ARGS=(set "$VMID" "-$GPU_KEY" "$GPU_VALUE")
        for key in "${DELETE_KEYS[@]}"; do QM_ARGS+=(-delete "$key"); done
        qm "${QM_ARGS[@]}" || { echo "恢复: cp -a $BACKUP $CONF" >&2; exit 1; }
        log "显卡直通完成($GPU_KEY 整卡,清理旧行: ${DELETE_KEYS[*]:-无})。建议将显示置 none(attach-all 或 qm set -vga none)"
    elif [[ -n "$AUDIO_KEY" ]]; then
        qm set "$VMID" "-$GPU_KEY" "$GPU_VALUE" "-$AUDIO_KEY" "$AUDIO_VALUE" \
            || { echo "恢复: cp -a $BACKUP $CONF" >&2; exit 1; }
        log "显卡直通完成($GPU_KEY, $AUDIO_KEY)。建议将显示置 none(attach-all 或 qm set -vga none)"
    else
        qm set "$VMID" "-$GPU_KEY" "$GPU_VALUE" \
            || { echo "恢复: cp -a $BACKUP $CONF" >&2; exit 1; }
        log "显卡直通完成($GPU_KEY)。建议将显示置 none(attach-all 或 qm set -vga none)"
    fi
    exit 0
fi

# ---- detach -----------------------------------------------------------------
if [[ -z "$GPU_ADDR" ]]; then
    mapfile -t found < <(detect_gpus)
    if [[ ${#found[@]} -eq 1 ]]; then
        GPU_ADDR="${found[0]}"
    else
        FALLBACK=$(grep -E '^hostpci[0-9]+:.*x-vga=1' "$CONF" 2>/dev/null | head -n 1 || true)
        if [[ -n "$FALLBACK" ]]; then
            GPU_ADDR=${FALLBACK#*: }
            GPU_ADDR=${GPU_ADDR%%,*}
            warn "自动检测失败,使用 conf 中 x-vga=1 的地址: $GPU_ADDR"
        else
            die "detach 需要 --gpu 指定显卡地址(自动检测失败且 conf 无 x-vga 行)"
        fi
    fi
fi
if [[ -z "$AUDIO_ADDR" ]]; then
    candidate="${GPU_ADDR%.*}.1"
    if [[ "$candidate" != "$GPU_ADDR" ]] && find_pci_line "$candidate" >/dev/null 2>&1; then
        AUDIO_ADDR="$candidate"
    elif [[ -n "$AUDIO_ID" ]]; then
        mapfile -t found < <(detect_audio_by_id)
        [[ ${#found[@]} -eq 1 ]] && AUDIO_ADDR="${found[0]}"
    fi
fi

MATCHES=$(pci_lines_matching)
if [[ -z "$MATCHES" ]]; then
    info "conf 中未找到 $GPU_ADDR 的直通行,无需移除"
    exit 0
fi
echo "将移除:"
printf '  %s\n' "$MATCHES"
echo "  (仅移除引用,不触碰数据;随后 vga std)"
[[ $DRY_RUN -eq 1 ]] && { info "dry-run 结束。"; exit 0; }
confirm "确认移除显卡/音频直通?" || { echo "已取消。"; exit 2; }
backup_conf
while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    key=${line%%:*}
    qm set "$VMID" -delete "$key" || { echo "恢复: cp -a $BACKUP $CONF" >&2; exit 1; }
    log "已移除 $key"
done <<< "$MATCHES"
qm set "$VMID" -vga std || { echo "恢复: cp -a $BACKUP $CONF" >&2; exit 1; }
log "已回退:noVNC 应恢复画面(需冷启动生效)"
