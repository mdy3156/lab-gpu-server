#!/usr/bin/env bash
set -u

section() {
  printf '\n== %s ==\n' "$1"
}

run() {
  printf '$'
  printf ' %q' "$@"
  printf '\n'
  "$@" || true
}

section "OS"
run cat /etc/os-release
run uname -a

section "Python"
run command -v python3
run python3 --version
run command -v pip3
run pip3 --version
run /opt/lab-server/venv/bin/python --version
run /opt/lab-server/venv/bin/pip --version

section "Node.js"
run command -v node
run node --version
run command -v npm
run npm --version
run command -v configurable-http-proxy
run configurable-http-proxy --version

section "Nginx"
run command -v nginx
run nginx -v

section "GPU"
run command -v nvidia-smi
run nvidia-smi

section "Slurm commands"
for cmd in sbatch srun squeue sinfo sacct scancel sstat scontrol sacctmgr; do
  run command -v "$cmd"
done
run sinfo --version
run dpkg-query -W 'slurm-smd*' 'slurm-wlm*' mariadb-server postfix bsd-mailx
if command -v podman >/dev/null; then run podman --version; fi
run command -v mail
run stat -fc %T /sys/fs/cgroup
run lscpu
run free -m
run slurmd -C

section "Slurm status"
run sinfo
run squeue
run scontrol show node
