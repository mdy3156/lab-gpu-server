#!/usr/bin/env bash
# Integration check in a disposable Ubuntu container. Runs real slurmctld, slurmdbd and MariaDB.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${SLURM_DEBS_DIR:?Set to the native Slurm package bundle directory}"
docker run --rm -i -v "$PWD:/src:ro" -v "$SLURM_DEBS_DIR:/debs:ro" ubuntu:24.04 bash -se <<'CONTAINER'
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y --no-install-recommends python3 mariadb-server libmysqlclient-dev bsd-mailx munge >/dev/null
rm -f /usr/sbin/policy-rc.d
mkdir -p /root/slurm-debs
cp -r /debs/26.11.0 /root/slurm-debs/
export SLURM_PACKAGE_DIR=/root/slurm-debs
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
    unit=${5%.service}
    case $3 in
      ExecStart)
        flags=--systemd
        if [[ $unit == slurmdbd ]]; then flags='-D -s'; fi
        printf '{ path=/usr/sbin/%s ; argv[]=/usr/sbin/%s %s $%s_OPTIONS ; }\n' "$unit" "$unit" "$flags" "${unit^^}" ;;
      FragmentPath) echo "/usr/lib/systemd/system/$unit.service" ;;
      DropInPaths|Environment|PassEnvironment|UnsetEnvironment|EnvironmentFiles) : ;;
      *) echo 'LoadState=loaded' ;;
    esac ;;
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
# Exercise the uncached build plan on a MariaDB server with MySQL headers.
# Stop at the install call after checking it with the real Noble resolver.
install -d -m0700 /root/build-check
cat > /root/mock/apt-get <<'MOCK'
#!/bin/bash
case $1 in
    update) exit 0 ;;
    -s)
        if [[ -n ${TEST_PLAN:-} ]]; then echo "$TEST_PLAN"; exit 0; fi
        exec /usr/bin/apt-get "$@" ;;
    -y)
        /usr/bin/apt-get -s "$@" > /root/build-install-plan || exit 1
        exit 42 ;;
    *) exit 1 ;;
esac
MOCK
chmod 0755 /root/mock/apt-get
for plan in 'Remv libmysqlclient-dev [8.0]' 'Inst mariadb-server [1] (2)' 'Inst slurmctld [1] (2)' 'Inst bsdutils [1] (2)'; do
    answer=y
    if [[ $plan == 'Inst bsdutils '* ]]; then answer=n; fi
    check=$(mktemp -d /root/build-check.XXXXXXXX)
    if TEST_PLAN="$plan" SLURM_PACKAGE_DIR= scripts/slurm-packages.sh stage "$check" <<<"$answer"; then exit 1; fi
    test ! -e /root/build-install-plan
done
rc=0
SLURM_PACKAGE_DIR= scripts/slurm-packages.sh stage /root/build-check <<<y || rc=$?
test "$rc" = 42
grep -Fq 'libmysqlclient-dev' /root/build-install-plan
rm /root/mock/apt-get
export SLURM_USERS=student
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
sacctmgr -nP show assoc user=student format=Cluster,Account,User | grep -qxF 'lab-gpu-server|lab|student'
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
# Both SSH submissions and Hub jobs use the same Slurm user defaults.
install -d -o student -g student -m0700 /home/student/.slurm
sed 's/student@example.invalid/student@localhost/' slurm/user-defaults.example > /home/student/.slurm/defaults
chown student:student /home/student/.slurm/defaults
job=$(su -s /bin/bash - student -c 'sbatch --parsable --hold --wrap=true')
attrs=$(scontrol show job -o "$job")
[[ $attrs == *'MailUser=student@localhost'* && $attrs == *'MailType=END,FAIL'* ]]
echo '# local operator change' >> /etc/slurm/slurm.conf
if printf 'y\n' | scripts/setup-slurm.sh config/lab-server.toml /root/busy; then exit 1; fi
grep -qxF '# local operator change' /etc/slurm/slurm.conf
cmp /root/service-actions /root/actions-before-repeat
scancel -u student
sleep 1
sacctmgr -i modify qos where name=normal set Priority=99
cp -p /etc/slurm/slurm.conf /root/prior.conf
if printf 'y\nn\n' | scripts/setup-slurm.sh config/lab-server.toml /root/update; then exit 1; fi
cmp /root/prior.conf /etc/slurm/slurm.conf
scontrol ping | grep -F 'is UP'
scontrol show partition -o | grep -F 'State=UP'
test -s /root/update/slurm-accounting.sql
CONTAINER
