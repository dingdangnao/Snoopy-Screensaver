#!/bin/bash
set -euo pipefail

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
[ "$#" -le 1 ] || { echo '用法：release.sh [OUTPUT.pkg]' >&2; exit 2; }
if [ ! -d "$(xcode-select -p 2>/dev/null || true)/Platforms/MacOSX.platform" ]; then
  echo 'release.sh 需要完整的 Xcode 开发者目录。' >&2
  exit 2
fi
: "${SNOOPY_CODE_SIGN_IDENTITY:?需要 Developer ID Application 签名身份}"
: "${SNOOPY_INSTALLER_SIGN_IDENTITY:?需要 Developer ID Installer 签名身份}"
: "${SNOOPY_NOTARY_PROFILE:?需要 notarytool store-credentials 保存的凭据名称}"
# The team comes from the identity's name, "Developer ID Application: Name (TEAMID)".
TEAM="${SNOOPY_DEVELOPMENT_TEAM:-$(/usr/bin/sed -n 's/.*(\([A-Z0-9]\{10\}\))$/\1/p' <<<"$SNOOPY_CODE_SIGN_IDENTITY")}"
: "${TEAM:?签名身份中没有团队 ID，请设置 SNOOPY_DEVELOPMENT_TEAM}"
DERIVED="$ROOT/.build-xcode"
xcodebuild \
  -project "$ROOT/SnoopyTVScreenSaver.xcodeproj" \
  -scheme SnoopyTVScreenSaver \
  -configuration Release \
  -derivedDataPath "$DERIVED" \
  -destination 'generic/platform=macOS' \
  ARCHS='arm64 arm64e x86_64' \
  ONLY_ACTIVE_ARCH=NO \
  "CODE_SIGN_IDENTITY=$SNOOPY_CODE_SIGN_IDENTITY" \
  CODE_SIGN_STYLE=Manual \
  "DEVELOPMENT_TEAM=$TEAM" \
  build
PRODUCT="$DERIVED/Build/Products/Release/Snoopy.saver"
if [ "${SNOOPY_SKIP_WALLPAPER_EXTENSION:-0}" != 1 ] && [ ! -d "$PRODUCT/Contents/Helpers/SnoopyCompanion.app/Contents/Extensions/SnoopyWallpaper.appex" ]; then
  echo '发布产物缺少 SnoopyWallpaper.appex（需要 macOS 26 及以上 SDK）。' >&2
  exit 3
fi
if [ "${SNOOPY_SKIP_WALLPAPER_EXTENSION:-0}" != 1 ] && [ ! -s "$PRODUCT/Contents/Helpers/SnoopyCompanion.app/Contents/Extensions/SnoopyWallpaper.appex/Contents/Resources/LoginWallpaper.png" ]; then
  echo '发布产物的壁纸扩展缺少登录页图片 LoginWallpaper.png。' >&2
  exit 3
fi
/usr/bin/codesign --verify --deep --strict "$PRODUCT"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PRODUCT/Contents/Info.plist")"
PKG="${1:-$ROOT/.release-archive/Snoopy-$VERSION.pkg}"
"$ROOT/scripts/package_pkg.sh" "$PRODUCT" "$PKG"
if ! xcrun notarytool submit "$PKG" --keychain-profile "$SNOOPY_NOTARY_PROFILE" --wait \
    | tee /dev/stderr | grep 'status: Accepted' >/dev/null; then
  echo '公证未通过；用 xcrun notarytool log <id> 查看原因。' >&2
  exit 4
fi
xcrun stapler staple "$PKG"
/usr/sbin/spctl --assess --type install -vv "$PKG"
printf '已签名并公证：%s\n' "$PKG"
