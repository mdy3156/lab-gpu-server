#!/usr/bin/env bash
# Integration check in a disposable Ubuntu container. Runs real slurmctld, slurmdbd and MariaDB.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${SLURM_DEBS_DIR:?Set to the native Slurm package bundle directory}"
docker run --rm -i -v "$PWD:/src:ro" -v "$SLURM_DEBS_DIR:/debs:ro" ubuntu:26.04 bash -se <<'CONTAINER'
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y --no-install-recommends python3 mariadb-server postfix bsd-mailx munge /debs/26.11.0/slurm-smd*_amd64.deb >/dev/null
rm -f /usr/sbin/policy-rc.d
trap 'for log in /var/log/slurm/*.log; do if [[ -f $log ]]; then tail -35 "$log"; fi; done' ERR
cd /src
mkdir /root/mock /root/services
export PATH=/root/mock:$PATH
cat > /root/mock/systemctl <<'MOCK'
#!/usr/bin/env bash
set -eu
exec 8>&-
case $1 in
daemon-reload|disable) :;;
show)
    if [[ $3 == ExecStart ]]; then
        echo "{ path=/usr/sbin/${5%.service} ; }"
    else
        echo 'LoadState=loaded'
    fi ;;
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
chmod 0755 /root/mock/systemctl
bash scripts/check-slurm-installation.sh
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
# Configuration must fail before making changes if a prerequisite is missing.
install -d -m0700 /root/incomplete
mv /usr/bin/mail /root/mail
if scripts/setup-slurm.sh config/lab-server.toml /root/incomplete </dev/null; then exit 1; fi
test ! -e /root/incomplete/slurm-candidate
test ! -e /root/service-actions
mv /root/mail /usr/bin/mail
useradd -m student
install -d -m0700 /root/{broken,first,again,busy,update}
touch /root/mock/fail-slurmdbd
if printf 'y\n' | scripts/setup-slurm.sh config/lab-server.toml /root/broken; then exit 1; fi
test ! -f /etc/slurm/slurm.conf
test ! -f /etc/slurm/slurmdbd.conf
test -z "$(ls -A /root/services)"
rm /root/mock/fail-slurmdbd
printf 'y\ny\n' | scripts/setup-slurm.sh config/lab-server.toml /root/first
test "$(/usr/bin/scontrol -V)" = 'slurm 26.11.0'
runuser -u slurm -- test -w /var/log/slurm/slurmctld.log || runuser -u slurm -- test -w /var/log/slurm
/usr/sbin/slurmrestd -d list 2>&1 | grep -q v0.0.46
useradd -m admin-student
useradd -M -s /usr/sbin/nologin no-login
LAB_SERVER_CONFIG=/src/config/lab-server.toml python3 -IB scripts/sync-slurm-users.py
sacctmgr -nP show assoc user=student format=Cluster,Account,User | grep -qxF 'lab-gpu-server|lab|student'
sacctmgr -nP show assoc user=admin-student format=Cluster,Account,User,DefaultQOS | grep -qxF 'lab-gpu-server|lab|admin-student|normal'
test -z "$(sacctmgr -nP show assoc user=no-login format=User)"
LAB_SERVER_CONFIG=/src/config/lab-server.toml python3 -IB scripts/sync-slurm-users.py >/root/sync-repeat
test ! -s /root/sync-repeat
scontrol show config | grep -E '^PreemptMode += OFF$'
sacctmgr -nP show qos format=Name,Priority,Flags,Preempt,PreemptMode,MaxTRESPU >/root/qos
grep -Fx 'normal|100|||cluster|' /root/qos
grep -Fx 'background|0|||cluster|gres/gpu=1' /root/qos
# Migrate the old policy, preserving unrelated limits.
sacctmgr -i modify qos where name=background set Priority=0 Flags+=NoReserve PreemptMode=REQUEUE MaxTRESPU=gres/gpu=-1,cpu=24
sacctmgr -i modify qos where name=normal set Preempt+=background
install -d -m0700 /root/migrate
printf 'y\n' | scripts/setup-slurm.sh config/lab-server.toml /root/migrate
sacctmgr -nP show qos where name=background format=Flags,PreemptMode,MaxTRESPU | grep -Fx '|cluster|cpu=24,gres/gpu=1'
sacctmgr -nP show qos where name=normal format=Name,Preempt | grep -Fx 'normal|'
cp /root/service-actions /root/actions-before-repeat
printf '' | scripts/setup-slurm.sh config/lab-server.toml /root/again
cmp /root/service-actions /root/actions-before-repeat
test ! -s /root/again/slurm-changes.sacctmgr
test ! -e /root/again/slurm-accounting.sql
cp -a /etc/slurm /root/reviewed-slurm
echo '# concurrent operator edit' >> /etc/slurm/gres.conf
if scripts/deploy-slurm-config.sh apply /root/first/slurm-candidate /root/reviewed-slurm >/root/concurrent.log 2>&1; then exit 1; fi
grep -q 'Configuration changed after review' /root/concurrent.log
grep -qxF '# concurrent operator edit' /etc/slurm/gres.conf
cp -p /root/reviewed-slurm/gres.conf /etc/slurm/gres.conf
# Only local deliveries are possible. Test the user's .forward with a fixture inbox.
postconf -e 'inet_interfaces=loopback-only' 'inet_protocols=ipv4' \
    'myhostname=lab.example.invalid' 'myorigin=$myhostname' 'mydestination=$myhostname, localhost' \
    'default_transport=error' 'relay_transport=error'
postfix start
runuser -u student -- sh -c 'umask 077; echo admin-student@localhost > ~/.forward'
inbox=/var/mail/admin-student
job=$(su -s /bin/bash - student -c '/src/scripts/sbm --parsable --hold --wrap="echo two words"')
attrs=$(scontrol show job -o "$job")
[[ " $attrs " == *' MailUser=student '* && " $attrs " == *' MailType=END '* ]]
# Held jobs get their CPU allocation only at scheduling time.
scontrol show partition -o | grep -F 'JobDefaults=DefCpuPerGPU=12,DefMemPerGPU=32768'
for n in 1 2 3; do
    gpu_job=$(runuser -u student -- sbatch --parsable --hold -G"$n" --wrap=true)
    attrs=$(scontrol show job -o "$gpu_job")
    [[ $attrs == *",mem=$((32*n))G,"* && $attrs == *",gres/gpu=$n "* ]]
done
cpu_job=$(runuser -u student -- sbatch --parsable --hold -c2 --wrap=true)
scontrol show job -o "$cpu_job" | grep -F 'ReqTRES=cpu=2,mem=2G,'
silent=$(runuser -u student -- sbatch --parsable --hold --wrap=true)
attrs=$(scontrol show job -o "$silent")
[[ $attrs != *'MailType='* || " $attrs " == *' MailType=NONE '* ]]
test ! -s "$inbox"
echo '# local operator change' >> /etc/slurm/slurm.conf
if printf 'y\n' | scripts/setup-slurm.sh config/lab-server.toml /root/busy; then exit 1; fi
grep -qxF '# local operator change' /etc/slurm/slurm.conf
cmp /root/service-actions /root/actions-before-repeat
scancel -u student
for _ in {1..20}; do [[ ! -s "$inbox" ]] || break; sleep 0.5; done
grep -F "Subject: Slurm Job_id=$job " "$inbox"
# runmail must address the invoking UID even if USER is stale. Preserve stdin,
# output and failure status without copying arguments or output into the mail.
notify=(runuser -u student -- env USER=no-login /src/scripts/runmail)
output=$(echo 'private input' | "${notify[@]}" python3 -c 'import sys; print(sys.argv[1], input())' 'two words')
[[ $output == 'two words private input' ]]
rc=0
"${notify[@]}" bash -o pipefail -c '(exit 23) | cat' || rc=$?
[[ $rc == 23 ]]
for _ in {1..20}; do
    [[ $(grep -cF 'Subject: [runmail]' "$inbox") == 2 ]] && break
    sleep 0.5
done
grep -Fx 'Subject: [runmail] python3 OK (exit 0)' "$inbox"
grep -Fx 'Subject: [runmail] bash FAILED (exit 23)' "$inbox"
if grep -Eq 'two words|private input|exit 23\) \| cat' "$inbox"; then exit 1; fi
sacctmgr -i modify qos where name=normal set Priority=99
cp -p /etc/slurm/slurm.conf /root/prior.conf
if printf 'y\nn\n' | scripts/setup-slurm.sh config/lab-server.toml /root/update; then exit 1; fi
cmp /root/prior.conf /etc/slurm/slurm.conf
scontrol ping | grep -F 'is UP'
scontrol show partition -o | grep -F 'State=UP'
test -s /root/update/slurm-accounting.sql
[[ $(grep -c "^Subject: Slurm Job_id=" "$inbox") == 1 ]]
sacctmgr -nP show qos where name=normal format=Name,Priority | grep -qxF 'normal|99'
CONTAINER
