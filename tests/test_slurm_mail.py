from pathlib import Path
import runpy
from types import SimpleNamespace

import pytest


main = runpy.run_path(str(Path(__file__).resolve().parents[1] / "scripts/slurm-mail"))["main"]


@pytest.fixture
def cli(tmp_path, monkeypatch):
    monkeypatch.setattr("os.getuid", lambda: 1001)
    monkeypatch.setattr("pwd.getpwuid", lambda uid: SimpleNamespace(pw_dir=str(tmp_path)))

    def run(*args):
        monkeypatch.setattr("sys.argv", ["slurm-mail", *args])
        main()

    return run


def test_address_only(cli, tmp_path, capsys, monkeypatch):
    path = tmp_path / ".slurm/defaults"
    cli()
    assert not path.exists()
    monkeypatch.setattr("builtins.input", lambda _: "user+gpu@example.edu")
    cli("set")
    assert path.read_text() == "mail-user=user+gpu@example.edu\n"
    assert path.stat().st_mode & 0o777 == 0o600
    assert path.parent.stat().st_mode & 0o777 == 0o700
    path.write_text("# keep\nmail-user = old@example.edu\nmail-type=BEGIN,END\nqos=normal")
    for _ in range(2):
        cli("set", "new@example.edu")
    assert path.read_text() == "# keep\nqos=normal\nmail-user=new@example.edu\n"
    capsys.readouterr()
    cli("status")
    assert "new@example.edu" in capsys.readouterr().out
    cli("clear")
    assert path.read_text() == "# keep\nqos=normal\n"


def test_invalid_or_conflicting_settings_are_not_overwritten(cli, tmp_path):
    path = tmp_path / ".slurm/defaults"
    cli("set", "user@example.edu")
    for address in ["bad", "x@y,z@w", "x@y\nmail-type=BEGIN", "x@-x.edu"]:
        with pytest.raises(SystemExit):
            cli("set", address)
        assert path.read_text() == "mail-user=user@example.edu\n"
    scoped = "sbatch:*:mail-type=BEGIN\n"
    path.write_text(scoped)
    with pytest.raises(SystemExit):
        cli("clear")
    assert path.read_text() == scoped
    path.unlink()
    path.symlink_to("somewhere")
    with pytest.raises(SystemExit):
        cli("set", "user@example.edu")
    assert path.is_symlink()
