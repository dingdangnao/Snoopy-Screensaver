#!/bin/bash
set -euo pipefail

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
PROJECT="$ROOT/SnoopyTVScreenSaver.xcodeproj"
DERIVED="$ROOT/.build-xcode"
SUPPORT="$HOME/Library/Application Support/SNOOPY/AssetPack"
SIGN_IDENTITY="${SNOOPY_CODE_SIGN_IDENTITY:--}"
UPDATE_ASSETS=0
case "${1:-}" in
  '') ;;
  --update-assets) UPDATE_ASSETS=1 ;;
  *) echo '用法：build_and_install.sh [--update-assets]' >&2; exit 2 ;;
esac
[ "$#" -le 1 ] || exit 2

if ! xcodebuild -version >/dev/null 2>&1; then
  if [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  else
    echo '需要完整 Xcode；当前 xcode-select 不是 Xcode。' >&2
    exit 2
  fi
fi

# Proxy generation belongs to an asset installation, not a program update.
# The companion subsequently validates the full installed inventory; a broken
# pack is repaired from the supplied source without touching a valid pack.
if { [ "$UPDATE_ASSETS" -eq 1 ] || [ ! -f "$SUPPORT/asset-index.json" ]; } \
   && [ -d "$ROOT/Resources/SnoopyAssets" ] \
   && [ "${SNOOPY_SKIP_PROXY_BUILD:-0}" != 1 ]; then
  xcrun swift build --package-path "$ROOT" -c release --product SnoopySequenceProxyBuilder
  "$ROOT/.build/release/SnoopySequenceProxyBuilder" \
    --index "$ROOT/Resources/asset-index.json" \
    --output "$ROOT/.derived-media"
fi

SIGN_ARGS=("CODE_SIGN_IDENTITY=$SIGN_IDENTITY" CODE_SIGN_STYLE=Manual)
if [ "$SIGN_IDENTITY" = - ]; then SIGN_ARGS+=(DEVELOPMENT_TEAM=); fi
xcodebuild \
  -project "$PROJECT" \
  -scheme SnoopyTVScreenSaver \
  -configuration Release \
  -derivedDataPath "$DERIVED" \
  -destination 'generic/platform=macOS' \
  ARCHS='arm64 arm64e x86_64' \
  ONLY_ACTIVE_ARCH=NO \
  "${SIGN_ARGS[@]}" \
  build

PRODUCT="$DERIVED/Build/Products/Release/SNOOPY.saver"
[ -d "$PRODUCT" ] || { echo "未找到构建产物：$PRODUCT" >&2; exit 3; }
ARGS=("$PRODUCT")
if [ -d "$ROOT/Resources/SnoopyAssets" ]; then
  ARGS+=(--assets-source "$ROOT/Resources")
  if [ -f "$ROOT/.derived-media/derived-media-index.json" ]; then
    ARGS+=(--derived-source "$ROOT/.derived-media")
  fi
fi
if [ "$UPDATE_ASSETS" -eq 1 ]; then ARGS+=(--update-assets); fi
exec "$ROOT/scripts/install_saver.sh" "${ARGS[@]}"
