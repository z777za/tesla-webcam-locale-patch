# Tesla MCU 远程实时摄像头补丁脚本（P12 · 2026.2.11 / AMD Ryzen MCU3）

纯 POSIX `/bin/sh` 编写的特斯拉车机远程摄像头二进制无损补丁工具。

- **默认方案（`p12-2026.2.11`，已实车验证手机「实时摄像头」出画面）**：针对 **r211 / `2026.2.11` / AMD Ryzen（MCU3 x86-64）**，对 `libQtCarGUI.so.1.0.0`、`libQtCarVAPI.so.1.0.0`、`QtCarServer` 三个文件共 **15 个补丁点**进行等长机器码替换，**不修改任何 DataValue，也不写任何 ConfigValue**。
- **真正无损回退**：默认 `patch` 模式仅修改 `/var/car-menu/` 副本并 `mount --bind` 覆盖（不动 `/usr` 原件、不写持久化开关），断电或重启后 bind 挂载自动消失，**完全回到原厂状态**。

> **风险提示**
> - 文件偏移地址、文件大小与 SHA-256 **强绑定特定固件版本（`2026.2.11`）**；换车或换固件版本前，务必先执行 `check` 核对大小、SHA-256 及全部 15 个点的原厂字节，任一不匹配脚本均会自动拒绝写入。
> - 修改车机系统存在风险，请自行评估并做好额外离线备份。

---

## 一、原厂为什么中国区不可用 & 为什么必须三文件同改

1. 车端摄像头链路本身正常，拦住功能的是地区与能力判断：
   - `hasWebcamCapabilities()` / `hasWebcamFeature()` / `webcamEnabled()` / `mobileDashcamViewerEnabled()` 能力门控；
   - `hasMobileDashcamViewer()` 中对 `countryCode == "CN"` 的硬编码排除（`cmp ebp, 0x434e` + `jne` → 将 `75 27` 改为 `eb 27` 无条件跳转）。
2. 判断逻辑在三个独立二进制中各有一份：
   - `libQtCarGUI.so.1.0.0`（`qtcar`）：车机界面开关与哨兵预览入口；
   - `libQtCarVAPI.so.1.0.0`（`qtcar-vehicle`）：车辆接口层上报给手机端的能力状态；
   - `QtCarServer`（`qtcar-carserver`）：静态编入的第三份，手机发起实时查看请求时的放行判定（`WebcamCommandHandler::checkWebcamAllowed`）走的是它。
3. **不需要手动 `sdv` 改值**：打完这 15 个点并重启服务后，原厂逻辑会自动将 `GUI_mobileCameraAccessEnabled` 从 `false` 更新为 `true`。

---

## 二、P12（`2026.2.11`）文件基线与 15 点补丁清单

### 文件基线

| 文件（车机路径） | 副本路径（默认） | 点数 | 原厂大小 | 原厂 SHA-256 | 补丁基线 SHA-256 |
| :--- | :--- | :---: | :---: | :--- | :--- |
| `/usr/tesla/UI/lib/libQtCarGUI.so.1.0.0` | `/var/car-menu/libGUI.patch` | 5 | `77,012,104 B` | `617b909e...293e8ae` | `e3f93941...22e604b` |
| `/usr/tesla/UI/lib/libQtCarVAPI.so.1.0.0` | `/var/car-menu/libVAPI.patch` | 5 | `15,243,008 B` | `ad20aa76...27f3bc1` | `7d086a86...748579b` |
| `/usr/tesla/UI/bin/QtCarServer` | `/var/car-menu/QtCarServer.patch` | 5 | `24,895,720 B` | `d8edbe6c...83792ee` | `2cfa7743...68cb76c` |

### 15 个补丁点（全部等长替换）

字节说明：`b0 01` = `mov al, 1`、`c3` = `ret`、`90` = `nop`；`75 27` → `eb 27` 将 `jne` 改为 `jmp`，跳过 `"CN"` 排除分支。

| # | 目标 | 文件偏移 | 原厂字节 | 补丁字节 | 符号 |
| :---: | :---: | :---: | :---: | :---: | :--- |
| 1 | GUI | `59454320` | `55534883ec28` | `b001c3909090` | `hasWebcamCapabilities` |
| 2 | GUI | `59416519` | `7527` | `eb27` | `hasMobileDashcamViewer` |
| 3 | GUI | `59454624` | `4883ec08` | `b001c390` | `hasWebcamFeature` |
| 4 | GUI | `59454688` | `55534883ec38` | `b001c3909090` | `webcamEnabled` |
| 5 | GUI | `59416592` | `55534883ec38` | `b001c3909090` | `mobileDashcamViewerEnabled` |
| 6 | VAPI | `6480880` | `55534883ec28` | `b001c3909090` | `hasWebcamCapabilities` |
| 7 | VAPI | `6443079` | `7527` | `eb27` | `hasMobileDashcamViewer` |
| 8 | VAPI | `6481184` | `4883ec08` | `b001c390` | `hasWebcamFeature` |
| 9 | VAPI | `6481248` | `55534883ec38` | `b001c3909090` | `webcamEnabled` |
| 10 | VAPI | `6443152` | `55534883ec38` | `b001c3909090` | `mobileDashcamViewerEnabled` |
| 11 | Server | `13090832` | `55534883ec28` | `b001c3909090` | `hasWebcamCapabilities` |
| 12 | Server | `13091248` | `415455534883` | `b001c3909090` | `hasWebcamFeature` |
| 13 | Server | `13091488` | `5553488d3557` | `b001c3909090` | `webcamEnabled`（`checkWebcamAllowed` 关键判定） |
| 14 | Server | `13048071` | `7527` | `eb27` | `hasMobileDashcamViewer` |
| 15 | Server | `13048224` | `5553488d35f7` | `b001c3909090` | `mobileDashcamViewerEnabled` |

---

## 三、脚本加固特性

- **纯 POSIX `/bin/sh`**：无 `bash` 专属语法依赖，兼容 `sh` / `dash` / BusyBox `ash` / `bash`，不依赖 `awk` / `sed` / `tr` / `cat` / `head`。
- **零 Python 硬依赖**：有 `python3` 时优先使用；缺失时自动降级为 `od -j/-N` 随机偏移读取 + 纯 POSIX 十六进制转八进制 `printf | dd` 写入。
- **三重前置校验**：ELF64 x86-64 架构校验 + 文件字节长度基线校验 + 逐点原厂字节校验 + 原厂/补丁 SHA-256 核对，任一关键校验不通过即中止且零修改。
- **原子 `mount --bind` + `noexec` 严格校验**：
  - 副本统一 `chmod 755`，支持在 `/var/car-menu/` 已有副本上叠加共存；
  - 挂载后解析 `/proc/mounts` 确认已移除 `noexec` 且真实路径 SHA-256 与副本完全一致；
  - 通过 `trap` 记录本次挂载项，三项中任一步失败自动全量回滚卸载，杜绝半套挂载。
- **全服务重启与闭环验证**：`restart-ui` 按顺序重启 `qtcar`、`qtcar-vehicle`、`qtcar-carserver`，随后检查 `sv status`、`/proc/$pid/map_files/` SHA-256 映射一致性，并通过 `ldvs` 只读观测 `GUI_mobileCameraAccessEnabled` 是否已自动变为 `true`。

---

## 四、在车机 SSH 中获取脚本

### 方式 1：直接下载（车机可访问 GitHub 时）

```sh
curl -fsSL https://raw.githubusercontent.com/z777za/tesla-webcam-locale-patch/main/patch_webcam.sh -o /var/tmp/patch_webcam.sh
chmod +x /var/tmp/patch_webcam.sh
```

### 方式 2：本地下载后通过 `scp` 上传

```sh
# 在本地电脑执行
scp patch_webcam.sh root@<车机IP>:/var/tmp/patch_webcam.sh

# 在车机 SSH 执行（若在 Windows 编辑过，先去掉 CRLF）
sed -i 's/\r$//' /var/tmp/patch_webcam.sh
chmod +x /var/tmp/patch_webcam.sh
```

---

## 五、使用方法

```sh
# 1. 只读校验（ELF 架构、文件大小基线、SHA-256、全部 15 点原字节、DataValue 只读观测）
sh /var/tmp/patch_webcam.sh check

# 2. [推荐] 无损 bind 打补丁（不改根分区、不改 DataValue/ConfigValue，需输入 yes 确认）
sh /var/tmp/patch_webcam.sh patch

# 3. 重启三大服务（qtcar / qtcar-vehicle / qtcar-carserver）并自动检查 sv status、内存映射与 DataValue
sh /var/tmp/patch_webcam.sh restart-ui

# 4. 随时查看挂载状态、SHA-256、15 点状态、GUI_mobileCameraAccessEnabled 及进程实际加载映射
sh /var/tmp/patch_webcam.sh status

# 5. 临时回退（不重启直接恢复原厂，随后执行 restart-ui；断电/重启也会自动恢复原厂）
sh /var/tmp/patch_webcam.sh restore
```

### 可选模式与环境变量

- **持久化覆写（谨慎使用）**：`sh /var/tmp/patch_webcam.sh patch-rw`（挂载 `/` 为可写、备份至 `/var/tmp/webcam_backup` 并原子替换原文件）。
- **旧版 3 点 `hasWebcamLocale()` 兼容方案**：`PATCH_PROFILE=legacy-locale sh /var/tmp/patch_webcam.sh check`。
- **常用环境变量**：
  - `PATCH_DIR`：自定义 bind 副本目录（默认 `/var/car-menu`）。
  - `AUTO_YES=1`：`restart-ui` 自动确认重启检测到的服务。
  - `FORCE_SIZE_MISMATCH=1`：跳过文件大小基线强校验（不建议）。
