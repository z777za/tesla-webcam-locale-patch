#!/usr/bin/env bash
set -euo pipefail

BACKUP_DIR="/var/tmp/webcam_backup"
GUI_LIB="/usr/tesla/UI/lib/libQtCarGUI.so.1.0.0"
VAPI_LIB="/usr/tesla/UI/lib/libQtCarVAPI.so.1.0.0"

GUI_OFF="0x3736ba0"
VAPI_OFF="0x6ed0c0"
SRV_OFF="0xb7f2e0"

PATCH_HEX="b0 01 c3 90 90"
FEATURE_NAME="FEATURE_CamViewerServiceEnabled"
FEATURE_ORIG_FILE="$BACKUP_DIR/${FEATURE_NAME}.orig"

# 1. 运行环境与工具检查
check_tools() {
    echo "=== 检查系统工具与运行环境 ==="
    local missing_req=0
    local req_tools=(python3 mount cp mv sync grep find readlink)
    local opt_tools=(sdv gdv lv ldd readelf objdump xxd hexdump pgrep sv systemctl killall)

    echo "[必需工具]"
    for t in "${req_tools[@]}"; do
        if command -v "$t" >/dev/null 2>&1; then
            printf "  [OK] %-10s -> %s\n" "$t" "$(command -v "$t")"
        else
            printf "  [缺失] %-8s (必需)\n" "$t"
            missing_req=1
        fi
    done

    echo "[车机开关与辅助工具]"
    for t in "${opt_tools[@]}"; do
        if command -v "$t" >/dev/null 2>&1; then
            printf "  [OK] %-10s -> %s\n" "$t" "$(command -v "$t")"
        else
            printf "  [--] %-10s (未安装)\n" "$t"
        fi
    done

    if [[ "$missing_req" -ne 0 ]]; then
        echo "错误: 缺少必需工具，无法继续执行。" >&2
        exit 1
    fi

    # 检查 Python 版本及标准库
    python3 - <<'PYEOF'
import sys
required_mods = ("os", "shutil", "struct")
for m in required_mods:
    __import__(m)
print(f"[Python] 版本: {sys.version.split()[0]} (所需标准库 {', '.join(required_mods)} 正常)")
PYEOF
}

# 2. 自动定位 QtCarServer
find_qtcar_server() {
    if [[ -f "/usr/tesla/UI/bin/QtCarServer" ]]; then
        echo "/usr/tesla/UI/bin/QtCarServer"
        return
    fi
    if command -v pgrep >/dev/null 2>&1; then
        local pid exe
        pid="$(pgrep -x QtCarServer 2>/dev/null | head -n 1 || true)"
        if [[ -n "$pid" && -r "/proc/$pid/exe" ]]; then
            exe="$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)"
            if [[ -n "$exe" && -f "$exe" ]]; then
                echo "$exe"
                return
            fi
        fi
    fi
    local found
    found="$(find /usr/tesla -name QtCarServer -type f 2>/dev/null | head -n 1 || true)"
    if [[ -n "$found" ]]; then
        echo "$found"
        return
    fi
    echo "错误: 未找到 QtCarServer，请手动修改脚本中的路径。" >&2
    exit 1
}

# 3. 检查 ELF 架构 (必须是 x86-64) 及动态运行库依赖
check_elf_and_libs() {
    local files=("$@")
    echo ""
    echo "=== 检查目标 ELF 架构与动态运行库 ==="
    python3 - "${files[@]}" <<'PYEOF'
import os, struct, sys

for path in sys.argv[1:]:
    if not os.path.isfile(path):
        print(f"[错误] 文件不存在: {path}")
        sys.exit(1)
    with open(path, "rb") as f:
        hdr = f.read(20)
    if len(hdr) < 20 or hdr[:4] != b"\x7fELF":
        print(f"[错误] 非标准 ELF 文件: {path}")
        sys.exit(1)
    ei_class = hdr[4]  # 2 = 64-bit
    ei_data = hdr[5]   # 1 = little-endian
    e_machine = struct.unpack("<H" if ei_data == 1 else ">H", hdr[18:20])[0]
    if ei_class != 2 or e_machine != 62:
        print(f"[错误] 架构不匹配 (期望 x86-64/64-bit): {path} (class={ei_class}, machine={e_machine})")
        print("中止: 补丁字节 b0 01 c3 90 90 仅适用于 x86-64 架构！")
        sys.exit(1)
    print(f"  [ELF OK] x86-64 64-bit: {path}")
PYEOF

    if command -v ldd >/dev/null 2>&1; then
        echo "[动态运行库依赖检查 (ldd)]"
        for f in "${files[@]}"; do
            local missing
            missing="$(ldd "$f" 2>&1 | grep -i "not found" || true)"
            if [[ -n "$missing" ]]; then
                echo "  [警告] $f 存在未找到的运行库（可能依赖特定 LD_LIBRARY_PATH）:"
                echo "$missing" | sed 's/^/    /'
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
        echo "__NO_TOOL__"
        return
    fi
    # 清理首尾空白
    echo "$out" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

# 检查开关状态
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
    elif echo "$val" | grep -qiE '(^|[=[:space:]])true$'; then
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

    # 首次修改前记录原值，方便 restore 时还原
    local before_val
    before_val="$(read_feature_value)"
    if [[ -n "$before_val" && "$before_val" != "__NO_TOOL__" && ! -f "$FEATURE_ORIG_FILE" ]]; then
        mkdir -p "$BACKUP_DIR"
        echo "$before_val" > "$FEATURE_ORIG_FILE"
        echo "  已记录原值: $before_val -> $FEATURE_ORIG_FILE"
    fi

    echo "  执行写入: sdv $FEATURE_NAME $target_val"
    sdv "$FEATURE_NAME" "$target_val"

    # 回读校验
    local after_val
    after_val="$(read_feature_value)"
    echo "  回读结果: ${after_val:-<空>}"
    if echo "$after_val" | grep -qiE "(^|[=[:space:]])${target_val}$"; then
        echo "  [校验通过] $FEATURE_NAME 已确认为 $target_val"
        return 0
    else
        echo "  [校验警告] 回读值 ($after_val) 与期望值 ($target_val) 不完全匹配，请手动确认。" >&2
        return 1
    fi
}

# 5. 重启车机 UI
restart_ui() {
    echo "=== 尝试重启车机 UI ==="
    if command -v sv >/dev/null 2>&1; then
        local svc_dir svc
        for svc_dir in /etc/service /service; do
            if [[ -d "$svc_dir" ]]; then
                for svc in "$svc_dir"/*; do
                    [[ -e "$svc" ]] || continue
                    case "$(basename "$svc")" in
                        *qtcar*|*QtCar*|*carserver*|*CarServer*|*ui*)
                            echo "检测到 runit 服务: $svc"
                            read -r -p "执行 sv restart $svc ? [y/N] " ans
                            if [[ "$ans" == "y" || "$ans" == "Y" ]]; then
                                sv restart "$svc"
                                echo "已触发重启: $svc"
                                return 0
                            fi
                            ;;
                    esac
                done
            fi
        done
    fi

    if command -v killall >/dev/null 2>&1; then
        echo "未匹配到 runit UI 服务，可通过结束 QtCarServer 让系统自动拉起。"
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
    echo "用法: $0 {check|patch|enable-feature|restore|restart-ui}"
    echo "  check          - 检查工具/运行库/ELF架构、只读核对三处原字节，并读取 $FEATURE_NAME 状态"
    echo "  patch          - 备份原文件、校验原字节一致后写入补丁 ($PATCH_HEX)，并经 sdv 设为 true 后回读校验"
    echo "  enable-feature - 单独经 sdv 将 $FEATURE_NAME 设为 true 并回读校验"
    echo "  restore        - 从 $BACKUP_DIR 一键还原原文件，并尝试还原 $FEATURE_NAME 原值"
    echo "  restart-ui     - 自动探测并重启车机 UI 服务"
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
echo ""
echo "目标文件:"
echo "  GUI    : $GUI_LIB @ $GUI_OFF"
echo "  VAPI   : $VAPI_LIB @ $VAPI_OFF"
echo "  Server : $SRV_BIN @ $SRV_OFF"

check_elf_and_libs "$GUI_LIB" "$VAPI_LIB" "$SRV_BIN"

case "$MODE" in
    check)
        python3 - "$GUI_LIB" "$GUI_OFF" "$VAPI_LIB" "$VAPI_OFF" "$SRV_BIN" "$SRV_OFF" "$PATCH_HEX" <<'PYEOF'
import os, sys

targets = [
    ("GUI",    sys.argv[1], int(sys.argv[2], 16)),
    ("VAPI",   sys.argv[3], int(sys.argv[4], 16)),
    ("Server", sys.argv[5], int(sys.argv[6], 16)),
]
patch_bytes = bytes.fromhex(sys.argv[7])

print("\n=== 检查偏移处字节 ===")
orig_set = set()
for name, path, off in targets:
    size = os.path.getsize(path)
    if off + 16 > size:
        print(f"[越界] {name}: 偏移 {hex(off)} 超出文件大小 {size}")
        sys.exit(1)
    with open(path, "rb") as f:
        f.seek(off)
        b16 = f.read(16)
    b5 = b16[:len(patch_bytes)]
    orig_set.add(b5)
    status = "已打补丁" if b5 == patch_bytes else "未打补丁"
    print(f"[{status}] {name:6s} @ {hex(off)}: {b16.hex(' ')}")

if len(orig_set) == 1:
    only = next(iter(orig_set))
    if only == patch_bytes:
        print("\n结论: 三个文件均已写入目标补丁。")
    else:
        print(f"\n结论: 三个文件前 5 字节完全一致 ({only.hex(' ')})，满足补丁前置条件。")
        print("建议: 仍请先用反汇编确认该偏移确实是 VehicleUtils::hasWebcamLocale() 入口。")
else:
    print("\n警告: 三个文件在该偏移处的前 5 字节不一致！请勿直接打补丁，大概率固件版本不匹配。")
    sys.exit(2)
PYEOF
        check_feature_flag
        ;;

    patch)
        echo ""
        echo "=== 1. 挂载根分区为可写 ==="
        mount -o remount,rw /

        echo "=== 2. 备份原文件到 $BACKUP_DIR ==="
        mkdir -p "$BACKUP_DIR"
        for f in "$GUI_LIB" "$VAPI_LIB" "$SRV_BIN"; do
            base="$(basename "$f")"
            if [[ ! -f "$BACKUP_DIR/$base" ]]; then
                cp -a "$f" "$BACKUP_DIR/$base"
                echo "  已备份: $BACKUP_DIR/$base"
            else
                echo "  保留已有备份: $BACKUP_DIR/$base"
            fi
        done

        echo "=== 3. 校验原字节并执行原子替换 ==="
        python3 - "$GUI_LIB" "$GUI_OFF" "$VAPI_LIB" "$VAPI_OFF" "$SRV_BIN" "$SRV_OFF" "$PATCH_HEX" <<'PYEOF'
import os, shutil, sys

targets = [
    ("GUI",    sys.argv[1], int(sys.argv[2], 16)),
    ("VAPI",   sys.argv[3], int(sys.argv[4], 16)),
    ("Server", sys.argv[5], int(sys.argv[6], 16)),
]
patch_bytes = bytes.fromhex(sys.argv[7])

orig_map = {}
for name, path, off in targets:
    with open(path, "rb") as f:
        f.seek(off)
        orig_map[name] = f.read(len(patch_bytes))

unique = set(orig_map.values())
if len(unique) != 1:
    print("中止: 三个文件原字节不一致:", {k: v.hex(" ") for k, v in orig_map.items()})
    sys.exit(1)

orig = next(iter(unique))
if orig == patch_bytes:
    print("三个文件已经打过补丁，跳过二进制写入。")
    sys.exit(0)

print(f"三处原字节一致: {orig.hex(' ')} -> 将替换为: {patch_bytes.hex(' ')}")
ans = input("确认继续写入补丁？输入 yes 确认: ").strip()
if ans != "yes":
    print("已取消。")
    sys.exit(10)

for name, path, off in targets:
    tmp = path + ".patched"
    shutil.copy2(path, tmp)
    with open(tmp, "r+b") as f:
        f.seek(off)
        f.write(patch_bytes)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    with open(path, "rb") as f:
        f.seek(off)
        verify = f.read(len(patch_bytes))
    assert verify == patch_bytes, f"校验失败: {path}"
    print(f"  [OK] {name:6s} -> {path} @ {hex(off)} = {verify.hex(' ')}")
PYEOF

        echo "=== 4. 写入功能开关并回读校验 ==="
        set_feature_flag "true" || echo "  [提示] 请手动检查 $FEATURE_NAME 是否已开启。"

        sync
        echo ""
        echo "=== 全部完成 ==="
        echo "下一步: 运行 $0 restart-ui 或 reboot 使补丁与开关生效。"
        ;;

    restore)
        echo ""
        echo "=== 从 $BACKUP_DIR 还原原文件 ==="
        mount -o remount,rw /
        for f in "$GUI_LIB" "$VAPI_LIB" "$SRV_BIN"; do
            base="$(basename "$f")"
            bak="$BACKUP_DIR/$base"
            if [[ ! -f "$bak" ]]; then
                echo "错误: 缺少备份文件 $bak" >&2
                exit 1
            fi
            cp -a "$bak" "${f}.restore"
            mv -f "${f}.restore" "$f"
            echo "  [已还原] $f"
        done

        if [[ -f "$FEATURE_ORIG_FILE" ]]; then
            orig_feat="$(cat "$FEATURE_ORIG_FILE" | awk '{print $NF}')"
            if [[ -n "$orig_feat" ]]; then
                echo "=== 还原功能开关 $FEATURE_NAME -> $orig_feat ==="
                set_feature_flag "$orig_feat" || true
            fi
        fi

        sync
        echo "还原完成，请运行 $0 restart-ui 或 reboot 生效。"
        ;;

    *)
        usage
        ;;
esac
