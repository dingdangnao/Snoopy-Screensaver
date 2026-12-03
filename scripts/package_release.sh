#!/bin/bash
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
PRODUCT="${1:-$ROOT/.build-xcode/Build/Products/Release/SNOOPY.saver}"
OUTPUT="${2:-}"
ASSET_SOURCE=""
if [ "$#" -gt 2 ]; then
  if [ "$#" -ne 4 ] || [ "$3" != --include-assets ]; then
    echo '用法：package_release.sh [SNOOPY.saver] [output.zip] [--include-assets /path/AssetPack]' >&2
    exit 2
  fi
  ASSET_SOURCE="$4"
  [ -f "$ASSET_SOURCE/asset-index.json" ]
  [ -d "$ASSET_SOURCE/SnoopyAssets" ]
  [ ! -L "$ASSET_SOURCE/SnoopyAssets" ]
fi
[ -x "$PRODUCT/Contents/Helpers/SnoopyCompanion.app/Contents/MacOS/SnoopyCompanion" ] \
  || { echo "未找到已构建的 SNOOPY.saver：$PRODUCT" >&2; exit 3; }
[ ! -e "$PRODUCT/Contents/Resources/SnoopyAssets" ]
[ ! -e "$PRODUCT/Contents/Resources/DerivedMedia" ]
codesign --verify --deep --strict "$PRODUCT"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PRODUCT/Contents/Info.plist")"
OUTPUT="${OUTPUT:-$ROOT/.release-archive/SNOOPY-$VERSION-program.zip}"
mkdir -p "$(dirname "$OUTPUT")" "$ROOT/.release-archive"
STAGING="$(mktemp -d "$ROOT/.release-archive/package.XXXXXX")"
ARCHIVE_TEMP=""
cleanup() {
  rm -rf "$STAGING"
  if [ -n "$ARCHIVE_TEMP" ]; then rm -f "$ARCHIVE_TEMP"; fi
}
trap cleanup EXIT
PACKAGE="$STAGING/SNOOPY"
mkdir -p "$PACKAGE"
copy_asset_tree() {
  local source="$1" target="$2" source_kb available_kb
  # An APFS clone shares source blocks, avoiding another multi-GB allocation
  # while the complete archive is written. Other volumes use a checked copy.
  if /bin/cp -cR "$source" "$target" 2>/dev/null; then return; fi
  rm -rf "$target"
  source_kb="$(du -sk "$source" | awk '{print $1}')"
  available_kb="$(df -Pk "$STAGING" | awk 'NR == 2 {print $4}')"
  if [ "$available_kb" -lt "$((source_kb * 2 + 524288))" ]; then
    echo '磁盘空间不足，无法暂存素材并生成完整安装包。' >&2
    exit 3
  fi
  ditto "$source" "$target"
}
ditto "$PRODUCT" "$PACKAGE/SNOOPY.saver"
cp "$ROOT/scripts/install_saver.sh" "$PACKAGE/install_saver.sh"
if [ -n "$ASSET_SOURCE" ]; then
  mkdir -p "$PACKAGE/AssetPack"
  # Copy only the media inventory. Never include Runtime, backups, preferences
  # or provider credentials from the enclosing Application Support directory.
  cp "$ASSET_SOURCE/asset-index.json" "$PACKAGE/AssetPack/asset-index.json"
  copy_asset_tree "$ASSET_SOURCE/SnoopyAssets" "$PACKAGE/AssetPack/SnoopyAssets"
  if [ -f "$ASSET_SOURCE/DerivedMedia/derived-media-index.json" ]; then
    [ ! -L "$ASSET_SOURCE/DerivedMedia" ]
    copy_asset_tree "$ASSET_SOURCE/DerivedMedia" "$PACKAGE/AssetPack/DerivedMedia"
  fi
fi
cat > "$PACKAGE/Install SNOOPY.command" <<'INSTALL'
#!/bin/bash
set -euo pipefail
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ARGS=("$HERE/SNOOPY.saver")
if [ -f "$HERE/AssetPack/asset-index.json" ]; then
  ARGS+=(--assets-source "$HERE/AssetPack")
  if [ -f "$HERE/AssetPack/DerivedMedia/derived-media-index.json" ]; then
    ARGS+=(--derived-source "$HERE/AssetPack/DerivedMedia")
  fi
fi
exec /bin/bash "$HERE/install_saver.sh" "${ARGS[@]}"
INSTALL
chmod +x "$PACKAGE/Install SNOOPY.command" "$PACKAGE/install_saver.sh"
ARCHIVE_TEMP="$(mktemp "$(dirname "$OUTPUT")/.SNOOPY-package.XXXXXX")"
python3 "$ROOT/scripts/create_release_zip.py" "$PACKAGE" "$ARCHIVE_TEMP"
mv -f "$ARCHIVE_TEMP" "$OUTPUT"
if [ -n "$ASSET_SOURCE" ]; then
  printf '完整安装包：%s\n' "$OUTPUT"
else
  printf '程序更新包：%s\n' "$OUTPUT"
fi
