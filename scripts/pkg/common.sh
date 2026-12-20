#!/bin/bash
# Loaded only after each package hook has rejected privileged execution.
set -euo pipefail

pkg_require_user_home() {
  local target="${1:-}" recorded_home actual_home environment_home target_home
  [ "$(/usr/bin/id -u)" -ne 0 ] || { echo 'Snoopy 必须安装到当前用户。' >&2; return 77; }
  recorded_home="$(/usr/bin/dscacheutil -q user -a uid "$(/usr/bin/id -u)" | /usr/bin/awk '/^dir: / {sub(/^dir: /, ""); print; exit}')"
  [ -n "$recorded_home" ] && [ -d "$recorded_home" ] && [ -n "${HOME:-}" ] && [ -d "$target" ] || return 77
  actual_home="$(cd "$recorded_home" && pwd -P)"
  environment_home="$(cd "$HOME" && pwd -P)"
  target_home="$(cd "$target" && pwd -P)"
  if [ "$actual_home" = / ] || [ "$actual_home" != "$environment_home" ] || [ "$actual_home" != "$target_home" ]; then
    echo '安装目标必须是当前用户的主目录。' >&2
    return 77
  fi
  PKG_USER_HOME="$actual_home"
}

pkg_require_contained_parent() {
  local path="$1" resolved
  # Stop at symlinks too (`-L`), so a dangling symlink cannot be skipped past
  # to a valid ancestor directory.
  while [ ! -e "$path" ] && [ ! -L "$path" ]; do path="$(/usr/bin/dirname "$path")"; done
  if [ -L "$path" ] && [ ! -e "$path" ]; then
    echo '安装目录不能包含悬空符号链接。' >&2
    return 77
  fi
  [ -d "$path" ] || return 77
  resolved="$(cd "$path" && pwd -P)"
  case "$resolved/" in
    "$PKG_USER_HOME/"*) ;;
    *) echo '安装目录不能指向用户主目录以外。' >&2; return 77 ;;
  esac
}

pkg_require_payload_path() {
  local token="${SNOOPY_PKG_PAYLOAD##*/}"
  [[ "$token" =~ ^[A-Fa-f0-9]{8}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{12}$ ]] || return 77
  [ "$SNOOPY_PKG_PAYLOAD" = "Library/Application Support/Snoopy/Installer Payloads/$token" ] || return 77
  pkg_require_contained_parent "$PKG_USER_HOME/$SNOOPY_PKG_PAYLOAD"
}

# A failed hook leaves Installer with only "The installation failed". Keep
# this hook's output; on failure, write it with the state that usually decides
# an installation into ~/Library/Logs/Snoopy and show that file in Finder.
# Beside it a link opens a new GitHub issue, only when the user clicks it; the
# report begins with the same link. The output reaches install.log as well, all
# at once when the hook ends.
SNOOPY_ISSUE_URL='https://github.com/dingdangnao/Snoopy-Screensaver/issues/new?template=install-failure.yml'

pkg_begin_report() {
  PKG_REPORT_HOOK="$1"
  PKG_REPORT_OUTPUT="$(/usr/bin/mktemp "${TMPDIR:-/tmp}/snoopy-install.XXXXXX")"
  exec 3>&1 4>&2 >>"$PKG_REPORT_OUTPUT" 2>&1
}

pkg_end_report() {
  local result="$1"
  [ -n "${PKG_REPORT_OUTPUT:-}" ] || return 0
  exec 1>&3 2>&4 3>&- 4>&-
  /bin/cat "$PKG_REPORT_OUTPUT" >&2 || true
  if [ "$result" -ne 0 ]; then ( set +eu; pkg_report_failure "$result" ) || true; fi
  /bin/rm -f "$PKG_REPORT_OUTPUT"
  PKG_REPORT_OUTPUT=""
}

pkg_describe_bundle() {
  local plist="$1/Contents/Info.plist"
  printf '  %s: %s %s\n' "$1" \
    "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist" 2>/dev/null || echo '(no Info.plist)')" \
    "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist" 2>/dev/null)"
}

pkg_write_report() {
  local result="$1" home="$2" item
  echo "Snoopy installer report"
  echo "Snoopy: ${SNOOPY_PKG_VERSION:-unknown}"
  echo "Failed step: $PKG_REPORT_HOOK (exit $result)"
  echo "Date: $(/bin/date '+%Y-%m-%d %H:%M:%S %z')"
  echo "macOS: $(/usr/bin/sw_vers -productVersion) ($(/usr/bin/sw_vers -buildVersion)), $(/usr/bin/uname -m)"
  if /usr/bin/id -Gn | /usr/bin/tr ' ' '\n' | /usr/bin/grep -qx admin; then echo 'Administrator: yes'; else echo 'Administrator: no'; fi
  if [ -e /APPLICATIONS ]; then echo 'Case-sensitive volume: no'; else echo 'Case-sensitive volume: yes'; fi
  shopt -s nocaseglob nullglob
  echo; echo '== Apps named Snoopy'
  for item in /Applications/snoopy*.app "$home/Applications"/snoopy*.app; do pkg_describe_bundle "$item"; done
  echo; echo '== Screen savers named Snoopy'
  for item in "$home/Library/Screen Savers"/*snoopy*.saver "/Library/Screen Savers"/*snoopy*.saver; do
    pkg_describe_bundle "$item"
    echo "    $(/usr/bin/du -sh "$item" 2>/dev/null | /usr/bin/cut -f1)"
  done
  echo; echo '== Snoopy support folder'
  # A bracket makes each name a pattern, so the listing shows the real spelling.
  for item in "$home/Library/Application Support"/snoop[y] "$home/Library/Application Support"/snoop[y]/*; do
    echo "  $item"
  done
  item="$home/Library/Application Support/Snoopy/AssetPack/asset-index.json"
  [ -f "$item" ] && echo "  asset index: $(/usr/bin/stat -f '%z bytes, %Sm' "$item")"
  echo "  free space: $(/bin/df -Ph "$home" | /usr/bin/awk 'NR == 2 {print $4}')"
  echo; echo "== Output of $PKG_REPORT_HOOK"
  /bin/cat "$PKG_REPORT_OUTPUT"
  echo; echo '== install.log'
  /usr/bin/grep -a -i snoopy /var/log/install.log 2>/dev/null \
    | /usr/bin/grep -a -v -E 'Cannot obsolete|Touched bundle|Error getting application status' | /usr/bin/tail -n 40
}

pkg_report_failure() {
  local result="$1" home="${PKG_USER_HOME:-}" user text name directory report url link
  if [ -z "$home" ]; then
    [ -n "${HOME:-}" ] && [ -d "$HOME" ] && [ -O "$HOME" ] || return 0
    home="$HOME"
  fi
  text="$(pkg_write_report "$result" "$home" 2>&1)"
  # The report is for a public issue: leave out the home path, the account
  # name and the computer's names.
  user="$(/usr/bin/id -un)"
  text="${text//"$home"/~}"
  for name in "$(/usr/sbin/scutil --get ComputerName 2>/dev/null)" \
      "$(/usr/sbin/scutil --get LocalHostName 2>/dev/null)" "$(/bin/hostname -s 2>/dev/null)"; do
    [ "${#name}" -ge 3 ] && text="${text//"$name"/<mac>}"
  done
  text="${text//"/Users/$user"/~}"
  url="$SNOOPY_ISSUE_URL&version=${SNOOPY_PKG_VERSION:-}&macos=$(/usr/bin/sw_vers -productVersion)"
  directory="$home/Library/Logs/Snoopy"
  /bin/mkdir -p "$directory" || return 0
  report="$directory/Installer-$(/bin/date +%Y%m%d-%H%M%S).log"
  printf 'Report this on GitHub (drag this file into the issue): %s\n\n%s\n' "$url" "$text" > "$report" || return 0
  link="$directory/Report on GitHub.webloc"
  /bin/rm -f "$link"
  /usr/bin/plutil -create xml1 "$link" && /usr/bin/plutil -insert URL -string "$url" "$link" || true
  echo "安装日志：$report" >&2
  /usr/bin/open -R "$report" || true
}
