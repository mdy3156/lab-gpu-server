"""Exercise the public entry point without invoking a privileged installer."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class LauncherTest(unittest.TestCase):
    def test_update_local_and_preserve_uncommitted_work(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            upstream, checkout = root / "upstream", root / "checkout"
            upstream.mkdir()
            git = ["git", "-c", "user.name=Lab", "-c", "user.email=lab@example.org"]
            def run_git(cwd, *args):
                subprocess.run(git + list(args), cwd=cwd, check=True, capture_output=True)

            run_git(upstream, "init", "-b", "main")
            shutil.copy(Path(__file__).resolve().parents[1] / "setup.sh", upstream)
            (upstream / "scripts").mkdir()
            stage = upstream / "scripts/setup-server.sh"
            stage.write_text('echo first > "$RESULT"\n')
            run_git(upstream, "add", ".")
            run_git(upstream, "commit", "-m", "first")
            run_git(root, "clone", str(upstream), str(checkout))
            stage.write_text('echo second > "$RESULT"\n')
            run_git(upstream, "commit", "-am", "second")

            sudo = root / "sudo"
            sudo.write_text('#!/bin/sh\n[ "$1" = -- ] && shift\nexec "$@"\n')
            sudo.chmod(0o755)
            result = root / "result"
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", RESULT=str(result))
            def launch(*args):
                return subprocess.run(["./setup.sh", *args], cwd=checkout, env=env, capture_output=True)

            self.assertEqual(launch("--local").returncode, 0)
            self.assertEqual(result.read_text().strip(), "first")
            self.assertEqual(launch().returncode, 0)
            self.assertEqual(result.read_text().strip(), "second")
            result.unlink()
            (checkout / "local-edits").touch()
            self.assertNotEqual(launch().returncode, 0)
            (checkout / "local-edits").unlink()
            run_git(checkout, "switch", "-c", "work")
            self.assertNotEqual(launch().returncode, 0)
            self.assertFalse(result.exists())
