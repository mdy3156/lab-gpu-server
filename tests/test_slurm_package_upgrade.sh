#!/usr/bin/env bash
# Real Noble debs, controller and MariaDB. systemd and GPU-less slurmd are shimmed.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${SLURM_DEBS_DIR:?Set to the native Slurm package bundle directory}"
docker run --rm -i --cap-add SYS_PTRACE --hostname labupgrade \
    -e "LAB_TEST_SLURM_ROLLBACK=${LAB_TEST_SLURM_ROLLBACK:-0}" \
    -v "$PWD:/src:ro" -v "$SLURM_DEBS_DIR:/debs:ro" ubuntu:24.04 bash -se <<'CONTAINER'
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y --no-install-recommends slurm-wlm slurmdbd slurmrestd mariadb-server munge >/dev/null
rm -f /usr/sbin/policy-rc.d
mkdir -p /root/slurm-debs /root/shims /root/services
cp -r /debs/{25.05.9,26.11.0} /root/slurm-debs/
cp /src/scripts/slurm-packages.sh /root/slurm-packages.sh
# The fixture has no delegated cgroups. Verify the other running daemon PIDs.
sed -i '/^native_running() {/a\    if [[ $1 == slurmd ]]; then native_unit slurmd; return; fi' /root/slurm-packages.sh
export SLURM_PACKAGE_DIR=/root/slurm-debs
export PATH=/root/shims:$PATH
cat > /root/shims/systemctl <<'MOCK'
#!/bin/bash
set -euo pipefail
exec 7>&-
case $1 in
  show)
    unit=${5%.service}
    case $3 in
        ExecStart)
            flags=--systemd
            if [[ $unit == slurmdbd ]]; then flags='-D -s'; fi
            printf '{ path=/usr/sbin/%s ; argv[]=/usr/sbin/%s %s $%s_OPTIONS ; }\n' "$unit" "$unit" "$flags" "${unit^^}" ;;
        FragmentPath) echo "/usr/lib/systemd/system/$unit.service" ;;
        DropInPaths)
            if [[ $unit == slurmctld && ${MOCK_SLURM_DROPIN:-0} == 1 ]]; then echo /etc/systemd/system/slurmctld.service.d/override.conf; fi ;;
        Environment|PassEnvironment|UnsetEnvironment|EnvironmentFiles) : ;;
        MainPID) cat "/root/services/$unit" ;;
        *) exit 4 ;;
    esac ;;
  is-active)
    unit=${3%.service}
    if [[ $unit == mariadb ]]; then mariadb-admin ping >/dev/null; else
        [[ -s /root/services/$unit ]] && kill -0 "$(<"/root/services/$unit")"
    fi ;;
  start)
    shift
    for unit; do
        if [[ $unit == slurmd ]] || { [[ -s /root/services/$unit ]] && kill -0 "$(<"/root/services/$unit")"; }; then continue; fi
        "/usr/sbin/$unit" -D >>"/root/$unit.log" 2>&1 </dev/null &
        echo "$!" > "/root/services/$unit"
    done ;;
  stop)
    shift
    for unit; do
        [[ -s /root/services/$unit ]] || continue
        pid=$(<"/root/services/$unit")
        kill -TERM "$pid"
        for attempt in {1..120}; do
            if [[ ! -e /proc/$pid/exe ]]; then break; fi
            sleep 0.1
        done
        [[ ! -e /proc/$pid/exe ]] || exit 4
        rm -f "/root/services/$unit"
    done ;;
  daemon-reload|disable|enable) : ;;
  is-enabled) if [[ $2 == --quiet ]]; then exit 1; fi; echo enabled ;;
  *) exit 4 ;;
esac
MOCK
chmod 0755 /root/shims/systemctl
export SLURM_CONF=/etc/slurm/slurm.conf
trap 'for log in /root/slurm*.log; do if [[ -f $log ]]; then tail -35 "$log"; fi; done' ERR
service munge start
service mariadb start
mariadb < /src/slurm/accounting.sql
install -d -o slurm -g slurm /var/lib/slurm/slurmctld /var/log/slurm
install -d /var/lib/slurm/slurmd
cat > /etc/slurm/slurm.conf <<'SLURM'
ClusterName=lab-gpu-server
SlurmctldHost=labupgrade
SlurmUser=slurm
StateSaveLocation=/var/lib/slurm/slurmctld
SlurmdSpoolDir=/var/lib/slurm/slurmd
AuthType=auth/munge
SelectType=select/cons_tres
ProctrackType=proctrack/linuxproc
TaskPlugin=task/none
SlurmdParameters=config_overrides
AccountingStorageType=accounting_storage/slurmdbd
AccountingStorageHost=localhost
NodeName=labupgrade CPUs=1 RealMemory=64 State=UNKNOWN
PartitionName=test Nodes=labupgrade Default=YES State=UP
SLURM
cat > /etc/slurm/slurmdbd.conf <<'DBD'
AuthType=auth/munge
DbdHost=localhost
SlurmUser=slurm
StorageType=accounting_storage/mysql
StorageHost=localhost
StorageUser=slurm
StorageLoc=slurm_acct_db
DBD
chown slurm:slurm /etc/slurm/slurmdbd.conf
chmod 0600 /etc/slurm/slurmdbd.conf
systemctl start slurmdbd
for i in {1..25}; do sacctmgr -nP show clusters >/dev/null 2>&1 && break; sleep 1; done
sacctmgr -i add cluster lab-gpu-server
sacctmgr -i add account retained
systemctl start slurmctld slurmd
for i in {1..25}; do scontrol ping | grep -q ' is UP' && break; sleep 1; done
[[ $(scontrol -V) == 'slurm-wlm 23.11.4' ]]
backup=/root/upgrade
install -d -m0700 "$backup"
/root/slurm-packages.sh stage "$backup"
export LAB_SLURM_DEFER_OPEN=1
if printf 'y\n' | MOCK_SLURM_DROPIN=1 /root/slurm-packages.sh apply "$backup"; then
    echo 'unexpected acceptance of a custom controller unit' >&2
    exit 1
fi
test -z "$(/root/slurm-packages.sh pending)"
scontrol show partition -o | grep -q ' State=UP'
printf 'y\n' | /root/slurm-packages.sh apply "$backup"
test "$(scontrol -V)" = 'slurm 26.11.0'
sacctmgr -nP show account format=Account | grep -qx retained
scontrol show partition -o | grep -q ' State=INACTIVE'
test -s "$backup/slurm-packages/accounting.sql"
test -s "$backup/slurm-packages/state.tar"
test -s "$backup/slurm-packages/backup.sha256"
test -s "$backup/slurm-packages/source-packages"
if [[ $LAB_TEST_SLURM_ROLLBACK == 1 ]]; then
    printf 'Acquire::http::Proxy "http://127.0.0.1:9";\nAcquire::https::Proxy "http://127.0.0.1:9";\n' \
        > /etc/apt/apt.conf.d/99-test-offline-rollback
    printf 'y\n' | /root/slurm-packages.sh rollback "$backup"
    test "$(scontrol -V)" = 'slurm-wlm 23.11.4'
    sacctmgr -nP show account format=Account | grep -qx retained
else
    /root/slurm-packages.sh commit "$backup"
fi
scontrol show partition -o | grep -q ' State=UP'
test -z "$(/root/slurm-packages.sh pending)"
CONTAINER
