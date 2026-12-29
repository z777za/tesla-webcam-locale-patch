# 特斯拉 2026.26.200.11 root 后无损补丁

车机获取 root 权限后，一键开启以下 6 项功能：

- **远程实时摄像头**（手机 App 实时查看哨兵摄像头）
- **自动换挡**（VAPI 侧）
- **放开 AP 速度限制**
- **剧场全档位播放**（行车/全档位可点剧场、可播视频）
- **剧场挡内全屏**（D/R/N 挡下左上角显示全屏/还原按钮）
- **个性喇叭 Boombox**（解除挡位和通话限制）

**特点**：不改原厂系统文件，只是临时挂个副本上去用；**不想用了随时一键还原，或者直接重启车机也会自动恢复原厂**。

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

- 输入 **`1`**：一键生效（自动核对文件、打补丁、挂载并重启车机界面，黑屏重启几秒钟属于正常现象）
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
- 车机重启或断电后补丁会自动失效、回到原厂，想继续用再跑一次 `sh /var/tmp/patch_webcam.sh 1` 即可。
- 脚本运行前会自动核对车机文件，版本不对会直接停下，不会乱改系统。
- 涉及行车视频播放、自动换挡、AP 限速和 Boombox，请先在安全环境下谨慎测试，遵守交通法规，注意行车安全。
