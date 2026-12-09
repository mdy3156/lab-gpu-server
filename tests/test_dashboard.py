import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class DashboardTest(unittest.TestCase):
    @unittest.skipUnless(shutil.which("aha"), "install aha to test the status renderer")
    def test_render_and_accounting_outage(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            gres = root / "gres.conf"
            gres.write_text("".join(f"NodeName=lab Name=gpu File=/dev/nvidia{i}\n" for i in (2, 5, 9)))
            cards = "".join(f"<gpu><minor_number>{i}</minor_number><uuid>GPU-{i}</uuid>"
                            "<utilization><gpu_util>0 %</gpu_util></utilization></gpu>" for i in (5, 9, 2))
            fixtures = {
                "sinfo": "headings\nlab mixed 1/2/0/3 32 16 gpu:3 gpu:1(IDX:2)",
                "mpstat": "Average: all 10.00 0.00 10.00 3.00 0.00 0.00 2.00 0.00 0.00 75.00",
                "nvidia-smi": f"<nvidia_smi_log>{cards}</nvidia_smi_log>",
                "squeue": "test-user RUNNING normal",
                "sacct": "test-user <lab> COMPLETED",
            }
            for name, output in fixtures.items():
                command = root / name
                command.write_text(f"#!/bin/sh\necho '{output}'\n")
                command.chmod(0o755)
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", RUNTIME_DIRECTORY=directory,
                       SLURM_CONF=str(root / "slurm.conf"))
            script = ROOT / "scripts" / "render-status.sh"
            subprocess.run(["bash", script], env=env, check=True)
            snapshot = root / "index.html"
            html = snapshot.read_text()
            for expected in ("IDX:2", "20.0%", "RUNNING normal", "&lt;lab&gt;"):
                self.assertIn(expected, html)
            self.assertRegex(html, r"2 +allocated +/dev/nvidia9 +0 % .*GPU-9")
            self.assertRegex(html, r"1 +unallocated +/dev/nvidia5 ")
            self.assertNotIn("<lab>", html)
            self.assertEqual(snapshot.stat().st_mode & 0o777, 0o640)
            (root / "sinfo").write_text("#!/bin/sh\necho 'headings\nlab mixed 1/2/0/3 32 16 gpu:3 gpu:1'\n")
            jobs = {"jobs": [{"nodes": "lab", "job_state": ["RUNNING"], "gres_detail": ["gpu:1(IDX:1)"]}]}
            detail = root / "scontrol"
            detail.write_text(f"#!/bin/sh\necho '{json.dumps(jobs)}'\n")
            detail.chmod(0o755)
            subprocess.run(["bash", script], env=env, check=True)
            self.assertRegex(snapshot.read_text(), r"1 +allocated +/dev/nvidia5 ")
            gres.write_text("AutoDetect=nvml\n")
            subprocess.run(["bash", script], env=env, check=True)
            self.assertRegex(snapshot.read_text(), r"\? +unknown +/dev/nvidia9 ")
            (root / "sacct").write_text("#!/bin/sh\nexit 1\n")
            self.assertNotEqual(subprocess.run(["bash", script], env=env).returncode, 0)
            self.assertFalse(snapshot.exists())
