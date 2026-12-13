import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location(
    "sync_users", Path(__file__).resolve().parents[1] / "scripts/sync-slurm-users.py"
)
users = importlib.util.module_from_spec(spec)
spec.loader.exec_module(users)
CONFIG = """ClusterName = lab-gpu-server
AccountingStorageType = accounting_storage/slurmdbd
AccountingStorageHost = localhost
"""


class SlurmUsersTest(unittest.TestCase):
    def test_local_interactive_and_unambiguous(self):
        with tempfile.TemporaryDirectory() as tmp:
            etc = Path(tmp)
            (etc / "login.defs").write_text("UID_MIN 1000\nUID_MAX 60000\n")
            (etc / "shells").write_text("/bin/sh\n/bin/bash # default\n/bin/false\n/usr/sbin/nologin\n")
            (etc / "passwd").write_text("""root:x:0:0::/:/bin/bash
system:x:999:1::/:/bin/bash
admin-student:x:1000:1::/:/bin/bash
sakurai:x:60000:1::/:
extra:x:60001:1::/:/bin/sh
daemon1:x:1001:1::/:/usr/sbin/nologin
daemon2:x:1002:1::/:/bin/false
custom:x:1003:1::/:/bin/other
alice:x:1004:1::/:/bin/sh
Alice:x:1005:1::/:/bin/sh
bob:x:1006:1::/:/bin/sh
alias:x:1006:1::/:/bin/sh
bad,name:x:1007:1::/:/bin/sh
""")
            self.assertEqual(list(users.logins(etc)), ["admin-student", "sakurai"])

    @patch.object(subprocess, "run")
    @patch.object(subprocess, "check_output")
    def test_preserve_memberships_and_continue_after_failure(self, query, run):
        query.side_effect = [CONFIG, "lab|\nlab|sakurai\nother|existing\n"]
        run.side_effect = [subprocess.CompletedProcess([], rc) for rc in (1, 0)]
        with self.assertRaisesRegex(SystemExit, "alice"):
            users.sync(["alice", "existing", "sakurai", "zoe"], "lab")
        self.assertEqual([call.args[0] for call in run.call_args_list], [
            ["/usr/bin/sacctmgr", "-nP", "-i", "add", "user", f"Name={name}",
             "Cluster=lab-gpu-server", "Account=lab"] for name in ("alice", "zoe")
        ])

    @patch.object(subprocess, "run")
    @patch.object(subprocess, "check_output")
    def test_refuse_remote_or_missing_account(self, query, run):
        for config in (CONFIG.replace("localhost", "remote.invalid"), CONFIG):
            query.side_effect = [config, "other|\n"]
            with self.assertRaises(SystemExit):
                users.sync(["alice"], "lab")
        run.assert_not_called()
