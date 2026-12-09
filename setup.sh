#!/usr/bin/env bash
set -euo pipefail
umask 022

INSTALL_DIR="/opt/lab-server"
SERVICE_LINK="/etc/systemd/system/jupyterhub.service"

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: setup.sh must be run as root. Use: sudo bash setup.sh" >&2
  exit 1
fi

SOURCE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

sync_to_install_dir() {
  if [[ "${SOURCE_DIR}" == "${INSTALL_DIR}" ]]; then
    echo "==> Running from ${INSTALL_DIR}; no repository sync needed"
    return
  fi

  echo "==> Syncing repository from ${SOURCE_DIR} to ${INSTALL_DIR}"
  install -d -m 0755 "${INSTALL_DIR}"

  local -a exclude_config=()
  if [[ -e "${INSTALL_DIR}/config/lab-server.toml" ]]; then
    exclude_config=(--exclude=config/lab-server.toml)
    echo "Keeping installed lab-server.toml. Compare it with ${SOURCE_DIR}/config/lab-server.toml."
  fi
  tar "${exclude_config[@]}" --exclude='config/*.local.toml' --exclude=config/jupyterhub.env \
    --exclude=__pycache__ --exclude='*.pyc' -C "${SOURCE_DIR}" -cf - \
    bin config docs nginx scripts slurm slurm-web systemd README.md requirements.txt setup.sh |
    tar --no-same-owner --no-same-permissions -C "${INSTALL_DIR}" -xf -
}

if [[ ! -f "${SOURCE_DIR}/requirements.txt" || ! -f "${SOURCE_DIR}/config/jupyterhub_config.py" ]]; then
  echo "ERROR: setup.sh must be run from this repository." >&2
  exit 1
fi

if [[ -e "${SERVICE_LINK}" || -L "${SERVICE_LINK}" ]]; then
  if [[ ! -L "${SERVICE_LINK}" || "$(readlink -f "${SERVICE_LINK}")" != "${INSTALL_DIR}/systemd/jupyterhub.service" ]]; then
    echo "ERROR: review the existing service at ${SERVICE_LINK} before installing." >&2
    exit 1
  fi
fi

# systemd starts the Hub as root from this tree, including its Python venv.
if [[ -e "${INSTALL_DIR}" ]]; then
  unsafe_path="$(find "${INSTALL_DIR}" \
    \( ! -user root -o \( ! -type l \( -perm -0002 -o \( -perm -0020 ! -group root \) \) \) \) \
    -print -quit)"
  if [[ -L "${INSTALL_DIR}" || -n "${unsafe_path}" ]]; then
    echo "ERROR: review ownership and write permissions of the root service tree: ${unsafe_path:-${INSTALL_DIR}}" >&2
    exit 1
  fi
fi
exec 9>/run/lock/lab-jupyterhub-setup.lock
flock -x 9

sync_to_install_dir

export DEBIAN_FRONTEND=noninteractive

echo "==> Updating apt package index"
apt-get update

echo "==> Installing OS packages"
apt-get install -y \
  python3 \
  python3-venv \
  sudo \
  nodejs

if command -v npm >/dev/null 2>&1; then
  echo "==> npm is already available: $(command -v npm) ($(npm --version))"
else
  echo "==> npm command not found; installing Ubuntu npm package"
  if ! apt-get install -y npm; then
    echo "ERROR: npm is not available and the Ubuntu npm package could not be installed." >&2
    echo "If Node.js was installed from NodeSource, reinstall that nodejs package or provide npm before rerunning setup.sh." >&2
    exit 1
  fi
fi

echo "==> Installing configurable-http-proxy"
if ! command -v configurable-http-proxy >/dev/null; then
  npm install -g configurable-http-proxy@4
fi

echo "==> Creating Python virtual environment"
if [[ ! -x "${INSTALL_DIR}/venv/bin/python" ]]; then
  python3 -m venv "${INSTALL_DIR}/venv"
fi

echo "==> Installing Python packages into ${INSTALL_DIR}/venv"
"${INSTALL_DIR}/venv/bin/pip" install -r "${INSTALL_DIR}/requirements.txt"

echo "==> Creating runtime directories"
install -d -m 0700 "${INSTALL_DIR}/state"
install -d -m 0755 "${INSTALL_DIR}/logs"
echo "==> Installing systemd unit symlink"
ln -sfn "${INSTALL_DIR}/systemd/jupyterhub.service" "${SERVICE_LINK}"

echo "==> Reloading systemd and enabling jupyterhub"
systemctl daemon-reload
systemctl enable jupyterhub

if systemctl is-active --quiet jupyterhub; then
  NEXT_SERVICE_COMMAND="sudo systemctl restart jupyterhub"
  SERVICE_NOTE="JupyterHub is already running. Restart it to apply config changes."
else
  NEXT_SERVICE_COMMAND="sudo systemctl start jupyterhub"
  SERVICE_NOTE="JupyterHub is not running yet. Start it when you are ready."
fi

cat <<EOF

Setup completed.

${SERVICE_NOTE}

Next command:
  ${NEXT_SERVICE_COMMAND}

Check logs with:
  sudo journalctl -u jupyterhub -f

Before production use, edit:
  /opt/lab-server/config/lab-server.toml

Review admin_users, Slurm resource limits and accounting before starting the Hub.

For production HTTPS access through Nginx:
  sudo LAB_SERVER_NAME=<hostname> bash /opt/lab-server/scripts/setup-nginx-https.sh
EOF
