#!/usr/bin/env bash
# =============================================================================
# flirc-remote-power.sh —— PVE 遥控开关机(由宿主机 triggerhappy 调用)
#
# 用法: flirc-remote-power.sh [start|stop|toggle|status]   默认 toggle
#   start  = 启动 VM
#   stop   = ACPI 优雅关机
#   toggle = 按当前状态切换(启动 <-> 关机)
#   status = 打印当前状态
#
# 配置: 凭据放在 root 600 的配置文件(默认 /etc/flirc-remote-power.conf),
#       不要写进脚本和版本库:
#         VM_ID=100
#         PVE_HOST=127.0.0.1
#         NODE_NAME=""              # 留空 = hostname -s;集群请填 VM 所在节点
#         TOKEN_ID="flirc@pve!remote"
#         SECRET="xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
#       可用环境变量覆盖: FLIRC_CONFIG(配置文件路径)、FLIRC_LOG_FILE(日志)、
#       PVE_INSECURE=0(关闭本机自签证书的 --insecure,默认 1 保持原行为)
#
# 部署见 Flirc遥控开关机.md §6;退出码:0 成功;1 失败(含状态未知)。
# =============================================================================
set -euo pipefail
# 保留调用方 PATH(测试时可 mock curl),并补齐标准目录
export PATH="${PATH:+$PATH:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

usage() {
    awk 'NR > 1 && /^# ===/{ if (seen) exit; seen=1; next } NR > 1 {sub(/^# ?/, ""); print}' "$0"
    exit 0
}

ACTION="${1:-toggle}"
case "$ACTION" in
    -h|--help) usage ;;
    start|stop|toggle|status) ;;
    *) echo "用法:$0 [start|stop|toggle|status]" >&2; exit 1 ;;
esac

CONFIG_FILE="${FLIRC_CONFIG:-/etc/flirc-remote-power.conf}"
if [[ ! -r "$CONFIG_FILE" ]]; then
    echo "缺少配置文件或不可读: $CONFIG_FILE(参考 Flirc遥控开关机.md §6)" >&2
    exit 1
fi
# 配置文件由 root 拥有(建议 chmod 600),内容为赋值语句
# shellcheck source=/dev/null
source "$CONFIG_FILE"

VM_ID="${VM_ID:-}"
PVE_HOST="${PVE_HOST:-127.0.0.1}"
NODE_NAME="${NODE_NAME:-$(hostname -s)}"
TOKEN_ID="${TOKEN_ID:-}"
SECRET="${SECRET:-}"
LOG_FILE="${FLIRC_LOG_FILE:-${LOG_FILE:-/var/log/flirc-power.log}}"

[[ "$VM_ID" =~ ^[1-9][0-9]*$ ]] || { echo "配置错误: VM_ID 必须是正整数" >&2; exit 1; }
[[ -n "$TOKEN_ID" ]] || { echo "配置错误: TOKEN_ID 不能为空" >&2; exit 1; }
[[ -n "$SECRET" && "$SECRET" != *"xxxx"* ]] || { echo "配置错误: SECRET 未填写" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "缺少命令: curl" >&2; exit 1; }

API_URL="https://$PVE_HOST:8006/api2/json/nodes/$NODE_NAME/qemu/$VM_ID"
AUTH="PVEAPIToken=$TOKEN_ID=$SECRET"

log() { printf '%s [%s] %s\n' "$(date '+%F %T')" "$1" "$2" >> "$LOG_FILE" 2>/dev/null || true; }

# 调用 API:结果放在全局 API_CODE(HTTP 状态码)/ API_BODY
api() {
    local method="$1" path="$2" tmp
    local -a curl_opts=(--silent --show-error --connect-timeout 5 --max-time 20)
    if [[ "${PVE_INSECURE:-1}" == "1" ]]; then
        curl_opts+=(--insecure)
    fi
    tmp=$(mktemp) || { API_CODE="000"; API_BODY="mktemp 失败"; return 0; }
    API_CODE=$(curl "${curl_opts[@]}" \
        --request "$method" \
        --header "Authorization: $AUTH" \
        --output "$tmp" --write-out '%{http_code}' \
        "$API_URL/$path" 2>/dev/null) || API_CODE="${API_CODE:-000}"
    API_BODY=$(cat "$tmp" 2>/dev/null || true)
    rm -f -- "$tmp"
}

current_state() {
    local state
    api GET status/current
    if [[ "$API_CODE" != "200" ]]; then
        log ERROR "查询状态失败 HTTP $API_CODE:$API_BODY"
        echo "未知"
        return 0
    fi
    state=$(printf '%s' "$API_BODY" | awk -F'"' '
        { for (i = 1; i <= NF; i++) if ($i == "status") { print $(i + 2); exit } }
    ')
    echo "${state:-未知}"
}

do_action() {   # $1=start|shutdown  $2=中文动作名
    api POST "status/$1"
    if [[ "$API_CODE" == "200" ]]; then
        log INFO "$2 已提交:$API_BODY"
    else
        log ERROR "$2 失败 HTTP $API_CODE:$API_BODY"
        return 1
    fi
}

# 同一时间只允许一个动作实例,避免连按并发
if [[ "$ACTION" != "status" ]]; then
    LOCK_FILE="${FLIRC_LOCK_FILE:-/run/flirc-remote-power.lock}"
    exec 9>"$LOCK_FILE" || { echo "无法打开锁文件: $LOCK_FILE" >&2; exit 1; }
    if ! flock -n 9; then
        log WARN "已有实例在运行,忽略本次触发"
        exit 0
    fi
fi

STATE=$(current_state)

case "$ACTION" in
    status)
        echo "VM $VM_ID 状态: $STATE"
        exit 0
        ;;
    start)
        if [[ "$STATE" == "running" ]]; then log INFO "已在运行,忽略"; exit 0; fi
        if [[ "$STATE" != "stopped" ]]; then
            log ERROR "VM $VM_ID 状态未知($STATE),未执行启动"
            echo "VM $VM_ID 状态未知: $STATE" >&2
            exit 1
        fi
        do_action start 启动
        ;;
    stop)
        if [[ "$STATE" == "stopped" ]]; then log INFO "已停止,忽略"; exit 0; fi
        if [[ "$STATE" != "running" ]]; then
            log ERROR "VM $VM_ID 状态未知($STATE),未执行关机"
            echo "VM $VM_ID 状态未知: $STATE" >&2
            exit 1
        fi
        do_action shutdown 关机
        ;;
    toggle)
        if [[ "$STATE" == "running" ]]; then
            do_action shutdown 关机
        elif [[ "$STATE" == "stopped" ]]; then
            do_action start 启动
        else
            log ERROR "VM $VM_ID 状态异常($STATE),未动作"
            echo "VM $VM_ID 状态异常: $STATE" >&2
            exit 1
        fi
        ;;
esac
