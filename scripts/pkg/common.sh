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
