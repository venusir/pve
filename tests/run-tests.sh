#!/usr/bin/env bash
# =============================================================================
# tests/run-tests.sh —— pve 仓库脚本测试(无外部依赖,不需要真实 PVE)
#
# 用法:
#   bash tests/run-tests.sh
#   sudo -E env "PATH=$PATH" bash tests/run-tests.sh   # 以 root 运行集成用例
#
# 说明:
#   - 纯函数/参数校验用例任何用户可跑。
#   - 涉及配置目录、qm/lspci/lsusb/curl 的 dry-run 用例需要 root(脚本会检查
#     EUID);非 root 时自动跳过并标注 SKIP。
#   - 不修改真实 /etc/pve、/root/backup、/var/log;所有临时文件在 mktemp 目录。
# =============================================================================
set -uo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPTS="$REPO_ROOT/scripts"
TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT

PASS=0 FAIL=0 SKIPPED=0 FAILED_LIST=()

# ---- 断言 -------------------------------------------------------------------
assert_eq() {
    local got="$1" want="$2"
    if [[ "$got" != "$want" ]]; then
        echo "  期望: [$want]"
        echo "  实际: [$got]"
        return 1
    fi
}

assert_contains() {
    local hay="$1" needle="$2"
    if [[ "$hay" != *"$needle"* ]]; then
        echo "  输出未包含: [$needle]"
        echo "  输出: $hay"
        return 1
    fi
}

assert_fail() {
    if "$@" >/dev/null 2>&1; then
        echo "  预期失败但实际成功: $*"
        return 1
    fi
}

run_out() {   # 执行并捕获 stdout+stderr,要求成功
    local out rc
    out=$("$@" 2>&1) && rc=0 || rc=$?
    if [[ $rc -ne 0 ]]; then
        echo "  命令失败(rc=$rc): $*"
        echo "  输出: $out"
        return 1
    fi
    printf '%s' "$out"
}

# ---- 纯函数库测试 ------------------------------------------------------------
test_pci_lib() {
    # shellcheck source=/dev/null
    source "$SCRIPTS/lib/pci.sh"
    assert_eq "$(norm_bdf 03:00.0)" "0000:03:00.0"
    assert_eq "$(norm_bdf 0000:0A:00.1)" "0000:0a:00.1"
    assert_eq "$(norm_bdf 0000:03:00)" "0000:03:00"
    assert_eq "$(slot_of 03:00.0)" "0000:03:00"
    assert_eq "$(slot_of 0000:03:00.1)" "0000:03:00"
    is_slot_only "0000:03:00"
    is_slot_only "03:00"
    if is_slot_only "0000:03:00.0"; then echo "is_slot_only 误判带功能号地址"; return 1; fi
    addr_matches "0000:03:00" "0000:03:00.1"
    addr_matches "03:00.0" "0000:03:00.0"
    if addr_matches "0000:03:00.0" "0000:03:00.1"; then echo "addr_matches 误匹配不同功能号"; return 1; fi
    if addr_matches "0000:03:00" "0000:03:01.0"; then echo "addr_matches 误匹配不同槽位"; return 1; fi
    assert_eq "$(line_entry_norm 'hostpci0: 0000:03:00.0,pcie=1,x-vga=1')" "0000:03:00.0"
    assert_eq "$(line_entry_norm 'hostpci0: 03:00,pcie=1')" "0000:03:00"
    assert_eq "$(preserve_pci_opts '0000:03:00,pcie=1,x-vga=1,romfile=foo.rom')" "romfile=foo.rom"
    assert_eq "$(preserve_pci_opts '0000:03:00,pcie=1')" ""
    assert_eq "$(append_preserved_opts '0000:03:00,pcie=1' 'romfile=foo.rom')" "0000:03:00,pcie=1,romfile=foo.rom"
    assert_eq "$(append_preserved_opts '0000:03:00,pcie=1,romfile=foo.rom' 'romfile=foo.rom')" "0000:03:00,pcie=1,romfile=foo.rom"
    assert_eq "$(append_preserved_opts '0000:03:00,pcie=1' '')" "0000:03:00,pcie=1"
}

test_common_lib() {
    # shellcheck source=/dev/null
    source "$SCRIPTS/lib/common.sh"
    is_positive_int 100
    if is_positive_int 010; then echo "is_positive_int 允许前导零"; return 1; fi
    if is_positive_int 0; then echo "is_positive_int 允许 0"; return 1; fi
    if is_positive_int abc; then echo "is_positive_int 允许非数字"; return 1; fi

    local dir="$TMP/common-lib" conf_dir
    conf_dir="$dir/qemu"
    mkdir -p "$conf_dir"
    printf 'name: testvm\nmemory: 4096\n' > "$conf_dir/100.conf"
    printf 'name: othervm\n' > "$conf_dir/200.conf"
    PVE_QEMU_CONF_DIR="$conf_dir" PVE_NODES_DIR="$dir/nodes" PVE_BACKUP_DIR="$dir/backup" \
        VMID=100 CONF="$conf_dir/100.conf"
    export PVE_QEMU_CONF_DIR PVE_NODES_DIR PVE_BACKUP_DIR
    local old_vmid="$VMID" old_conf="$CONF" old_backup="${BACKUP:-}"
    VMID=100; CONF="$conf_dir/100.conf"
    load_vm_context
    assert_eq "$VM_NAME" "testvm"
    check_expected_name
    EXPECT_NAME=wrong
    if ( check_expected_name ) >/dev/null 2>&1; then echo "check_expected_name 未拦截不匹配"; return 1; fi
    EXPECT_NAME=testvm; export EXPECT_NAME
    check_expected_name
    DRY_RUN=1
    require_vm_stopped
    DRY_RUN=0; export DRY_RUN
    backup_conf test
    [[ -f "$BACKUP" ]] || { echo "backup_conf 未生成备份"; return 1; }
    cmp -s "$CONF" "$BACKUP" || { echo "备份内容不一致"; return 1; }
    assert_eq "${BACKUP#"$PVE_BACKUP_DIR"/}" "$(basename "$BACKUP")"
    local others
    others=$(other_vm_confs)
    assert_eq "$others" "$conf_dir/200.conf"
    VMID="$old_vmid"; CONF="$old_conf"; BACKUP="$old_backup"
}

test_store_lib() {
    local bin="$TMP/store-bin"
    mkdir -p "$bin"
    cat > "$bin/pvesm" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "path" ]]; then
    [[ -n "${MOCK_STORE_PATH:-}" ]] && printf '%s\n' "$MOCK_STORE_PATH"
    exit 0
fi
if [[ "$1" == "status" ]]; then
    [[ -n "${MOCK_PVESM_STATUS:-}" ]] && printf '%s\n' "$MOCK_PVESM_STATUS"
    exit 0
fi
exit 0
EOF
    chmod +x "$bin/pvesm"
    # shellcheck source=/dev/null
    source "$SCRIPTS/lib/store.sh"
    local path="$bin:$PATH"
    assert_eq "$(PATH="$path" MOCK_STORE_PATH=/srv/data/template/iso/__bazzite_probe__.iso resolve_store_path data)" "/srv/data"
    assert_eq "$(PATH="$path" MOCK_PVESM_STATUS='' resolve_store_path local)" "/var/lib/vz"
    local rows
    rows=$(PATH="$path" MOCK_PVESM_STATUS=$'Name Type Status Total Used Available %\nlocal-lvm lvmthin active 100 1 99 1%\nlocal dir active 10 1 9 1%\nslow dir inactive 10 1 9 1%' pvesm_active_rows images)
    # pvesm_active_rows 每行输出 <name>\t<type>,且过滤 inactive
    if [[ "$rows" != *$'local-lvm\tlvmthin'* || "$rows" != *$'local\tdir'* ]]; then
        echo "pvesm_active_rows 输出不符: [$rows]"
        return 1
    fi
    if [[ "$rows" == *slow* ]]; then echo "pvesm_active_rows 未过滤 inactive"; return 1; fi
}

# ---- CLI 与参数校验(不需要 root) --------------------------------------------
test_help() {
    local s out
    for s in "$SCRIPTS"/*.sh; do
        out=$(run_out bash "$s" --help) || return 1
        [[ -n "$out" ]] || { echo "$s --help 无输出"; return 1; }
    done
}

test_validation() {
    assert_fail bash "$SCRIPTS/attach-usb.sh" --vmid abc --vidpid 045e:02fe
    assert_fail bash "$SCRIPTS/attach-usb.sh" --vmid 100 --vidpid xyz
    assert_fail bash "$SCRIPTS/attach-gpu.sh" --vmid 100 --audio-id xyz
    assert_fail bash "$SCRIPTS/attach-all.sh" --vmid 99 --expect-name x
    assert_fail bash "$SCRIPTS/win10-11-deploy.sh" --vmid 99
    assert_fail bash "$SCRIPTS/win11-htpc-deploy.sh" --vmid 99
    assert_fail bash "$SCRIPTS/bazzite-download.sh" --dest relative/path --dry-run
    local out
    out=$(bash "$SCRIPTS/attach-usb.sh" --vmid abc --vidpid 045e:02fe 2>&1 || true)
    assert_contains "$out" "--vmid 必须是正整数"
}

test_flirc_cli() {
    local s="$SCRIPTS/flirc-remote-power.sh"
    # 无配置或占位符 Secret 必须拒绝
    assert_fail env FLIRC_CONFIG="$TMP/no-such.conf" bash "$s" status
    local cfg="$TMP/flirc-placeholder.conf"
    printf 'VM_ID=100\nTOKEN_ID="flirc@pve!remote"\nSECRET="xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"\n' > "$cfg"
    assert_fail env FLIRC_CONFIG="$cfg" bash "$s" status
    local out
    out=$(env FLIRC_CONFIG="$cfg" bash "$s" status 2>&1 || true)
    assert_contains "$out" "SECRET 未填写"
    # 不支持的参数
    assert_fail bash "$s" bogus
}

# ---- root 集成用例(mock qm/lspci/lsusb/curl/pvesm) --------------------------
setup_mocks() {
    export MOCKBIN="$TMP/mockbin"
    export PVE_QEMU_CONF_DIR="$TMP/qemu" PVE_NODES_DIR="$TMP/nodes" PVE_BACKUP_DIR="$TMP/backup"
    export MOCK_CURL_LOG="$TMP/curl.log"
    mkdir -p "$MOCKBIN" "$PVE_QEMU_CONF_DIR" "$PVE_NODES_DIR/node1/qemu-server"
    printf 'name: testvm\nmemory: 4096\n' > "$PVE_QEMU_CONF_DIR/100.conf"
    cat > "$MOCKBIN/qm" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    status) echo "status: ${MOCK_QM_STATUS:-stopped}" ;;
    config) cat "$PVE_QEMU_CONF_DIR/${2:-$VMID}.conf" ;;
    list)   echo "      VMID NAME                 STATUS     MEM(MB)    BOOTDISK(GB) PID"
                echo "       100 testvm               stopped        4096              32.00 0" ;;
    *)      echo "mock qm: $*" >> "${MOCK_QM_LOG:-/dev/null}"; exit 0 ;;
esac
EOF
    cat > "$MOCKBIN/lspci" <<'EOF'
#!/usr/bin/env bash
args="$*"
case "$args" in
    *"-nnk -s 0000:03:00.0"*) echo "Kernel driver in use: vfio-pci" ;;
    *"-nnk -s 0000:03:00.1"*) echo "Kernel driver in use: vfio-pci" ;;
    *"-nn -s 0000:03:00.0"*) echo "0000:03:00.0 [0300]: VGA controller" ;;
    *"-nn -s 0000:03:00.1"*) echo "0000:03:00.1 [0403]: Audio device" ;;
    *"-s 0000:03:00.1"*) echo "0000:03:00.1 Audio device" ;;
    *) exit 0 ;;
esac
EOF
    cat > "$MOCKBIN/lsusb" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    cat > "$MOCKBIN/pvesm" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "path" ]]; then
    printf '%s\n' "/srv/store/template/iso/__bazzite_probe__.iso"
    exit 0
fi
if [[ "$1" == "status" ]]; then
    printf '%s\n' "Name Type Status Total Used Available %"
    printf '%s\n' "local dir active 100 1 99 1%"
    printf '%s\n' "local-lvm lvmthin active 100 1 99 1%"
    exit 0
fi
exit 0
EOF
    cat > "$MOCKBIN/curl" <<'EOF'
#!/usr/bin/env bash
out=""; url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --output) out="$2"; shift 2 ;;
        --write-out|--request|--header|--connect-timeout|--max-time) shift 2 ;;
        --silent|--show-error|--insecure) shift ;;
        *) url="$1"; shift ;;
    esac
done
if [[ "$url" == */status/current ]]; then
    body="${MOCK_CURL_STATUS_BODY:-}"
    [[ -z "$body" ]] && body='{"data":{"status":"stopped"}}'
else
    body="${MOCK_CURL_BODY:-}"
    [[ -z "$body" ]] && body='{"data":"UPID:node1:0001:0002:0003:qmstart:100:root@pam:"}'
fi
[[ -n "$out" ]] && printf '%s' "$body" > "$out"
echo "$* $url" >> "${MOCK_CURL_LOG:-/dev/null}"
printf '%s' "${MOCK_CURL_CODE:-200}"
EOF
    chmod +x "$MOCKBIN"/*
    export PATH="$MOCKBIN:$PATH"
}

test_dry_run_attach() {
    setup_mocks
    local out before
    before=$(cat "$PVE_QEMU_CONF_DIR/100.conf")

    out=$(run_out bash "$SCRIPTS/attach-gpu.sh" --vmid 100 --gpu 0000:03:00.0 --audio-addr 0000:03:00.1 \
        --expect-name testvm --dry-run) || return 1
    assert_contains "$out" "hostpci0 = 0000:03:00,pcie=1,x-vga=1"
    assert_contains "$out" "dry-run"

    out=$(run_out bash "$SCRIPTS/attach-usb.sh" --vmid 100 --vidpid 045e:02fe \
        --expect-name testvm --dry-run) || return 1
    assert_contains "$out" "usb0 = host=045e:02fe"

    out=$(run_out bash "$SCRIPTS/attach-all.sh" --vmid 100 --gpu 0000:03:00.0 --audio-addr 0000:03:00.1 \
        --skip-usb --skip-disk --expect-name testvm --dry-run) || return 1
    assert_contains "$out" "预检"
    assert_eq "$(cat "$PVE_QEMU_CONF_DIR/100.conf")" "$before"

    # --yes 必须带 --expect-name
    assert_fail bash "$SCRIPTS/attach-all.sh" --vmid 100 --yes --skip-gpu --skip-usb --skip-disk --dry-run

    # 其他 VM 已占用同一显卡时必须拒绝
    printf 'name: othervm\nhostpci0: 0000:03:00,pcie=1\n' > "$PVE_QEMU_CONF_DIR/200.conf"
    local err
    err=$(bash "$SCRIPTS/attach-gpu.sh" --vmid 100 --gpu 0000:03:00.0 --audio-addr 0000:03:00.1 \
        --expect-name testvm --dry-run 2>&1 || true)
    assert_contains "$err" "已被其他 VM 使用"
    rm -f "$PVE_QEMU_CONF_DIR/200.conf"
    # 期望名称不匹配
    assert_fail bash "$SCRIPTS/attach-usb.sh" --vmid 100 --vidpid 045e:02fe --expect-name wrong --dry-run
}

test_flirc_mock() {
    setup_mocks
    local cfg="$TMP/flirc.conf" log="$TMP/flirc.log" lock="$TMP/flirc.lock" s="$SCRIPTS/flirc-remote-power.sh"
    printf 'VM_ID=100\nPVE_HOST=127.0.0.1\nNODE_NAME=node1\nTOKEN_ID="flirc@pve!remote"\nSECRET="11111111-2222-3333-4444-555555555555"\n' > "$cfg"
    local out
    out=$(env FLIRC_CONFIG="$cfg" FLIRC_LOG_FILE="$log" FLIRC_LOCK_FILE="$lock" \
        bash "$s" status) || return 1
    assert_eq "$out" "VM 100 状态: stopped"
    : > "$MOCK_CURL_LOG"
    out=$(env FLIRC_CONFIG="$cfg" FLIRC_LOG_FILE="$log" FLIRC_LOCK_FILE="$lock" \
        bash "$s" toggle) || return 1
    [[ -s "$MOCK_CURL_LOG" ]] || { echo "toggle 未调用 curl"; return 1; }
    grep -q 'status/start' "$MOCK_CURL_LOG" || { echo "toggle 未调用 status/start"; cat "$MOCK_CURL_LOG"; return 1; }
    grep -q '启动 已提交' "$log" || { echo "日志未记录启动"; cat "$log"; return 1; }
    # 状态未知时不动作
    : > "$MOCK_CURL_LOG"
    local rc=0
    env FLIRC_CONFIG="$cfg" FLIRC_LOG_FILE="$log" FLIRC_LOCK_FILE="$lock" \
        MOCK_CURL_STATUS_BODY='{"data":{"status":"paused"}}' bash "$s" toggle >/dev/null 2>&1 || rc=$?
    [[ $rc -eq 1 ]] || { echo "状态异常时 toggle 应退出 1,实际 $rc"; return 1; }
    if grep -qE 'status/(start|shutdown)' "$MOCK_CURL_LOG"; then
        echo "状态异常时仍调用了写操作"; cat "$MOCK_CURL_LOG"; return 1
    fi
}

test_doctor() {
    setup_mocks
    local out
    out=$(run_out bash "$SCRIPTS/doctor.sh" --vmid 100 --backup-dir "$TMP/backup") || return 1
    assert_contains "$out" "体检结果: 失败 0 项"
}

# ---- 执行 -------------------------------------------------------------------
ROOT_TESTS=(test_dry_run_attach test_flirc_mock test_doctor)
for t in \
    test_pci_lib \
    test_common_lib \
    test_store_lib \
    test_help \
    test_validation \
    test_flirc_cli \
    test_dry_run_attach \
    test_flirc_mock \
    test_doctor
do
    echo "== $t"
    if [[ $EUID -ne 0 && " ${ROOT_TESTS[*]} " == *" $t "* ]]; then
        echo "  SKIP(需要 root 才能使用隔离的 PVE_QEMU_CONF_DIR)"
        SKIPPED=$((SKIPPED + 1))
        continue
    fi
    if ( set -euo pipefail; "$t" ); then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1)); FAILED_LIST+=("$t")
    fi
done

echo
echo "结果: 通过 $PASS,失败 $FAIL,跳过 $SKIPPED"
if [[ ${#FAILED_LIST[@]} -gt 0 ]]; then
    echo "失败用例: ${FAILED_LIST[*]}"
    exit 1
fi
