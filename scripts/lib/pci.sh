#!/usr/bin/env bash
# =============================================================================
# scripts/lib/pci.sh —— PCI 地址与 hostpci 选项纯函数(被 attach-gpu.sh source)
# =============================================================================

# 规范化 BDF:转小写,短地址(03:00 / 03:00.1)补 0000: 前缀
norm_bdf() {
    local b
    b=$(printf '%s' "$1" | tr 'A-F' 'a-f')
    if [[ "$b" =~ ^[0-9a-f]{2}:[0-9a-f]{2}(\.[0-9a-f])?$ ]]; then
        printf '0000:%s' "$b"
    else
        printf '%s' "$b"
    fi
}

# 是否不带 .function 的整卡/整槽条目
is_slot_only() {
    [[ "$1" =~ ^([0-9a-f]{4}:)?[0-9a-f]{2}:[0-9a-f]{2}$ ]]
}

# 取归一化地址的槽位部分(去掉 .function,保留 domain)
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

# 从 "hostpciN: 0000:03:00.0,pcie=1" 行中取并归一化地址
line_entry_norm() {
    local v="${1#*: }"
    v="${v%%,*}"
    norm_bdf "$v"
}

# 保留原有 hostpci 行里的未知选项(如 romfile=),丢弃 pcie=/x-vga= 与无值项
preserve_pci_opts() {
    local value="$1" out="" p
    local -a parts=()
    IFS=',' read -ra parts <<< "$value"
    for p in "${parts[@]}"; do
        case "$p" in
            pcie=*|x-vga=*) ;;
            *=*) out+="${out:+,}$p" ;;
        esac
    done
    echo "$out"
}

# 把 extra 中未出现在 current 的选项追加(逗号分隔,去重)
append_preserved_opts() {
    local current="$1" extra="$2" p
    [[ -z "$extra" ]] && { printf '%s' "$current"; return 0; }
    local -a parts=()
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
