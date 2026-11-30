"""Prepare the mounted SQLite directory, then run the API without root privileges."""

import os
from pathlib import Path
import stat
import sys

from app import database_path, storage_setup_error


def configured_id(name: str, minimum: int) -> int:
    try:
        value = int(os.environ.get(name, "10001"))
        if not minimum <= value <= 2**31 - 1:
            raise ValueError
        return value
    except ValueError as error:
        raise RuntimeError(f"{name} must be a numeric ID between {minimum} and {2**31 - 1}.") from error


def make_writable(path: Path, uid: int, gid: int, owner_permissions: int):
    current = path.stat()
    if (current.st_uid, current.st_gid) != (uid, gid):
        os.chown(path, uid, gid, follow_symlinks=False)
    mode = stat.S_IMODE(path.stat().st_mode)
    if mode & owner_permissions != owner_permissions:
        os.chmod(path, mode | owner_permissions)


def prepare_mount(path: Path, uid: int, gid: int):
    # Only manage the data mount, its selected subdirectory, and this database's
    # files. Never recursively change ownership of other files in a host mount.
    path = path.resolve()
    root = Path("/data")
    if not path.is_relative_to(root):
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    directories = [path.parent]
    while directories[-1] != root:
        directories.append(directories[-1].parent)
    for directory in reversed(directories):
        make_writable(directory, uid, gid, 0o700)
    for target in (path, *(Path(str(path) + suffix) for suffix in ("-wal", "-shm", "-journal"))):
        if target.is_symlink() or (target.exists() and not target.is_file()):
            raise RuntimeError(f"SQLite storage path must be a regular file: {target}")
        if target.exists():
            make_writable(target, uid, gid, 0o600)


def main():
    path = database_path()
    if os.geteuid() == 0:
        uid, gid = configured_id("PUID", 1), configured_id("PGID", 0)
        try:
            prepare_mount(path, uid, gid)
        except (OSError, RuntimeError) as error:
            raise storage_setup_error(path, error) from error
        os.setgroups([])
        os.setgid(gid)
        os.setuid(uid)
    # A Docker --user/Compose user override is already unprivileged: honor it
    # without trying to chown the mount or apply PUID/PGID over that identity.
    os.execvp(sys.argv[1], sys.argv[1:])


if __name__ == "__main__":
    try:
        main()
    except RuntimeError as error:
        sys.exit(f"Youra storage setup failed: {error}")
