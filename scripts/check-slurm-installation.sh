#!/usr/bin/env bash
# A managed installation writes /etc/slurm and controls the native package units.
set -euo pipefail
conf=/etc/slurm/slurm.conf
conflict=0
check_path() {
    local label=$1 actual=$2 expected=$3
    if [[ $(realpath -m -- "$actual") != "$(realpath -m -- "$expected")" ]]; then
        printf '%s: %s (expected %s)\n' "$label" "$actual" "$expected" >&2
        conflict=1
    fi
}
for tool in scontrol sacctmgr sbatch srun squeue sinfo sacct scancel sstat slurmd slurmctld slurmdbd slurmrestd; do
    case $tool in slurm*) expected=/usr/sbin/$tool ;; *) expected=/usr/bin/$tool ;; esac
    if actual=$(command -v "$tool"); then check_path "$tool" "$actual" "$expected"; fi
done
for unit in slurmctld slurmd slurmdbd; do
    command_line=$(systemctl show -p ExecStart --value "$unit.service")
    if [[ $command_line =~ path=([^[:space:];]+) ]]; then
        check_path "$unit.service" "${BASH_REMATCH[1]}" "/usr/sbin/$unit"
    else
        echo "$unit.service: ExecStart を確認できません。" >&2
        conflict=1
    fi
done
check_path SLURM_CONF "${SLURM_CONF:-$conf}" "$conf"
if (( ! conflict )) && systemctl is-active --quiet slurmctld; then
    settings=$(scontrol show config)
    actual=$(awk '$1=="SLURM_CONF" && $2=="=" {print $3}' <<< "$settings")
    [[ -n $actual ]] || { echo '稼働中のコントローラの SLURM_CONF を確認できません。' >&2; exit 1; }
    check_path 'controller SLURM_CONF' "$actual" "$conf"
fi
if (( conflict )); then
    echo '既存の Slurm と ネイティブパッケージ版の参照先が異なります。' >&2
    exit 1
fi
