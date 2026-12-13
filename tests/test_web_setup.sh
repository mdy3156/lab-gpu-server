#!/usr/bin/env bash
# Installation and rollback in a disposable Noble host with a simulated supervisor.
set -euo pipefail
cd "$(dirname "$0")/.."
# Use the six audited native SchedMD .debs built by scripts/build-slurm-packages.sh.
# LAB_TEST_WEB_CONTAINER is an optional prewarmed disposable container with /src:ro.
debs=$(realpath "${LAB_TEST_SLURM_DEBS_DIR:?Set LAB_TEST_SLURM_DEBS_DIR to the pinned Slurm .deb directory}")
if [[ -n ${LAB_TEST_WEB_CONTAINER:-} ]]; then
    docker exec "$LAB_TEST_WEB_CONTAINER" mkdir -p /fixture-debs
    docker cp "$debs/." "$LAB_TEST_WEB_CONTAINER:/fixture-debs"
    launch=(docker exec -i "$LAB_TEST_WEB_CONTAINER" bash -se)
else
    launch=(docker run --rm --privileged -i -v "$PWD:/src:ro" -v "$debs:/fixture-debs:ro" ubuntu:24.04 bash -se)
fi
"${launch[@]}" <<'CONTAINER'
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
trap 'echo "Disposable web fixture failed at line $LINENO: $BASH_COMMAND" >&2' ERR
trap 'rc=$?; if (( rc )); then tail -n 100 /root/fixture-*.log /root/backups/web/run.*/health.log 2>/dev/null || :; fi' EXIT
apt-get update -qq
apt-get install -y --no-install-recommends mariadb-server munge ca-certificates curl python3-requests openssl nginx podman xz-utils >/root/fixture-apt.log 2>&1
packages=()
for name in slurm-smd{,-client,-slurmctld,-slurmdbd,-slurmd,-slurmrestd}; do
    candidates=(/fixture-debs/"${name}_"*_amd64.deb)
    [[ ${#candidates[@]} == 1 && -f ${candidates[0]} ]]
    packages+=("${candidates[0]}")
done
apt-get install -y --no-install-recommends "${packages[@]}" >>/root/fixture-apt.log 2>&1
install -d -m0700 /root/backups
mkdir -p /mock/services /opt/lab-server /etc/containers/containers.conf.d
cp -a /src/{scripts,systemd} /opt/lab-server/
export PATH=/mock:$PATH
export PORTAL_ADMINS=configuredadmin PORTAL_VPN_8443_CONFIRMED=yes
# The outer disposable container may not delegate a writable cgroup subtree.
printf '[containers]\ncgroups = "disabled"\n' >/etc/containers/containers.conf.d/99-fixture.conf
getent passwd slurm-web >/dev/null || useradd --system --no-create-home --shell /usr/sbin/nologin slurm-web
cat > /mock/systemctl <<'MOCK'
#!/bin/bash
set -e
action=$1; shift
while [[ ${1:-} == --* ]]; do shift; done
if [[ $# -gt 1 && ( $action == stop || $action == disable ) ]]; then
    for unit in "$@"; do "$0" "$action" "$unit"; done
    exit
fi
unit=${1:-}
[[ $unit != nginx ]] || unit=nginx.service
pidfile=/mock/services/pid-$unit
definition=/etc/systemd/system/$unit
property() { sed -n "s/^$1=//p" "$definition"; }
stop() {
    if [[ $unit == nginx.service && -s /run/nginx.pid ]]; then
        nginx -s stop
        for _ in {1..100}; do [[ -s /run/nginx.pid ]] || break; sleep 0.1; done
    fi
    # Mirror PartOf/After ordering so the gateway drops the agent network before removal.
    case $unit in
        lab-slurmrestd.service) "$0" stop lab-slurm-web-agent.service ;;
        lab-slurm-web-agent.service) "$0" stop lab-slurm-web-gateway.service ;;
    esac
    if [[ -f $pidfile ]]; then
        if [[ -f $definition ]]; then
            read -ra stop_cmd <<< "$(property ExecStop)"
            if (( ${#stop_cmd[@]} )); then "${stop_cmd[@]}"; fi
        fi
        kill "$(cat "$pidfile")" 2>/dev/null || :
        rm -f "$pidfile"
        case $unit in
            lab-slurm-web-agent.service|lab-slurm-web-gateway.service)
                for _ in {1..100}; do
                    podman container exists "${unit%.service}" || break
                    sleep 0.1
                done ;;
        esac
    fi
    rm -f "/mock/services/active-$unit"
}
case $action in
 is-active|is-enabled)
    state=${action#is-}
    if [[ -e /mock/services/$state-$unit ]]; then echo "$state"; else echo inactive; exit 1; fi;;
 enable) touch "/mock/services/enabled-$unit";;
 disable) rm -f "/mock/services/enabled-$unit";;
 stop) stop;;
 start|restart|reload-or-restart)
    if [[ $action == restart ]]; then
        if [[ $unit == nginx.service && ${FIXTURE_FAIL_NGINX_RESTART:-} == yes ]]; then exit 1; fi
        stop
    fi
    if [[ $unit == nginx.service ]]; then
        if [[ $action == reload-or-restart && ${FIXTURE_FAIL_NGINX_RELOAD:-} == yes ]]; then exit 1; fi
        if [[ -s /run/nginx.pid ]]; then nginx -s reload; else nginx; fi
    elif [[ $unit == lab-status.service ]]; then
        install -d -m0750 -g www-data /run/lab-status{,/resources}
        echo 'old report contains other users jobs' >/run/lab-status/index.html
        printf '%s\n' 'fixture report' 'CPU・RAM の実使用率' >/run/lab-status/resources/index.html
        chgrp www-data /run/lab-status/resources/index.html
        chmod 0640 /run/lab-status/resources/index.html
    elif [[ -f $definition && ! -f $pidfile ]]; then
        read -ra command <<< "$(property ExecStart)"
        if (( ${#command[@]} )); then
            user=$(property User); user=${user:-root}
            group=$(property Group); group=${group:-$(id -gn "$user")}
            rundir=$(property RuntimeDirectory)
            if [[ -n $rundir ]]; then
                mode=$(property RuntimeDirectoryMode)
                install -d -m "${mode:-0755}" -o "$user" -g "$group" "/run/$rundir"
            fi
            read -ra pre <<< "$(property ExecStartPre)"
            if (( ${#pre[@]} )); then
                "${pre[@]}"
                # systemd sets RuntimeDirectory ownership for ExecStart again.
                if [[ -n $rundir ]]; then chown "$user:$group" "/run/$rundir"; fi
            fi
            mask=$(property UMask)
            (umask "${mask:-0022}"; exec setpriv --reuid "$user" --regid "$group" --clear-groups "${command[@]}") \
                >>"/root/fixture-${unit%.service}.log" 2>&1 9>&- &
            echo $! >"$pidfile"
            case $unit in
                lab-slurm-web-agent.service)
                    for _ in {1..100}; do
                        if [[ $(podman inspect -f '{{.State.Running}}' lab-slurm-web-agent 2>/dev/null || :) == true ]]; then break; fi
                        sleep 0.1
                    done ;;
                lab-slurmrestd.service|lab-portal.service)
                    [[ $unit == lab-slurmrestd.service ]] && socket=/run/lab-slurmrestd/rest.sock || socket=/run/lab-portal/auth.sock
                    for _ in {1..100}; do [[ -S $socket ]] && break; sleep 0.1; done ;;
            esac
        fi
    fi
    touch "/mock/services/active-$unit";;
esac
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
install -d -o slurm -g slurm /var/lib/slurm/slurmctld
install -d -o munge -g munge /run/munge
runuser -u munge -- munged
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
service mariadb start
mariadb </src/slurm/accounting.sql
sed "s/\${node}/$(hostname -s)/g" /src/slurm/slurmdbd.conf.template > /etc/slurm/slurmdbd.conf
chown slurm:slurm /etc/slurm/slurmdbd.conf
chmod 0600 /etc/slurm/slurmdbd.conf
slurmdbd
for _ in {1..30}; do sacctmgr -n show cluster >/dev/null 2>&1 && break; sleep 1; done
sacctmgr -i add cluster lab-gpu-server
sacctmgr -i add account lab
for user in student peer labadmin configuredadmin; do sacctmgr -i add user "$user" account=lab; done
slurmctld
echo 'student:fixturepass' | chpasswd
printf 'old:%s\n' "$(openssl passwd -apr1 fixturepass)" >/etc/nginx/lab-status.htpasswd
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
if [[ ${FIXTURE_FAIL_8443_PROBE:-} == yes && ${!#} == https://localhost:8443/status/api/clusters ]]; then exit 7; fi
exec /usr/bin/curl "$@"
MOCK_CURL
chmod +x /mock/curl
if FIXTURE_FAIL_8443_PROBE=yes "${setup[@]}" </dev/null >/root/pre-scoped-failure.log 2>&1; then exit 1; fi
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
if FIXTURE_FAIL_NGINX_RELOAD=yes FIXTURE_FAIL_NGINX_RESTART=yes "${setup[@]}" </dev/null >/root/pre-scoped-restart-failure.log 2>&1; then exit 1; fi
grep -Fq 'Check the maintenance vhost before restarting Nginx' /root/pre-scoped-restart-failure.log
if systemctl is-active --quiet nginx.service; then exit 1; fi
for port in 443 8443; do
    result=$("${tls[@]}" --max-time 2 -o /dev/null -w '%{http_code}' "https://localhost:$port/status/" 2>/dev/null || :)
    [[ $result == 000 ]]
done
echo 'Pre-scoped rollback stopped both listeners when the maintenance restart failed'
# A failed podman run may leave a Created container. Only the pinned,
# auto-removed dashboard container with the private key mount is disposable.
agent=$(sed -n 's/^agent=//p' /src/slurm-web/run-slurm-web)
foreign=$(podman create --rm --name lab-slurm-web-agent "$agent")
if bash /src/slurm-web/run-slurm-web agent > /root/foreign.log 2>&1; then exit 1; fi
grep -Fq 'Refusing to replace' /root/foreign.log
podman rm "$foreign"
stale=$(podman create --rm --name lab-slurm-web-agent \
    --volume /etc/lab-server/slurm-web-keys/jwt.key:/jwt.key:ro "$agent")
# Retry from maintenance without a Hub process, packages or environment.
"${setup[@]}" </dev/null
[[ $(podman inspect --format '{{.Id}}' lab-slurm-web-agent) != "$stale" ]]
runuser -u www-data -- curl -fsS --unix-socket /run/lab-slurm-web/gateway.sock http://localhost/status/config.json
sha256sum -c /root/existing-tls
scontrol -V
podman ps --format '{{.Names}} {{.Image}}'
tls=(curl -sS --cacert /etc/ssl/certs/lab.crt)
hub_origin=https://localhost
origin=https://localhost:8443
base=$origin/status
[[ $("${tls[@]}" -o /dev/null -w '%{redirect_url}' https://localhost/hub/status/hardware/) == "$base/hardware/" ]]
for path in / /api/clusters /hardware/; do
    [[ $("${tls[@]}" -u old:fixturepass -o /dev/null -w '%{redirect_url}' "$base$path") == "$base/auth/login" ]]
done
"${tls[@]}" -fc /root/jar $base/auth/login >/dev/null
xsrf=$(awk '$6=="_xsrf" {print $7}' /root/jar)
"${tls[@]}" -b /root/jar -c /root/jar --data-urlencode "_xsrf=$xsrf" -H "Origin: $origin" --data username=student --data password=fixturepass \
    $base/auth/login >/dev/null
webcurl=("${tls[@]}" -f -b /root/jar)
for path in /status /status/api/clusters /hub/status/hardware/; do
    target=$path
    [[ $path != /status ]] || target=/status/
    [[ $path != /hub/status/* ]] || target=${path#/hub}
    [[ $("${tls[@]}" -b /root/jar -o /dev/null -w '%{redirect_url}' "$hub_origin$path") == "$origin$target" ]]
done
for path in /hub/health /hub/user/student /user/student/tree /_lab_status_session; do
    [[ $("${tls[@]}" -b /root/jar -o /dev/null -w '%{http_code}' "$origin$path") == 404 ]]
done
[[ $("${tls[@]}" -H 'Host: unconfigured.example.test' -o /dev/null -w '%{http_code}' "$base/") == 421 ]]
"${webcurl[@]}" -H "Origin: $hub_origin" -D /root/cors-headers -o /dev/null "$base/api/clusters"
! grep -qi '^Access-Control-Allow-' /root/cors-headers
[[ $("${tls[@]}" -b /root/jar -H "Origin: $hub_origin" -X OPTIONS -o /dev/null -w '%{http_code}' "$base/api/clusters") == 405 ]]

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
"${webcurl[@]}" "$base/config.json" | python3 -c 'import json,sys; c=json.load(sys.stdin); assert (c["API_SERVER"], c["VERSION"]) == ("https://localhost:8443/status", "8.0.0")'
"${webcurl[@]}" "$base/lab-gpu-server/jobs" >/root/index
grep -q 'href="/status/hardware/"' /root/index
asset=$(sed -n 's/.*<script [^>]*src="\([^"]*\)".*/\1/p' /root/index)
[[ $asset == /status/assets/*.js ]]
"${webcurl[@]}" "$origin$asset" >/root/bundle
grep -Fq 'api/pam/session' /root/bundle
"${webcurl[@]}" "$base/hardware/" | grep -qx 'fixture report'
/usr/bin/python3 /src/tests/fixtures/web_job_actions.py
for user in student labadmin; do
    LAB_STATUS_TEST_URL="$base" LAB_STATUS_TEST_CA=/etc/ssl/certs/lab.crt \
        LAB_STATUS_TEST_USER="$user" LAB_STATUS_TEST_PASSWORD=fixturepass \
        /usr/bin/python3 -m unittest discover -s /src/tests -p test_slurm_web.py -v
done
test ! -e /etc/nginx/lab-status-vpn-allow.conf
test ! -e /etc/apt/sources.list.d/rackslab.sources
sha256sum "$hub" /etc/nginx/{lab-server.d/status.conf,conf.d/lab-slurm-web.conf} >/root/preflight-config
if PORTAL_VPN_8443_CONFIRMED=no bash /src/scripts/setup-web.sh --preflight >/root/preflight-no-vpn.log 2>&1; then exit 1; fi
grep -Fq 'TCP 8443 requires' /root/preflight-no-vpn.log
sha256sum -c /root/preflight-config
if PORTAL_VPN_8443_CONFIRMED=no "${setup[@]}" </dev/null >/root/no-vpn.log 2>&1; then exit 1; fi
grep -Fq 'TCP 8443 requires' /root/no-vpn.log
printf 'server { listen 127.0.0.2:8443; }\n' >/etc/nginx/conf.d/conflicting-8443.conf
if "${setup[@]}" </dev/null >/root/conflicting-listener.log 2>&1; then exit 1; fi
grep -Fq 'TCP 8443 is already configured' /root/conflicting-listener.log
rm /etc/nginx/conf.d/conflicting-8443.conf
# The prior dashboard's extra allowlist remains cumulative with the shared HTTPS rules.
echo 'allow 127.0.0.2/32;' >/etc/nginx/lab-status-vpn-allow.conf
"${setup[@]}" </dev/null
for path in / /api/clusters /hardware/; do
    expect_denied "$base$path"
done
printf '%s\n' 'allow 127.0.0.1/32;' 'allow ::1/128;' >/etc/nginx/lab-status-vpn-allow.conf
"${setup[@]}" </dev/null
# A network rule attached to the Hub location also restricts its dashboard.
cp "$hub" /root/hub-before-acl
sed -i '/^    location \/ {/a\        allow 127.0.0.2;\n        deny all;' "$hub"
printf 'yes\n' | "${setup[@]}"
expect_denied "$hub_origin/hub/health"
for path in /status/ /status/auth/login /status/manage/1 /status/api/clusters /status/hardware/; do
    expect_denied "$origin$path"
done
cp /root/hub-before-acl "$hub"
"${setup[@]}" </dev/null
sha256sum /etc/nginx/lab-status{.htpasswd,-vpn-allow.conf} /etc/ssl/{certs/lab.crt,private/lab.key} \
    /etc/lab-server/slurm-web-keys/{jwt,session}.key /etc/slurm-web/gateway.ini /etc/lab-server/web.conf >/root/stable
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
sed -i '/^    location \/ {/a\        auth_basic "custom site";' "$hub"
sha256sum "$hub" >/root/custom-missing-include
if "${setup[@]}" </dev/null; then exit 1; fi
sha256sum -c /root/custom-missing-include
cp /root/custom-vhost "$hub"
echo '# site policy' >> /etc/slurm-web/policy.ini
if "${setup[@]}" </dev/null; then exit 1; fi
grep -Fxq '# site policy' /etc/slurm-web/policy.ini
sed -i '$d' /etc/slurm-web/policy.ini
if FIXTURE_FAIL_8443_PROBE=yes "${setup[@]}" </dev/null >/root/scoped-failure.log 2>&1; then exit 1; fi
grep -Fq 'Expected the protected Slurm-web route on HTTPS 8443' /root/scoped-failure.log
sha256sum -c /root/stable
grep -q '^map ' /etc/nginx/conf.d/lab-slurm-web.conf
grep -q 'listen 8443 ssl;' /etc/nginx/conf.d/lab-slurm-web.conf
systemctl is-active --quiet lab-slurm-web-gateway.service
# Updating the service can expire sessions. Log in again before testing logout.
"${tls[@]}" --retry 8 --retry-all-errors --retry-delay 1 --max-time 3 -fc /root/jar "$base/auth/login" >/dev/null
xsrf=$(awk '$6=="_xsrf" {print $7}' /root/jar)
"${tls[@]}" -fb /root/jar -c /root/jar -H "Origin: $origin" --data-urlencode "_xsrf=$xsrf" --data username=student --data password=fixturepass "$base/auth/login" >/dev/null
"${webcurl[@]}" "$base/hardware/" | grep -qx 'fixture report'
"${webcurl[@]}" -H "Origin: $origin" --data-urlencode "_xsrf=$xsrf" "$base/auth/logout" >/dev/null
[[ $("${tls[@]}" -b /root/jar -o /dev/null -w '%{http_code}' "$base/hardware/") == 302 ]]
CONTAINER
