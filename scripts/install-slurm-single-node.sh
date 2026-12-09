#!/usr/bin/env bash
set -euo pipefail

(( EUID == 0 )) || { echo "Run as root on the target Ubuntu server." >&2; exit 1; }
# Let apt show changes and use the site's existing MTA; relay setup is separate.
packages=(munge slurm-wlm slurmdbd mariadb-server)
if ! command -v mail >/dev/null; then packages+=(bsd-mailx); fi
apt-get update
apt-get install --no-upgrade "${packages[@]}"
systemctl enable --now munge
