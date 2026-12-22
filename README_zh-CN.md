<p align="center">
  <img
    src="docs/header-gifs/SS002-Yellow.gif"
    alt="Snoopy Screensaver Preview"
    width="600"
  />
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-14%2B-000000?style=for-the-badge&logo=apple&logoColor=white" alt="macOS 14+" />
  <img src="https://img.shields.io/badge/Apple%20Silicon%20%7C%20Intel-universal-0A84FF?style=for-the-badge" alt="Apple Silicon | Intel" />
  <a href="https://github.com/dingdangnao/Snoopy-Screensaver/releases/latest"><img src="https://img.shields.io/github/v/release/dingdangnao/Snoopy-Screensaver?include_prereleases&display_name=release&color=FFDD00&style=for-the-badge" alt="Latest release" /></a>
  <a href="https://github.com/dingdangnao/Snoopy-Screensaver/commits/main"><img src="https://img.shields.io/github/last-commit/dingdangnao/Snoopy-Screensaver?style=for-the-badge" alt="Last commit" /></a>
</p>

<p align="center">
  <a href="./README.md">English</a> |
  <strong>简体中文</strong>
</p>

# Snoopy Screensaver for macOS

将 Apple TV 上的史努比屏幕保护程序适配到 macOS，并支持动态桌面与天气联动。

**2.0** 新增设置程序、动态桌面壁纸、天气与位置设置，并支持 tvOS 27.3 Beta 3 的有声素材；在 macOS 26 上还可以直接设为系统壁纸。

> 非官方项目，与 Apple、Peanuts Worldwide 或相关权利人无关。

**Created by 叮噹鬧 | DINGDANGNAO**

<br>

## 安装

需要 macOS 14 或更高版本（Apple Silicon 或 Intel）。

<br>

首次安装请从以下任一网盘下载最新版 `.pkg` 安装包和完整素材包 `Snoopy-AssetPack-1.0.42.zip`（约 10.80 GB）。本仓库不托管媒体素材。

* [Google Drive](https://drive.google.com/drive/folders/1BqMdResB0hqw-3jT-A-ECue_te9-zqjK?usp=share_link)
* [Dropbox](https://www.dropbox.com/scl/fo/bnvazjlx40h83p6zfk7ba/ANTRpH-ND9bU1y9JP-MigfY?rlkey=55hz9p5g8e5b4bqinbjamtu1e&st=h8j1r5re&dl=0)
* [百度网盘](https://pan.baidu.com/s/1EB9CyB1AxQBHx2dYaaEtvA?pwd=w6aa)，提取码：`w6aa`
* [夸克网盘](https://pan.quark.cn/s/4eadaf761e47?pwd=DCt4)，提取码：`DCt4`

1. 双击 `.pkg` 安装。完成后 Snoopy 会在后台运行，点击菜单栏的爪印图标可打开设置。
2. 解压完整素材包，将 `AssetPack` 文件夹放入 `~/Library/Application Support/Snoopy/`。找不到素材时，可点击 Snoopy 设置中的“打开目录”。
3. 打开「系统设置 → 墙纸 → 屏幕保护程序」，在“其他”中选择 Snoopy。在 macOS 26 上也可以改用“系统壁纸”播放方式，见[功能](#功能)。

<br>

```text
~/Library/Screen Savers/Snoopy.saver
/Applications/Snoopy.app                           # 设置、动态桌面、天气、壁纸扩展（无权限时在 ~/Applications）
~/Library/Application Support/Snoopy/AssetPack/    # asset-index.json、SnoopyAssets/、DerivedMedia/（可选）
```

<br>

> ⚠️ **已安装过素材包的用户**如需更新素材，只需下载 `Snoopy-AssetPack-Update-1.0.41-to-1.0.42.zip`，按解压后 `Update-Notes` 中的说明操作。

<br>

## 功能

可从 `Snoopy.app`、Spotlight、菜单栏图标或屏保选项打开设置。

* **播放方式**（macOS 26 及以上）：
  * **传统方式**：屏保、锁屏和动态桌面分开播放，切换时画面会重新开始。支持 macOS 14 及以上的所有版本。
  * **系统壁纸**：在「系统设置 → 墙纸」中选择 Snoopy，并把屏幕保护程序设为“自动”，桌面、锁屏和屏保就是同一段连续的播放，切换时画面不中断。第一次切换时会一步步引导设置，每一步都可以跳过；没设置好时，“播放方式”旁会出现提示图标。借助 macOS 尚未公开的墙纸功能实现，今后的系统更新中可能会有变化。
* **动态桌面**（传统方式）：在设置或菜单栏中开启后，在桌面图标后播放场景；菜单里的“下一个场景”会走完整转场切换到下一个场景。
* **统一显示器**：所有显示器播放同一个场景（默认开启）。
* **声音** — 1.0.42 素材包为 25 个[主场景 ID](docs/AS_TRIGGER_CONDITIONS_zh-CN.md)提供音效，还包含角色动作、转场和访客音效。待机场景按地点、季节和时段搭配环境声。屏保和动态桌面默认静音，可在设置或菜单栏的“声音”中开启并调节音量。使用多台显示器时，需开启「统一显示器」，声音只从一台显示器播放。
* **天气联动**：设置天气平台和位置后，下雨、下雪、刮风等场景会跟随当地天气出现。支持 Open-Meteo（无需密钥）、彩云天气（Token）、和风天气（API Key + API Host）、OpenWeather（API Key）。凭据保存在钥匙串；更新频率 1 / 3 / 5 / 8 / 12 小时；可跟随系统位置或填写城市。

<br>

## 卸载

在设置最底部点「卸载 Snoopy…」。应用、屏保和壁纸扩展会移到废纸篓，设置、缓存和钥匙串中的天气凭据会被清除。素材包可以选择一起删除；不删除的话保留在 `~/Library/Application Support/Snoopy/AssetPack`，以后可以手动删除。

如果在系统设置中选了 Snoopy 作为墙纸，卸载后请在「系统设置 → 墙纸」中另选一张。

<br>

## 从源码构建

需要 Xcode。开发时将解压后的 `SnoopyAssets` 放入 `Resources/`。使用 macOS 26 SDK 构建时，会一并生成壁纸扩展并放进 `Snoopy.app`。

```sh
./scripts/build_and_install.sh                  # 构建并安装到当前用户
./scripts/build_and_install.sh --update-assets  # 同时替换已安装的素材包
./scripts/package_pkg.sh                        # .release-archive/Snoopy-<版本>-update.pkg
./scripts/package_release.sh                    # 含 “Install Snoopy.command” 的 ZIP
./scripts/release.sh                            # Developer ID 构建，签名并公证的 PKG
swift test
```

默认使用本地临时签名。`release.sh` 需要 `SNOOPY_CODE_SIGN_IDENTITY`（Developer ID Application）、`SNOOPY_INSTALLER_SIGN_IDENTITY`（Developer ID Installer）和 `SNOOPY_NOTARY_PROFILE`（`notarytool store-credentials` 保存的凭据名称）。临时签名的新构建可能读不到旧构建保存的钥匙串项，按设置提示重新保存凭据即可。

`package_release.sh [saver] [zip] --include-assets /path/to/AssetPack` 可生成完整 ZIP；PKG 始终只包含程序。

<br>

## 版权与免责声明

Snoopy、Peanuts、Apple TV 及相关名称、角色、商标和媒体资源归各自权利人所有。

本项目是非官方的技术研究与兼容播放实现，与 Apple、Peanuts Worldwide 或其他相关权利人不存在授权、赞助、认可或合作关系。

第三方媒体素材不属于本项目作者，其下载、使用和保存行为由使用者自行负责，并应遵守适用的法律法规及相关权利人的要求。

Copyright © 2026 DINGDANGNAO. All rights reserved.

<br>

## 请我吃骨头 🦴

<p align="center">
  <a href="https://www.buymeacoffee.com/diao"><img src="docs/buy-me-a-bone.svg" alt="Buy me a Bone 🦴" /></a>
</p>
