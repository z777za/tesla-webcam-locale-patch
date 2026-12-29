# Tesla MCU3 (`2026.2.11`) 远程实时摄像头 + 自动换挡(VAPI) + AP 速度限制无损补丁

纯 POSIX `/bin/sh` 编写的特斯拉车机无损补丁脚本，采用**临时新 inode 原子替换 + 只读单文件 `mount --bind`** 方案（3 文件共 19 点等长机器码替换）。

- **极简交互**：运行脚本后**输入 `1` 一键完成全套修改**，**输入 `2` 一键还原（保留副本）**，**输入 `3` 一键还原并清理副本**。
- **安全无损**：全程不挂载根分区为可写、不动 `/usr` 原件、不修改任何 DataValue/ConfigValue；仅在 `/var/car-menu/` 生成副本并 `mount --bind` 覆盖，断电/重启后自动回到原厂。
- **安全增强**：
  - 写入前检查 `/var` 剩余空间（至少 `150 MiB`）；
  - 先写临时文件 `*.patch.tmp.$$` 并逐点回读校验，通过后 `mv -f` 原子切换新 inode，避免原地修改正在被 `mmap` 的运行中库文件；
  - `remount` 严格保留 `bind` 标志并优先以 `ro,exec,nosuid,nodev` 只读绑定；
  - 循环卸载多层叠挂（`umount_all`），并在复制/打补丁/挂载全程开启 `trap` 自动清理与回滚。

---

## 快速使用

### 1. 下载脚本到车机

```sh
curl -fsSL https://raw.githubusercontent.com/z777za/tesla-webcam-locale-patch/main/patch_webcam.sh -o /var/tmp/patch_webcam.sh
chmod +x /var/tmp/patch_webcam.sh
```

> 若从本地电脑通过 `scp` 上传（Windows 下编辑过请先执行 `sed -i 's/\r$//' /var/tmp/patch_webcam.sh`）。

### 2. 运行脚本

```sh
# 交互菜单模式（按提示输入 1 / 2 / 3）
sh /var/tmp/patch_webcam.sh

# 也可直接传参执行：
sh /var/tmp/patch_webcam.sh 1   # 全套修改流程
sh /var/tmp/patch_webcam.sh 2   # 全套还原流程（保留副本）
sh /var/tmp/patch_webcam.sh 3   # 全套还原并删除 /var/car-menu 副本
```

---

## 流程说明

### 选项 `1`：全套修改流程
1. **严格前置校验**：校验 3 个目标的 ELF64 x86-64 架构、精确字节大小、SHA-256 及全部 19 个补丁点的原厂字节（任一不匹配立即中止，零修改）。
2. **空间检查与临时副本打补丁**：检查 `/var` 至少有 `150 MiB` 可用空间，在 `/var/car-menu/` 生成临时新文件 `*.patch.tmp.$$`（已存在同大小副本时基于其叠加复制），统一 `chmod 755`，逐点写入并逐点回读校验，全部通过后 `mv -f` 原子替换副本。
3. **安全 `mount --bind`**：彻底卸载旧叠挂后重新挂载，优先 `remount,bind,ro,exec,nosuid,nodev`（所有回退均保留 `bind`），解析 `/proc/mounts` 严格确认无 `noexec` 且挂载路径 SHA-256 与副本一致；任一步失败通过 `trap` 自动清理临时文件并卸载回滚。
4. **重启服务与闭环验证**：依次重启 `qtcar`、`qtcar-vehicle`、`qtcar-carserver`，检查 `sv status`、`/proc/$pid/map_files/` 内存映射一致性，并通过 `ldvs` 只读查看 `GUI_mobileCameraAccessEnabled`。

### 选项 `2` / `3`：全套还原流程
1. **循环卸载挂载**：使用 `umount -l` 循环卸载 3 个目标路径上的所有 `bind` 叠挂层。
2. **重启服务**：依次重启 `qtcar`、`qtcar-vehicle`、`qtcar-carserver` 恢复加载原厂文件。
3. **可选清理副本**：选择 `3` 时删除 `/var/car-menu/` 下的 3 个 `.patch` 副本（释放约 `117 MB`），若目录为空则一并移除。
4. **恢复验证**：核对原厂大小、SHA-256、全部原厂字节、进程内存映射及 `GUI_mobileCameraAccessEnabled`。

---

## 基线与 19 点补丁清单

| 目标 | 车机路径 | 副本路径 | 原厂大小（2026.2.11） | 点数 |
| :--- | :--- | :--- | :---: | :---: |
| GUI | `/usr/tesla/UI/lib/libQtCarGUI.so.1.0.0` | `/var/car-menu/libGUI.patch` | `77,012,104 B` | 5 |
| VAPI | `/usr/tesla/UI/lib/libQtCarVAPI.so.1.0.0` | `/var/car-menu/libVAPI.patch` | `15,243,008 B` | 9 |
| Server | `/usr/tesla/UI/bin/QtCarServer` | `/var/car-menu/QtCarServer.patch` | `24,895,720 B` | 5 |

- **1–15（远程实时摄像头）**：`hasWebcamCapabilities`、`hasMobileDashcamViewer`（`7527→eb27`）、`hasWebcamFeature`、`webcamEnabled`、`mobileDashcamViewerEnabled`。
- **16–17（自动换挡 VAPI 侧 2 处）**：偏移 `7559456`（`4883ec08→b001c390`）、`7559504`（`55534883→b001c390`）。
- **18–19（AP 速度限制 VAPI 侧 2 处）**：偏移 `7900101`（`83e07f→83c880`）、`7932238`（`83e001→31c090`）。

> **注意**：`16–19` 号补丁点的默认偏移来自 `2026.26.200.11` VAPI；如在 `2026.2.11` 上运行，脚本的字节校验会自动拦截不匹配的点位，请先核对并调整对应固件的偏移后再使用。涉及自动换挡与 AP 限速相关的车机修改请在安全环境下谨慎验证。
