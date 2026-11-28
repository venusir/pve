#!/usr/bin/env bash
# =============================================================================
# win10-11-deploy.sh —— PVE 一键创建 Windows 10/11/LTSC 虚拟机(RDP 专用)
#
# 适用:Proxmox VE 8.x/9.x
#
# 用途:
#   只需要远程桌面(RDP),不接物理显示器、不直通显卡/核显。
#   vga std 仅供安装阶段 noVNC 使用;RDP 画面由远程客户端渲染,
#   Windows 自带基本显示适配器即可,无需额外显卡驱动。
#
# 创建内容:
#   q35 + OVMF(UEFI)+ host CPU + VirtIO SCSI(IO Thread)+ VirtIO 网卡
#   + QEMU Agent + 双光驱(Windows ISO + virtio-win)
#   Windows 11: Secure Boot 预置密钥 + TPM 2.0
#   Windows 10: 默认不加 TPM/Secure Boot;--win11-ready 可补齐
#
# 安全承诺:
#   - VMID 已被占用时拒绝创建,绝不覆盖任何现有 VM
#   - 不执行任何删除/格式化操作(只清理本次复制产生的 .part 临时文件)
#   - 不自动启动 VM,不自动安装 Windows,不自动修改客机
#
# 用法:
#   ./win10-11-deploy.sh [参数]
#
# 参数(均有默认值;--iso 未给时自动检测):
#   --vmid N          虚拟机 ID(默认 200;被占用时自动顺延 200-300)
#   --name NAME       VM 名称(默认 win-rdp;别名 --vmname)
#   --memory MB       内存 MB(默认 8192)
#   --cores N         CPU 核数(默认 4)
#   --disk-size G     系统盘大小 GB(默认 128)
#   --iso FILE        Windows ISO(别名 --win-iso):宿主机路径,或 ISO 存储中的文件名(自动检测)
#   --virtio-iso FILE virtio-win ISO(自动检测,缺失时自动下载)
#   --ostype TYPE     auto|win10|win11(默认 auto,按文件名判断,不明确时报错)
#   --win11-ready     仅 Win10:额外加 TPM 2.0 + Secure Boot 预置密钥(便于以后升 Win11,可能触发设备加密)
#   --storage NAME    VM 磁盘/EFI/TPM 存储(自动检测 local-lvm 等)
#   --iso-store NAME  ISO 所在存储(自动检测 local)
#   --bridge NAME     网卡桥接(自动检测 vmbr0)
#   --dry-run         只打印参数与计划,不复制、不下载、不创建
#   --debug           开启 set -x 逐步执行跟踪
#   -h, --help        帮助
#
# 示例:
#   ./win10-11-deploy.sh --iso /root/iso/Win11_LTSC_2024.iso --dry-run
#   ./win10-11-deploy.sh --iso /root/iso/Win11_LTSC_2024.iso
#   ./win10-11-deploy.sh --iso Win10_22H2.iso --ostype win10 --name win10-rdp
# =============================================================================
set -euo pipefail

# ---- 可调默认值 -------------------------------------------------------------
VMID_DEFAULT=200
VMNAME="win-rdp"
MEMORY=8192
CORES=4
DISK_SIZE=128
OS_TYPE_INPUT="auto"
WIN11_READY=0

# ---- 参数状态 ---------------------------------------------------------------
ORIG_ARGS=("$@")
VMID=""
WIN_ISO_INPUT=""
VIRTIO_ISO_INPUT=""
STORAGE=""
ISO_STORE=""
BRIDGE=""
DRY_RUN=0
DEBUG=0
rc=0
PART_FILE=""

# ---- ISO 解析结果(Windows / virtio 各存一份) -------------------------------
WIN_ISO_SRC=""
WIN_ISO_NAME=""
WIN_ISO_ACTION=""
WIN_ISO_URL=""
WIN_ORIG_BASENAME=""
VIRTIO_ISO_SRC=""
VIRTIO_ISO_NAME=""
VIRTIO_ISO_ACTION=""
VIRTIO_ISO_URL=""
P_SRC=""
P_NAME=""
P_ACTION=""
P_URL=""
P_ORIG=""
OS_TYPE=""
OS_REASON=""

usage() {
    awk 'NR > 1 && /^set -euo pipefail$/{exit} NR > 1 {sub(/^# ?/, ""); print}' "$0"
    exit 0
}

die() { echo "[错误] $*" >&2; exit 1; }
log() { echo "[步骤] $*"; }

is_pos_int() { [[ "$1" =~ ^[1-9][0-9]*$ ]]; }

# ---- 参数解析 ---------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --vmid)         [[ $# -ge 2 ]] || die "--vmid 需要参数值"; VMID="$2"; shift 2 ;;
        --name|--vmname) [[ $# -ge 2 ]] || die "$1 需要参数值"; VMNAME="$2"; shift 2 ;;
        --memory)       [[ $# -ge 2 ]] || die "--memory 需要参数值"; MEMORY="$2"; shift 2 ;;
        --cores)        [[ $# -ge 2 ]] || die "--cores 需要参数值"; CORES="$2"; shift 2 ;;
        --disk-size)    [[ $# -ge 2 ]] || die "--disk-size 需要参数值"; DISK_SIZE="$2"; shift 2 ;;
        --iso|--win-iso) [[ $# -ge 2 ]] || die "$1 需要参数值"; WIN_ISO_INPUT="$2"; shift 2 ;;
        --virtio-iso)   [[ $# -ge 2 ]] || die "--virtio-iso 需要参数值"; VIRTIO_ISO_INPUT="$2"; shift 2 ;;
        --ostype)       [[ $# -ge 2 ]] || die "--ostype 需要参数值"; OS_TYPE_INPUT="$2"; shift 2 ;;
        --win11-ready)  WIN11_READY=1; shift ;;
        --storage)      [[ $# -ge 2 ]] || die "--storage 需要参数值"; STORAGE="$2"; shift 2 ;;
        --iso-store)    [[ $# -ge 2 ]] || die "--iso-store 需要参数值"; ISO_STORE="$2"; shift 2 ;;
        --bridge)       [[ $# -ge 2 ]] || die "--bridge 需要参数值"; BRIDGE="$2"; shift 2 ;;
        --dry-run)      DRY_RUN=1; shift ;;
        --debug)        DEBUG=1; shift ;;
        -h|--help)      usage ;;
        *) die "未知参数: $1(用 -h 查看帮助)" ;;
    esac
done

# ---- 基础参数校验(在访问宿主前完成) ---------------------------------------
[[ -z "$VMID" ]] || {
    is_pos_int "$VMID" || die "--vmid 必须是正整数: $VMID"
    (( VMID >= 100 )) || die "--vmid 不能小于 100: $VMID"
    (( VMID <= 999999999 )) || die "--vmid 过大: $VMID"
}
is_pos_int "$MEMORY" || die "--memory 必须是正整数: $MEMORY"
is_pos_int "$CORES" || die "--cores 必须是正整数: $CORES"
is_pos_int "$DISK_SIZE" || die "--disk-size 必须是正整数: $DISK_SIZE"
[[ "$VMNAME" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$ ]] || die "--name 只能包含字母、数字、点、下划线、短横线,且以字母或数字开头(最长 63 字符): $VMNAME"
case "$OS_TYPE_INPUT" in
    auto|win10|win11) ;;
    *) die "--ostype 只能是 auto、win10 或 win11: $OS_TYPE_INPUT" ;;
esac

# ---- 运行横幅与调试陷阱 -----------------------------------------------------
echo "[启动] $(date '+%F %T') | $(basename "$0") | 参数: ${ORIG_ARGS[*]:-} | 宿主机: $(hostname)"
echo "[启动] 干跑(不执行): $([ $DRY_RUN -eq 1 ] && echo 是 || echo 否) | 调试跟踪: $([ $DEBUG -eq 1 ] && echo 开 || echo 关)"

if [[ $DEBUG -eq 1 ]]; then
    PS4='+[${LINENO}] '
    set -x
fi
err_trap() {
    echo "[失败] 脚本终止于第 $1 行,命令: $2(退出状态 $3)" >&2
}
cleanup_part() {
    if [[ -n "${PART_FILE:-}" && -f "$PART_FILE" ]]; then
        rm -f -- "$PART_FILE" || true
    fi
}
trap 'err_trap "$LINENO" "$BASH_COMMAND" "$?"' ERR
trap 'rc=$?; cleanup_part; echo "[退出] $(date "+%F %T") $(basename "$0") 结束,状态 $rc"' EXIT

# ---- 宿主预检 ---------------------------------------------------------------
[[ $EUID -eq 0 ]] || die "请以 root 运行"
command -v qm >/dev/null || die "未找到 qm,确认这是在 PVE 宿主机上运行"
command -v pvesm >/dev/null || die "未找到 pvesm,确认这是在 PVE 宿主机上运行"

VM_LIST=$(qm list) || die "qm list 失败,无法读取现有虚拟机列表"

# VMID 自动选择/冲突检查(用 awk 精确匹配,不把用户输入当正则)
if [[ -z "$VMID" ]]; then
    VMID=$VMID_DEFAULT
    while awk -v id="$VMID" 'NR > 1 && $1 == id { found = 1 } END { exit !found }' <<< "$VM_LIST"; do
        VMID=$((VMID + 1))
        (( VMID <= 300 )) || die "200-300 区间无空闲 VMID"
    done
fi
if awk -v id="$VMID" 'NR > 1 && $1 == id { found = 1 } END { exit !found }' <<< "$VM_LIST"; then
    die "VMID $VMID 已被占用,拒绝覆盖(请换 --vmid)"
fi
if [[ -f "/etc/pve/lxc/$VMID.conf" ]]; then
    die "VMID $VMID 已被 LXC 容器占用,拒绝创建(请换 --vmid)"
fi
if awk -v n="$VMNAME" 'NR > 1 && $2 == n { found = 1 } END { exit !found }' <<< "$VM_LIST"; then
    die "已存在同名虚拟机 $VMNAME,请换 --name"
fi

# ---- 存储检测 ---------------------------------------------------------------
pick_store() {  # $1=存储类型;找到则输出名称返回 0,否则返回 1
    local name type _status _rest
    while read -r name type _status _rest; do
        if [[ "$type" == "$1" ]]; then
            echo "$name"
            return 0
        fi
    done < <(pvesm status --content images 2>/dev/null | tail -n +2)
    return 1
}

if [[ -n "$STORAGE" ]]; then
    pvesm status --content images 2>/dev/null | awk -v n="$STORAGE" 'NR > 1 && $1 == n { found = 1 } END { exit !found }' \
        || die "存储 $STORAGE 不存在或不支持 images,请用 --storage 指定"
else
    STORAGE=$(pick_store lvmthin || pick_store zfspool || pick_store dir || true)
    if [[ -z "$STORAGE" ]]; then
        STORAGE=$(pvesm status --content images 2>/dev/null | awk 'NR > 1 { print $1; exit }' || true)
    fi
fi
[[ -n "$STORAGE" ]] || die "未找到可用 VM 存储,请用 --storage 指定"

# ---- ISO 存储与目录 ---------------------------------------------------------
if [[ -n "$ISO_STORE" ]]; then
    pvesm status --content iso 2>/dev/null | awk -v n="$ISO_STORE" 'NR > 1 && $1 == n { found = 1 } END { exit !found }' \
        || die "ISO 存储 $ISO_STORE 不存在或不支持 iso,请用 --iso-store 指定"
else
    ISO_STORE=$(pvesm status --content iso 2>/dev/null | awk 'NR > 1 { print $1; exit }' || true)
    [[ -n "$ISO_STORE" ]] || die "未找到可用 ISO 存储,请用 --iso-store 指定"
fi

# storage.cfg 格式为 "dir: local",不是 "local:";按第二列匹配存储名。
ISO_PATH=$(awk -v want="$ISO_STORE" '
    /^[^[:space:]#]/ { inblock = ($2 == want); next }
    inblock && $1 == "path" { print $2; exit }
' /etc/pve/storage.cfg 2>/dev/null || true)
if [[ -z "$ISO_PATH" && "$ISO_STORE" == "local" && -d /var/lib/vz ]]; then
    ISO_PATH="/var/lib/vz"
fi
[[ -n "$ISO_PATH" ]] || die "无法确定存储 $ISO_STORE 的挂载路径(该存储可能不是目录类),请用 --iso-store 指定目录类 ISO 存储"
ISO_DIR="$ISO_PATH/template/iso"
echo "[信息] ISO 存储 $ISO_STORE → 目录 $ISO_DIR"

# ---- ISO 文件名清洗 ---------------------------------------------------------
sanitize_iso_name() {
    local base="$1" stem ext
    stem="${base%.*}"
    ext="${base##*.}"
    ext=$(printf '%s' "$ext" | tr '[:upper:]' '[:lower:]')
    stem=$(printf '%s' "$stem" | LC_ALL=C tr -c 'A-Za-z0-9._-' '_')
    stem=$(printf '%s' "$stem" | sed -E 's/_+/_/g; s/^[._-]+//; s/[._-]+$//')
    [[ -n "$stem" ]] || stem="windows_iso"
    stem="${stem:0:160}"
    printf '%s.%s\n' "$stem" "$ext"
}

# ---- ISO 解析:输入可以是宿主机路径、ISO 存储文件名,或自动检测 ------------
# mode: windows | virtio
prepare_iso() {
    local label="$1" input="$2" mode="$3" download_url="$4"
    local src="" orig="" src_dir_real="" iso_dir_real="" base="" size=""
    P_SRC=""; P_NAME=""; P_ACTION=""; P_URL=""; P_ORIG=""

    if [[ -n "$input" ]]; then
        if [[ "$input" == */* ]]; then
            [[ -e "$input" ]] || die "$label 文件不存在: $input"
            src=$(realpath -e -- "$input") || die "$label 路径无法解析: $input"
            [[ -f "$src" ]] || die "$label 不是普通文件: $src"
        else
            [[ -f "$ISO_DIR/$input" ]] || die "$label 不在 ISO 目录: $ISO_DIR/$input"
            src=$(realpath -e -- "$ISO_DIR/$input") || die "$label 路径无法解析: $ISO_DIR/$input"
        fi
    else
        case "$mode" in
            windows)
                local -a cands=()
                local f b
                while IFS= read -r f; do
                    b=$(basename -- "$f")
                    case "${b,,}" in
                        virtio-win*) continue ;;
                        *win*|*windows*|*ltsc*) cands+=("$f") ;;
                    esac
                done < <(find "$ISO_DIR" -maxdepth 1 -type f -iname '*.iso' 2>/dev/null | sort)
                if [[ ${#cands[@]} -eq 0 ]]; then
                    die "未在 $ISO_DIR 找到 Windows ISO。请用 --iso 指定宿主机路径或已上传的文件名"
                elif [[ ${#cands[@]} -gt 1 ]]; then
                    echo "[错误] 找到多个候选 Windows ISO,请用 --iso 明确指定:" >&2
                    printf '  - %s\n' "${cands[@]##*/}" >&2
                    exit 1
                fi
                src="${cands[0]}"
                ;;
            virtio)
                local newest
                newest=$(find "$ISO_DIR" -maxdepth 1 -type f -iname 'virtio-win*.iso' -printf '%T@\t%p\n' 2>/dev/null | sort -nr | head -n1 | cut -f2- || true)
                if [[ -n "$newest" ]]; then
                    src="$newest"
                    log "$label ISO 自动选择: $(basename -- "$src")"
                elif [[ -n "$download_url" ]]; then
                    P_NAME="virtio-win.iso"
                    P_ACTION="download"
                    P_URL="$download_url"
                    P_ORIG="$P_NAME"
                    return 0
                else
                    die "未找到 $label ISO,请用 --virtio-iso 指定"
                fi
                ;;
            *)
                die "内部错误: prepare_iso 未知模式 $mode"
                ;;
        esac
    fi

    [[ -f "$src" ]] || die "$label 不是普通文件: $src"
    orig=$(basename -- "$src")
    [[ "${orig,,}" == *.iso ]] || die "$label 不是 .iso 文件: $orig"
    size=$(stat -c %s -- "$src")
    (( size >= 1048576 )) || die "$label 文件过小(疑似无效): $src"

    iso_dir_real=$(realpath -e -- "$ISO_DIR" 2>/dev/null || realpath -m -- "$ISO_DIR")
    src_dir_real=$(realpath -e -- "$(dirname -- "$src")")

    if [[ "$src_dir_real" == "$iso_dir_real" ]]; then
        [[ "$orig" =~ ^[A-Za-z0-9._-]+$ ]] || die "$label 文件名含不安全字符: $orig(请重命名后重试)"
        P_SRC=""; P_NAME="$orig"; P_ACTION="use"; P_ORIG="$orig"
    else
        local safe dest dest_size
        safe=$(sanitize_iso_name "$orig")
        dest="$ISO_DIR/$safe"
        if [[ -e "$dest" ]]; then
            [[ -f "$dest" ]] || die "$label 目标已存在但不是普通文件: $dest"
            dest_size=$(stat -c %s -- "$dest")
            if [[ "$src" -ef "$dest" ]] || [[ "$size" == "$dest_size" ]]; then
                echo "[警告] $label 目标已存在且大小相同,按复用处理: $dest(如非同一镜像请先改名)"
                P_SRC=""; P_NAME="$safe"; P_ACTION="use"; P_ORIG="$orig"
            else
                die "$label 目标已存在且大小不同,拒绝覆盖: $dest(请改名或移动旧文件)"
            fi
        else
            P_SRC="$src"; P_NAME="$safe"; P_ACTION="copy"; P_ORIG="$orig"
        fi
    fi

    case "$P_ACTION" in
        copy) echo "[信息] $label ISO 待复制: $P_SRC → $dest" ;;
        use)  echo "[信息] $label ISO: $P_NAME" ;;
    esac
}

# ---- OS 类型识别 ------------------------------------------------------------
detect_os_type() {
    local name="$1" lower v10=0 v11=0 reason10="" reason11=""
    lower=$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')

    if [[ "$lower" == *win11* || "$lower" == *windows11* || "$lower" == *windows_11* || "$lower" == *win_11* || "$lower" == *w11* ]]; then
        v11=1; reason11="文件名含 Win11"
    fi
    if [[ "$lower" == *win10* || "$lower" == *windows10* || "$lower" == *windows_10* || "$lower" == *win_10* || "$lower" == *w10* ]]; then
        v10=1; reason10="文件名含 Win10"
    fi

    if [[ "$lower" == *ltsc* ]]; then
        if [[ "$lower" == *2024* ]]; then
            v11=1; reason11="LTSC 2024"
        elif [[ "$lower" == *2019* || "$lower" == *2021* ]]; then
            v10=1; reason10="LTSC 2019/2021"
        fi
        # 只有 "LTSC" 没有年份时先不判死,继续看后面的内部版本号
    fi

    # 五位内部版本号:10240-19045=Win10,22000-26999=Win11
    if [[ "$lower" =~ (^|[^0-9])([0-9]{5})([^0-9]|$) ]]; then
        local build="${BASH_REMATCH[2]}"
        if (( build >= 10240 && build <= 19045 )); then
            v10=1; reason10="内部版本号 $build"
        elif (( build >= 22000 && build <= 26999 )); then
            v11=1; reason11="内部版本号 $build"
        fi
    fi

    if [[ "$lower" == *23h2* || "$lower" == *24h2* || "$lower" == *25h2* ]]; then
        v11=1; reason11="${reason11:-版本代号 23H2/24H2/25H2}"
    elif [[ "$lower" == *1809* ]]; then
        v10=1; reason10="${reason10:-版本代号 1809}"
    fi

    if [[ "$OS_TYPE_INPUT" == "auto" ]]; then
        if (( v10 && v11 )); then
            die "文件名同时指向 Win10 和 Win11($reason10 / $reason11),请用 --ostype 明确指定"
        fi
        if (( v11 )); then
            OS_TYPE="win11"; OS_REASON="$reason11"
        elif (( v10 )); then
            OS_TYPE="win10"; OS_REASON="$reason10"
        else
            die "无法从文件名判断 Win10/Win11: $name
请显式指定:
  Windows 10/LTSC 2019/2021 → --ostype win10
  Windows 11/LTSC 2024      → --ostype win11"
        fi
    else
        OS_TYPE="$OS_TYPE_INPUT"
        OS_REASON="手动指定 --ostype $OS_TYPE"
        if (( v10 && v11 )); then
            echo "[警告] 文件名同时含 Win10/Win11 信号($reason10 / $reason11),按 --ostype $OS_TYPE 继续"
        elif [[ "$OS_TYPE" == "win10" && $v11 -eq 1 ]]; then
            echo "[警告] --ostype win10 与文件名信号($reason11)不一致,按手动指定继续"
        elif [[ "$OS_TYPE" == "win11" && $v10 -eq 1 ]]; then
            echo "[警告] --ostype win11 与文件名信号($reason10)不一致,按手动指定继续"
        fi
    fi
}

# ---- 资源下限校验 -----------------------------------------------------------
validate_resources() {
    if [[ "$OS_TYPE" == "win11" ]]; then
        (( MEMORY >= 4096 )) || die "Windows 11 内存至少 4096MB(当前 ${MEMORY}MB)"
        (( CORES >= 2 )) || die "Windows 11 至少需要 2 核(当前 ${CORES})"
        (( DISK_SIZE >= 64 )) || die "Windows 11 系统盘至少 64GB(当前 ${DISK_SIZE}GB)"
        if (( MEMORY < 8192 )); then echo "[警告] Windows 11 建议至少 8192MB 内存"; fi
        if (( CORES < 4 )); then echo "[警告] Windows 11 建议至少 4 核"; fi
        if (( DISK_SIZE < 128 )); then echo "[警告] Windows 11 建议系统盘至少 128GB"; fi
    else
        (( MEMORY >= 2048 )) || die "Windows 10 内存至少 2048MB(当前 ${MEMORY}MB)"
        (( CORES >= 1 )) || die "Windows 10 至少需要 1 核(当前 ${CORES})"
        (( DISK_SIZE >= 32 )) || die "Windows 10 系统盘至少 32GB(当前 ${DISK_SIZE}GB)"
        if (( MEMORY < 4096 )); then echo "[警告] Windows 10 建议至少 4096MB 内存"; fi
        if (( CORES < 2 )); then echo "[警告] Windows 10 建议至少 2 核"; fi
        if (( DISK_SIZE < 64 )); then echo "[警告] Windows 10 建议系统盘至少 64GB"; fi
    fi
}

# ---- 准备 Windows ISO 与 OS 类型 -------------------------------------------
prepare_iso "Windows" "$WIN_ISO_INPUT" windows ""
WIN_ISO_SRC="$P_SRC"; WIN_ISO_NAME="$P_NAME"; WIN_ISO_ACTION="$P_ACTION"; WIN_ISO_URL="$P_URL"; WIN_ORIG_BASENAME="$P_ORIG"
[[ -n "$WIN_ISO_NAME" ]] || die "Windows ISO 解析失败"

detect_os_type "$WIN_ORIG_BASENAME"
validate_resources
echo "[信息] 系统类型: $OS_TYPE($OS_REASON)"

# ---- 准备 virtio-win ISO ----------------------------------------------------
VIRTIO_STABLE_URL="https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso"
prepare_iso "virtio-win" "$VIRTIO_ISO_INPUT" virtio "$VIRTIO_STABLE_URL"
VIRTIO_ISO_SRC="$P_SRC"; VIRTIO_ISO_NAME="$P_NAME"; VIRTIO_ISO_ACTION="$P_ACTION"; VIRTIO_ISO_URL="$P_URL"
[[ -n "$VIRTIO_ISO_NAME" ]] || die "virtio-win ISO 解析失败"

# ---- 网桥检测 ---------------------------------------------------------------
if [[ -z "$BRIDGE" ]]; then
    BRIDGE=$(ip -o link show type bridge 2>/dev/null | awk -F': ' '{print $2}' | head -n 1 || true)
    if [[ -z "$BRIDGE" ]]; then
        BRIDGE="vmbr0"
    fi
fi
[[ "$BRIDGE" =~ ^[A-Za-z0-9_.-]+$ ]] || die "--bridge 名称不合法: $BRIDGE"
[[ -e "/sys/class/net/$BRIDGE/bridge" ]] || die "网桥 $BRIDGE 不存在或不是 Linux bridge"

# ---- 资源提示 ---------------------------------------------------------------
TOTAL_MEM_MB=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null || true)
if [[ -n "$TOTAL_MEM_MB" ]] && (( MEMORY > TOTAL_MEM_MB * 75 / 100 )); then
    echo "[警告] 分配内存 ${MEMORY}MB 超过宿主机物理内存 ${TOTAL_MEM_MB}MB 的 75%,如宿主还跑着其他 VM/LXC 请调低 --memory"
fi
HOST_CORES=$(nproc 2>/dev/null || echo 1)
if (( CORES > HOST_CORES )); then
    echo "[警告] 分配 ${CORES} 核超过宿主机逻辑核数 ${HOST_CORES},可能造成 CPU 争抢"
fi

# ---- 生成配置片段 -----------------------------------------------------------
DRIVER_DIR="w11"
if [[ "$OS_TYPE" == "win10" ]]; then
    DRIVER_DIR="w10"
fi

EFI_OPTS="efitype=4m"
TPM_ENABLE=0
if [[ "$OS_TYPE" == "win11" || $WIN11_READY -eq 1 ]]; then
    EFI_OPTS="efitype=4m,pre-enrolled-keys=1"
    TPM_ENABLE=1
fi
if [[ "$OS_TYPE" == "win11" && $WIN11_READY -eq 1 ]]; then
    echo "[信息] Windows 11 已默认包含 TPM/Secure Boot,--win11-ready 无额外作用"
fi

VM_DESC=$(printf '由 %s 创建于 %s\nRDP 专用 | ostype=%s | ISO=%s\n安装: 加载 virtio 驱动 vioscsi\\%s\\amd64;选专业版/企业版/LTSC\n完成后: 装 virtio-win-gt-x64.msi → 开 RDP → mstsc /v:<IP>' \
    "$(basename "$0")" "$(date +%F)" "$OS_TYPE" "$WIN_ISO_NAME" "$DRIVER_DIR")

# ---- 参数总览 ---------------------------------------------------------------
echo "============================================================"
echo "将创建 Windows 虚拟机(RDP 专用,无直通/无物理输出):"
echo "  VMID / 名称  : $VMID / $VMNAME"
echo "  系统类型     : $OS_TYPE($OS_REASON)"
echo "  内存 / 核心  : ${MEMORY}MB / ${CORES} 核(CPU type=host)"
echo "  系统盘       : ${STORAGE}:${DISK_SIZE}G(VirtIO SCSI + IO Thread)"
if (( TPM_ENABLE )); then
    echo "  EFI / TPM    : OVMF 4M + Secure Boot 预置密钥 + TPM 2.0"
else
    echo "  EFI / TPM    : OVMF 4M(无 Secure Boot/TPM;Win10 可用 --win11-ready 补齐)"
fi
if [[ "$WIN_ISO_ACTION" == "copy" ]]; then
    echo "  Windows ISO  : 复制 $WIN_ISO_SRC → $ISO_DIR/$WIN_ISO_NAME"
else
    echo "  Windows ISO  : $ISO_STORE:iso/$WIN_ISO_NAME"
fi
if [[ "$VIRTIO_ISO_ACTION" == "download" ]]; then
    echo "  virtio ISO   : 下载 $VIRTIO_ISO_URL → $ISO_DIR/$VIRTIO_ISO_NAME"
elif [[ "$VIRTIO_ISO_ACTION" == "copy" ]]; then
    echo "  virtio ISO   : 复制 $VIRTIO_ISO_SRC → $ISO_DIR/$VIRTIO_ISO_NAME"
else
    echo "  virtio ISO   : $ISO_STORE:iso/$VIRTIO_ISO_NAME"
fi
echo "  网卡 / 显示  : virtio @ $BRIDGE / vga std(仅安装阶段 noVNC)"
echo "  RDP          : 装完系统后手动启用,详见脚本末尾下一步"
echo "============================================================"
echo "[提示] RDP 主机功能仅专业版/企业版/LTSC;家庭版没有 RDP 服务端。"
case "${WIN_ORIG_BASENAME,,}" in
    *home*|*家庭*) echo "[警告] 文件名疑似家庭版,安装时请务必选择专业版/企业版/LTSC" ;;
esac

# ---- 干跑:只打印计划,不产生任何文件 ---------------------------------------
if [[ $DRY_RUN -eq 1 ]]; then
    echo
    echo "[信息] dry-run:以上为将执行的配置,未创建/复制/下载任何内容。"
    if [[ ! -d "$ISO_DIR" ]]; then
        echo "[干跑] 将创建目录: $ISO_DIR"
    fi
    if [[ "$WIN_ISO_ACTION" == "copy" ]]; then
        echo "[干跑] 将复制 Windows ISO: $WIN_ISO_SRC → $ISO_DIR/$WIN_ISO_NAME"
    fi
    if [[ "$VIRTIO_ISO_ACTION" == "copy" ]]; then
        echo "[干跑] 将复制 virtio ISO: $VIRTIO_ISO_SRC → $ISO_DIR/$VIRTIO_ISO_NAME"
    elif [[ "$VIRTIO_ISO_ACTION" == "download" ]]; then
        echo "[干跑] 将下载 virtio ISO: $VIRTIO_ISO_URL → $ISO_DIR/$VIRTIO_ISO_NAME"
    fi
    exit 0
fi

read -r -p "确认创建?输入 Y 继续,其他键退出: " ans || die "读取确认输入失败"
[[ "$ans" == "Y" || "$ans" == "y" ]] || { echo "已取消。"; exit 0; }

# ---- 落地 ISO 文件 ----------------------------------------------------------
mkdir -p "$ISO_DIR" || die "无法创建 ISO 目录: $ISO_DIR"

stage_copy() {
    local label="$1" src="$2" name="$3"
    local dest="$ISO_DIR/$name"
    local size need_kb free_kb copied
    size=$(stat -c %s -- "$src")
    need_kb=$(( (size + 1023) / 1024 ))
    need_kb=$(( need_kb + need_kb / 20 + 102400 ))
    free_kb=$(df -Pk -- "$ISO_PATH" | awk 'NR == 2 { print $4 }')
    [[ -n "$free_kb" ]] || die "无法读取 $ISO_PATH 的剩余空间"
    (( free_kb >= need_kb )) || die "ISO 存储空间不足:需要约 $((need_kb / 1024))MB,剩余 $((free_kb / 1024))MB"
    PART_FILE="$ISO_DIR/.${name}.part.$$"
    log "复制 $label: $src → $dest(约 $((size / 1024 / 1024))MB,可能需要几分钟)"
    cp --reflink=auto --sparse=always --preserve=mode,timestamps -- "$src" "$PART_FILE" || die "$label 复制失败"
    copied=$(stat -c %s -- "$PART_FILE")
    [[ "$copied" == "$size" ]] || die "$label 复制后大小不一致: $copied != $size"
    mv -n -- "$PART_FILE" "$dest" || die "$label 移动到目标失败"
    if [[ -f "$PART_FILE" ]]; then
        die "$label 目标已存在,未覆盖: $dest"
    fi
    PART_FILE=""
    [[ -f "$dest" ]] || die "$label 目标文件不存在: $dest"
    log "$label 已就位: $dest"
}

stage_download() {
    local label="$1" url="$2" name="$3"
    local dest="$ISO_DIR/$name"
    local free_kb size
    command -v curl >/dev/null || die "未找到 curl,无法下载 $label"
    free_kb=$(df -Pk -- "$ISO_PATH" | awk 'NR == 2 { print $4 }')
    [[ -n "$free_kb" ]] || die "无法读取 $ISO_PATH 的剩余空间"
    (( free_kb >= 1048576 )) || die "下载 $label 至少需要 1GB 空间,当前剩余 $((free_kb / 1024))MB"
    PART_FILE="$ISO_DIR/.${name}.part.$$"
    log "下载 $label: $url"
    curl -fL --retry 3 --connect-timeout 15 -o "$PART_FILE" "$url" || die "$label 下载失败"
    size=$(stat -c %s -- "$PART_FILE")
    (( size >= 1048576 )) || die "$label 下载文件过小: $size"
    mv -n -- "$PART_FILE" "$dest" || die "$label 移动到目标失败"
    if [[ -f "$PART_FILE" ]]; then
        die "$label 目标已存在,未覆盖: $dest"
    fi
    PART_FILE=""
    log "$label 已就位: $dest"
}

if [[ "$WIN_ISO_ACTION" == "copy" ]]; then
    stage_copy "Windows ISO" "$WIN_ISO_SRC" "$WIN_ISO_NAME"
fi
if [[ "$VIRTIO_ISO_ACTION" == "copy" ]]; then
    stage_copy "virtio-win ISO" "$VIRTIO_ISO_SRC" "$VIRTIO_ISO_NAME"
elif [[ "$VIRTIO_ISO_ACTION" == "download" ]]; then
    stage_download "virtio-win ISO" "$VIRTIO_ISO_URL" "$VIRTIO_ISO_NAME"
fi

# ---- 创建 VM ----------------------------------------------------------------
qm_args=(
    "$VMID"
    --name "$VMNAME"
    --description "$VM_DESC"
    --memory "$MEMORY"
    --cores "$CORES"
    --sockets 1
    --cpu host
    --machine q35
    --bios ovmf
    --efidisk0 "$STORAGE:1,$EFI_OPTS"
    --ostype "$OS_TYPE"
    --scsihw virtio-scsi-single
    --scsi0 "$STORAGE:$DISK_SIZE,iothread=1"
    --net0 "virtio,bridge=$BRIDGE"
    --vga std
    --ide2 "$ISO_STORE:iso/$WIN_ISO_NAME,media=cdrom"
    --ide0 "$ISO_STORE:iso/$VIRTIO_ISO_NAME,media=cdrom"
    --boot 'order=ide2;scsi0'
    --agent enabled=1
)
if (( TPM_ENABLE )); then
    qm_args+=(--tpmstate0 "$STORAGE:1,version=v2.0")
fi

log "qm create $VMID ..."
qm create "${qm_args[@]}"

log "创建完成,验证配置:"
qm config "$VMID" | grep -E '^(name|bios|machine|efidisk0|tpmstate0|ostype|scsihw|scsi0|net0|vga|ide0|ide2|boot|agent)'

# ---- 下一步 -----------------------------------------------------------------
echo
log "下一步(RDP 专用安装流程):"
echo "  1. 启动 VM: qm start $VMID"
echo "     Web UI → 控制台(noVNC)→ 安装 Windows"
echo "  2. 安装版本选择: 专业版/企业版/LTSC(家庭版没有 RDP 服务端)"
echo "     磁盘不可见 → 加载驱动程序 → virtio-win 光驱 → vioscsi\\$DRIVER_DIR\\amd64"
echo "     Win10/LTSC 2021 用 vioscsi\\w10\\amd64;旧版 ISO 用 viostor\\... "
echo "     Win11 OOBE 卡联网: Shift+F10 → OOBE\\BYPASSNRO"
echo "  3. 进桌面后运行 virtio-win 光驱根目录 virtio-win-gt-x64.msi(网卡/QEMU Agent)→ 重启"
echo "     验证: sc query QEMU-GA(缺失时从光驱 qemu-ga\\ 目录补装)"
echo "  4. 管理员 CMD 开 RDP:"
echo '     reg add "HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server" /v fDenyTSConnections /t REG_DWORD /d 0 /f'
echo '     netsh advfirewall firewall set rule group="远程桌面" new enable=Yes'
echo "     (英文系统把规则组写成 \"Remote Desktop\")"
echo "  5. 取 IP: qm guest cmd $VMID network-get-interfaces(或客机 ipconfig)"
echo "  6. 远程连接: mstsc /v:<IP>(需要控制台会话时才加 /admin)"
echo "  7. 关机后宿主收尾:"
echo "     qm set $VMID -delete ide2"
echo "     qm set $VMID -boot order=scsi0"
echo "     (ide0 可保留用于驱动维护;需要开机自启: qm set $VMID -onboot 1)"
echo
echo "说明: 本脚本未挂任何 hostpci/直通设备;vga std 仅用于安装阶段 noVNC,"
echo "      RDP 不需要显卡直通或额外显卡驱动。"
