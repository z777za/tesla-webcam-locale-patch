# 特斯拉 MCU3 (AMD) root 后无损补丁脚本

一个脚本同时支持两套已验证的 AMD 车机固件，**运行后自动按车机原厂文件大小识别版本**，绝不混刷：

- **`2026.26.200.11`（焕新 3 / INFOZ）**：自动开启 **TLSSC（红绿灯停车/绿灯跟随）+ 自动换挡 + 解除 AP 速度限制**（GUI + VAPI 共 16 处，并自动检查 `isFSDStopsControlEnabled` 保持跟随用户开关）
- **`2026.2.11`（P12）**：自动开启 **远程实时摄像头**（手机 App 实时查看哨兵画面，3 文件 15 处）

**特点**：不改原厂系统文件、不改任何车机配置项，只是临时挂只读副本上去用；**不想用了随时一键还原，或者直接重启车机也会自动恢复原厂**。

---

## 用法

### 1. 下载脚本到车机（root 下执行）

```sh
curl -fsSL https://raw.githubusercontent.com/z777za/tesla-webcam-locale-patch/main/patch_webcam.sh -o /var/tmp/patch_webcam.sh
chmod +x /var/tmp/patch_webcam.sh
```

### 2. 运行脚本

```sh
sh /var/tmp/patch_webcam.sh
```

脚本会自动识别你的固件版本，按提示输入数字即可：

- 输入 **`1`**：一键生效（核对原厂文件与字节 → 临时文件打补丁并校验 → 只读挂载 → 重启车机界面并轮询等待就绪）
- 输入 **`2`**：一键还原成原厂状态（保留副本文件，下次还能直接用）
- 输入 **`3`**：一键还原并顺便删掉副本文件（释放磁盘空间）
- 输入 **`4`**：纯只读体检（查看识别到的固件、挂载、哈希、进程和服务状态，不做任何改动）

也可以直接带参数运行，不用手动选：

```sh
sh /var/tmp/patch_webcam.sh 1        # 直接开启（等价于 apply）
sh /var/tmp/patch_webcam.sh 2        # 直接还原（等价于 revert）
sh /var/tmp/patch_webcam.sh 3        # 还原并清理副本（等价于 clean）
sh /var/tmp/patch_webcam.sh status   # 纯只读体检（等价于 4）
```

> **纯内存零残留模式**（不写闪存，重启连副本一起消失）：
> ```sh
> PATCH_DIR=/tmp/car-menu sh /var/tmp/patch_webcam.sh 1
> ```

---

## 注意事项

- 必须使用 **root** 权限运行。
- 脚本会自动核对原厂文件大小和每一处原始字节，版本对不上会直接停下，不会乱改系统。
- 车机重启或断电后补丁会自动失效、回到原厂，想继续用再跑一次 `sh /var/tmp/patch_webcam.sh 1` 即可。
- 涉及 TLSSC、自动换挡和 AP 限速，请先在安全环境下谨慎测试，遵守交通法规，注意行车安全。
