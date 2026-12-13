import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


CHECK = Path(__file__).resolve().parents[1] / "scripts/check-slurm-installation.sh"


class SlurmInstallationTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.bin = Path(temp.name)
        for tool in ("awk", "realpath"):
            (self.bin / tool).symlink_to(shutil.which(tool))
        systemctl = self.bin / "systemctl"
        systemctl.write_text("""#!/bin/sh
case "$1" in
    show) if [ "$5" = slurmctld.service ]; then echo "$EXEC_START"
          else echo "{ path=/usr/sbin/${5%.service} ; }"
          fi ;;
    is-active) exit 3 ;;
    *) exit 99 ;;
esac
""")
        systemctl.chmod(0o755)

    def check(self, executable="/usr/sbin/slurmctld", conf="/etc/slurm/slurm.conf"):
        start = f"{{ path={executable} ; argv[]={executable} -D ; }}" if executable else ""
        env = dict(os.environ, PATH=str(self.bin), EXEC_START=start, SLURM_CONF=conf)
        return subprocess.run(["/bin/bash", CHECK], env=env, capture_output=True, text=True)

    def test_native_units(self):
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_missing_controller_unit(self):
        result = self.check(None)
        self.assertEqual(result.returncode, 1)
        self.assertIn("slurmctld.service", result.stderr)

    def test_old_controller_unit_and_shadowed_client(self):
        client = self.bin / "scontrol"
        client.write_text("#!/bin/sh\nexit 99\n")
        client.chmod(0o755)
        result = self.check("/opt/slurm/22.05.2/sbin/slurmctld")
        self.assertEqual(result.returncode, 1)
        self.assertIn(str(client), result.stderr)
        self.assertIn("/opt/slurm/22.05.2/sbin/slurmctld", result.stderr)

    def test_alternate_config(self):
        result = self.check(conf="/opt/slurm/22.05.2/etc/slurm.conf")
        self.assertEqual(result.returncode, 1)
        self.assertIn("/opt/slurm/22.05.2/etc/slurm.conf", result.stderr)
