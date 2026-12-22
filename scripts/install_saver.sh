#!/bin/bash
set -euo pipefail

usage() {
  echo '用法：install_saver.sh /path/Snoopy.saver [--assets-source /path/Resources] [--derived-source /path/DerivedMedia] [--update-assets]' >&2
  exit 2
}
[ "$#" -ge 1 ] || usage
INSTALL_ARGUMENTS=("$@")
PRODUCT="$1"
shift
[ -d "$PRODUCT/Contents" ] || usage
PRODUCT="$(cd "$PRODUCT" && pwd -P)"
if [ -e "$PRODUCT/Contents/Resources/SnoopyAssets" ] || [ -e "$PRODUCT/Contents/Resources/DerivedMedia" ]; then
  echo '构建产物仍包含旧素材，请清理构建目录后重新构建。' >&2
  exit 3
fi
PREPARE_ARGS=(--prepare-assets --allow-missing-assets)
while [ "$#" -gt 0 ]; do
  case "$1" in
    --update-assets) PREPARE_ARGS+=("$1"); shift ;;
    --assets-source|--derived-source)
      [ "$#" -ge 2 ] || usage
      PREPARE_ARGS+=("$1" "$2"); shift 2 ;;
    *) usage ;;
  esac
done

# Keep a single lock across asset preparation, backup, replacement and launch.
# lockf -k retains the inode so concurrent callers cannot lock different files
# after unlink/recreate. The OS releases its lock even if installation crashes.
SUPPORT="$HOME/Library/Application Support/Snoopy"
INSTALL_LOCK="$SUPPORT/program-install.lock"
if [ "${SNOOPY_INSTALL_LOCK_PATH:-}" != "$INSTALL_LOCK" ]; then
  mkdir -p "$SUPPORT"
  if /usr/bin/lockf -k -s -t 0 "$INSTALL_LOCK" \
      /usr/bin/env "SNOOPY_INSTALL_LOCK_PATH=$INSTALL_LOCK" \
      /bin/bash "$0" "${INSTALL_ARGUMENTS[@]}"; then
    exit 0
  else
    result=$?
    if [ "$result" -eq 75 ]; then echo '另一安装程序正在运行，请等待完成。' >&2; fi
    exit "$result"
  fi
fi

COMPANION="$PRODUCT/Contents/Helpers/SnoopyCompanion.app"
EXECUTABLE="$COMPANION/Contents/MacOS/SnoopyCompanion"
[ -x "$EXECUTABLE" ] || { echo '主程序缺少 SnoopyCompanion' >&2; exit 3; }
/usr/bin/codesign --verify --deep --strict "$COMPANION"

# Before replacing programs, migrate an exact Snoopy.saver / SNOOPY.saver
# larger than 7,000,000,000 logical bytes from the user's or /Library's
# Screen Savers directory. A valid external pack remains untouched.
# Without a pack, a program-only installation opens the asset setup screen.
# Explicit asset imports and migration errors must still succeed before update.
"$EXECUTABLE" "${PREPARE_ARGS[@]}"

DEST="$HOME/Library/Screen Savers"
# The app goes to the Applications folder when this user may write there (an
# administrator), otherwise to the one in the home folder.
SYSTEM_APPLICATIONS="${SNOOPY_SYSTEM_APPLICATIONS:-/Applications}"
APPS_IN_HOME="$HOME/Applications"
if [ -d "$SYSTEM_APPLICATIONS" ] && [ -w "$SYSTEM_APPLICATIONS" ]; then
  APP_DEST="$SYSTEM_APPLICATIONS"
else
  APP_DEST="$APPS_IN_HOME"
fi
APP_TARGET="$APP_DEST/Snoopy.app"
STAMP="$(date +%Y%m%d-%H%M%S)-$$"
BACKUP="$SUPPORT/Backups/Savers-$STAMP"
# Earlier versions installed SNOOPY.app. A case-insensitive volume resolves it
# as the target; a case-sensitive one keeps it as a separate entry.
APP_PREVIOUS="$APP_TARGET"
if [ ! -e "$APP_TARGET" ] && [ -d "$APP_DEST/SNOOPY.app" ]; then APP_PREVIOUS="$APP_DEST/SNOOPY.app"; fi
if [ -e "$APP_PREVIOUS" ]; then
  APP_IDENTIFIER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_PREVIOUS/Contents/Info.plist" 2>/dev/null || true)"
  if [ "$APP_IDENTIFIER" != com.dingdangnao.snoopy.companion ]; then
    echo '应用程序目录中已存在另一个 Snoopy.app，未替换。' >&2
    exit 4
  fi
fi
# Installing into the Applications folder, an earlier copy in the home folder
# is moved to the backup with the other old programs. Anything else there of
# that name is left alone.
APP_ELSEWHERE=""
if [ "$APP_DEST" != "$APPS_IN_HOME" ] && [ -d "$APPS_IN_HOME" ]; then
  REAL_APP_DEST="$(cd "$APP_DEST" && pwd -P)"
  REAL_APPS_IN_HOME="$(cd "$APPS_IN_HOME" && pwd -P)"
  if [ "$REAL_APP_DEST" != "$REAL_APPS_IN_HOME" ]; then
    for candidate in "$APPS_IN_HOME/Snoopy.app" "$APPS_IN_HOME/SNOOPY.app"; do
      [ -d "$candidate" ] || continue
      if [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$candidate/Contents/Info.plist" 2>/dev/null || true)" = com.dingdangnao.snoopy.companion ]; then
        APP_ELSEWHERE="$candidate"
        break
      fi
    done
  fi
fi
mkdir -p "$DEST" "$APP_DEST" "$BACKUP"
STAGING="$(mktemp -d "$DEST/.Snoopy-install.XXXXXX")"
STAGED="$STAGING/Snoopy.saver"
APP_STAGING=""
MOVED_FROM=()
MOVED_TO=()
NEW_PATHS=()
COMMITTED=0
COMPANION_WAS_RUNNING=0
OLD_COMPANION="$DEST/Snoopy.saver/Contents/Helpers/SnoopyCompanion.app"
if [ -n "$APP_ELSEWHERE" ]; then OLD_COMPANION="$APP_ELSEWHERE"; fi
if [ -d "$APP_PREVIOUS" ]; then OLD_COMPANION="$APP_PREVIOUS"; fi
REGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
# The login item belongs to the installed app's bundle and follows it when it
# moves: left alone, it would start the backup of the old version at login.
# The old app gives it up before it moves and the new app takes it over.
LOGIN_APP=""
if [ -d "$APP_PREVIOUS" ]; then LOGIN_APP="$APP_PREVIOUS"; elif [ -n "$APP_ELSEWHERE" ]; then LOGIN_APP="$APP_ELSEWHERE"; fi
LOGIN_ENABLED=0
LOGIN_RELEASED=0
LOGIN_TAKEN=0
if [ -n "$LOGIN_APP" ] && [ -x "$LOGIN_APP/Contents/MacOS/SnoopyCompanion" ] \
    && "$LOGIN_APP/Contents/MacOS/SnoopyCompanion" --login-item-status 2>/dev/null | grep -Eq '"status":"(enabled|requiresApproval)"'; then
  LOGIN_ENABLED=1
fi
cleanup() {
  result=$?
  if [ "$COMMITTED" -eq 0 ]; then
    if [ "$LOGIN_TAKEN" -eq 1 ]; then
      "$APP_TARGET/Contents/MacOS/SnoopyCompanion" --set-login-item disabled >/dev/null 2>&1 || true
    fi
    for installed in ${NEW_PATHS[@]+"${NEW_PATHS[@]}"}; do
      "$REGISTER" -u "$installed" 2>/dev/null || true
      rm -rf "$installed"
    done
    for ((i=${#MOVED_FROM[@]}-1; i>=0; i--)); do
      if [ -d "${MOVED_TO[$i]}" ] && [ ! -e "${MOVED_FROM[$i]}" ]; then
        mv "${MOVED_TO[$i]}" "${MOVED_FROM[$i]}" || true
      fi
      if [ -d "${MOVED_FROM[$i]}" ]; then
        "$REGISTER" -f "${MOVED_FROM[$i]}" 2>/dev/null || true
      fi
    done
    if [ "$LOGIN_RELEASED" -eq 1 ] && [ -x "$LOGIN_APP/Contents/MacOS/SnoopyCompanion" ]; then
      "$LOGIN_APP/Contents/MacOS/SnoopyCompanion" --set-login-item enabled >/dev/null 2>&1 || true
    fi
    if [ "$COMPANION_WAS_RUNNING" -eq 1 ] && [ -d "$OLD_COMPANION" ]; then
      /usr/bin/open -g "$OLD_COMPANION" --args --background 2>/dev/null || true
    fi
  fi
  rm -rf "$STAGING"
  if [ -n "$APP_STAGING" ]; then rm -rf "$APP_STAGING"; fi
  exit "$result"
}
trap cleanup EXIT
APP_STAGING="$(mktemp -d "$APP_DEST/.Snoopy-install.XXXXXX")"
STAGED_APP="$APP_STAGING/Snoopy.app"
/usr/bin/ditto "$PRODUCT" "$STAGED"
/usr/bin/ditto "$COMPANION" "$STAGED_APP"
# The bundles are copied without modification. Preserve their original signing
# identity and any notarization ticket; a user's Mac must not re-sign a release.
/usr/bin/codesign --verify --deep --strict "$STAGED"
/usr/bin/codesign --verify --deep --strict "$STAGED_APP"
[ -f "$STAGED/Contents/Resources/Assets.car" ]

# A running companion holds the UI singleton lock and may retain the previous
# saver executable. Stop it before moving that bundle, then launch the new app.
COMPANION_PIDS=()
while IFS= read -r pid; do
  [ -n "$pid" ] && COMPANION_PIDS+=("$pid")
done < <(pgrep -u "$(id -u)" -x SnoopyCompanion || true)
if [ "${#COMPANION_PIDS[@]}" -gt 0 ]; then
  COMPANION_WAS_RUNNING=1
  QUIT_HELPER_PID=""
  if [ -x "$OLD_COMPANION/Contents/MacOS/SnoopyCompanion" ]; then
    "$OLD_COMPANION/Contents/MacOS/SnoopyCompanion" --command quitForUpdate >/dev/null 2>&1 &
    QUIT_HELPER_PID=$!
  fi
  for ((attempt=0; attempt<20; attempt++)); do
    remaining=0
    for pid in "${COMPANION_PIDS[@]}"; do
      if kill -0 "$pid" 2>/dev/null; then remaining=1; fi
    done
    [ "$remaining" -eq 0 ] && break
    sleep 0.25
  done
  for pid in "${COMPANION_PIDS[@]}"; do
    if kill -0 "$pid" 2>/dev/null; then kill -TERM "$pid" 2>/dev/null || true; fi
  done
  for ((attempt=0; attempt<8; attempt++)); do
    remaining=0
    for pid in "${COMPANION_PIDS[@]}"; do
      if kill -0 "$pid" 2>/dev/null; then remaining=1; fi
    done
    [ "$remaining" -eq 0 ] && break
    sleep 0.25
  done
  # Ensure the quitForUpdate helper cannot outlive the old companion and race
  # with the bundle move or kill the newly installed app.
  if [ -n "$QUIT_HELPER_PID" ] && kill -0 "$QUIT_HELPER_PID" 2>/dev/null; then
    kill -TERM "$QUIT_HELPER_PID" 2>/dev/null || true
    wait "$QUIT_HELPER_PID" 2>/dev/null || true
  fi
  if [ "$remaining" -ne 0 ]; then
    echo '控制程序未退出，已保留原安装。' >&2
    exit 4
  fi
fi
pkill -u "$(id -u)" -x legacyScreenSaver 2>/dev/null || true
if [ "$LOGIN_ENABLED" -eq 1 ]; then
  "$LOGIN_APP/Contents/MacOS/SnoopyCompanion" --set-login-item disabled >/dev/null 2>&1 || true
  LOGIN_RELEASED=1
fi
shopt -s nullglob
for previous in "$DEST"/*.saver; do
  case "$(basename "$previous")" in Snoopy.saver|SNOOPY.saver) ;; *) continue ;; esac
  [ -d "$previous" ] || continue
  "$REGISTER" -u "$previous" 2>/dev/null || true
  saved="$BACKUP/$(basename "$previous")"
  MOVED_FROM+=("$previous")
  MOVED_TO+=("$saved")
  mv "$previous" "$saved"
done
if [ -d "$APP_PREVIOUS" ]; then
  "$REGISTER" -u "$APP_PREVIOUS" 2>/dev/null || true
  MOVED_FROM+=("$APP_PREVIOUS")
  MOVED_TO+=("$BACKUP/Snoopy.app")
  mv "$APP_PREVIOUS" "$BACKUP/Snoopy.app"
fi
if [ -n "$APP_ELSEWHERE" ] && [ -d "$APP_ELSEWHERE" ]; then
  "$REGISTER" -u "$APP_ELSEWHERE" 2>/dev/null || true
  saved="$BACKUP/Snoopy.app"
  if [ -e "$saved" ]; then saved="$BACKUP/Snoopy (home folder).app"; fi
  MOVED_FROM+=("$APP_ELSEWHERE")
  MOVED_TO+=("$saved")
  mv "$APP_ELSEWHERE" "$saved"
fi
# Another copy of this installer cannot enter here while INSTALL_LOCK is held.
# Refuse an unexpected target (including a dangling symlink) created externally.
if [ -e "$DEST/Snoopy.saver" ] || [ -L "$DEST/Snoopy.saver" ] || [ -e "$APP_TARGET" ] || [ -L "$APP_TARGET" ]; then
  echo '安装目录已被其他程序占用，已保留原安装备份。' >&2
  exit 4
fi
mv "$STAGED" "$DEST/Snoopy.saver"
NEW_PATHS+=("$DEST/Snoopy.saver")
mv "$STAGED_APP" "$APP_TARGET"
NEW_PATHS+=("$APP_TARGET")
"$REGISTER" -f "$DEST/Snoopy.saver" 2>/dev/null || true
# Register the canonical app last so Finder and Spotlight resolve the visible
# application rather than the compatibility helper embedded in the saver.
"$REGISTER" -f "$APP_TARGET" 2>/dev/null || true
pkill -u "$(id -u)" -x legacyScreenSaver 2>/dev/null || true
if [ "$LOGIN_ENABLED" -eq 1 ]; then
  LOGIN_TAKEN=1
  if ! "$APP_TARGET/Contents/MacOS/SnoopyCompanion" --set-login-item enabled >/dev/null 2>&1; then
    echo '未能恢复开机启动，请在 Snoopy 设置中重新打开。' >&2
  fi
fi
COMMITTED=1
# In the background: the menu bar icon returns, no settings window opens.
/usr/bin/open -g "$APP_TARGET" --args --background || echo '已安装完成，但未能自动启动 Snoopy.app。' >&2

# Refresh discovery only after the new programs have launched successfully.
# Killing the legacy extension alone leaves WallpaperAgent with a broken XPC
# connection, so System Settings cannot list third-party screen savers.
pkill -x -u "$(id -u)" WallpaperLegacyExtension 2>/dev/null || true
pkill -x -u "$(id -u)" WallpaperAgent 2>/dev/null || true

if [ -n "${TMPDIR:-}" ]; then
  CACHE_ROOT="$(dirname "${TMPDIR%/}")/C/com.apple.wallpaper.extension.legacy/com.apple.wallpaper.legacy.thumbnails"
  rm -f "$CACHE_ROOT/60267a63a5c4ec8b424ed1dd8f6742bd0c348613e92822888e50ca3d001980fb.png"
fi

# Only the version just replaced is kept. Backups of earlier updates go, and
# so does this one when there was nothing to replace.
for previous_backup in "$SUPPORT/Backups"/Savers-*; do
  [ "$previous_backup" = "$BACKUP" ] || rm -rf "$previous_backup"
done
rmdir "$BACKUP" 2>/dev/null || true
rmdir "$SUPPORT/Backups" 2>/dev/null || true
printf '应用程序：%s\n屏幕保护程序：%s\n素材包：%s\n' "$APP_TARGET" "$DEST/Snoopy.saver" "$SUPPORT/AssetPack"
if [ -d "$BACKUP" ]; then printf '旧版本备份：%s\n' "$BACKUP"; fi
