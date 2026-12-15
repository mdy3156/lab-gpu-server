import importlib.util
import os
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

import pytest

spec = importlib.util.spec_from_file_location(
    "sync_storage", Path(__file__).resolve().parents[1] / "scripts/sync-storage.py"
)
sync = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sync)


@pytest.fixture
def user(tmp_path, monkeypatch):
    for name in ("HOME", "DATA"):
        path = tmp_path / name
        path.mkdir()
        monkeypatch.setattr(sync, name, path)
    return SimpleNamespace(pw_name="student", pw_uid=os.getuid(), pw_gid=os.getgid())


def test_private_link_and_repeat(user, monkeypatch):
    home = sync.HOME / user.pw_name
    target = sync.DATA / user.pw_name
    sync.private_data(user, False)
    assert not target.exists()
    home.mkdir()
    sync.private_data(user, True)
    assert not target.exists() and not (home / "data").is_symlink()

    def create(args, **kw):
        assert kw == dict(user=user.pw_uid, group=user.pw_gid, extra_groups=[], check=True)
        assert args == ["/usr/bin/ln", "-sT", target, home / "data"]
        (home / "data").symlink_to(target)

    monkeypatch.setattr(sync.subprocess, "run", create)
    sync.private_data(user, False)
    assert target.stat().st_mode & 0o777 == 0o700
    (target / "result").write_text("experiment")
    sync.private_data(user, False)
    assert (home / "data/result").read_text() == "experiment"


def test_existing_paths_never_replaced(user):
    home = sync.HOME / user.pw_name
    home.mkdir()
    target = sync.DATA / user.pw_name
    link = home / "data"
    link.write_text("existing")
    with pytest.raises(ValueError):
        sync.private_data(user, False)
    assert link.read_text() == "existing" and not target.exists()
    link.unlink()
    link.symlink_to("/missing")
    with pytest.raises(ValueError):
        sync.private_data(user, False)
    assert os.readlink(link) == "/missing"
    link.unlink()
    target.symlink_to(home)
    with pytest.raises(ValueError):
        sync.private_data(user, False)
    assert target.is_symlink() and not link.exists()


def test_quota_check_apply_and_verify(monkeypatch):
    user = SimpleNamespace(pw_name="alice", pw_uid=1001, pw_dir="/home/alice")
    monkeypatch.setattr(sync.pwd, "getpwnam", lambda name: user)
    monkeypatch.setattr(sync.subprocess, "check_output", lambda *a, **kw: "alice\n")
    monkeypatch.setattr(sync, "private_data", Mock())
    root = os.stat("/").st_dev
    monkeypatch.setattr(sync, "check_mount", lambda path: root + (1 if path == sync.HOME else 2))
    empty = "#0 0 0 0 00 [--------]\n"
    home = "#1001 123 0 83886080 00 [--------]\n"
    data = "#1001 456 0 1073741824 00 [--------]\n"
    command = Mock(side_effect=[empty, empty, empty, empty, "", home, "", data, home, data])
    monkeypatch.setattr(sync, "quota_command", command)
    sync.sync(True)
    assert command.call_count == 2
    sync.sync(False)
    sync.sync(False)
    assert [c.args for c in command.call_args_list if c.args[1].startswith("limit")] == [
        (sync.HOME, "limit -u bhard=80g 1001"), (sync.DATA, "limit -u bhard=1024g 1001")]
    command.side_effect = [empty, "#1001 0 0 1", "", empty]
    with pytest.raises(ValueError, match="existing limits"):
        sync.sync(False)
    with pytest.raises(ValueError, match="verify"):
        sync.apply_limits(sync.DATA, [user], 1024)


def test_mount_rejections(monkeypatch):
    path = Mock()
    path.lstat.return_value = SimpleNamespace(st_mode=0o40755, st_uid=0, st_dev=5)
    for record in ("", "xfs / rw,noquota", "xfs / rw,uqnoenforce", "ext4 / rw,usrquota",
                   "xfs /subdir rw,usrquota", "xfs / ro,usrquota"):
        monkeypatch.setattr(sync.subprocess, "check_output", lambda *a, **kw: record)
        with pytest.raises(ValueError):
            sync.check_mount(path)
    monkeypatch.setattr(sync.subprocess, "check_output", lambda *a, **kw: "xfs / rw,usrquota")
    assert sync.check_mount(path) == 5
