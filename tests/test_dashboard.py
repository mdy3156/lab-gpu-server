import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class DashboardTest(unittest.TestCase):
    def test_ssd_io_and_virtual_devices(self):
        sys.path.insert(0, str(ROOT / "scripts"))
        try:
            from render_status import ssd_usage
        finally:
            sys.path.pop(0)
        with tempfile.TemporaryDirectory() as directory:
            devices = Path(directory)
            rows = []
            for dev, rotational in (("nvme0n1", "0"), ("sda", "1"), ("loop0", "0")):
                queue = devices / dev / "queue"
                queue.mkdir(parents=True)
                (queue / "rotational").write_text(rotational)
                rows.append({"disk_device": dev, "util": 23.1})
            self.assertEqual(list(ssd_usage(rows, devices)), [("nvme0n1", 23.1)])

    def test_resource_only_render_and_collection_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            gres = root / "gres.conf"
            gres.write_text("".join(f"NodeName=lab Name=gpu File=/dev/nvidia{i}\n" for i in (2, 5, 9)))
            cards = "".join(f"<gpu><minor_number>{i}</minor_number><uuid>GPU-{i}</uuid>"
                            "<utilization><gpu_util>0 %</gpu_util></utilization>"
                            "<fb_memory_usage><used>512 MiB</used><total>2048 MiB</total>"
                            "</fb_memory_usage></gpu>" for i in (5, 9, 2))
            fixtures = {
                "sinfo": "headings\nlab mixed 1/2/0/3 32 16 gpu:3 gpu:1(IDX:2)",
                "mpstat": "Average: all 10.00 0.00 10.00 3.00 0.00 0.00 2.00 0.00 0.00 75.00",
                "nvidia-smi": f"<nvidia_smi_log>{cards}</nvidia_smi_log>",
                "iostat": '{"sysstat":{"hosts":[{"statistics":[{"disk":[]}]}]}}',
                "df": "header\n/dev/nvme0n1p2 10737418240 5368709120 50% /home",
            }
            for name, output in fixtures.items():
                command = root / name
                command.write_text(f"#!/bin/sh\necho '{output}'\n")
                command.chmod(0o755)
            for name in ("sacct", "squeue"):
                command = root / name
                command.write_text("#!/bin/sh\ntouch \"$RUNTIME_DIRECTORY/job-query-called\"\n"
                                   "echo 'test-user 987654321 secret-job COMPLETED'\nexit 1\n")
                command.chmod(0o755)
            detail = root / "scontrol"
            jobs = {"jobs": [{"nodes": "lab", "job_state": ["RUNNING"],
                              "gres_detail": ["gpu:1(IDX:1)"], "user_name": "test-user",
                              "job_id": 987654321, "name": "secret-job"}]}
            detail.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "$RUNTIME_DIRECTORY/scontrol-called"\n'
                              f"echo '{json.dumps(jobs)}'\n")
            detail.chmod(0o755)
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", RUNTIME_DIRECTORY=directory,
                       SLURM_CONF=str(root / "slurm.conf"))
            script = ROOT / "scripts" / "render-status.sh"
            legacy = root / "index.html"
            legacy.write_text("stale legacy job report")
            subprocess.run(["bash", script], env=env, check=True)
            snapshot = root / "resources/index.html"
            html = snapshot.read_text()
            for expected in ('href="/status/lab-gpu-server/jobs"', "CPU 割り当て", "RAM 割り当て",
                             "RAM 使用中", "20.0%", "50.0%", "/home 容量", "1 / 3 GPU",
                             "512 / 2,048 MiB", "SSD I/O 稼働率"):
                self.assertIn(expected, html)
            for forbidden in ("test-user", "secret-job", "987654321", "COMPLETED", "stale legacy job report"):
                self.assertNotIn(forbidden, html)
            self.assertFalse(legacy.exists())
            self.assertFalse((root / "scontrol-called").exists())
            self.assertRegex(html, r"GPU 2 · 割り当て済み.*?/dev/nvidia9")
            self.assertRegex(html, r"GPU 1 · 未割り当て.*?/dev/nvidia5")
            self.assertEqual(snapshot.stat().st_mode & 0o777, 0o640)
            self.assertEqual(snapshot.parent.stat().st_mode & 0o777, 0o750)
            (root / "sinfo").write_text("#!/bin/sh\necho 'headings\nlab mixed 1/2/0/3 32 16 gpu:3 gpu:1'\n")
            snapshot.unlink()
            sensitive = root / "private.html"
            sensitive.write_text("private job report")
            snapshot.symlink_to(sensitive)
            subprocess.run(["bash", script], env=env, check=True)
            self.assertFalse(snapshot.is_symlink())
            self.assertEqual(sensitive.read_text(), "private job report")
            html = snapshot.read_text()
            self.assertIn("1 / 3 GPU", html)
            self.assertRegex(html, r"GPU 1 · 割り当て済み.*?/dev/nvidia5")
            self.assertRegex(html, r"GPU 2 · 未割り当て.*?/dev/nvidia9")
            for forbidden in ("test-user", "secret-job", "987654321", "RUNNING", "gres_detail"):
                self.assertNotIn(forbidden, html)
            self.assertEqual((root / "scontrol-called").read_text(), "--details --json show jobs\n")
            for fallback in ("exit 1", "echo 'not JSON'", "echo '{\"jobs\":[]}'"):
                detail.write_text(f"#!/bin/sh\n{fallback}\n")
                subprocess.run(["bash", script], env=env, check=True)
                self.assertIn("1 / 3 GPU", snapshot.read_text())
                self.assertRegex(snapshot.read_text(), r"GPU 1 · 割り当て不明.*?/dev/nvidia5")
            gres.write_text("AutoDetect=nvml\n")
            subprocess.run(["bash", script], env=env, check=True)
            self.assertRegex(snapshot.read_text(), r"GPU \? · 割り当て不明.*?/dev/nvidia9")
            (root / "iostat").write_text("#!/bin/sh\nexit 1\n")
            self.assertNotEqual(subprocess.run(["bash", script], env=env, capture_output=True).returncode, 0)
            self.assertFalse(snapshot.exists())
            self.assertEqual(list(snapshot.parent.iterdir()), [])
            self.assertFalse((root / "job-query-called").exists())

    def test_rejects_symlink_snapshot_directory(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / "private"
            target.mkdir(mode=0o750)
            sensitive = target / "index.html"
            sensitive.write_text("private job report")
            (root / "resources").symlink_to(target, target_is_directory=True)
            env = dict(os.environ, RUNTIME_DIRECTORY=directory)
            script = ROOT / "scripts" / "render-status.sh"
            self.assertNotEqual(subprocess.run(["bash", script], env=env, capture_output=True).returncode, 0)
            self.assertEqual(sensitive.read_text(), "private job report")
