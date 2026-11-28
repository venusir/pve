#!/usr/bin/env bash
# =============================================================================
# bazzite-init.sh —— Bazzite 客机内一键初始化(直通游戏盘 + sshd + Steam 权限)
#
# 适用:Bazzite(Deck/Desktop 均可),以 sudo 在 Bazzite 客机内执行
# 配合 Bazzite部署指南.md 第 9-10 节使用
#
# ⚠️ 客机设备名与宿主机不同:不要照抄宿主机的 by-id(ata-… / nvme-…)
#    先执行:lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS,MODEL,SERIAL
#            ls -l /dev/disk/by-id/ | grep -v part
#    常见: /dev/sdb、/dev/vdb 或 /dev/disk/by-id/scsi-0QEMU_...(以 lsblk 实测为准)
#
# 功能:
#   1. 直通盘格式化 ext4(仅显式 YES;--skip-format 跳过)与持久挂载
#   2. 挂载点/SteamLibrary 属主交给使用用户
#   3. sshd 尽早启用(缺失时给出正确的 rpm-ostree 安装顺序)
#   4. 仅当检测到 Flatpak Steam 时授予文件系统权限(原生 Steam 不需要)
#
# 安全承诺:
#   - 目标是根/系统盘、已挂载、swap/LVM/RAID/加密/ZFS 占用时拒绝
#   - --mount 先 realpath 规范化;拒绝空白/控制字符/关键路径
#   - 格式化前必须输入 YES;--skip-format 不触碰文件系统
#   - fstab 使用标记块幂等重写,原子替换;失败自动回滚
#   - label=bazzite-games 的盘默认不再格式化,除非 --force-format
#
# 退出码:0 成功/干跑/用户取消;1 失败
#
# 用法:
#   sudo ./bazzite-init.sh --disk /dev/sdb
#   sudo ./bazzite-init.sh --disk /dev/disk/by-id/<客机内盘>
#   sudo ./bazzite-init.sh --disk /dev/sdb --mount /var/mnt/games
#   sudo ./bazzite-init.sh --disk /dev/sdb --skip-format    # 已有文件系统,仅挂载
#   sudo ./bazzite-init.sh --disk /dev/sdb --force-format   # 重新格式化已托管盘
#   sudo ./bazzite-init.sh --disk /dev/sdb --user deck
#   sudo ./bazzite-init.sh --disk /dev/sdb --no-chown --yes
#   ./bazzite-init.sh --dry-run --disk /dev/sdb
#   sudo ./bazzite-init.sh --disk /dev/sdb --debug
# =============================================================================
set -euo pipefail
export LC_ALL=C
umask 022

ORIG_ARGS=("$@")

DISK=""
MOUNT="/var/mnt/games"
TARGET_USER=""
USER_EXPLICIT=0
TARGET_GROUP=""
TMP_FSTAB=""
NEW_FSTAB=""
FSTAB_BACKUP=""
SKIP_FORMAT=0
FORCE_FORMAT=0
NO_CHOWN=0
ASSUME_YES=0
DRY_RUN=0
DEBUG=0
FSTAB_CHANGED=0
MOUNTED_BY_US=0
MOUNT_OK=0
FORMATTED=0

usage() {
    awk 'NR > 1 && /^set -euo pipefail$/{exit} NR > 1 {sub(/^# ?/, ""); print}' "$0"
    exit 0
}

die() { echo "[错误] $*" >&2; exit 1; }
log() { echo "[步骤] $*"; }
info() { echo "[信息] $*"; }
warn() { echo "[警告] $*" >&2; }

# sshd 可能以 service 或 socket 形式提供;当前 SSH 会话本身也说明它可用
sshd_present() {
    systemctl list-unit-files 2>/dev/null | grep -Eq '^sshd(@)?\.(service|socket)' && return 0
    systemctl cat sshd.service >/dev/null 2>&1 && return 0
    systemctl cat sshd.socket >/dev/null 2>&1 && return 0
    systemctl cat 'sshd@.service' >/dev/null 2>&1 && return 0
    return 1
}
sshd_active() { systemctl is-active --quiet sshd.service 2>/dev/null || systemctl is-active --quiet sshd.socket 2>/dev/null; }
sshd_ready() { sshd_active || [[ -n "${SSH_CONNECTION:-}" ]] || sshd_present; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --disk)         [[ $# -ge 2 ]] || die "--disk 需要参数值"; DISK="$2"; shift 2 ;;
        --mount)        [[ $# -ge 2 ]] || die "--mount 需要参数值"; MOUNT="$2"; shift 2 ;;
        --user)         [[ $# -ge 2 ]] || die "--user 需要参数值"; TARGET_USER="$2"; USER_EXPLICIT=1; shift 2 ;;
        --skip-format)  SKIP_FORMAT=1; shift ;;
        --force-format) FORCE_FORMAT=1; shift ;;
        --no-chown)     NO_CHOWN=1; shift ;;
        --yes)          ASSUME_YES=1; shift ;;
        --dry-run)      DRY_RUN=1; shift ;;
        --debug)        DEBUG=1; shift ;;
        -h|--help)      usage ;;
        *) die "未知参数: $1(用 -h 查看帮助)" ;;
    esac
done

echo "[启动] $(date '+%F %T') | $(basename "$0") | 参数: ${ORIG_ARGS[*]:-<无>} | 客机: $(hostnamectl --static 2>/dev/null || hostname)"
echo "[启动] 干跑(不执行): $([ $DRY_RUN -eq 1 ] && echo 是 || echo 否) | 调试跟踪: $([ $DEBUG -eq 1 ] && echo 开 || echo 关)"

if [[ $DEBUG -eq 1 ]]; then
    PS4='+[${LINENO}] '
    set -x
fi
err_trap() {
    echo "[失败] 脚本终止于第 $1 行,命令: $2(退出状态 $3)" >&2
}
cleanup() {
    local rc=$?
    if [[ $rc -ne 0 ]]; then
        if [[ $FORMATTED -eq 1 ]]; then
            echo "[提示] 盘已完成 ext4 格式化;修复上述问题后可重跑并加 --skip-format" >&2
        fi
        if [[ $FSTAB_CHANGED -eq 1 && $MOUNT_OK -eq 0 && -n "$FSTAB_BACKUP" ]]; then
            if [[ $MOUNTED_BY_US -eq 1 ]]; then
                umount "$MOUNT" 2>/dev/null || true
            fi
            if cp -a "$FSTAB_BACKUP" /etc/fstab; then
                systemctl daemon-reload 2>/dev/null || true
                echo "[回滚] 挂载未成功,已恢复 $FSTAB_BACKUP -> /etc/fstab" >&2
            else
                echo "[错误] fstab 回滚失败;请手工恢复: cp $FSTAB_BACKUP /etc/fstab" >&2
            fi
        fi
        if [[ $MOUNT_OK -eq 1 && -n "$TARGET_USER" ]]; then
            echo "[提示] 挂载已建立;如属主有问题: sudo chown -R $TARGET_USER:$TARGET_GROUP $MOUNT" >&2
        fi
    fi
    [[ -n "${TMP_FSTAB:-}" ]] && rm -f "$TMP_FSTAB"
    [[ -n "${NEW_FSTAB:-}" ]] && rm -f "$NEW_FSTAB"
    echo "[退出] $(date '+%F %T') $(basename "$0") 结束,状态 $rc"
    exit "$rc"
}
trap 'err_trap "$LINENO" "$BASH_COMMAND" "$?"' ERR
trap cleanup EXIT
trap 'echo "[中断] 收到终止信号,尝试回滚..." >&2; exit 130' INT TERM

# ---- 参数校验 ---------------------------------------------------------------
[[ "$MOUNT" == /* ]] || die "--mount 必须是绝对路径: $MOUNT"
[[ "$MOUNT" =~ [[:space:][:cntrl:]] || "$MOUNT" == *"#"* ]] && die "--mount 不能包含空白/控制字符/#: $MOUNT"
MOUNT=$(realpath -m -- "$MOUNT") || die "--mount 规范化失败: $MOUNT"
case "$MOUNT" in
    /|/var|/var/mnt|/mnt|/srv|/home|/usr|/etc|/boot|/boot/efi|/dev|/proc|/sys)
        die "拒绝把磁盘挂到系统关键路径: $MOUNT" ;;
    /usr/*|/etc/*|/boot/*|/dev/*|/proc/*|/sys/*|/home/*)
        die "拒绝把磁盘挂到系统关键路径下: $MOUNT" ;;
esac
case "$MOUNT" in
    /var/mnt/*|/mnt/*|/srv/*) ;;
    *) warn "挂载点 $MOUNT 不在 /var/mnt、/mnt 或 /srv 下,请确认这是有意为之" ;;
esac
[[ -n "$DISK" ]] || die "缺少 --disk(示例:--disk /dev/sdb 或客机内 /dev/disk/by-id/scsi-0QEMU_...)"

# ---- 宿主/设备预检 ----------------------------------------------------------
[[ $EUID -eq 0 ]] || die "请以 root 运行(sudo)"
[[ -e "$DISK" ]] || die "设备不存在: $DISK"
[[ -b "$DISK" ]] || die "不是块设备: $DISK(请传整盘或分区路径)"
DISK_REAL=$(readlink -f "$DISK" 2>/dev/null || echo "$DISK")
[[ -b "$DISK_REAL" ]] || die "无法解析块设备: $DISK"

DISK_TYPE=$(lsblk -dno TYPE "$DISK_REAL" 2>/dev/null | head -n 1 || true)
[[ "$DISK_TYPE" == "disk" || "$DISK_TYPE" == "part" ]] || die "不支持的设备类型: $DISK_TYPE(需整盘或分区)"
if [[ "$DISK_TYPE" == "part" ]]; then
    PARENT_NAME=$(lsblk -no PKNAME "$DISK_REAL" 2>/dev/null | head -n 1 || true)
    [[ -n "$PARENT_NAME" ]] || die "无法确定分区 $DISK_REAL 的父盘"
    PARENT_DISK=$(readlink -f "/dev/$PARENT_NAME")
else
    PARENT_DISK="$DISK_REAL"
fi
[[ -b "$PARENT_DISK" ]] || die "无法解析父盘: $PARENT_DISK"

# ---- 系统盘保护(无法验证时 fail-closed)------------------------------------
is_system_disk() {
    local mp src name type unresolved=0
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
                [[ "/dev/$name" == "$PARENT_DISK" ]] && return 0
            done < <(lsblk -sno NAME,TYPE "$src" 2>/dev/null || true)
            [[ $mapped -eq 1 ]] || unresolved=1
        elif [[ "$src" == *"/"* && "$src" != "overlay" && "$src" != "tmpfs" && "$src" != "none" ]]; then
            # 可能是 ZFS dataset:尝试从 zpool vdev 映射
            if command -v zpool >/dev/null 2>&1; then
                local pool="${src%%/*}"
                while read -r name; do
                    [[ "$name" == /dev/* ]] || continue
                    local real
                    real=$(readlink -f "$name" 2>/dev/null || echo "$name")
                    [[ "$real" == "$PARENT_DISK" ]] && return 0
                done < <(zpool status -P "$pool" 2>/dev/null | awk '/\/dev\//{print $1}' || true)
            fi
            unresolved=1
        fi
    done
    [[ $unresolved -eq 0 ]] || die "无法把系统挂载点解析到块设备,拒绝操作(无法确认目标盘不是系统盘)"
    return 1
}
is_system_disk && die "目标盘包含系统/根文件系统($PARENT_DISK),拒绝操作"

# ---- 占用保护 ---------------------------------------------------------------
ALREADY_MOUNTED=0
MOUNT_LINES=$(lsblk -rno MOUNTPOINTS "$DISK_REAL" 2>/dev/null | sed '/^$/d' || true)
if [[ -n "$MOUNT_LINES" ]]; then
    if [[ "$MOUNT_LINES" == "$MOUNT" ]] && findmnt -n "$MOUNT" >/dev/null 2>&1; then
        MNT_SRC=$(findmnt -n -o SOURCE "$MOUNT" 2>/dev/null || true)
        MNT_SRC="${MNT_SRC%%\[*}"
        MNT_SRC=$(readlink -f "$MNT_SRC" 2>/dev/null || echo "$MNT_SRC")
        MNT_PARENT=$(lsblk -no PKNAME "$MNT_SRC" 2>/dev/null | head -n 1 || true)
        if [[ "$MNT_SRC" == "$DISK_REAL" || ( -n "$MNT_PARENT" && "/dev/$MNT_PARENT" == "$PARENT_DISK" ) ]]; then
            ALREADY_MOUNTED=1
        else
            die "挂载点 $MOUNT 已被其他设备占用: $MNT_SRC"
        fi
    else
        die "目标盘或其分区已被挂载: $MOUNT_LINES(先 umount 再试)"
    fi
fi

# 无条件检查 $MOUNT:目标盘未挂载但 $MOUNT 被旧盘占用时必须在格式化前拒绝
OCC_SRC=$(findmnt -n -o SOURCE "$MOUNT" 2>/dev/null || true)
if [[ -n "$OCC_SRC" ]]; then
    OCC_REAL="${OCC_SRC%%\[*}"
    OCC_REAL=$(readlink -f "$OCC_REAL" 2>/dev/null || echo "$OCC_REAL")
    OCC_PARENT=$(lsblk -no PKNAME "$OCC_REAL" 2>/dev/null | head -n 1 || true)
    if [[ "$OCC_REAL" == "$DISK_REAL" || ( -n "$OCC_PARENT" && "/dev/$OCC_PARENT" == "$PARENT_DISK" ) ]]; then
        ALREADY_MOUNTED=1
    else
        die "$MOUNT 已被其他设备占用: $OCC_REAL(先 umount 再试)"
    fi
fi
if [[ -d "$MOUNT" ]] && ! mountpoint -q "$MOUNT" && [[ -n "$(find "$MOUNT" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null || true)" ]]; then
    warn "$MOUNT 已存在且非空;挂载后原内容会被隐藏,请确认"
fi

SWAP_HIT=0
while read -r sw; do
    [[ -z "$sw" ]] && continue
    sw="${sw%%\[*}"
    sw=$(readlink -f "$sw" 2>/dev/null || echo "$sw")
    if [[ "$sw" == "$DISK_REAL" ]]; then
        SWAP_HIT=1
    else
        sw_parent=$(lsblk -no PKNAME "$sw" 2>/dev/null | head -n 1 || true)
        [[ -n "$sw_parent" && "/dev/$sw_parent" == "$PARENT_DISK" ]] && SWAP_HIT=1
    fi
done < <(swapon --show=NAME --noheadings 2>/dev/null || true)
[[ $SWAP_HIT -eq 0 ]] || die "目标盘正被用作 swap,拒绝操作"

HOLDERS=$(lsblk -rno NAME,TYPE "$DISK_REAL" 2>/dev/null | awk 'NR > 1 && $2 ~ /^(lvm|crypt|raid|md|mpath|bcache|integrity|isw_raid|ddf_raid)/ {print $1"("$2")"}' | paste -sd ', ' - || true)
[[ -z "$HOLDERS" ]] || die "目标盘上存在 LVM/RAID/加密/ZFS/bcache 等 holder: $HOLDERS(请先解除)"

DISK_FSTYPE=$(blkid -s TYPE -o value "$DISK_REAL" 2>/dev/null | head -n 1 || true)
case "$DISK_FSTYPE" in
    LVM2_member|linux_raid_member|crypto_LUKS|zfs_member|bcache|isw_raid_member|ddf_raid_member)
        die "目标盘带有 $DISK_FSTYPE 元数据,拒绝操作" ;;
esac
DISK_LABEL=$(blkid -s LABEL -o value "$DISK_REAL" 2>/dev/null | head -n 1 || true)

# ---- 用户检测 ---------------------------------------------------------------
if [[ -z "$TARGET_USER" ]]; then
    TARGET_USER="${SUDO_USER:-}"
fi
if [[ "$TARGET_USER" == "root" ]]; then
    [[ $USER_EXPLICIT -eq 1 ]] && die "--user 不能是 root;请指定桌面用户"
    warn "SUDO_USER=root,改从系统用户检测"
    TARGET_USER=""
fi
if [[ -z "$TARGET_USER" ]]; then
    mapfile -t CAND_USERS < <(
        getent passwd 2>/dev/null | awk -F: '$3 >= 1000 && $3 < 60000 && ($6 ~ /^\/home\// || $6 ~ /^\/var\/home\//) {print $1}' | sort -u
    )
    if [[ ${#CAND_USERS[@]} -eq 1 ]]; then
        TARGET_USER="${CAND_USERS[0]}"
    elif [[ ${#CAND_USERS[@]} -gt 1 ]]; then
        echo "[错误] 检测到多个桌面用户,请用 --user 指定:" >&2
        printf '  - %s\n' "${CAND_USERS[@]}" >&2
        exit 1
    fi
fi
if [[ -n "$TARGET_USER" ]]; then
    id "$TARGET_USER" >/dev/null 2>&1 || die "用户不存在: $TARGET_USER"
    TARGET_GROUP=$(id -gn "$TARGET_USER")
else
    NO_CHOWN=1
    warn "未检测到桌面用户,跳过属主设置(Steam 库权限请手动处理)"
fi

# ---- fstab 托管状态 / label ------------------------------------------------
BEGIN_MARK="# BEGIN bazzite-init: $MOUNT"
END_MARK="# END bazzite-init: $MOUNT"
MANAGED=0
grep -qF "$BEGIN_MARK" /etc/fstab 2>/dev/null && MANAGED=1
if [[ $MANAGED -eq 1 ]]; then
    grep -qF "$END_MARK" /etc/fstab 2>/dev/null || die "fstab 托管块缺少 END 标记,请手工修复: $BEGIN_MARK"
    B_LINE=$(grep -nF "$BEGIN_MARK" /etc/fstab | head -n 1 | cut -d: -f1)
    E_LINE=$(grep -nF "$END_MARK" /etc/fstab | head -n 1 | cut -d: -f1)
    [[ "$B_LINE" =~ ^[0-9]+$ && "$E_LINE" =~ ^[0-9]+$ && "$B_LINE" -lt "$E_LINE" ]] \
        || die "fstab 托管块顺序异常(BEGIN=$B_LINE, END=$E_LINE),请手工修复"
fi

if [[ $MANAGED -eq 1 && $FORCE_FORMAT -eq 0 ]]; then
    SKIP_FORMAT=1
fi
if [[ $ALREADY_MOUNTED -eq 1 ]]; then
    [[ $FORCE_FORMAT -eq 1 ]] && die "--force-format 拒绝已挂载目标;请先停 Steam 并 umount $MOUNT"
    SKIP_FORMAT=1
fi
if [[ "$DISK_LABEL" == "bazzite-games" && $FORCE_FORMAT -eq 0 ]]; then
    if [[ $SKIP_FORMAT -eq 0 ]]; then
        warn "检测到本脚本格式化的盘(label=bazzite-games);默认跳过格式化;如需重来请加 --force-format"
    fi
    SKIP_FORMAT=1
fi
if [[ $SKIP_FORMAT -eq 1 && $FORCE_FORMAT -eq 1 ]]; then
    die "--skip-format 与 --force-format 不能同时使用"
fi

if [[ $MANAGED -eq 1 && $FORCE_FORMAT -eq 0 ]]; then
    BLOCK_UUID=$(awk -v b="$BEGIN_MARK" -v e="$END_MARK" '
        $0 == b {on=1; next}
        $0 == e {on=0; next}
        on && $1 ~ /^UUID=/ {sub(/^UUID=/, "", $1); print $1; exit}
    ' /etc/fstab)
    CUR_UUID=$(blkid -s UUID -o value "$DISK_REAL" 2>/dev/null | head -n 1 || true)
    if [[ -n "$BLOCK_UUID" && -n "$CUR_UUID" && "$BLOCK_UUID" != "$CUR_UUID" ]]; then
        die "fstab 中该挂载点的 UUID($BLOCK_UUID)与当前盘($CUR_UUID)不一致;确认换盘/重格式化请加 --force-format"
    fi
fi

# ---- 文件系统与 UUID --------------------------------------------------------
if [[ $SKIP_FORMAT -eq 1 ]]; then
    if [[ -z "$DISK_FSTYPE" ]]; then
        if [[ $MANAGED -eq 1 ]]; then
            die "fstab 托管块存在但当前盘没有文件系统;如确认换盘/重格式化请加 --force-format"
        fi
        die "目标没有文件系统,不能 --skip-format;请去掉该参数格式化,或传入分区路径"
    fi
    case "$DISK_FSTYPE" in
        ext4|xfs|btrfs) ;;
        *) die "不支持的文件系统: $DISK_FSTYPE(仅 ext4/xfs/btrfs;NTFS 请先格式化)" ;;
    esac
    FSTYPE="$DISK_FSTYPE"
else
    FSTYPE="ext4"
fi
UUID=$(blkid -s UUID -o value "$DISK_REAL" 2>/dev/null | head -n 1 || true)
FSCK_PASS=2
[[ "$FSTYPE" == "ext4" ]] || FSCK_PASS=0

# ---- 计划 -------------------------------------------------------------------
echo "============================================================"
echo "Bazzite 客机初始化计划:"
echo "  设备      : $DISK → $DISK_REAL($(lsblk -dno SIZE "$DISK_REAL" 2>/dev/null || echo ?),类型 $DISK_TYPE)"
echo "  父盘      : $PARENT_DISK"
echo "  文件系统  : $FSTYPE$( [[ $SKIP_FORMAT -eq 0 ]] && echo '(将重新格式化,⚠️ 数据清空)' || echo '(保留)' )"
echo "  挂载点    : $MOUNT(realpath 规范化;fstab 标记块,UUID 持久化)"
echo "  属主      : ${TARGET_USER:-<跳过>}${TARGET_GROUP:+:$TARGET_GROUP}"
echo "  SteamLibrary: $MOUNT/SteamLibrary"
echo "  fstab     : $([ $MANAGED -eq 1 ] && echo '已有托管块,将原子重写' || echo '将新增托管块')"
echo "  sshd      : $(sshd_ready && echo '已安装/运行' || echo '未安装(给出安装顺序)')"
echo "  Steam     : $(command -v steam >/dev/null 2>&1 && echo '原生' || echo '未检测到原生')"
echo "============================================================"

[[ $DRY_RUN -eq 1 ]] && { info "dry-run:仅展示计划,未做任何修改。"; exit 0; }

# ---- sshd 尽早启用(非破坏性)------------------------------------------------
if sshd_active || [[ -n "${SSH_CONNECTION:-}" ]]; then
    log "sshd 已在运行(当前为 SSH 会话),跳过启用"
elif sshd_present; then
    if systemctl list-unit-files 2>/dev/null | grep -q '^sshd.service'; then
        log "启用 sshd"
        systemctl enable --now sshd || { warn "sshd 启用失败,尝试 sshd.socket"; systemctl enable --now sshd.socket || warn "sshd 启用失败,请检查 systemctl status sshd"; }
    elif systemctl list-unit-files 2>/dev/null | grep -q '^sshd.socket'; then
        log "启用 sshd.socket"
        systemctl enable --now sshd.socket || warn "sshd.socket 启用失败,请检查 systemctl status sshd.socket"
    fi
else
    echo "[提示] 镜像未含 openssh-server。正确顺序:" >&2
    echo "       1) sudo rpm-ostree install openssh-server" >&2
    echo "       2) sudo systemctl reboot" >&2
    echo "       3) 重启后重新运行本脚本(届时自动 enable --now sshd)" >&2
fi

# ---- 格式化(必须显式 YES)---------------------------------------------------
if [[ $SKIP_FORMAT -eq 0 ]]; then
    command -v mkfs.ext4 >/dev/null 2>&1 || die "缺少 mkfs.ext4;请先安装 e2fsprogs"
    echo
    lsblk -f "$DISK_REAL" || true
    echo "⚠️ 即将格式化 $DISK_REAL,分区表与全部数据将被清空!"
    read -r -p "输入 YES(全大写)继续: " ans || die "读取确认输入失败"
    [[ "$ans" == "YES" ]] || { echo "未确认,已取消。"; exit 0; }
    log "mkfs.ext4 $DISK_REAL ..."
    mkfs.ext4 -F -L bazzite-games "$DISK_REAL"
    FORMATTED=1
    udevadm settle 2>/dev/null || true
    DISK_FSTYPE="ext4"
    FSTYPE="ext4"
    FSCK_PASS=2
    UUID=$(blkid -s UUID -o value "$DISK_REAL" 2>/dev/null | head -n 1 || true)
    [[ -n "$UUID" ]] || die "格式化后未取到 UUID,拒绝写入 fstab"
else
    log "跳过格式化(--skip-format / 已托管 / label=bazzite-games)"
    [[ -n "$UUID" ]] || die "未取到 UUID,拒绝写入 fstab"
    if [[ $ASSUME_YES -eq 0 ]]; then
        read -r -p "确认写入 fstab 并挂载?输入 Y 继续,其他键退出: " ans || die "读取确认输入失败"
        [[ "$ans" == "Y" || "$ans" == "y" ]] || { echo "已取消。"; exit 0; }
    fi
fi

# ---- fstab 原子写入 ---------------------------------------------------------
FSTAB_BACKUP="/etc/fstab.bak-$(date +%Y%m%d-%H%M%S)-$$"
cp -a /etc/fstab "$FSTAB_BACKUP" || die "无法备份 /etc/fstab"
info "fstab 已备份:$FSTAB_BACKUP"
TMP_FSTAB=$(mktemp) || die "无法创建临时文件"

awk -v b="$BEGIN_MARK" -v e="$END_MARK" '
    $0 == b {skip=1; next}
    $0 == e {skip=0; next}
    !skip {print}
' /etc/fstab > "$TMP_FSTAB"

OTHER_LINE=$(awk -v m="$MOUNT" '$1 !~ /^#/ && $2 == m {print; exit}' "$TMP_FSTAB")
[[ -z "$OTHER_LINE" ]] || die "fstab 已有非本脚本条目挂载到 $MOUNT: $OTHER_LINE(请手工处理)"

OTHER_UUID=$(awk -v u="UUID=$UUID" '$1 == u && $2 != "'"$MOUNT"'" {print; exit}' "$TMP_FSTAB")
[[ -z "$OTHER_UUID" ]] || die "同一 UUID 已挂载到其他位置: $OTHER_UUID(避免双挂载;如换过 --mount 请手工迁移旧块)"

{
    echo "$BEGIN_MARK"
    echo "UUID=$UUID $MOUNT $FSTYPE defaults,nofail,x-systemd.device-timeout=10 0 $FSCK_PASS"
    echo "$END_MARK"
} >> "$TMP_FSTAB"

NEW_FSTAB=$(mktemp /etc/.fstab.bazzite-init.XXXXXX) || die "无法在 /etc 创建临时 fstab"
cp -a /etc/fstab "$NEW_FSTAB" || die "无法复制 fstab 元数据"
cat "$TMP_FSTAB" > "$NEW_FSTAB" || die "写入临时 fstab 失败"
mv -fT "$NEW_FSTAB" /etc/fstab || die "原子替换 /etc/fstab 失败"
NEW_FSTAB=""
FSTAB_CHANGED=1
command -v restorecon >/dev/null 2>&1 && restorecon /etc/fstab 2>/dev/null || true
systemctl daemon-reload || die "systemctl daemon-reload 失败"

# ---- 挂载与属主 -------------------------------------------------------------
if [[ $ALREADY_MOUNTED -eq 1 ]]; then
    log "已挂载在 $MOUNT,跳过 mount"
else
    mkdir -p "$MOUNT"
    log "挂载 $MOUNT"
    mount "$MOUNT" || die "挂载失败(mount $MOUNT);fstab 备份: $FSTAB_BACKUP"
    MOUNTED_BY_US=1
fi

if ! mountpoint -q "$MOUNT"; then
    die "$MOUNT 不是挂载点"
fi
MNT_SRC=$(findmnt -n -o SOURCE "$MOUNT" 2>/dev/null || true)
MNT_SRC="${MNT_SRC%%\[*}"
MNT_SRC=$(readlink -f "$MNT_SRC" 2>/dev/null || echo "$MNT_SRC")
MNT_PARENT=$(lsblk -no PKNAME "$MNT_SRC" 2>/dev/null | head -n 1 || true)
if [[ "$MNT_SRC" != "$DISK_REAL" && ! ( -n "$MNT_PARENT" && "/dev/$MNT_PARENT" == "$PARENT_DISK" ) ]]; then
    die "挂载源 $MNT_SRC 与目标 $DISK_REAL 不一致,拒绝继续 chown"
fi
MOUNT_OK=1

if [[ $NO_CHOWN -eq 0 && -n "$TARGET_USER" ]]; then
    log "设置属主 ${TARGET_USER}:${TARGET_GROUP} → $MOUNT"
    chown "$TARGET_USER:$TARGET_GROUP" "$MOUNT"
    install -d -o "$TARGET_USER" -g "$TARGET_GROUP" -m 0755 "$MOUNT/SteamLibrary"
    chown "$TARGET_USER:$TARGET_GROUP" "$MOUNT/SteamLibrary"
    if find "$MOUNT" -mindepth 1 -maxdepth 2 ! -name lost+found ! -user "$TARGET_USER" -print -quit 2>/dev/null | grep -q .; then
        warn "挂载点内(含 SteamLibrary/steamapps)已有非 $TARGET_USER 属主文件;如需整体修正:"
        echo "       sudo chown -R $TARGET_USER:$TARGET_GROUP $MOUNT" >&2
    fi
else
    info "跳过属主设置(--no-chown 或未检测到用户)"
    if [[ -n "$TARGET_USER" ]]; then
        echo "       手动命令: sudo chown $TARGET_USER:$TARGET_GROUP $MOUNT && sudo mkdir -p $MOUNT/SteamLibrary"
    else
        echo "       未检测到用户;请手动设置 $MOUNT 属主并创建 $MOUNT/SteamLibrary"
    fi
fi

# ---- Steam 权限(仅 Flatpak 形态)---------------------------------------------
FLATPAK_STEAM=0
if command -v flatpak >/dev/null 2>&1 && [[ -n "$TARGET_USER" ]]; then
    if runuser -u "$TARGET_USER" -- flatpak list --app --columns=application 2>/dev/null | grep -qx 'com.valvesoftware.Steam'; then
        FLATPAK_STEAM=1
    fi
fi
if command -v steam >/dev/null 2>&1; then
    info "检测到原生 Steam:权限由挂载点属主保证,无需 flatpak override"
elif [[ $FLATPAK_STEAM -eq 1 ]]; then
    log "Steam(Flatpak)授权访问 $MOUNT"
    runuser -u "$TARGET_USER" -- flatpak override --user --filesystem="$MOUNT" com.valvesoftware.Steam \
        || warn "flatpak override 失败,请以 $TARGET_USER 登录桌面后手动执行"
else
    info "未检测到 Steam;如后续安装 Flatpak 版,再以桌面用户执行 override"
fi

# ---- 结果 -------------------------------------------------------------------
echo
log "初始化完成。核对:"
mountpoint -q "$MOUNT" && echo "  挂载点: $(findmnt -n -o SOURCE,TARGET "$MOUNT")"
ls -ld "$MOUNT" "$MOUNT/SteamLibrary" 2>/dev/null || true
df -h "$MOUNT" | tail -n 1 || true
echo
log "下一步:"
echo "  1. 切桌面模式: steamos-session-select plasma(不要加 sudo)"
echo "  2. Steam → 设置 → 存储 → + → \"让我在另一个位置选择\""
echo "     选择 $MOUNT/SteamLibrary 并添加"
echo "  3. 回游戏模式确认库可见;详细步骤见指南第 10 节"
