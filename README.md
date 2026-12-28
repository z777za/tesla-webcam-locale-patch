# Tesla MCU3 (`2026.2.11`) 远程实时摄像头一键无损补丁

纯 POSIX `/bin/sh` 编写的特斯拉车机远程摄像头无损补丁脚本，针对 **r211 / `2026.2.11` / AMD Ryzen（MCU3 x86-64）** 实车验证的 P12 方案（3 文件 15 点等长机器码替换）。

- **极简交互**：运行脚本后**输入 `1` 一键完成全套修改**，**输入 `2` 一键完成全套还原**。
- **真正无损零残留**：全程不挂载根分区为可写、不动 `/usr` 原件、不修改任何 DataValue/ConfigValue；仅在 `/var/car-menu/` 生成副本并 `mount --bind` 覆盖，断电/重启后自动回到原厂。

---

## 快速使用

### 1. 下载脚本到车机

```sh
curl -fsSL https://raw.githubusercontent.com/z777za/tesla-webcam-locale-patch/main/patch_webcam.sh -o /var/tmp/patch_webcam.sh
chmod +x /var/tmp/patch_webcam.sh
```

> 若从本地电脑通过 `scp` 上传（Windows 下编辑过请先执行 `sed -i 's/\r$//' /var/tmp/patch_webcam.sh`）。

### 2. 运行脚本（输入 `1` 修改 / 输入 `2` 还原）

```sh
# 交互菜单模式（按提示输入 1 或 2）
sh /var/tmp/patch_webcam.sh

# 也可直接传参执行：
sh /var/tmp/patch_webcam.sh 1   # 全套修改流程
sh /var/tmp/patch_webcam.sh 2   # 全套还原流程
```

---

## 流程说明

### 选项 `1`：全套修改流程
1. **严格前置校验**：校验 3 个目标的 ELF64 x86-64 架构、精确字节大小、SHA-256 及全部 15 个补丁点的原厂字节（任一不匹配立即中止，零修改）。
2. **副本打补丁**：在 `/var/car-menu/` 生成（或校验大小后叠加复用）`libGUI.patch`、`libVAPI.patch`、`QtCarServer.patch`，统一 `chmod 755`，逐点写入并逐点回读校验。
3. **原子 `mount --bind`**：挂载并 `remount,bind,exec,nosuid,nodev`，解析 `/proc/mounts` 严格确认无 `noexec` 且真实路径 SHA-256 与副本一致；任一步失败通过 `trap` 自动全量卸载回滚。
4. **重启服务与闭环验证**：依次重启 `qtcar`、`qtcar-vehicle`、`qtcar-carserver`，检查 `sv status`、`/proc/$pid/map_files/` 内存映射一致性，并通过 `ldvs` 只读查看 `GUI_mobileCameraAccessEnabled` 是否自动变为 `true`。

### 选项 `2`：全套还原流程
1. **卸载挂载**：自动 `umount -l` 卸载 3 个目标路径上的 `bind` 挂载。
2. **重启服务**：依次重启 `qtcar`、`qtcar-vehicle`、`qtcar-carserver` 恢复加载原厂文件。
3. **恢复验证**：核对原厂大小、SHA-256、15 点原厂字节、进程内存映射及 `GUI_mobileCameraAccessEnabled`。

---

## P12（`2026.2.11`）基线与 15 点清单

| 目标 | 车机路径 | 副本路径 | 原厂大小 | 点数 |
| :--- | :--- | :--- | :---: | :---: |
| GUI | `/usr/tesla/UI/lib/libQtCarGUI.so.1.0.0` | `/var/car-menu/libGUI.patch` | `77,012,104 B` | 5 |
| VAPI | `/usr/tesla/UI/lib/libQtCarVAPI.so.1.0.0` | `/var/car-menu/libVAPI.patch` | `15,243,008 B` | 5 |
| Server | `/usr/tesla/UI/bin/QtCarServer` | `/var/car-menu/QtCarServer.patch` | `24,895,720 B` | 5 |

- 补丁覆盖：`hasWebcamCapabilities`、`hasMobileDashcamViewer`（`7527→eb27` 取消 CN 排除）、`hasWebcamFeature`、`webcamEnabled`、`mobileDashcamViewerEnabled`。
- 兼容特性：纯 POSIX `/bin/sh`（兼容 `sh` / `dash` / BusyBox `ash` / `bash`）；有 `python3` 优先使用，无 `python3` 自动降级 `od -j/-N` + `dd`。
- 换车或换固件版本时，脚本会自动拦截大小/字节不匹配，切勿强行套用。
