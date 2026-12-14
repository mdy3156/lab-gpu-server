import asyncio
import json
import os
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock, patch

from batchspawner import SlurmSpawner
from batchspawner.api import BatchSpawnerAPIHandler
from jupyter_server.serverapp import ServerApp
from jupyter_server.services.kernels.kernelmanager import MappingKernelManager
from jupyter_server_terminals.app import TerminalsExtensionApp
from jupyterhub.apihandlers import default_handlers
from jupyterhub.auth import PAMAuthenticator
from tornado.web import HTTPError
from traitlets.config import Config

ROOT = Path(__file__).resolve().parents[1]
TOML = ROOT / "config/lab-server.toml"


def load_config(path=TOML):
    config = Config()
    with patch.dict(os.environ, LAB_SERVER_CONFIG=str(path)):
        runpy.run_path(str(ROOT / "config/jupyterhub_config.py"), {"get_config": lambda: config})
    return config


class HubTests(unittest.TestCase):
    def test_linux_admin_group(self):
        config = load_config()
        self.assertTrue(config.Authenticator.allow_all)
        auth = PAMAuthenticator(config=config)
        self.assertEqual(auth.admin_groups, {"sudo"})
        self.assertFalse(auth.admin_users)

        async def check_groups():
            with (patch.object(auth, "_getgrnam", return_value=SimpleNamespace(gr_gid=27)),
                  patch.object(auth, "_getpwnam", return_value=SimpleNamespace(pw_gid=1001)),
                  patch.object(auth, "_getgrouplist", side_effect=[[1001, 27], [1001]])):
                self.assertTrue(await auth.is_admin(None, {"name": "student"}))
                self.assertFalse(await auth.is_admin(None, {"name": "student"}))

        asyncio.run(check_groups())

    def test_actual_batchspawner_submission(self):
        config = load_config()
        self.assertEqual(config.JupyterHub.authenticator_class, "jupyterhub.auth.PAMAuthenticator")
        self.assertIs(config.JupyterHub.spawner_class, SlurmSpawner)
        spawner = SlurmSpawner(config=config, req_username="student",
                               req_homedir="/home/student", req_keepvars="USER,HOME,JUPYTERHUB_API_TOKEN")
        self.assertEqual(spawner.options_form.count("<option "), 3)
        self.assertIn('type="checkbox" name="notify_end" value="yes"', spawner.options_form)
        self.assertIn("~/.forward", spawner.options_form)
        self.assertEqual(spawner.args, [])
        for count in (1, 2, 3):
            form = {"profile": [f"gpu-{count}"], "_xsrf": ["form-token"]}
            if count == 2:
                form["notify_end"] = ["yes"]
            spawner.user_options = spawner.run_options_from_form(form)
            asyncio.run(spawner._run_apply_user_options(spawner.user_options))
            with patch.object(spawner, "run_command", return_value="11") as submit, \
                    patch.object(spawner, "get_env", return_value={}):
                asyncio.run(spawner.submit_batch_script())
            self.assertEqual(submit.call_args.args, (
                "/usr/bin/sudo -n -u student --preserve-env=USER,HOME,JUPYTERHUB_API_TOKEN "
                "-- /usr/bin/sbatch --parsable",
            ))
            script = submit.call_args.kwargs["input"]
            self.assertIn("#SBATCH --get-user-env\n", script)
            self.assertIn("#SBATCH --mail-type=" + ("END" if count == 2 else "NONE") + "\n", script)
            self.assertNotIn("--mail-user", script)
            self.assertIn("#SBATCH --export=USER,HOME,JUPYTERHUB_API_TOKEN\n", script)
            for line in (f"--cpus-per-task={12 * count}", f"--mem={32 * count}G",
                         f"--gres=gpu:{count}", "--qos=normal", "--chdir=/home/student"):
                self.assertIn(f"#SBATCH {line}\n", script)
            self.assertIn("/home/student/.venvs/jupyter-default", script)
            self.assertIn(f"srun --cpus-per-task={12 * count} --export=ALL "
                          "/opt/lab-server/venv/bin/batchspawner-singleuser", script)
            subprocess.run(["bash", "-n"], input=script, text=True, check=True)
        for options in ({"profile": "gpu-4"}, {"profile": []}, {"memory": "2G"},
                        {"notify_end": "BEGIN"}, {"mail_user": "other@example.org"}):
            with self.assertRaises(HTTPError):
                asyncio.run(spawner._run_apply_user_options(options))

    def test_site_config_and_idle(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "lab.toml"
            path.write_text(TOML.read_text().replace("memory_gib_per_gpu = 32", "memory_gib_per_gpu = 16")
                            .replace("idle_timeout_seconds = 0", "idle_timeout_seconds = 3600"))
            spawner = SlurmSpawner(config=load_config(path))
            asyncio.run(spawner._run_apply_user_options({}))
            self.assertEqual((spawner.req_memory, spawner.req_gres), ("16G", "gpu:1"))
            server = ServerApp()
            server.parse_command_line(spawner.args)
            self.assertEqual(server.shutdown_no_activity_timeout, 3600)
            path.write_text(path.read_text() + "\n[[profiles]]\n")
            with self.assertRaisesRegex(ValueError, "Migrate"):
                load_config(path)

    def test_upstream_idle_decisions(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "lab.toml"
            path.write_text(TOML.read_text().replace("idle_timeout_seconds = 0", "idle_timeout_seconds = 3600"))
            server = ServerApp()
            server.parse_command_line(SlurmSpawner(config=load_config(path)).args)

        stale = datetime.now(timezone.utc) - timedelta(hours=2)
        kernels = server.kernel_manager = MappingKernelManager(parent=server)
        self.assertEqual(kernels.cull_idle_timeout, 3600)
        kernel = SimpleNamespace(kernel_name="python3", last_activity=stale,
                                 kernel_spec=SimpleNamespace(metadata={}))
        kernels._kernels["notebook"] = kernel
        with patch.object(kernels, "shutdown_kernel", new_callable=AsyncMock) as stop_kernel:
            for state, connections, should_stop in (
                ("busy", 0, False), ("idle", 1, False), ("idle", 0, True),
            ):
                kernel.execution_state = state
                kernels._kernel_connections["notebook"] = connections
                asyncio.run(kernels.cull_kernel_if_idle("notebook"))
                self.assertEqual(stop_kernel.called, should_stop)
                stop_kernel.reset_mock()

        terminals = TerminalsExtensionApp()
        terminals.terminals_available = True
        terminals.terminal_manager = terminals.terminal_manager_class(parent=server, shell_command=["bash"])
        self.assertEqual(terminals.terminal_manager.cull_inactive_timeout, 0)
        server.extension_manager = SimpleNamespace(any_activity=terminals.current_activity)
        server.web_app = SimpleNamespace(last_activity=lambda: stale)
        server.stop = Mock()
        server.shutdown_no_activity()
        server.stop.assert_not_called()  # Kernel present
        kernels._kernels.clear()
        terminals.terminal_manager.terminals["terminal"] = object()
        server.shutdown_no_activity()
        server.stop.assert_not_called()  # Terminal present
        terminals.terminal_manager.terminals.clear()
        server.shutdown_no_activity()
        server.stop.assert_called_once()

    def test_callback_only_accepts_port(self):
        load_config()
        handler = dict(default_handlers)["/api/batchspawner"]
        self.assertIsNot(handler, BatchSpawnerAPIHandler)
        request = object.__new__(handler)
        request.request = SimpleNamespace(headers={})
        with self.assertRaises(HTTPError) as denied:
            request.get_json_body()
        self.assertEqual(denied.exception.status_code, 403)
        request.request.headers["Authorization"] = "token fixture"
        for body in ({"port": 14261}, {}, {"port": 70000}, {"port": True}, {"extra": 1, "port": 10001}):
            with patch.object(BatchSpawnerAPIHandler, "get_json_body", return_value=body):
                if body == {"port": 14261}:
                    self.assertEqual(request.get_json_body(), body)
                else:
                    with self.assertRaises(HTTPError):
                        request.get_json_body()

    def test_preserve_user_kernel_and_venv(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            (base / "bin").mkdir()
            shutil.copy(ROOT / "bin/ensure-user-venv", base / "bin")
            (base / "venv").symlink_to(sys.prefix)
            home = base / "home"
            kernel = home / ".local/share/jupyter/kernels/python3/kernel.json"
            kernel.parent.mkdir(parents=True)
            custom = '{"display_name":"My Python", "argv":["python"]}'
            kernel.write_text(custom)
            env = dict(os.environ, HOME=str(home), LAB_SERVER_USER_VENV_PYTHON=sys.executable)
            command = [str(base / "bin/ensure-user-venv")]
            subprocess.run(command, env=env, check=True)
            self.assertEqual(kernel.read_text(), custom)
            marker = home / ".venvs/jupyter-default/custom"
            marker.touch()
            kernel.unlink()
            subprocess.run(command, env=env, check=True)
            self.assertTrue(marker.exists())
            self.assertEqual(json.loads(kernel.read_text())["argv"][0],
                             str(home / ".venvs/jupyter-default/bin/python"))
            # Preserve a pre-OS-upgrade venv whose Python symlink now resolves
            # to the new system interpreter, or no longer resolves at all.
            old = marker.parent / "pyvenv.cfg"
            old.write_text("version = 3.9.18\n")
            kernel.unlink()
            for broken in (False, True):
                if broken:
                    (marker.parent / "bin/python").unlink()
                self.assertNotEqual(subprocess.run(command, env=env, capture_output=True).returncode, 0)
                self.assertEqual(old.read_text(), "version = 3.9.18\n")
                self.assertTrue(marker.exists())
                self.assertFalse(kernel.exists())


if __name__ == "__main__":
    unittest.main()
