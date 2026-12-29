# 特斯拉 2026.26.200.11（焕新 3 / AMD）root 后一键无损补丁

车机获取 root 权限后，一键同时开启以下 4 项功能（3 个文件共 31 处修改）：

- **远程实时摄像头**（手机 App 实时查看哨兵画面）
- **TLSSC**（红绿灯停车 / 绿灯跟随，保留用户开关）
- **自动换挡**（GUI + VAPI 侧完整开启）
- **解除 AP 速度限制**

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

运行后按提示输入数字即可：

- 输入 **`1`**：一键生效（自动核对原厂文件和 31 处字节 → 临时文件打补丁 → 只读挂载 → 重启车机界面并轮询等待就绪）
- 输入 **`2`**：一键还原成原厂状态（保留副本文件，下次还能直接用）
- 输入 **`3`**：一键还原并顺便删掉副本文件（释放磁盘空间）
- 输入 **`4`**：纯只读体检（先检查 31 个点在车机上是否全部匹配，不做任何改动，推荐第一次跑前先点这个）

也可以直接带参数运行，不用手动选：

```sh
sh /var/tmp/patch_webcam.sh status   # 先做纯只读体检（推荐）
sh /var/tmp/patch_webcam.sh 1        # 直接开启（等价于 apply）
sh /var/tmp/patch_webcam.sh 2        # 直接还原（等价于 revert）
sh /var/tmp/patch_webcam.sh 3        # 还原并清理副本（等价于 clean）
```

> **纯内存零残留模式**（不写闪存，重启连副本一起消失）：
> ```sh
> PATCH_DIR=/tmp/car-menu sh /var/tmp/patch_webcam.sh 1
> ```

---

## 注意事项

- 必须使用 **root** 权限运行。
- 脚本运行前会自动逐点核对原厂字节，**只要有任意一点对不上就会直接停止，不会乱改系统**。
- 车机重启或断电后补丁会自动失效、回到原厂，想继续用再跑一次 `sh /var/tmp/patch_webcam.sh 1` 即可。
- 涉及 TLSSC、自动换挡和 AP 限速，请先在安全环境下谨慎测试，遵守交通法规，注意行车安全。
