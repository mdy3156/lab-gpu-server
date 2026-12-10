#!/usr/bin/env bash
# Installation and rollback in a disposable Noble host with a simulated supervisor.
set -euo pipefail
cd "$(dirname "$0")/.."
docker run --rm -i -v "$PWD:/src:ro" ubuntu:24.04 bash -se <<'CONTAINER'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y --no-install-recommends slurmctld slurm-client munge gnupg curl ca-certificates python3-venv openssl nginx npm >/dev/null
install -d -m0700 /root/backups
mkdir -p /mock/services /opt/lab-server
cp -a /src/{scripts,systemd} /opt/lab-server/
export PATH=/mock:$PATH
# sysusers normally creates this package account from the systemd postinst.
useradd --system --no-create-home --shell /usr/sbin/nologin slurm-web
cat > /mock/systemctl <<'MOCK'
#!/bin/bash
action=$1; shift
while [[ ${1:-} == --* ]]; do shift; done
unit=${1:-}
case $action in
 is-active|is-enabled)
    state=${action#is-}
    if [[ -e /mock/services/$state-$unit ]]; then echo "$state"; else echo inactive; exit 1; fi;;
 enable) touch "/mock/services/enabled-$unit";;
 disable) rm -f "/mock/services/enabled-$unit";;
 stop) rm -f "/mock/services/active-$unit";;
 start|restart|reload-or-restart)
    touch "/mock/services/active-$unit"
    if [[ $unit == lab-portal.service ]]; then
        if [[ $action == restart && -f /run/fixture-portal.pid ]]; then kill "$(cat /run/fixture-portal.pid)"; fi
        if [[ $action == restart || ! -S /run/lab-portal/auth.sock ]]; then
            install -d -m0750 -g www-data /run/lab-portal
            setpriv --regid www-data --clear-groups /usr/bin/python3 -EsB /etc/lab-server/portal/portal.py > /root/portal.log 2>&1 &
            echo $! >/run/fixture-portal.pid
        fi
    fi
    if [[ $unit == nginx* ]]; then
        if [[ -s /run/nginx.pid ]]; then nginx -s reload; else nginx; fi
    fi
    if [[ $unit == lab-slurm-web-gateway.service && ! -S /run/lab-slurm-web/gateway.sock ]]; then
        install -d -m0750 -g www-data /run/lab-slurm-web
        uwsgi --plugin python3 --master --need-app --pidfile /run/fixture-gateway.pid --http-socket /run/lab-slurm-web/gateway.sock --chmod-socket=666 \
            --wsgi-file /usr/share/slurm-web/wsgi/gateway/slurm-web-gateway.py --daemonize /root/gateway.log
    elif [[ $unit == lab-slurm-web-gateway.service && $action == restart ]]; then
        kill -HUP "$(cat /run/fixture-gateway.pid)"
    fi
    if [[ $unit == lab-status.service ]]; then
        install -d -m0750 -g www-data /run/lab-status
        echo 'fixture report' >/run/lab-status/index.html
        chgrp www-data /run/lab-status/index.html
        chmod 0640 /run/lab-status/index.html
    fi;;
esac
MOCK
cat > /mock/curl <<'MOCK'
#!/bin/bash
case "${!#}" in
 http://localhost/api/anonymous) echo '{"token":"fixture"}';;
 http://localhost/api/agents/*/stats) cat >/dev/null; echo '{"jobs":{},"resources":{}}';;
 *) exec /usr/bin/curl "$@";;
esac
MOCK
chmod +x /mock/{systemctl,curl}
setup=(bash /src/scripts/setup-web.sh /root/backups)
# Exact previous vhost and pre-existing TLS pair; accept its detected values.
openssl req -x509 -nodes -newkey rsa:2048 -days 1 -subj /CN=localhost -addext subjectAltName=DNS:localhost \
    -out /etc/ssl/certs/lab.crt -keyout /etc/ssl/private/lab.key 2>/dev/null
sha256sum /etc/ssl/{certs/lab.crt,private/lab.key} >/root/existing-tls
sed -e s/__LAB_SERVER_NAME__/localhost/g -e s@__LAB_SERVER_TLS_CERT__@/etc/ssl/certs/lab.crt@g \
    -e s@__LAB_SERVER_TLS_KEY__@/etc/ssl/private/lab.key@g /src/tests/fixtures/nginx-acf775f.conf \
    >/etc/nginx/conf.d/lab-server-jupyterhub.conf
mkdir -p /etc/nginx/lab-server.d
sed 's|^location \^~ /status/|location = /status/|' /src/nginx/legacy-status.conf >/etc/nginx/lab-server.d/status.conf
hub=/etc/nginx/conf.d/lab-server-jupyterhub.conf
# A real PAM user and Hub. The previous password file must not grant access.
useradd -m student
useradd -m peer
useradd -m -G sudo labadmin
printf '%s\n' peer:fixturepass labadmin:fixturepass | chpasswd
mkdir -p /etc/slurm
install -d -o slurm -g slurm /var/lib/slurm/slurmctld
install -d -o munge -g munge /run/munge
runuser -u munge -- munged
cat >/etc/slurm/slurm.conf <<SLURM
ClusterName=lab-gpu-server
SlurmctldHost=$(hostname -s)
SlurmUser=slurm
StateSaveLocation=/var/lib/slurm/slurmctld
NodeName=$(hostname -s) CPUs=1 State=UNKNOWN
PartitionName=all Nodes=ALL Default=YES State=UP
SLURM
slurmctld
echo 'student:fixturepass' | chpasswd
printf 'old:%s\n' "$(openssl passwd -apr1 fixturepass)" >/etc/nginx/lab-status.htpasswd
# The dashboard must work with no Hub process, packages or environment.
apt-get install -y --no-install-recommends python3-requests >/dev/null
"${setup[@]}" </dev/null
sha256sum -c /root/existing-tls
tls=(curl -sS --cacert /etc/ssl/certs/lab.crt)
base=https://localhost/status
[[ $("${tls[@]}" -o /dev/null -w '%{redirect_url}' https://localhost/hub/status/hardware/) == "$base/hardware/" ]]
for path in / /api/anonymous /api/clusters /hardware/; do
    [[ $("${tls[@]}" -u old:fixturepass -o /dev/null -w '%{redirect_url}' "$base$path") == https://localhost/status/auth/login ]]
done
"${tls[@]}" -fc /root/jar https://localhost/status/auth/login >/dev/null
xsrf=$(awk '$6=="_xsrf" {print $7}' /root/jar)
"${tls[@]}" -b /root/jar -c /root/jar --data-urlencode "_xsrf=$xsrf" -H "Origin: https://localhost" --data username=student --data password=fixturepass \
    https://localhost/status/auth/login >/dev/null
webcurl=("${tls[@]}" -f -b /root/jar)
expect_denied() {
    local code
    for _ in {1..30}; do
        code=$(curl -sS --cacert /etc/ssl/certs/lab.crt -b /root/jar -o /dev/null -w '%{http_code}' "$1")
        [[ $code != 403 ]] || return 0
        sleep 0.1
    done
    echo "$1: expected 403, got $code" >&2
    return 1
}
"${webcurl[@]}" "$base/config.json" | python3 -c 'import json,sys; assert json.load(sys.stdin)["API_SERVER"] == "https://localhost/status"'
"${webcurl[@]}" "$base/lab-gpu-server/jobs" >/root/index
grep -q 'href="/status/hardware/"' /root/index
asset=$(sed -n 's/.*<script [^>]*src="\([^"]*\)".*/\1/p' /root/index)
[[ $asset == /status/assets/*.js ]]
"${webcurl[@]}" "https://localhost$asset" >/root/bundle
grep -Fq '"/status/config.json"' /root/bundle
"${webcurl[@]}" "$base/hardware/" | grep -qx 'fixture report'
/usr/bin/python3 /src/tests/fixtures/web_job_actions.py
test ! -e /etc/nginx/lab-status-vpn-allow.conf
# The prior dashboard's extra allowlist remains cumulative with the shared HTTPS rules.
echo 'allow 127.0.0.2/32;' >/etc/nginx/lab-status-vpn-allow.conf
"${setup[@]}" </dev/null
for path in / /api/anonymous /api/clusters /hardware/; do
    expect_denied "$base$path"
done
echo 'allow 127.0.0.1/32;' >/etc/nginx/lab-status-vpn-allow.conf
"${setup[@]}" </dev/null
# A network rule attached to the Hub location also restricts its dashboard.
cp "$hub" /root/hub-before-acl
sed -i '/^    location \/ {/a\        allow 127.0.0.2;\n        deny all;' "$hub"
printf 'yes\n' | "${setup[@]}"
for path in /hub/health /status/ /status/auth/login /status/manage/1 /status/api/anonymous /status/hardware/; do
    expect_denied "https://localhost$path"
done
cp /root/hub-before-acl "$hub"
"${setup[@]}" </dev/null
sha256sum /etc/nginx/lab-status{.htpasswd,-vpn-allow.conf} /etc/ssl/{certs/lab.crt,private/lab.key} \
    /var/lib/slurm-web/jwt.key /etc/slurm-web/gateway.ini /etc/lab-server/web.conf >/root/stable
"${setup[@]}" </dev/null
sha256sum -c /root/stable
# Same real Hub, with a different upstream address spelling.
LAB_SETUP_HUB_HEALTH_URL=http://localhost:8000/hub/health "${setup[@]}" </dev/null
grep -Fq 'proxy_pass http://localhost:8000;' /etc/nginx/conf.d/lab-server-jupyterhub.conf
"${setup[@]}" </dev/null
echo '# site customization' >> /etc/nginx/conf.d/lab-server-jupyterhub.conf
"${setup[@]}" </dev/null
grep -Fxq '# site customization' "$hub"
cp "$hub" /root/custom-vhost
sed -i '/include \/etc\/nginx\/lab-server.d/d' "$hub"
sha256sum "$hub" >/root/custom-missing-include
if "${setup[@]}" </dev/null; then exit 1; fi
sha256sum -c /root/custom-missing-include
cp /root/custom-vhost "$hub"
echo '# site policy' >> /etc/slurm-web/policy.ini
if "${setup[@]}" </dev/null; then exit 1; fi
grep -Fxq '# site policy' /etc/slurm-web/policy.ini
sed -i '$d' /etc/slurm-web/policy.ini
if printf 'yes\n' | LAB_SERVER_NAME=bad-cert.test "${setup[@]}" >/root/bad-cert.log 2>&1; then exit 1; fi
grep -Fq 'Expected the protected Slurm-web route on HTTPS 443' /root/bad-cert.log
sha256sum -c /root/stable
grep -q '^map ' /etc/nginx/conf.d/lab-slurm-web.conf
if grep -R -q 'listen 8443' /etc/nginx/conf.d; then exit 1; fi
systemctl is-active --quiet lab-slurm-web-gateway.service
# Updating the service can expire sessions. Log in again before testing logout.
"${tls[@]}" -fc /root/jar "$base/auth/login" >/dev/null
xsrf=$(awk '$6=="_xsrf" {print $7}' /root/jar)
"${tls[@]}" -fb /root/jar -c /root/jar -H 'Origin: https://localhost' --data-urlencode "_xsrf=$xsrf" --data username=student --data password=fixturepass "$base/auth/login" >/dev/null
"${webcurl[@]}" "$base/hardware/" | grep -qx 'fixture report'
"${webcurl[@]}" -H 'Origin: https://localhost' --data-urlencode "_xsrf=$xsrf" "$base/auth/logout" >/dev/null
[[ $("${tls[@]}" -b /root/jar -o /dev/null -w '%{http_code}' "$base/hardware/") == 302 ]]
CONTAINER
