#!/usr/bin/env bash
# Installation and rollback in a disposable Noble host with a simulated supervisor.
set -euo pipefail
cd "$(dirname "$0")/.."
docker run --rm -i -v "$PWD:/src:ro" ubuntu:24.04 bash -se <<'CONTAINER'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y --no-install-recommends slurmctld gnupg curl ca-certificates python3 openssl nginx >/dev/null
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
    if [[ $unit == nginx* ]]; then
        if [[ -s /run/nginx.pid ]]; then nginx -s reload; else nginx; fi
    fi
    if [[ $unit == lab-status.service ]]; then
        mkdir -p /run/lab-status; echo 'fixture report' >/run/lab-status/index.html
    fi;;
esac
MOCK
cat > /mock/curl <<'MOCK'
#!/bin/bash
case "${!#}" in
 http://localhost/api/anonymous) echo '{"token":"fixture"}';;
 http://localhost/api/agents/*/stats) cat >/dev/null; echo '{"jobs":{},"resources":{}}';;
 https://localhost:8443/api/anonymous) echo 401;;
 https://bad-cert.test:8443/api/anonymous) exit 60;;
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
sed 's|^location \^~ /status/|location = /status/|' /src/nginx/status.conf >/etc/nginx/lab-server.d/status.conf
hub=/etc/nginx/conf.d/lab-server-jupyterhub.conf
sha256sum "$hub" > /root/before-defer
printf '%s\n' '' '' '' '' | "${setup[@]}" > /root/deferred
grep -Fq 'Web 設定を見送りました' /root/deferred
sha256sum -c /root/before-defer
test ! -e /etc/nginx/lab-status-vpn-allow.conf
test ! -e /etc/nginx/conf.d/lab-slurm-web.conf
test ! -e /etc/lab-server/web.conf
test -z "$(ls -A /mock/services)"
printf '%s\n' '' '' '' invalid 0.0.0.0/0 127.0.0.1/32 viewer fixturepass fixturepass |
    "${setup[@]}"
test "$(cat /etc/nginx/lab-status-vpn-allow.conf)" = 'allow 127.0.0.1/32;'
sha256sum -c /root/existing-tls
for path in /status/ /status/index.html; do
    test "$(curl -sS --cacert /etc/ssl/certs/lab.crt -o /dev/null -w '%{redirect_url}' "https://localhost$path")" = https://localhost:8443/
done
sha256sum /etc/nginx/lab-status{.htpasswd,-vpn-allow.conf} /etc/ssl/{certs/lab.crt,private/lab.key} \
    /var/lib/slurm-web/jwt.key /etc/slurm-web/gateway.ini /etc/lab-server/web.conf >/root/stable
"${setup[@]}" </dev/null
sha256sum -c /root/stable
LAB_SETUP_HUB_HEALTH_URL=http://127.0.0.1:9001/hub/health "${setup[@]}" </dev/null
grep -Fq 'proxy_pass http://127.0.0.1:9001;' /etc/nginx/conf.d/lab-server-jupyterhub.conf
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
if LAB_SERVER_NAME=bad-cert.test "${setup[@]}" </dev/null; then exit 1; fi
sha256sum -c /root/stable
grep -Fq 'server_name localhost;' /etc/nginx/conf.d/lab-slurm-web.conf
systemctl is-active --quiet lab-slurm-web-gateway.service
CONTAINER
