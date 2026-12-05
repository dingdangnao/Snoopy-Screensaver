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

**2.0 Beta** 新增设置程序、动态桌面壁纸、天气与位置设置，并支持 tvOS 27.3 Beta 3 的有声素材。

> 非官方项目，与 Apple、Peanuts Worldwide 或相关权利人无关。

**Created by 叮噹鬧 | DINGDANGNAO**

## 安装

需要 macOS 14 或更高版本（Apple Silicon 或 Intel）。

<br>

安装包和素材包均已放置在网盘文件夹中：

* [Google Drive](https://drive.google.com/drive/folders/1BqMdResB0hqw-3jT-A-ECue_te9-zqjK?usp=share_link)
* [Dropbox](https://www.dropbox.com/scl/fo/bnvazjlx40h83p6zfk7ba/ANTRpH-ND9bU1y9JP-MigfY?rlkey=55hz9p5g8e5b4bqinbjamtu1e&st=h8j1r5re&dl=0)
* [百度网盘](https://pan.baidu.com/s/1EB9CyB1AxQBHx2dYaaEtvA?pwd=w6aa)，提取码：`w6aa`
* [夸克网盘](https://pan.quark.cn/s/4eadaf761e47?pwd=DCt4)，提取码：`DCt4`

需要下载其中的两个文件：

* **安装包**：最新的 `Snoopy-2.0.xxx.pkg`。
* **素材包**：`Snoopy-AssetPack-2.0-Beta.zip`，约 **9 GB**。本仓库不托管任何媒体素材。

<br>

下载完成后：

1. 双击 `.pkg` 安装，完成后会自动打开 Snoopy 设置。
2. 解压素材包，将 `AssetPack` 文件夹放入 `~/Library/Application Support/Snoopy/`，使 `AssetPack/` 中包含 `asset-index.json`（本仓库 `Resources/` 中也有）与 `SnoopyAssets/`。找到素材前，设置窗口会显示“打开目录”按钮。
3. 打开「系统设置 → 墙纸 → 屏幕保护程序」，在“其他”中选择 Snoopy。

<br>

素材包已包含原有素材、tvOS 27.3 Beta 3 新增的两个有声素材包（`BDL_000_CORE_4K_v22`、`BDL_Build_OnDevice_4K_v19`）和代理视频。本仓库的 `asset-index.json` 同时覆盖新旧两代素材：只装旧素材包照常静音播放，新旧都装时同一场景优先使用带声音的新版本。

安装包只包含程序，并安装到当前用户。升级保留素材与设置；超过 7 GB 的旧版 `Snoopy.saver` 会自动迁移其内嵌素材。被替换的程序和素材包保留在 `~/Library/Application Support/Snoopy/Backups/`。

```text
~/Library/Screen Savers/Snoopy.saver
~/Applications/Snoopy.app                          # 设置、动态桌面、天气
~/Library/Application Support/Snoopy/AssetPack/    # asset-index.json、SnoopyAssets/、DerivedMedia/（可选）
```

素材链接仅用于兼容性测试和技术研究，不保证可用性及文件完整性。

## 功能

可从 `Snoopy.app`、Spotlight、菜单栏图标或屏保选项打开设置。

* **动态桌面**：在设置或菜单栏中开启后，在桌面图标后播放场景；菜单里的“下一个场景”会走完整转场切换到下一个场景。睡眠、屏保运行或桌面被完全遮挡时暂停。
* **统一显示器**：所有显示器播放同一个场景（默认开启）。
* **声音**：支持 tvOS 27.3 Beta 3 的有声素材。Apple 目前只给一部分素材配了声音：10 个场景动画，以及角色动作、转场和访客；其余内容仍然静音播放。待机场景还会按地点（后院或树林）、季节和白天黑夜搭配环境声。屏保和动态桌面默认都不出声，开启后音量可调。多台显示器时需要开启「统一显示器」才能开启声音，并且只有一台出声。
* **天气联动**：设置天气平台和位置后，下雨、下雪、刮风等场景会跟随当地天气出现。支持 Open-Meteo（无需密钥）、彩云天气（Token）、和风天气（API Key + API Host）、OpenWeather（API Key）。凭据保存在钥匙串；更新频率 1 / 3 / 5 / 8 / 12 小时；可跟随系统位置或填写城市。
* **菜单栏图标**：显示位置、天气和更新时间，并可开始或停止壁纸。隐藏图标且关闭壁纸后，程序空闲时自动退出。
* **开机启动**：默认关闭。
* **界面语言**：简体中文、繁體中文、English、日本語、한국어，跟随系统语言；其他语言显示英文。

## 从源码构建

需要 Xcode。开发时将解压后的 `SnoopyAssets` 放入 `Resources/`。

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

### 发布更新

Snoopy 运行时每天检查一次 [GitHub 最新发布](https://github.com/dingdangnao/Snoopy-Screensaver/releases/latest)，也可以在菜单中选择 **检查更新…**。发现 tag 版本更新的发布时，会下载其中的安装包，校验后用“安装器”打开。每次发布：

1. 提高 `App/Info.plist` 中的版本号，以及 Xcode 工程中的 `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION`。版本号是用点分隔的数字（`2.0.004`），逐段按数值比较。
2. 用 `release.sh` 生成安装包。更新器只打开由团队 `HUR49FVWF4` 的 Developer ID Installer 证书签名并经过公证的安装包。
3. 新建发布，tag 就是版本号本身（`2.0.004`，不加 `v`），上传安装包并命名为 `Snoopy-<版本号>.pkg`。不要标记为预发布，也不要停留在草稿：这两种不会推送。GitHub 会记录资产的 SHA-256，更新器用它校验下载的文件；没有它的资产只提供发布页面的链接。
4. 更新说明：先写中文部分，接着一行 `---`，再写标题中带“(English)”的英文部分。中文用户看到前者，其他语言看到英文部分。以“下载”/“Download”开头的小节不会显示在更新窗口里。

`Tools/UpdateSmoke.swift` 执行同样的检查和校验，但不打开安装器：`UpdateSmoke 2.0.003`（和其他工具一样与 `Sources/SnoopyTVCore/*.swift` 一起编译）。

## 版权与免责声明

Snoopy、Peanuts、Apple TV 及相关名称、角色、商标和媒体资源归各自权利人所有。

本项目是非官方的技术研究与兼容播放实现，与 Apple、Peanuts Worldwide 或其他相关权利人不存在授权、赞助、认可或合作关系。

第三方媒体素材不属于本项目作者，其下载、使用和保存行为由使用者自行负责，并应遵守适用的法律法规及相关权利人的要求。

Copyright © 2026 DINGDANGNAO. All rights reserved.
