#!/bin/bash
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
PRODUCT="${1:-$ROOT/.build-xcode/Build/Products/Release/Snoopy.saver}"
OUTPUT="${2:-}"
if [ "$#" -gt 2 ]; then
  echo 'PKG 仅包含程序，不支持 --include-assets 或其他素材参数。' >&2
  echo '用法：package_pkg.sh [Snoopy.saver] [output.pkg]' >&2
  exit 2
fi
[ -x "$PRODUCT/Contents/Helpers/SnoopyCompanion.app/Contents/MacOS/SnoopyCompanion" ] \
  || { echo "未找到已构建的 Snoopy.saver：$PRODUCT" >&2; exit 3; }
python3 - "$PRODUCT" <<'PY'
from pathlib import Path
import os, sys
for directory, subdirectories, files in os.walk(sys.argv[1], followlinks=False):
    for name in subdirectories + files:
        if name in {'SnoopyAssets', 'DerivedMedia', 'AssetPack'} or name.endswith('.icasset'):
            raise SystemExit('PKG 仅包含程序；构建产物中仍有素材：' + str(Path(directory) / name))
PY
/usr/bin/codesign --verify --deep --strict "$PRODUCT"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PRODUCT/Contents/Info.plist")"
OUTPUT="${OUTPUT:-$ROOT/.release-archive/Snoopy-$VERSION-update.pkg}"
mkdir -p "$ROOT/.release-archive" "$(dirname "$OUTPUT")"
STAGING="$(mktemp -d "$ROOT/.release-archive/pkg.XXXXXX")"
OUTPUT_TEMP=""
cleanup() {
  /bin/rm -rf "$STAGING"
  if [ -n "$OUTPUT_TEMP" ]; then /bin/rm -f "$OUTPUT_TEMP"; fi
}
trap cleanup EXIT
IDENTIFIER=com.dingdangnao.snoopy.installer
PAYLOAD_RELATIVE="Library/Application Support/Snoopy/Installer Payloads/$(/usr/bin/uuidgen)"
PAYLOAD="$STAGING/root/$PAYLOAD_RELATIVE"
mkdir -p "$PAYLOAD" "$STAGING/scripts" "$STAGING/packages"
/usr/bin/ditto "$PRODUCT" "$PAYLOAD/Snoopy.saver"
cp "$ROOT/scripts/pkg/common.sh" "$ROOT/scripts/pkg/preinstall" "$ROOT/scripts/pkg/postinstall" "$STAGING/scripts/"
cp "$ROOT/scripts/install_saver.sh" "$STAGING/scripts/install_saver.sh"
chmod +x "$STAGING/scripts/preinstall" "$STAGING/scripts/postinstall" "$STAGING/scripts/install_saver.sh"
python3 - "$STAGING" "$PAYLOAD_RELATIVE" "$IDENTIFIER" "$VERSION" <<'PY'
from pathlib import Path
import os, plistlib, shlex, sys, xml.etree.ElementTree as ET
stage, relative, identifier, version = sys.argv[1:]
stage = Path(stage)
size = sum(item.stat().st_size for item in (stage / 'root').rglob('*') if item.is_file())
# Installer has already extracted the payload into its sandbox before running
# preinstall. Check the additional program copy; legacy asset migration is
# performed by the transaction, leaving the original pack intact on failure.
required_kb = (size + 1023) // 1024 + 262144
(stage / 'scripts/config.sh').write_text(
    'SNOOPY_PKG_PAYLOAD=' + shlex.quote(relative) + '\n'
    + 'SNOOPY_PKG_REQUIRED_KB=' + str(required_kb) + '\n'
    + 'SNOOPY_PKG_VERSION=' + shlex.quote(version) + '\n')
# No bundle relocation: these bundles are temporary transaction input, and must
# never be relocated over a currently installed app by native payload handling.
(stage / 'components.plist').write_bytes(plistlib.dumps([]))
distribution = ET.Element('installer-gui-script', minSpecVersion='2')
ET.SubElement(distribution, 'title').text = 'Snoopy'
ET.SubElement(distribution, 'options', customize='never', **{'require-scripts': 'false', 'hostArchitectures': 'arm64,x86_64'})
ET.SubElement(distribution, 'domains', enable_anywhere='false', enable_currentUserHome='true', enable_localSystem='false')
check = ET.SubElement(distribution, 'volume-check', script='true')
versions = ET.SubElement(check, 'allowed-os-versions')
ET.SubElement(versions, 'os-version', min='14.0')
# The app is installed as Snoopy.app. Names are not case-sensitive on a usual
# volume, so another app named snoopy.app occupies it too; install_saver.sh
# would then refuse it in postinstall, which Installer reports only as a
# general failure. Tell the user what is in the way before anything installs.
ET.SubElement(distribution, 'installation-check', script='snoopyAppNameIsFree()')
ET.SubElement(distribution, 'script').text = '''
function snoopyAppNameIsFree() {
    var paths = ['/Applications/Snoopy.app'];
    if (system.env && system.env.HOME) { paths.push(system.env.HOME + '/Applications/Snoopy.app'); }
    for (var i = 0; i != paths.length; i++) {
        if (!system.files.fileExistsAtPath(paths[i])) { continue; }
        var info = system.files.plistAtPath(paths[i] + '/Contents/Info.plist');
        if (info && info.CFBundleIdentifier == 'com.dingdangnao.snoopy.companion') { continue; }
        my.result.type = 'Fatal';
        my.result.title = system.localizedString('CONFLICT_TITLE');
        my.result.message = system.localizedString('CONFLICT_MESSAGE').replace('%@', paths[i]);
        return false;
    }
    return true;
}
'''
outline = ET.SubElement(distribution, 'choices-outline')
ET.SubElement(outline, 'line', choice='snoopy')
choice = ET.SubElement(distribution, 'choice', id='snoopy', visible='false', title='Snoopy')
ET.SubElement(choice, 'pkg-ref', id=identifier)
ET.SubElement(distribution, 'pkg-ref', id=identifier, version=version, onConclusion='None').text = 'SnoopyInstaller.pkg'
ET.ElementTree(distribution).write(stage / 'Distribution', encoding='utf-8', xml_declaration=True)
PY
/usr/bin/pkgbuild --root "$STAGING/root" --component-plist "$STAGING/components.plist" \
  --identifier "$IDENTIFIER" --version "$VERSION" --install-location / \
  --ownership recommended --scripts "$STAGING/scripts" --min-os-version 14.0 --large-payload \
  "$STAGING/packages/SnoopyInstaller.pkg"
OUTPUT_TEMP="$(mktemp "$(dirname "$OUTPUT")/.Snoopy-package.XXXXXX")"
SIGN_ARGS=()
if [ -n "${SNOOPY_INSTALLER_SIGN_IDENTITY:-}" ]; then
  SIGN_ARGS+=(--sign "$SNOOPY_INSTALLER_SIGN_IDENTITY" --timestamp)
fi
/usr/bin/productbuild --distribution "$STAGING/Distribution" --package-path "$STAGING/packages" \
  --resources "$ROOT/scripts/pkg/Resources" ${SIGN_ARGS[@]+"${SIGN_ARGS[@]}"} "$OUTPUT_TEMP"
# Read back only metadata; stream-check the large payload without copying it.
python3 "$ROOT/scripts/pkg/verify_archive.py" "$OUTPUT_TEMP"
mkdir -p "$STAGING/verification"
/usr/bin/xar -xf "$OUTPUT_TEMP" -C "$STAGING/verification" \
  Distribution SnoopyInstaller.pkg/PackageInfo SnoopyInstaller.pkg/Bom SnoopyInstaller.pkg/Scripts
[ -f "$STAGING/verification/Distribution" ]
[ -f "$STAGING/verification/SnoopyInstaller.pkg/PackageInfo" ]
/bin/mv -f "$OUTPUT_TEMP" "$OUTPUT"
printf '原生安装包：%s\n' "$OUTPUT"
