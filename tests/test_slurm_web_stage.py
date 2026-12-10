import os
import subprocess
import tempfile
import unittest
from pathlib import Path


class SlurmWebStageTest(unittest.TestCase):
    def test_render_without_overwriting_existing_candidate(self):
        script = Path(__file__).resolve().parents[1] / "scripts/stage-slurm-web.sh"
        with tempfile.TemporaryDirectory() as directory:
            dest = Path(directory) / "candidate"
            env = dict(os.environ, LAB_SERVER_NAME="lab.example.edu",
                       LAB_SERVER_TLS_CERT="/etc/ssl/test/fullchain.pem",
                       LAB_SERVER_TLS_KEY="/etc/ssl/test/privkey.pem")
            subprocess.run([script, dest], env=env, check=True)
            self.assertIn("https://lab.example.edu/hub/status", (dest / "gateway.ini").read_text())
            vhost = (dest / "lab-slurm-web.conf").read_text()
            self.assertIn("map $http_authorization $lab_status_bearer", vhost)
            self.assertNotIn("listen ", vhost)
            self.assertNotIn("__LAB_STATUS_ACL__", vhost)
            (dest / "policy.ini").write_text("local policy")
            self.assertNotEqual(subprocess.run([script, dest], env=env, capture_output=True).returncode, 0)
            self.assertEqual((dest / "policy.ini").read_text(), "local policy")
