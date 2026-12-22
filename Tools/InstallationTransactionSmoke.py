#!/usr/bin/env python3
"""Exercise the installer's real file transactions in a disposable user tree.

OS app registration, app launch and process control are replaced in a temporary
copy of the installer. No installed app, asset pack or user preference is touched.
Code signing and actual launch are checked separately against the release bundle.
"""
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile


REPO = Path(__file__).resolve().parents[1]
SOURCE = (REPO / "scripts/install_saver.sh").read_text()
IDENTIFIER = "com.dingdangnao.snoopy.companion"


def executable(path, contents):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(contents)
    path.chmod(0o755)


def bundle(path, version):
    (path / "Contents/MacOS").mkdir(parents=True)
    (path / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": IDENTIFIER}))
    executable(path / "Contents/MacOS/SnoopyCompanion", '''#!/bin/bash
set -euo pipefail
if [ "${1:-}" = --login-item-status ]; then
  printf '{"status":"%s"}\n' "${SNOOPY_INSTALL_TEST_LOGIN:-notRegistered}"
  exit 0
fi
if [ "${1:-}" = --set-login-item ]; then
  printf 'login:%s:%s\n' "$2" "$(cat "$(dirname "$0")/../../version")" >> "$SNOOPY_INSTALL_TEST_TRACE"
  exit 0
fi
if [ "${1:-}" = --prepare-assets ]; then
  [ "$SNOOPY_INSTALL_TEST_FAILURE" != assets ] || exit 7
  if [ ! -f "$SNOOPY_INSTALL_TEST_ROOT/Library/Application Support/Snoopy/AssetPack/fixture" ]; then
    [[ "$*" = *"--allow-missing-assets"* ]] || exit 7
  fi
fi
''')
    (path / "version").write_text(version)


def digest_tree(path):
    return {str(item.relative_to(path)): hashlib.sha256(item.read_bytes()).hexdigest()
            for item in path.rglob("*") if item.is_file()}


def run_case(directory, name, *, existing=False, assets=True, failure="", unrelated=False,
             legacy_name="Snoopy.saver", unrelated_saver=False, earlier_names=False, login=False):
    case = directory / name
    case.mkdir()
    user = case / "user"
    support = user / "Library/Application Support/Snoopy"
    saver = user / "Library/Screen Savers/Snoopy.saver"
    old_saver = saver.with_name(legacy_name)
    app = user / "Applications/Snoopy.app"
    old_app = app
    if earlier_names:
        # Version 1 installed SNOOPY.saver and SNOOPY.app. Its SNOOPY support
        # folder is renamed by the companion itself (see AssetPackTests).
        old_saver = saver.with_name("SNOOPY.saver")
        old_app = app.with_name("SNOOPY.app")
        legacy_name = "SNOOPY.saver"
    product = case / "product/Snoopy.saver"
    helper = product / "Contents/Helpers/SnoopyCompanion.app"
    bundle(helper, "new")
    (product / "Contents/Resources").mkdir(parents=True)
    (product / "Contents/Resources/Assets.car").write_bytes(b"fixture")
    (product / "version").write_text("new")
    if assets:
        (support / "AssetPack").mkdir(parents=True)
        (support / "AssetPack/fixture").write_bytes(b"must remain unchanged")
    if existing:
        shutil.copytree(product, old_saver)
        (old_saver / "version").write_text("old-saver")
        bundle(old_app, "old-app")
    neighbor = saver.with_name("Snoopy-copy.saver")
    if unrelated_saver:
        shutil.copytree(product, neighbor)
        (neighbor / "version").write_text("unrelated-saver")
    before_neighbor = digest_tree(neighbor) if neighbor.exists() else None
    if unrelated:
        bundle(app, "unrelated")
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.example.other"}))
    before_app = digest_tree(old_app) if old_app.exists() else None
    before_saver = digest_tree(old_saver) if old_saver.exists() else None
    before_assets = digest_tree(support / "AssetPack")
    # An earlier update's program backup, and an asset pack backup.
    earlier_backup = support / "Backups/Savers-20200101-000000-1"
    (earlier_backup / "Snoopy.app").mkdir(parents=True)
    (support / "Backups/AssetPack-kept").mkdir(parents=True)
    (support / "Backups/AssetPack-kept/fixture").write_bytes(b"kept")
    mocks = case / "mocks"
    executable(mocks / "no-process", "#!/bin/bash\nexit 1\n")
    executable(mocks / "signal-process", '''#!/bin/bash
printf 'pkill:%s\n' "$*" >> "$SNOOPY_INSTALL_TEST_TRACE"
exit 1
''')
    executable(mocks / "register", '#!/bin/bash\nprintf "register:%s\\n" "$*" >> "$SNOOPY_INSTALL_TEST_TRACE"\n')
    executable(mocks / "sign", '''#!/bin/bash
if [[ "$*" = *"--force"* ]] || [[ "$*" = *"--sign"* ]]; then exit 99; fi
if [ "$SNOOPY_INSTALL_TEST_FAILURE" = sign ] && [[ "$*" = *".Snoopy-install."* ]]; then exit 9; fi
exit 0
''')
    executable(mocks / "open", '''#!/bin/bash
printf 'open:%s\n' "$*" >> "$SNOOPY_INSTALL_TEST_TRACE"
[ "$SNOOPY_INSTALL_TEST_FAILURE" != open ]
''')
    executable(mocks / "mv", '''#!/bin/bash
if [ "$SNOOPY_INSTALL_TEST_FAILURE" = move-app ] && [[ "$1" = *".Snoopy-install."*"Snoopy.app" ]]; then exit 9; fi
exec /bin/mv "$@"
''')
    transformed = SOURCE.replace("$HOME", "$SNOOPY_INSTALL_TEST_ROOT")
    transformed = transformed.replace("/usr/bin/codesign", str(mocks / "sign"))
    transformed = transformed.replace("/usr/bin/open", str(mocks / "open"))
    transformed = transformed.replace("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister", str(mocks / "register"))
    transformed = transformed.replace("pgrep -u", f'"{mocks / "no-process"}" -u')
    transformed = transformed.replace("pkill -x", f'"{mocks / "signal-process"}" -x')
    transformed = transformed.replace('if [ -n "${TMPDIR:-}" ]; then', "if false; then")
    installer = case / "installer.sh"
    executable(installer, transformed)
    trace = case / "trace"
    env = os.environ.copy()
    # Never the real Applications folder: a missing folder keeps the home one.
    env.update(SNOOPY_SYSTEM_APPLICATIONS=str(case / "no-system-applications"),
               SNOOPY_INSTALL_TEST_ROOT=str(user), SNOOPY_INSTALL_TEST_TRACE=str(trace),
               SNOOPY_INSTALL_TEST_FAILURE=failure, PATH=str(mocks) + ":" + env["PATH"],
               SNOOPY_INSTALL_TEST_LOGIN="enabled" if login else "notRegistered")
    result = subprocess.run(["/bin/bash", str(installer), str(product)], env=env,
                            text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    # The programs are in place by the time the app starts: failing to start it
    # is reported and undoes nothing.
    success = failure in ("", "open") and not unrelated
    assert (result.returncode == 0) == success, (name, result.returncode, result.stdout, result.stderr)
    trace_lines = trace.read_text().splitlines() if trace.exists() else []
    login_actions = [line for line in trace_lines if line.startswith("login:")]
    if not login:
        assert not login_actions, (name, trace_lines)
    elif success:
        # The old app gives the login item up before it moves; the new one takes it.
        assert login_actions == ["login:disabled:old-app", "login:enabled:new"], (name, trace_lines)
    else:
        # Given back to the old app, from the new one if it had taken it.
        assert login_actions in ([], ["login:disabled:old-app", "login:enabled:old-app"],
                                 ["login:disabled:old-app", "login:enabled:new", "login:disabled:new",
                                  "login:enabled:old-app"]), (name, trace_lines)
    refresh_actions = [line for line in trace_lines if line.startswith("pkill:")
                       and line.split()[-1] in {"WallpaperLegacyExtension", "WallpaperAgent"}]
    if success:
        assert (app / "version").read_text() == "new"
        assert (saver / "version").read_text() == "new"
        # Also on a volume that resolves either spelling, the names are current.
        assert "Snoopy.app" in os.listdir(app.parent) and "SNOOPY.app" not in os.listdir(app.parent), name
        assert "Snoopy.saver" in os.listdir(saver.parent) and "SNOOPY.saver" not in os.listdir(saver.parent), name
        expected_refresh = [f"pkill:-x -u {os.getuid()} WallpaperLegacyExtension",
                            f"pkill:-x -u {os.getuid()} WallpaperAgent"]
        assert refresh_actions == expected_refresh, (name, trace_lines)
        assert trace_lines[-3:] == [f"open:-g {app} --args --background", *expected_refresh], (name, trace_lines)
        assert ("未能自动启动" in result.stderr) == (failure == "open"), (name, result.stderr)
        # Only the version just replaced is kept.
        program_backups = sorted((support / "Backups").glob("Savers-*"))
        if existing:
            backup, = program_backups
            assert digest_tree(backup / "Snoopy.app") == before_app
            assert digest_tree(backup / legacy_name) == before_saver
            assert "旧版本备份：" in result.stdout, name
        else:
            assert not program_backups, (name, program_backups)
            assert "旧版本备份：" not in result.stdout, name
    else:
        assert not refresh_actions, (name, trace_lines)
        assert (digest_tree(old_app) if old_app.exists() else None) == before_app, name
        assert (digest_tree(old_saver) if old_saver.exists() else None) == before_saver, name
        assert earlier_backup.is_dir(), name
    assert (digest_tree(neighbor) if neighbor.exists() else None) == before_neighbor, name
    assert digest_tree(support / "AssetPack") == before_assets, name
    assert (support / "Backups/AssetPack-kept/fixture").read_bytes() == b"kept", name
    assert not list(user.rglob(".Snoopy-install.*")), name
    print(f"PASS {name}")


if __name__ == "__main__":
    (REPO / ".tmp").mkdir(exist_ok=True)
    # SNOOPY_SMOKE_VOLUME runs the cases on another volume, e.g. a case-sensitive one.
    volume = os.environ.get("SNOOPY_SMOKE_VOLUME") or REPO / ".tmp"
    with tempfile.TemporaryDirectory(prefix="installation-smoke-", dir=volume) as temporary:
        root = Path(temporary)
        run_case(root, "program-only-first-install", assets=False)
        run_case(root, "program-only-upgrade", existing=True, assets=False)
        run_case(root, "asset-migration-error-protects-install", existing=True, failure="assets")
        run_case(root, "fresh-install")
        run_case(root, "upgrade", existing=True)
        run_case(root, "upgrade-from-SNOOPY-names", existing=True, earlier_names=True)
        run_case(root, "rollback-from-SNOOPY-names", existing=True, earlier_names=True, failure="move-app")
        run_case(root, "preserve-other-saver-names", existing=True, unrelated_saver=True)
        run_case(root, "rollback-app-move", existing=True, failure="move-app")
        run_case(root, "failed-launch-keeps-install", existing=True, failure="open")
        run_case(root, "invalid-signature", existing=True, failure="sign")
        run_case(root, "unrelated-application", unrelated=True)
        run_case(root, "login-item-follows-upgrade", existing=True, login=True)
        run_case(root, "login-item-follows-when-launch-fails", existing=True, login=True, failure="open")
        run_case(root, "login-item-kept-when-move-fails", existing=True, login=True, failure="move-app")
