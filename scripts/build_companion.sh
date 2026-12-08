#!/bin/bash
set -euo pipefail

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
DEST="${1:?usage: build_companion.sh /path/SnoopyCompanion.app}"
WORK="$ROOT/.build-companion"
mkdir -p "$WORK" "$DEST/Contents/MacOS" "$DEST/Contents/Resources"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
SWIFTC_VERSION="$(xcrun swiftc --version | head -n 1)"
SOURCES=("$ROOT"/Sources/SnoopyTVCore/*.swift "$ROOT"/App/*.swift "$ROOT/ScreenSaver/CompanionBridge.swift")
DIGEST="$( { shasum -a 256 "${SOURCES[@]}" "$ROOT/App/Info.plist" "$0"; printf '%s\n%s\n' "$SDK" "$SWIFTC_VERSION"; } | shasum -a 256 | cut -d ' ' -f 1)"
# Older macOS kernels refuse to launch a third-party arm64e executable;
# the saver carries a matching arm64 slice for this process to load.
read -ra TARGET_ARCHS <<< "${SNOOPY_COMPANION_ARCHS:-arm64 x86_64}"
[ "${#TARGET_ARCHS[@]}" -gt 0 ] || { echo 'SNOOPY_COMPANION_ARCHS must not be empty' >&2; exit 2; }
BINARIES=()
for TARGET_ARCH in "${TARGET_ARCHS[@]}"; do
  BINARY="$WORK/SnoopyCompanion-$TARGET_ARCH"
  STAMP="$WORK/$TARGET_ARCH.inputs"
  if [ ! -f "$BINARY" ] || [ ! -f "$STAMP" ] || [ "$(cat "$STAMP")" != "$DIGEST" ]; then
    xcrun swiftc -O -swift-version 5 -module-name SnoopyCompanion \
      -target "$TARGET_ARCH-apple-macos14.0" -sdk "$SDK" \
      -module-cache-path "$WORK/ModuleCache-$TARGET_ARCH" \
      -framework AppKit -framework AVFoundation -framework ScreenSaver \
      -framework CoreLocation -framework Network -framework Security -framework ServiceManagement -framework IOKit \
      "${SOURCES[@]}" -o "$BINARY"
    printf '%s\n' "$DIGEST" > "$STAMP"
  fi
  BINARIES+=("$BINARY")
done
rm -rf "$DEST"
mkdir -p "$DEST/Contents/MacOS" "$DEST/Contents/Resources"
if [ "${#BINARIES[@]}" -eq 1 ]; then
  cp "${BINARIES[0]}" "$DEST/Contents/MacOS/SnoopyCompanion"
else
  xcrun lipo -create "${BINARIES[@]}" -output "$DEST/Contents/MacOS/SnoopyCompanion"
fi
cp "$ROOT/App/Info.plist" "$DEST/Contents/Info.plist"
cp "$ROOT/App/Resources/SnoopyIcon.icns" "$DEST/Contents/Resources/SnoopyIcon.icns"
# The tables are not compiled into the binary: copy them on every run, and
# remove the ones a previous build left behind.
rm -rf "$DEST/Contents/Resources/"*.lproj
for LPROJ in "$ROOT"/Resources/*.lproj; do
  [ -f "$LPROJ/Localizable.strings" ] || { echo "missing $LPROJ/Localizable.strings" >&2; exit 1; }
  mkdir -p "$DEST/Contents/Resources/$(basename "$LPROJ")"
  cp "$LPROJ"/*.strings "$DEST/Contents/Resources/$(basename "$LPROJ")/"
done
IDENTITY="${SNOOPY_COMPANION_SIGN_IDENTITY:-${EXPANDED_CODE_SIGN_IDENTITY:--}}"
if [ -z "$IDENTITY" ]; then IDENTITY=-; fi
# The system wallpaper (macOS 26 and later) is an extension inside the app,
# signed before the app seals it. It takes the saver's resources: in Xcode
# those of the saver being built, elsewhere SNOOPY_SAVER_RESOURCES.
SAVER_RESOURCES="${SNOOPY_SAVER_RESOURCES:-}"
if [ -z "$SAVER_RESOURCES" ] && [ -n "${TARGET_BUILD_DIR:-}" ] && [ -n "${UNLOCALIZED_RESOURCES_FOLDER_PATH:-}" ]; then
  SAVER_RESOURCES="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
fi
SDK_MAJOR="$(xcrun --sdk macosx --show-sdk-version | cut -d . -f 1)"
rm -rf "$DEST/Contents/Extensions"
if [ "$SDK_MAJOR" -ge 26 ] && [ "${SNOOPY_SKIP_WALLPAPER_EXTENSION:-0}" != 1 ]; then
  [ -n "$SAVER_RESOURCES" ] || { echo 'set SNOOPY_SAVER_RESOURCES to the saver resources' >&2; exit 2; }
  mkdir -p "$DEST/Contents/Extensions"
  SNOOPY_WALLPAPER_SIGN_IDENTITY="$IDENTITY" \
    "$ROOT/scripts/build_wallpaper_extension.sh" "$DEST/Contents/Extensions/SnoopyWallpaper.appex" "$SAVER_RESOURCES"
else
  echo 'warning: macOS 26 SDK missing; Snoopy.app is built without the system wallpaper' >&2
fi
if [ "$IDENTITY" = - ]; then
  codesign --force --sign - "$DEST"
else
  codesign --force --options runtime --timestamp \
    --entitlements "$ROOT/App/SnoopyCompanion.entitlements" --sign "$IDENTITY" "$DEST"
fi
codesign --verify --strict "$DEST"
