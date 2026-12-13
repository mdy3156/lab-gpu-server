import subprocess
import sys
import tempfile
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/migrate-hub-config.py"
CURRENT = (ROOT / "config/lab-server.toml").read_text()
LEGACY = '''# Site configuration
[jupyterhub]  # Keep local settings
admin_users = ["sato"]
bind_url = "http://127.0.0.1:9000"

[runtime]
user_venv = "{{homedir}}/.local/lab-venv"

[slurm]
job_name = "lab-notebook"

[[profiles]]
key = "old-cpu"
partition = "cpu"
cpus = "4"

[[profiles]]
key = "old-gpu"
gres = "gpu:3090:1"
partition = "compute"
options = ["--account=vision", "--qos=normal"]

# Lab inventory, preserved
[lab]
note = """
[[profiles]]
[slurm]
"""
'''


class HubMigrationTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.live = Path(temp.name) / "live.toml"
        self.candidate = Path(temp.name) / "candidate.toml"

    def migrate(self, source):
        self.live.write_bytes(source.encode())
        completed = subprocess.run([sys.executable, str(SCRIPT), str(self.live), str(self.candidate)],
                                   capture_output=True, text=True)
        self.assertEqual(self.live.read_bytes(), source.encode())
        return completed

    def test_custom_login_requires_review(self):
        for setting in ('allow_all = false', 'authenticator_class = "custom"'):
            result = self.migrate(CURRENT.replace("[jupyterhub]", "[jupyterhub]\n" + setting))
            self.assertEqual(result.returncode, 2)
            self.assertIn("PAM", result.stderr)
            self.candidate.unlink()

    def test_legacy_custom_settings_and_comments(self):
        result = self.migrate(LEGACY)
        self.assertEqual(result.returncode, 0, result.stderr)
        candidate = self.candidate.read_text()
        migrated = tomllib.loads(candidate)
        self.assertNotIn("profiles", migrated)
        self.assertEqual(migrated["jupyterhub"]["admin_users"], ["sato"])
        self.assertEqual(migrated["runtime"]["user_venv"], "{{homedir}}/.local/lab-venv")
        self.assertEqual(migrated["slurm"]["job_name"], "lab-notebook")
        for key, value in {"gres_type": "3090", "partition": "compute", "account": "vision",
                           "cpus_per_gpu": 12, "memory_gib_per_gpu": 32}.items():
            self.assertEqual(migrated["slurm"][key], value)
        self.assertEqual(migrated["jupyterhub"]["idle_timeout_seconds"], 0)
        self.assertIn("# Lab inventory, preserved", candidate)
        self.assertIn("[jupyterhub]  # Keep local settings", candidate)
        self.assertEqual(migrated["lab"], tomllib.loads(LEGACY)["lab"])
        self.assertEqual(self.candidate.stat().st_mode & 0o777, 0o600)

    def test_modern_byte_for_byte_and_no_overwrite(self):
        source = CURRENT.replace("\n", "\r\n")
        result = self.migrate(source)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.candidate.read_bytes(), source.encode())
        self.assertEqual(self.migrate(LEGACY).returncode, 1)
        self.assertEqual(self.candidate.read_bytes(), source.encode())

    def test_ambiguous_and_unsupported_policy_needs_review(self):
        source = LEGACY + '''
[[profiles]]
gres = "gpu:a100:2"
options = ["-plab", "-A vision", "--constraint=nvlink"]
srun = ""
'''
        result = self.migrate(source)
        self.assertEqual(result.returncode, 2, result.stderr)
        for detail in ("disagree on [slurm] gres_type", "disagree on [slurm] partition",
                       "custom srun", "--constraint"):
            self.assertIn(detail, result.stderr)
        candidate = self.candidate.read_text()
        self.assertIn("# options =", candidate)
        self.assertEqual(tomllib.loads(candidate)["slurm"]["account"], "vision")

    def test_malformed_or_linked_output(self):
        result = self.migrate("[jupyterhub")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertFalse(self.candidate.exists())
        self.candidate.symlink_to(self.live)
        self.assertEqual(self.migrate(LEGACY).returncode, 1)
        self.assertEqual(self.live.read_text(), LEGACY)
