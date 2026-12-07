<p align="center">
  <img
    src="https://cloud.dingdangnao.com/260712/d2ea199a-1322-4921-9015-829fb8c594d2.png"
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
  <strong>English</strong> |
  <a href="./README_zh-CN.md">简体中文</a>
</p>

# Snoopy Screensaver for macOS

A macOS adaptation of the Snoopy screen saver from Apple TV, with an optional live desktop wallpaper and weather-aware scenes.

**2.0 Beta** adds a settings app, a live desktop wallpaper, weather and location settings, and the sound of the tvOS 27.3 Beta 3 assets; on macOS 26 Snoopy can also be your system wallpaper.

> This is an unofficial project and is not affiliated with Apple, Peanuts Worldwide, or any other relevant rights holders.

**Created by 叮噹鬧 | DINGDANGNAO**

## Install

Requires macOS 14 or later (Apple Silicon or Intel).

<br>

The installer and the asset pack are both in the shared cloud folders:

* [Google Drive](https://drive.google.com/drive/folders/1BqMdResB0hqw-3jT-A-ECue_te9-zqjK?usp=share_link)
* [Dropbox](https://www.dropbox.com/scl/fo/bnvazjlx40h83p6zfk7ba/ANTRpH-ND9bU1y9JP-MigfY?rlkey=55hz9p5g8e5b4bqinbjamtu1e&st=h8j1r5re&dl=0)
* [Baidu Netdisk](https://pan.baidu.com/s/1EB9CyB1AxQBHx2dYaaEtvA?pwd=w6aa), passcode: `w6aa`
* [Quark Cloud Drive](https://pan.quark.cn/s/4eadaf761e47?pwd=DCt4), passcode: `DCt4`

You need two files from it:

* **Installer**: the latest `.pkg` installer.
* **Asset pack**: `Snoopy-AssetPack-2.1.zip`, about **9 GB**. This repository hosts no media.

<br>

Once downloaded:

1. Double-click the `.pkg` to install. Snoopy settings open when it finishes.
2. Unzip the asset pack and put the `AssetPack` folder in `~/Library/Application Support/Snoopy/`. Until the pack is found, the settings window offers an **Open Folder** button that opens this folder.
3. Open System Settings → Wallpaper → Screen Saver and choose Snoopy under Other. On macOS 26 you can use the System Wallpaper option instead; see [Features](#features).

<br>

```text
~/Library/Screen Savers/Snoopy.saver
/Applications/Snoopy.app                           # settings, wallpaper, weather, wallpaper extension (or in ~/Applications)
~/Library/Application Support/Snoopy/AssetPack/    # asset-index.json, SnoopyAssets/, DerivedMedia/ (optional)
```

The asset links are provided solely for compatibility testing and technical research, with no guarantee of availability or integrity.

## Features

Open settings from `Snoopy.app`, Spotlight, the menu bar icon, or the screen saver options.

* **Show Snoopy As** (macOS 26 and later):
  * **Classic** – the screen saver, lock screen and live wallpaper play separately and start over when you switch between them. Works on macOS 14 and later.
  * **System Wallpaper** – choose Snoopy in System Settings → Wallpaper and set the screen saver to Automatic, and the desktop, lock screen and screen saver become one continuous playback. The first time you switch, a short guide walks you through it, and every step can be skipped; until it's set up, a hint icon appears next to Show Snoopy As. This relies on wallpaper features macOS hasn't made public yet, so future system updates may change it.
* **Live Wallpaper** (Classic) – turn it on in settings or from the menu bar to play the scenes behind your desktop icons; **Next Scene** in the menu moves on through the authored transition. It pauses during sleep, while the screen saver runs, or when the desktop is fully covered.
* **Unified Displays** – plays the same scene on every display (on by default).
* **Sound** – supports the tvOS 27.3 Beta 3 assets with sound. Apple has added sound to only part of the material so far: 10 of the scene movies, plus character animations, transitions and visitors; everything else plays silently as before. Idle scenes also get an ambient bed chosen by location (backyard or woodland), season, and day or night. Off by default for both the screen saver and the wallpaper, with adjustable volume. With several displays, sound needs Unified Displays and only one display is heard.
* **Weather** – set a weather service and a location, and rain, snow, wind and other scenes follow the weather outside. Open-Meteo (no key), Caiyun (Token), QWeather (API Key + API Host) or OpenWeather (API Key). Credentials are stored in Keychain; refresh every 1, 3, 5, 8 or 12 hours; use the system location or a city name.

## Uninstall

Click **Uninstall Snoopy…** at the bottom of the settings. The app, screen saver and wallpaper extension go to the Trash, and the settings, caches and the weather credentials in Keychain are cleared. You can delete the asset pack too; otherwise it stays in `~/Library/Application Support/Snoopy/AssetPack` for you to delete later.

If you chose Snoopy as your wallpaper in System Settings, pick another one under System Settings → Wallpaper afterwards.

## Build from Source

Requires Xcode. For development, extract `SnoopyAssets` into `Resources/`. Built with the macOS 26 SDK, the wallpaper extension is built too and placed inside `Snoopy.app`.

```sh
./scripts/build_and_install.sh                  # build and install for the current user
./scripts/build_and_install.sh --update-assets  # also replace the installed asset pack
./scripts/package_pkg.sh                        # .release-archive/Snoopy-<version>-update.pkg
./scripts/package_release.sh                    # ZIP with "Install Snoopy.command"
./scripts/release.sh                            # Developer ID build, signed + notarized PKG
swift test
```

Builds are ad-hoc signed by default. `release.sh` requires `SNOOPY_CODE_SIGN_IDENTITY` (Developer ID Application), `SNOOPY_INSTALLER_SIGN_IDENTITY` (Developer ID Installer) and `SNOOPY_NOTARY_PROFILE` (a `notarytool store-credentials` profile). An ad-hoc build may lose access to Keychain entries saved by a previous build; re-save the credentials in settings when prompted.

`package_release.sh [saver] [zip] --include-assets /path/to/AssetPack` creates a complete ZIP; PKG installers are always program-only.

## Copyright and Disclaimer

Snoopy, Peanuts, Apple TV, and all related names, characters, trademarks, and media assets belong to their respective rights holders.

This is an unofficial technical research and compatibility playback project. It is not affiliated with, authorized by, sponsored by, endorsed by, or developed in cooperation with Apple, Peanuts Worldwide, or any other relevant rights holders.

Third-party media assets do not belong to the author of this project. Users are solely responsible for downloading, using, and storing such assets and must comply with all applicable laws, regulations, and requirements imposed by the relevant rights holders.

Copyright © 2026 DINGDANGNAO. All rights reserved.

## Buy Me a Bone 🦴

<p align="center">
  <a href="https://www.buymeacoffee.com/diao"><img src="docs/buy-me-a-bone.svg" alt="Buy me a Bone 🦴" /></a>
</p>
