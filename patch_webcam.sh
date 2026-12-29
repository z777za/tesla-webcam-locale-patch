#!/bin/sh
set -eu

# Tesla MCU3 (r211 / 2026.2.11 / AMD Ryzen x86-64) P12 远程实时摄像头无损补丁脚本
# 补丁范围：仅远程实时摄像头（3 文件 15 点，共 67 字节等长替换）
# 纯 POSIX /bin/sh：不挂载根分区可写、不动 /usr 原件、不改任何 DataValue/ConfigValue
# 用法：sh patch_webcam.sh              （交互菜单 1 修改 / 2 还原 / 3 还原并清理 / 4 只读体检）
#       sh patch_webcam.sh 1 | apply    （全套修改流程）
#       sh patch_webcam.sh 2 | revert   （全套还原流程，保留副本）
#       sh patch_webcam.sh 3 | clean    （全套还原并删除副本）
#       sh patch_webcam.sh 4 | status   （纯只读状态体检）
# 提示：需要纯内存零残留模式可用 PATCH_DIR=/tmp/car-menu sh patch_webcam.sh 1

PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/tesla/bin:/usr/tesla/UI/bin"
export PATH

PATCH_DIR="${PATCH_DIR:-/var/car-menu}"

GUI_LIB="/usr/tesla/UI/lib/libQtCarGUI.so.1.0.0"
VAPI_LIB="/usr/tesla/UI/lib/libQtCarVAPI.so.1.0.0"
SRV_BIN="/usr/tesla/UI/bin/QtCarServer"

# P12 2026.2.11 基线（精确大小 + 原厂/补丁 SHA-256）
P12_GUI_SIZE="77012104"
P12_GUI_ORIG_SHA="617b909e03160bc00c3cc45a8463d74581f68053bcf5fbe64e108b234293e8ae"
P12_GUI_PATCH_SHA="e3f93941a133a3bb7496b4230bd7706eb3474a29be3a9cc1adba4917022e604b"

P12_VAPI_SIZE="15243008"
P12_VAPI_ORIG_SHA="ad20aa76dc44a8e0d73cf92fec5553994d5d2c0f61da09f23468e829327f3bc1"
P12_VAPI_PATCH_SHA="7d086a86aeaed23fa5949452f3680607bbc381e490ccbf02995cea4d3748579b"

P12_SRV_SIZE="24895720"
P12_SRV_ORIG_SHA="d8edbe6c73f59e4ef3f9233fe0d341ff4a83d245be94674713d115d8583792ee"
P12_SRV_PATCH_SHA="2cfa7743a8f40126fcd32f9badfa0061d3af887c9b1a67e5af941c4cc68cb76c"

# P12 2026.2.11 全部 15 个补丁点（编号 目标 偏移 原厂字节 补丁字节 符号）
P12_POINTS='
1  GUI    59454320 55534883ec28 b001c3909090 hasWebcamCapabilities
2  GUI    59416519 7527         eb27         hasMobileDashcamViewer
3  GUI    59454624 4883ec08     b001c390     hasWebcamFeature
4  GUI    59454688 55534883ec38 b001c3909090 webcamEnabled
5  GUI    59416592 55534883ec38 b001c3909090 mobileDashcamViewerEnabled
6  VAPI   6480880  55534883ec28 b001c3909090 hasWebcamCapabilities
7  VAPI   6443079  7527         eb27         hasMobileDashcamViewer
8  VAPI   6481184  4883ec08     b001c390     hasWebcamFeature
9  VAPI   6481248  55534883ec38 b001c3909090 webcamEnabled
10 VAPI   6443152  55534883ec38 b001c3909090 mobileDashcamViewerEnabled
11 Server 13090832 55534883ec28 b001c3909090 hasWebcamCapabilities
12 Server 13091248 415455534883 b001c3909090 hasWebcamFeature
13 Server 13091488 5553488d3557 b001c3909090 webcamEnabled
14 Server 13048071 7527         eb27         hasMobileDashcamViewer
15 Server 13048224 5553488d35f7 b001c3909090 mobileDashcamViewerEnabled
'

BYTE_ENGINE=""
OD_HAS_SEEK=0
STAGE_FILES=""
STAGE_IS_BASELINE=0
BIND_MOUNTED_LIST=""
P_TOTAL=0
P_ORIG=0
P_PATCHED=0
P_BAD=0
CR="$(printf '\r')"
TAB="$(printf '\t')"

trim() {
    _s="$1"
    while :; do
        case "$_s" in *"$CR") _s="${_s%"$CR"}" ;; *) break ;; esac
    done
    while :; do
        case "$_s" in ' '*|"$TAB"*) _s="${_s#?}" ;; *) break ;; esac
    done
    while :; do
        case "$_s" in *' '|*"$TAB") _s="${_s%?}" ;; *) break ;; esac
    done
    printf '%s' "$_s"
}

# 将连续偶数位十六进制串转为 POSIX printf 八进制转义序列
hex_to_oct() {
    _hex="$1"
    if [ "$(( ${#_hex} % 2 ))" -ne 0 ] || [ -z "$_hex" ]; then
        echo "错误: 非法十六进制串: $_hex" >&2
        exit 1
    fi
    _out=""
    while [ -n "$_hex" ]; do
        _rest="${_hex#??}"
        _byte="${_hex%"$_rest"}"
        _out="${_out}$(printf '\\%03o' "$(( 0x$_byte ))")"
        _hex="$_rest"
    done
    printf '%s' "$_out"
}

init_env() {
    for _t in id mkdir cp mv rm chmod mount umount sync grep; do
        if ! command -v "$_t" >/dev/null 2>&1; then
            echo "错误: 缺少必需工具: $_t" >&2
            exit 1
        fi
    done

    if command -v od >/dev/null 2>&1 && od -An -tx1 -j 0 -N 1 /bin/sh >/dev/null 2>&1; then
        OD_HAS_SEEK=1
    fi

    if command -v python3 >/dev/null 2>&1 && python3 -c 'import os' >/dev/null 2>&1; then
        BYTE_ENGINE="python3"
    elif command -v dd >/dev/null 2>&1 && command -v od >/dev/null 2>&1; then
        BYTE_ENGINE="dd"
    else
        echo "错误: 既无 python3 也缺少 dd/od，无法读写二进制。" >&2
        exit 1
    fi

    # 若默认路径不存在 QtCarServer，尝试动态查找
    if [ ! -f "$SRV_BIN" ] && command -v find >/dev/null 2>&1; then
        _found="$(find /usr/tesla -name QtCarServer -type f 2>/dev/null | { IFS= read -r _f && printf '%s' "$_f"; } || true)"
        [ -n "$_found" ] && SRV_BIN="$_found"
    fi

    GUI_PATCH="$PATCH_DIR/libGUI.patch"
    VAPI_PATCH="$PATCH_DIR/libVAPI.patch"
    SRV_PATCH="$PATCH_DIR/QtCarServer.patch"

    GUI_STAGE="${GUI_PATCH}.tmp.$$"
    VAPI_STAGE="${VAPI_PATCH}.tmp.$$"
    SRV_STAGE="${SRV_PATCH}.tmp.$$"
}

get_file_size() {
    if [ "$BYTE_ENGINE" = "python3" ]; then
        python3 -c 'import os, sys; print(os.path.getsize(sys.argv[1]))' "$1"
    elif command -v stat >/dev/null 2>&1; then
        stat -c '%s' "$1" 2>/dev/null || wc -c < "$1"
    else
        wc -c < "$1"
    fi
}

get_file_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" 2>/dev/null | { read -r _h _r && printf '%s' "$_h"; } || true
    elif [ "$BYTE_ENGINE" = "python3" ]; then
        python3 - "$1" <<'PYEOF'
import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], "rb") as f:
    for c in iter(lambda: f.read(1048576), b""):
        h.update(c)
print(h.hexdigest())
PYEOF
    fi
}

check_disk_space() {
    _dir="$1"; _need_kb="$2"
    _avail_kb=""
    if [ "$BYTE_ENGINE" = "python3" ]; then
        _avail_kb="$(python3 -c 'import os,sys; s=os.statvfs(sys.argv[1]); print((s.f_bavail*s.f_frsize)//1024)' "$_dir" 2>/dev/null || true)"
    elif command -v df >/dev/null 2>&1; then
        _avail_kb="$(df -Pk "$_dir" 2>/dev/null | {
            IFS= read -r _hdr || exit 0
            read -r _fs _blk _used _avail _cap _mnt || exit 0
            printf '%s' "$_avail"
        })"
    fi
    case "$_avail_kb" in
        ''|*[!0-9]*)
            echo "  [提示] 无法检测 $_dir 可用空间，跳过空间检查。"
            return 0
            ;;
    esac
    if [ "$_avail_kb" -lt "$_need_kb" ]; then
        echo "错误: $_dir 所在分区可用空间不足 (可用=$(( _avail_kb / 1024 )) MiB, 至少需要=$(( _need_kb / 1024 )) MiB)！" >&2
        exit 1
    fi
    echo "  [空间 OK] $_dir 可用 $(( _avail_kb / 1024 )) MiB"
}

read_hex() {
    _p="$1"; _off="$2"; _cnt="$3"
    if [ "$BYTE_ENGINE" = "python3" ]; then
        python3 - "$_p" "$_off" "$_cnt" <<'PYEOF'
import sys
with open(sys.argv[1], "rb") as f:
    f.seek(int(sys.argv[2]))
    print(f.read(int(sys.argv[3])).hex())
PYEOF
    elif [ "$OD_HAS_SEEK" -eq 1 ]; then
        _raw="$(od -An -tx1 -j "$_off" -N "$_cnt" "$_p" 2>/dev/null)"
        _out=""
        for _b in $_raw; do _out="${_out}${_b}"; done
        printf '%s' "$_out"
    else
        _raw="$(dd if="$_p" bs=1 skip="$_off" count="$_cnt" 2>/dev/null | od -An -tx1)"
        _out=""
        for _b in $_raw; do _out="${_out}${_b}"; done
        printf '%s' "$_out"
    fi
}

write_hex() {
    _wh_p="$1"; _wh_off="$2"; _wh_hex="$3"
    if [ "$BYTE_ENGINE" = "python3" ]; then
        python3 - "$_wh_p" "$_wh_off" "$_wh_hex" <<'PYEOF'
import os, sys
with open(sys.argv[1], "r+b") as f:
    f.seek(int(sys.argv[2]))
    f.write(bytes.fromhex(sys.argv[3]))
    f.flush()
    os.fsync(f.fileno())
PYEOF
    else
        _wh_oct="$(hex_to_oct "$_wh_hex")"
        printf "$_wh_oct" | dd of="$_wh_p" bs=1 seek="$_wh_off" conv=notrunc 2>/dev/null
    fi
}

get_mount_opts() {
    _t="$1"; _opts=""
    if [ -r /proc/mounts ]; then
        while read -r _d _m _fs _o _r; do
            [ "$_m" = "$_t" ] && _opts="$_o"
        done < /proc/mounts
    fi
    printf '%s' "$_opts"
}

is_mounted() {
    [ -n "$(get_mount_opts "$1")" ]
}

mount_has_noexec() {
    case ",$(get_mount_opts "$1")," in
        *,noexec,*) return 0 ;;
        *) return 1 ;;
    esac
}

umount_all() {
    _ua_target="$1"
    _ua_tries=0
    while is_mounted "$_ua_target" && [ "$_ua_tries" -lt 10 ]; do
        umount -l "$_ua_target" 2>/dev/null || break
        _ua_tries="$(( _ua_tries + 1 ))"
    done
    if is_mounted "$_ua_target"; then
        echo "错误: 无法彻底卸载 $_ua_target（可能存在异常叠挂）！" >&2
        return 1
    fi
    return 0
}

cleanup_on_abort() {
    if [ -n "$STAGE_FILES" ]; then
        for _sf in $STAGE_FILES; do
            rm -f "$_sf" 2>/dev/null || true
        done
        STAGE_FILES=""
    fi
    if [ -n "$BIND_MOUNTED_LIST" ]; then
        echo "  [自动回滚] 挂载或校验失败，正在卸载本次已挂载项..." >&2
        for _t in $BIND_MOUNTED_LIST; do
            umount_all "$_t" 2>/dev/null || true
            echo "  [已卸载] $_t" >&2
        done
        BIND_MOUNTED_LIST=""
    fi
}

check_one_file() {
    _name="$1"; _path="$2"; _exp_sz="$3"; _orig_sha="$4"; _patch_sha="$5"
    if [ ! -f "$_path" ]; then
        echo "错误: 文件不存在: $_path" >&2
        exit 1
    fi
    _magic="$(read_hex "$_path" 0 4)"
    _cls="$(read_hex "$_path" 4 2)"
    _mach="$(read_hex "$_path" 18 2)"
    if [ "$_magic" != "7f454c46" ] || [ "$_cls" != "0201" ] || [ "$_mach" != "3e00" ]; then
        echo "错误: 非 x86-64 ELF64 文件: $_path" >&2
        exit 1
    fi
    _sz="$(trim "$(get_file_size "$_path")")"
    if [ "$_sz" != "$_exp_sz" ]; then
        echo "错误: $_name 文件大小不匹配 (实际=$_sz, 期望 2026.2.11=$_exp_sz)，中止操作！" >&2
        exit 1
    fi
    _sha="$(get_file_sha256 "$_path")"
    _tag="其他/叠加"
    [ "$_sha" = "$_orig_sha" ]  && _tag="2026.2.11 原厂"
    [ "$_sha" = "$_patch_sha" ] && _tag="2026.2.11 补丁基线"
    printf "  [OK] %-6s (%s B) [%s]\n" "$_name" "$_sz" "$_tag"
}

tag_to_path() {
    case "$1" in
        GUI)    printf '%s' "$GUI_LIB" ;;
        VAPI)   printf '%s' "$VAPI_LIB" ;;
        Server) printf '%s' "$SRV_BIN" ;;
    esac
}

tag_to_stage() {
    case "$1" in
        GUI)    printf '%s' "$GUI_STAGE" ;;
        VAPI)   printf '%s' "$VAPI_STAGE" ;;
        Server) printf '%s' "$SRV_STAGE" ;;
    esac
}

# 校验全部 15 个点（任一点既非原厂又非补丁则立即报错中止）
inspect_points() {
    P_TOTAL=0; P_ORIG=0; P_PATCHED=0; P_BAD=0
    while read -r _id _tag _off _orig _patch _sym; do
        [ -n "${_id:-}" ] || continue
        P_TOTAL="$(( P_TOTAL + 1 ))"
        _p="$(tag_to_path "$_tag")"
        _len="$(( ${#_orig} / 2 ))"
        _cur="$(read_hex "$_p" "$_off" "$_len")"
        if [ "$_cur" = "$_orig" ]; then
            P_ORIG="$(( P_ORIG + 1 ))"
        elif [ "$_cur" = "$_patch" ]; then
            P_PATCHED="$(( P_PATCHED + 1 ))"
        else
            P_BAD="$(( P_BAD + 1 ))"
            printf "  [不匹配!] #%02d %-6s @ %-8s %-26s 实际=%s (期望=%s)\n" "$_id" "$_tag" "$_off" "$_sym" "$_cur" "$_orig" >&2
        fi
    done <<EOF
$P12_POINTS
EOF
    echo "  ${P_TOTAL} 点校验: 原厂=$P_ORIG | 已补丁=$P_PATCHED | 不匹配=$P_BAD"
    if [ "$P_BAD" -ne 0 ]; then
        echo "错误: 存在不匹配补丁点，固件版本不符，已中止（未对系统做任何修改）！" >&2
        exit 1
    fi
}

# 复制到同分区临时新文件（避免原地修改正在被 mmap 挂载的副本）
# 同时通过全局 STAGE_IS_BASELINE 标记是否源自原厂/纯基线，供补丁后整文件 SHA-256 强校验使用
prepare_stage() {
    _src="$1"; _dst="$2"; _stg="$3"; _orig_sha="$4"; _patch_sha="$5"
    _base="$_src"
    _mode="新建副本"
    if [ -f "$_dst" ]; then
        _ssz="$(trim "$(get_file_size "$_src")")"
        _dsz="$(trim "$(get_file_size "$_dst")")"
        if [ "$_ssz" != "$_dsz" ]; then
            echo "错误: 已有副本 $_dst 大小 ($_dsz) 与当前原件 ($_ssz) 不符，请先删除旧副本后重试！" >&2
            exit 1
        fi
        _base="$_dst"
        _mode="复用叠加"
    fi
    _bsha="$(get_file_sha256 "$_base")"
    STAGE_IS_BASELINE=0
    if [ -n "$_bsha" ] && { [ "$_bsha" = "$_orig_sha" ] || [ "$_bsha" = "$_patch_sha" ]; }; then
        STAGE_IS_BASELINE=1
    fi
    STAGE_FILES="$STAGE_FILES $_stg"
    cp -f "$_base" "$_stg"
    chmod 755 "$_stg"
    echo "  [${_mode} -> 临时文件] $_stg"
}

verify_staged_sha() {
    _vs_name="$1"; _vs_stg="$2"; _vs_exp="$3"; _vs_strict="$4"
    _vs_sha="$(get_file_sha256 "$_vs_stg")"
    if [ -z "$_vs_sha" ]; then
        echo "  [提示] $_vs_name 跳过整文件 SHA-256 校验（未找到校验工具）"
        return 0
    fi
    if [ "$_vs_sha" = "$_vs_exp" ]; then
        printf "  [SHA OK] %-6s 整文件 SHA-256 严格匹配 2026.2.11 补丁基线\n" "$_vs_name"
    elif [ "$_vs_strict" -eq 1 ]; then
        echo "错误: $_vs_name 补丁后整文件 SHA-256 不匹配（中止挂载，自动清理临时文件）！" >&2
        echo "  实际: $_vs_sha" >&2
        echo "  期望: $_vs_exp" >&2
        exit 1
    else
        printf "  [SHA 叠加] %-6s 整文件 SHA-256=%s (基于已有副本叠加)\n" "$_vs_name" "$_vs_sha"
    fi
}

check_diagnostics() {
    # 1. 内核 xpin 状态（只读）
    if [ -r /sys/kernel/security/xpin/enforce ]; then
        IFS= read -r _xpin < /sys/kernel/security/xpin/enforce 2>/dev/null || _xpin=""
        _xpin="$(trim "$_xpin")"
        if [ "$_xpin" = "1" ]; then
            echo "  [警告] 内核 xpin/enforce=1，可能拦截非原厂分区的 bind 可执行文件加载！"
        else
            echo "  [xpin 只读] enforce=${_xpin:-<未知>}"
        fi
    else
        echo "  [xpin 只读] 未检测到 xpin/enforce"
    fi

    # 2. hermes-livestream 推流服务状态（只读）
    if command -v sv >/dev/null 2>&1; then
        _hl=""
        for _d in /etc/service/hermes-livestream /service/hermes-livestream /etc/sv/hermes-livestream; do
            if [ -e "$_d" ]; then _hl="$_d"; break; fi
        done
        if [ -n "$_hl" ]; then
            _hl_st="$(sv status "$_hl" 2>/dev/null || true)"
            echo "  [推流服务只读] ${_hl_st:-$_hl 状态未知}"
            case "$_hl_st" in
                down:*)
                    if [ -r /etc/sv/hermes-livestream/run ] && grep -q "is-factory-gated" /etc/sv/hermes-livestream/run 2>/dev/null; then
                        echo "  [提示] hermes-livestream 当前为 down，且 run 脚本含 is-factory-gated 门控"
                    fi
                    ;;
            esac
        fi
    fi
}

bind_one() {
    _bo_name="$1"; _bo_target="$2"; _bo_copy="$3"
    umount_all "$_bo_target"
    mount --bind "$_bo_copy" "$_bo_target"
    BIND_MOUNTED_LIST="$BIND_MOUNTED_LIST $_bo_target"

    # 优先以只读+可执行+nosuid+nodev 重挂（所有回退均严格保留 bind 标志）
    if ! mount -o remount,bind,ro,exec,nosuid,nodev "$_bo_target" 2>/dev/null; then
        if ! mount -o remount,bind,exec,nosuid,nodev "$_bo_target" 2>/dev/null; then
            mount -o remount,bind,exec "$_bo_target" 2>/dev/null || true
        fi
    fi

    if mount_has_noexec "$_bo_target"; then
        echo "错误: $_bo_target 仍带 noexec ($(get_mount_opts "$_bo_target"))，无法加载执行！" >&2
        exit 1
    fi
    _bo_csha="$(get_file_sha256 "$_bo_copy")"
    _bo_lsha="$(get_file_sha256 "$_bo_target")"
    if [ -n "$_bo_csha" ] && [ "$_bo_csha" != "$_bo_lsha" ]; then
        echo "错误: $_bo_target 挂载后 SHA256 与副本不一致！" >&2
        exit 1
    fi
    printf "  [MOUNT OK] %-6s -> %s (%s)\n" "$_bo_name" "$_bo_target" "$(get_mount_opts "$_bo_target")"
}

all_svcs_running() {
    for _as_s in $1; do
        case "$(sv status "$_as_s" 2>/dev/null || true)" in
            run:*) ;;
            *) return 1 ;;
        esac
    done
    return 0
}

restart_services() {
    _rs_expect="${1:-}"
    echo "=== 重启核心服务 (qtcar / qtcar-vehicle / qtcar-carserver) ==="
    if ! command -v sv >/dev/null 2>&1; then
        echo "  [提示] 未找到 sv 命令，请手动重启车机（reboot 或长按方向盘双滚轮）。"
        return 0
    fi
    _svcs=""
    for _name in qtcar qtcar-vehicle qtcar-carserver; do
        if [ -e "/etc/service/$_name" ]; then
            _svcs="$_svcs /etc/service/$_name"
        elif [ -e "/service/$_name" ]; then
            _svcs="$_svcs /service/$_name"
        fi
    done
    if [ -z "$_svcs" ]; then
        echo "  [提示] 未检测到 qtcar 相关 runit 服务，请手动重启车机。"
        return 0
    fi
    for _svc in $_svcs; do
        sv restart "$_svc"
        echo "  已重启: $_svc"
    done

    echo "  轮询等待服务就绪（最多 20 秒）..."
    _i=1
    while [ "$_i" -le 10 ]; do
        sleep 2
        if [ "$_i" -ge 2 ] && all_svcs_running "$_svcs"; then
            if [ "$_rs_expect" = "expect_true" ] && command -v ldvs >/dev/null 2>&1; then
                _dv_now="$(ldvs 2>/dev/null | grep "^GUI_mobileCameraAccessEnabled=" | { IFS= read -r _f && printf '%s' "$_f"; } || true)"
                case "$_dv_now" in
                    *=true*)
                        echo "  服务与摄像头状态已就绪（用时 $(( _i * 2 )) 秒）。"
                        break
                        ;;
                esac
            else
                echo "  核心服务已全部进入 run 状态（用时 $(( _i * 2 )) 秒）。"
                break
            fi
        fi
        _i="$(( _i + 1 ))"
    done

    for _svc in $_svcs; do
        sv status "$_svc" || true
    done
}

verify_status() {
    echo "=== 最终状态验证 ==="
    # 1. 进程内存映射校验
    for _proc in QtCar QtCarVehicle QtCarServer; do
        _pid=""
        if command -v pidof >/dev/null 2>&1; then
            _pid="$(pidof "$_proc" 2>/dev/null | { read -r _f _r && printf '%s' "$_f"; } || true)"
        elif command -v pgrep >/dev/null 2>&1; then
            _pid="$(pgrep -x "$_proc" 2>/dev/null | { IFS= read -r _f && printf '%s' "$_f"; } || true)"
        fi
        [ -n "$_pid" ] && [ -r "/proc/$_pid/maps" ] || continue
        for _item in libQtCarGUI.so.1.0.0 libQtCarVAPI.so.1.0.0 QtCarServer; do
            case "$_item" in
                QtCarServer) _tgt="$SRV_BIN" ;;
                *)           _tgt="/usr/tesla/UI/lib/$_item" ;;
            esac
            _rng=""
            while read -r _a _p _o _d _i _path; do
                case "${_path:-}" in *"$_item"*) _rng="$_a"; break ;; esac
            done < "/proc/$_pid/maps"
            if [ -n "$_rng" ] && [ -r "/proc/$_pid/map_files/$_rng" ]; then
                _hd="$(get_file_sha256 "$_tgt")"
                _hm="$(get_file_sha256 "/proc/$_pid/map_files/$_rng")"
                if [ -n "$_hd" ] && [ "$_hd" = "$_hm" ]; then
                    echo "  [映射一致] $_proc (PID=$_pid) -> $_item"
                elif [ -n "$_hd" ] && [ -n "$_hm" ]; then
                    echo "  [映射陈旧] $_proc (PID=$_pid) -> $_item"
                fi
            fi
        done
    done

    # 2. 只读观测 GUI_mobileCameraAccessEnabled
    if command -v ldvs >/dev/null 2>&1; then
        _line="$(ldvs 2>/dev/null | grep "^GUI_mobileCameraAccessEnabled=" | { IFS= read -r _f && printf '%s' "$_f"; } || true)"
        echo "  [DataValue 只读] ${_line:-GUI_mobileCameraAccessEnabled=<未读到>}"
    fi

    # 3. 只读诊断 xpin 与 hermes-livestream
    check_diagnostics
}

# =====================================================================
# 流程 1：全套无损修改（校验 → 临时副本打补丁 → 整文件 SHA 校验 → 原子替换 → 挂载 → 轮询验证）
# =====================================================================
run_apply() {
    echo ""
    echo ">>> 启动全套修改流程 (P12 2026.2.11 · 3 文件 15 点无损 bind) <<<"
    echo "=== 1/4 校验原厂架构、大小与全部 15 个补丁点 ==="
    check_one_file "GUI"    "$GUI_LIB"  "$P12_GUI_SIZE"  "$P12_GUI_ORIG_SHA"  "$P12_GUI_PATCH_SHA"
    check_one_file "VAPI"   "$VAPI_LIB" "$P12_VAPI_SIZE" "$P12_VAPI_ORIG_SHA" "$P12_VAPI_PATCH_SHA"
    check_one_file "Server" "$SRV_BIN"  "$P12_SRV_SIZE"  "$P12_SRV_ORIG_SHA"  "$P12_SRV_PATCH_SHA"
    inspect_points

    if [ "$P_PATCHED" -eq "$P_TOTAL" ] && [ "$P_TOTAL" -gt 0 ] \
       && is_mounted "$GUI_LIB" && is_mounted "$VAPI_LIB" && is_mounted "$SRV_BIN" \
       && ! mount_has_noexec "$GUI_LIB" && ! mount_has_noexec "$VAPI_LIB" && ! mount_has_noexec "$SRV_BIN"; then
        echo "  所有 ${P_TOTAL} 个补丁点与 bind 挂载均已生效，直接执行服务与状态检查。"
        restart_services "expect_true"
        verify_status
        echo ""
        echo "=== 完成（已生效）==="
        return 0
    fi

    echo "=== 2/4 检查空间、准备临时副本并写入 ${P_TOTAL} 个补丁点 ==="
    mkdir -p "$PATCH_DIR"
    check_disk_space "$PATCH_DIR" 153600

    STAGE_FILES=""
    BIND_MOUNTED_LIST=""
    trap 'cleanup_on_abort' EXIT INT TERM

    prepare_stage "$GUI_LIB"  "$GUI_PATCH"  "$GUI_STAGE"  "$P12_GUI_ORIG_SHA"  "$P12_GUI_PATCH_SHA";  GUI_STRICT="$STAGE_IS_BASELINE"
    prepare_stage "$VAPI_LIB" "$VAPI_PATCH" "$VAPI_STAGE" "$P12_VAPI_ORIG_SHA" "$P12_VAPI_PATCH_SHA"; VAPI_STRICT="$STAGE_IS_BASELINE"
    prepare_stage "$SRV_BIN"  "$SRV_PATCH"  "$SRV_STAGE"  "$P12_SRV_ORIG_SHA"  "$P12_SRV_PATCH_SHA";  SRV_STRICT="$STAGE_IS_BASELINE"

    while read -r _id _tag _off _orig _patch _sym; do
        [ -n "${_id:-}" ] || continue
        _stg="$(tag_to_stage "$_tag")"
        _len="$(( ${#_patch} / 2 ))"
        _bef="$(read_hex "$_stg" "$_off" "$_len")"
        if [ "$_bef" != "$_orig" ] && [ "$_bef" != "$_patch" ]; then
            echo "错误: 临时副本点位 #$_id ($_sym) 字节异常: $_bef" >&2
            exit 1
        fi
        write_hex "$_stg" "$_off" "$_patch"
        _aft="$(read_hex "$_stg" "$_off" "$_len")"
        if [ "$_aft" != "$_patch" ]; then
            echo "错误: 写入校验失败 #$_id ($_sym): 实际=$_aft 期望=$_patch" >&2
            exit 1
        fi
    done <<EOF
$P12_POINTS
EOF
    echo "  ${P_TOTAL} 个补丁点逐点校验通过，核对整文件 SHA-256..."
    verify_staged_sha "GUI"    "$GUI_STAGE"  "$P12_GUI_PATCH_SHA"  "$GUI_STRICT"
    verify_staged_sha "VAPI"   "$VAPI_STAGE" "$P12_VAPI_PATCH_SHA" "$VAPI_STRICT"
    verify_staged_sha "Server" "$SRV_STAGE"  "$P12_SRV_PATCH_SHA"  "$SRV_STRICT"

    mv -f "$GUI_STAGE"  "$GUI_PATCH"
    mv -f "$VAPI_STAGE" "$VAPI_PATCH"
    mv -f "$SRV_STAGE"  "$SRV_PATCH"
    STAGE_FILES=""

    echo "=== 3/4 执行 mount --bind 并放开 exec（失败自动回滚）==="
    bind_one "GUI"    "$GUI_LIB"  "$GUI_PATCH"
    bind_one "VAPI"   "$VAPI_LIB" "$VAPI_PATCH"
    bind_one "Server" "$SRV_BIN"  "$SRV_PATCH"
    trap - EXIT INT TERM
    BIND_MOUNTED_LIST=""
    sync

    echo "=== 4/4 重启服务并验证 ==="
    restart_services "expect_true"
    verify_status
    echo ""
    echo "=== 修改完成！手机端「实时摄像头」已就绪（重启/断电后自动回归原厂）==="
}

# =====================================================================
# 流程 2/3：全套还原（循环卸载 bind 挂载 → 重启服务 → 可选清理副本 → 验证恢复原厂）
# =====================================================================
run_restore() {
    _clean="${1:-0}"
    echo ""
    echo ">>> 启动全套还原流程 <<<"
    echo "=== 1/3 卸载 bind 挂载 ==="
    _cnt=0
    for _f in "$GUI_LIB" "$VAPI_LIB" "$SRV_BIN"; do
        if is_mounted "$_f"; then
            umount_all "$_f"
            echo "  [已卸载] $_f"
            _cnt="$(( _cnt + 1 ))"
        else
            echo "  [未挂载] $_f"
        fi
    done
    sync

    echo "=== 2/3 重启核心服务恢复原厂库 ==="
    restart_services ""

    if [ "$_clean" -eq 1 ]; then
        rm -f "$GUI_PATCH" "$VAPI_PATCH" "$SRV_PATCH"
        rmdir "$PATCH_DIR" 2>/dev/null || true
        sync
        echo "  [已清理] $PATCH_DIR 中的 3 个补丁副本已删除"
    fi

    echo "=== 3/3 验证已回到原厂状态 ==="
    check_one_file "GUI"    "$GUI_LIB"  "$P12_GUI_SIZE"  "$P12_GUI_ORIG_SHA"  "$P12_GUI_PATCH_SHA"
    check_one_file "VAPI"   "$VAPI_LIB" "$P12_VAPI_SIZE" "$P12_VAPI_ORIG_SHA" "$P12_VAPI_PATCH_SHA"
    check_one_file "Server" "$SRV_BIN"  "$P12_SRV_SIZE"  "$P12_SRV_ORIG_SHA"  "$P12_SRV_PATCH_SHA"
    inspect_points
    verify_status
    echo ""
    echo "=== 还原完成！（已卸载 $_cnt 项挂载，未动任何原厂文件）==="
}

# =====================================================================
# 流程 4：只读状态体检（不做任何修改，不重启服务）
# =====================================================================
run_status() {
    echo ""
    echo ">>> 只读状态体检（不做任何修改）<<<"
    echo "=== 1/3 文件基线与 15 点字节状态 ==="
    check_one_file "GUI"    "$GUI_LIB"  "$P12_GUI_SIZE"  "$P12_GUI_ORIG_SHA"  "$P12_GUI_PATCH_SHA"
    check_one_file "VAPI"   "$VAPI_LIB" "$P12_VAPI_SIZE" "$P12_VAPI_ORIG_SHA" "$P12_VAPI_PATCH_SHA"
    check_one_file "Server" "$SRV_BIN"  "$P12_SRV_SIZE"  "$P12_SRV_ORIG_SHA"  "$P12_SRV_PATCH_SHA"
    inspect_points

    echo "=== 2/3 bind 挂载与副本状态 ==="
    for _item in "GUI:$GUI_LIB:$GUI_PATCH" "VAPI:$VAPI_LIB:$VAPI_PATCH" "Server:$SRV_BIN:$SRV_PATCH"; do
        _sn="${_item%%:*}"
        _sr="${_item#*:}"
        _st="${_sr%%:*}"
        _sc="${_sr#*:}"
        _so="$(get_mount_opts "$_st")"
        if [ -n "$_so" ]; then
            printf "  [已挂载] %-6s -> %s (%s)\n" "$_sn" "$_st" "$_so"
        else
            printf "  [未挂载] %-6s -> %s\n" "$_sn" "$_st"
        fi
        if [ -f "$_sc" ]; then
            printf "           副本存在: %s (%s B)\n" "$_sc" "$(trim "$(get_file_size "$_sc")")"
        else
            printf "           副本不存在: %s\n" "$_sc"
        fi
    done

    echo "=== 3/3 服务、内存映射与环境诊断 ==="
    if command -v sv >/dev/null 2>&1; then
        for _name in qtcar qtcar-vehicle qtcar-carserver; do
            if [ -e "/etc/service/$_name" ]; then
                printf "  [服务] "; sv status "/etc/service/$_name" || true
            elif [ -e "/service/$_name" ]; then
                printf "  [服务] "; sv status "/service/$_name" || true
            fi
        done
    fi
    verify_status
    echo ""
    echo "=== 体检完成（未做任何改动）==="
}

# =====================================================================
# 主入口：支持 1/2/3/4 及 apply/revert/clean/status
# =====================================================================
if [ "$(id -u)" -ne 0 ]; then
    echo "错误: 请使用 root 权限运行（如 sudo sh $0）。" >&2
    exit 1
fi

init_env

CHOICE="${1:-}"
if [ -z "$CHOICE" ]; then
    echo "=========================================="
    echo "  Tesla MCU3 (2026.2.11) 远程实时摄像头补丁"
    echo "  读写引擎: $BYTE_ENGINE | 副本目录: $PATCH_DIR"
    echo "=========================================="
    echo "  1) 启动全套修改流程（校验 → 补丁 → 整文件哈希核验 → 挂载 → 重启 → 验证）"
    echo "  2) 启动全套还原流程（卸载 → 重启 → 验证，保留副本）"
    echo "  3) 全套还原并清理副本（卸载 → 重启 → 删除副本 → 验证）"
    echo "  4) 只读状态体检（查指纹/挂载/映射/推流服务/xpin，不做任何改动）"
    echo "------------------------------------------"
    printf '请输入选项 [1/2/3/4]: '
    read -r CHOICE || CHOICE=""
fi

case "$CHOICE" in
    1|apply)          run_apply ;;
    2|restore|revert) run_restore 0 ;;
    3|clean)          run_restore 1 ;;
    4|status)         run_status ;;
    *)
        echo "无效选项: ${CHOICE:-<空>}，请输入 1、2、3 或 4（或 apply/revert/clean/status）。" >&2
        exit 1
        ;;
esac
