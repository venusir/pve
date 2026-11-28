#!/usr/bin/env bash
# =============================================================================
# bazzite-download.sh —— PVE 宿主机下载并校验 Bazzite Deck ISO
#
# 适用:Proxmox VE 8.x/9.x 宿主机;普通下载需 root,verify-only --file 可非 root
#
# 功能:
#   1. 从 download.bazzite.gg 下载 Bazzite Deck stable live amd64 ISO
#   2. 实时拉取官方 SHA256 校验文件并按文件名绑定校验
#   3. SHA 是唯一接受标准;支持 .part 断点续传、--force 重新下载
#   4. 成功后写 <iso>.sha256 sidecar;--verify-only 可校验手动 scp 的文件
#   5. 自动定位活动 ISO 存储;多存储/停用存储有明确处理
#
# 安全承诺:
#   - 目标已存在且 SHA 通过时跳过下载(除非 --force)
#   - 校验失败只重命名/保留本次 .part,不碰旧 ISO
#   - --force 替换旧 ISO 时,旧文件保留到新文件 SHA 通过
#   - 不修改任何 VM 配置;不删除其他 ISO
#
# 退出码:0 成功/干跑/用户取消;1 失败;4 未使用
#
# 用法:
#   ./bazzite-download.sh --dry-run
#   ./bazzite-download.sh
#   ./bazzite-download.sh --iso-store local
#   ./bazzite-download.sh --dest /var/lib/vz/template/iso
#   ./bazzite-download.sh --force                 # 总是重新下载
#   ./bazzite-download.sh --checksum-file ./sha256.txt
#   ./bazzite-download.sh --verify-only --file ./bazzite-deck-stable-live-amd64.iso
# =============================================================================
set -euo pipefail
export LC_ALL=C
umask 022

ORIG_ARGS=("$@")

URL="https://download.bazzite.gg/bazzite-deck-stable-live-amd64.iso"
CHECKSUM_URL=""
CHECKSUM_FILE=""
ISO_STORE=""
DEST=""
VERIFY_FILE=""
VERIFY_ONLY=0
FORCE=0
ASSUME_YES=0
DRY_RUN=0
DEBUG=0
rc=0

CHECKSUM_SOURCE=""
EXPECTED_SHA=""
EXPECTED_SIZE=""
SIZE_KNOWN=0
ISO_FILE=""
ISO_DIR=""
STORE_NAMES=()
STORE_TYPES=()
STORE_PATHS=()
STORE_ISODIRS=()

usage() {
    awk 'NR > 1 && /^set -euo pipefail$/{exit} NR > 1 {sub(/^# ?/, ""); print}' "$0"
    exit 0
}

die() { echo "[错误] $*" >&2; exit 1; }
log() { echo "[步骤] $*"; }
info() { echo "[信息] $*"; }
warn() { echo "[警告] $*"; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --url)          [[ $# -ge 2 ]] || die "--url 需要参数值"; URL="$2"; shift 2 ;;
        --checksum-url) [[ $# -ge 2 ]] || die "--checksum-url 需要参数值"; CHECKSUM_URL="$2"; shift 2 ;;
        --checksum-file) [[ $# -ge 2 ]] || die "--checksum-file 需要参数值"; CHECKSUM_FILE="$2"; shift 2 ;;
        --iso-store)    [[ $# -ge 2 ]] || die "--iso-store 需要参数值"; ISO_STORE="$2"; shift 2 ;;
        --dest)         [[ $# -ge 2 ]] || die "--dest 需要参数值"; DEST="$2"; shift 2 ;;
        --verify-only)  VERIFY_ONLY=1; shift ;;
        --file)         [[ $# -ge 2 ]] || die "--file 需要参数值"; VERIFY_FILE="$2"; shift 2 ;;
        --force)        FORCE=1; shift ;;
        --yes)          ASSUME_YES=1; shift ;;
        --dry-run)      DRY_RUN=1; shift ;;
        --debug)        DEBUG=1; shift ;;
        -h|--help)      usage ;;
        *) die "未知参数: $1(用 -h 查看帮助)" ;;
    esac
done

echo "[启动] $(date '+%F %T') | $(basename "$0") | 参数: ${ORIG_ARGS[*]:-<无>} | 宿主机: $(hostname)"
echo "[启动] 模式: $([ $VERIFY_ONLY -eq 1 ] && echo verify-only || echo download) | 干跑: $([ $DRY_RUN -eq 1 ] && echo 是 || echo 否) | 调试跟踪: $([ $DEBUG -eq 1 ] && echo 开 || echo 关)"

if [[ $DEBUG -eq 1 ]]; then
    PS4='+[${LINENO}] '
    set -x
fi
err_trap() {
    echo "[失败] 脚本终止于第 $1 行,命令: $2(退出状态 $3)" >&2
}
trap 'err_trap "$LINENO" "$BASH_COMMAND" "$?"' ERR
trap 'rc=$?; echo "[退出] $(date "+%F %T") $(basename "$0") 结束,状态 $rc"' EXIT
trap 'echo "[中断] 下载已中断;.part 已保留,重跑可续传(或 --force 重下)" >&2; exit 130' INT TERM

# ---- 参数校验 ---------------------------------------------------------------
[[ -n "$URL" ]] || die "--url 不能为空"
[[ -z "$CHECKSUM_URL" || -z "$CHECKSUM_FILE" ]] || die "--checksum-url 与 --checksum-file 只能二选一"
[[ -z "$ISO_STORE" || -z "$DEST" ]] || die "--iso-store 与 --dest 只能二选一"
[[ -z "$DEST" || "$DEST" == /* ]] || die "--dest 必须是绝对路径"
[[ $VERIFY_ONLY -eq 1 || -z "$VERIFY_FILE" ]] || die "--file 只能与 --verify-only 一起使用"
[[ $VERIFY_ONLY -eq 0 || $FORCE -eq 0 ]] || die "--verify-only 与 --force 不能同时使用"
[[ -z "$VERIFY_FILE" || -e "$VERIFY_FILE" ]] || die "--file 不存在: $VERIFY_FILE"

for cmd in curl sha256sum awk; do
    command -v "$cmd" >/dev/null 2>&1 || die "缺少命令: $cmd"
done
[[ $VERIFY_ONLY -eq 1 && -n "$VERIFY_FILE" ]] || command -v df >/dev/null 2>&1 || die "缺少命令: df"

URL_PATH="${URL%%\?*}"
URL_PATH="${URL_PATH%%\#*}"
ISO_FILE=$(basename "$URL_PATH")
[[ "$ISO_FILE" == *.iso ]] || die "URL 后缀不是 .iso: $URL"
[[ "$ISO_FILE" =~ ^[A-Za-z0-9._+-]+\.iso$ ]] || die "URL 文件名包含不安全字符: $ISO_FILE"
[[ -n "$CHECKSUM_URL" ]] || CHECKSUM_URL="${URL_PATH}-CHECKSUM"
[[ "$URL" == https://* ]] || warn "URL 不是 HTTPS: $URL"

# ---- 工具函数 ---------------------------------------------------------------
hash_file() { sha256sum "$1" | awk '{print $1}'; }

is_sha256() { [[ "$1" =~ ^[0-9a-f]{64}$ ]]; }

normalize_sha() { printf '%s' "$1" | tr 'A-F' 'a-f'; }

curl_hint() {
    case "$1" in
        6)  echo "DNS 解析失败" ;;
        7)  echo "连接失败" ;;
        18) echo "传输提前结束" ;;
        22) echo "HTTP 错误(403/404/416 等)" ;;
        23) echo "写入失败(磁盘满/只读/root squash)" ;;
        28) echo "超时或速度过低" ;;
        33) echo "服务器不支持断点续传" ;;
        36) echo "断点续传失败" ;;
        56) echo "接收数据失败" ;;
        60) echo "TLS 证书校验失败" ;;
        *)  echo "curl 错误" ;;
    esac
}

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
    if [[ -z "$p" && -d "/mnt/pve/$store" ]]; then
        p="/mnt/pve/$store"
    fi
    if [[ -z "$p" && "$store" == "local" && -d /var/lib/vz ]]; then
        p="/var/lib/vz"
    fi
    echo "$p"
}

enumerate_stores() {
    local rows name type status rest path iso_dir
    STORE_NAMES=(); STORE_TYPES=(); STORE_PATHS=(); STORE_ISODIRS=()
    rows=$(pvesm status --content iso --enabled 1 2>/dev/null || true)
    if [[ -z "$rows" ]]; then
        rows=$(pvesm status --content iso 2>/dev/null || true)
    fi
    [[ -n "$rows" ]] || return 0
    while read -r name type status rest; do
        [[ -z "$name" || "$name" == "Name" ]] && continue
        [[ "$status" == "active" ]] || continue
        path=$(resolve_store_path "$name")
        if [[ -z "$path" ]]; then
            warn "无法解析存储 $name 的路径,跳过"
            continue
        fi
        case "$type" in
            nfs|cifs|glusterfs|cephfs)
                if command -v timeout >/dev/null 2>&1; then
                    timeout 5 mountpoint -q "$path" || { warn "存储 $name($type)未挂载($path),跳过"; continue; }
                else
                    mountpoint -q "$path" || { warn "存储 $name($type)未挂载($path),跳过"; continue; }
                fi
                ;;
        esac
        iso_dir="$path/template/iso"
        STORE_NAMES+=("$name"); STORE_TYPES+=("$type"); STORE_PATHS+=("$path"); STORE_ISODIRS+=("$iso_dir")
    done <<< "$rows"
}

store_list_text() {
    local i
    for i in "${!STORE_NAMES[@]}"; do
        printf '  - %s (%s): %s\n' "${STORE_NAMES[$i]}" "${STORE_TYPES[$i]}" "${STORE_ISODIRS[$i]}"
    done
}

set_target_store() {
    local idx="$1"
    ISO_STORE="${STORE_NAMES[$idx]}"
    ISO_PATH="${STORE_PATHS[$idx]}"
    ISO_DIR="${STORE_ISODIRS[$idx]}"
}

select_target_store() {
    local i matches=() parts=()
    if [[ ${#STORE_NAMES[@]} -eq 0 ]]; then
        die "没有活动的 ISO 存储;请检查 pvesm status --content iso --enabled 1"
    fi
    if [[ -n "$ISO_STORE" ]]; then
        for i in "${!STORE_NAMES[@]}"; do
            if [[ "${STORE_NAMES[$i]}" == "$ISO_STORE" ]]; then set_target_store "$i"; return 0; fi
        done
        echo "[错误] 指定的 ISO 存储不是活动状态: $ISO_STORE" >&2
        store_list_text >&2
        exit 1
    fi
    for i in "${!STORE_ISODIRS[@]}"; do
        [[ -f "${STORE_ISODIRS[$i]}/$ISO_FILE" ]] && matches+=("$i")
    done
    if [[ ${#matches[@]} -eq 1 ]]; then
        set_target_store "${matches[0]}"
        info "目标已存在于存储 ${STORE_NAMES[${matches[0]}]},使用该存储"
        return 0
    fi
    if [[ ${#matches[@]} -gt 1 ]]; then
        echo "[错误] 多个活动 ISO 存储都有 $ISO_FILE,请用 --iso-store 指定:" >&2
        for i in "${matches[@]}"; do echo "  - ${STORE_NAMES[$i]}" >&2; done
        exit 1
    fi
    for i in "${!STORE_ISODIRS[@]}"; do
        [[ -f "${STORE_ISODIRS[$i]}/$ISO_FILE.part" ]] && parts+=("$i")
    done
    if [[ ${#parts[@]} -eq 1 ]]; then
        set_target_store "${parts[0]}"
        info "使用存在 .part 的存储 ${STORE_NAMES[${parts[0]}]} 续传"
        return 0
    fi
    if [[ ${#STORE_NAMES[@]} -eq 1 ]]; then
        set_target_store 0
        return 0
    fi
    echo "[错误] 有多个活动 ISO 存储且无法判断目标位置,请用 --iso-store 指定:" >&2
    store_list_text >&2
    exit 1
}

list_other_isos() {
    local dir="$1" f size
    [[ -d "$dir" ]] || return 0
    local others=()
    while IFS= read -r -d '' f; do others+=("$f"); done < <(
        find -H "$dir" -maxdepth 1 -type f -iname '*azzite*.iso' ! -name "$ISO_FILE" -print0 2>/dev/null || true
    )
    [[ ${#others[@]} -gt 0 ]] || return 0
    warn "ISO 目录还有其他 Bazzite ISO;建机时会要求选择(或 --iso/--list-isos):"
    for f in "${others[@]}"; do
        size=$(stat -c '%s' "$f" 2>/dev/null || echo 0)
        printf '  - %s (%s MiB, %s)\n' "$(basename "$f")" "$((size / 1024 / 1024))" "$(date -d "@$(stat -c '%Y' "$f" 2>/dev/null || echo 0)" '+%F %T' 2>/dev/null || echo '?')"
    done
}

write_sidecar() {
    local target="$1" sha="$2" tmp
    tmp=$(mktemp "${target}.sha256.XXXXXX") || { warn "无法创建 sidecar 临时文件"; return 0; }
    if printf '%s  %s\n' "$sha" "$(basename "$target")" > "$tmp" \
        && chmod 0644 "$tmp" \
        && mv -fT "$tmp" "${target}.sha256"; then
        info "sidecar 已写入: ${target}.sha256"
    else
        rm -f "$tmp"
        warn "sidecar 写入失败: ${target}.sha256"
    fi
}

check_iso_magic() {
    local f="$1" type
    if ! command -v blkid >/dev/null 2>&1; then
        warn "缺少 blkid,跳过 ISO 魔数检查"
        return 0
    fi
    type=$(blkid -p -o value -s TYPE "$f" 2>/dev/null || true)
    case "$type" in
        iso9660|udf) ;;
        "") warn "无法识别 ISO9660/UDF 魔数,继续(请确认文件完整): $f" ;;
        *) die "不是 ISO9660/UDF 镜像(检测为 $type): $f" ;;
    esac
}

fetch_checksum_text() {
    local text=""
    if [[ -n "$CHECKSUM_FILE" ]]; then
        [[ -f "$CHECKSUM_FILE" ]] || { echo "[错误] 校验文件不存在: $CHECKSUM_FILE" >&2; return 1; }
        text=$(cat "$CHECKSUM_FILE" 2>/dev/null) || { echo "[错误] 无法读取校验文件: $CHECKSUM_FILE" >&2; return 1; }
    else
        text=$(curl -fsSL --max-time 30 --retry 3 --retry-all-errors --retry-connrefused \
            --connect-timeout 10 "$CHECKSUM_URL" 2>/dev/null) || text=""
    fi
    printf '%s' "$text"
}

parse_checksum() {
    local text="$1" target="$2" line hash rest name
    local -a hashes=() names=()
    EXPECTED_SHA=""
    while IFS= read -r line; do
        line="${line%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*$ ]] && continue
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        hash="${line%%[[:space:]]*}"
        [[ "$hash" =~ ^[0-9a-fA-F]{64}$ ]] || continue
        rest="${line#"$hash"}"
        rest="${rest#"${rest%%[![:space:]]*}"}"
        rest="${rest%"${rest##*[![:space:]]}"}"
        rest="${rest#\*}"
        rest="${rest#./}"
        hashes+=("$(normalize_sha "$hash")")
        names+=("$rest")
    done <<< "$text"
    if [[ ${#hashes[@]} -eq 0 ]]; then
        echo "[错误] 校验源中没有 64 位 SHA256: ${CHECKSUM_FILE:-$CHECKSUM_URL}" >&2
        return 1
    fi
    local i
    for i in "${!hashes[@]}"; do
        if [[ "${names[$i]}" == "$target" ]]; then
            EXPECTED_SHA="${hashes[$i]}"
            return 0
        fi
    done
    if [[ ${#hashes[@]} -eq 1 ]]; then
        EXPECTED_SHA="${hashes[0]}"
        if [[ -n "${names[0]}" ]]; then
            warn "校验文件名 ${names[0]} 与目标 $target 不同,按唯一哈希校验"
        else
            warn "校验源只有裸哈希,按唯一哈希校验"
        fi
        return 0
    fi
    echo "[错误] 校验源有多个哈希但没有 $target 的条目;包含: ${names[*]}" >&2
    return 1
}

existing_parent() {
    local d="$1"
    while [[ ! -d "$d" && "$d" != "/" ]]; do
        d=$(dirname "$d")
    done
    echo "$d"
}

# ---- verify-only(带 --file 时不需要 root/存储)-------------------------------
if [[ $VERIFY_ONLY -eq 1 && -n "$VERIFY_FILE" ]]; then
    [[ -e "$VERIFY_FILE" ]] || die "文件不存在: $VERIFY_FILE"
    [[ -L "$VERIFY_FILE" ]] && die "拒绝校验符号链接: $VERIFY_FILE"
    [[ -f "$VERIFY_FILE" ]] || die "不是普通文件: $VERIFY_FILE"
    TARGET="$VERIFY_FILE"
    ISO_FILE=$(basename "$TARGET")
    info "校验文件: $TARGET($(stat -c '%s' "$TARGET" 2>/dev/null || echo ?) 字节)"
    [[ -n "$CHECKSUM_FILE" ]] && CHECKSUM_SOURCE="file" || CHECKSUM_SOURCE="live"
    CHECKSUM_TEXT=$(fetch_checksum_text) || die "无法读取校验源"
    [[ -n "$CHECKSUM_TEXT" ]] || die "无法取得校验值: ${CHECKSUM_FILE:-$CHECKSUM_URL}(离线请用 --checksum-file)"
    parse_checksum "$CHECKSUM_TEXT" "$ISO_FILE" || die "校验源解析失败"
    ACTUAL_SHA=$(hash_file "$TARGET")
    info "实际 SHA256: $ACTUAL_SHA"
    if [[ -n "$EXPECTED_SHA" && "$ACTUAL_SHA" != "$EXPECTED_SHA" ]]; then
        die "SHA256 不匹配(实际 $ACTUAL_SHA,预期 $EXPECTED_SHA);文件可能损坏或校验文件过期"
    fi
    check_iso_magic "$TARGET"
    if [[ $DRY_RUN -eq 0 && -n "$EXPECTED_SHA" ]]; then
        write_sidecar "$TARGET" "$ACTUAL_SHA"
    fi
    info "校验通过: $TARGET"
    exit 0
fi

# ---- 普通下载(需要 root)----------------------------------------------------
[[ $EUID -eq 0 ]] || die "请以 root 运行(普通下载需要写入 PVE ISO 存储)"

if [[ -n "$DEST" ]]; then
    ISO_DIR="$DEST"
    if command -v pvesm >/dev/null 2>&1; then
        enumerate_stores
    fi
else
    command -v pvesm >/dev/null 2>&1 || die "未找到 pvesm,确认这是 PVE 宿主机"
    enumerate_stores
    select_target_store
fi

TARGET="$ISO_DIR/$ISO_FILE"
PART="$TARGET.part"
[[ -e "$ISO_DIR" && ! -d "$ISO_DIR" ]] && die "ISO 路径存在但不是目录: $ISO_DIR"

# --dest 不在活动存储目录下时提示建机可能找不到
if [[ -n "$DEST" ]]; then
    dest_ok=0
    for d in "${STORE_ISODIRS[@]}"; do
        [[ "$ISO_DIR" == "$d" ]] && dest_ok=1
    done
    [[ $dest_ok -eq 1 ]] || warn "--dest $ISO_DIR 不是活动 ISO 存储的 template/iso;建机可能找不到该 ISO"
fi

# ---- verify-only(未给 --file,校验存储中的目标)-------------------------------
if [[ $VERIFY_ONLY -eq 1 ]]; then
    [[ -e "$TARGET" ]] || die "目标不存在: $TARGET(请用 --file 指定文件)"
    [[ -L "$TARGET" ]] && die "拒绝校验符号链接: $TARGET"
    [[ -f "$TARGET" ]] || die "不是普通文件: $TARGET"
    info "校验文件: $TARGET($(stat -c '%s' "$TARGET" 2>/dev/null || echo ?) 字节)"
    [[ -n "$CHECKSUM_FILE" ]] && CHECKSUM_SOURCE="file" || CHECKSUM_SOURCE="live"
    CHECKSUM_TEXT=$(fetch_checksum_text) || die "无法读取校验源"
    [[ -n "$CHECKSUM_TEXT" ]] || die "无法取得校验值: ${CHECKSUM_FILE:-$CHECKSUM_URL}(离线请用 --checksum-file)"
    parse_checksum "$CHECKSUM_TEXT" "$ISO_FILE" || die "校验源解析失败"
    ACTUAL_SHA=$(hash_file "$TARGET")
    info "实际 SHA256: $ACTUAL_SHA"
    if [[ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]]; then
        die "SHA256 不匹配(实际 $ACTUAL_SHA,预期 $EXPECTED_SHA);文件可能损坏或校验文件过期"
    fi
    check_iso_magic "$TARGET"
    [[ $DRY_RUN -eq 0 ]] && write_sidecar "$TARGET" "$ACTUAL_SHA"
    info "校验通过: $TARGET"
    exit 0
fi

# ---- 校验值 ----------------------------------------------------------------
[[ -n "$CHECKSUM_FILE" ]] && CHECKSUM_SOURCE="file" || CHECKSUM_SOURCE="live"
CHECKSUM_TEXT=$(fetch_checksum_text) || die "无法读取校验源"
if [[ -n "$CHECKSUM_TEXT" ]]; then
    parse_checksum "$CHECKSUM_TEXT" "$ISO_FILE" || die "校验源解析失败"
else
    if [[ $DRY_RUN -eq 1 ]]; then
        warn "dry-run 无法拉取校验文件: ${CHECKSUM_FILE:-$CHECKSUM_URL}"
    else
        die "无法拉取校验文件: ${CHECKSUM_FILE:-$CHECKSUM_URL}(检查网络;离线可用 --checksum-file)"
    fi
fi
if [[ $DRY_RUN -eq 0 && -z "$EXPECTED_SHA" ]]; then
    die "未取得预期 SHA256,拒绝开始下载(检查网络或使用 --checksum-file)"
fi

# ---- 远端大小(仅空间/进度)-------------------------------------------------
HEADERS=$(curl -fsIL --max-time 20 --retry 2 --retry-all-errors --retry-connrefused \
    --connect-timeout 10 "$URL" 2>/dev/null || true)
if [[ -n "$HEADERS" ]]; then
    EXPECTED_SIZE=$(printf '%s\n' "$HEADERS" | awk 'tolower($1)=="content-length:"{v=$2} END{gsub(/\r/,"",v); print v}' || true)
fi
if [[ "$EXPECTED_SIZE" =~ ^[0-9]+$ ]] && (( EXPECTED_SIZE >= 1048576 && EXPECTED_SIZE <= 68719476736 )); then
    SIZE_KNOWN=1
else
    EXPECTED_SIZE=10737418240
    SIZE_KNOWN=0
    warn "远端 Content-Length 不可用/不合理,按 10GiB 估算空间"
fi

# ---- 已有目标 ---------------------------------------------------------------
if [[ -e "$TARGET" ]]; then
    [[ -L "$TARGET" ]] && die "目标是符号链接,拒绝操作: $TARGET"
    [[ -f "$TARGET" ]] || die "目标存在但不是普通文件: $TARGET"
    if [[ $FORCE -eq 0 ]]; then
        if [[ $DRY_RUN -eq 1 ]]; then
            info "dry-run:目标已存在($TARGET);真实运行会校验 SHA"
        else
            log "校验现有目标 SHA256(约需数十秒)..."
            ACTUAL_SHA=$(hash_file "$TARGET")
            if [[ -n "$EXPECTED_SHA" && "$ACTUAL_SHA" == "$EXPECTED_SHA" ]]; then
                info "ISO 已存在且校验通过,无需下载: $TARGET"
                write_sidecar "$TARGET" "$ACTUAL_SHA"
                list_other_isos "$ISO_DIR"
                exit 0
            fi
            die "现有 ISO 校验不一致(实际 $ACTUAL_SHA,预期 ${EXPECTED_SHA:-<未取到>})。确认替换请加 --force,或先 --verify-only 核对"
        fi
    else
        info "--force:将重新下载并替换现有目标(旧文件保留到新文件 SHA 通过)"
    fi
fi

# ---- 空间检查 ---------------------------------------------------------------
CHECK_DIR=$(existing_parent "$ISO_DIR")
AVAIL_KB=$(df -Pk "$CHECK_DIR" | awk 'NR==2 {print $4}' || true)
SPACE_KNOWN=1
if ! [[ "$AVAIL_KB" =~ ^[0-9]+$ ]]; then
    SPACE_KNOWN=0
    AVAIL_KB=0
    warn "无法读取 $CHECK_DIR 可用空间,跳过空间检查"
fi
PART_SIZE=0
if [[ $FORCE -eq 0 && -f "$PART" ]]; then
    PART_SIZE=$(stat -c '%s' "$PART" 2>/dev/null || echo 0)
fi
NEED_BYTES=$(( EXPECTED_SIZE - PART_SIZE ))
[[ $NEED_BYTES -lt 0 ]] && NEED_BYTES=0
NEED_BYTES=$(( NEED_BYTES + EXPECTED_SIZE / 20 + 268435456 ))
if [[ -f "$TARGET" && $FORCE -eq 1 ]]; then
    NEED_BYTES=$(( NEED_BYTES + $(stat -c '%s' "$TARGET" 2>/dev/null || echo 0) ))
fi
NEED_KB=$(( NEED_BYTES / 1024 ))
if [[ $SPACE_KNOWN -eq 1 && "$AVAIL_KB" -lt "$NEED_KB" ]]; then
    die "空间不足:$CHECK_DIR 可用 $((AVAIL_KB / 1024))MiB,预计需要 $((NEED_KB / 1024))MiB(可先移走旧 ISO 或减少 --force 双份占用)"
fi

# ---- 计划 -------------------------------------------------------------------
echo "============================================================"
echo "Bazzite ISO 下载计划:"
echo "  下载源    : $URL"
echo "  校验源    : ${CHECKSUM_FILE:-$CHECKSUM_URL}(${CHECKSUM_SOURCE:-?})"
echo "  校验值    : ${EXPECTED_SHA:-<dry-run 未取到>}"
echo "  目标文件  : $TARGET"
echo "  远端大小  : $([ $SIZE_KNOWN -eq 1 ] && echo "$((EXPECTED_SIZE / 1024 / 1024)) MiB" || echo "<未知,按 10GiB 估算>")"
echo "  可用空间  : $([ $SPACE_KNOWN -eq 1 ] && echo "$((AVAIL_KB / 1024)) MiB" || echo "<未知>")"
echo "  断点续传  : $([ $FORCE -eq 1 ] && echo "--force:丢弃旧分片" || { [ -f "$PART" ] && echo "是(.part 已有 $((PART_SIZE / 1024 / 1024)) MiB)" || echo "新下载"; })"
echo "  替换旧 ISO: $([ $FORCE -eq 1 ] && echo 是 || echo 否)"
echo "============================================================"

list_other_isos "$ISO_DIR"
[[ $DRY_RUN -eq 1 ]] && { info "dry-run:以上为计划,未创建目录、未下载、未写入任何文件。"; exit 0; }

if [[ $ASSUME_YES -eq 0 ]]; then
    read -r -p "确认下载并校验?输入 Y 继续,其他键退出: " ans || die "读取确认输入失败"
    [[ "$ans" == "Y" || "$ans" == "y" ]] || { echo "已取消。"; exit 0; }
fi

mkdir -p "$ISO_DIR" || die "无法创建 ISO 目录: $ISO_DIR"
PROBE=$(mktemp "$ISO_DIR/.bazzite-write.XXXXXX") || die "ISO 目录不可写: $ISO_DIR"
rm -f "$PROBE"

# 下载锁(阻止并发写同一 .part)
if command -v flock >/dev/null 2>&1; then
    exec 9>"/var/lock/bazzite-download.lock" || die "无法打开下载锁"
    flock -n 9 || die "另一个 bazzite-download.sh 正在运行(锁: /var/lock/bazzite-download.lock)"
else
    warn "缺少 flock,跳过并发下载锁"
fi

# --force 时丢弃旧分片,避免新旧版本混合
if [[ $FORCE -eq 1 && -f "$PART" ]]; then
    log "移除旧分片: $PART"
    rm -f "$PART"
    PART_SIZE=0
fi
[[ -L "$PART" ]] && die ".part 是符号链接,拒绝操作: $PART"
[[ -e "$PART" && ! -f "$PART" ]] && die ".part 存在但不是普通文件: $PART"

# 分片大小检查/续传
DOWNLOAD=0
if [[ ! -f "$PART" ]]; then
    DOWNLOAD=1
elif [[ $SIZE_KNOWN -eq 1 ]]; then
    PART_SIZE=$(stat -c '%s' "$PART" 2>/dev/null || echo 0)
    if [[ "$PART_SIZE" -gt "$EXPECTED_SIZE" ]]; then
        die ".part 大于远端大小($PART_SIZE > $EXPECTED_SIZE);请用 --force 重新下载"
    fi
    if [[ "$PART_SIZE" -lt "$EXPECTED_SIZE" ]]; then
        DOWNLOAD=1
    else
        log ".part 大小已完整,跳过下载,直接校验"
    fi
else
    DOWNLOAD=1
fi

CURL_LOG=$(mktemp) || die "无法创建 curl 日志临时文件"
cleanup_curl_log() { rm -f "${CURL_LOG:-}"; }
trap 'rc=$?; cleanup_curl_log; echo "[退出] $(date "+%F %T") $(basename "$0") 结束,状态 $rc"' EXIT

if [[ $DOWNLOAD -eq 1 ]]; then
    log "开始下载(支持断点续传): $ISO_FILE"
    CURL_RC=0
    curl -fL --retry 5 --retry-delay 5 --retry-all-errors --retry-connrefused \
        --connect-timeout 15 --speed-time 60 --speed-limit 1024 --progress-bar \
        -C - -o "$PART" "$URL" 2>"$CURL_LOG" || CURL_RC=$?
    if [[ $CURL_RC -ne 0 ]]; then
        if [[ -f "$CURL_LOG" ]]; then
            tail -n 8 "$CURL_LOG" >&2 || true
        fi
        PART_SHA=""
        [[ -f "$PART" ]] && PART_SHA=$(hash_file "$PART")
        if [[ -n "$PART_SHA" && -n "$EXPECTED_SHA" && "$PART_SHA" == "$EXPECTED_SHA" ]]; then
            warn "curl 返回 $CURL_RC($(curl_hint "$CURL_RC")),但 .part SHA256 已通过,继续"
        else
            RANGE_FAIL=0
            [[ $CURL_RC -eq 33 || $CURL_RC -eq 36 ]] && RANGE_FAIL=1
            grep -q '416' "$CURL_LOG" 2>/dev/null && RANGE_FAIL=1
            if [[ $RANGE_FAIL -eq 1 ]]; then
                if [[ ! -f "$PART" ]]; then
                    die "服务器不支持续传且没有可用 .part;请用 --force 从头下载"
                fi
                warn "服务器不支持断点续传或 .part 与远端不匹配(curl $CURL_RC);将按 SHA256 判断;若失败请用 --force"
            else
                PART_NOW=$(stat -c '%s' "$PART" 2>/dev/null || echo 0)
                if [[ $SIZE_KNOWN -eq 1 && "$PART_NOW" -lt "$EXPECTED_SIZE" ]]; then
                    die "下载中断(curl $CURL_RC: $(curl_hint "$CURL_RC"),.part 已有 $PART_NOW/$EXPECTED_SIZE 字节);已保留分片,重跑可续传。若反复无进度,用 --force"
                fi
                die "下载失败(curl $CURL_RC: $(curl_hint "$CURL_RC"));.part 已保留,重跑可续传。若继续失败,用 --force"
            fi
        fi
    fi
    cleanup_curl_log
    trap 'rc=$?; echo "[退出] $(date "+%F %T") $(basename "$0") 结束,状态 $rc"' EXIT
fi

ACTUAL_SIZE=$(stat -c '%s' "$PART" 2>/dev/null || echo 0)
if [[ $SIZE_KNOWN -eq 1 && "$ACTUAL_SIZE" != "$EXPECTED_SIZE" ]]; then
    warn "实际大小 $ACTUAL_SIZE 与 HEAD $EXPECTED_SIZE 不一致;以 SHA256 为准继续校验"
fi

log "校验 SHA256(约需数十秒)..."
ACTUAL_SHA=$(hash_file "$PART")
if [[ -z "$EXPECTED_SHA" ]]; then
    die "未取得预期 SHA256,拒绝落盘;.part 已保留"
fi
if [[ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]]; then
    if [[ "$CHECKSUM_SOURCE" == "file" ]]; then
        die "SHA256 不匹配(实际 $ACTUAL_SHA,预期 $EXPECTED_SHA);.part 已保留。校验文件可能过期/对应别的版本,请更新 --checksum-file 后重跑"
    fi
    log "SHA256 不匹配,重新拉取一次实时 CHECKSUM 后复核..."
    CHECKSUM_TEXT=$(fetch_checksum_text 2>/dev/null || true)
    if [[ -n "$CHECKSUM_TEXT" ]]; then
        parse_checksum "$CHECKSUM_TEXT" "$ISO_FILE" || true
    fi
    if [[ -n "$EXPECTED_SHA" && "$ACTUAL_SHA" == "$EXPECTED_SHA" ]]; then
        warn "实时 CHECKSUM 已更新;新哈希与 .part 匹配,继续落盘"
    else
        BAD="$PART.bad-$(date +%Y%m%d-%H%M%S)-$$"
        mv -f "$PART" "$BAD" || true
        die "SHA256 校验失败(实际 $ACTUAL_SHA,预期 ${EXPECTED_SHA:-?});分片已保留为 $BAD,请重跑"
    fi
fi

check_iso_magic "$PART"
sync "$PART" 2>/dev/null || true
mv -fT "$PART" "$TARGET" || die "无法移动 .part 到目标: $TARGET"
[[ -f "$TARGET" ]] || die "目标落盘后不是普通文件: $TARGET"
chmod 0644 "$TARGET" 2>/dev/null || warn "chmod 0644 失败(文件本身有效): $TARGET"
write_sidecar "$TARGET" "$ACTUAL_SHA"
info "下载完成并校验通过: $TARGET"
info "SHA256: $ACTUAL_SHA"
list_other_isos "$ISO_DIR"
echo "下一步: bash $(dirname "$0")/bazzite-deploy.sh --dry-run"
