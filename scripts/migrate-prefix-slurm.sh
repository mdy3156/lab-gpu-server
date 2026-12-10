#!/usr/bin/env bash
# One-time cutover of a local, non-accounting /opt installation to an independent cluster.
set -euo pipefail
umask 077
export LC_ALL=C
die() { echo "$*" >&2; exit 1; }
handoff=/var/lib/lab-server/slurm-legacy-cutover-in-progress
if [[ ${1:-} == pending ]]; then
    if [[ -f $handoff ]]; then cat "$handoff"; fi
    exit
fi
[[ $EUID == 0 && $# == 3 && ( $1 == check || $1 == apply || $1 == finish || $1 == rollback ) ]] || exit 2
mode=$1 config=$2 backup=$(realpath -- "$3")
[[ ${backup%/*} == /var/backups/lab-server && $(stat -c %u:%a "${backup%/*}") == 0:700 &&
   $(stat -c %u:%a "$backup") == 0:700 ]] || die "setup.sh の root 専用バックアップ先が必要です。"
root=$(cd "$(dirname "$0")/.." && pwd)
[[ -z ${SLURM_CONF:-} || $SLURM_CONF == /etc/slurm/slurm.conf ]] || die "環境変数 SLURM_CONF の参照先を確認してください。"
prop() { systemctl show --value -p "$1" "$2.service"; }
active() { systemctl is-active --quiet "$1"; }
if [[ $mode == finish || $mode == rollback ]]; then
    snap=$backup/legacy-slurm
    [[ -f $handoff && $(<"$handoff") == "$backup" && -f $snap/system-files.tar ]] ||
        die 'No matching archived legacy cutover.'
    read -r part status < "$snap/partition"
    if [[ $mode == finish ]]; then
        "$root/scripts/slurm-packages.sh" ready
        [[ -f $snap/new-core-ready ]] || die 'Validate the new cluster through setup first.'
        live_part=$(/usr/bin/scontrol show partition -o)
        [[ $live_part == *" State=INACTIVE"* || ( -f $snap/forward-only && $live_part == *" State=UP"* ) ]] ||
            die 'The new partition is not gated.'
        touch "$snap/forward-only"
        sed -E "/^PartitionName=$part /{s/(^|[[:space:]])State=[^[:space:]]+/ /; s/$/ State=$status/;}" \
            /etc/slurm/slurm.conf > "$snap/reopened.conf"
        gated_conf=$(mktemp /etc/slurm/.lab-legacy.XXXXXX)
        install -m0644 "$snap/reopened.conf" "$gated_conf"
        mv -fT "$gated_conf" /etc/slurm/slurm.conf
        /usr/bin/scontrol update "PartitionName=$part" "State=$status"
        mv "$handoff" "$snap/completed"
        exit
    fi
    [[ ! -f $snap/forward-only ]] || die 'The new cluster may already have received jobs. Finish setup forward.'
    read -r -p 'Restore the archived independent legacy cluster and leave the new accounting database untouched? [y/N] ' confirm
    [[ $confirm == [yY] ]] || die 'Legacy rollback cancelled.'
    oldconf=$(awk '$1=="SLURM_CONF" {print $3}' "$snap/effective.conf")
    [[ $oldconf =~ ^/opt/slurm/[a-zA-Z0-9._-]+/etc/slurm.conf$ ]] || die 'Invalid archived legacy config path.'
    if active slurmctld; then
        case $(prop ExecStart slurmctld) in
            *"path=${oldconf%/etc/slurm.conf}/sbin/slurmctld "*)
                SLURM_CONF="$oldconf" "${oldconf%/etc/slurm.conf}/bin/scontrol" update "PartitionName=$part" "State=$status"
                mv "$handoff" "$snap/rolled-back"
                exit ;;
            *'path=/usr/sbin/slurmctld '*)
                [[ $(/usr/bin/scontrol show partition -o) == *" State=INACTIVE"* ]] || die 'The new cluster is not gated.'
                jobs=$(/usr/bin/squeue --local --all --noheader -o %i)
                [[ -z $jobs ]] || die 'Refusing to discard jobs.' ;;
            *) die 'Cannot identify the running controller.' ;;
        esac
    fi
    for unit in lab-slurm-web-gateway lab-slurm-web-agent lab-slurmrestd slurmd slurmctld slurmdbd; do
        if active "$unit"; then systemctl stop "$unit"; fi
    done
    if systemctl is-enabled --quiet slurmdbd; then systemctl disable slurmdbd; fi
    if [[ -d /etc/slurm ]]; then
        new_config=$(mktemp -d "$snap/new-config.XXXXXX")
        mv /etc/slurm "$new_config/"
    fi
    for unit in slurmd slurmctld; do rm -f "/etc/systemd/system/multi-user.target.wants/$unit.service"; done
    tar -C / -xpf "$snap/system-files.tar"
    systemctl daemon-reload
    systemctl start slurmctld slurmd
    SLURM_CONF="$oldconf" "${oldconf%/etc/slurm.conf}/bin/scontrol" update "PartitionName=$part" "State=$status"
    mv "$handoff" "$snap/rolled-back"
    echo 'Legacy cluster restored. Restore the matching web deployment before restarting Web.'
    exit
fi
start=$(prop ExecStart slurmctld)
[[ $start =~ path=(/opt/slurm/[a-zA-Z0-9._-]+)/sbin/slurmctld[[:space:]] ]] ||
    die "旧コントローラが /opt/slurm/<version> 配下の単一ノード構成か確認してください。"
prefix=${BASH_REMATCH[1]}
[[ $("$prefix/bin/scontrol" -V) == "slurm 22.05."* ]] ||
    die "This independent cutover only accepts the preserved legacy 22.05 installation."
units=(slurmctld slurmd)
files=()
for unit in "${units[@]}"; do
    fragment=/etc/systemd/system/$unit.service
    [[ $(prop FragmentPath "$unit") == "$fragment" && -f $fragment &&
       -z $(prop DropInPaths "$unit") && $(prop ExecStart "$unit") == *"path=$prefix/sbin/$unit "* &&
       -x $prefix/sbin/$unit ]] && active "$unit" ||
        die "$unit の既存ユニット・起動状態・旧バイナリを確認してください。"
    files+=("$fragment")
    wants=/etc/systemd/system/multi-user.target.wants/$unit.service
    if [[ -L $wants ]]; then files+=("$wants"); elif [[ -e $wants ]]; then die "$wants を確認してください。"; fi
done
if active slurmdbd || [[ -e /etc/slurm/slurm.conf || -L /etc/slurm/slurm.conf || -e /etc/slurm/slurmdbd.conf ]]; then
    die "既存のパッケージ設定または会計デーモンがあります。両クラスタの設定を確認してください。"
fi
# Only redirect aliases which belong to this installation and have a packaged counterpart.
aliases=()
for bin in "$prefix"/{bin,sbin}/*; do
    name=${bin##*/}
    pkg=/usr/${bin#"$prefix/"}
    [[ -x $bin ]] || continue
    # Only commands explicitly shipped by the managed install can shadow its PATH.
    case $name in scontrol|sacctmgr|sbatch|srun|squeue|sinfo|sacct|scancel|sstat|slurmd|slurmctld|slurmdbd|slurmrestd) ;; *) continue ;; esac
    for dir in /usr/local/bin /usr/local/sbin; do
        entry=$dir/$name
        if [[ -e $entry || -L $entry ]]; then
            [[ $entry -ef $pkg ]] && continue
            [[ $entry -ef $bin ]] || cmp -s "$entry" "$bin" ||
                die "$entry は旧 Slurm の実行ファイルと一致しません。ローカルのラッパーを確認してください。"
            aliases+=("$entry" "$pkg")
            files+=("$entry")
        fi
    done
done
oldctl=$prefix/bin/scontrol
old_config=$prefix/etc/slurm.conf
settings=$(SLURM_CONF="$old_config" "$oldctl" show config)
setting() { awk -v key="$1" '$1==key && $2=="=" {print $3}' <<< "$settings"; }
cluster=$(setting ClusterName)
state=$(setting StateSaveLocation)
spool=$(setting SlurmdSpoolDir)
[[ $(setting SLURM_CONF) == "$old_config" && $(setting AccountingStorageType) == accounting_storage/none &&
   $cluster != lab-gpu-server && $cluster =~ ^[a-zA-Z0-9_-]+$ ]] ||
    die "旧クラスタの設定・会計が独立していることを確認できません。"
for dir in "$state" "$spool"; do
    [[ $dir =~ ^/var/spool/slurm/[a-zA-Z0-9_-]+$ && -d $dir && $(realpath "$dir") == "$dir" ]] ||
        die "旧 state/spool の保存先を確認してください: $dir"
done
old() { SLURM_CONF="$old_config" "$prefix/bin/${1}" "${@:2}"; }
partitions=$(old scontrol show partition -o)
read -r part status < <(awk '{p=s=""; for(i=1;i<=NF;i++){if($i~/^PartitionName=/)p=substr($i,15); if($i~/^State=/)s=substr($i,7)}print p,s}' <<< "$partitions")
nodes=$(old sinfo -aNh -o '%N')
target=$(python3 -c 'import sys,tomllib;print(tomllib.load(open(sys.argv[1],"rb"))["slurm"]["partition"] or "gpu")' "$config")
[[ $partitions != *$'\n'* && $part == "$target" && $part =~ ^[a-zA-Z0-9_.-]+$ && $status == UP &&
   ( $nodes == localhost || $nodes == "$(hostname -s)" ) ]] ||
    die "稼働中の単一ノード・パーティションと TOML の partition を確認してください。"
empty_queue() {
    local jobs
    jobs=$(old squeue --local --all --noheader -o '%i %u %T') || die "旧キューを確認できません。"
    [[ -z $jobs ]] || die "旧クラスタにジョブがあります。終了後に再実行してください。"$'\n'"$jobs"
}
empty_queue
echo "$cluster/$nodes ($old_config) → lab-gpu-server/$(hostname -s) (/etc/slurm/slurm.conf)"
old sinfo -N -h -o '%N %P %t %G'
echo "GPU は1枚単位、ジョブ番号は新クラスタで管理します。旧 state=$state、spool=$spool、退避先=$backup/legacy-slurm"
printf '切り替えるファイル: %s\n' "${files[@]}"
if [[ $mode == check ]]; then
    preview=$backup/slurm-preview
    PATH=$prefix/sbin:/usr/sbin:/usr/bin:$PATH LAB_SERVER_CONFIG="$config" python3 "$root/scripts/generate-slurm-config-single-node.py" "$preview"
    for file in slurm.conf gres.conf cgroup.conf; do
        existing=$prefix/etc/$file
        [[ -f $existing ]] || existing=/dev/null
        diff -u "$existing" "$preview/$file" || [[ $? == 1 ]]
    done
    exit 0
fi

snap=$backup/legacy-slurm
mkdir -m 0700 "$snap"
printf '%s\n' "$settings" > "$snap/effective.conf"
printf '%s %s\n' "$part" "$status" > "$snap/partition"
# Retain the old binaries/plugins as well as configuration for rollback.
tar -C "${prefix%/*}" -cpf "$snap/prefix.tar" "${prefix##*/}"
tar -tf "$snap/prefix.tar" > "$snap/prefix-files"
tar -C / -cpf "$snap/system-files.tar" "${files[@]#/}"
modified=0
gated=0
rollback() {
    local rc=$?
    trap - EXIT
    trap '' HUP INT TERM
    (( rc )) || exit 0
    if (( modified )); then
        # The managed installer rolls back first. Never replace a surviving live controller.
        for unit in "${units[@]}"; do
            case $(prop ActiveState "$unit") in
                inactive|failed) ;;
                *) die "新サービスの停止を確認できません。キューを確認してください。旧構成: $snap" ;;
            esac
        done
        for unit in "${units[@]}"; do rm -f "/etc/systemd/system/multi-user.target.wants/$unit.service"; done
        tar -C / -xpf "$snap/system-files.tar"
        systemctl daemon-reload
    fi
    if (( gated )); then
        systemctl start slurmctld slurmd
        for _ in {1..15}; do
            if old scontrol update "PartitionName=$part" "State=$status"; then
                if [[ -f $handoff && $(<"$handoff") == "$backup" ]]; then rm -f "$handoff"; fi
                echo "旧クラスタ $cluster の $part を $status に戻しました。" >&2
                exit "$rc"
            fi
            sleep 1
        done
        echo "旧パーティションの状態を確認してください: $snap/partition" >&2
    fi
    exit "$rc"
}
trap rollback EXIT
trap 'exit 1' HUP INT TERM
if [[ ${LAB_SLURM_DEFER_OPEN:-0} == 1 ]]; then
    [[ -d /var/lib/lab-server ]] || install -d -m0755 /var/lib/lab-server
    flag=$(mktemp /var/lib/lab-server/.slurm-legacy.XXXXXX)
    printf '%s\n' "$backup" > "$flag"
    ln "$flag" "$handoff"
    rm -f "$flag"
fi
gated=1
old scontrol update "PartitionName=$part" State=INACTIVE
empty_queue
if active jupyterhub; then systemctl stop jupyterhub; fi
systemctl stop slurmd slurmctld
cp -a "$state" "$snap/state"
cp -a "$spool" "$snap/spool"
modified=1
for unit in "${units[@]}"; do
    rm -f -- "/etc/systemd/system/multi-user.target.wants/$unit.service" "/etc/systemd/system/$unit.service"
done
for ((i=0; i<${#aliases[@]}; i+=2)); do
    ln -sfnT -- "${aliases[i+1]}" "${aliases[i]}"
done
systemctl daemon-reload
# Native packages are staged while the old cluster is still live; only now
# install them, after it is stopped and the old state is preserved.
pkg=$root/scripts/slurm-packages.sh
if ! "$pkg" ready; then
    [[ -f $backup/slurm-packages/ready ]] || "$pkg" stage "$backup"
    "$pkg" apply "$backup"
fi
for unit in "${units[@]}"; do
    [[ $(prop ExecStart "$unit") == *"path=/usr/sbin/$unit "* ]] || die "$unit の起動先を確認してください。"
done
bash "$root/scripts/check-slurm-installation.sh"
bash "$root/scripts/setup-slurm.sh" "$config" "$backup"
