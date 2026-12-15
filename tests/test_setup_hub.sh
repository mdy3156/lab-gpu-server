#!/usr/bin/env bash
# Exercise the installer with a real Hub, proxy and SQLite in a disposable container.
set -euo pipefail
cd "$(dirname "$0")/.."
docker run --rm -i -v "$PWD:/src:ro" ubuntu:26.04 bash -se <<'CONTAINER'
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y --no-install-recommends python3-venv ca-certificates curl nodejs npm sudo >/dev/null
npm install -g configurable-http-proxy@4
mkdir -p /root/mock /run/systemd/system /etc/systemd/system
export PATH=/root/mock:$PATH
cat > /root/mock/systemctl <<'MOCK'
#!/bin/bash
set -eu
case $1 in
  show) readlink -f /etc/systemd/system/jupyterhub.service | sed -n '\|/opt/|p' ;;
  is-active) test -f /run/fixture-hub ;;
  is-enabled) test -f /run/fixture-enabled ;;
  daemon-reload) : ;;
  enable|start)
    if [[ $1 == enable ]]; then touch /run/fixture-enabled; fi
    [[ ! -f /run/fixture-hub ]] || exit 0
    cd /opt/lab-server
    ./venv/bin/jupyterhub -f config/jupyterhub_config.py </dev/null >> /root/hub.log 2>&1 9>&- &
    echo $! > /run/fixture-hub ;;
  stop)
    if [[ -e /root/edit-during-stop ]]; then
      echo '# concurrent operator change' >> /opt/lab-server/config/lab-server.toml
      rm /root/edit-during-stop
    fi
    if [[ -e /run/fixture-hub ]]; then
      pid=$(cat /run/fixture-hub)
      kill "$pid" || :
      for _ in {1..40}; do [[ -s /proc/$pid/status ]] && ! grep -q '^State:.*Z' "/proc/$pid/status" || break; sleep 0.2; done
      rm /run/fixture-hub
    fi ;;
  *) exit 1 ;;
esac
MOCK
cat > /root/mock/systemd-run <<'MOCK'
#!/bin/sh
printf '/opt/lab-server/config/lab-server.toml\n\n'
MOCK
printf '#!/bin/sh\ncat /root/jobs\n' > /root/mock/squeue
printf '#!/bin/sh\necho normal\n' > /root/mock/sacctmgr
printf '#!/bin/sh\nexit 0\n' > /root/mock/sinfo
printf '#!/bin/sh\necho "slurm 26.11.0"\n' > /root/mock/scontrol
for cmd in apt apt-get npm pip podman; do
    printf '#!/bin/sh\ntouch /root/package-mutation\nexit 17\n' > "/root/mock/$cmd"
done
chmod 755 /root/mock/*
touch /root/jobs
cd /src
install -d /etc/lab-server
printf 'MANAGE_WEB=no\nMANAGE_SLURM=no\n' >/etc/lab-server/setup.conf
setup() { printf 'y\n' | ./setup.sh --local; }
# Start without Hub, then enable it and follow the standard upgrade path.
echo MANAGE_HUB=no >> /etc/lab-server/setup.conf
printf '%s\n' MANAGE_WEB=yes PORTAL_USERS=student >> /etc/lab-server/setup.conf
if setup >/root/restricted.log 2>&1; then exit 1; fi
grep -q 'PORTAL_USERS による制限' /root/restricted.log
sed -i '/^MANAGE_WEB=yes$/d' /etc/lab-server/setup.conf
sed -i 's/^PORTAL_USERS=.*/PORTAL_USERS=/' /etc/lab-server/setup.conf
printf '%s\n' SMTP_HOST=retired.invalid SMTP_PORT=587 SMTP_WRAPPER=no SMTP_SASL=yes >> /etc/lab-server/setup.conf
for cmd in sbm runmail; do
    echo "custom $cmd" >"/usr/local/bin/$cmd"
    if setup >/root/conflict.log 2>&1; then exit 1; fi
    grep -Fq "管理外のコマンドを確認してください: /usr/local/bin/$cmd" /root/conflict.log
    grep -Fxq "custom $cmd" "/usr/local/bin/$cmd"
    rm "/usr/local/bin/$cmd"
done
setup >/root/standalone.log 2>&1
for cmd in sbm runmail; do
    test -x "/usr/local/bin/$cmd"
    test "$(readlink "/usr/local/bin/$cmd")" = "/opt/lab-server/scripts/$cmd"
done
runmail --help | grep -Fq '使い方'
if runmail; then exit 1; else test "$?" = 2; fi
# No mail client in this fixture. The real program still runs and sets the status.
rc=0
runmail sh -c 'echo test >&2; exit 42' 2>/root/runmail.err || rc=$?
test "$rc" = 42
grep -Fxq test /root/runmail.err
grep -Fq 'メールを送信できませんでした' /root/runmail.err
grep -q 'SMTP_HOST は無視します' /root/standalone.log
sed -i '/^SMTP_/d' /etc/lab-server/setup.conf
test ! -e /run/fixture-hub && test ! -e /opt/lab-server/venv
test ! -e /opt/lab-server/requirements.txt && test -e /opt/lab-server/config/lab-server.toml
sed -i '/^MANAGE_HUB=no$/d' /etc/lab-server/setup.conf
printf '%s\n' localhost /etc/site.crt /etc/site.key hub-job-control-v1 >/etc/lab-server/web.conf
if setup >/root/legacy.log 2>&1; then exit 1; fi
grep -q 'MANAGE_WEB=yes' /root/legacy.log
rm /etc/lab-server/web.conf
if setup >/root/missing.log 2>&1; then exit 1; fi
grep -q 'Prepare the Hub virtual environment' /root/missing.log
test ! -e /run/fixture-hub
python3 -m venv /opt/lab-server/venv
/opt/lab-server/venv/bin/python -m pip install -r /src/requirements.txt >/dev/null
setup > /root/install.log 2>&1 || { cat /root/install.log /root/hub.log; exit 1; }
db=/opt/lab-server/state/jupyterhub.sqlite
test -s "$db"
test ! -e /opt/lab-server/config/job_control.py
test -s /opt/lab-server/slurm-web/slurm_actions.py
pid=$(cat /run/fixture-hub)
secret=$(sha256sum /opt/lab-server/state/jupyterhub_cookie_secret)
# A portal-only update must not interrupt a running Hub.
echo '# prior web revision' >> /opt/lab-server/slurm-web/slurm_actions.py
setup > /root/repeat.log
cmp /src/slurm-web/slurm_actions.py /opt/lab-server/slurm-web/slurm_actions.py
grep -q 'Hub 更新=0' /root/repeat.log
test "$pid" = "$(cat /run/fixture-hub)"
mkdir -p /var/lib/lab-server
touch /var/lib/lab-server/slurm-upgrade-in-progress
if setup >/root/partial.log 2>&1; then exit 1; fi
grep -q 'Interrupted migration' /root/partial.log
rm /var/lib/lab-server/slurm-upgrade-in-progress
test "$pid" = "$(cat /run/fixture-hub)"
sed -i 's/^jupyterhub==.*/jupyterhub==5.3.0/' /opt/lab-server/state/setup-hub.sha256
setup >/root/runtime.log
grep -q 'Hub 更新=1' /root/runtime.log
test "$pid" != "$(cat /run/fixture-hub)"
# Change a dependency to trigger an update, then edit the reviewed configuration
# during the stop. The previous Hub must restart with the operator's edit intact.
echo '# trigger update' >> /opt/lab-server/requirements.txt
touch /root/edit-during-stop
if setup >/root/concurrent.log 2>&1; then exit 1; fi
grep -q 'Hub の設定が確認中に変更' /root/concurrent.log
grep -qxF '# concurrent operator change' /opt/lab-server/config/lab-server.toml
pid=$(cat /run/fixture-hub)
# An update with an active session must leave the live process alone.
echo '# local setting' >> /opt/lab-server/config/lab-server.toml
echo '123 tester RUNNING' >/root/jobs
if setup >/root/busy.log 2>&1; then exit 1; fi
grep -q '123 tester RUNNING' /root/busy.log
test "$pid" = "$(cat /run/fixture-hub)"
: >/root/jobs
# Fail service activation after the snapshot and verify that recovery restarts the old Hub.
echo '# previous dependency set' >> /opt/lab-server/requirements.txt
sed -i '/^  enable|start)/a\    if [[ $1 == enable && -e /root/fail-start ]]; then rm /root/fail-start; exit 17; fi' /root/mock/systemctl
touch /root/fail-start
if setup >/root/rollback.log 2>&1; then exit 1; fi
test "$pid" != "$(cat /run/fixture-hub)"
test "$secret" = "$(sha256sum /opt/lab-server/state/jupyterhub_cookie_secret)"
test -s "$db"
grep -qxF '# local setting' /opt/lab-server/config/lab-server.toml
# The proxy can return 404 until the recovered Hub registers its route.
curl --noproxy '*' -fsS --retry 10 --retry-all-errors --retry-delay 1 http://127.0.0.1:8000/hub/health
test ! -e /root/package-mutation
echo 'Hub install, repeat, busy session guard and rollback passed.'
CONTAINER
