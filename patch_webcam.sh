#!/bin/sh
set -eu

# 补全车机常见 PATH，防止 SSH 默认环境找不到 ldvs/sdv/sv 等工具
PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/tesla/bin:/usr/tesla/UI/bin"
export PATH

# 默认无损 bind 挂载目录（与 /var/car-menu/ 体系兼容，支持与其他补丁叠加共存）
PATCH_DIR="${PATCH_DIR:-/var/car-menu}"
BACKUP_DIR="${BACKUP_DIR:-/var/tmp/webcam_backup}"

GUI_LIB="/usr/tesla/UI/lib/libQtCarGUI.so.1.0.0"
VAPI_LIB="/usr/tesla/UI/lib/libQtCarVAPI.so.1.0.0"

GUI_OFF_HEX="0x3736ba0"
VAPI_OFF_HEX="0x6ed0c0"
SRV_OFF_HEX="0xb7f2e0"

# 可选：指定期望的原厂前 5 字节（小写空格分隔，如 "41 54 55 53 48"）以做严格匹配
EXPECTED_ORIG_B5="${EXPECTED_ORIG_B5:-}"

PATCH_HEX="b0 01 c3 90 90"
# 八进制形式兼容所有 POSIX/BusyBox printf: b0=260, 01=001, c3=303, 90=220
PATCH_OCT='\260\001\303\220\220'

FEATURE_NAME="FEATURE_CamViewerServiceEnabled"
FEATURE_ORIG_FILE="$BACKUP_DIR/${FEATURE_NAME}.orig"

BYTE_ENGINE=""
OD_HAS_SEEK=0
CR="$(printf '\r')"
TAB="$(printf '\t')"
BIND_MOUNTED_LIST=""

# 纯 POSIX sh 去除首尾空白和 CR
trim() {
    _tr_s="$1"
    while :; do
        case "$_tr_s" in
            *"$CR") _tr_s="${_tr_s%"$CR"}" ;;
            *) break ;;
        esac
    done
    while :; do
        case "$_tr_s" in
            ' '*|"$TAB"*) _tr_s="${_tr_s#?}" ;;
            *) break ;;
        esac
    done
    while :; do
        case "$_tr_s" in
            *' '|*"$TAB") _tr_s="${_tr_s%?}" ;;
            *) break ;;
        esac
    done
    printf '%s' "$_tr_s"
}

# 1. 运行环境与工具检查（纯 POSIX sh，支持无 Python 自动降级到 od -j / dd）
check_tools() {
    echo "=== 检查系统工具与运行环境 ==="
    _ct_missing=0
    _ct_req="id mkdir cp mv mount umount sync grep"
    _ct_opt="python3 dd od wc stat sha256sum ldvs sdv gdv lv ldd pidof pgrep find readlink sv killall"

    echo "[必需基础工具]"
    for _t in $_ct_req; do
        if command -v "$_t" >/dev/null 2>&1; then
            printf "  [OK] %-10s -> %s\n" "$_t" "$(command -v "$_t")"
        else
            printf "  [缺失] %-8s (必需)\n" "$_t"
            _ct_missing=1
        fi
    done

    echo "[二进制引擎与辅助工具]"
    for _t in $_ct_opt; do
        if command -v "$_t" >/dev/null 2>&1; then
            printf "  [OK] %-10s -> %s\n" "$_t" "$(command -v "$_t")"
        else
            printf "  [--] %-10s (未安装)\n" "$_t"
        fi
    done

    if [ "$_ct_missing" -ne 0 ]; then
        echo "错误: 缺少必需基础工具，无法继续执行。" >&2
        exit 1
    fi

    # 检测 od 是否支持 -j / -N 快速随机偏移读取
    if command -v od >/dev/null 2>&1 && od -An -tx1 -j 0 -N 1 /bin/sh >/dev/null 2>&1; then
        OD_HAS_SEEK=1
    fi

    # 选择字节读写引擎：优先 python3，缺失时自动降级为 od(-j) + dd
    if command -v python3 >/dev/null 2>&1 && python3 -c 'import os, shutil' >/dev/null 2>&1; then
        BYTE_ENGINE="python3"
        echo "[读写引擎] python3 ($(python3 -c 'import sys; print(sys.version.split()[0])'))"
    elif command -v dd >/dev/null 2>&1 && command -v od >/dev/null 2>&1; then
        BYTE_ENGINE="dd"
        if [ "$OD_HAS_SEEK" -eq 1 ]; then
            echo "[读写引擎] od (-j/-N) + dd（无 python3 快速降级模式）"
        else
            echo "[读写引擎] dd + od（无 python3 兼容降级模式）"
        fi
    else
        echo "错误: 既未检测到可用 python3，也缺少 dd/od，无法读写二进制偏移。" >&2
        exit 1
    fi
}

# 获取文件大小（字节）
get_file_size() {
    _gfs_path="$1"
    if [ "$BYTE_ENGINE" = "python3" ]; then
        python3 -c 'import os, sys; print(os.path.getsize(sys.argv[1]))' "$_gfs_path"
    elif command -v stat >/dev/null 2>&1; then
        stat -c '%s' "$_gfs_path" 2>/dev/null || wc -c < "$_gfs_path"
    else
        wc -c < "$_gfs_path"
    fi
}

# 读取指定偏移的 N 个字节，返回单空格分隔的小写十六进制
read_hex_bytes() {
    _rhb_path="$1"
    _rhb_off="$2"
    _rhb_cnt="$3"
    if [ "$BYTE_ENGINE" = "python3" ]; then
        python3 - "$_rhb_path" "$_rhb_off" "$_rhb_cnt" <<'PYEOF'
import sys
path, off, cnt = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
with open(path, "rb") as f:
    f.seek(off)
    print(f.read(cnt).hex(" "))
PYEOF
    elif [ "$OD_HAS_SEEK" -eq 1 ]; then
        _rhb_raw="$(od -An -tx1 -j "$_rhb_off" -N "$_rhb_cnt" "$_rhb_path" 2>/dev/null)"
        # shellcheck disable=SC2086
        set -- $_rhb_raw
        printf '%s' "$*"
    else
        _rhb_raw="$(dd if="$_rhb_path" bs=1 skip="$_rhb_off" count="$_rhb_cnt" 2>/dev/null | od -An -tx1)"
        # shellcheck disable=SC2086
        set -- $_rhb_raw
        printf '%s' "$*"
    fi
}

# 向副本文件的指定偏移写入 5 字节补丁
write_patch_bytes() {
    _wpb_path="$1"
    _wpb_off="$2"
    if [ "$BYTE_ENGINE" = "python3" ]; then
        python3 - "$_wpb_path" "$_wpb_off" "$PATCH_HEX" <<'PYEOF'
import os, sys
path, off, data = sys.argv[1], int(sys.argv[2]), bytes.fromhex(sys.argv[3])
with open(path, "r+b") as f:
    f.seek(off)
    f.write(data)
    f.flush()
    os.fsync(f.fileno())
PYEOF
    else
        printf "$PATCH_OCT" | dd of="$_wpb_path" bs=1 seek="$_wpb_off" conv=notrunc 2>/dev/null
    fi
}

# 纯 POSIX sh 解析 /proc/mounts，获取路径最后一条挂载记录的选项（未挂载则输出空）
get_mount_opts() {
    _gmo_target="$1"
    _gmo_found=""
    if [ -r /proc/mounts ]; then
        while read -r _gmo_dev _gmo_mnt _gmo_fs _gmo_opts _gmo_rest; do
            if [ "$_gmo_mnt" = "$_gmo_target" ]; then
                _gmo_found="$_gmo_opts"
            fi
        done < /proc/mounts
    fi
    printf '%s' "$_gmo_found"
}

is_mounted() {
    [ -n "$(get_mount_opts "$1")" ]
}

mount_has_noexec() {
    _mhn_opts="$(get_mount_opts "$1")"
    case ",$_mhn_opts," in
        *,noexec,*) return 0 ;;
        *) return 1 ;;
    esac
}

# bind 挂载失败时的 trap 自动回滚
rollback_bind_mounts() {
    if [ -n "$BIND_MOUNTED_LIST" ]; then
        echo "" >&2
        echo "  [回滚] 挂载或校验失败，正在自动卸载本次已挂载的 bind 项..." >&2
        for _rb_target in $BIND_MOUNTED_LIST; do
            umount -l "$_rb_target" 2>/dev/null || true
            echo "  [已回滚卸载] $_rb_target" >&2
        done
        BIND_MOUNTED_LIST=""
    fi
}

# 2. 自动定位 QtCarServer
find_qtcar_server() {
    if [ -f "/usr/tesla/UI/bin/QtCarServer" ]; then
        echo "/usr/tesla/UI/bin/QtCarServer"
        return 0
    fi
    if command -v pgrep >/dev/null 2>&1 && command -v readlink >/dev/null 2>&1; then
        _fqs_pid="$(pgrep -x QtCarServer 2>/dev/null | { IFS= read -r _first && printf '%s' "$_first"; } || true)"
        if [ -n "$_fqs_pid" ] && [ -r "/proc/$_fqs_pid/exe" ]; then
            _fqs_exe="$(readlink -f "/proc/$_fqs_pid/exe" 2>/dev/null || true)"
            if [ -n "$_fqs_exe" ] && [ -f "$_fqs_exe" ]; then
                echo "$_fqs_exe"
                return 0
            fi
        fi
    fi
    if command -v find >/dev/null 2>&1; then
        _fqs_found="$(find /usr/tesla -name QtCarServer -type f 2>/dev/null | { IFS= read -r _first && printf '%s' "$_first"; } || true)"
        if [ -n "$_fqs_found" ]; then
            echo "$_fqs_found"
            return 0
        fi
    fi
    echo "错误: 未找到 QtCarServer，请手动修改脚本中的路径。" >&2
    exit 1
}

# 3. 检查单个 ELF 架构 (64-bit x86-64 little-endian)
check_one_elf() {
    _coe_f="$1"
    if [ ! -f "$_coe_f" ]; then
        echo "[错误] 文件不存在: $_coe_f" >&2
        exit 1
    fi
    _coe_hdr="$(read_hex_bytes "$_coe_f" 0 20)"
    # shellcheck disable=SC2086
    set -- $_coe_hdr
    if [ "$#" -lt 20 ] || [ "$1$2$3$4" != "7f454c46" ]; then
        echo "[错误] 非标准 ELF 文件: $_coe_f" >&2
        exit 1
    fi
    # EI_CLASS=02 (64-bit), EI_DATA=01 (little-endian), e_machine=3e 00 (62 = x86-64)
    if [ "$5" != "02" ] || [ "$6" != "01" ] || [ "${19}${20}" != "3e00" ]; then
        echo "[错误] 架构不匹配 (期望 x86-64 64-bit LE): $_coe_f (class=$5 data=$6 machine=${19}${20})" >&2
        echo "中止: 补丁字节 $PATCH_HEX 仅适用于 x86-64 架构！" >&2
        exit 1
    fi
    _coe_sz="$(trim "$(get_file_size "$_coe_f")")"
    echo "  [ELF OK] x86-64 64-bit (${_coe_sz} bytes): $_coe_f"
}

check_elf_and_libs() {
    echo ""
    echo "=== 检查目标 ELF 架构与动态运行库 ==="
    for _cel_f in "$@"; do
        check_one_elf "$_cel_f"
    done

    if command -v ldd >/dev/null 2>&1; then
        echo "[动态运行库依赖检查 (ldd, 含 /usr/tesla/UI/lib)]"
        for _cel_f in "$@"; do
            _cel_missing="$(LD_LIBRARY_PATH="/usr/tesla/UI/lib:${LD_LIBRARY_PATH:-}" ldd "$_cel_f" 2>&1 | grep -i "not found" || true)"
            if [ -n "$_cel_missing" ]; then
                echo "  [警告] $_cel_f 存在未解析的运行库:"
                printf '%s\n' "$_cel_missing" | while IFS= read -r _cel_line; do
                    echo "    $_cel_line"
                done
            else
                echo "  [LIB OK] $_cel_f 动态库依赖解析正常"
            fi
        done
    else
        echo "  [跳过] 系统未安装 ldd，跳过动态库依赖检查。"
    fi
}

# 4. 读取 FEATURE_CamViewerServiceEnabled 当前值（优先 ldvs，其次 gdv/lv；绝不用 sdv 当 getter）
read_feature_value() {
    _rfv_out=""
    if command -v ldvs >/dev/null 2>&1; then
        _rfv_line="$(ldvs 2>/dev/null | grep "^${FEATURE_NAME}=" | { IFS= read -r _first && printf '%s' "$_first"; } || true)"
        if [ -n "$_rfv_line" ]; then
            _rfv_out="${_rfv_line#*=}"
        fi
    elif command -v gdv >/dev/null 2>&1; then
        _rfv_out="$(gdv "$FEATURE_NAME" 2>/dev/null || true)"
    elif command -v lv >/dev/null 2>&1; then
        _rfv_out="$(lv "$FEATURE_NAME" 2>/dev/null || true)"
    else
        printf '%s' "__NO_TOOL__"
        return 0
    fi
    trim "$_rfv_out"
}

check_feature_flag() {
    echo ""
    echo "=== 检查功能开关: $FEATURE_NAME（娱乐/媒体 → 摄像头实时查看服务）==="
    _cff_val="$(read_feature_value)"
    if [ "$_cff_val" = "__NO_TOOL__" ]; then
        echo "  [警告] 未检测到 ldvs / gdv / lv 工具，无法直接读取 $FEATURE_NAME。"
        return 0
    fi

    if [ -z "$_cff_val" ]; then
        echo "  [提示] 读取结果为空（可能该 key 当前未设置）。"
    elif printf '%s\n' "$_cff_val" | grep -qiE '(^|[=[:space:]])true$'; then
        echo "  [已打开] $FEATURE_NAME = $_cff_val"
    else
        echo "  [未打开] $FEATURE_NAME = $_cff_val（目标值: true）"
    fi
}

# 经 sdv 写入开关并经 ldvs 回读校验
set_feature_flag() {
    _sff_target="$1"
    echo ""
    echo "=== 经 sdv 设置功能开关: $FEATURE_NAME -> $_sff_target ==="
    if ! command -v sdv >/dev/null 2>&1; then
        echo "  [错误] 未找到 sdv 命令，无法自动写入 $FEATURE_NAME。" >&2
        return 1
    fi

    _sff_before="$(read_feature_value)"
    if [ -n "$_sff_before" ] && [ "$_sff_before" != "__NO_TOOL__" ] && [ ! -f "$FEATURE_ORIG_FILE" ]; then
        mkdir -p "$BACKUP_DIR"
        printf '%s\n' "$_sff_before" > "$FEATURE_ORIG_FILE"
        echo "  已记录原值: $_sff_before -> $FEATURE_ORIG_FILE"
    fi

    echo "  执行写入: sdv $FEATURE_NAME $_sff_target"
    sdv "$FEATURE_NAME" "$_sff_target"

    _sff_after="$(read_feature_value)"
    if [ "$_sff_after" = "__NO_TOOL__" ]; then
        echo "  [提示] 未找到 ldvs/gdv/lv，跳过回读校验，请手动确认 $FEATURE_NAME。"
        return 0
    fi

    echo "  回读结果: ${_sff_after:-<空>}"
    if printf '%s\n' "$_sff_after" | grep -qiE "(^|[=[:space:]])${_sff_target}\$"; then
        echo "  [校验通过] $FEATURE_NAME 已确认为 $_sff_target"
        return 0
    else
        echo "  [校验警告] 回读值 (${_sff_after:-<空>}) 与期望值 ($_sff_target) 不完全匹配，请手动确认。" >&2
        return 1
    fi
}

# 5. 检查运行中进程实际映射的二进制是否与补丁一致
verify_runtime_maps() {
    echo ""
    echo "=== 检查运行中进程内存映射 ==="
    for _vrm_proc in QtCar QtCarServer; do
        _vrm_pid=""
        if command -v pidof >/dev/null 2>&1; then
            _vrm_pid="$(pidof "$_vrm_proc" 2>/dev/null | { read -r _first _rest && printf '%s' "$_first"; } || true)"
        elif command -v pgrep >/dev/null 2>&1; then
            _vrm_pid="$(pgrep -x "$_vrm_proc" 2>/dev/null | { IFS= read -r _first && printf '%s' "$_first"; } || true)"
        fi

        if [ -n "$_vrm_pid" ] && [ -r "/proc/$_vrm_pid/maps" ]; then
            echo "  进程 $_vrm_proc (PID=$_vrm_pid):"
            for _vrm_lib in libQtCarGUI.so.1.0.0 libQtCarVAPI.so.1.0.0; do
                _vrm_target="/usr/tesla/UI/lib/$_vrm_lib"
                _vrm_range=""
                _vrm_mapped=""
                while read -r _addr _perms _off _dev _inode _path; do
                    case "${_path:-}" in
                        *"$_vrm_lib"*)
                            _vrm_range="$_addr"
                            _vrm_mapped="$_path"
                            break
                            ;;
                    esac
                done < "/proc/$_vrm_pid/maps"

                if [ -n "$_vrm_range" ]; then
                    if command -v sha256sum >/dev/null 2>&1 && [ -r "/proc/$_vrm_pid/map_files/$_vrm_range" ]; then
                        _vrm_hdisk="$(sha256sum "$_vrm_target" 2>/dev/null | { read -r _h _rest && printf '%s' "$_h"; } || true)"
                        _vrm_hmem="$(sha256sum "/proc/$_vrm_pid/map_files/$_vrm_range" 2>/dev/null | { read -r _h _rest && printf '%s' "$_h"; } || true)"
                        if [ -n "$_vrm_hdisk" ] && [ "$_vrm_hdisk" = "$_vrm_hmem" ]; then
                            echo "    [映射一致] $_vrm_lib (SHA256 匹配当前磁盘/挂载文件)"
                        else
                            echo "    [映射陈旧] $_vrm_lib (进程仍在使用旧版本，请执行 restart-ui)"
                        fi
                    else
                        echo "    [已映射] $_vrm_lib -> $_vrm_mapped"
                    fi
                fi
            done
        fi
    done
}

# 6. 重启车机 UI 与 VAPI 相关服务（覆盖 qtcar 与 qtcar-vehicle）
restart_ui() {
    echo "=== 尝试重启车机 UI 与 VAPI 服务 ==="
    _ru_restarted=""

    if command -v sv >/dev/null 2>&1; then
        _ru_candidates=""
        for _ru_dir in /etc/service /service; do
            [ -d "$_ru_dir" ] || continue
            for _ru_name in qtcar qtcar-vehicle; do
                if [ -e "$_ru_dir/$_ru_name" ]; then
                    _ru_svc="$_ru_dir/$_ru_name"
                    case " $_ru_candidates " in
                        *" $_ru_svc "*) ;;
                        *) _ru_candidates="$_ru_candidates $_ru_svc" ;;
                    esac
                fi
            done
            for _ru_svc in "$_ru_dir"/*; do
                [ -e "$_ru_svc" ] || continue
                _ru_name="${_ru_svc##*/}"
                case "$_ru_name" in
                    qtcar|qtcar-vehicle) continue ;;
                    *qtcar*|*QtCar*|*carserver*|*CarServer*)
                        case " $_ru_candidates " in
                            *" $_ru_svc "*) ;;
                            *) _ru_candidates="$_ru_candidates $_ru_svc" ;;
                        esac
                        ;;
                esac
            done
        done

        if [ -n "$_ru_candidates" ]; then
            echo "检测到以下 runit 服务:"
            for _ru_svc in $_ru_candidates; do
                echo "  - $_ru_svc"
            done
            for _ru_svc in $_ru_candidates; do
                printf '执行 sv restart %s ? [Y/n] ' "$_ru_svc"
                read -r _ru_ans || _ru_ans=""
                case "$_ru_ans" in
                    ""|y|Y)
                        sv restart "$_ru_svc"
                        _ru_restarted="$_ru_restarted $_ru_svc"
                        echo "  已触发重启: $_ru_svc"
                        ;;
                esac
            done

            if [ -n "$_ru_restarted" ]; then
                echo "等待 5 秒确认服务状态..."
                sleep 5
                for _ru_svc in $_ru_restarted; do
                    sv status "$_ru_svc" || true
                done
                verify_runtime_maps
                return 0
            fi
        fi
    fi

    if command -v killall >/dev/null 2>&1; then
        echo "未重启 runit 服务，可通过结束 QtCarServer 让系统自动拉起。"
        printf '执行 killall QtCarServer ? [y/N] '
        read -r _ru_ans || _ru_ans=""
        case "$_ru_ans" in
            y|Y)
                killall QtCarServer || true
                echo "已发送结束信号，等待车机 UI 自动重启..."
                return 0
                ;;
        esac
    fi

    echo "未自动重启。你可以手动执行 reboot 或长按方向盘双滚轮重启车机。"
}

usage() {
    echo "用法: $0 {check|status|patch|patch-rw|enable-feature|restore|restart-ui}"
    echo "  check          - 只读检查环境/运行库/ELF架构、三处原字节一致性，以及 $FEATURE_NAME 状态"
    echo "  status         - 查看当前 bind 挂载状态、偏移字节、开关状态及进程实际内存映射"
    echo "  patch          - [推荐/无损] 写入 $PATCH_DIR 副本 + mount --bind 覆盖（不动根分区），并开启 $FEATURE_NAME"
    echo "  patch-rw       - [持久化覆写] 挂载 / 为可写、备份至 $BACKUP_DIR 并原子替换原文件（重启后仍保留）"
    echo "  enable-feature - 单独经 sdv 将 $FEATURE_NAME 设为 true 并经 ldvs 回读校验"
    echo "  restore        - 一键卸载 bind 挂载（若曾用 patch-rw 则从 $BACKUP_DIR 还原原文件）并恢复 $FEATURE_NAME"
    echo "  restart-ui     - 重启 qtcar / qtcar-vehicle 等相关服务并校验进程内存映射"
    exit 1
}

# 检查单个偏移项
inspect_one_offset() {
    _ioo_name="$1"
    _ioo_path="$2"
    _ioo_hex="$3"
    _ioo_dec="$4"

    _ioo_size="$(trim "$(get_file_size "$_ioo_path")")"
    if [ "$(( $_ioo_dec + 16 ))" -gt "$_ioo_size" ]; then
        echo "[越界] $_ioo_name: 偏移 $_ioo_hex 超出文件大小 $_ioo_size" >&2
        exit 1
    fi

    _ioo_b16="$(read_hex_bytes "$_ioo_path" "$_ioo_dec" 16)"
    # shellcheck disable=SC2086
    set -- $_ioo_b16
    _ioo_b5="$1 $2 $3 $4 $5"

    if [ "$_ioo_b5" = "$PATCH_HEX" ]; then
        _ioo_status="已打补丁"
    else
        _ioo_status="未打补丁"
        INSPECT_ALL_PATCHED=0
    fi

    if is_mounted "$_ioo_path"; then
        if mount_has_noexec "$_ioo_path"; then
            _ioo_mnt="[bind:noexec!]"
        else
            _ioo_mnt="[bind]"
        fi
    else
        _ioo_mnt="[原件]"
    fi

    printf "[%s]%s %-6s @ %-10s: %s\n" "$_ioo_status" "$_ioo_mnt" "$_ioo_name" "$_ioo_hex" "$_ioo_b16"

    if [ -z "$INSPECT_FIRST_B5" ]; then
        INSPECT_FIRST_B5="$_ioo_b5"
    elif [ "$_ioo_b5" != "$INSPECT_FIRST_B5" ]; then
        INSPECT_ALL_SAME=0
    fi
}

# 通用偏移读取与一致性检验（只读）
inspect_offsets() {
    echo ""
    echo "=== 检查偏移处字节 ==="
    INSPECT_FIRST_B5=""
    INSPECT_ALL_SAME=1
    INSPECT_ALL_PATCHED=1
    INSPECT_IS_PADDING=0

    inspect_one_offset "GUI" "$GUI_LIB" "$GUI_OFF_HEX" "$GUI_OFF_DEC"
    inspect_one_offset "VAPI" "$VAPI_LIB" "$VAPI_OFF_HEX" "$VAPI_OFF_DEC"
    inspect_one_offset "Server" "$SRV_BIN" "$SRV_OFF_HEX" "$SRV_OFF_DEC"

    # 防误判：拒绝明显填充区字节
    case "$INSPECT_FIRST_B5" in
        "00 00 00 00 00"|"90 90 90 90 90"|"cc cc cc cc cc"|"ff ff ff ff ff")
            INSPECT_IS_PADDING=1
            ;;
    esac
}

validate_before_patch() {
    if [ "$INSPECT_IS_PADDING" -eq 1 ]; then
        echo ""
        echo "中止: 偏移处为填充字节 ($INSPECT_FIRST_B5)，绝非有效函数入口！未对系统做任何修改。" >&2
        exit 1
    fi
    if [ "$INSPECT_ALL_SAME" -ne 1 ]; then
        echo ""
        echo "中止: 三个文件原字节不一致，大概率固件版本不匹配，未对系统做任何修改！" >&2
        exit 1
    fi
    if [ -n "$EXPECTED_ORIG_B5" ] && [ "$INSPECT_FIRST_B5" != "$EXPECTED_ORIG_B5" ]; then
        echo ""
        echo "中止: 实际原字节 ($INSPECT_FIRST_B5) 与 EXPECTED_ORIG_B5 ($EXPECTED_ORIG_B5) 不一致！" >&2
        exit 1
    fi
}

# 准备并修补单个 bind 副本
prepare_bind_copy() {
    _pbc_name="$1"
    _pbc_target="$2"
    _pbc_copy="$3"
    _pbc_perm="$4"
    _pbc_hex="$5"
    _pbc_dec="$6"

    if [ -f "$_pbc_copy" ]; then
        echo "  [叠加] 保留已有副本并叠加补丁: $_pbc_copy"
    else
        cp -f "$_pbc_target" "$_pbc_copy"
        chmod "$_pbc_perm" "$_pbc_copy"
        echo "  [新建] 已复制原件到副本: $_pbc_copy"
    fi

    write_patch_bytes "$_pbc_copy" "$_pbc_dec"
    _pbc_verify="$(read_hex_bytes "$_pbc_copy" "$_pbc_dec" 5)"
    if [ "$_pbc_verify" != "$PATCH_HEX" ]; then
        echo "错误: 副本校验失败 ($_pbc_copy @ $_pbc_hex = $_pbc_verify)" >&2
        exit 1
    fi
    printf "  [校验通过] %-6s -> %s @ %s = %s\n" "$_pbc_name" "$_pbc_copy" "$_pbc_hex" "$_pbc_verify"
}

# 执行单个 mount --bind 并校验 exec 权限与字节
apply_bind_mount() {
    _abm_name="$1"
    _abm_target="$2"
    _abm_copy="$3"
    _abm_hex="$4"
    _abm_dec="$5"

    umount -l "$_abm_target" 2>/dev/null || true
    mount --bind "$_abm_copy" "$_abm_target"
    BIND_MOUNTED_LIST="$BIND_MOUNTED_LIST $_abm_target"

    if ! mount -o remount,bind,exec,nosuid,nodev "$_abm_target" 2>/dev/null; then
        mount -o remount,exec "$_abm_target" 2>/dev/null || true
    fi

    if mount_has_noexec "$_abm_target"; then
        echo "错误: $_abm_target 挂载选项仍包含 noexec ($(get_mount_opts "$_abm_target"))，将导致无法加载执行！" >&2
        exit 1
    fi

    _abm_live="$(read_hex_bytes "$_abm_target" "$_abm_dec" 5)"
    if [ "$_abm_live" != "$PATCH_HEX" ]; then
        echo "错误: 挂载后校验失败 ($_abm_target @ $_abm_hex = $_abm_live)" >&2
        exit 1
    fi
    printf "  [MOUNT OK] %-6s -> %s (bind -> %s, exec OK)\n" "$_abm_name" "$_abm_target" "$_abm_copy"
}

# 持久化覆写单个目标文件
apply_rw_patch() {
    _arp_name="$1"
    _arp_target="$2"
    _arp_hex="$3"
    _arp_dec="$4"

    _arp_tmp="${_arp_target}.patched"
    cp -a "$_arp_target" "$_arp_tmp"
    write_patch_bytes "$_arp_tmp" "$_arp_dec"
    _arp_vtmp="$(read_hex_bytes "$_arp_tmp" "$_arp_dec" 5)"
    if [ "$_arp_vtmp" != "$PATCH_HEX" ]; then
        rm -f "$_arp_tmp"
        echo "错误: 副本校验失败 ($_arp_tmp @ $_arp_hex = $_arp_vtmp)" >&2
        exit 1
    fi
    mv -f "$_arp_tmp" "$_arp_target"
    _arp_vfin="$(read_hex_bytes "$_arp_target" "$_arp_dec" 5)"
    if [ "$_arp_vfin" != "$PATCH_HEX" ]; then
        echo "错误: 替换后校验失败 ($_arp_target @ $_arp_hex = $_arp_vfin)" >&2
        exit 1
    fi
    printf "  [OK] %-6s -> %s @ %s = %s\n" "$_arp_name" "$_arp_target" "$_arp_hex" "$_arp_vfin"
}

[ "$#" -eq 1 ] || usage
MODE="$1"

if [ "$(id -u)" -ne 0 ]; then
    echo "错误: 请使用 root 权限运行此脚本。" >&2
    exit 1
fi

if [ "$MODE" = "restart-ui" ]; then
    restart_ui
    exit 0
fi

if [ "$MODE" = "enable-feature" ]; then
    set_feature_flag "true"
    exit $?
fi

check_tools
SRV_BIN="$(find_qtcar_server)"

GUI_PATCH="$PATCH_DIR/libGUI.patch"
VAPI_PATCH="$PATCH_DIR/libVAPI.patch"
SRV_PATCH="$PATCH_DIR/QtCarServer.patch"

GUI_OFF_DEC="$(( $GUI_OFF_HEX ))"
VAPI_OFF_DEC="$(( $VAPI_OFF_HEX ))"
SRV_OFF_DEC="$(( $SRV_OFF_HEX ))"

echo ""
echo "目标文件:"
echo "  GUI    : $GUI_LIB @ $GUI_OFF_HEX ($GUI_OFF_DEC)"
echo "  VAPI   : $VAPI_LIB @ $VAPI_OFF_HEX ($VAPI_OFF_DEC)"
echo "  Server : $SRV_BIN @ $SRV_OFF_HEX ($SRV_OFF_DEC)"

check_elf_and_libs "$GUI_LIB" "$VAPI_LIB" "$SRV_BIN"

case "$MODE" in
    check)
        inspect_offsets
        if [ "$INSPECT_ALL_PATCHED" -eq 1 ]; then
            echo ""
            echo "结论: 三个文件均已写入目标补丁 ($PATCH_HEX)。"
        elif [ "$INSPECT_IS_PADDING" -eq 1 ]; then
            echo ""
            echo "警告: 偏移处为填充字节 ($INSPECT_FIRST_B5)！请勿打补丁，固件版本不匹配。" >&2
            exit 2
        elif [ "$INSPECT_ALL_SAME" -eq 1 ]; then
            echo ""
            echo "结论: 三个文件前 5 字节完全一致 ($INSPECT_FIRST_B5)，满足补丁前置条件。"
            if [ -n "$EXPECTED_ORIG_B5" ] && [ "$INSPECT_FIRST_B5" != "$EXPECTED_ORIG_B5" ]; then
                echo "警告: 与指定的 EXPECTED_ORIG_B5 ($EXPECTED_ORIG_B5) 不匹配！" >&2
                exit 2
            fi
            echo "建议: 仍请先用反汇编确认该偏移确实是 VehicleUtils::hasWebcamLocale() 入口。"
        else
            echo ""
            echo "警告: 三个文件在该偏移处的前 5 字节不一致！请勿直接打补丁，大概率固件版本不匹配。" >&2
            exit 2
        fi
        check_feature_flag
        ;;

    status)
        inspect_offsets
        check_feature_flag
        verify_runtime_maps
        ;;

    patch)
        # 默认推荐模式：不挂载 / 为可写，仅修改 $PATCH_DIR 副本并 mount --bind
        inspect_offsets
        if [ "$INSPECT_ALL_PATCHED" -eq 1 ]; then
            echo ""
            echo "三个目标当前均已生效 ($PATCH_HEX)，跳过二进制写入，检查功能开关..."
            set_feature_flag "true" || echo "  [提示] 请手动检查 $FEATURE_NAME 是否已开启。"
            verify_runtime_maps
            exit 0
        fi
        validate_before_patch

        echo ""
        echo "模式: 无损 mount --bind（不动 /usr 原厂文件；重启/断电后二进制挂载失效，但 sdv 开关会持久保留）"
        echo "副本目录: $PATCH_DIR（若已有副本则叠加写入，与同目录其他补丁共存）"
        echo "三处原字节一致: $INSPECT_FIRST_B5 -> 将替换为: $PATCH_HEX"
        printf '确认继续？输入 yes 确认: '
        read -r ans || ans=""
        if [ "$ans" != "yes" ]; then
            echo "已取消（未对系统做任何修改）。"
            exit 0
        fi

        echo ""
        echo "=== 1. 准备 $PATCH_DIR 副本并写入补丁 ==="
        mkdir -p "$PATCH_DIR"
        prepare_bind_copy "GUI" "$GUI_LIB" "$GUI_PATCH" "644" "$GUI_OFF_HEX" "$GUI_OFF_DEC"
        prepare_bind_copy "VAPI" "$VAPI_LIB" "$VAPI_PATCH" "644" "$VAPI_OFF_HEX" "$VAPI_OFF_DEC"
        prepare_bind_copy "Server" "$SRV_BIN" "$SRV_PATCH" "755" "$SRV_OFF_HEX" "$SRV_OFF_DEC"

        echo ""
        echo "=== 2. 执行 mount --bind 并校验 exec 权限（任一失败自动全量回滚）==="
        BIND_MOUNTED_LIST=""
        trap 'rollback_bind_mounts' EXIT INT TERM
        apply_bind_mount "GUI" "$GUI_LIB" "$GUI_PATCH" "$GUI_OFF_HEX" "$GUI_OFF_DEC"
        apply_bind_mount "VAPI" "$VAPI_LIB" "$VAPI_PATCH" "$VAPI_OFF_HEX" "$VAPI_OFF_DEC"
        apply_bind_mount "Server" "$SRV_BIN" "$SRV_PATCH" "$SRV_OFF_HEX" "$SRV_OFF_DEC"
        trap - EXIT INT TERM
        BIND_MOUNTED_LIST=""

        echo "=== 3. 写入功能开关并回读校验 ==="
        set_feature_flag "true" || echo "  [提示] 请手动检查 $FEATURE_NAME 是否已开启。"

        sync
        echo ""
        echo "=== 全部完成（无损 bind 模式）==="
        echo "下一步: 运行 $0 restart-ui 使补丁与开关生效。"
        echo "提示: 重启/断电后 bind 挂载会自动失效（二进制回到原厂），但 $FEATURE_NAME 开关仍会持久保留；如需一并还原开关请运行 $0 restore。"
        ;;

    patch-rw)
        # 持久化覆写模式：挂载根分区可写并原子替换原文件
        inspect_offsets
        if [ "$INSPECT_ALL_PATCHED" -eq 1 ]; then
            echo ""
            echo "三个文件均已打过补丁，跳过二进制写入，直接检查/写入功能开关..."
            set_feature_flag "true" || echo "  [提示] 请手动检查 $FEATURE_NAME 是否已开启。"
            exit 0
        fi
        validate_before_patch

        echo ""
        echo "警告: patch-rw 将挂载根分区 / 为可写并直接替换 /usr 下的原厂文件！"
        echo "三处原字节一致: $INSPECT_FIRST_B5 -> 将替换为: $PATCH_HEX"
        printf '确认继续持久化覆写并开启 %s？输入 yes 确认: ' "$FEATURE_NAME"
        read -r ans || ans=""
        if [ "$ans" != "yes" ]; then
            echo "已取消（未对系统做任何修改）。"
            exit 0
        fi

        # 若此前有 bind 挂载，先卸载以免覆盖错误对象
        for _f in "$GUI_LIB" "$VAPI_LIB" "$SRV_BIN"; do
            if is_mounted "$_f"; then
                umount -l "$_f" 2>/dev/null || true
            fi
        done

        echo ""
        echo "=== 1. 挂载根分区为可写 ==="
        mount -o remount,rw /

        echo "=== 2. 备份原文件到 $BACKUP_DIR ==="
        mkdir -p "$BACKUP_DIR"
        for _f in "$GUI_LIB" "$VAPI_LIB" "$SRV_BIN"; do
            _base="${_f##*/}"
            if [ ! -f "$BACKUP_DIR/$_base" ]; then
                cp -a "$_f" "$BACKUP_DIR/$_base"
                echo "  已备份: $BACKUP_DIR/$_base"
            else
                echo "  保留已有备份: $BACKUP_DIR/$_base"
            fi
        done

        echo "=== 3. 修改副本、校验并原子替换 ==="
        apply_rw_patch "GUI" "$GUI_LIB" "$GUI_OFF_HEX" "$GUI_OFF_DEC"
        apply_rw_patch "VAPI" "$VAPI_LIB" "$VAPI_OFF_HEX" "$VAPI_OFF_DEC"
        apply_rw_patch "Server" "$SRV_BIN" "$SRV_OFF_HEX" "$SRV_OFF_DEC"

        echo "=== 4. 写入功能开关并回读校验 ==="
        set_feature_flag "true" || echo "  [提示] 请手动检查 $FEATURE_NAME 是否已开启。"

        sync
        echo ""
        echo "=== 全部完成（持久化覆写模式）==="
        echo "下一步: 运行 $0 restart-ui 或 reboot 使补丁与开关生效。"
        ;;

    restore)
        echo ""
        echo "=== 1. 卸载活跃的 bind 挂载（如有）==="
        _unmounted_any=0
        for _f in "$GUI_LIB" "$VAPI_LIB" "$SRV_BIN"; do
            if is_mounted "$_f"; then
                umount -l "$_f"
                echo "  [已卸载 bind] $_f"
                _unmounted_any=1
            fi
        done
        if [ "$_unmounted_any" -eq 0 ]; then
            echo "  未检测到活跃的 bind 挂载。"
        fi

        # 仅当存在 patch-rw 备份文件时才挂载根分区可写并还原
        _need_rw_restore=0
        for _f in "$GUI_LIB" "$VAPI_LIB" "$SRV_BIN"; do
            _base="${_f##*/}"
            if [ -f "$BACKUP_DIR/$_base" ]; then
                _need_rw_restore=1
                break
            fi
        done

        if [ "$_need_rw_restore" -eq 1 ]; then
            echo ""
            echo "=== 2. 检测到 $BACKUP_DIR 备份，还原原厂文件 ==="
            mount -o remount,rw /
            for _f in "$GUI_LIB" "$VAPI_LIB" "$SRV_BIN"; do
                _base="${_f##*/}"
                _bak="$BACKUP_DIR/$_base"
                if [ -f "$_bak" ]; then
                    cp -a "$_bak" "${_f}.restore"
                    mv -f "${_f}.restore" "$_f"
                    echo "  [已还原] $_f"
                fi
            done
        fi

        if [ -f "$FEATURE_ORIG_FILE" ]; then
            _orig_line=""
            IFS= read -r _orig_line < "$FEATURE_ORIG_FILE" || true
            _orig_raw="$(trim "$_orig_line")"
            _orig_feat="${_orig_raw##* }"
            if [ -n "$_orig_feat" ]; then
                echo ""
                echo "=== 还原功能开关 $FEATURE_NAME -> $_orig_feat ==="
                set_feature_flag "$_orig_feat" || true
            fi
        fi

        sync
        echo ""
        echo "还原完成，请运行 $0 restart-ui 或 reboot 生效。"
        ;;

    *)
        usage
        ;;
esac
