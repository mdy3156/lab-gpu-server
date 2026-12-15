"""Read the caller's quotas, with an owned-block fallback for HOME."""
import ctypes
import errno
import json
import os
import pwd
import stat


def user_quota(fd, uid):
    # Linux amd64 quotactl_fd, QCMD(Q_GETQUOTA, USRQUOTA), struct if_dqblk.
    # The descriptor works without exposing block devices to the portal.
    libc = ctypes.CDLL(None, use_errno=True)
    data = (ctypes.c_uint64 * 9)()
    if libc.syscall(443, fd, ctypes.c_uint(0x80000700), uid, data) != 0:
        return None, "unset" if ctypes.get_errno() == errno.ESRCH else "unknown"
    hard, soft, used = data[:3]
    if data[8] & 3 != 3:  # QIF_BLIMITS | QIF_SPACE
        return None, "unknown"
    return dict(used=used, hard=hard * 1024, soft=soft * 1024, scope="quota"), None


def owned_bytes(uid, device):
    total = 0
    links = set()

    def failed(error):
        raise error

    for _, dirs, files, fd in os.fwalk(".", onerror=failed):
        here = os.fstat(fd)
        if here.st_dev != device:
            dirs.clear()
            continue
        if here.st_uid == uid:
            total += here.st_blocks * 512
        for name in files:
            try:
                entry = os.stat(name, dir_fd=fd, follow_symlinks=False)
            except FileNotFoundError:
                continue
            if entry.st_uid != uid or entry.st_dev != device or not stat.S_ISREG(entry.st_mode):
                continue
            if entry.st_nlink > 1:
                if entry.st_ino in links:
                    continue
                links.add(entry.st_ino)
            total += entry.st_blocks * 512
    return total


def data_quota(uid, home_device):
    # Never follow the user's ~/data link or scan the shared disk.
    try:
        fd = os.open("/data1", os.O_DIRECTORY | os.O_NOFOLLOW | os.O_PATH)
        try:
            device = os.fstat(fd).st_dev
            if device not in (home_device, os.stat("/").st_dev):
                return user_quota(fd, uid)[0]
        finally:
            os.close(fd)
    except OSError:
        pass
    return None


def usage():
    uid = os.getuid()
    home = pwd.getpwuid(uid).pw_dir
    if not uid or not home.startswith("/home/"):
        raise ValueError("No local home")
    os.chdir(home)
    fd = os.open(".", os.O_DIRECTORY)
    try:
        info = os.fstat(fd)
        if info.st_uid != uid:
            raise ValueError("Unexpected home owner")
        quota, status = user_quota(fd, uid)
        if quota is None:
            quota = dict(used=owned_bytes(uid, info.st_dev), scope="home", limit=status)
        return dict(quota, data=data_quota(uid, info.st_dev))
    finally:
        os.close(fd)


if __name__ == "__main__":
    print(json.dumps(usage()))
