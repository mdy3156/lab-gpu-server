import os
import shlex
import tomllib
from pathlib import Path

from batchspawner import SlurmSpawner
from batchspawner.api import BatchSpawnerAPIHandler
from jupyterhub.apihandlers import default_handlers
from tornado.web import HTTPError

c = get_config()  # noqa: F821
BASE_DIR = Path("/opt/lab-server")
CONFIG_PATH = Path(os.environ.get("LAB_SERVER_CONFIG", BASE_DIR / "config/lab-server.toml"))
with CONFIG_PATH.open("rb") as config_file:
    settings = tomllib.load(config_file)

hub = settings["jupyterhub"]
runtime = settings["runtime"]
slurm = settings["slurm"]
if "profiles" in settings:
    raise ValueError(f"Migrate [[profiles]] in {CONFIG_PATH} to the per-GPU [slurm] settings before starting the Hub.")


def integer(section, key, minimum):
    value = section[key]
    if type(value) is not int or value < minimum:
        raise ValueError(f"{CONFIG_PATH}: {key} must be an integer >= {minimum}")
    return value


# The single-user process only registers its listening port. Limit the fields
# accepted by the upstream BatchSpawner 1.3 callback before it sets attributes.
class PortRegistration(BatchSpawnerAPIHandler):
    def get_json_body(self):
        if not self.get_auth_token():
            raise HTTPError(403, "A single-user server token is required")
        data = super().get_json_body()
        if not isinstance(data, dict) or data.keys() != {"port"}:
            raise HTTPError(400, "Expected a port registration")
        port = data["port"]
        if type(port) is not int or not 1024 <= port <= 65535:
            raise HTTPError(400, "Invalid single-user port")
        return data


for index, (pattern, handler, *_) in enumerate(default_handlers):
    if pattern == "/api/batchspawner":
        default_handlers[index] = (pattern, PortRegistration)
        break
else:
    raise RuntimeError("BatchSpawner port callback was not registered")


for key in ("bind_url", "hub_bind_url", "hub_connect_url"):
    value = os.environ.get(f"LAB_SERVER_JUPYTERHUB_{key.upper()}", hub.get(key))
    if value:
        setattr(c.JupyterHub, key, value)

c.JupyterHub.cookie_secret_file = str(BASE_DIR / "state/jupyterhub_cookie_secret")
c.JupyterHub.db_url = f"sqlite:///{BASE_DIR}/state/jupyterhub.sqlite"
c.JupyterHub.authenticator_class = "jupyterhub.auth.PAMAuthenticator"
c.Authenticator.allow_all = True
c.PAMAuthenticator.admin_groups = {"sudo"}

c.JupyterHub.spawner_class = SlurmSpawner
c.Spawner.default_url = hub["default_url"]
c.Spawner.start_timeout = hub["start_timeout"]
c.Spawner.http_timeout = hub["http_timeout"]
c.Spawner.cmd = [str(BASE_DIR / "venv/bin/jupyterhub-singleuser")]
c.SlurmSpawner.batchspawner_singleuser_cmd = str(BASE_DIR / "venv/bin/batchspawner-singleuser")
# Ubuntu's sudo-rs ignores -E. Preserve the single-user environment only for submission.
c.SlurmSpawner.exec_prefix = "/usr/bin/sudo -n -u {username}"
c.SlurmSpawner.batch_submit_cmd = "--preserve-env={keepvars} -- /usr/bin/sbatch --parsable"

idle_timeout = integer(hub, "idle_timeout_seconds", 0)
if idle_timeout:
    # Preserve executing kernels and open terminals even after the browser disconnects.
    c.Spawner.args = [
        f"--ServerApp.shutdown_no_activity_timeout={idle_timeout}",
        f"--MappingKernelManager.cull_idle_timeout={idle_timeout}",
        "--MappingKernelManager.cull_busy=False",
        "--MappingKernelManager.cull_connected=False",
        "--TerminalManager.cull_inactive_timeout=0",
    ]

cpus_per_gpu = integer(slurm, "cpus_per_gpu", 1)
memory_gib_per_gpu = integer(slurm, "memory_gib_per_gpu", 1)
gpu_gres = "gpu:" + (slurm["gres_type"] + ":" if slurm.get("gres_type") else "")
profile_sizes = {f"gpu-{n}": n for n in (1, 2, 3)}
choices = "".join(
    f'<option value="{key}">GPU × {n} ({cpus_per_gpu * n} CPU, {memory_gib_per_gpu * n} GiB)</option>'
    for key, n in profile_sizes.items()
)
c.Spawner.options_form = (
    '<label for="profile">Slurm job profile</label>'
    f'<select class="form-control" id="profile" name="profile" required>{choices}</select>'
    '<label><input type="checkbox" name="notify_end" value="yes"> '
    'このセッションの終了時にメールを受け取る</label>'
    '<p>通知先は事前にターミナルで <code>slurm-mail set</code> を実行して登録してください。</p>'
)


def options_from_form(form):
    values = form.get("profile", [])
    if len(values) != 1:
        raise ValueError("Choose one GPU profile")
    return {"profile": values[0], "notify_end": form.get("notify_end") == ["yes"]}


def apply_profile(spawner, options):
    key = options.get("profile", "gpu-1")
    if options.keys() - {"profile", "notify_end"} or not isinstance(key, str) or key not in profile_sizes:
        raise ValueError("Choose an available GPU profile")
    if not isinstance(options.get("notify_end", False), bool):
        raise ValueError("Expected a boolean notification preference")
    size = profile_sizes[key]
    spawner.req_gres = f"{gpu_gres}{size}"
    spawner.req_memory = f"{memory_gib_per_gpu * size}G"
    spawner.req_nprocs = str(cpus_per_gpu * size)


c.Spawner.options_from_form = options_from_form
c.Spawner.apply_user_options = apply_profile
c.SlurmSpawner.req_partition = slurm.get("partition", "")
c.SlurmSpawner.req_account = slurm.get("account", "")

# Keep site settings in TOML. BatchSpawner renders the remaining Jinja variables
# (homedir, keepvars, resource requests, cmd) for each Linux user at submission.
directives = [
    f"#SBATCH --{name}={slurm[key]}"
    for name, key in (
        ("job-name", "job_name"), ("output", "log_path"), ("chdir", "working_directory"),
        ("nodes", "nodes"), ("ntasks", "ntasks"), ("export", "export"),
    )
]
if slurm["get_user_env"]:
    directives.append("#SBATCH --get-user-env")

job_environment = {
    "LAB_SERVER_PATH_PREFIX": ":".join(runtime["path_entries"]),
    "LAB_SERVER_USER_VENV": runtime["user_venv"],
    "LAB_SERVER_USER_VENV_PYTHON": runtime["user_venv_python"],
    "LAB_SERVER_USER_KERNEL_NAME": runtime["kernel_name"],
    "LAB_SERVER_USER_KERNEL_DISPLAY_NAME": runtime["kernel_display_name"],
}
exports = [f"export {key}={shlex.quote(value)}" for key, value in job_environment.items()]
exports.append('export PATH="${LAB_SERVER_PATH_PREFIX}:${PATH}"')
if runtime["ensure_user_venv"]:
    exports.extend([
        'if /opt/lab-server/bin/ensure-user-venv; then',
        '  export PATH="${LAB_SERVER_USER_VENV}/bin:${PATH}"',
        'else',
        '  echo "Failed to prepare user venv; using managed Jupyter runtime" >&2',
        'fi',
    ])
if runtime["terminal_shell_wrapper"]:
    exports.extend([
        'export LAB_SERVER_REAL_SHELL="${SHELL:-$(getent passwd "${USER}" | cut -d: -f7)}"',
        f'export SHELL={shlex.quote(runtime["terminal_shell_wrapper"])}',
    ])

c.SlurmSpawner.batch_script = "\n".join([
    "#!/bin/bash",
    *directives,
    "#SBATCH --qos=normal",
    "#SBATCH --mail-type={{ 'END' if notify_end else 'NONE' }}",
    "#SBATCH --cpus-per-task={{nprocs}}",
    "#SBATCH --gres={{gres}}",
    "#SBATCH --mem={{memory}}",
    "{% if partition %}#SBATCH --partition={{partition}}\n{% endif %}"
    "{% if account %}#SBATCH --account={{account}}\n{% endif %}",
    "set -euo pipefail",
    *exports,
    "{{prologue}}",
    "srun --cpus-per-task={{nprocs}} --export=ALL {{cmd}}",
    "{{epilogue}}",
    "",
])
