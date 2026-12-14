#!/usr/bin/env bash
# Installation and rollback in a disposable Ubuntu 26.04 container with systemd.
set -euo pipefail
cd "$(dirname "$0")/.."
# Use the six audited native SchedMD .debs built by scripts/build-slurm-packages.sh.
# LAB_TEST_WEB_CONTAINER is an optional prewarmed disposable systemd container with /src:ro.
debs=$(realpath "${LAB_TEST_SLURM_DEBS_DIR:?Set LAB_TEST_SLURM_DEBS_DIR to the pinned Slurm .deb directory}")
fixture=${LAB_TEST_WEB_CONTAINER:-}
if [[ -z $fixture ]]; then
    image=$(docker build -q - <<'IMAGE'
FROM ubuntu:26.04
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends systemd systemd-sysv procps
IMAGE
)
    fixture=$(docker run -d --privileged --cgroupns=private --tmpfs /run --tmpfs /tmp \
        -e container=docker -v "$PWD:/src:ro" "$image" /sbin/init)
    trap 'docker rm -f "$fixture" >/dev/null' EXIT
fi
docker exec "$fixture" mkdir -p /fixture-debs
docker cp "$debs/." "$fixture:/fixture-debs"
docker exec -i "$fixture" bash -se <<'CONTAINER'
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
trap 'echo "Disposable web fixture failed at line $LINENO: $BASH_COMMAND" >&2' ERR
trap 'rc=$?; if (( rc )); then tail -n 40 /root/*.log /root/backups/web/run.*/health.log 2>/dev/null || :; journalctl -n 80 --no-pager; fi' EXIT
for _ in {1..100}; do [[ -S /run/systemd/private ]] && break; sleep 0.1; done
state=$(systemctl is-system-running --wait || :)
[[ $state == running || $state == degraded ]]
apt-get update -qq
apt-get install -y --no-install-recommends dbus mariadb-server munge ca-certificates curl python3-requests openssl nginx \
    patch nodejs npm sysstat python3-pamela python3-tornado python3-jwt gunicorn >/root/fixture-apt.log 2>&1
curl -fsSL https://pkgs.rackslab.io/keyring.asc -o /etc/apt/keyrings/rackslab.asc
echo 'deb [signed-by=/etc/apt/keyrings/rackslab.asc,2C7C5647ED8480198868C40273BD702ABF0CF2F8] https://pkgs.rackslab.io/deb ubuntu26.04 main slurmweb-8' >/etc/apt/sources.list.d/rackslab.list
apt-get update -qq
packages=(slurm-web-{agent,gateway}=8.0.0-1.ubuntu2604)
for name in slurm-smd{,-client,-slurmctld,-slurmdbd,-slurmd,-slurmrestd}; do
    candidates=(/fixture-debs/"${name}_"*_amd64.deb)
    [[ ${#candidates[@]} == 1 && -f ${candidates[0]} ]]
    packages+=("${candidates[0]}")
done
apt-get install -y --no-install-recommends "${packages[@]}" >>/root/fixture-apt.log 2>&1
systemctl disable --now slurm-web-agent slurm-web-gateway nginx
bash /src/scripts/build-slurm-web-ui.sh >/root/fixture-ui.log 2>&1
sha256sum /var/lib/dpkg/status /etc/apt/sources.list.d/rackslab.list >/root/installed
install -d -m0700 /root/backups
mkdir -p /mock /opt/lab-server
cp -a --no-preserve=ownership /src/{scripts,systemd} /opt/lab-server/
export PATH=/mock:$PATH
export PORTAL_ADMINS=configuredadmin  # Old environment overrides must not grant access.
# Inject only the Nginx failures under test. PID 1 manages all services.
cat > /mock/systemctl <<'MOCK'
#!/bin/bash
if [[ $2 == nginx || $2 == nginx.service ]]; then
    if [[ $1 == restart && ${FIXTURE_FAIL_NGINX_RESTART:-} == yes ]]; then exit 1; fi
    if [[ $1 == reload-or-restart && ${FIXTURE_FAIL_NGINX_RELOAD:-} == yes ]]; then exit 1; fi
    if [[ $1 == reload-or-restart && ${FIXTURE_SKIP_NGINX_RELOAD:-} == yes ]]; then exit 0; fi
fi
exec /usr/bin/systemctl "$@"
MOCK
chmod +x /mock/systemctl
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
# Real PAM users, Slurm accounting and held jobs, without a Hub or GPU node.
useradd -m student
useradd -m peer
useradd -m -G sudo labadmin
useradd -m configuredadmin
printf '%s\n' peer:fixturepass labadmin:fixturepass configuredadmin:fixturepass | chpasswd
mkdir -p /etc/slurm
getent passwd slurm >/dev/null || adduser --system --no-create-home --group slurm
install -d -o slurm -g slurm /var/lib/slurm/slurmctld
systemctl start dbus munge mariadb
cat >/etc/slurm/slurm.conf <<SLURM
ClusterName=lab-gpu-server
SlurmctldHost=$(hostname -s)
SlurmUser=slurm
AccountingStorageType=accounting_storage/slurmdbd
AccountingStorageHost=localhost
StateSaveLocation=/var/lib/slurm/slurmctld
NodeName=$(hostname -s) CPUs=1 State=UNKNOWN
PartitionName=all Nodes=ALL Default=YES State=UP
SLURM
mariadb </src/slurm/accounting.sql
sed "s/\${node}/$(hostname -s)/g" /src/slurm/slurmdbd.conf.template > /etc/slurm/slurmdbd.conf
chown slurm:slurm /etc/slurm/slurmdbd.conf
chmod 0600 /etc/slurm/slurmdbd.conf
systemctl start slurmdbd
for _ in {1..30}; do sacctmgr -n show cluster >/dev/null 2>&1 && break; sleep 1; done
sacctmgr -i add cluster lab-gpu-server
sacctmgr -i add account lab
for user in student peer labadmin configuredadmin; do sacctmgr -i add user "$user" account=lab; done
systemctl start slurmctld
echo 'student:fixturepass' | chpasswd
printf 'old:%s\n' "$(openssl passwd -apr1 fixturepass)" >/etc/nginx/lab-status.htpasswd
# The status collector runs normally with one synthetic GPU on the CPU-only host.
cat >/usr/local/bin/nvidia-smi <<'GPU'
#!/bin/sh
echo '<nvidia_smi_log><gpu><minor_number>0</minor_number><product_name>fixture GPU</product_name></gpu></nvidia_smi_log>'
GPU
chmod +x /usr/local/bin/nvidia-smi
# Model a previous managed all-job gateway, then fail activation after the
# candidate binds HTTPS so rollback must close rather than restore that gateway.
install -d -m0755 /etc/lab-server
sed -i '/^    location \/ {/a\        include /etc/nginx/lab-server.d/*.conf;' "$hub"
cat >/etc/nginx/conf.d/lab-slurm-web.conf <<'LEGACY'
server {
    listen 8443 ssl;
    server_name localhost;
    ssl_certificate /etc/ssl/certs/lab.crt;
    ssl_certificate_key /etc/ssl/private/lab.key;
    location = /status/hardware/ { return 200 "legacy unscoped jobs"; }
    location = /status/api/anonymous { return 200 "legacy anonymous token"; }
}
LEGACY
cp /etc/nginx/conf.d/lab-slurm-web.conf /root/fixture-legacy-vhost
printf '%s\n' localhost /etc/ssl/certs/lab.crt /etc/ssl/private/lab.key pam-portal-v1 >/etc/lab-server/web.conf
sha256sum /etc/nginx/conf.d/lab-slurm-web.conf >/etc/lab-server/web.sha256
systemctl start nginx
tls=(curl -sS --cacert /etc/ssl/certs/lab.crt)
for _ in {1..30}; do
    [[ $("${tls[@]}" https://localhost:8443/status/hardware/ 2>/dev/null || :) != 'legacy unscoped jobs' ]] || break
    sleep 0.1
done
[[ $("${tls[@]}" https://localhost:8443/status/hardware/) == 'legacy unscoped jobs' ]]
cat >/mock/curl <<'MOCK_CURL'
#!/bin/bash
if [[ ${FIXTURE_FAIL_443_PROBE:-} == yes && ${!#} == https://localhost/status/api/clusters ]]; then exit 7; fi
exec /usr/bin/curl "$@"
MOCK_CURL
chmod +x /mock/curl
if FIXTURE_FAIL_443_PROBE=yes "${setup[@]}" </dev/null >/root/pre-scoped-failure.log 2>&1; then exit 1; fi
grep -Fq 'Expected the protected Slurm-web route on HTTPS 443' /root/pre-scoped-failure.log
grep -Fq 'Legacy dashboard access is closed' /root/pre-scoped-failure.log
for _ in {1..30}; do
    [[ $("${tls[@]}" -o /dev/null -w '%{http_code}' https://localhost/status/) != 503 ]] || break
    sleep 0.1
done
[[ $("${tls[@]}" -o /dev/null -w '%{http_code}' https://localhost/status/) == 503 ]]
for path in /status/hardware/ /status/api/anonymous; do
    result=$("${tls[@]}" -o /dev/null -w '%{http_code}' "https://localhost:8443$path" 2>/dev/null || :)
    [[ $result != 200 ]]
done
echo 'Pre-scoped rollback closed 443 status and legacy 8443 hardware and anonymous routes'
# If the replacement restart itself fails with old workers still alive, stop
# Nginx entirely rather than returning to a broad pre-scoped gateway.
install -m0644 /root/fixture-legacy-vhost /etc/nginx/conf.d/lab-slurm-web.conf
systemctl reload-or-restart nginx
for _ in {1..30}; do
    [[ $("${tls[@]}" https://localhost:8443/status/hardware/ 2>/dev/null || :) != 'legacy unscoped jobs' ]] || break
    sleep 0.1
done
[[ $("${tls[@]}" https://localhost:8443/status/hardware/) == 'legacy unscoped jobs' ]]
# The last scoped release linked its units into /opt and used a managed launcher.
sed -i 's/^pam-portal-v1$/pam-scoped-v2/' /etc/lab-server/web.conf
launcher=/etc/lab-server/portal/run-slurm-web
install -D -m0644 /dev/null "$launcher"
sha256sum "$launcher" >>/etc/lab-server/web.sha256
legacy_units=(lab-slurm-web-agent.service lab-slurm-web-gateway.service)
for unit in "${legacy_units[@]}"; do
    cat >"/opt/lab-server/systemd/$unit" <<'UNIT'
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/bin/true
ExecStop=/usr/bin/touch /run/stopped-%n
[Install]
WantedBy=multi-user.target
UNIT
    ln -s "/opt/lab-server/systemd/$unit" "/etc/systemd/system/$unit"
    sha256sum "/etc/systemd/system/$unit" >>/etc/lab-server/web.sha256
done
systemctl daemon-reload
systemctl enable --now "${legacy_units[@]}"
if FIXTURE_FAIL_NGINX_RELOAD=yes FIXTURE_FAIL_NGINX_RESTART=yes "${setup[@]}" </dev/null >/root/pre-scoped-restart-failure.log 2>&1; then exit 1; fi
grep -Fq 'Check the maintenance vhost before restarting Nginx' /root/pre-scoped-restart-failure.log
test -f "$launcher"
for unit in "${legacy_units[@]}"; do
    test -f "/run/stopped-$unit"
    test -L "/etc/systemd/system/$unit"
    if systemctl is-active --quiet "$unit" || systemctl is-enabled --quiet "$unit"; then exit 1; fi
done
if systemctl is-active --quiet nginx.service; then exit 1; fi
for port in 443 8443; do
    result=$("${tls[@]}" --max-time 2 -o /dev/null -w '%{http_code}' "https://localhost:$port/status/" 2>/dev/null || :)
    [[ $result == 000 ]]
done
echo 'Pre-scoped rollback stopped both listeners when the maintenance restart failed'
# Upgrade a live managed listener and verify 8443 is retired on success.
install -m0644 /root/fixture-legacy-vhost /etc/nginx/conf.d/lab-slurm-web.conf
systemctl start nginx
[[ $("${tls[@]}" https://localhost:8443/status/hardware/) == 'legacy unscoped jobs' ]]
"${setup[@]}" </dev/null
grep -Fxq pam-native-v3 /etc/lab-server/web.conf
test ! -e "$launcher"
for unit in "${legacy_units[@]}"; do
    test ! -L "/etc/systemd/system/$unit"
    systemctl is-active --quiet "$unit"
    pid=$(systemctl show -p MainPID --value "$unit")
    grep -aq /usr/bin/gunicorn "/proc/$pid/cmdline"
    [[ $(readlink "/proc/$pid/ns/net") != $(readlink /proc/1/ns/net) ]]
done
runuser -u www-data -- curl -fsS --unix-socket /run/lab-slurm-web/gateway.sock http://localhost/status/config.json
sha256sum -c /root/existing-tls
scontrol -V
tls=(curl -sS --cacert /etc/ssl/certs/lab.crt)
origin=https://localhost
base=$origin/status
if "${tls[@]}" --max-time 2 -o /dev/null "$origin:8443/status/" 2>/dev/null; then
    exit 1
else
    [[ $? == 7 ]]  # Require a connection failure.
fi
for suffix in / '/hardware/?view=gpu&node=one'; do
    [[ $("${tls[@]}" -o /dev/null -w '%{redirect_url}' "$origin/hub/status$suffix") == "$base$suffix" ]]
done
for path in / /api/clusters /api/hardware /hardware/; do
    [[ $("${tls[@]}" -u old:fixturepass -o /dev/null -w '%{redirect_url}' "$base$path") == "$base/auth/login" ]]
done
"${tls[@]}" -fc /root/jar $base/auth/login >/dev/null
xsrf=$(awk '$6=="_xsrf" {print $7}' /root/jar)
"${tls[@]}" -b /root/jar -c /root/jar --data-urlencode "_xsrf=$xsrf" -H "Origin: $origin" --data username=student --data password=fixturepass \
    $base/auth/login >/dev/null
webcurl=("${tls[@]}" -f -b /root/jar)
[[ $("${webcurl[@]}" -o /dev/null -w '%{redirect_url}' "$base") == "$base/" ]]
[[ $("${webcurl[@]}" -o /dev/null -w '%{http_code}' "$base/") == 200 ]]
[[ $("${tls[@]}" -b /root/jar -o /dev/null -w '%{http_code}' "$origin/_lab_status_session") == 404 ]]
[[ $("${tls[@]}" -H 'Host: unconfigured.example.test' -o /dev/null -w '%{http_code}' "$base/") == 421 ]]
"${webcurl[@]}" -H "Origin: $origin:8443" -D /root/cors-headers -o /dev/null "$base/api/clusters"
if grep -qi '^Access-Control-Allow-' /root/cors-headers; then exit 1; fi
[[ $("${tls[@]}" -b /root/jar -H "Origin: $origin:8443" -X OPTIONS -o /dev/null -w '%{http_code}' "$base/api/clusters") == 405 ]]

expect_status() {
    local code
    for _ in {1..30}; do
        code=$(curl -sS --cacert /etc/ssl/certs/lab.crt -b /root/jar -o /dev/null -w '%{http_code}' "$1")
        [[ $code != "$2" ]] || return 0
        sleep 0.1
    done
    echo "$1: expected $2, got $code" >&2
    return 1
}
"${webcurl[@]}" "$base/config.json" | python3 -c 'import json,sys; c=json.load(sys.stdin); assert (c["API_SERVER"], c["VERSION"]) == ("https://localhost/status", "8.0.0")'
"${webcurl[@]}" "$base/lab-gpu-server/jobs" >/root/index
if grep -q 'href="/status/hardware/"' /root/index; then exit 1; fi
asset=$(sed -n 's/.*<script [^>]*src="\([^"]*\)".*/\1/p' /root/index)
[[ $asset == /status/assets/*.js ]]
"${webcurl[@]}" "$origin$asset" >/root/bundle
grep -Fq 'api/pam/session' /root/bundle
"${webcurl[@]}" "$base/api/hardware" | grep -F 'fixture GPU'
/usr/bin/python3 /src/tests/fixtures/web_job_actions.py
for user in student labadmin; do
    LAB_STATUS_TEST_URL="$base" LAB_STATUS_TEST_CA=/etc/ssl/certs/lab.crt \
        LAB_STATUS_TEST_USER="$user" LAB_STATUS_TEST_PASSWORD=fixturepass \
        /usr/bin/python3 -m unittest discover -s /src/tests -p test_slurm_web.py -v
done
test ! -e /etc/nginx/lab-status-vpn-allow.conf
sha256sum -c /root/installed
sha256sum "$hub" /etc/nginx/{lab-server.d/status.conf,conf.d/lab-slurm-web.conf} >/root/preflight-config
bash /src/scripts/setup-web.sh --preflight
sha256sum -c /root/preflight-config
# Another service may use the former dashboard port.
echo 'server { listen 127.0.0.2:8443; return 200 "unrelated"; }' >/etc/nginx/conf.d/unrelated-8443.conf
systemctl reload nginx
[[ $(curl --retry 5 --retry-connrefused --retry-delay 1 -fsS http://127.0.0.2:8443/) == unrelated ]]
"${setup[@]}" </dev/null
[[ $(curl -fsS http://127.0.0.2:8443/) == unrelated ]]
rm /etc/nginx/conf.d/unrelated-8443.conf
# An unchanged 302 must not validate a reload that never took effect.
echo 'allow 127.0.0.1/32;' >/etc/nginx/lab-status-vpn-allow.conf
if FIXTURE_SKIP_NGINX_RELOAD=yes "${setup[@]}" </dev/null >/root/no-reload.log 2>&1; then exit 1; fi
grep -Fq 'Expected the protected Slurm-web route on HTTPS 443' /root/no-reload.log
sha256sum -c /root/preflight-config
# The prior dashboard's extra allowlist remains cumulative with the shared HTTPS rules.
echo 'allow 127.0.0.2/32;' >/etc/nginx/lab-status-vpn-allow.conf
"${setup[@]}" </dev/null
for path in / /api/clusters /api/hardware /hardware/; do
    expect_status "$base$path" 403
done
printf '%s\n' 'allow 127.0.0.1/32;' 'allow ::1/128;' >/etc/nginx/lab-status-vpn-allow.conf
"${setup[@]}" </dev/null
# A network rule attached to the Hub location also restricts its dashboard.
cp "$hub" /root/hub-before-acl
sed -i '/^    listen 443 /a\    allow 127.0.0.1;\n    deny all;' "$hub"
"${setup[@]}" </dev/null
sed -i 's/allow 127.0.0.1;/allow 127.0.0.2;/' "$hub"
systemctl reload nginx
expect_status "$base/api/clusters" 403
cp /root/hub-before-acl "$hub"
sed -i '/^    location \/ {/a\        allow 127.0.0.2;\n        deny all;' "$hub"
printf 'yes\n' | "${setup[@]}"
expect_status "$origin/hub/health" 403
for path in /status/ /status/auth/login /status/manage/1 /status/api/clusters /status/api/storage /status/api/hardware /status/hardware/; do
    expect_status "$origin$path" 403
done
cp /root/hub-before-acl "$hub"
"${setup[@]}" </dev/null
sha256sum /etc/nginx/lab-status{.htpasswd,-vpn-allow.conf} /etc/ssl/{certs/lab.crt,private/lab.key} \
    /etc/lab-server/slurm-web-keys/{jwt,session}.key /etc/slurm-web/gateway.ini /etc/lab-server/web.conf >/root/stable
"${setup[@]}" </dev/null
sha256sum -c /root/stable
# A loopback health endpoint confirms the Hub proxy is restored after disabling it.
mkdir -p /root/upstream/hub
echo 'fixture Hub' >/root/upstream/hub/health
python3 -m http.server --bind 127.0.0.1 --directory /root/upstream 8000 >/root/upstream.log 2>&1 &
upstream=$!
MANAGE_HUB=no "${setup[@]}" </dev/null
expect_status "$origin/hub/health" 404
[[ $("${tls[@]}" -o /dev/null -w '%{redirect_url}' "$base/") == "$base/auth/login" ]]
"${setup[@]}" </dev/null
expect_status "$origin/hub/health" 200
[[ $("${tls[@]}" -f "$origin/hub/health") == 'fixture Hub' ]]
[[ $("${tls[@]}" -o /dev/null -w '%{redirect_url}' "$base/") == "$base/auth/login" ]]
# Same Hub, with a different upstream address spelling.
LAB_SETUP_HUB_HEALTH_URL=http://localhost:8000/hub/health "${setup[@]}" </dev/null
grep -Fq 'proxy_pass http://localhost:8000;' /etc/nginx/conf.d/lab-server-jupyterhub.conf
mkdir -p /root/upstream/prefix/hub
mv /root/upstream/{,prefix/}hub/health
LAB_SETUP_HUB_HEALTH_URL=http://localhost:8000/prefix/hub/health "${setup[@]}" </dev/null
kill "$upstream"
"${setup[@]}" </dev/null
echo '# site customization' >> /etc/nginx/conf.d/lab-server-jupyterhub.conf
"${setup[@]}" </dev/null
grep -Fxq '# site customization' "$hub"
cp "$hub" /root/custom-vhost
sed -i '/include \/etc\/nginx\/lab-server.d/d' "$hub"
sed -i '/^    location \/ {/a\        auth_basic "custom site";' "$hub"
sha256sum "$hub" >/root/custom-missing-include
if "${setup[@]}" </dev/null; then exit 1; fi
sha256sum -c /root/custom-missing-include
cp /root/custom-vhost "$hub"
echo '# site policy' >> /etc/slurm-web/policy.ini
if "${setup[@]}" </dev/null; then exit 1; fi
grep -Fxq '# site policy' /etc/slurm-web/policy.ini
sed -i '$d' /etc/slurm-web/policy.ini
if FIXTURE_FAIL_443_PROBE=yes "${setup[@]}" </dev/null >/root/scoped-failure.log 2>&1; then exit 1; fi
grep -Fq 'Expected the protected Slurm-web route on HTTPS 443' /root/scoped-failure.log
sha256sum -c /root/stable
grep -q '^map ' /etc/nginx/conf.d/lab-slurm-web.conf
if grep -Eq 'listen .*8443' /etc/nginx/conf.d/lab-slurm-web.conf; then exit 1; fi
systemctl is-active --quiet lab-slurm-web-gateway.service
# Updating the service can expire sessions. Log in again before testing logout.
"${tls[@]}" --retry 8 --retry-all-errors --retry-delay 1 --max-time 3 -fc /root/jar "$base/auth/login" >/dev/null
xsrf=$(awk '$6=="_xsrf" {print $7}' /root/jar)
"${tls[@]}" -fb /root/jar -c /root/jar -H "Origin: $origin" --data-urlencode "_xsrf=$xsrf" --data username=student --data password=fixturepass "$base/auth/login" >/dev/null
"${webcurl[@]}" "$base/api/hardware" | grep -F 'fixture GPU'
"${webcurl[@]}" -H "Origin: $origin" --data-urlencode "_xsrf=$xsrf" "$base/auth/logout" >/dev/null
[[ $("${tls[@]}" -b /root/jar -o /dev/null -w '%{http_code}' "$base/hardware/") == 302 ]]
# Run the public entry point with an independently maintained cluster and no Hub.
printf '%s\n' MANAGE_HUB=no MANAGE_WEB=yes MANAGE_SLURM=auto PORTAL_ADMINS=configuredadmin PORTAL_VPN_443_CONFIRMED=no SLURM_SYNC_USERS=no SSH_USERS=student ENABLE_SSH=yes >/etc/lab-server/setup.conf
chmod 0600 /etc/lab-server/setup.conf
useradd -m existinglogin
unit=/etc/systemd/system/lab-slurm-web-agent.service
before=$(systemctl show -p MainPID --value lab-slurm-web-agent)
echo '# local customization' >> "$unit"
if printf 'y\n' | /src/setup.sh --local >/root/custom-unit.log 2>&1; then exit 1; fi
grep -Fq 'Preserved customized unit:' /root/custom-unit.log
[[ $(systemctl show -p MainPID --value lab-slurm-web-agent) == "$before" ]]
sed -i '$d' "$unit"
for _ in 1 2; do
    printf 'y\n' | /src/setup.sh --local
    [[ $(curl --cacert /etc/ssl/certs/lab.crt -sS -o /dev/null -w '%{http_code}' https://localhost/hub/health) == 404 ]]
    [[ $("${tls[@]}" -o /dev/null -w '%{redirect_url}' "$base/") == "$base/auth/login" ]]
done
systemctl is-active --quiet lab-slurm-users.path
runuser -u student -- slurm-mail set student@localhost
grep -qx 'mail-user=student@localhost' /home/student/.slurm/defaults
sacctmgr -nP show assoc user=existinglogin format=Account,User | grep -qxF 'lab|existinglogin'
test ! -f "/etc/systemd/system/user-$(id -u student).slice.d/90-lab.conf"
useradd -m newlogin
for _ in {1..30}; do
    if sacctmgr -nP show assoc user=newlogin format=Account,User | grep -qxF 'lab|newlogin'; then break; fi
    sleep 1
done
sacctmgr -nP show assoc user=newlogin format=Account,User | grep -qxF 'lab|newlogin'
sha256sum -c /root/installed
sha256sum -c /root/existing-tls
CONTAINER
