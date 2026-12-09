#!/usr/bin/env bash
# Integration check in a disposable Ubuntu container. Runs real slurmctld, slurmdbd and MariaDB.
set -euo pipefail
cd "$(dirname "$0")/.."
docker run --rm -i -v "$PWD:/src:ro" ubuntu:24.04 bash -se <<'CONTAINER'
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y --no-install-recommends python3 slurm-wlm slurmdbd mariadb-server bsd-mailx munge >/dev/null
cd /src
mkdir /root/mock /root/services
export PATH=/root/mock:$PATH
cat > /root/mock/systemctl <<'MOCK'
#!/usr/bin/env bash
set -eu
exec 8>&-
case $1 in
show) echo 'LoadState=loaded';;
is-enabled) echo disabled; exit 1;;
is-active) test -e "/root/services/$3";;
stop) echo "$*" >>/root/service-actions
      case $2 in
        slurmctld) scontrol shutdown controller; sleep 1;;
      esac
      rm "/root/services/$2";;
enable|start)
    if [[ $1 == enable ]]; then shift 2; else shift; fi
    for unit; do
        [[ ! -e /root/services/$unit ]] || continue
        if [[ -e "/root/mock/fail-$unit" ]]; then exit 1; fi
        echo "start $unit" >>/root/service-actions
        case $unit in
            munge|mariadb) service "$unit" start;;
            slurmdbd|slurmctld) "$unit";;
            slurmd) :;; # No GPU or delegated cgroups inside the fixture.
        esac
        touch "/root/services/$unit"
    done;;
*) exit 1;;
esac
MOCK
cat > /root/mock/slurmd <<'MOCK'
#!/bin/bash
[[ $1 == -C ]] || exit 1
echo "NodeName=$(hostname -s) CPUs=72 Boards=1 SocketsPerBoard=2 CoresPerSocket=18 ThreadsPerCore=2 RealMemory=131072"
MOCK
cat > /root/mock/nvidia-smi <<'MOCK'
#!/bin/bash
echo '<nvidia_smi_log><gpu><minor_number>0</minor_number></gpu><gpu><minor_number>1</minor_number></gpu><gpu><minor_number>2</minor_number></gpu></nvidia_smi_log>'
MOCK
cat > /root/mock/scontrol <<'MOCK'
#!/bin/bash
# Only registration of the absent GPU worker is simulated.
if [[ "$1 $2" == "show node" ]]; then echo "NodeName=$(hostname -s) State=IDLE CfgTRES=gres/gpu=3"; else exec /usr/bin/scontrol "$@"; fi
MOCK
chmod 0755 /root/mock/*
useradd -m student
install -d -m0700 /root/{broken,first,again,busy,update}
touch /root/mock/fail-slurmdbd
if printf 'student\ny\n' | scripts/setup-slurm.sh config/lab-server.toml /root/broken; then exit 1; fi
test ! -f /etc/slurm/slurm.conf
test ! -f /etc/slurm/slurmdbd.conf
test -z "$(ls -A /root/services)"
rm /root/mock/fail-slurmdbd
printf 'student\ny\ny\n' | scripts/setup-slurm.sh config/lab-server.toml /root/first
sacctmgr -nP show assoc user=student format=Cluster,Account,User | grep -qxF 'lab-gpu-server|lab|student'
cp /root/service-actions /root/actions-before-repeat
printf 'student\n' | scripts/setup-slurm.sh config/lab-server.toml /root/again
cmp /root/service-actions /root/actions-before-repeat
test ! -s /root/again/slurm-changes.sacctmgr
test ! -e /root/again/slurm-accounting.sql
su -s /bin/bash - student -c 'sbatch --hold --wrap=true'
echo '# local operator change' >> /etc/slurm/slurm.conf
if printf '\ny\n' | scripts/setup-slurm.sh config/lab-server.toml /root/busy; then exit 1; fi
grep -qxF '# local operator change' /etc/slurm/slurm.conf
cmp /root/service-actions /root/actions-before-repeat
scancel -u student
sleep 1
sacctmgr -i modify qos where name=normal set Priority=99
cp -p /etc/slurm/slurm.conf /root/prior.conf
if printf '\ny\nn\n' | scripts/setup-slurm.sh config/lab-server.toml /root/update; then exit 1; fi
cmp /root/prior.conf /etc/slurm/slurm.conf
scontrol ping | grep -F 'is UP'
scontrol show partition -o | grep -F 'State=UP'
test -s /root/update/slurm-accounting.sql
CONTAINER
