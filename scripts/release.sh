#!/bin/bash
set -euo pipefail

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
: "${SNOOPY_CODE_SIGN_IDENTITY:?需要 Developer ID Application 签名身份}"
: "${SNOOPY_INSTALLER_SIGN_IDENTITY:?需要 Developer ID Installer 签名身份}"
: "${SNOOPY_NOTARY_PROFILE:?需要 notarytool store-credentials 保存的凭据名称}"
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
  build
PRODUCT="$DERIVED/Build/Products/Release/SNOOPY.saver"
/usr/bin/codesign --verify --deep --strict "$PRODUCT"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PRODUCT/Contents/Info.plist")"
PKG="${1:-$ROOT/.release-archive/SNOOPY-$VERSION.pkg}"
"$ROOT/scripts/package_pkg.sh" "$PRODUCT" "$PKG"
if ! xcrun notarytool submit "$PKG" --keychain-profile "$SNOOPY_NOTARY_PROFILE" --wait \
    | tee /dev/stderr | grep 'status: Accepted' >/dev/null; then
  echo '公证未通过；用 xcrun notarytool log <id> 查看原因。' >&2
  exit 4
fi
xcrun stapler staple "$PKG"
/usr/sbin/spctl --assess --type install -vv "$PKG"
printf '已签名并公证：%s\n' "$PKG"
