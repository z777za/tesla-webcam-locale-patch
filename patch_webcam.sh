#!/usr/bin/env bash
set -euo pipefail

# 补全车机常见 PATH，防止 SSH 默认环境找不到 sdv/gdv/lv/sv 等工具
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/tesla/bin:/usr/tesla/UI/bin"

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

# 纯 Bash 去除首尾空白和 CR
trim() {
    local s="$1"
    s="${s//$'\r'/}"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# 1. 运行环境与工具检查（支持无 Python 自动降级到 od -j / dd）
check_tools() {
    echo "=== 检查系统工具与运行环境 ==="
    local missing_req=0
    local req_tools=(id mkdir cp mv mount umount sync grep)
    local opt_tools=(python3 dd od wc stat sha256sum sdv gdv lv ldd readelf objdump xxd hexdump pidof pgrep find readlink sv killall)

    echo "[必需基础工具]"
    for t in "${req_tools[@]}"; do
        if command -v "$t" >/dev/null 2>&1; then
            printf "  [OK] %-10s -> %s\n" "$t" "$(command -v "$t")"
        else
            printf "  [缺失] %-8s (必需)\n" "$t"
            missing_req=1
        fi
    done

    echo "[二进制引擎与辅助工具]"
    for t in "${opt_tools[@]}"; do
        if command -v "$t" >/dev/null 2>&1; then
            printf "  [OK] %-10s -> %s\n" "$t" "$(command -v "$t")"
        else
            printf "  [--] %-10s (未安装)\n" "$t"
        fi
    done

    if [[ "$missing_req" -ne 0 ]]; then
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
        if [[ "$OD_HAS_SEEK" -eq 1 ]]; then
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
    local path="$1"
    if [[ "$BYTE_ENGINE" == "python3" ]]; then
        python3 -c 'import os, sys; print(os.path.getsize(sys.argv[1]))' "$path"
    elif command -v stat >/dev/null 2>&1; then
        stat -c '%s' "$path" 2>/dev/null || wc -c < "$path"
    else
        wc -c < "$path"
    fi
}

# 读取指定偏移的 N 个字节，返回单空格分隔的小写十六进制
read_hex_bytes() {
    local path="$1"
    local offset="$2"
    local count="$3"
    if [[ "$BYTE_ENGINE" == "python3" ]]; then
        python3 - "$path" "$offset" "$count" <<'PYEOF'
import sys
path, off, cnt = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
with open(path, "rb") as f:
    f.seek(off)
    print(f.read(cnt).hex(" "))
PYEOF
    elif [[ "$OD_HAS_SEEK" -eq 1 ]]; then
        local raw
        raw="$(od -An -tx1 -j "$offset" -N "$count" "$path" 2>/dev/null)"
        set -- $raw
        printf '%s' "$*"
    else
        local raw
        raw="$(dd if="$path" bs=1 skip="$offset" count="$count" 2>/dev/null | od -An -tx1)"
        set -- $raw
        printf '%s' "$*"
    fi
}

# 向副本文件的指定偏移写入 5 字节补丁
write_patch_bytes() {
    local tmp_path="$1"
    local offset="$2"
    if [[ "$BYTE_ENGINE" == "python3" ]]; then
        python3 - "$tmp_path" "$offset" "$PATCH_HEX" <<'PYEOF'
import os, sys
path, off, data = sys.argv[1], int(sys.argv[2]), bytes.fromhex(sys.argv[3])
with open(path, "r+b") as f:
    f.seek(off)
    f.write(data)
    f.flush()
    os.fsync(f.fileno())
PYEOF
    else
        printf "$PATCH_OCT" | dd of="$tmp_path" bs=1 seek="$offset" conv=notrunc 2>/dev/null
    fi
}

# 纯 Bash 检查路径是否已作为挂载点存在
is_mounted() {
    local target="$1"
    local dev mnt rest
    if [[ -r /proc/mounts ]]; then
        while read -r dev mnt rest; do
            if [[ "$mnt" == "$target" ]]; then
                return 0
            fi
        done < /proc/mounts
    fi
    return 1
}

# 2. 自动定位 QtCarServer
find_qtcar_server() {
    if [[ -f "/usr/tesla/UI/bin/QtCarServer" ]]; then
        echo "/usr/tesla/UI/bin/QtCarServer"
        return
    fi
    if command -v pgrep >/dev/null 2>&1 && command -v readlink >/dev/null 2>&1; then
        local pid exe
        pid="$(pgrep -x QtCarServer 2>/dev/null | { read -r first && echo "$first"; } || true)"
        if [[ -n "$pid" && -r "/proc/$pid/exe" ]]; then
            exe="$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)"
            if [[ -n "$exe" && -f "$exe" ]]; then
                echo "$exe"
                return
            fi
        fi
    fi
    if command -v find >/dev/null 2>&1; then
        local found
        found="$(find /usr/tesla -name QtCarServer -type f 2>/dev/null | { read -r first && echo "$first"; } || true)"
        if [[ -n "$found" ]]; then
            echo "$found"
            return
        fi
    fi
    echo "错误: 未找到 QtCarServer，请手动修改脚本中的路径。" >&2
    exit 1
}

# 3. 检查 ELF 架构 (64-bit x86-64 little-endian) 及动态运行库依赖
check_elf_and_libs() {
    local files=("$@")
    echo ""
    echo "=== 检查目标 ELF 架构与动态运行库 ==="
    for f in "${files[@]}"; do
        if [[ ! -f "$f" ]]; then
            echo "[错误] 文件不存在: $f" >&2
            exit 1
        fi
        local hdr_hex
        hdr_hex="$(read_hex_bytes "$f" 0 20)"
        local b=($hdr_hex)
        if [[ "${#b[@]}" -lt 20 || "${b[0]}${b[1]}${b[2]}${b[3]}" != "7f454c46" ]]; then
            echo "[错误] 非标准 ELF 文件: $f" >&2
            exit 1
        fi
        # EI_CLASS=02 (64-bit), EI_DATA=01 (little-endian), e_machine=3e 00 (62 = x86-64)
        if [[ "${b[4]}" != "02" || "${b[5]}" != "01" || "${b[18]}${b[19]}" != "3e00" ]]; then
            echo "[错误] 架构不匹配 (期望 x86-64 64-bit LE): $f (class=${b[4]} data=${b[5]} machine=${b[18]}${b[19]})" >&2
            echo "中止: 补丁字节 $PATCH_HEX 仅适用于 x86-64 架构！" >&2
            exit 1
        fi
        local sz
        sz="$(trim "$(get_file_size "$f")")"
        echo "  [ELF OK] x86-64 64-bit (${sz} bytes): $f"
    done

    if command -v ldd >/dev/null 2>&1; then
        echo "[动态运行库依赖检查 (ldd, 含 /usr/tesla/UI/lib)]"
        for f in "${files[@]}"; do
            local missing
            missing="$(LD_LIBRARY_PATH="/usr/tesla/UI/lib:${LD_LIBRARY_PATH:-}" ldd "$f" 2>&1 | grep -i "not found" || true)"
            if [[ -n "$missing" ]]; then
                echo "  [警告] $f 存在未解析的运行库:"
                while IFS= read -r line; do
                    echo "    $line"
                done <<< "$missing"
            else
                echo "  [LIB OK] $f 动态库依赖解析正常"
            fi
        done
    else
        echo "  [跳过] 系统未安装 ldd，跳过动态库依赖检查。"
    fi
}

# 4. 读取 FEATURE_CamViewerServiceEnabled 当前值（优先 gdv，其次 lv，再次 sdv）
read_feature_value() {
    local out=""
    if command -v gdv >/dev/null 2>&1; then
        out="$(gdv "$FEATURE_NAME" 2>/dev/null || true)"
    elif command -v lv >/dev/null 2>&1; then
        out="$(lv "$FEATURE_NAME" 2>/dev/null || true)"
    elif command -v sdv >/dev/null 2>&1; then
        out="$(sdv "$FEATURE_NAME" 2>/dev/null || true)"
    else
        printf '%s' "__NO_TOOL__"
        return
    fi
    trim "$out"
}

check_feature_flag() {
    echo ""
    echo "=== 检查功能开关: $FEATURE_NAME（娱乐/媒体 → 摄像头实时查看服务）==="
    local val
    val="$(read_feature_value)"
    if [[ "$val" == "__NO_TOOL__" ]]; then
        echo "  [警告] 未检测到 sdv / gdv / lv 工具，无法直接读取 $FEATURE_NAME。"
        return
    fi

    if [[ -z "$val" ]]; then
        echo "  [提示] 读取结果为空（可能该 key 当前未设置或需要指定参数）。"
    elif printf '%s\n' "$val" | grep -qiE '(^|[=[:space:]])true$'; then
        echo "  [已打开] $FEATURE_NAME = $val"
    else
        echo "  [未打开] $FEATURE_NAME = $val（目标值: true）"
    fi
}

# 经 sdv 写入开关并回读校验
set_feature_flag() {
    local target_val="$1"
    echo ""
    echo "=== 经 sdv 设置功能开关: $FEATURE_NAME -> $target_val ==="
    if ! command -v sdv >/dev/null 2>&1; then
        echo "  [错误] 未找到 sdv 命令，无法自动写入 $FEATURE_NAME。" >&2
        return 1
    fi

    local before_val
    before_val="$(read_feature_value)"
    if [[ -n "$before_val" && "$before_val" != "__NO_TOOL__" && ! -f "$FEATURE_ORIG_FILE" ]]; then
        mkdir -p "$BACKUP_DIR"
        printf '%s\n' "$before_val" > "$FEATURE_ORIG_FILE"
        echo "  已记录原值: $before_val -> $FEATURE_ORIG_FILE"
    fi

    echo "  执行写入: sdv $FEATURE_NAME $target_val"
    sdv "$FEATURE_NAME" "$target_val"

    local after_val
    after_val="$(read_feature_value)"
    echo "  回读结果: ${after_val:-<空>}"
    if printf '%s\n' "$after_val" | grep -qiE "(^|[=[:space:]])${target_val}$"; then
        echo "  [校验通过] $FEATURE_NAME 已确认为 $target_val"
        return 0
    else
        echo "  [校验警告] 回读值 (${after_val:-<空>}) 与期望值 ($target_val) 不完全匹配，请手动确认。" >&2
        return 1
    fi
}

# 5. 检查运行中进程实际映射的二进制是否与补丁一致
verify_runtime_maps() {
    echo ""
    echo "=== 检查运行中进程内存映射 ==="
    local pid="" proc_name=""
    for proc_name in QtCar QtCarServer; do
        if command -v pidof >/dev/null 2>&1; then
            pid="$(pidof "$proc_name" 2>/dev/null | { read -r first _ && echo "$first"; } || true)"
        elif command -v pgrep >/dev/null 2>&1; then
            pid="$(pgrep -x "$proc_name" 2>/dev/null | { read -r first && echo "$first"; } || true)"
        fi
        if [[ -n "$pid" && -r "/proc/$pid/maps" ]]; then
            echo "  进程 $proc_name (PID=$pid):"
            local lib_name target_path
            for lib_name in libQtCarGUI.so.1.0.0 libQtCarVAPI.so.1.0.0; do
                target_path="/usr/tesla/UI/lib/$lib_name"
                local range="" mapped_path="" line addr perms off dev inode path
                while read -r addr perms off dev inode path; do
                    if [[ "$path" == *"$lib_name"* ]]; then
                        range="$addr"
                        mapped_path="$path"
                        break
                    fi
                done < "/proc/$pid/maps"

                if [[ -n "$range" ]]; then
                    if command -v sha256sum >/dev/null 2>&1 && [[ -r "/proc/$pid/map_files/$range" ]]; then
                        local h_disk h_mem
                        h_disk="$(sha256sum "$target_path" 2>/dev/null | { read -r h _ && echo "$h"; } || true)"
                        h_mem="$(sha256sum "/proc/$pid/map_files/$range" 2>/dev/null | { read -r h _ && echo "$h"; } || true)"
                        if [[ -n "$h_disk" && "$h_disk" == "$h_mem" ]]; then
                            echo "    [映射一致] $lib_name (SHA256 匹配当前磁盘/挂载文件)"
                        else
                            echo "    [映射陈旧] $lib_name (进程仍在使用旧版本，请执行 restart-ui)"
                        fi
                    else
                        echo "    [已映射] $lib_name -> $mapped_path"
                    fi
                fi
            done
        fi
    done
}

# 6. 重启车机 UI 与 VAPI 相关服务（覆盖 qtcar 与 qtcar-vehicle）
restart_ui() {
    echo "=== 尝试重启车机 UI 与 VAPI 服务 ==="
    local restarted=()

    if command -v sv >/dev/null 2>&1; then
        local svc_dir svc svc_name
        local candidates=()
        for svc_dir in /etc/service /service; do
            [[ -d "$svc_dir" ]] || continue
            # 优先精确匹配常见服务名，再匹配其他 *qtcar* / *carserver*
            for svc_name in qtcar qtcar-vehicle; do
                if [[ -e "$svc_dir/$svc_name" ]]; then
                    candidates+=("$svc_dir/$svc_name")
                fi
            done
            for svc in "$svc_dir"/*; do
                [[ -e "$svc" ]] || continue
                svc_name="${svc##*/}"
                [[ "$svc_name" == "qtcar" || "$svc_name" == "qtcar-vehicle" ]] && continue
                case "$svc_name" in
                    *qtcar*|*QtCar*|*carserver*|*CarServer*)
                        candidates+=("$svc")
                        ;;
                esac
            done
        done

        if [[ "${#candidates[@]}" -gt 0 ]]; then
            echo "检测到以下 runit 服务:"
            for svc in "${candidates[@]}"; do
                echo "  - $svc"
            done
            for svc in "${candidates[@]}"; do
                read -r -p "执行 sv restart $svc ? [Y/n] " ans
                if [[ -z "$ans" || "$ans" == "y" || "$ans" == "Y" ]]; then
                    sv restart "$svc"
                    restarted+=("$svc")
                    echo "  已触发重启: $svc"
                fi
            done

            if [[ "${#restarted[@]}" -gt 0 ]]; then
                echo "等待 5 秒确认服务状态..."
                sleep 5
                for svc in "${restarted[@]}"; do
                    sv status "$svc" || true
                done
                verify_runtime_maps
                return 0
            fi
        fi
    fi

    if command -v killall >/dev/null 2>&1; then
        echo "未重启 runit 服务，可通过结束 QtCarServer 让系统自动拉起。"
        read -r -p "执行 killall QtCarServer ? [y/N] " ans
        if [[ "$ans" == "y" || "$ans" == "Y" ]]; then
            killall QtCarServer || true
            echo "已发送结束信号，等待车机 UI 自动重启..."
            return 0
        fi
    fi

    echo "未自动重启。你可以手动执行 reboot 或长按方向盘双滚轮重启车机。"
}

usage() {
    echo "用法: $0 {check|status|patch|patch-rw|enable-feature|restore|restart-ui}"
    echo "  check          - 只读检查环境/运行库/ELF架构、三处原字节一致性，以及 $FEATURE_NAME 状态"
    echo "  status         - 查看当前 bind 挂载状态、偏移字节、开关状态及进程实际内存映射"
    echo "  patch          - [推荐/无损] 写入 $PATCH_DIR 副本 + mount --bind 覆盖（不动根分区），并开启 $FEATURE_NAME"
    echo "  patch-rw       - [持久化覆写] 挂载 / 为可写、备份至 $BACKUP_DIR 并原子替换原文件（重启后仍保留）"
    echo "  enable-feature - 单独经 sdv 将 $FEATURE_NAME 设为 true 并回读校验"
    echo "  restore        - 一键卸载 bind 挂载（若曾用 patch-rw 则从 $BACKUP_DIR 还原原文件）并恢复 $FEATURE_NAME"
    echo "  restart-ui     - 重启 qtcar / qtcar-vehicle 等相关服务并校验进程内存映射"
    exit 1
}

[[ $# -eq 1 ]] || usage
MODE="$1"

if [[ "$(id -u)" -ne 0 ]]; then
    echo "错误: 请使用 root 权限运行此脚本。" >&2
    exit 1
fi

if [[ "$MODE" == "restart-ui" ]]; then
    restart_ui
    exit 0
fi

if [[ "$MODE" == "enable-feature" ]]; then
    set_feature_flag "true"
    exit $?
fi

check_tools
SRV_BIN="$(find_qtcar_server)"

GUI_PATCH="$PATCH_DIR/libGUI.patch"
VAPI_PATCH="$PATCH_DIR/libVAPI.patch"
SRV_PATCH="$PATCH_DIR/QtCarServer.patch"

GUI_OFF_DEC=$((GUI_OFF_HEX))
VAPI_OFF_DEC=$((VAPI_OFF_HEX))
SRV_OFF_DEC=$((SRV_OFF_HEX))

echo ""
echo "目标文件:"
echo "  GUI    : $GUI_LIB @ $GUI_OFF_HEX ($GUI_OFF_DEC)"
echo "  VAPI   : $VAPI_LIB @ $VAPI_OFF_HEX ($VAPI_OFF_DEC)"
echo "  Server : $SRV_BIN @ $SRV_OFF_HEX ($SRV_OFF_DEC)"

check_elf_and_libs "$GUI_LIB" "$VAPI_LIB" "$SRV_BIN"

# 通用偏移读取与一致性检验（只读）
inspect_offsets() {
    local names=("GUI" "VAPI" "Server")
    local paths=("$GUI_LIB" "$VAPI_LIB" "$SRV_BIN")
    local hex_offs=("$GUI_OFF_HEX" "$VAPI_OFF_HEX" "$SRV_OFF_HEX")
    local dec_offs=("$GUI_OFF_DEC" "$VAPI_OFF_DEC" "$SRV_OFF_DEC")

    echo ""
    echo "=== 检查偏移处字节 ==="
    INSPECT_FIRST_B5=""
    INSPECT_ALL_SAME=1
    INSPECT_ALL_PATCHED=1
    INSPECT_IS_PADDING=0

    local i size b16 b5 status mnt_tag
    for i in 0 1 2; do
        size="$(trim "$(get_file_size "${paths[$i]}")")"
        if (( dec_offs[i] + 16 > size )); then
            echo "[越界] ${names[$i]}: 偏移 ${hex_offs[$i]} 超出文件大小 $size" >&2
            exit 1
        fi
        b16="$(read_hex_bytes "${paths[$i]}" "${dec_offs[$i]}" 16)"
        set -- $b16
        b5="$1 $2 $3 $4 $5"
        if [[ "$b5" == "$PATCH_HEX" ]]; then
            status="已打补丁"
        else
            status="未打补丁"
            INSPECT_ALL_PATCHED=0
        fi
        if is_mounted "${paths[$i]}"; then
            mnt_tag="[bind]"
        else
            mnt_tag="[原件]"
        fi
        printf "[%s]%s %-6s @ %-10s: %s\n" "$status" "$mnt_tag" "${names[$i]}" "${hex_offs[$i]}" "$b16"

        if [[ -z "$INSPECT_FIRST_B5" ]]; then
            INSPECT_FIRST_B5="$b5"
        elif [[ "$b5" != "$INSPECT_FIRST_B5" ]]; then
            INSPECT_ALL_SAME=0
        fi
    done

    # 防误判：拒绝明显填充区字节
    case "$INSPECT_FIRST_B5" in
        "00 00 00 00 00"|"90 90 90 90 90"|"cc cc cc cc cc"|"ff ff ff ff ff")
            INSPECT_IS_PADDING=1
            ;;
    esac
}

validate_before_patch() {
    if [[ "$INSPECT_IS_PADDING" -eq 1 ]]; then
        echo ""
        echo "中止: 偏移处为填充字节 ($INSPECT_FIRST_B5)，绝非有效函数入口！未对系统做任何修改。" >&2
        exit 1
    fi
    if [[ "$INSPECT_ALL_SAME" -ne 1 ]]; then
        echo ""
        echo "中止: 三个文件原字节不一致，大概率固件版本不匹配，未对系统做任何修改！" >&2
        exit 1
    fi
    if [[ -n "$EXPECTED_ORIG_B5" && "$INSPECT_FIRST_B5" != "$EXPECTED_ORIG_B5" ]]; then
        echo ""
        echo "中止: 实际原字节 ($INSPECT_FIRST_B5) 与 EXPECTED_ORIG_B5 ($EXPECTED_ORIG_B5) 不一致！" >&2
        exit 1
    fi
}

case "$MODE" in
    check)
        inspect_offsets
        if [[ "$INSPECT_ALL_PATCHED" -eq 1 ]]; then
            echo ""
            echo "结论: 三个文件均已写入目标补丁 ($PATCH_HEX)。"
        elif [[ "$INSPECT_IS_PADDING" -eq 1 ]]; then
            echo ""
            echo "警告: 偏移处为填充字节 ($INSPECT_FIRST_B5)！请勿打补丁，固件版本不匹配。" >&2
            exit 2
        elif [[ "$INSPECT_ALL_SAME" -eq 1 ]]; then
            echo ""
            echo "结论: 三个文件前 5 字节完全一致 ($INSPECT_FIRST_B5)，满足补丁前置条件。"
            if [[ -n "$EXPECTED_ORIG_B5" && "$INSPECT_FIRST_B5" != "$EXPECTED_ORIG_B5" ]]; then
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
        if [[ "$INSPECT_ALL_PATCHED" -eq 1 ]]; then
            echo ""
            echo "三个目标当前均已生效 ($PATCH_HEX)，跳过二进制写入，检查功能开关..."
            set_feature_flag "true" || echo "  [提示] 请手动检查 $FEATURE_NAME 是否已开启。"
            verify_runtime_maps
            exit 0
        fi
        validate_before_patch

        echo ""
        echo "模式: 无损 mount --bind（不动 /usr 原厂文件，重启/断电后自动还原）"
        echo "副本目录: $PATCH_DIR（若已有副本则叠加写入，与同目录其他补丁共存）"
        echo "三处原字节一致: $INSPECT_FIRST_B5 -> 将替换为: $PATCH_HEX"
        read -r -p "确认继续？输入 yes 确认: " ans
        if [[ "$ans" != "yes" ]]; then
            echo "已取消（未对系统做任何修改）。"
            exit 0
        fi

        echo ""
        echo "=== 1. 准备 $PATCH_DIR 副本并写入补丁 ==="
        mkdir -p "$PATCH_DIR"

        names=("GUI" "VAPI" "Server")
        paths=("$GUI_LIB" "$VAPI_LIB" "$SRV_BIN")
        copies=("$GUI_PATCH" "$VAPI_PATCH" "$SRV_PATCH")
        perms=("644" "644" "755")
        hex_offs=("$GUI_OFF_HEX" "$VAPI_OFF_HEX" "$SRV_OFF_HEX")
        dec_offs=("$GUI_OFF_DEC" "$VAPI_OFF_DEC" "$SRV_OFF_DEC")

        for i in 0 1 2; do
            target="${paths[$i]}"
            copy="${copies[$i]}"
            if [[ -f "$copy" ]]; then
                echo "  [叠加] 保留已有副本并叠加补丁: $copy"
            else
                cp -f "$target" "$copy"
                chmod "${perms[$i]}" "$copy"
                echo "  [新建] 已复制原件到副本: $copy"
            fi

            write_patch_bytes "$copy" "${dec_offs[$i]}"
            verify_copy="$(read_hex_bytes "$copy" "${dec_offs[$i]}" 5)"
            if [[ "$verify_copy" != "$PATCH_HEX" ]]; then
                echo "错误: 副本校验失败 ($copy @ ${hex_offs[$i]} = $verify_copy)" >&2
                exit 1
            fi
            printf "  [校验通过] %-6s -> %s @ %s = %s\n" "${names[$i]}" "$copy" "${hex_offs[$i]}" "$verify_copy"
        done

        echo ""
        echo "=== 2. 执行 mount --bind 并放开 exec 权限 ==="
        for i in 0 1 2; do
            target="${paths[$i]}"
            copy="${copies[$i]}"
            umount -l "$target" 2>/dev/null || true
            mount --bind "$copy" "$target"
            mount -o remount,bind,exec,nosuid,nodev "$target" 2>/dev/null || true

            verify_live="$(read_hex_bytes "$target" "${dec_offs[$i]}" 5)"
            if [[ "$verify_live" != "$PATCH_HEX" ]]; then
                echo "错误: 挂载后校验失败 ($target @ ${hex_offs[$i]} = $verify_live)" >&2
                exit 1
            fi
            printf "  [MOUNT OK] %-6s -> %s (bind -> %s)\n" "${names[$i]}" "$target" "$copy"
        done

        echo "=== 3. 写入功能开关并回读校验 ==="
        set_feature_flag "true" || echo "  [提示] 请手动检查 $FEATURE_NAME 是否已开启。"

        sync
        echo ""
        echo "=== 全部完成（无损 bind 模式）==="
        echo "下一步: 运行 $0 restart-ui 使补丁与开关生效。"
        echo "提示: 重启/断电后 bind 挂载会自动消失；如需重启后仍保留，请自行在开机脚本中重新执行 bind，或使用 patch-rw 模式。"
        ;;

    patch-rw)
        # 持久化覆写模式：挂载根分区可写并原子替换原文件
        inspect_offsets
        if [[ "$INSPECT_ALL_PATCHED" -eq 1 ]]; then
            echo ""
            echo "三个文件均已打过补丁，跳过二进制写入，直接检查/写入功能开关..."
            set_feature_flag "true" || echo "  [提示] 请手动检查 $FEATURE_NAME 是否已开启。"
            exit 0
        fi
        validate_before_patch

        echo ""
        echo "警告: patch-rw 将挂载根分区 / 为可写并直接替换 /usr 下的原厂文件！"
        echo "三处原字节一致: $INSPECT_FIRST_B5 -> 将替换为: $PATCH_HEX"
        read -r -p "确认继续持久化覆写并开启 $FEATURE_NAME？输入 yes 确认: " ans
        if [[ "$ans" != "yes" ]]; then
            echo "已取消（未对系统做任何修改）。"
            exit 0
        fi

        # 若此前有 bind 挂载，先卸载以免覆盖错误对象
        for f in "$GUI_LIB" "$VAPI_LIB" "$SRV_BIN"; do
            if is_mounted "$f"; then
                umount -l "$f" 2>/dev/null || true
            fi
        done

        echo ""
        echo "=== 1. 挂载根分区为可写 ==="
        mount -o remount,rw /

        echo "=== 2. 备份原文件到 $BACKUP_DIR ==="
        mkdir -p "$BACKUP_DIR"
        for f in "$GUI_LIB" "$VAPI_LIB" "$SRV_BIN"; do
            base="${f##*/}"
            if [[ ! -f "$BACKUP_DIR/$base" ]]; then
                cp -a "$f" "$BACKUP_DIR/$base"
                echo "  已备份: $BACKUP_DIR/$base"
            else
                echo "  保留已有备份: $BACKUP_DIR/$base"
            fi
        done

        echo "=== 3. 修改副本、校验并原子替换 ==="
        names=("GUI" "VAPI" "Server")
        paths=("$GUI_LIB" "$VAPI_LIB" "$SRV_BIN")
        hex_offs=("$GUI_OFF_HEX" "$VAPI_OFF_HEX" "$SRV_OFF_HEX")
        dec_offs=("$GUI_OFF_DEC" "$VAPI_OFF_DEC" "$SRV_OFF_DEC")

        for i in 0 1 2; do
            target="${paths[$i]}"
            tmp="${target}.patched"
            cp -a "$target" "$tmp"
            write_patch_bytes "$tmp" "${dec_offs[$i]}"
            verify_tmp="$(read_hex_bytes "$tmp" "${dec_offs[$i]}" 5)"
            if [[ "$verify_tmp" != "$PATCH_HEX" ]]; then
                rm -f "$tmp"
                echo "错误: 副本校验失败 ($tmp @ ${hex_offs[$i]} = $verify_tmp)" >&2
                exit 1
            fi
            mv -f "$tmp" "$target"
            verify_final="$(read_hex_bytes "$target" "${dec_offs[$i]}" 5)"
            if [[ "$verify_final" != "$PATCH_HEX" ]]; then
                echo "错误: 替换后校验失败 ($target @ ${hex_offs[$i]} = $verify_final)" >&2
                exit 1
            fi
            printf "  [OK] %-6s -> %s @ %s = %s\n" "${names[$i]}" "$target" "${hex_offs[$i]}" "$verify_final"
        done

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
        unmounted_any=0
        for f in "$GUI_LIB" "$VAPI_LIB" "$SRV_BIN"; do
            if is_mounted "$f"; then
                umount -l "$f"
                echo "  [已卸载 bind] $f"
                unmounted_any=1
            fi
        done
        if [[ "$unmounted_any" -eq 0 ]]; then
            echo "  未检测到活跃的 bind 挂载。"
        fi

        # 仅当存在 patch-rw 备份文件时才挂载根分区可写并还原
        need_rw_restore=0
        for f in "$GUI_LIB" "$VAPI_LIB" "$SRV_BIN"; do
            base="${f##*/}"
            if [[ -f "$BACKUP_DIR/$base" ]]; then
                need_rw_restore=1
                break
            fi
        done

        if [[ "$need_rw_restore" -eq 1 ]]; then
            echo ""
            echo "=== 2. 检测到 $BACKUP_DIR 备份，还原原厂文件 ==="
            mount -o remount,rw /
            for f in "$GUI_LIB" "$VAPI_LIB" "$SRV_BIN"; do
                base="${f##*/}"
                bak="$BACKUP_DIR/$base"
                if [[ -f "$bak" ]]; then
                    cp -a "$bak" "${f}.restore"
                    mv -f "${f}.restore" "$f"
                    echo "  [已还原] $f"
                fi
            done
        fi

        if [[ -f "$FEATURE_ORIG_FILE" ]]; then
            orig_raw="$(trim "$(< "$FEATURE_ORIG_FILE")")"
            orig_feat="${orig_raw##* }"
            if [[ -n "$orig_feat" ]]; then
                echo ""
                echo "=== 还原功能开关 $FEATURE_NAME -> $orig_feat ==="
                set_feature_flag "$orig_feat" || true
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
