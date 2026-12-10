#!/usr/bin/env bash
set -euo pipefail
(( EUID == 0 )) || { echo "Run as root on the target Ubuntu server." >&2; exit 1; }
root=$(cd "$(dirname "$0")/.." && pwd)
install -d -m0700 /var/backups/lab-server
backup=$(mktemp -d /var/backups/lab-server/slurm.XXXXXX)
echo "Slurm package preparation and backup: $backup"
"$root/scripts/slurm-packages.sh" stage "$backup"
"$root/scripts/slurm-packages.sh" apply "$backup"
pending=$("$root/scripts/slurm-packages.sh" pending)
if [[ -n $pending ]]; then
  echo "Slurm packages are ready; submissions remain closed. Run ./setup.sh to validate the cluster and reopen, or use the package rollback command with $pending."
  exit
fi
packages=(munge mariadb-server)
if ! command -v mail >/dev/null; then packages+=(bsd-mailx); fi
apt-get install --no-upgrade "${packages[@]}"
systemctl enable --now munge
