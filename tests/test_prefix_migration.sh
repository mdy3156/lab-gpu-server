#!/usr/bin/env bash
# Real paths and backups, with simulated systemd, two Slurm installations and GPU inventory.
set -euo pipefail
cd "$(dirname "$0")/.."
docker run --rm -i --hostname apple -v "$PWD:/src:ro" python:3.12-bookworm bash -se <<'CONTAINER'
set -u
old=/opt/slurm/22.05.2
mkdir -p "$old"/{bin,etc,sbin} /root/{tools,repo/scripts,services} /var/spool/slurm/{state,slurmd} /etc/systemd/system/multi-user.target.wants
install -d -m 0700 /var/backups/lab-server
cp /src/scripts/{check-slurm-installation.sh,migrate-prefix-slurm.sh,generate-slurm-config-single-node.py} /root/repo/scripts/
cp -R /src/slurm /root/repo/
sed 's/^partition = ""/partition = "all"/' /src/config/lab-server.toml >/root/settings.toml
echo 'GresTypes=gpu,mps' > "$old/etc/slurm.conf"
echo 'original-state' >/var/spool/slurm/state/job_state
echo UP >/root/partition
export PATH=/root/tools:$PATH
cat > /root/tools/systemctl <<'SH'
#!/bin/bash
case "$1" in
 show)
    value=$4; unit=${5%.service}
    if [[ $2 == -p ]]; then value=$3; fi
    file=/etc/systemd/system/$unit.service
    if [[ -f $file ]]; then dir=/opt/slurm/22.05.2/sbin; else dir=/usr/sbin; file=/usr/lib/systemd/system/$unit.service; fi
    case $value in ActiveState) if [[ -f /root/services/$unit ]]; then echo active; else echo inactive; fi;; FragmentPath) echo "$file";; ExecStart) echo "{ path=$dir/$unit ; argv[]=$dir/$unit -D ; }";; esac ;;
 is-active) test -e "/root/services/$3";;
 stop|start) action=$1; shift; for unit; do
      if [[ $action == stop ]]; then rm -f "/root/services/$unit"; else touch "/root/services/$unit"; fi
      done ;;
 daemon-reload) : ;;
 *) exit 90 ;;
esac
SH
cat > /root/tools/dpkg-query <<'SH'
#!/bin/sh
echo installed
SH
cat > "$old/bin/scontrol" <<'SH'
#!/bin/bash
case "$1 $2" in
 '-V ') echo 'slurm 22.05.2';;
 'show config') cat <<CFG
SLURM_CONF = /opt/slurm/22.05.2/etc/slurm.conf
AccountingStorageType = accounting_storage/none
ClusterName = cluster
StateSaveLocation = /var/spool/slurm/state
SlurmdSpoolDir = /var/spool/slurm/slurmd
CFG
 ;;
 'show partition') echo "PartitionName=all State=$(cat /root/partition)";;
 'update PartitionName=all') echo "${3#State=}" >/root/partition ;;
 *) exit 1 ;;
esac
SH
cat > "$old/bin/sinfo" <<'SH'
#!/bin/sh
if [ "$3" = '%N' ]; then echo localhost; else echo 'localhost all* idle gpu:rtx6000:3,mps:rtx6000:300'; fi
SH
cat > "$old/bin/squeue" <<'SH'
#!/bin/sh
if [ -f /root/busy ] || { [ -f /root/late ] && [ "$(cat /root/partition)" = INACTIVE ]; }; then echo '101 student RUNNING'; fi
SH
chmod 755 "$old"/bin/*
for tool in scontrol sinfo squeue; do
    ln -s "$old/bin/$tool" "/usr/local/bin/$tool"
    cp /bin/true "/usr/bin/$tool"
done
for unit in slurmd slurmctld; do
    echo custom > "/etc/systemd/system/$unit.service"
    ln -s "../$unit.service" "/etc/systemd/system/multi-user.target.wants/$unit.service"
    touch "/usr/lib/systemd/system/$unit.service" "/root/services/$unit"
    cp /bin/true "/usr/sbin/$unit"
    cp /bin/true "$old/sbin/$unit"
done
touch /root/services/jupyterhub
cat > /usr/sbin/slurmd <<'SH'
#!/bin/sh
echo 'NodeName=apple CPUs=72 Boards=1 SocketsPerBoard=1 CoresPerSocket=36 ThreadsPerCore=2 RealMemory=257210'
SH
cat > /root/tools/nvidia-smi <<'SH'
#!/bin/sh
echo '<nvidia_smi_log><gpu><minor_number>0</minor_number></gpu><gpu><minor_number>1</minor_number></gpu><gpu><minor_number>2</minor_number></gpu></nvidia_smi_log>'
SH
chmod 755 /root/tools/*
cat > /root/repo/scripts/setup-slurm.sh <<'SH'
set -eu
test ! -e /root/services/jupyterhub
test "$(readlink -f /usr/local/bin/scontrol)" = /usr/bin/scontrol
test ! -e /etc/systemd/system/slurmd.service
test -e "$2/legacy-slurm/spool"
cmp /var/spool/slurm/state/job_state "$2/legacy-slurm/state/job_state"
if [[ -e /root/new-live ]]; then touch /root/services/slurmctld; exit 1; fi
test ! -e /root/fail
SH
cat > /root/repo/scripts/slurm-packages.sh <<'SH'
#!/bin/sh
case "$1" in ready) exit 0 ;; *) exit 1 ;; esac
SH
chmod 755 /root/repo/scripts/slurm-packages.sh
cp /usr/sbin/slurmd "$old/sbin/slurmd"
run() {
    install -d -m 0700 "/var/backups/lab-server/$2"
    bash /root/repo/scripts/migrate-prefix-slurm.sh "$1" /root/settings.toml "/var/backups/lab-server/$2"
}
run check preview >/root/preview
grep -q '^.GresTypes=gpu,mps' /root/preview
grep -qx 'GresTypes=gpu' /var/backups/lab-server/preview/slurm-preview/slurm.conf
touch /root/busy
if run check busy; then exit 1; fi
rm /root/busy
touch /root/late
if run apply race; then exit 1; fi
test "$(cat /root/partition)" = UP
test -e /root/services/jupyterhub
rm /root/late
touch /root/fail
if run apply broken; then exit 1; fi
test "$(cat /root/partition)" = UP
test -f /root/services/slurmctld && test -f /root/services/slurmd
test "$(readlink -f /usr/local/bin/scontrol)" = "$old/bin/scontrol"
grep -qx custom /etc/systemd/system/slurmd.service
test -L /etc/systemd/system/multi-user.target.wants/slurmd.service
rm /root/fail
touch /root/services/jupyterhub
run apply success
test "$(readlink -f /usr/local/bin/scontrol)" = /usr/bin/scontrol
test -s /var/backups/lab-server/success/legacy-slurm/system-files.tar
tar -xOf /var/backups/lab-server/success/legacy-slurm/prefix.tar 22.05.2/etc/slurm.conf | grep -qx 'GresTypes=gpu,mps'
tar -C / -xpf /var/backups/lab-server/success/legacy-slurm/system-files.tar
echo UP >/root/partition
touch /root/services/{jupyterhub,slurmd,slurmctld} /root/new-live
if run apply active-new; then exit 1; fi
test -f /root/services/slurmctld
test ! -e /etc/systemd/system/slurmctld.service
test "$(readlink -f /usr/local/bin/scontrol)" = /usr/bin/scontrol
echo 'Prefix migration, busy queue and rollback checks passed.'
CONTAINER
