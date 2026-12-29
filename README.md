# 特斯拉 MCU3 (`2026.2.11`) root 后远程实时摄像头无损补丁

车机获取 root 权限后，一键开启手机 App **「实时摄像头」**（适用 AMD Ryzen / MCU3 / `2026.2.11` 固件，仅改 3 个文件共 15 处 / 67 字节）。

**特点**：不改原厂系统文件、不改任何车机配置项，只是临时挂副本上去用；**不想用了随时一键还原，或者直接重启车机也会自动恢复原厂**。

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

- 输入 **`1`**：一键生效（自动核对原厂文件、打补丁、安全只读挂载并重启车机界面，黑屏重启几秒钟属于正常现象）
- 输入 **`2`**：一键还原成原厂状态（保留副本文件，下次还能直接用）
- 输入 **`3`**：一键还原并顺便删掉副本文件（释放约 117 MB 空间）

也可以直接带数字运行，不用手动选：

```sh
sh /var/tmp/patch_webcam.sh 1   # 直接开启
sh /var/tmp/patch_webcam.sh 2   # 直接还原
sh /var/tmp/patch_webcam.sh 3   # 还原并清理文件
```

---

## 注意事项

- 必须使用 **root** 权限运行。
- 仅适用于 **AMD Ryzen（MCU3）`2026.2.11`** 固件；脚本运行前会自动核对文件大小和原厂字节，版本不对会直接停下，不会乱改系统。
- 车机重启或断电后补丁会自动失效、回到原厂，想继续用再跑一次 `sh /var/tmp/patch_webcam.sh 1` 即可。
