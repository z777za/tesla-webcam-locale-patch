# Tesla MCU `VehicleUtils::hasWebcamLocale()` Patch Script

用于通过 SSH 安全地对特斯拉车机（x86-64）三个二进制中的 `VehicleUtils::hasWebcamLocale()` 函数入口打补丁，使其恒返回 `true`，配合 `FEATURE_CamViewerServiceEnabled` 开关解除地区门控限制。

> **风险提示**
> - 文件偏移地址**强绑定特定固件版本**，实操前务必先运行 `check` 并用反汇编工具确认该偏移确实是 `VehicleUtils::hasWebcamLocale()` 的入口。
> - 本脚本会自动备份原文件到 `/var/tmp/webcam_backup`，并采用“修改副本 + 原子替换”避免覆盖运行中的二进制。
> - 修改车机系统文件存在风险，请自行评估并做好额外离线备份。

---

## 补丁原理与补丁表

三个二进制各 patch 一处 `VehicleUtils::hasWebcamLocale()` 的函数入口，原字节相同，全部替换为：

```text
b0 01 c3 90 90  →  mov al, 1 ; ret ; nop ; nop
```

- `b0 01` (`mov al, 1`)：将 `bool` 返回值寄存器 `al` 设为 `1`（`true`）。
- `c3` (`ret`)：立刻返回，跳过后续地区检查逻辑。
- `90 90` (`nop; nop`)：补齐 5 字节占位。

| 组件 | 车机路径 | 文件偏移 | 目标函数 |
| :--- | :--- | :--- | :--- |
| GUI 库 | `/usr/tesla/UI/lib/libQtCarGUI.so.1.0.0` | `0x3736ba0` (57895840) | `VehicleUtils::hasWebcamLocale()` |
| VAPI 库 | `/usr/tesla/UI/lib/libQtCarVAPI.so.1.0.0` | `0x6ed0c0` (7262400) | `VehicleUtils::hasWebcamLocale()` |
| QtCarServer | 动态查找（通常 `/usr/tesla/UI/bin/QtCarServer`） | `0xb7f2e0` (12055264) | 同一函数的 Server 副本 |

### 配套配置开关

需同时开启：`FEATURE_CamViewerServiceEnabled`（与 `hasWebcamLocale()` 构成 AND 门控关系）。

---

## 脚本内置检查项

- **必需与可选工具检查**：校验 `python3`、`mount`、`cp`、`mv`、`sync`、`grep`、`find`、`readlink` 及 `ldd`/`readelf`/`objdump`/`sv`/`killall` 等辅助工具。
- **Python 环境检查**：验证 `python3` 版本及 `os`、`shutil`、`struct` 标准库。
- **ELF 架构校验**：校验三个文件均为合法的 **64-bit x86-64 ELF**，防止误操作非 x86-64 架构。
- **动态运行库依赖检查**：若系统存在 `ldd`，检查三个目标文件的动态库依赖状态。
- **原字节一致性校验**：写入前校验三处偏移的前 5 字节完全一致，不一致直接中止。
- **保护性备份**：首次备份原文件至 `/var/tmp/webcam_backup`，重复运行不覆盖原始备份。

---

## 在车机 SSH 中获取脚本

### 方式 1：直接下载（车机可访问 GitHub 时）

```bash
curl -fsSL https://raw.githubusercontent.com/z777za/tesla-webcam-locale-patch/main/patch_webcam.sh -o /var/tmp/patch_webcam.sh
chmod +x /var/tmp/patch_webcam.sh
```

### 方式 2：本地下载后通过 `scp` 上传

```bash
# 在本地电脑执行
scp patch_webcam.sh root@<车机IP>:/var/tmp/patch_webcam.sh

# 在车机 SSH 执行（若在 Windows 编辑过，先去掉 CRLF）
sed -i 's/\r$//' /var/tmp/patch_webcam.sh
chmod +x /var/tmp/patch_webcam.sh
```

---

## 使用方法

```bash
# 1. 只读检查（环境/运行库/ELF架构、三处原字节一致性、探测 FEATURE_CamViewerServiceEnabled）
/var/tmp/patch_webcam.sh check

# 2. 确认无误后打补丁（自动备份 + 二次输入 yes 确认 + 原子替换）
/var/tmp/patch_webcam.sh patch

# 3. 确认开启 FEATURE_CamViewerServiceEnabled 后，重启车机 UI
/var/tmp/patch_webcam.sh restart-ui
# 或直接整机重启：reboot / 长按方向盘双滚轮

# 4. 如需回滚，一键从备份恢复原文件
/var/tmp/patch_webcam.sh restore
```
