#!/bin/bash
# Experimental: builds the com.apple.wallpaper extension inside a small host
# application under .build-wallpaper-lab and registers it with LaunchServices.
# Nothing is installed elsewhere and the user's wallpaper is not changed.
# Snoopy.app carries the same extension (scripts/build_companion.sh); with
# both registered, the system may pick either copy.
set -euo pipefail

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
SRC="$ROOT/WallpaperExtension"
OUT="$ROOT/.build-wallpaper-lab"
APP="$OUT/Snoopy Wallpaper Lab.app"
EXT="$APP/Contents/Extensions/SnoopyWallpaper.appex"
TARGET="arm64-apple-macos26.0"
SIGN_IDENTITY="${SNOOPY_LAB_SIGN_IDENTITY:--}"

rm -rf "$APP"
mkdir -p "$OUT" "$APP/Contents/MacOS"

xcrun swiftc -swift-version 5 -O -target "$TARGET" "$SRC/LabHost.swift" -o "$APP/Contents/MacOS/SnoopyWallpaperLab"
# The saver's resources: localization tables, asset index, images.
SAVER_RESOURCES="${SNOOPY_LAB_SAVER_RESOURCES:-/tmp/snoopy-dd/Build/Products/Release/Snoopy.saver/Contents/Resources}"
[ -d "$SAVER_RESOURCES" ] || { echo "Build the saver first: $SAVER_RESOURCES is missing" >&2; exit 2; }
SNOOPY_WALLPAPER_ARCHS=arm64 SNOOPY_WALLPAPER_SIGN_IDENTITY="$SIGN_IDENTITY" \
  "$ROOT/scripts/build_wallpaper_extension.sh" "$EXT" "$SAVER_RESOURCES"
cp "$SRC/LabHost-Info.plist" "$APP/Contents/Info.plist"

/usr/bin/codesign --force --sign "$SIGN_IDENTITY" --options runtime "$APP"
/usr/bin/codesign --verify --deep --strict "$APP"

/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP"
pluginkit -a "$EXT" 2>/dev/null || true
echo "$APP"
