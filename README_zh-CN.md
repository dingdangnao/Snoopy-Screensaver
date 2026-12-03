<p align="center">
  <img
    src="https://cloud.dingdangnao.com/260712/d2ea199a-1322-4921-9015-829fb8c594d2.png"
    alt="Snoopy Screensaver Preview"
    width="600"
  />
</p>

<p align="center">
  <a href="./README.md">English</a> |
  <strong>简体中文</strong>
</p>

# Snoopy Screensaver for macOS

将 Apple TV 上的史努比屏幕保护程序适配到 macOS，并支持动态桌面与天气联动。

> 非官方项目，与 Apple、Peanuts Worldwide 或相关权利人无关。

**Created by 叮噹鬧 | DINGDANGNAO** · 主要使用 Codex 编写 😂

## 安装

需要 macOS 14 或更高版本（Apple Silicon 或 Intel）。

1. 下载安装包并双击 `.pkg`：
   * [Google Drive](https://drive.google.com/file/d/1zl3f0EEWFcJw_gS6e96lo1ba6qe5-6TI/view?usp=sharing)
   * [百度网盘](https://pan.baidu.com/s/1zWw7ZDcAb75JAsjp5x8G1Q?pwd=utpq)，提取码：`utpq`
2. 下载素材包（约 **7.2 GB**，本仓库不托管任何媒体素材）：
   * [Google Drive](https://drive.google.com/file/d/1nMUCcU_zkRBOaJ5IQS8BWdLUJLnOv4Ai/view?usp=sharing)
   * [夸克网盘](https://pan.quark.cn/s/554975cdd205?pwd=vKiR)，提取码：`vKiR`
   * [百度网盘](https://pan.baidu.com/s/1sfme9oQ2ruLxBNSkK5SFOg)，提取码：`53cm`
3. 将素材放入 `~/Library/Application Support/SNOOPY/AssetPack/`，使其中包含 `asset-index.json`（本仓库 `Resources/` 中也有）与 `SnoopyAssets/`。安装完成后会自动打开 SNOOPY 设置，找到素材前会显示“打开目录”按钮。

安装包只包含程序，并安装到当前用户。升级保留素材与设置；超过 7 GB 的旧版 `Snoopy.saver` 会自动迁移其内嵌素材。被替换的程序和素材包保留在 `~/Library/Application Support/SNOOPY/Backups/`。

```text
~/Library/Screen Savers/SNOOPY.saver
~/Applications/SNOOPY.app                          # 设置、动态桌面、天气
~/Library/Application Support/SNOOPY/AssetPack/    # asset-index.json、SnoopyAssets/、DerivedMedia/（可选）
```

素材链接仅用于兼容性测试和技术研究，不保证可用性及文件完整性。

## 功能

可从 `SNOOPY.app`、Spotlight、菜单栏图标或屏保选项打开设置。

* **动态桌面**：在桌面图标后播放场景；睡眠、屏保运行或桌面被完全遮挡时暂停。
* **统一显示器**：所有显示器播放同一个场景（默认关闭）。
* **天气联动**：Open-Meteo（无需密钥）、彩云天气（Token）、和风天气（API Key + API Host）、OpenWeather（API Key）。凭据保存在钥匙串；更新频率 1 / 3 / 5 / 8 / 12 小时；可跟随系统位置或填写城市。
* **菜单栏图标**：显示位置、天气和更新时间，并可开始或停止壁纸。隐藏图标且关闭壁纸后，程序空闲时自动退出。
* **开机启动**：默认关闭。

## 从源码构建

需要 Xcode。开发时将解压后的 `SnoopyAssets` 放入 `Resources/`。

```sh
./scripts/build_and_install.sh                  # 构建并安装到当前用户
./scripts/build_and_install.sh --update-assets  # 同时替换已安装的素材包
./scripts/package_pkg.sh                        # .release-archive/SNOOPY-<版本>-update.pkg
./scripts/package_release.sh                    # 含 “Install SNOOPY.command” 的 ZIP
./scripts/release.sh                            # Developer ID 构建，签名并公证的 PKG
swift test
```

默认使用本地临时签名。`release.sh` 需要 `SNOOPY_CODE_SIGN_IDENTITY`（Developer ID Application）、`SNOOPY_INSTALLER_SIGN_IDENTITY`（Developer ID Installer）和 `SNOOPY_NOTARY_PROFILE`（`notarytool store-credentials` 保存的凭据名称）。临时签名的新构建可能读不到旧构建保存的钥匙串项，按设置提示重新保存凭据即可。

`package_release.sh [saver] [zip] --include-assets /path/to/AssetPack` 可生成完整 ZIP；PKG 始终只包含程序。

## 版权与免责声明

Snoopy、Peanuts、Apple TV 及相关名称、角色、商标和媒体资源归各自权利人所有。

本项目是非官方的技术研究与兼容播放实现，与 Apple、Peanuts Worldwide 或其他相关权利人不存在授权、赞助、认可或合作关系。

第三方媒体素材不属于本项目作者，其下载、使用和保存行为由使用者自行负责，并应遵守适用的法律法规及相关权利人的要求。

Copyright © 2026 DINGDANGNAO. All rights reserved.
