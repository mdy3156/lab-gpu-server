import json
import os
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]


def test_hardware_snapshot(tmp_path):
    cards = "".join(f"<gpu><minor_number>{i}</minor_number><uuid>private-{i}</uuid>"
                    "<product_name>NVIDIA RTX 6000 Ada Generation</product_name>"
                    "<utilization><gpu_util>0 %</gpu_util></utilization>"
                    "<fb_memory_usage><used>512 MiB</used><total>2048 MiB</total>"
                    "</fb_memory_usage></gpu>" for i in (5, 9, 2))
    for name, output in {
        "sinfo": "headings\nlab mixed 1/2/0/3 32 16 gpu:3 gpu:1(IDX:2)",
        "mpstat": "Average: all 10.00 0.00 10.00 3.00 0.00 0.00 2.00 0.00 0.00 75.00",
        "nvidia-smi": f"<nvidia_smi_log>{cards}</nvidia_smi_log>",
    }.items():
        command = tmp_path / name
        command.write_text(f"#!/bin/sh\necho '{output}'\n")
        command.chmod(0o755)
    env = dict(os.environ, PATH=f"{tmp_path}:{os.environ['PATH']}", RUNTIME_DIRECTORY=str(tmp_path))
    script = ROOT / "scripts/render-status.sh"
    legacy = tmp_path / "index.html"
    legacy.write_text("stale legacy job report")
    subprocess.run(["bash", script], env=env, check=True)
    snapshot = tmp_path / "resources/dashboard.json"
    data = json.loads(snapshot.read_text())
    assert set(data) == {"cpu", "ram", "free", "gpus", "updated"}
    assert data["free"] == {"cpu": 2, "gpu": 2, "ram": 16}
    assert data["cpu"] == 20
    assert data["gpus"] == [
        dict(index=i, model="NVIDIA RTX 6000 Ada Generation", load=0, used=512, total=2048)
        for i in range(3)
    ]
    assert not legacy.exists()
    assert snapshot.stat().st_mode & 0o777 == 0o640
    assert snapshot.parent.stat().st_mode & 0o777 == 0o750
    snapshot.unlink()
    private = tmp_path / "private"
    private.write_text("private")
    snapshot.symlink_to(private)
    (tmp_path / "sinfo").write_text("#!/bin/sh\necho 'header\nlab drained 0/0/3/3 32 0 gpu:3 gpu:0'\n")
    subprocess.run(["bash", script], env=env, check=True)
    assert not snapshot.is_symlink() and private.read_text() == "private"
    assert json.loads(snapshot.read_text())["free"] == {}
    (tmp_path / "nvidia-smi").write_text("#!/bin/sh\nexit 1\n")
    assert subprocess.run(["bash", script], env=env, capture_output=True).returncode != 0
    assert not snapshot.exists()
    assert not list(snapshot.parent.iterdir())


def test_rejects_symlink_snapshot_directory(tmp_path):
    target = tmp_path / "private"
    target.mkdir(mode=0o750)
    (tmp_path / "resources").symlink_to(target, target_is_directory=True)
    env = dict(os.environ, RUNTIME_DIRECTORY=str(tmp_path))
    assert subprocess.run(["bash", ROOT / "scripts/render-status.sh"], env=env, capture_output=True).returncode
    assert not list(target.iterdir())
