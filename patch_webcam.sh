#!/bin/sh
set -eu

# 补全车机常见 PATH，防止 SSH 默认环境找不到 ldvs/sdv/sv 等工具
PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/tesla/bin:/usr/tesla/UI/bin"
export PATH

# 补丁方案选择：
#   p12-2026.2.11 (默认) : Tesla r211 / 2026.2.11 / AMD Ryzen (MCU3) 实车验证 3 文件 15 点完整补丁，不改任何 DataValue/ConfigValue
#   legacy-locale        : 旧版 3 点 VehicleUtils::hasWebcamLocale() 兼容方案
PATCH_PROFILE="${PATCH_PROFILE:-p12-2026.2.11}"

# 默认无损 bind 挂载目录（与 /var/car-menu/ 体系兼容，支持与其他补丁叠加共存）
PATCH_DIR="${PATCH_DIR:-/var/car-menu}"
BACKUP_DIR="${BACKUP_DIR:-/var/tmp/webcam_backup}"

# 可选环境变量：
#   FORCE_SIZE_MISMATCH=1  跳过文件大小基线强校验（不建议）
#   AUTO_YES=1             restart-ui 时自动确认重启服务
FORCE_SIZE_MISMATCH="${FORCE_SIZE_MISMATCH:-0}"
AUTO_YES="${AUTO_YES:-0}"
EXPECTED_ORIG_B5="${EXPECTED_ORIG_B5:-}"

GUI_LIB="/usr/tesla/UI/lib/libQtCarGUI.so.1.0.0"
VAPI_LIB="/usr/tesla/UI/lib/libQtCarVAPI.so.1.0.0"

# --- P12 2026.2.11 基线参数 (r211 / AMD Ryzen MCU3) ---
P12_GUI_SIZE="77012104"
P12_GUI_ORIG_SHA="617b909e03160bc00c3cc45a8463d74581f68053bcf5fbe64e108b234293e8ae"
P12_GUI_PATCH_SHA="e3f93941a133a3bb7496b4230bd7706eb3474a29be3a9cc1adba4917022e604b"

P12_VAPI_SIZE="15243008"
P12_VAPI_ORIG_SHA="ad20aa76dc44a8e0d73cf92fec5553994d5d2c0f61da09f23468e829327f3bc1"
P12_VAPI_PATCH_SHA="7d086a86aeaed23fa5949452f3680607bbc381e490ccbf02995cea4d3748579b"

P12_SRV_SIZE="24895720"
P12_SRV_ORIG_SHA="d8edbe6c73f59e4ef3f9233fe0d341ff4a83d245be94674713d115d8583792ee"
P12_SRV_PATCH_SHA="2cfa7743a8f40126fcd32f9badfa0061d3af887c9b1a67e5af941c4cc68cb76c"

# --- 旧版 legacy-locale 参数 ---
LEGACY_GUI_OFF_DEC="$(( 0x3736ba0 ))"
LEGACY_VAPI_OFF_DEC="$(( 0x6ed0c0 ))"
LEGACY_SRV_OFF_DEC="$(( 0xb7f2e0 ))"
LEGACY_PATCH_HEX="b001c39090"

# 状态观测项（p12-2026.2.11 仅只读观测，不写任何 DataValue/ConfigValue）
DV_MOBILE_CAM="GUI_mobileCameraAccessEnabled"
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

# 将连续偶数位十六进制串（如 b001c3909090 / eb27）转为 POSIX printf 八进制转义
hex_to_oct() {
    _hto_hex="$1"
    if [ "$(( ${#_hto_hex} % 2 ))" -ne 0 ] || [ -z "$_hto_hex" ]; then
        echo "错误: 非法十六进制补丁串: $_hto_hex" >&2
        exit 1
    fi
    _hto_out=""
    while [ -n "$_hto_hex" ]; do
        _hto_rest="${_hto_hex#??}"
        _hto_byte="${_hto_hex%"$_hto_rest"}"
        _hto_oct="$(printf '\\%03o' "$(( 0x$_hto_byte ))")"
        _hto_out="${_hto_out}${_hto_oct}"
        _hto_hex="$_hto_rest"
    done
    printf '%s' "$_hto_out"
}

# 1. 运行环境与工具检查（纯 POSIX sh，支持无 Python 自动降级到 od -j / dd）
check_tools() {
    echo "=== 检查系统工具与运行环境 (profile=$PATCH_PROFILE) ==="
    _ct_missing=0
    _ct_req="id mkdir cp mv rm chmod mount umount sync grep"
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

# 计算文件 SHA-256（无 sha256sum 时自动尝试 python3 hashlib，都无则返回空）
get_file_sha256() {
    _gsh_path="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$_gsh_path" 2>/dev/null | { read -r _h _rest && printf '%s' "$_h"; } || true
    elif [ "$BYTE_ENGINE" = "python3" ]; then
        python3 - "$_gsh_path" <<'PYEOF'
import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], "rb") as f:
    for chunk in iter(lambda: f.read(1048576), b""):
        h.update(chunk)
print(h.hexdigest())
PYEOF
    else
        printf '%s' ""
    fi
}

# 读取指定偏移的 N 个字节，返回连续小写十六进制串（如 55534883ec28）
read_hex_compact() {
    _rhc_path="$1"
    _rhc_off="$2"
    _rhc_cnt="$3"
    if [ "$BYTE_ENGINE" = "python3" ]; then
        python3 - "$_rhc_path" "$_rhc_off" "$_rhc_cnt" <<'PYEOF'
import sys
path, off, cnt = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
with open(path, "rb") as f:
    f.seek(off)
    print(f.read(cnt).hex())
PYEOF
    elif [ "$OD_HAS_SEEK" -eq 1 ]; then
        _rhc_raw="$(od -An -tx1 -j "$_rhc_off" -N "$_rhc_cnt" "$_rhc_path" 2>/dev/null)"
        _rhc_out=""
        for _rhc_b in $_rhc_raw; do
            _rhc_out="${_rhc_out}${_rhc_b}"
        done
        printf '%s' "$_rhc_out"
    else
        _rhc_raw="$(dd if="$_rhc_path" bs=1 skip="$_rhc_off" count="$_rhc_cnt" 2>/dev/null | od -An -tx1)"
        _rhc_out=""
        for _rhc_b in $_rhc_raw; do
            _rhc_out="${_rhc_out}${_rhc_b}"
        done
        printf '%s' "$_rhc_out"
    fi
}

# 向文件指定偏移写入任意连续十六进制字节串（等长覆盖）
write_hex_bytes() {
    _whb_path="$1"
    _whb_off="$2"
    _whb_hex="$3"
    if [ "$BYTE_ENGINE" = "python3" ]; then
        python3 - "$_whb_path" "$_whb_off" "$_whb_hex" <<'PYEOF'
import os, sys
path, off, data = sys.argv[1], int(sys.argv[2]), bytes.fromhex(sys.argv[3])
with open(path, "r+b") as f:
    f.seek(off)
    f.write(data)
    f.flush()
    os.fsync(f.fileno())
PYEOF
    else
        _whb_oct="$(hex_to_oct "$_whb_hex")"
        printf "$_whb_oct" | dd of="$_whb_path" bs=1 seek="$_whb_off" conv=notrunc 2>/dev/null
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

# 3. 检查单个 ELF 架构 (64-bit x86-64 little-endian)、大小基线与 SHA-256
check_one_target_file() {
    _cot_name="$1"
    _cot_f="$2"
    _cot_exp_size="$3"
    _cot_orig_sha="$4"
    _cot_patch_sha="$5"
    _cot_copy="$6"

    if [ ! -f "$_cot_f" ]; then
        echo "[错误] 文件不存在: $_cot_f" >&2
        exit 1
    fi
    _cot_magic="$(read_hex_compact "$_cot_f" 0 4)"
    _cot_cls_data="$(read_hex_compact "$_cot_f" 4 2)"
    _cot_mach="$(read_hex_compact "$_cot_f" 18 2)"
    if [ "${#_cot_magic}" -lt 8 ] || [ "$_cot_magic" != "7f454c46" ]; then
        echo "[错误] 非标准 ELF 文件: $_cot_f (magic=${_cot_magic:-<空>})" >&2
        exit 1
    fi
    if [ "$_cot_cls_data" != "0201" ] || [ "$_cot_mach" != "3e00" ]; then
        echo "[错误] 架构不匹配 (期望 x86-64 64-bit LE): $_cot_f (cls_data=$_cot_cls_data mach=$_cot_mach)" >&2
        echo "中止: 机器码补丁仅适用于 x86-64 架构！" >&2
        exit 1
    fi

    _cot_sz="$(trim "$(get_file_size "$_cot_f")")"
    _cot_mnt="[原件]"
    if is_mounted "$_cot_f"; then
        if mount_has_noexec "$_cot_f"; then
            _cot_mnt="[bind:noexec!]"
        else
            _cot_mnt="[bind]"
        fi
    fi

    _cot_sz_msg="${_cot_sz} B"
    if [ -n "$_cot_exp_size" ]; then
        if [ "$_cot_sz" = "$_cot_exp_size" ]; then
            _cot_sz_msg="${_cot_sz} B [大小匹配]"
        else
            _cot_sz_msg="${_cot_sz} B [大小不匹配! 期望 ${_cot_exp_size}]"
            SIZE_MISMATCH_COUNT="$(( SIZE_MISMATCH_COUNT + 1 ))"
        fi
    fi

    echo "  [ELF OK]${_cot_mnt} $_cot_name: $_cot_f (${_cot_sz_msg})"

    _cot_sha="$(get_file_sha256 "$_cot_f")"
    if [ -n "$_cot_sha" ]; then
        if [ -n "$_cot_orig_sha" ] && [ "$_cot_sha" = "$_cot_orig_sha" ]; then
            echo "    SHA256: $_cot_sha [匹配 2026.2.11 原厂]"
        elif [ -n "$_cot_patch_sha" ] && [ "$_cot_sha" = "$_cot_patch_sha" ]; then
            echo "    SHA256: $_cot_sha [匹配 2026.2.11 补丁基线]"
        else
            echo "    SHA256: $_cot_sha [与纯净基线不同（可能已叠加其他补丁或固件不同）]"
        fi
        if is_mounted "$_cot_f" && [ -f "$_cot_copy" ]; then
            _cot_csha="$(get_file_sha256 "$_cot_copy")"
            if [ -n "$_cot_csha" ] && [ "$_cot_sha" = "$_cot_csha" ]; then
                echo "    [bind 一致] 真实路径与副本 $_cot_copy SHA256 完全一致"
            elif [ -n "$_cot_csha" ]; then
                echo "    [bind 差异] 真实路径与副本 $_cot_copy SHA256 不一致"
            fi
        fi
    fi
}

check_targets_and_libs() {
    echo ""
    echo "=== 检查目标 ELF 架构、大小基线、SHA-256 与运行库 ==="
    SIZE_MISMATCH_COUNT=0
    if [ "$PATCH_PROFILE" = "p12-2026.2.11" ]; then
        check_one_target_file "GUI"    "$GUI_LIB"  "$P12_GUI_SIZE"  "$P12_GUI_ORIG_SHA"  "$P12_GUI_PATCH_SHA"  "$GUI_PATCH"
        check_one_target_file "VAPI"   "$VAPI_LIB" "$P12_VAPI_SIZE" "$P12_VAPI_ORIG_SHA" "$P12_VAPI_PATCH_SHA" "$VAPI_PATCH"
        check_one_target_file "Server" "$SRV_BIN"  "$P12_SRV_SIZE"  "$P12_SRV_ORIG_SHA"  "$P12_SRV_PATCH_SHA"  "$SRV_PATCH"
    else
        check_one_target_file "GUI"    "$GUI_LIB"  "" "" "" "$GUI_PATCH"
        check_one_target_file "VAPI"   "$VAPI_LIB" "" "" "" "$VAPI_PATCH"
        check_one_target_file "Server" "$SRV_BIN"  "" "" "" "$SRV_PATCH"
    fi

    if command -v ldd >/dev/null 2>&1; then
        echo "[动态运行库依赖检查 (ldd, 含 /usr/tesla/UI/lib)]"
        for _ctl_f in "$GUI_LIB" "$VAPI_LIB" "$SRV_BIN"; do
            _ctl_missing="$(LD_LIBRARY_PATH="/usr/tesla/UI/lib:${LD_LIBRARY_PATH:-}" ldd "$_ctl_f" 2>&1 | grep -i "not found" || true)"
            if [ -n "$_ctl_missing" ]; then
                echo "  [警告] $_ctl_f 存在未解析的运行库:"
                printf '%s\n' "$_ctl_missing" | while IFS= read -r _ctl_line; do
                    echo "    $_ctl_line"
                done
            else
                echo "  [LIB OK] $_ctl_f 动态库依赖解析正常"
            fi
        done
    else
        echo "  [跳过] 系统未安装 ldd，跳过动态库依赖检查。"
    fi
}

# 4. DataValue 只读观测（优先 ldvs，其次 gdv/lv；绝不用 sdv 当 getter）
read_datavalue() {
    _rdv_key="$1"
    _rdv_out=""
    if command -v ldvs >/dev/null 2>&1; then
        _rdv_line="$(ldvs 2>/dev/null | grep "^${_rdv_key}=" | { IFS= read -r _first && printf '%s' "$_first"; } || true)"
        if [ -n "$_rdv_line" ]; then
            _rdv_out="${_rdv_line#*=}"
        fi
    elif command -v gdv >/dev/null 2>&1; then
        _rdv_out="$(gdv "$_rdv_key" 2>/dev/null || true)"
    elif command -v lv >/dev/null 2>&1; then
        _rdv_out="$(lv "$_rdv_key" 2>/dev/null || true)"
    else
        printf '%s' "__NO_TOOL__"
        return 0
    fi
    trim "$_rdv_out"
}

check_datavalues_readonly() {
    echo ""
    echo "=== 只读观测车机 DataValue（p12-2026.2.11 不写入任何 DataValue/ConfigValue）==="
    _cdv_cam="$(read_datavalue "$DV_MOBILE_CAM")"
    if [ "$_cdv_cam" = "__NO_TOOL__" ]; then
        echo "  [提示] 未检测到 ldvs / gdv / lv 工具，跳过 DataValue 观测。"
        return 0
    fi
    echo "  $DV_MOBILE_CAM = ${_cdv_cam:-<空>}（生效后由原厂逻辑自动置为 true）"

    _cdv_feat="$(read_datavalue "$FEATURE_NAME")"
    echo "  $FEATURE_NAME = ${_cdv_feat:-<空>}（仅观测参考）"
}

# 可选兼容命令：仅当用户显式执行 enable-feature 或 restore 还原旧备份时才写入 sdv
set_feature_flag() {
    _sff_target="$1"
    echo ""
    echo "=== 经 sdv 设置功能开关: $FEATURE_NAME -> $_sff_target ==="
    if ! command -v sdv >/dev/null 2>&1; then
        echo "  [错误] 未找到 sdv 命令，无法自动写入 $FEATURE_NAME。" >&2
        return 1
    fi

    _sff_before="$(read_datavalue "$FEATURE_NAME")"
    if [ -n "$_sff_before" ] && [ "$_sff_before" != "__NO_TOOL__" ] && [ ! -f "$FEATURE_ORIG_FILE" ]; then
        mkdir -p "$BACKUP_DIR"
        printf '%s\n' "$_sff_before" > "$FEATURE_ORIG_FILE"
        echo "  已记录原值: $_sff_before -> $FEATURE_ORIG_FILE"
    fi

    echo "  执行写入: sdv $FEATURE_NAME $_sff_target"
    sdv "$FEATURE_NAME" "$_sff_target"

    _sff_after="$(read_datavalue "$FEATURE_NAME")"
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

# 5. 检查运行中进程实际映射的二进制是否与当前磁盘/挂载文件一致
verify_runtime_maps() {
    echo ""
    echo "=== 检查运行中进程内存映射 ==="
    for _vrm_proc in QtCar QtCarVehicle QtCarServer; do
        _vrm_pid=""
        if command -v pidof >/dev/null 2>&1; then
            _vrm_pid="$(pidof "$_vrm_proc" 2>/dev/null | { read -r _first _rest && printf '%s' "$_first"; } || true)"
        elif command -v pgrep >/dev/null 2>&1; then
            _vrm_pid="$(pgrep -x "$_vrm_proc" 2>/dev/null | { IFS= read -r _first && printf '%s' "$_first"; } || true)"
        fi

        if [ -n "$_vrm_pid" ] && [ -r "/proc/$_vrm_pid/maps" ]; then
            echo "  进程 $_vrm_proc (PID=$_vrm_pid):"
            for _vrm_item in libQtCarGUI.so.1.0.0 libQtCarVAPI.so.1.0.0 QtCarServer; do
                case "$_vrm_item" in
                    QtCarServer) _vrm_target="$SRV_BIN" ;;
                    *)           _vrm_target="/usr/tesla/UI/lib/$_vrm_item" ;;
                esac
                _vrm_range=""
                _vrm_mapped=""
                while read -r _addr _perms _off _dev _inode _path; do
                    case "${_path:-}" in
                        *"$_vrm_item"*)
                            _vrm_range="$_addr"
                            _vrm_mapped="$_path"
                            break
                            ;;
                    esac
                done < "/proc/$_vrm_pid/maps"

                if [ -n "$_vrm_range" ]; then
                    if [ -r "/proc/$_vrm_pid/map_files/$_vrm_range" ]; then
                        _vrm_hdisk="$(get_file_sha256 "$_vrm_target")"
                        _vrm_hmem="$(get_file_sha256 "/proc/$_vrm_pid/map_files/$_vrm_range")"
                        if [ -n "$_vrm_hdisk" ] && [ "$_vrm_hdisk" = "$_vrm_hmem" ]; then
                            echo "    [映射一致] $_vrm_item (SHA256 匹配当前磁盘/挂载文件)"
                        elif [ -n "$_vrm_hdisk" ] && [ -n "$_vrm_hmem" ]; then
                            echo "    [映射陈旧] $_vrm_item (进程仍在使用旧版本，请执行 restart-ui)"
                        else
                            echo "    [已映射] $_vrm_item -> $_vrm_mapped"
                        fi
                    else
                        echo "    [已映射] $_vrm_item -> $_vrm_mapped"
                    fi
                fi
            done
        fi
    done
}

# 6. 重启车机三大相关服务：qtcar / qtcar-vehicle / qtcar-carserver
restart_ui() {
    echo "=== 尝试重启车机 UI / VAPI / CarServer 服务 ==="
    _ru_restarted=""

    if command -v sv >/dev/null 2>&1; then
        _ru_candidates=""
        for _ru_dir in /etc/service /service; do
            [ -d "$_ru_dir" ] || continue
            # 按指南顺序优先探测三大核心服务
            for _ru_name in qtcar qtcar-vehicle qtcar-carserver; do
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
                    qtcar|qtcar-vehicle|qtcar-carserver) continue ;;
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
                if [ "$AUTO_YES" = "1" ]; then
                    _ru_ans="y"
                else
                    printf '执行 sv restart %s ? [Y/n] ' "$_ru_svc"
                    read -r _ru_ans || _ru_ans=""
                fi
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
                check_datavalues_readonly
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
    echo "用法: $0 {check|status|patch|patch-rw|restore|restart-ui|enable-feature}"
    echo "  check          - 只读核对 ELF 架构、大小基线、SHA-256、全部补丁点原字节及 DataValue 状态"
    echo "  status         - 查看 bind 挂载状态、SHA-256 一致性、各点字节、DataValue 及进程内存映射"
    echo "  patch          - [推荐/无损] 写入 $PATCH_DIR 副本(chmod 755) + mount --bind 覆盖（不动根分区、不改 DataValue）"
    echo "  patch-rw       - [持久化覆写] 挂载 / 为可写、备份至 $BACKUP_DIR 并原子替换原文件"
    echo "  restore        - 一键卸载 bind 挂载（若曾用 patch-rw 则从备份还原原文件；若有旧开关备份则一并还原）"
    echo "  restart-ui     - 重启 qtcar / qtcar-vehicle / qtcar-carserver 并校验 sv status、内存映射与 DataValue"
    echo "  enable-feature - [可选/旧版兼容] 单独经 sdv 将 $FEATURE_NAME 设为 true 并经 ldvs 回读校验"
    echo ""
    echo "环境变量:"
    echo "  PATCH_PROFILE=p12-2026.2.11 (默认, 3文件15点完整方案) | legacy-locale (旧版3点兼容方案)"
    echo "  PATCH_DIR=/var/car-menu     AUTO_YES=1 (自动确认重启)     FORCE_SIZE_MISMATCH=1"
    exit 1
}

# =====================================================================
# P12 2026.2.11 15 点补丁表（格式: id target_tag offset orig_hex patch_hex symbol）
# =====================================================================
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

tag_to_target_path() {
    case "$1" in
        GUI)    printf '%s' "$GUI_LIB" ;;
        VAPI)   printf '%s' "$VAPI_LIB" ;;
        Server) printf '%s' "$SRV_BIN" ;;
        *)      echo "错误: 未知目标标签 $1" >&2; exit 1 ;;
    esac
}

# 检查 P12 全部 15 个补丁点（只读）
inspect_p12_points() {
    echo ""
    echo "=== 逐点校验 P12 (2026.2.11) 全部 15 个补丁点 ==="
    INSPECT_TOTAL=0
    INSPECT_ORIG=0
    INSPECT_PATCHED=0
    INSPECT_MISMATCH=0

    # 避免管道子 shell 丢失计数变量，使用 here-doc 驱动主 shell 循环
    while read -r _id _tag _off _orig _patch _sym; do
        [ -n "${_id:-}" ] || continue
        _path="$(tag_to_target_path "$_tag")"
        _len="$(( ${#_orig} / 2 ))"
        _size="$(trim "$(get_file_size "$_path")")"
        if [ "$(( $_off + $_len ))" -gt "$_size" ]; then
            printf "  [越界!]  #%02d %-6s @ %-8s (%s): 超出文件大小 %s\n" "$_id" "$_tag" "$_off" "$_sym" "$_size" >&2
            INSPECT_MISMATCH="$(( INSPECT_MISMATCH + 1 ))"
            INSPECT_TOTAL="$(( INSPECT_TOTAL + 1 ))"
            continue
        fi
        _cur="$(read_hex_compact "$_path" "$_off" "$_len")"
        INSPECT_TOTAL="$(( INSPECT_TOTAL + 1 ))"
        if [ "$_cur" = "$_orig" ]; then
            INSPECT_ORIG="$(( INSPECT_ORIG + 1 ))"
            printf "  [原厂]   #%02d %-6s @ %-8s %-26s : %s -> %s\n" "$_id" "$_tag" "$_off" "$_sym" "$_cur" "$_patch"
        elif [ "$_cur" = "$_patch" ]; then
            INSPECT_PATCHED="$(( INSPECT_PATCHED + 1 ))"
            printf "  [已补丁] #%02d %-6s @ %-8s %-26s : %s\n" "$_id" "$_tag" "$_off" "$_sym" "$_cur"
        else
            INSPECT_MISMATCH="$(( INSPECT_MISMATCH + 1 ))"
            printf "  [不匹配] #%02d %-6s @ %-8s %-26s : 实际=%s (期望原厂=%s 或补丁=%s)\n" "$_id" "$_tag" "$_off" "$_sym" "$_cur" "$_orig" "$_patch" >&2
        fi
    done <<EOF
$P12_POINTS
EOF

    echo "  汇总: 共 ${INSPECT_TOTAL} 点 | 原厂=${INSPECT_ORIG} | 已补丁=${INSPECT_PATCHED} | 不匹配=${INSPECT_MISMATCH}"
}

# 旧版 legacy-locale 3 点校验（只读）
inspect_legacy_points() {
    echo ""
    echo "=== 检查旧版 legacy-locale 3 处偏移字节 ==="
    LEGACY_FIRST_B5=""
    LEGACY_ALL_SAME=1
    LEGACY_ALL_PATCHED=1
    LEGACY_IS_PADDING=0

    for _entry in "GUI:$GUI_LIB:$LEGACY_GUI_OFF_DEC" "VAPI:$VAPI_LIB:$LEGACY_VAPI_OFF_DEC" "Server:$SRV_BIN:$LEGACY_SRV_OFF_DEC"; do
        _tag="${_entry%%:*}"
        _rest="${_entry#*:}"
        _path="${_rest%%:*}"
        _off="${_rest#*:}"
        _size="$(trim "$(get_file_size "$_path")")"
        if [ "$(( $_off + 16 ))" -gt "$_size" ]; then
            echo "[越界] $_tag: 偏移 $_off 超出文件大小 $_size" >&2
            exit 1
        fi
        _b5="$(read_hex_compact "$_path" "$_off" 5)"
        _b16="$(read_hex_compact "$_path" "$_off" 16)"
        if [ "$_b5" = "$LEGACY_PATCH_HEX" ]; then
            _st="已打补丁"
        else
            _st="未打补丁"
            LEGACY_ALL_PATCHED=0
        fi
        printf "  [%s] %-6s @ %-10s : %s\n" "$_st" "$_tag" "$_off" "$_b16"
        if [ -z "$LEGACY_FIRST_B5" ]; then
            LEGACY_FIRST_B5="$_b5"
        elif [ "$_b5" != "$LEGACY_FIRST_B5" ]; then
            LEGACY_ALL_SAME=0
        fi
    done

    case "$LEGACY_FIRST_B5" in
        "0000000000"|"9090909090"|"cccccccccc"|"ffffffffff")
            LEGACY_IS_PADDING=1
            ;;
    esac
}

# 将全部补丁点写入指定的 3 个目标文件（副本或 .patched 临时文件）
write_all_points_to_files() {
    _w_gui="$1"
    _w_vapi="$2"
    _w_srv="$3"

    if [ "$PATCH_PROFILE" = "p12-2026.2.11" ]; then
        while read -r _id _tag _off _orig _patch _sym; do
            [ -n "${_id:-}" ] || continue
            case "$_tag" in
                GUI)    _dst="$_w_gui" ;;
                VAPI)   _dst="$_w_vapi" ;;
                Server) _dst="$_w_srv" ;;
            esac
            _len="$(( ${#_patch} / 2 ))"
            _before="$(read_hex_compact "$_dst" "$_off" "$_len")"
            if [ "$_before" != "$_orig" ] && [ "$_before" != "$_patch" ]; then
                echo "错误: 写入前复核失败 #$_id $_tag @ $_off ($_sym): 实际=$_before 期望=$_orig" >&2
                exit 1
            fi
            write_hex_bytes "$_dst" "$_off" "$_patch"
            _after="$(read_hex_compact "$_dst" "$_off" "$_len")"
            if [ "$_after" != "$_patch" ]; then
                echo "错误: 写入后校验失败 #$_id $_tag @ $_off ($_sym): 实际=$_after 期望=$_patch" >&2
                exit 1
            fi
            printf "  [写入 OK] #%02d %-6s @ %-8s %-26s = %s\n" "$_id" "$_tag" "$_off" "$_sym" "$_after"
        done <<EOF
$P12_POINTS
EOF
    else
        for _entry in "GUI:$_w_gui:$LEGACY_GUI_OFF_DEC" "VAPI:$_w_vapi:$LEGACY_VAPI_OFF_DEC" "Server:$_w_srv:$LEGACY_SRV_OFF_DEC"; do
            _tag="${_entry%%:*}"
            _rest="${_entry#*:}"
            _dst="${_rest%%:*}"
            _off="${_rest#*:}"
            write_hex_bytes "$_dst" "$_off" "$LEGACY_PATCH_HEX"
            _after="$(read_hex_compact "$_dst" "$_off" 5)"
            if [ "$_after" != "$LEGACY_PATCH_HEX" ]; then
                echo "错误: 写入后校验失败 $_tag @ $_off: 实际=$_after 期望=$LEGACY_PATCH_HEX" >&2
                exit 1
            fi
            printf "  [写入 OK] %-6s @ %-10s = %s\n" "$_tag" "$_off" "$_after"
        done
    fi
}

# 准备副本（若已存在则先核对大小防旧固件残留再叠加保留，统一 chmod 755）
prepare_copy_file() {
    _pcf_target="$1"
    _pcf_copy="$2"
    if [ -f "$_pcf_copy" ]; then
        _pcf_tsz="$(trim "$(get_file_size "$_pcf_target")")"
        _pcf_csz="$(trim "$(get_file_size "$_pcf_copy")")"
        if [ "$_pcf_tsz" != "$_pcf_csz" ]; then
            echo "错误: 已有副本 $_pcf_copy 大小 ($_pcf_csz) 与当前原厂文件 ($_pcf_tsz) 不符，可能是旧固件残留！" >&2
            echo "请先手动备份或删除 $_pcf_copy 后再重新运行。" >&2
            exit 1
        fi
        echo "  [叠加] 保留已有副本 (大小一致): $_pcf_copy"
    else
        cp -f "$_pcf_target" "$_pcf_copy"
        echo "  [新建] 已复制原件到副本: $_pcf_copy"
    fi
    chmod 755 "$_pcf_copy"
}

# 校验副本长度不变并核对 SHA-256
verify_copy_integrity() {
    _vci_name="$1"
    _vci_orig="$2"
    _vci_copy="$3"
    _vci_ref_sha="$4"

    _vci_osz="$(trim "$(get_file_size "$_vci_orig")")"
    _vci_csz="$(trim "$(get_file_size "$_vci_copy")")"
    if [ "$_vci_osz" != "$_vci_csz" ]; then
        echo "错误: $_vci_name 补丁后文件大小变化 (原=$_vci_osz 现=$_vci_csz)！" >&2
        exit 1
    fi
    _vci_sha="$(get_file_sha256 "$_vci_copy")"
    if [ -n "$_vci_sha" ]; then
        if [ -n "$_vci_ref_sha" ] && [ "$_vci_sha" = "$_vci_ref_sha" ]; then
            echo "  [SHA256 OK] $_vci_name 副本长度=$_vci_csz B | SHA256=$_vci_sha (匹配指南基线)"
        else
            echo "  [SHA256]    $_vci_name 副本长度=$_vci_csz B | SHA256=$_vci_sha"
        fi
    fi
}

# 执行单个 mount --bind，校验无 noexec 且真实路径 SHA-256 与副本一致
apply_bind_mount() {
    _abm_name="$1"
    _abm_target="$2"
    _abm_copy="$3"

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

    _abm_csha="$(get_file_sha256 "$_abm_copy")"
    _abm_lsha="$(get_file_sha256 "$_abm_target")"
    if [ -n "$_abm_csha" ] && [ "$_abm_csha" != "$_abm_lsha" ]; then
        echo "错误: 挂载后真实路径 SHA256 与副本不一致 ($_abm_target)！" >&2
        exit 1
    fi
    printf "  [MOUNT OK] %-6s -> %s (bind -> %s, exec OK, SHA256 一致)\n" "$_abm_name" "$_abm_target" "$_abm_copy"
}

validate_before_patch() {
    if [ "$PATCH_PROFILE" = "p12-2026.2.11" ]; then
        if [ "$SIZE_MISMATCH_COUNT" -ne 0 ] && [ "$FORCE_SIZE_MISMATCH" != "1" ]; then
            echo ""
            echo "中止: 检测到 ${SIZE_MISMATCH_COUNT} 个文件大小与 2026.2.11 基线不符！固件版本不匹配，未做任何修改。" >&2
            echo "（如确认仅因特殊原因需强行继续，可设置 FORCE_SIZE_MISMATCH=1）" >&2
            exit 1
        fi
        if [ "$INSPECT_MISMATCH" -ne 0 ]; then
            echo ""
            echo "中止: 有 ${INSPECT_MISMATCH} 个补丁点原字节不匹配！固件版本不匹配，未对系统做任何修改。" >&2
            exit 1
        fi
    else
        if [ "$LEGACY_IS_PADDING" -eq 1 ]; then
            echo ""
            echo "中止: 偏移处为填充字节 ($LEGACY_FIRST_B5)，绝非有效函数入口！未对系统做任何修改。" >&2
            exit 1
        fi
        if [ "$LEGACY_ALL_SAME" -ne 1 ]; then
            echo ""
            echo "中止: 三个文件原字节不一致，大概率固件版本不匹配，未对系统做任何修改！" >&2
            exit 1
        fi
        if [ -n "$EXPECTED_ORIG_B5" ]; then
            _exp_clean="$(printf '%s' "$EXPECTED_ORIG_B5" | while IFS= read -r _l; do for _w in $_l; do printf '%s' "$_w"; done; done)"
            if [ "$LEGACY_FIRST_B5" != "$_exp_clean" ]; then
                echo ""
                echo "中止: 实际原字节 ($LEGACY_FIRST_B5) 与 EXPECTED_ORIG_B5 ($_exp_clean) 不一致！" >&2
                exit 1
            fi
        fi
    fi
}

[ "$#" -eq 1 ] || usage
MODE="$1"

if [ "$(id -u)" -ne 0 ]; then
    echo "错误: 请使用 root 权限运行此脚本。" >&2
    exit 1
fi

case "$PATCH_PROFILE" in
    p12-2026.2.11|legacy-locale) ;;
    *)
        echo "错误: 不支持的 PATCH_PROFILE=$PATCH_PROFILE（可选: p12-2026.2.11 | legacy-locale）" >&2
        exit 1
        ;;
esac

if [ "$MODE" = "enable-feature" ]; then
    set_feature_flag "true"
    exit $?
fi

check_tools
SRV_BIN="$(find_qtcar_server)"

GUI_PATCH="$PATCH_DIR/libGUI.patch"
VAPI_PATCH="$PATCH_DIR/libVAPI.patch"
SRV_PATCH="$PATCH_DIR/QtCarServer.patch"

if [ "$MODE" = "restart-ui" ]; then
    restart_ui
    exit 0
fi

check_targets_and_libs

case "$MODE" in
    check)
        if [ "$PATCH_PROFILE" = "p12-2026.2.11" ]; then
            inspect_p12_points
            echo ""
            if [ "$INSPECT_MISMATCH" -ne 0 ] || { [ "$SIZE_MISMATCH_COUNT" -ne 0 ] && [ "$FORCE_SIZE_MISMATCH" != "1" ]; }; then
                echo "结论: 基线校验未通过（大小不匹配=${SIZE_MISMATCH_COUNT}，点位不匹配=${INSPECT_MISMATCH}），请勿直接打补丁！" >&2
                check_datavalues_readonly
                exit 2
            elif [ "$INSPECT_PATCHED" -eq "$INSPECT_TOTAL" ]; then
                echo "结论: 全部 ${INSPECT_TOTAL} 个补丁点均已生效。"
            else
                echo "结论: 全部 ${INSPECT_TOTAL} 个补丁点校验通过（原厂=${INSPECT_ORIG}，已补丁=${INSPECT_PATCHED}），满足补丁条件。"
            fi
        else
            inspect_legacy_points
            echo ""
            if [ "$LEGACY_ALL_PATCHED" -eq 1 ]; then
                echo "结论: 三个文件均已写入旧版补丁 ($LEGACY_PATCH_HEX)。"
            elif [ "$LEGACY_IS_PADDING" -eq 1 ] || [ "$LEGACY_ALL_SAME" -ne 1 ]; then
                echo "警告: 原字节校验未通过，请勿直接打补丁。" >&2
                check_datavalues_readonly
                exit 2
            else
                echo "结论: 三个文件前 5 字节一致 ($LEGACY_FIRST_B5)，满足旧版补丁前置条件。"
            fi
        fi
        check_datavalues_readonly
        ;;

    status)
        if [ "$PATCH_PROFILE" = "p12-2026.2.11" ]; then
            inspect_p12_points
        else
            inspect_legacy_points
        fi
        check_datavalues_readonly
        verify_runtime_maps
        ;;

    patch)
        # 默认推荐模式：不挂载 / 为可写，不改任何 DataValue/ConfigValue，仅写副本并 mount --bind
        if [ "$PATCH_PROFILE" = "p12-2026.2.11" ]; then
            inspect_p12_points
            if [ "$INSPECT_MISMATCH" -eq 0 ] && [ "$INSPECT_PATCHED" -eq "$INSPECT_TOTAL" ]; then
                echo ""
                echo "全部 ${INSPECT_TOTAL} 个补丁点均已生效，无需重复写入。"
                check_datavalues_readonly
                verify_runtime_maps
                exit 0
            fi
        else
            inspect_legacy_points
            if [ "$LEGACY_ALL_PATCHED" -eq 1 ]; then
                echo ""
                echo "旧版 3 处补丁点均已生效，无需重复写入。"
                check_datavalues_readonly
                verify_runtime_maps
                exit 0
            fi
        fi

        validate_before_patch

        echo ""
        echo "模式: 无损 mount --bind（profile=$PATCH_PROFILE）"
        echo "说明: 不挂载根分区可写、不动 /usr 原件、不写任何 DataValue/ConfigValue；断电/重启后自动回到原厂。"
        echo "副本目录: $PATCH_DIR（chmod 755；若已有副本则叠加写入，与同目录其他补丁共存）"
        printf '确认继续执行无损打补丁并挂载？输入 yes 确认: '
        read -r ans || ans=""
        if [ "$ans" != "yes" ]; then
            echo "已取消（未对系统做任何修改）。"
            exit 0
        fi

        echo ""
        echo "=== 1. 准备 $PATCH_DIR 副本（chmod 755）并写入补丁 ==="
        mkdir -p "$PATCH_DIR"
        prepare_copy_file "$GUI_LIB"  "$GUI_PATCH"
        prepare_copy_file "$VAPI_LIB" "$VAPI_PATCH"
        prepare_copy_file "$SRV_BIN"  "$SRV_PATCH"

        write_all_points_to_files "$GUI_PATCH" "$VAPI_PATCH" "$SRV_PATCH"

        echo ""
        echo "=== 2. 校验副本长度与 SHA-256 ==="
        if [ "$PATCH_PROFILE" = "p12-2026.2.11" ]; then
            verify_copy_integrity "GUI"    "$GUI_LIB"  "$GUI_PATCH"  "$P12_GUI_PATCH_SHA"
            verify_copy_integrity "VAPI"   "$VAPI_LIB" "$VAPI_PATCH" "$P12_VAPI_PATCH_SHA"
            verify_copy_integrity "Server" "$SRV_BIN"  "$SRV_PATCH"  "$P12_SRV_PATCH_SHA"
        else
            verify_copy_integrity "GUI"    "$GUI_LIB"  "$GUI_PATCH"  ""
            verify_copy_integrity "VAPI"   "$VAPI_LIB" "$VAPI_PATCH" ""
            verify_copy_integrity "Server" "$SRV_BIN"  "$SRV_PATCH"  ""
        fi

        echo ""
        echo "=== 3. 执行 mount --bind 并校验 exec 权限（任一失败自动全量回滚）==="
        BIND_MOUNTED_LIST=""
        trap 'rollback_bind_mounts' EXIT INT TERM
        apply_bind_mount "GUI"    "$GUI_LIB"  "$GUI_PATCH"
        apply_bind_mount "VAPI"   "$VAPI_LIB" "$VAPI_PATCH"
        apply_bind_mount "Server" "$SRV_BIN"  "$SRV_PATCH"
        trap - EXIT INT TERM
        BIND_MOUNTED_LIST=""

        sync
        echo ""
        echo "=== 全部完成（无损 bind 模式，零 DataValue 修改）==="
        echo "下一步: 运行 sh $0 restart-ui 重启 qtcar / qtcar-vehicle / qtcar-carserver 使补丁生效。"
        echo "提示: 重启/断电后 bind 挂载自动消失，原厂库未改动任何字节。"
        ;;

    patch-rw)
        # 持久化覆写模式：挂载根分区可写并原子替换原文件
        if [ "$PATCH_PROFILE" = "p12-2026.2.11" ]; then
            inspect_p12_points
            if [ "$INSPECT_MISMATCH" -eq 0 ] && [ "$INSPECT_PATCHED" -eq "$INSPECT_TOTAL" ]; then
                echo ""
                echo "全部 ${INSPECT_TOTAL} 个补丁点均已生效，无需重复写入。"
                exit 0
            fi
        else
            inspect_legacy_points
            if [ "$LEGACY_ALL_PATCHED" -eq 1 ]; then
                echo ""
                echo "旧版 3 处补丁点均已生效，无需重复写入。"
                exit 0
            fi
        fi

        validate_before_patch

        echo ""
        echo "警告: patch-rw 将挂载根分区 / 为可写并直接替换 /usr 下的原厂文件！"
        printf '确认继续持久化覆写？输入 yes 确认: '
        read -r ans || ans=""
        if [ "$ans" != "yes" ]; then
            echo "已取消（未对系统做任何修改）。"
            exit 0
        fi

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

        echo "=== 3. 修改临时副本、逐点校验并原子替换 ==="
        _tmp_gui="${GUI_LIB}.patched"
        _tmp_vapi="${VAPI_LIB}.patched"
        _tmp_srv="${SRV_BIN}.patched"
        trap 'rm -f "$_tmp_gui" "$_tmp_vapi" "$_tmp_srv"' EXIT INT TERM
        cp -a "$GUI_LIB"  "$_tmp_gui"
        cp -a "$VAPI_LIB" "$_tmp_vapi"
        cp -a "$SRV_BIN"  "$_tmp_srv"

        write_all_points_to_files "$_tmp_gui" "$_tmp_vapi" "$_tmp_srv"

        if [ "$PATCH_PROFILE" = "p12-2026.2.11" ]; then
            verify_copy_integrity "GUI"    "$GUI_LIB"  "$_tmp_gui"  "$P12_GUI_PATCH_SHA"
            verify_copy_integrity "VAPI"   "$VAPI_LIB" "$_tmp_vapi" "$P12_VAPI_PATCH_SHA"
            verify_copy_integrity "Server" "$SRV_BIN"  "$_tmp_srv"  "$P12_SRV_PATCH_SHA"
        else
            verify_copy_integrity "GUI"    "$GUI_LIB"  "$_tmp_gui"  ""
            verify_copy_integrity "VAPI"   "$VAPI_LIB" "$_tmp_vapi" ""
            verify_copy_integrity "Server" "$SRV_BIN"  "$_tmp_srv"  ""
        fi

        mv -f "$_tmp_gui"  "$GUI_LIB"
        mv -f "$_tmp_vapi" "$VAPI_LIB"
        mv -f "$_tmp_srv"  "$SRV_BIN"
        trap - EXIT INT TERM

        sync
        echo ""
        echo "=== 全部完成（持久化覆写模式）==="
        echo "下一步: 运行 sh $0 restart-ui 或 reboot 使补丁生效。"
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

        # 仅当曾显式运行过 enable-feature 并留有原值记录时才还原
        if [ -f "$FEATURE_ORIG_FILE" ]; then
            _orig_line=""
            IFS= read -r _orig_line < "$FEATURE_ORIG_FILE" || true
            _orig_raw="$(trim "$_orig_line")"
            _orig_feat="${_orig_raw##* }"
            if [ -n "$_orig_feat" ]; then
                echo ""
                echo "=== 还原旧开关 $FEATURE_NAME -> $_orig_feat ==="
                set_feature_flag "$_orig_feat" || true
            fi
        fi

        sync
        echo ""
        echo "还原完成，请运行 sh $0 restart-ui 或 reboot 生效。"
        ;;

    *)
        usage
        ;;
esac
