# Tesla MCU `VehicleUtils::hasWebcamLocale()` Patch Script

用于通过 SSH 安全地对特斯拉车机（x86-64）三个二进制中的 `VehicleUtils::hasWebcamLocale()` 函数入口打补丁，使其恒返回 `true`，并通过 `sdv` 开启配套功能开关 `FEATURE_CamViewerServiceEnabled`（写入后经 `ldvs` 自动回读校验）。

> **风险提示**
> - 文件偏移地址**强绑定特定固件版本**，实操前务必先运行 `check` 并用反汇编工具确认该偏移确实是 `VehicleUtils::hasWebcamLocale()` 的入口。
> - 默认 `patch` 模式采用 **无损 `mount --bind` 挂载**（副本写入 `/var/car-menu/`），全程不挂载根分区为可写、不动 `/usr` 原件；重启/断电后 **二进制 bind 挂载自动失效并回到原厂文件**，但经 `sdv` 写入的 `FEATURE_CamViewerServiceEnabled=true` 开关是持久化配置，需运行 `restore` 才会一并还原开关原值。
> - 如需重启后仍持久保留二进制补丁，可配合开机脚本重新挂载，或显式使用 `patch-rw` 持久化覆写模式（修改系统文件存在风险，请自行评估并做好离线备份）。

---

## 补丁原理与补丁表

三个二进制各 patch 一处 `VehicleUtils::hasWebcamLocale()` 的函数入口，原字节相同，全部替换为：

```text
b0 01 c3 90 90  →  mov al, 1 ; ret ; nop ; nop
```

- `b0 01` (`mov al, 1`)：将 `bool` 返回值寄存器 `al` 设为 `1`（`true`）。
- `c3` (`ret`)：立刻返回，跳过后续地区检查逻辑。
- `90 90` (`nop; nop`)：补齐 5 字节占位。

| 组件 | 车机路径 | 文件偏移 | 无损副本路径（默认） | 目标函数 |
| :--- | :--- | :--- | :--- | :--- |
| GUI 库 | `/usr/tesla/UI/lib/libQtCarGUI.so.1.0.0` | `0x3736ba0` (57895840) | `/var/car-menu/libGUI.patch` | `VehicleUtils::hasWebcamLocale()` |
| VAPI 库 | `/usr/tesla/UI/lib/libQtCarVAPI.so.1.0.0` | `0x6ed0c0` (7262400) | `/var/car-menu/libVAPI.patch` | `VehicleUtils::hasWebcamLocale()` |
| QtCarServer | 动态查找（通常 `/usr/tesla/UI/bin/QtCarServer`） | `0xb7f2e0` (12055264) | `/var/car-menu/QtCarServer.patch` | 同一函数的 Server 副本 |

---

## 配套功能开关：`FEATURE_CamViewerServiceEnabled`

- **对应项**：功能开关 / 娱乐/媒体 → 摄像头实时查看服务
- **目标值**：`true`（已打开）
- **读写与校验方式**：
  - 读取：优先从 `/usr/local/bin/ldvs` 全表输出中提取 `^FEATURE_CamViewerServiceEnabled=` 的值（备选 `gdv`/`lv`，不使用 `sdv` 读取）。
  - 写入：`/usr/local/bin/sdv FEATURE_CamViewerServiceEnabled true`，写入前自动备份原值至 `/var/tmp/webcam_backup/FEATURE_CamViewerServiceEnabled.orig`，写入后经 `ldvs` 回读校验。

---

## 脚本内置检查与加固特性

- **纯 POSIX `/bin/sh` 实现**：无 `bash` 专属语法依赖（无 `[[ ]]`、数组、`pipefail`），在 `dash` / BusyBox `ash` / `bash` 下均可直接运行。
- **默认无损 `mount --bind` + 失败自动回滚**：
  - 修改 `/var/car-menu/*.patch` 副本后执行 `mount --bind` 并附带 `remount,bind,exec,nosuid,nodev`。
  - 挂载后严格解析 `/proc/mounts` 核对挂载选项，若仍含 `noexec` 立即报错中止。
  - 通过 `trap` 追踪本次挂载列表，三项中任意一项挂载或校验失败时自动卸载已挂项目，杜绝半套挂载。
  - 支持与 `/var/car-menu/` 下其他补丁叠加共存。
- **零 Python 硬依赖（高速降级）**：有 `python3` 时优先使用 `python3`；无 `python3` 时自动优先使用 `od -j/-N` 随机偏移读取（避免大偏移下 `dd bs=1 skip` 过慢）+ `dd` 写入。
- **最少外部工具依赖**：无 `awk`、`sed`、`tr`、`basename`、`cat`、`head` 隐式依赖，挂载选项与进程映射检查均以纯 POSIX sh 解析 `/proc`。
- **强防误刷校验**：校验 64-bit x86-64 little-endian ELF、动态库依赖（`ldd`）、三处原字节一致性，拒绝全零/`90`/`cc`/`ff` 填充区误判，并支持通过环境变量 `EXPECTED_ORIG_B5="xx xx xx xx xx"` 做严格原字节白名单核对。
- **全服务重启与内存映射校验**：`restart-ui` 自动覆盖 `qtcar` 与 `qtcar-vehicle` 等相关 runit 服务，重启后执行 `sv status` 并比对 `/proc/$pid/map_files/` 的 SHA256，确认运行中进程已真正加载补丁版本。

---

## 在车机 SSH 中获取脚本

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

## 使用方法

```sh
# 1. 只读检查（环境/运行库/ELF架构、三处原字节一致性、FEATURE_CamViewerServiceEnabled 当前状态）
sh /var/tmp/patch_webcam.sh check

# 2. [推荐] 无损 bind 打补丁 + 经 sdv 开启 FEATURE_CamViewerServiceEnabled 并经 ldvs 回读校验（需输入 yes 确认）
sh /var/tmp/patch_webcam.sh patch

# （可选）持久化覆写模式：挂载 / 为可写、备份原文件至 /var/tmp/webcam_backup 并原子替换
sh /var/tmp/patch_webcam.sh patch-rw

# （可选）仅单独写入并回读校验 FEATURE_CamViewerServiceEnabled=true
sh /var/tmp/patch_webcam.sh enable-feature

# 3. 重启车机 UI 与 VAPI 服务（qtcar / qtcar-vehicle）并校验进程内存映射
sh /var/tmp/patch_webcam.sh restart-ui

# 4. 随时查看挂载状态、偏移字节、开关状态及进程实际加载映射
sh /var/tmp/patch_webcam.sh status

# 5. 一键回滚（卸载 bind 挂载；若曾使用 patch-rw 则从备份还原原文件，并还原 FEATURE_CamViewerServiceEnabled 原值）
sh /var/tmp/patch_webcam.sh restore
```

### 环境变量选项

- `PATCH_DIR`：自定义 bind 副本目录（默认 `/var/car-menu`）。
- `BACKUP_DIR`：自定义 `patch-rw` 备份与开关原值记录目录（默认 `/var/tmp/webcam_backup`）。
- `EXPECTED_ORIG_B5`：指定期望的原厂前 5 字节（如 `EXPECTED_ORIG_B5="41 54 55 53 48" sh /var/tmp/patch_webcam.sh patch`），不匹配则拒绝写入。
