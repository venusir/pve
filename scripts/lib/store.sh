#!/usr/bin/env bash
# =============================================================================
# scripts/lib/store.sh —— PVE 存储路径解析公共函数(被建机/下载脚本 source)
#
# 依赖: awk, pvesm(可选), /etc/pve/storage.cfg
# =============================================================================

# 解析存储根路径:优先 pvesm path,其次 storage.cfg path,再次默认位置。
# 输出路径;解析不到时输出空串。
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

# 列出指定 content 的活动存储,每行: <name>\t<type>
# 优先 --enabled 1,失败/为空时回退不带 --enabled 的查询。
pvesm_active_rows() {
    local content="$1" rows
    rows=$(pvesm status --content "$content" --enabled 1 2>/dev/null || true)
    [[ -n "$rows" ]] || rows=$(pvesm status --content "$content" 2>/dev/null || true)
    printf '%s\n' "$rows" | awk 'NR > 1 && $3 == "active" {print $1"\t"$2}'
}
