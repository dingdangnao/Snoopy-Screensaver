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

> This is an unofficial project and is not affiliated with Apple, Peanuts Worldwide, or any other relevant rights holders.

**Created by 叮噹鬧 | DINGDANGNAO** · built primarily with Codex 😂

## Install

Requires macOS 14 or later (Apple Silicon or Intel).

1. Download the installer and double-click the `.pkg`:
   * [Google Drive](https://drive.google.com/file/d/1zl3f0EEWFcJw_gS6e96lo1ba6qe5-6TI/view?usp=sharing)
   * [Baidu Netdisk](https://pan.baidu.com/s/1zWw7ZDcAb75JAsjp5x8G1Q?pwd=utpq), passcode: `utpq`
2. Download the asset pack (about **7.2 GB**; this repository hosts no media):
   * [Google Drive](https://drive.google.com/file/d/1nMUCcU_zkRBOaJ5IQS8BWdLUJLnOv4Ai/view?usp=sharing)
   * [Quark Cloud Drive](https://pan.quark.cn/s/554975cdd205?pwd=vKiR), passcode: `vKiR`
   * [Baidu Netdisk](https://pan.baidu.com/s/1sfme9oQ2ruLxBNSkK5SFOg), passcode: `53cm`
3. Put the assets in `~/Library/Application Support/SNOOPY/AssetPack/` so that it contains `asset-index.json` (also in this repository's `Resources/`) and `SnoopyAssets/`. SNOOPY settings open after installation and offer an **Open Folder** button until the pack is found.

The installer contains only the program and installs for the current user. Updates keep your assets and settings; a legacy `Snoopy.saver` larger than 7 GB has its embedded assets migrated automatically. Replaced programs and asset packs are kept in `~/Library/Application Support/SNOOPY/Backups/`.

```text
~/Library/Screen Savers/SNOOPY.saver
~/Applications/SNOOPY.app                          # settings, wallpaper, weather
~/Library/Application Support/SNOOPY/AssetPack/    # asset-index.json, SnoopyAssets/, DerivedMedia/ (optional)
```

The asset links are provided solely for compatibility testing and technical research, with no guarantee of availability or integrity.

## Features

Open settings from `SNOOPY.app`, Spotlight, the menu bar icon, or the screen saver options.

* **Desktop wallpaper** – plays the scenes behind your desktop icons; pauses during sleep, while the screen saver runs, or when the desktop is fully covered.
* **Unified Displays** – plays the same scene on every display (off by default).
* **Weather** – Open-Meteo (no key), Caiyun (Token), QWeather (API Key + API Host) or OpenWeather (API Key). Credentials are stored in Keychain; refresh every 1, 3, 5, 8 or 12 hours; use the system location or a city name.
* **Menu bar icon** – shows location, weather and last update, and starts or stops the wallpaper. With the icon hidden and the wallpaper off, the app quits by itself when idle.
* **Launch at Login** – off by default.

## Build from Source

Requires Xcode. For development, extract `SnoopyAssets` into `Resources/`.

```sh
./scripts/build_and_install.sh                  # build and install for the current user
./scripts/build_and_install.sh --update-assets  # also replace the installed asset pack
./scripts/package_pkg.sh                        # .release-archive/SNOOPY-<version>-update.pkg
./scripts/package_release.sh                    # ZIP with "Install SNOOPY.command"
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
