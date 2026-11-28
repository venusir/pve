#!/usr/bin/env bash
# =============================================================================
# bazzite-deploy.sh —— PVE 一键创建 Bazzite Deck 虚拟机(建机阶段)
#
# 适用:Proxmox VE 8.x/9.x 宿主机;配合 Bazzite虚拟机部署/Bazzite部署指南.md
#
# 创建(Linux 客机,无 TPM/Secure Boot 需求):
#   q35 + OVMF(UEFI,不预置 Secure Boot 密钥)+ host CPU + VirtIO SCSI
#   + VirtIO 网卡 + Bazzite ISO 光驱 + ostype l26 + QEMU agent
# 注:直通设备不在此脚本;装完系统后用同目录 attach-all.sh 接入
#
# 安全承诺:
#   - VMID/LXC 被占用或同名 VM 已存在时拒绝创建,绝不覆盖
#   - 不执行任何删除/格式化操作,不自动启动 VM,不自动删除已创建的 VM
#   - --dry-run 不创建目录、不写 VM
#   - 多 ISO 时交互选择;非 TTY/dry-run 必须 --iso;绝不自动选最新
#
# 退出码:0 成功/干跑/用户取消;1 失败;4 VM 已创建但创建后校验失败
#
# 用法:
#   ./bazzite-deploy.sh [参数]
#   --vmid N          虚拟机 ID(默认 100;被占用自动顺延 100-300)
#   --name NAME       VM 名称(默认 bazzite)
#   --memory MB       内存 MB(默认 16384,最低 4096)
#   --cores N         CPU 核数(默认 4)
#   --disk-size G     系统盘大小 GB(默认 128,最低 64)
#   --iso FILE        Bazzite ISO 文件名,或活动 ISO 存储 template/iso 下的绝对路径
#   --storage NAME    VM 磁盘存储(自动检测活动 lvmthin/zfspool/btrfs/dir)
#   --iso-store NAME  ISO 所在存储(自动搜索所有活动 ISO 存储)
#   --bridge NAME     网卡桥接(优先 vmbr0;多 bridge 时必须指定)
#   --list-isos       只列出活动 ISO 存储中的 Bazzite 候选(TSV)并退出
#   --dry-run         只打印配置,不创建
#   --debug           开启 set -x 跟踪
#   -h, --help        帮助
#
# 示例:
#   ./bazzite-deploy.sh --list-isos
#   ./bazzite-deploy.sh --dry-run
#   ./bazzite-deploy.sh --vmid 101 --memory 12288 --cores 6
#   ./bazzite-deploy.sh --iso bazzite-deck-stable-live-amd64.iso
# =============================================================================
set -euo pipefail
export LC_ALL=C
umask 022

ORIG_ARGS=("$@")

VMNAME="bazzite"
MEMORY=16384
CORES=4
DISK_SIZE=128

VMID=""
ISO_FILE=""
ISO_GIVEN=0
STORAGE=""
ISO_STORE=""
BRIDGE=""
LIST_ISOS=0
DRY_RUN=0
DEBUG=0
rc=0

STORE_NAMES=()
STORE_TYPES=()
STORE_PATHS=()
STORE_ISODIRS=()
CAND_PATHS=()
CAND_NAMES=()
CAND_SIZES=()
CAND_MTIMES=()
CAND_STORES=()
CAND_ISODIRS=()
SIDECAR_STATUS="<未检查>"

usage() {
    awk 'NR > 1 && /^set -euo pipefail$/{exit} NR > 1 {sub(/^# ?/, ""); print}' "$0"
    exit 0
}

die() { echo "[错误] $*" >&2; exit 1; }
log() { echo "[步骤] $*"; }
info() { echo "[信息] $*"; }
warn() { echo "[警告] $*" >&2; }

is_positive_int() { [[ "$1" =~ ^[1-9][0-9]*$ ]]; }
hash_file() { sha256sum "$1" | awk '{print $1}'; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --vmid)      [[ $# -ge 2 ]] || die "--vmid 需要参数值"; VMID="$2"; shift 2 ;;
        --name)      [[ $# -ge 2 ]] || die "--name 需要参数值"; VMNAME="$2"; shift 2 ;;
        --memory)    [[ $# -ge 2 ]] || die "--memory 需要参数值"; MEMORY="$2"; shift 2 ;;
        --cores)     [[ $# -ge 2 ]] || die "--cores 需要参数值"; CORES="$2"; shift 2 ;;
        --disk-size) [[ $# -ge 2 ]] || die "--disk-size 需要参数值"; DISK_SIZE="$2"; shift 2 ;;
        --iso)       [[ $# -ge 2 ]] || die "--iso 需要参数值"; ISO_FILE="$2"; ISO_GIVEN=1; shift 2 ;;
        --storage)   [[ $# -ge 2 ]] || die "--storage 需要参数值"; STORAGE="$2"; shift 2 ;;
        --iso-store) [[ $# -ge 2 ]] || die "--iso-store 需要参数值"; ISO_STORE="$2"; shift 2 ;;
        --bridge)    [[ $# -ge 2 ]] || die "--bridge 需要参数值"; BRIDGE="$2"; shift 2 ;;
        --list-isos) LIST_ISOS=1; shift ;;
        --dry-run)   DRY_RUN=1; shift ;;
        --debug)     DEBUG=1; shift ;;
        -h|--help)   usage ;;
        *) die "未知参数: $1(用 -h 查看帮助)" ;;
    esac
done

if [[ $LIST_ISOS -eq 1 ]]; then
    echo "[启动] $(date '+%F %T') | $(basename "$0") | 参数: ${ORIG_ARGS[*]:-<无>} | 宿主机: $(hostname)" >&2
    echo "[启动] 列表模式(stdout 仅输出 TSV)" >&2
else
    echo "[启动] $(date '+%F %T') | $(basename "$0") | 参数: ${ORIG_ARGS[*]:-<无>} | 宿主机: $(hostname)"
    echo "[启动] 干跑(不执行): $([ $DRY_RUN -eq 1 ] && echo 是 || echo 否) | 调试跟踪: $([ $DEBUG -eq 1 ] && echo 开 || echo 关)"
fi

if [[ $DEBUG -eq 1 ]]; then
    PS4='+[${LINENO}] '
    set -x
fi
err_trap() {
    echo "[失败] 脚本终止于第 $1 行,命令: $2(退出状态 $3)" >&2
}
trap 'err_trap "$LINENO" "$BASH_COMMAND" "$?"' ERR
trap 'rc=$?; echo "[退出] $(date "+%F %T") $(basename "$0") 结束,状态 $rc" >&2' EXIT

# ---- 参数校验(尽量先于宿主访问)--------------------------------------------
[[ -n "$VMNAME" ]] || die "--name 不能为空"
[[ "$VMNAME" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$ ]] || die "VM 名称不合法: $VMNAME(仅字母/数字/._-,且以字母或数字开头)"
if [[ -n "$VMID" ]]; then
    is_positive_int "$VMID" || die "--vmid 必须是正整数(不允许前导零): $VMID"
    [[ "$VMID" -ge 100 && "$VMID" -le 999999999 ]] || die "--vmid 必须在 100-999999999 之间: $VMID"
fi
is_positive_int "$MEMORY" || die "--memory 必须是正整数: $MEMORY"
[[ "$MEMORY" -ge 4096 && "$MEMORY" -le 1048576 ]] || die "--memory 必须在 4096-1048576 MB 之间"
is_positive_int "$CORES" || die "--cores 必须是正整数: $CORES"
[[ "$CORES" -ge 1 && "$CORES" -le 1024 ]] || die "--cores 必须在 1-1024 之间"
is_positive_int "$DISK_SIZE" || die "--disk-size 必须是正整数: $DISK_SIZE"
[[ "$DISK_SIZE" -ge 64 && "$DISK_SIZE" -le 1048576 ]] || die "--disk-size 必须在 64-1048576 GB 之间"
[[ "$ISO_FILE" != */* || "$ISO_FILE" == /* ]] || die "--iso 含 / 时必须是绝对路径: $ISO_FILE"
[[ $ISO_GIVEN -eq 0 || -n "$ISO_FILE" ]] || die "--iso 不能为空"

# ---- 宿主预检 ---------------------------------------------------------------
[[ $EUID -eq 0 ]] || die "请以 root 运行"
command -v qm >/dev/null || die "未找到 qm,确认这是在 PVE 宿主机上运行"
command -v pvesm >/dev/null || die "未找到 pvesm,确认这是在 PVE 宿主机上运行"

if [[ $LIST_ISOS -eq 0 ]]; then
    if command -v flock >/dev/null 2>&1; then
        exec 8>"/var/lock/bazzite-deploy.lock" || die "无法打开部署锁"
        flock -n 8 || die "另一个 bazzite-deploy.sh 正在运行(锁: /var/lock/bazzite-deploy.lock)"
    else
        warn "缺少 flock,跳过并发建机锁"
    fi
fi

# ---- 存储解析工具 -----------------------------------------------------------
resolve_store_path() {
    local store="$1" p=""
    if command -v pvesm >/dev/null 2>&1; then
        if command -v timeout >/dev/null 2>&1; then
            p=$(timeout 10 pvesm path "$store:iso/__bazzite_probe__.iso" 2>/dev/null || true)
        else
            p=$(pvesm path "$store:iso/__bazzite_probe__.iso" 2>/dev/null || true)
        fi
        if [[ "$p" == */template/iso/* ]]; then
            # pvesm path 返回 <store>/template/iso/<probe>;截掉 /template/iso/ 得到存储根
            echo "${p%%/template/iso/*}"
            return 0
        fi
    fi
    p=$(awk -v s="$store" '
        $1 ~ /^[a-z0-9]+:$/ {
            if (found) exit
            if ($2 == s) found = 1
            next
        }
        found && $1 == "path" { print $2; exit }
    ' /etc/pve/storage.cfg 2>/dev/null || true)
    if [[ -z "$p" && -d "/mnt/pve/$store" ]]; then p="/mnt/pve/$store"; fi
    if [[ -z "$p" && "$store" == "local" && -d /var/lib/vz ]]; then p="/var/lib/vz"; fi
    echo "$p"
}

pvesm_active_rows() {
    local content="$1" rows
    rows=$(pvesm status --content "$content" --enabled 1 2>/dev/null || true)
    [[ -n "$rows" ]] || rows=$(pvesm status --content "$content" 2>/dev/null || true)
    printf '%s\n' "$rows" | awk 'NR > 1 && $3 == "active" {print $1"\t"$2}'
}

enumerate_iso_stores() {
    local rows name type path
    STORE_NAMES=(); STORE_TYPES=(); STORE_PATHS=(); STORE_ISODIRS=()
    rows=$(pvesm_active_rows iso | sort)
    if [[ -n "$ISO_STORE" ]]; then
        if ! printf '%s\n' "$rows" | awk -F'\t' -v s="$ISO_STORE" '$1==s{found=1} END{exit !found}'; then
            echo "[错误] 指定的 ISO 存储不是活动状态: $ISO_STORE" >&2
            printf '%s\n' "$rows" | awk -F'\t' '{print "  - "$1" ("$2")"}' >&2
            exit 1
        fi
        rows=$(printf '%s\n' "$rows" | awk -F'\t' -v s="$ISO_STORE" '$1==s')
    fi
    while IFS=$'\t' read -r name type; do
        [[ -z "$name" ]] && continue
        path=$(resolve_store_path "$name")
        if [[ -z "$path" ]]; then warn "无法解析存储 $name 的路径,跳过"; continue; fi
        case "$type" in
            nfs|cifs|glusterfs|cephfs)
                if command -v timeout >/dev/null 2>&1; then
                    timeout 5 mountpoint -q "$path" || { warn "存储 $name($type)未挂载($path),跳过"; continue; }
                else
                    mountpoint -q "$path" || { warn "存储 $name($type)未挂载($path),跳过"; continue; }
                fi
                ;;
        esac
        STORE_NAMES+=("$name"); STORE_TYPES+=("$type"); STORE_PATHS+=("$path"); STORE_ISODIRS+=("$path/template/iso")
    done <<< "$rows"
}

collect_candidates() {
    local i f real key size mtime
    CAND_PATHS=(); CAND_NAMES=(); CAND_SIZES=(); CAND_MTIMES=(); CAND_STORES=(); CAND_ISODIRS=()
    declare -A seen_key=() seen_real=()
    for i in "${!STORE_ISODIRS[@]}"; do
        local dir="${STORE_ISODIRS[$i]}"
        [[ -d "$dir" ]] || continue
        while IFS= read -r -d '' f; do
            [[ -L "$f" ]] && continue
            [[ -f "$f" ]] || continue
            local base
            base=$(basename "$f")
            [[ "$base" =~ ^[A-Za-z0-9._+-]+\.iso$ ]] || { warn "跳过文件名不安全的 ISO: $f"; continue; }
            real=$(readlink -f "$f" 2>/dev/null || echo "$f")
            key=$(stat -c '%d:%i' "$f" 2>/dev/null || echo "$f")
            [[ -n "${seen_key[$key]:-}" || -n "${seen_real[$real]:-}" ]] && continue
            seen_key[$key]=1; seen_real[$real]=1
            size=$(stat -c '%s' "$f" 2>/dev/null || echo 0)
            mtime=$(stat -c '%Y' "$f" 2>/dev/null || echo 0)
            CAND_PATHS+=("$f"); CAND_NAMES+=("$base"); CAND_SIZES+=("$size")
            CAND_MTIMES+=("$mtime"); CAND_STORES+=("${STORE_NAMES[$i]}"); CAND_ISODIRS+=("$dir")
        done < <(find -H "$dir" -maxdepth 1 -type f -iname '*azzite*.iso' -print0 2>/dev/null | sort -z || true)
    done
}

print_candidates_tsv() {
    local i
    for i in "${!CAND_NAMES[@]}"; do
        printf '%s\t%s\t%s\t%s\t%s\n' "$i" "${CAND_PATHS[$i]}" "${CAND_SIZES[$i]}" "${CAND_MTIMES[$i]}" "${CAND_STORES[$i]}"
    done
}

print_candidates_human() {
    local i name mark
    for i in "${!CAND_NAMES[@]}"; do
        name="${CAND_NAMES[$i]}"
        mark=""
        [[ "${name,,}" == *deck* ]] && mark=" [推荐]"
        printf '  [%d] %s (%s MiB, %s, 存储 %s)%s\n' "$i" "$name" \
            "$((CAND_SIZES[$i] / 1024 / 1024))" \
            "$(date -d "@${CAND_MTIMES[$i]}" '+%F %T' 2>/dev/null || echo '?')" \
            "${CAND_STORES[$i]}" "$mark"
    done
}

iso_search_dirs_text() {
    local i
    for i in "${!STORE_ISODIRS[@]}"; do echo "  - ${STORE_NAMES[$i]}: ${STORE_ISODIRS[$i]}"; done
}

select_iso() {
    local i real dir sel sel_num matches=()
    if [[ $ISO_GIVEN -eq 1 ]]; then
        [[ -n "$ISO_FILE" ]] || die "--iso 不能为空"
        if [[ "$ISO_FILE" == /* ]]; then
            [[ -L "$ISO_FILE" ]] && die "拒绝 --iso 符号链接: $ISO_FILE"
            [[ -f "$ISO_FILE" ]] || die "ISO 不存在: $ISO_FILE"
            real=$(realpath -e -- "$ISO_FILE" 2>/dev/null || echo "$ISO_FILE")
            dir=$(dirname "$real")
            ISO_FILE=$(basename "$real")
            [[ "$ISO_FILE" =~ ^[A-Za-z0-9._+-]+\.iso$ ]] || die "ISO 文件名包含不安全字符: $ISO_FILE"
            local mapped=0
            for i in "${!STORE_ISODIRS[@]}"; do
                if [[ "$(readlink -f "${STORE_ISODIRS[$i]}" 2>/dev/null || echo "${STORE_ISODIRS[$i]}")" == "$dir" ]]; then
                    [[ -n "$ISO_STORE" && "${STORE_NAMES[$i]}" != "$ISO_STORE" ]] && die "--iso 路径属于存储 ${STORE_NAMES[$i]},与 --iso-store $ISO_STORE 不一致"
                    ISO_STORE="${STORE_NAMES[$i]}"; ISO_DIR="${STORE_ISODIRS[$i]}"; mapped=1; break
                fi
            done
            [[ $mapped -eq 1 ]] || die "--iso 必须是活动 ISO 存储 template/iso 的直接子文件: $ISO_FILE"
        else
            [[ "$ISO_FILE" =~ ^[A-Za-z0-9._+-]+\.iso$ ]] || die "--iso 文件名包含不安全字符或不是 .iso: $ISO_FILE"
            collect_candidates
            for i in "${!CAND_NAMES[@]}"; do
                [[ "${CAND_NAMES[$i]}" == "$ISO_FILE" ]] && matches+=("$i")
            done
            if [[ ${#matches[@]} -eq 1 ]]; then
                i="${matches[0]}"
                ISO_STORE="${CAND_STORES[$i]}"; ISO_DIR="${CAND_ISODIRS[$i]}"
            elif [[ ${#matches[@]} -gt 1 ]]; then
                echo "[错误] 多个存储都有 $ISO_FILE,请用 --iso-store 指定:" >&2
                for i in "${matches[@]}"; do echo "  - ${CAND_STORES[$i]}" >&2; done
                exit 1
            else
                echo "[错误] 未找到 $ISO_FILE;已搜索:" >&2
                iso_search_dirs_text >&2
                exit 1
            fi
        fi
        [[ "${ISO_FILE,,}" == *azzite* ]] || warn "ISO 文件名不含 azzite,请确认是 Bazzite 镜像: $ISO_FILE"
        return 0
    fi

    collect_candidates
    if [[ ${#CAND_NAMES[@]} -eq 0 ]]; then
        echo "[错误] 未找到 Bazzite ISO;已搜索:" >&2
        iso_search_dirs_text >&2
        die "请先运行 bazzite-download.sh,或把 ISO 放入活动 ISO 存储的 template/iso"
    fi
    if [[ ${#CAND_NAMES[@]} -eq 1 ]]; then
        ISO_FILE="${CAND_NAMES[0]}"; ISO_STORE="${CAND_STORES[0]}"; ISO_DIR="${CAND_ISODIRS[0]}"
        info "唯一候选: $ISO_FILE(存储 $ISO_STORE)"
        return 0
    fi
    print_candidates_human
    if [[ $DRY_RUN -eq 1 || ! -t 0 ]]; then
        die "存在多个 Bazzite ISO;请用 --iso 指定,或先运行 --list-isos 查看"
    fi
    read -r -p "输入编号(其他键取消): " sel || die "读取选择输入失败"
    [[ "$sel" =~ ^[0-9]+$ ]] || { echo "已取消。"; exit 0; }
    sel_num=$((10#$sel))
    if (( sel_num < 0 || sel_num >= ${#CAND_NAMES[@]} )); then
        echo "已取消。"; exit 0
    fi
    ISO_FILE="${CAND_NAMES[$sel_num]}"; ISO_STORE="${CAND_STORES[$sel_num]}"; ISO_DIR="${CAND_ISODIRS[$sel_num]}"
    info "已选择: $ISO_FILE(存储 $ISO_STORE)"
}

iso_size_check() {
    local f="$1" size
    size=$(stat -c '%s' "$f" 2>/dev/null || echo 0)
    [[ "$size" -ge 1073741824 ]] || die "ISO 小于 1GiB,可能不完整: $f($size 字节)"
    [[ "$size" -ge 9126805504 ]] || warn "ISO 小于 8.5GiB,可能不完整: $f(当前 $((size / 1024 / 1024)) MiB)"
}

iso_magic_check() {
    local f="$1" type
    if ! command -v blkid >/dev/null 2>&1; then warn "缺少 blkid,跳过 ISO 魔数检查"; return 0; fi
    type=$(blkid -p -o value -s TYPE "$f" 2>/dev/null || true)
    case "$type" in
        iso9660|udf) ;;
        "") warn "无法识别 ISO9660/UDF 魔数,继续(请确认文件完整): $f" ;;
        *) die "不是 ISO9660/UDF 镜像(检测为 $type): $f" ;;
    esac
}

iso_sidecar_check() {
    local side="$ISO_PATH.sha256" expected actual
    SIDECAR_STATUS="<无 sidecar,未做完整校验>"
    if [[ ! -f "$side" ]]; then
        warn "未找到 $side;手动上传的 ISO 请先运行 bazzite-download.sh --verify-only"
        return 0
    fi
    [[ -L "$side" ]] && { warn "sidecar 是符号链接,忽略: $side"; return 0; }
    expected=$(grep -oiE '[0-9a-f]{64}' "$side" | head -n 1 || true)
    if [[ -z "$expected" ]]; then warn "sidecar 格式异常,忽略: $side"; return 0; fi
    if [[ $DRY_RUN -eq 1 ]]; then
        SIDECAR_STATUS="<存在,真实运行会校验>"
        info "dry-run:sidecar 存在,真实运行会做完整 SHA256 校验"
        return 0
    fi
    log "按 sidecar 校验 SHA256(约需数十秒)..."
    actual=$(hash_file "$ISO_PATH")
    if [[ "$actual" != "$expected" ]]; then
        die "sidecar SHA256 不匹配(实际 $actual,预期 $expected): $side;文件可能被改动/不完整"
    fi
    SIDECAR_STATUS="<sidecar 校验通过>"
    info "sidecar 校验通过"
}

# ---- ISO 存储枚举(列表模式在此退出,不检查 VMID/VM 存储)--------------------
enumerate_iso_stores
if [[ $LIST_ISOS -eq 1 ]]; then
    collect_candidates
    if [[ ${#CAND_NAMES[@]} -eq 0 ]]; then
        {
            echo "[信息] 活动 ISO 存储中没有 Bazzite 候选"
            iso_search_dirs_text
        } >&2
        exit 0
    fi
    print_candidates_tsv
    exit 0
fi

# ---- VMID / 名称 ------------------------------------------------------------
vm_conf_exists() {
    local id="$1" c
    for c in "/etc/pve/qemu-server/$id.conf" "/etc/pve/lxc/$id.conf" \
             /etc/pve/nodes/*/qemu-server/"$id".conf /etc/pve/nodes/*/lxc/"$id".conf; do
        [[ -e "$c" ]] && return 0
    done
    return 1
}

name_used() {
    local c
    while IFS= read -r c; do
        [[ -z "$c" ]] && continue
        if awk -v n="$VMNAME" '$1=="name:" && $2==n {found=1; exit} END{exit !found}' "$c" 2>/dev/null; then
            return 0
        fi
    done < <(find /etc/pve -path '*/qemu-server/*.conf' -type f 2>/dev/null || true)
    return 1
}

if [[ -z "$VMID" ]]; then
    VMID=100
    while vm_conf_exists "$VMID"; do
        VMID=$((VMID + 1))
        [[ $VMID -le 300 ]] || die "100-300 区间无空闲 VMID,请用 --vmid 指定"
    done
else
    vm_conf_exists "$VMID" && die "VMID $VMID 已被 VM/LXC 占用,拒绝覆盖(请换 --vmid)"
fi
name_used && die "已存在同名虚拟机 $VMNAME,请换 --name"

# ---- VM 存储 ---------------------------------------------------------------
pick_store() {
    local type="$1"
    pvesm_active_rows images | awk -F'\t' -v t="$type" '$2==t {print $1; exit}'
}
if [[ -z "$STORAGE" ]]; then
    STORAGE=$(pick_store lvmthin || true)
    [[ -n "$STORAGE" ]] || STORAGE=$(pick_store zfspool || true)
    [[ -n "$STORAGE" ]] || STORAGE=$(pick_store btrfs || true)
    [[ -n "$STORAGE" ]] || STORAGE=$(pick_store dir || true)
    [[ -n "$STORAGE" ]] || STORAGE=$(pvesm_active_rows images | awk -F'\t' 'NR==1{print $1; exit}')
else
    pvesm_active_rows images | awk -F'\t' -v s="$STORAGE" '$1==s{found=1} END{exit !found}' \
        || die "存储 $STORAGE 不存在、未启用或不支持 images 内容"
fi
[[ -n "$STORAGE" ]] || die "未找到可用 VM 存储,请用 --storage 指定"

# ---- ISO 选择 ---------------------------------------------------------------
select_iso
[[ "${ISO_FILE,,}" == *deck* ]] || warn "当前选择的 ISO 文件名不含 deck;请确认是 Bazzite Deck 游戏版: $ISO_FILE"
ISO_PATH="$ISO_DIR/$ISO_FILE"
[[ -f "$ISO_PATH" ]] || die "ISO 不存在: $ISO_PATH"
iso_size_check "$ISO_PATH"
iso_magic_check "$ISO_PATH"
iso_sidecar_check

# ---- 桥接 -------------------------------------------------------------------
if [[ -z "$BRIDGE" ]]; then
    if [[ -d /sys/class/net/vmbr0/bridge ]]; then
        BRIDGE="vmbr0"
    else
        BRIDGES=()
        for d in /sys/class/net/*/bridge; do
            [[ -d "$d" ]] || continue
            BRIDGES+=("$(basename "$(dirname "$d")")")
        done
        if [[ ${#BRIDGES[@]} -eq 1 ]]; then
            BRIDGE="${BRIDGES[0]}"
        elif [[ ${#BRIDGES[@]} -gt 1 ]]; then
            die "存在多个网桥(${BRIDGES[*]}),请用 --bridge 指定"
        else
            die "未找到网桥,请用 --bridge 指定"
        fi
    fi
fi
[[ -d "/sys/class/net/$BRIDGE/bridge" ]] || die "网桥 $BRIDGE 不存在或不是 bridge(用 --bridge 指定)"
[[ "$(cat "/sys/class/net/$BRIDGE/operstate" 2>/dev/null || echo unknown)" == "up" ]] \
    || warn "网桥 $BRIDGE 的 operstate 不是 up,VM 可能无法联网"
if ! ip -o link show master "$BRIDGE" 2>/dev/null | grep -q .; then
    warn "网桥 $BRIDGE 当前没有成员端口,VM 可能无法联网"
fi

# ---- 资源提示 ---------------------------------------------------------------
TOTAL_MEM_MB=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null || true)
if [[ "$TOTAL_MEM_MB" =~ ^[0-9]+$ && "$TOTAL_MEM_MB" -gt 0 ]]; then
    [[ "$MEMORY" -le "$TOTAL_MEM_MB" ]] || die "分配内存 ${MEMORY}MB 超过宿主机物理内存 ${TOTAL_MEM_MB}MB,请调低 --memory"
    if [[ $MEMORY -gt $((TOTAL_MEM_MB * 75 / 100)) ]]; then
        warn "分配内存 ${MEMORY}MB 超过宿主机物理内存 ${TOTAL_MEM_MB}MB 的 75%,请确认余量"
    fi
else
    warn "无法读取宿主机物理内存,跳过内存上限检查"
fi
HOST_CORES=$(nproc 2>/dev/null || echo "")
if [[ "$HOST_CORES" =~ ^[0-9]+$ && "$HOST_CORES" -gt 0 && "$CORES" -gt "$HOST_CORES" ]]; then
    warn "分配 ${CORES} 核超过宿主机逻辑核 ${HOST_CORES},可能影响宿主"
fi

# VM 存储可用空间(pvesm status: $3 状态,$6 Available,单位 KiB)
ROW=$(pvesm status --content images --storage "$STORAGE" 2>/dev/null || true)
ST_STATUS=$(printf '%s\n' "$ROW" | awk -v s="$STORAGE" '$1==s {print $3; exit}')
AVAIL_KB=$(printf '%s\n' "$ROW" | awk -v s="$STORAGE" '$1==s {print $6; exit}')
[[ "$ST_STATUS" == "active" ]] || die "存储 $STORAGE 不是 active 状态(当前: ${ST_STATUS:-未知})"
NEED_KB=$(( (DISK_SIZE + 2) * 1024 * 1024 ))
if [[ "$AVAIL_KB" =~ ^[0-9]+$ ]]; then
    [[ "$AVAIL_KB" -ge "$NEED_KB" ]] || die "存储 $STORAGE 可用 $((AVAIL_KB / 1024 / 1024))GiB,不足 $((DISK_SIZE + 2))GiB"
else
    warn "无法读取存储 $STORAGE 可用空间(Available=$AVAIL_KB),跳过空间检查"
fi

# ---- 计划 -------------------------------------------------------------------
echo "============================================================"
echo "将创建 Bazzite 虚拟机:"
echo "  VMID/名称    : $VMID / $VMNAME"
echo "  内存/核心    : ${MEMORY}MB / ${CORES} 核(CPU type=host)"
echo "  系统盘       : ${STORAGE}:${DISK_SIZE}G(VirtIO SCSI + IO Thread)"
echo "  EFI          : ${STORAGE}(OVMF 4M,不预置 Secure Boot 密钥)"
echo "  Bazzite ISO  : $ISO_STORE:iso/$ISO_FILE"
echo "  ISO 路径     : $ISO_PATH"
echo "  ISO 校验     : $SIDECAR_STATUS"
echo "  网卡         : virtio @ $BRIDGE"
echo "  机型/系统    : q35 / ostype l26 / QEMU agent"
echo "  说明         : 未挂直通设备;装完系统后按指南用 attach-all.sh 接入"
echo "============================================================"

[[ $DRY_RUN -eq 1 ]] && { info "dry-run:以上为将执行的配置,未创建任何内容;VMID 为当前时点选择。"; exit 0; }

read -r -p "确认创建?输入 Y 继续,其他键退出: " ans || die "读取确认输入失败"
[[ "$ans" == "Y" || "$ans" == "y" ]] || { echo "已取消。"; exit 0; }

mkdir -p "$ISO_DIR" || die "无法创建 ISO 目录: $ISO_DIR"

# ---- 创建 VM ----------------------------------------------------------------
DESC="Bazzite Deck 游戏虚拟机 | 由 bazzite-deploy.sh 于 $(date '+%F') 创建 | 安装后: qm set $VMID -delete ide2; qm set $VMID -boot order=scsi0 | 直通: scripts/attach-all.sh --vmid $VMID"
CONF="/etc/pve/qemu-server/$VMID.conf"
log "qm create $VMID ..."
if qm create "$VMID" \
    --name "$VMNAME" \
    --description "$DESC" \
    --memory "$MEMORY" \
    --cores "$CORES" \
    --sockets 1 \
    --cpu host \
    --machine q35 \
    --bios ovmf \
    --efidisk0 "$STORAGE:1,efitype=4m" \
    --ostype l26 \
    --agent enabled=1 \
    --scsihw virtio-scsi-single \
    --scsi0 "$STORAGE:$DISK_SIZE,iothread=1" \
    --net0 virtio,bridge="$BRIDGE" \
    --vga std \
    --ide2 "$ISO_STORE:iso/$ISO_FILE,media=cdrom" \
    --boot 'order=ide2;scsi0'; then
    :
else
    rc=$?
    echo "[错误] qm create 失败(状态 $rc)" >&2
    if [[ -e "$CONF" ]]; then
        echo "       检测到部分配置: $CONF" >&2
        echo "       请检查: qm config $VMID;确认无用后手动: qm destroy $VMID" >&2
    fi
    exit "$rc"
fi

# ---- 创建后校验 -------------------------------------------------------------
if ! CONFIG=$(qm config "$VMID" 2>/dev/null); then
    echo "[错误] VM 已创建,但 qm config 读取失败;未自动删除" >&2
    echo "       请检查: qm config $VMID;必要时 qm destroy $VMID" >&2
    exit 4
fi
get_cfg() { printf '%s\n' "$CONFIG" | sed -n "s/^$1: //p" | head -n 1; }
PROBLEMS=()
assert_eq() {
    local key="$1" want="$2" got
    got=$(get_cfg "$key")
    [[ "$got" == "$want" ]] || PROBLEMS+=("$key=$got,期望 $want")
}
assert_prefix() {
    local key="$1" prefix="$2" got
    got=$(get_cfg "$key")
    [[ "$got" == "$prefix"* ]] || PROBLEMS+=("$key=$got,期望前缀 $prefix")
}
assert_contains() {
    local key="$1" needle="$2" got
    got=$(get_cfg "$key")
    [[ "$got" == *"$needle"* ]] || PROBLEMS+=("$key=$got,缺少 $needle")
}
assert_eq name "$VMNAME"
assert_eq memory "$MEMORY"
assert_eq cores "$CORES"
assert_eq machine q35
assert_eq bios ovmf
assert_eq ostype l26
assert_eq scsihw virtio-scsi-single
assert_prefix scsi0 "$STORAGE:"
assert_prefix efidisk0 "$STORAGE:"
assert_prefix ide2 "$ISO_STORE:iso/$ISO_FILE"
assert_contains scsi0 "iothread=1"
assert_contains net0 "virtio"
assert_contains net0 "bridge=$BRIDGE"
assert_contains boot "ide2"
assert_contains boot "scsi0"
[[ -n "$(get_cfg agent)" ]] || PROBLEMS+=("agent 缺失")
if [[ ${#PROBLEMS[@]} -gt 0 ]]; then
    echo "[错误] VM $VMID 已创建,但创建后校验不通过;未自动删除:" >&2
    printf '  - %s\n' "${PROBLEMS[@]}" >&2
    echo "  核对: qm config $VMID" >&2
    echo "  修正: qm set $VMID ...;如确认无用: qm destroy $VMID" >&2
    exit 4
fi

log "创建完成,验证配置:"
printf '%s\n' "$CONFIG" | grep -E '^(name|bios|machine|ostype|agent|efidisk0|scsihw|scsi0|net0|ide2|boot|vga|memory|cores)' || true

echo
log "下一步:"
echo "  1. Web UI 打开该 VM 的 noVNC 控制台 → 启动 → 安装 Bazzite(按指南第 6 节)"
echo "  2. 安装完成关机后摘除 ISO: qm set $VMID -delete ide2 && qm set $VMID -boot order=scsi0"
echo "  3. 启用 sshd 后,关机并运行 attach-all.sh 接入直通设备"
echo "     (bash $(dirname "$0")/attach-all.sh --vmid $VMID --dry-run,详见指南第 8 节)"
