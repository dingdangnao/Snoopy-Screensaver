#!/usr/bin/env python3
"""Exercise package hooks in a disposable user tree, without Installer writes."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]
TOKEN = "01234567-89AB-CDEF-0123-456789ABCDEF"
RELATIVE = "Library/Application Support/Snoopy/Installer Payloads/" + TOKEN


def write_executable(path, source):
    path.write_text(source)
    path.chmod(0o755)


def run_case(work, name, *, root_user=False, wrong_target=False, install_failure=False, assets_payload=False, repeat=False):
    directory = work / name
    directory.mkdir()
    user = directory / "user home"
    user.mkdir()
    scripts = directory / "scripts"
    scripts.mkdir()
    uid = scripts / "uid"
    lookup = scripts / "lookup"
    write_executable(uid, '#!/bin/bash\nprintf "%s\\n" "$SNOOPY_PKG_TEST_UID"\n')
    write_executable(lookup, '#!/bin/bash\nprintf "dir: %s\\n" "$SNOOPY_PKG_TEST_HOME"\n')
    for filename in ("preinstall", "postinstall", "common.sh"):
        source = (ROOT / "scripts/pkg" / filename).read_text()
        source = source.replace("/usr/bin/id", str(uid)).replace("/usr/bin/dscacheutil", str(lookup))
        source = source.replace("${HOME:-}", "${SNOOPY_PKG_TEST_HOME:-}").replace('"$HOME"', '"$SNOOPY_PKG_TEST_HOME"')
        write_executable(scripts / filename, source)
    (scripts / "config.sh").write_text(f"SNOOPY_PKG_PAYLOAD='{RELATIVE}'\nSNOOPY_PKG_REQUIRED_KB=1\n")
    write_executable(scripts / "install_saver.sh", '''#!/bin/bash
printf '%s\n' "$@" > "$SNOOPY_PKG_TEST_ARGUMENTS"
if [ "$SNOOPY_PKG_TEST_FAIL" = 1 ]; then exit 42; fi
''')
    args_log = directory / "arguments"
    env = os.environ.copy()
    env.update(SNOOPY_PKG_TEST_UID="0" if root_user else "501", SNOOPY_PKG_TEST_HOME=str(user),
               SNOOPY_PKG_TEST_ARGUMENTS=str(args_log), SNOOPY_PKG_TEST_FAIL="1" if install_failure else "0")
    target = str(directory if wrong_target else user)
    arguments = ["package.pkg", target, "/"]
    for _ in range(2 if repeat else 1):
        pre = subprocess.run(["/bin/bash", str(scripts / "preinstall"), *arguments], env=env, capture_output=True)
        if root_user or wrong_target:
            assert pre.returncode == 77, (name, pre.stderr)
            post = subprocess.run(["/bin/bash", str(scripts / "postinstall"), *arguments], env=env, capture_output=True)
            assert post.returncode == 77 and not args_log.exists(), name
            break
        assert pre.returncode == 0, (name, pre.stderr)
        payload = user / RELATIVE
        (payload / "Snoopy.saver").mkdir(parents=True)
        if assets_payload:
            (payload / "AssetPack/DerivedMedia").mkdir(parents=True)
            (payload / "AssetPack/asset-index.json").write_text("{}")
            (payload / "AssetPack/DerivedMedia/derived-media-index.json").write_text("{}")
        post = subprocess.run(["/bin/bash", str(scripts / "postinstall"), *arguments], env=env, capture_output=True)
        assert post.returncode == (3 if assets_payload else 42 if install_failure else 0), (name, post.stderr)
        assert not payload.exists(), name
        if assets_payload:
            assert not args_log.exists(), name
            assert '不能包含素材包' in post.stderr.decode(), name
            continue
        expected = [str(payload / "Snoopy.saver")]
        assert args_log.read_text().splitlines() == expected, name
    print("PASS", name)


if __name__ == "__main__":
    (ROOT / ".tmp").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="pkg-hooks-", dir=ROOT / ".tmp") as temporary:
        work = Path(temporary)
        run_case(work, "reject-root", root_user=True)
        run_case(work, "reject-wrong-user-home", wrong_target=True)
        run_case(work, "update-and-repeat", repeat=True)
        run_case(work, "reject-assets-payload", assets_payload=True)
        run_case(work, "failed-transaction-cleans-payload", install_failure=True)
