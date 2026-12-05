<p align="center">
  <img
    src="https://cloud.dingdangnao.com/260712/d2ea199a-1322-4921-9015-829fb8c594d2.png"
    alt="Snoopy Screensaver Preview"
    width="600"
  />
</p>

<p align="center">
  <strong>English</strong> |
  <a href="./README_zh-CN.md">简体中文</a>
</p>

# Snoopy Screensaver for macOS

A macOS adaptation of the Snoopy screen saver from Apple TV, with an optional live desktop wallpaper and weather-aware scenes.

**2.0 Beta** adds a settings app, a live desktop wallpaper, weather and location settings, and the sound of the tvOS 27.3 Beta 3 assets.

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

* **Installer**: the latest `Snoopy-2.0.xxx.pkg`.
* **Asset pack**: `Snoopy-AssetPack-2.0-Beta.zip`, about **9 GB**. This repository hosts no media.

<br>

Once downloaded:

1. Double-click the `.pkg` to install. Snoopy settings open when it finishes.
2. Unzip the asset pack and put the `AssetPack` folder in `~/Library/Application Support/Snoopy/`, so that `AssetPack/` contains `asset-index.json` (also in this repository's `Resources/`) and `SnoopyAssets/`. Until the pack is found, the settings window offers an **Open Folder** button.
3. Open System Settings → Wallpaper → Screen Saver and choose Snoopy under Other.

<br>

The asset pack contains the earlier assets, the two bundles with sound added in tvOS 27.3 Beta 3 (`BDL_000_CORE_4K_v22`, `BDL_Build_OnDevice_4K_v19`) and the proxy videos. The `asset-index.json` in this repository covers both generations: the earlier pack alone plays silently as before, and with both installed the newer copy of a scene (the one with sound) is used.

The installer contains only the program and installs for the current user. Updates keep your assets and settings; a legacy `Snoopy.saver` larger than 7 GB has its embedded assets migrated automatically. Replaced programs and asset packs are kept in `~/Library/Application Support/Snoopy/Backups/`.

```text
~/Library/Screen Savers/Snoopy.saver
~/Applications/Snoopy.app                          # settings, wallpaper, weather
~/Library/Application Support/Snoopy/AssetPack/    # asset-index.json, SnoopyAssets/, DerivedMedia/ (optional)
```

The asset links are provided solely for compatibility testing and technical research, with no guarantee of availability or integrity.

## Features

Open settings from `Snoopy.app`, Spotlight, the menu bar icon, or the screen saver options.

* **Live Wallpaper** – turn it on in settings or from the menu bar to play the scenes behind your desktop icons; **Next Scene** in the menu moves on through the authored transition. It pauses during sleep, while the screen saver runs, or when the desktop is fully covered.
* **Unified Displays** – plays the same scene on every display (on by default).
* **Sound** – supports the tvOS 27.3 Beta 3 assets with sound. Apple has added sound to only part of the material so far: 10 of the scene movies, plus character animations, transitions and visitors; everything else plays silently as before. Idle scenes also get an ambient bed chosen by location (backyard or woodland), season, and day or night. Off by default for both the screen saver and the wallpaper, with adjustable volume. With several displays, sound needs Unified Displays and only one display is heard.
* **Weather** – set a weather service and a location, and rain, snow, wind and other scenes follow the weather outside. Open-Meteo (no key), Caiyun (Token), QWeather (API Key + API Host) or OpenWeather (API Key). Credentials are stored in Keychain; refresh every 1, 3, 5, 8 or 12 hours; use the system location or a city name.
* **Menu bar icon** – shows location, weather and last update, and starts or stops the wallpaper. With the icon hidden and the wallpaper off, the app quits by itself when idle.
* **Launch at Login** – off by default.
* **Languages** – English, 日本語, 한국어, 简体中文 and 繁體中文, following the macOS language; other languages use English.

## Build from Source

Requires Xcode. For development, extract `SnoopyAssets` into `Resources/`.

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

### Publishing an update

Snoopy checks the [latest GitHub release](https://github.com/dingdangnao/Snoopy-Screensaver/releases/latest) once a day while it runs, and from **Check for Updates…** in its menu. It offers a release whose tag is a newer version, downloads its installer, checks it and opens it in Installer. For each release:

1. Raise the version in `App/Info.plist` and `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` in the Xcode project. Versions are numbers separated by dots (`2.0.004`) and are compared number by number.
2. Build the installer with `release.sh`. The updater opens only a package signed with the Developer ID Installer certificate of team `HUR49FVWF4` and notarized.
3. Create a release whose tag is the version itself (`2.0.004`, no `v`), and upload the installer as `Snoopy-<version>.pkg`. Don't mark it as a pre-release or leave it as a draft: those are not offered. GitHub records the asset's SHA-256, which the updater compares with the download; an asset without it is offered only as a link to the release page.
4. Release notes: a Chinese section, then `---`, then a section whose heading contains "(English)". Chinese readers see the first, everyone else the English one. Headings starting with "Download" / "下载" are left out of the update window.

`Tools/UpdateSmoke.swift` runs the same check and verification without opening Installer: `UpdateSmoke 2.0.003` (compiled with `Sources/SnoopyTVCore/*.swift`, like the other tools).

## Copyright and Disclaimer

Snoopy, Peanuts, Apple TV, and all related names, characters, trademarks, and media assets belong to their respective rights holders.

This is an unofficial technical research and compatibility playback project. It is not affiliated with, authorized by, sponsored by, endorsed by, or developed in cooperation with Apple, Peanuts Worldwide, or any other relevant rights holders.

Third-party media assets do not belong to the author of this project. Users are solely responsible for downloading, using, and storing such assets and must comply with all applicable laws, regulations, and requirements imposed by the relevant rights holders.

Copyright © 2026 DINGDANGNAO. All rights reserved.
