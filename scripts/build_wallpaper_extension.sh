#!/bin/bash
# Builds the com.apple.wallpaper extension (macOS 26 and later):
#   build_wallpaper_extension.sh /path/SnoopyWallpaper.appex /path/to/saver/Resources
# It takes the saver's resources (localization tables, asset index, images)
# and the version of App/Info.plist. SNOOPY_WALLPAPER_SIGN_IDENTITY signs it
# (ad hoc by default); a real identity adds a secure timestamp.
set -euo pipefail

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
SRC="$ROOT/WallpaperExtension"
DEST="${1:?usage: build_wallpaper_extension.sh /path/SnoopyWallpaper.appex /path/to/saver/Resources}"
RESOURCES="${2:?usage: build_wallpaper_extension.sh /path/SnoopyWallpaper.appex /path/to/saver/Resources}"
[ -f "$RESOURCES/asset-index.json" ] || { echo "missing saver resources: $RESOURCES" >&2; exit 2; }
WORK="$ROOT/.build-wallpaper-extension"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
ARCHS="${SNOOPY_WALLPAPER_ARCHS:-arm64 x86_64}"
SOURCES=("$SRC/SnoopyWallpaperExtension.swift" "$SRC/WallpaperSettingsModels.swift"
         "$ROOT"/Sources/SnoopyTVCore/*.swift "$ROOT"/ScreenSaver/*.swift)
mkdir -p "$WORK"

BINARIES=()
for ARCH in $ARCHS; do
  TARGET="$ARCH-apple-macos26.0"
  BINARY="$WORK/SnoopyWallpaper-$ARCH"
  STAMP="$WORK/$ARCH.inputs"
  # Xcode runs this on every build; unchanged inputs keep the last binary.
  DIGEST="$( { shasum -a 256 "${SOURCES[@]}" "$SRC/WallpaperPrivate.h" "$SRC/WallpaperPrivate.m" "$0"
               printf '%s\n' "$SDK"; } | shasum -a 256 | cut -d ' ' -f 1)"
  if [ ! -f "$BINARY" ] || [ ! -f "$STAMP" ] || [ "$(cat "$STAMP")" != "$DIGEST" ]; then
    xcrun clang -c -fobjc-arc -target "$TARGET" -isysroot "$SDK" "$SRC/WallpaperPrivate.m" -o "$WORK/WallpaperPrivate-$ARCH.o"
    xcrun swiftc -swift-version 5 -O -parse-as-library -target "$TARGET" -sdk "$SDK" \
      -module-cache-path "$WORK/ModuleCache-$ARCH" \
      -import-objc-header "$SRC/WallpaperPrivate.h" \
      "${SOURCES[@]}" "$WORK/WallpaperPrivate-$ARCH.o" \
      -framework ExtensionFoundation -framework AppKit -framework ScreenSaver -framework AVFoundation \
      -framework QuartzCore -framework IOKit -framework IOSurface -framework CoreVideo -framework ImageIO \
      -Xlinker -e -Xlinker _NSExtensionMain \
      -o "$BINARY"
    printf '%s\n' "$DIGEST" > "$STAMP"
  fi
  BINARIES+=("$BINARY")
done

rm -rf "$DEST"
mkdir -p "$DEST/Contents/MacOS" "$DEST/Contents/Resources"
if [ "${#BINARIES[@]}" -eq 1 ]; then
  cp "${BINARIES[0]}" "$DEST/Contents/MacOS/SnoopyWallpaper"
else
  xcrun lipo -create "${BINARIES[@]}" -output "$DEST/Contents/MacOS/SnoopyWallpaper"
fi
cp "$SRC/Info.plist" "$DEST/Contents/Info.plist"
for KEY in CFBundleShortVersionString CFBundleVersion; do
  VALUE="$(/usr/libexec/PlistBuddy -c "Print :$KEY" "$ROOT/App/Info.plist")"
  /usr/libexec/PlistBuddy -c "Set :$KEY $VALUE" "$DEST/Contents/Info.plist"
done
/usr/bin/ditto "$RESOURCES" "$DEST/Contents/Resources"

IDENTITY="${SNOOPY_WALLPAPER_SIGN_IDENTITY:--}"
if [ -z "$IDENTITY" ] || [ "$IDENTITY" = - ]; then
  /usr/bin/codesign --force --sign - --options runtime --entitlements "$SRC/SnoopyWallpaper.entitlements" "$DEST"
else
  /usr/bin/codesign --force --sign "$IDENTITY" --options runtime --timestamp \
    --entitlements "$SRC/SnoopyWallpaper.entitlements" "$DEST"
fi
/usr/bin/codesign --verify --strict "$DEST"
