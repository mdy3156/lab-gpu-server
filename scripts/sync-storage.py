"""Apply the lab's per-UID XFS limits and provision private ~/data links."""
import os
from pathlib import Path
import pwd
import stat
import subprocess
import sys

HOME = Path("/home")
DATA = Path("/data1")
GIB = 1024 ** 3


def check_mount(path):
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid or info.st_mode & 0o022:
        raise ValueError(f"Expected a root-controlled directory: {path}")
    mount = subprocess.check_output([
        "/usr/bin/findmnt", "-rn", "-M", path, "-o", "FSTYPE,FSROOT,OPTIONS"
    ], text=True).split()
    if (len(mount) != 3 or mount[:2] != ["xfs", "/"]
            or not {"rw", "usrquota"} <= set(mount[2].split(","))):
        raise ValueError(f"Expected a separate writable XFS mount with uquota: {path}")
    return info.st_dev


def quota_command(path, command):
    return subprocess.check_output(
        ["/usr/sbin/xfs_quota", "-x", "-c", command, path], text=True, env={"LC_ALL": "C"}
    )


def report(path):
    # Numeric IDs, KiB, no header. Verify every write because xfs_quota can
    # exit successfully even when an individual command failed.
    rows = {}
    for line in quota_command(path, "report -ubnN").splitlines():
        if line.strip():
            uid, used, soft, hard, *_ = line.split()
            rows[int(uid.removeprefix("#"))] = tuple(int(x) * 1024 for x in (used, soft, hard))
    if not rows:
        raise ValueError(f"Empty XFS quota report: {path}")
    return rows


def plan_limits(path, users, gib):
    before = report(path)
    missing = []
    for user in users:
        used, soft, hard = before.get(user.pw_uid, (0, 0, 0))
        if soft or hard not in (0, gib * GIB):
            raise ValueError(f"{path}: review existing limits for {user.pw_name}")
        if not hard:
            if used >= gib * GIB:
                raise ValueError(f"{path}: {user.pw_name} already uses at least {gib} GiB")
            print(f"{path}: {user.pw_name} -> {gib} GiB", flush=True)
            missing.append(user)
    return missing


def apply_limits(path, users, gib):
    if not users:
        return
    for user in users:
        quota_command(path, f"limit -u bhard={gib}g {user.pw_uid}")
    after = report(path)
    for user in users:
        if after.get(user.pw_uid, (0, 0, 0))[2] != gib * GIB:
            raise ValueError(f"{path}: could not verify limit for {user.pw_name}")


def private_data(user, check):
    home = HOME / user.pw_name
    target = DATA / user.pw_name
    link = home / "data"
    try:
        info = home.lstat()
    except FileNotFoundError:
        # useradd can publish /etc/passwd before creating the home.
        return
    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != user.pw_uid
            or info.st_dev != HOME.stat().st_dev):
        raise ValueError(f"Unexpected home: {home}")
    linked = os.path.lexists(link)
    if linked and (not link.is_symlink() or os.readlink(link) != str(target)):
        raise ValueError(f"Preserving existing {link}, resolve manually")
    if os.path.lexists(target):
        info = target.lstat()
        if (not stat.S_ISDIR(info.st_mode) or info.st_uid != user.pw_uid
                or info.st_dev != DATA.stat().st_dev or stat.S_IMODE(info.st_mode) != 0o700):
            raise ValueError(f"Expected private directory owned by {user.pw_name}: {target}")
    else:
        print(f"Create {target} (0700)", flush=True)
        if not check:
            target.mkdir(mode=0o700)
            os.chown(target, user.pw_uid, user.pw_gid, follow_symlinks=False)
    if not linked:
        print(f"{link} -> {target}", flush=True)
        if not check:
            # Let the owner create the link. Never follow or replace a conflict as root.
            subprocess.run(["/usr/bin/ln", "-sT", target, link], check=True,
                           user=user.pw_uid, group=user.pw_gid, extra_groups=[])


def sync(check):
    if len({check_mount(HOME), check_mount(DATA), os.stat("/").st_dev}) != 3:
        raise ValueError("Expected separate /, /home and /data1 devices")
    preview = Path(__file__).with_name("sync-slurm-users.py")
    names = subprocess.check_output([sys.executable, "-IB", preview, "--preview"], text=True)
    users = []
    for name in names.split():
        user = pwd.getpwnam(name)
        if (user.pw_name != name or user.pw_uid in (0, 65534)
                or user.pw_dir != str(HOME / name)):
            raise ValueError(f"Unexpected local account or home: {name}")
        users.append(user)
    # Validate both devices before setting either limit. A conflicting link
    # must not let a user bypass quota enforcement.
    home = plan_limits(HOME, users, 80)
    data = plan_limits(DATA, users, 1024)
    if not check:
        apply_limits(HOME, home, 80)
        apply_limits(DATA, data, 1024)
    failed = False
    for user in users:
        try:
            private_data(user, check)
        except (OSError, ValueError, subprocess.CalledProcessError) as error:
            print(error, file=sys.stderr)
            failed = True
    if failed:
        sys.exit(1)


if __name__ == "__main__":
    if sys.argv[1:] not in ([], ["--check"]):
        sys.exit("Expected no arguments or --check")
    try:
        sync(check=bool(sys.argv[1:]))
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
