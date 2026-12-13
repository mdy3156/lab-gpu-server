#!/usr/bin/env bash
# Install/update the optional HTTPS portal from a synced checkout.
set -euo pipefail
umask 077

die() { echo "$*" >&2; exit 1; }
ask() {
  local answer
  read -r -p "$1 [$2]: " answer || die "Input required: $1"
  REPLY=${answer:-$2}
}

root=$(cd "$(dirname "$0")/.." && pwd -P)
[[ $EUID == 0 && $# == 1 ]] || die "Usage: sudo bash scripts/setup-web.sh {--preflight|BACKUP_DIR}"
bash "$root/scripts/check-prerequisites.sh" client
for package in python3-slurm-web slurm-web-agent slurm-web-gateway; do
  installed=$(dpkg-query -W -f='${db:Status-Status} ${Version}' "$package" 2>/dev/null || :)
  [[ $installed == "installed 8.0.0-1.ubuntu2604" ]] ||
    die "Require Rackslab $package 8.0.0-1.ubuntu2604, found ${installed:-missing}."
done
for package in sysstat nginx curl openssl gunicorn python3-pamela python3-tornado python3-jwt; do
  [[ $(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null) == installed ]] ||
    die "Missing web prerequisite: $package"
done
[[ -x /usr/bin/gunicorn && -x /usr/bin/slurm-web && -r /usr/share/slurm-web/wsgi/gateway/slurm-web-gateway.py ]] ||
  die "Missing Gunicorn or Rackslab executables or gateway WSGI module."
/usr/bin/python3 -IB -c 'import gunicorn, jwt, pamela, tornado, slurmweb.apps.agent, slurmweb.apps.gateway'
case $(getent passwd slurm-web | cut -d: -f7) in
  */nologin|*/false) ;;
  *) die "Require the non-interactive slurm-web package account." ;;
esac
[[ $(id -u slurm-web) != 0 && $(id -gn slurm-web) == slurm-web ]] ||
  die "Review the slurm-web account and primary group."
preflight=0
if [[ $1 == --preflight ]]; then
  preflight=1
  backup=$(mktemp -d /var/tmp/lab-web-preflight.XXXXXXXX)
  trap 'rm -rf -- "$backup"' EXIT
else
  [[ -d $1 ]] || die "Expected an existing backup directory."
  backup_root=$(realpath -e "$1")
  [[ $(stat -c '%u:%a' "$backup_root") == 0:700 ]] || die "Use a root-owned mode 0700 backup directory."
  exec 9>/run/lab-nginx.lock
  flock -x 9
  install -d -m0700 "$backup_root/web"
  backup=$(mktemp -d "$backup_root/web/run.XXXXXXXX")
  mkdir -m0700 "$backup/files"
  touch "$backup/changed" "$backup/units"
  echo "Web backup and candidates: $backup"
fi
for unit in slurm-web-agent slurm-web-gateway; do
  if systemctl is-active --quiet "$unit" || systemctl is-enabled --quiet "$unit" 2>/dev/null; then
    die "Existing vendor $unit service uses the same configuration. Schedule its migration first."
  fi
done
work=$backup/candidate
site=/etc/lab-server/web.conf
hashes=/etc/lab-server/web.sha256
hub=/etc/nginx/conf.d/lab-server-jupyterhub.conf
units=(lab-portal.service lab-slurmrestd.service lab-slurm-web-agent.service lab-slurm-web-gateway.service lab-status.timer)

# Plain values, never evaluated as shell input.
if [[ -e $site ]]; then
  mapfile -t settings < "$site"
  [[ ${#settings[@]} == 3 || ( ${#settings[@]} == 4 && ${settings[3]} =~ ^(hub-job-control-v1|pam-portal-v1|pam-scoped-v2|pam-native-v3)$ ) ]] ||
    die "Unknown web settings in $site"
  LAB_SERVER_NAME=${LAB_SERVER_NAME:-${settings[0]}}
  LAB_SERVER_TLS_CERT=${LAB_SERVER_TLS_CERT:-${settings[1]}}
  LAB_SERVER_TLS_KEY=${LAB_SERVER_TLS_KEY:-${settings[2]}}
else
  # Use a single literal directive from a pre-existing lab vhost as a default.
  existing() {
    local value=
    if [[ -f $hub ]]; then
      value=$(awk -v key="$1" '$1 == key && NF == 2 {sub(/;$/, "", $2); print $2; exit}' "$hub")
    fi
    if [[ -z $value || $value == _ ]]; then value=$2; fi
    printf '%s' "$value"
  }
  LAB_SERVER_NAME=${LAB_SERVER_NAME:-$(existing server_name "$(hostname -f)")}
  LAB_SERVER_TLS_CERT=${LAB_SERVER_TLS_CERT:-$(existing ssl_certificate /etc/ssl/certs/lab-server.crt)}
  LAB_SERVER_TLS_KEY=${LAB_SERVER_TLS_KEY:-$(existing ssl_certificate_key /etc/ssl/private/lab-server.key)}
fi
echo "HTTPS: $LAB_SERVER_NAME  証明書: $LAB_SERVER_TLS_CERT  秘密鍵: $LAB_SERVER_TLS_KEY"
LAB_SERVER_NAME=${LAB_SERVER_NAME,,}
export LAB_SERVER_NAME LAB_SERVER_TLS_CERT LAB_SERVER_TLS_KEY
portal_origin=https://$LAB_SERVER_NAME:8443
bash "$root/scripts/stage-slurm-web.sh" "$work"
ui=$(sed -n 's/^path=//p' "$work/gateway.ini")
if [[ ! -d $ui/assets || ! -s $ui/index.html ]] ||
   ! runuser -u slurm-web -- grep -Fq 'src="/status/assets/' "$ui/index.html"; then
  die "Prepare the patched Slurm-web UI at $ui before setup."
fi
[[ -z $(find "$ui" \( ! -user root -o -perm /022 -o ! -type f ! -type d \) -print -quit) ]] ||
  die "Unsafe Slurm-web UI files in $ui."
printf '%s\n' "$LAB_SERVER_NAME" "$LAB_SERVER_TLS_CERT" "$LAB_SERVER_TLS_KEY" pam-native-v3 > "$work/web.conf"
# Match the Hub endpoint that the parent verified, including site-specific ports.
health_url=${LAB_SETUP_HUB_HEALTH_URL:-http://127.0.0.1:8000/hub/health}
origin_pattern='^(https?://([a-zA-Z0-9.-]+|\[[0-9a-fA-F:]+\])(:[0-9]+)?)/'
[[ $health_url =~ $origin_pattern ]] || die "Invalid Hub upstream URL"
upstream=${BASH_REMATCH[1]}
sed -e "s|__LAB_SERVER_NAME__|$LAB_SERVER_NAME|g" -e "s|__LAB_SERVER_TLS_CERT__|$LAB_SERVER_TLS_CERT|g" \
    -e "s|__LAB_SERVER_TLS_KEY__|$LAB_SERVER_TLS_KEY|g" -e "s|proxy_pass http://127.0.0.1:8000;|proxy_pass $upstream;|" "$root/nginx/jupyterhub.conf" > "$work/hub.conf"

# Preserve stock Hub settings and transfer its effective literal network rules.
# Unknown includes may add auth or access rules that cannot be copied safely.
for extra in /etc/nginx/lab-server.d/*.conf; do
  [[ ! -e $extra && ! -L $extra || $extra == /etc/nginx/lab-server.d/status.conf ]] ||
    die "Preserved custom Hub snippet $extra. Merge its access restrictions into the Hub and dashboard site ACL before retrying."
done
nginx -T >"$work/nginx-before.conf" 2>"$backup/nginx-before.log" ||
  die "Existing Nginx configuration must pass nginx -t before enabling port 8443."
if grep -Fq 'conflicting server name' "$backup/nginx-before.log"; then
  die "Resolve existing conflicting Nginx server names before enabling port 8443."
fi
python3 "$root/scripts/render-slurm-web-origin.py" "$hub" "$work/hub.conf" "$work/lab-slurm-web.conf" \
  "$work/nginx-before.conf" /etc/nginx/conf.d/lab-slurm-web.conf

status_snippet=/etc/nginx/lab-server.d/status.conf
web_map=/etc/nginx/conf.d/lab-slurm-web.conf
legacy_status() {
  cmp -s "$root/nginx/status-maintenance.conf" "$1" ||
  cmp -s "$root/nginx/legacy-status.conf" "$1" ||
  sed 's|^location \^~ /status/|location = /status/|' "$root/nginx/legacy-status.conf" | cmp -s - "$1"
}
managed_file() {
  local current
  current=$(sha256sum -- "$1") || return 1
  [[ -f $hashes ]] && grep -Fxq -- "$current" "$hashes"
}
check_merge() {
  local candidate=$1 installed=$2
  [[ -e $installed || -L $installed ]] || return 0
  [[ ! -L $installed && -f $installed ]] ||
    die "Preserved non-regular $installed. Merge the dedicated port 8443 configuration manually."
  cmp -s "$candidate" "$installed" && return 0
  if managed_file "$installed"; then return 0; fi
  if [[ $installed == "$status_snippet" ]] && legacy_status "$installed"; then return 0; fi
  if [[ $installed == "$web_map" && ! -s $installed ]] &&
      cmp -s "$root/nginx/status-maintenance.conf" "$status_snippet"; then return 0; fi
  die "Preserved customized $installed. Review the port 8443 dashboard template and merge its ACL separately before retrying."
}
check_merge "$work/status.conf" "$status_snippet"
check_merge "$work/lab-slurm-web.conf" "$web_map"
python3 - "${LAB_SERVER_CONFIG:-$root/config/lab-server.toml}" > "$work/portal.json" <<'PYCONF'
import json, os, sys, tomllib
with open(sys.argv[1], "rb") as src:
    settings = tomllib.load(src)
hub = settings["jupyterhub"]
admins = os.environ["PORTAL_ADMINS"].split() if "PORTAL_ADMINS" in os.environ else hub["admin_users"]
if not isinstance(admins, list) or not all(isinstance(name, str) for name in admins):
    sys.exit("jupyterhub.admin_users must be a list of Linux user names")
if type(hub["allow_all"]) is not bool:
    sys.exit("jupyterhub.allow_all must be true or false")
users = os.getenv("PORTAL_USERS", "").split() or None
if users is None and (hub["authenticator_class"] not in ("pam", "jupyterhub.auth.PAMAuthenticator") or not hub["allow_all"]):
    sys.exit("Set PORTAL_USERS in setup.conf before migrating a restricted or customized Hub login policy.")
print(json.dumps(dict(host=os.environ["LAB_SERVER_NAME"] + ":8443", users=users, admins=admins,
                      lab_hub_job_name=settings["slurm"]["job_name"])))
PYCONF

portal_dir=/etc/lab-server/portal
launcher=$portal_dir/run-slurm-web
if [[ -e $launcher || -L $launcher ]]; then
  if [[ ! -f $launcher || -L $launcher ]] || ! managed_file "$launcher"; then
    die "Preserved customized $launcher"
  fi
fi
for unit in "${units[@]}" lab-status.service; do
  dest=/etc/systemd/system/$unit
  if [[ -L $dest ]]; then
    if [[ $(realpath -e "$dest") != "/opt/lab-server/systemd/$unit" ]] || ! managed_file "$dest"; then
      die "Preserved unmanaged unit link: $dest"
    fi
  elif [[ -e $dest ]]; then
    [[ -f $dest && $(stat -c %u "$dest") == 0 && -z $(find "$dest" -perm /022 -print) ]] ||
      die "Unsafe unit file: $dest"
    cmp -s "$root/systemd/$unit" "$dest" || managed_file "$dest" ||
      die "Preserved customized unit: $dest"
  fi
done
if (( preflight )); then
  echo "Dashboard network preflight passed for $portal_origin."
  exit 0
fi

if [[ ! -f $LAB_SERVER_TLS_KEY || ! -f $LAB_SERVER_TLS_CERT ]]; then
  [[ ! -e $LAB_SERVER_TLS_KEY && ! -L $LAB_SERVER_TLS_KEY && ! -e $LAB_SERVER_TLS_CERT && ! -L $LAB_SERVER_TLS_CERT ]] ||
    die "Incomplete certificate/key pair. Restore the missing file first."
  ask "内部テスト用の自己署名証明書を作成しますか？（yes/no）" no
  [[ $REPLY == yes ]] || die "Provide the certificate and key before enabling HTTPS."
  san=DNS:$LAB_SERVER_NAME
  if [[ $LAB_SERVER_NAME =~ ^[0-9.]+$ ]]; then san=IP:$LAB_SERVER_NAME; fi
  openssl req -x509 -nodes -newkey rsa:3072 -days 365 -subj "/CN=$LAB_SERVER_NAME" \
      -addext "subjectAltName=$san" -keyout "$work/site.key" -out "$work/site.crt"
fi

save_file() {
  local dest=$1
  if grep -Fxq -- "$dest" "$backup/changed"; then return; fi
  if [[ -e $dest || -L $dest ]]; then
    [[ -f $dest || -L $dest ]] || die "Expected a regular file: $dest"
    mkdir -p "$backup/files$(dirname "$dest")"
    cp -a -- "$dest" "$backup/files$dest"
  fi
  printf '%s\n' "$dest" >> "$backup/changed"
}
# Record only our installed candidate hashes. Site-owned changes require a merge.
put() {
  local src=$1 dest=$2 mode=$3 group=${4:-root}
  if [[ -e $dest || -L $dest ]]; then
    if [[ ! -L $dest ]] && cmp -s "$src" "$dest"; then return; fi
    if [[ $dest == "$status_snippet" ]] && cmp -s "$dest" "$maintenance"; then :
    elif [[ $dest == "$web_map" && ! -s $dest ]] && cmp -s "$status_snippet" "$maintenance"; then :
    elif ! managed_file "$dest"; then
      # Keep configuration diffs (possibly containing site secrets) private.
      diff -u -- "$dest" "$src" > "$backup/conflict.diff" || :
      die "Preserved customized $dest. Review $src against it and merge before retrying."
    fi
  fi
  save_file "$dest"
  [[ -d $(dirname "$dest") ]] || install -d -m0755 "$(dirname "$dest")"
  local temp
  temp=$(mktemp "$(dirname "$dest")/.lab-web.XXXXXXXX")
  install -m "$mode" -o root -g "$group" -- "$src" "$temp"
  mv -Tf -- "$temp" "$dest"
}

portal_ready() {
  [[ $(curl --noproxy '*' -sS --max-time 2 --unix-socket /run/lab-portal/auth.sock -o /dev/null -w '%{http_code}' http://localhost/session) == 401 ]]
}

restoring=0
# Only a previous native deployment can be restarted safely on this host.
native_before=0
if [[ -f $site && $(tail -n 1 "$site") == pam-native-v3 ]]; then native_before=1; fi
status_snippet=/etc/nginx/lab-server.d/status.conf
web_map=/etc/nginx/conf.d/lab-slurm-web.conf
maintenance="$root/nginx/status-maintenance.conf"
restore() {
  local result=$? unit was_active was_enabled dest ingress_closed=1 nginx_action=reload-or-restart
  trap - EXIT
  trap "" INT TERM
  set +e
  if (( result != 0 )); then
    while read -r unit was_active was_enabled; do
      if [[ $was_active != active ]]; then systemctl stop "$unit" >/dev/null 2>&1; fi
      if [[ $was_enabled != enabled || ( $native_before == 0 && $unit != nginx.service ) ]]; then
        systemctl disable "$unit" >/dev/null 2>&1
      fi
    done < <(tac "$backup/units")
    if [[ -s $backup/units ]]; then
      systemctl stop "${units[@]}" lab-status.service || restoring=1
      if (( ! native_before )); then
        # Old Nginx workers may still use the previous configuration during reload.
        rm -f -- /run/lab-status/index.html || restoring=1
      fi
    fi
    while IFS= read -r dest; do
      if [[ -e $backup/files$dest || -L $backup/files$dest ]]; then
        cp -a --remove-destination -- "$backup/files$dest" "$dest" || restoring=1
      else
        rm -f -- "$dest" || restoring=1
      fi
    done < <(tac "$backup/changed")
    if [[ -s $backup/units ]]; then
      if (( ! native_before )); then
        # This stage is reached only after both public ingress files passed put().
        install -D -m0644 "$maintenance" "$status_snippet" || ingress_closed=0
        if [[ -f $web_map ]] && grep -Eq '^[[:space:]]*listen[[:space:]]' "$web_map"; then
          # The oldest managed gateway had its own public listener and aliases.
          install -m0644 /dev/null "$web_map" || ingress_closed=0
        fi
        nginx_action=restart
      fi
      systemctl daemon-reload
      while read -r unit was_active was_enabled; do
        if (( ! native_before )) && [[ $unit != nginx.service ]]; then
          continue
        fi
        if [[ $was_enabled == enabled ]]; then systemctl enable "$unit" || restoring=1; fi
        if [[ $was_active == active ]]; then
          if [[ $unit == nginx.service ]]; then
            if ! (( ingress_closed )) || ! nginx -t || ! systemctl "$nginx_action" nginx; then
              restoring=1
              if (( ! native_before )); then
                systemctl stop nginx || echo "Could not stop Nginx. Close dashboard ingress immediately." >&2
                echo "Check the maintenance vhost before restarting Nginx." >&2
              fi
            elif (( ! native_before )); then
              echo "Legacy dashboard access is closed. Retry ./setup.sh after correcting the failure." >&2
            fi
          else systemctl start "$unit" || restoring=1; fi
        fi
      done < "$backup/units"
      if (( native_before )) && grep -q '^lab-portal.service active ' "$backup/units"; then
        for _ in {1..20}; do portal_ready 2>/dev/null && break; sleep 0.25; done
        portal_ready || restoring=1
      fi
    fi
    echo "Web setup failed. Check the web backup $backup and journalctl before retrying." >&2
    if (( restoring )); then echo "Previous file or service state could not be fully restored." >&2; fi
  fi
  rm -f -- "$work/site.key"
  flock -u 9
  exit "$result"
}
trap restore EXIT
trap 'exit 130' INT TERM

getent passwd lab-status >/dev/null || useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin lab-status
case $(getent passwd lab-status | cut -d: -f7) in
  */nologin|*/false) ;;
  *) die "lab-status already exists with a login shell. Review the service identity before deployment.";;
esac
if [[ -f $work/site.crt ]]; then
  put "$work/site.key" "$LAB_SERVER_TLS_KEY" 0600
  put "$work/site.crt" "$LAB_SERVER_TLS_CERT" 0644
fi
if [[ ! -f $hub ]] || ! cmp -s "$work/hub.conf" "$hub"; then
  save_file "$hub"
  install -m0644 "$work/hub.conf" "$hub"
fi
managed=("$hub")
for name in agent.ini gateway.ini policy.ini; do
  dest=/etc/slurm-web/$name
  put "$work/$name" "$dest" 0644
  managed+=("$dest")
done
# New v8 identity tokens use a separate key from the old anonymous gateway.
key_dir=/etc/lab-server/slurm-web-keys
if [[ ! -e $key_dir && ! -L $key_dir ]]; then install -d -m0700 "$key_dir"; fi
[[ ! -L $key_dir && -d $key_dir && $(stat -c '%u:%a' "$key_dir") == 0:700 ]] || die "Unsafe Slurm-web key directory"
for key in jwt session; do
  file=$key_dir/$key.key
  if [[ ! -e $file && ! -L $file ]]; then
    tmp=$(mktemp "$key_dir/.key.XXXXXXXX")
    python3 -c 'import secrets,sys; sys.stdout.write(secrets.token_hex(32))' > "$tmp"
    chown root:slurm-web "$tmp"; chmod 0440 "$tmp"
    mv -T "$tmp" "$file"
  fi
  [[ -f $file && ! -L $file && -s $file && $(stat -c '%u:%G:%a' "$file") == 0:slurm-web:440 ]] ||
    die "Review the private Slurm-web key and permissions at $file"
done
if [[ -f $web_map && ! -s $web_map ]] && cmp -s "$maintenance" "$status_snippet"; then
  save_file "$web_map"
  install -m0644 "$work/lab-slurm-web.conf" "$web_map"
fi
if [[ -f $status_snippet && ! -L $status_snippet ]] && legacy_status "$status_snippet"; then
  save_file "$status_snippet"
  install -m0644 "$work/status.conf" "$status_snippet"
fi
for spec in "$work/lab-slurm-web.conf:$web_map" "$work/status.conf:$status_snippet"; do
  put "${spec%:*}" "${spec#*:}" 0644
  managed+=("${spec#*:}")
done
for dir in /etc/lab-server "$portal_dir"; do
  if [[ -e $dir || -L $dir ]]; then
    [[ -d $dir && ! -L $dir && $(stat -c %u "$dir") == 0 && -z $(find "$dir" -maxdepth 0 -perm /022 -print) ]] || die "Unsafe portal directory: $dir"
  else
    install -d -m0755 "$dir"
  fi
done
[[ -z $(find "$portal_dir" -mindepth 1 \( ! -user root -o -perm /022 -o -type l \) -print -quit) ]] || die "Unsafe files in $portal_dir"
for file in /etc/lab-server/portal.json /etc/pam.d/lab-slurm-web; do
  if [[ -e $file || -L $file ]]; then
    [[ -f $file && ! -L $file && $(stat -c %u "$file") == 0 && -z $(find "$file" -perm /022 -print) ]] || die "Unsafe portal file: $file"
  fi
done
for spec in "$root/slurm-web/agent_wsgi.py:$portal_dir/agent_wsgi.py" \
            "$root/slurm-web/portal.py:$portal_dir/portal.py" "$root/slurm-web/portal.html:$portal_dir/portal.html" \
            "$root/config/slurm_actions.py:$portal_dir/slurm_actions.py" "$root/config/job_control.html:$portal_dir/job_control.html" \
            "$root/slurm-web/portal.pam:/etc/pam.d/lab-slurm-web" "$work/portal.json:/etc/lab-server/portal.json"; do
  put "${spec%:*}" "${spec#*:}" 0644
  managed+=("${spec#*:}")
done
report=$(nginx -t 2>&1) || die "$report"
[[ $report != *"conflicting server name"* ]] || die "$report"
# systemctl disable can unlink even a unit we have not replaced yet.
for unit in "${units[@]}" lab-status.service; do
  dest=/etc/systemd/system/$unit
  if [[ -L $dest ]]; then save_file "$dest"; fi
done
for unit in "${units[@]}" nginx.service; do
  active=$(systemctl is-active "$unit" || :)
  enabled=$(systemctl is-enabled "$unit" || :)
  printf '%s %s %s\n' "$unit" "${active:-inactive}" "${enabled:-disabled}" >> "$backup/units"
done
# Stop legacy services while systemd still has their original shutdown commands.
if (( ! native_before )); then
  while read -r unit active enabled; do
    if [[ $active == active && $unit != nginx.service ]]; then systemctl stop "$unit"; fi
  done < <(tac "$backup/units")
fi
if [[ -f $launcher ]]; then
  save_file "$launcher"
  rm -- "$launcher"
fi
for unit in "${units[@]}" lab-status.service; do
  dest=/etc/systemd/system/$unit
  put "$root/systemd/$unit" "$dest" 0644
  managed+=("$dest")
done
systemctl daemon-reload
if [[ -s $backup/changed || ! -f $hashes ]] || ! sha256sum --status -c "$hashes"; then
  systemctl stop "${units[@]}" lab-status.service
fi
for unit in "${units[@]}"; do
  systemctl enable "$unit"
  systemctl start "$unit"
done
# Fail closed if the host cannot provide the requested private network.
agent_pid=$(systemctl show -p MainPID --value lab-slurm-web-agent.service)
gateway_pid=$(systemctl show -p MainPID --value lab-slurm-web-gateway.service)
[[ /proc/$agent_pid/ns/net -ef /proc/$gateway_pid/ns/net && ! /proc/$agent_pid/ns/net -ef /proc/self/ns/net ]] ||
  die "Slurm-web requires a shared network namespace isolated from the host."

# Verify the gateway, agent, authenticated REST socket and controller together.
gateway_socket=/run/lab-slurm-web/gateway.sock
cluster=$(sed -n 's/^cluster=//p' /etc/slurm-web/agent.ini)
[[ $cluster =~ ^[a-zA-Z0-9_.-]+$ ]] || die "Invalid Slurm-web cluster name"
portal_status() {
  portal_ready || return 1
  runuser -u www-data -- curl --noproxy '*' -fsS --max-time 4 --unix-socket "$gateway_socket" http://localhost/status/config.json |
    python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit((d["API_SERVER"], d["VERSION"]) != (sys.argv[1], "8.0.0"))' \
      "$portal_origin/status" || return 1
  runuser -u www-data -- curl --noproxy '*' -fsS --max-time 4 --unix-socket "$gateway_socket" http://localhost/status/ |
    grep -Fq 'src="/status/assets/' || return 1
  runuser -u slurm-web -- /usr/bin/slurm-web connect-check || return 1
  /usr/bin/python3 "$root/scripts/check-slurm-web-policy.py" "$cluster"
}
healthy=0
for _ in {1..10}; do
  if portal_status 2>"$backup/health.log"; then healthy=1; break; fi
  sleep 1
done
(( healthy )) || die "Slurm-web health check failed. See $backup/health.log and journalctl."
systemctl start lab-status.service
test -s /run/lab-status/resources/index.html || die "Status collector produced no resource snapshot."
systemctl enable nginx
systemctl reload-or-restart nginx
# A reload can return before new workers serve 443. The dashboard redirect
# alone is identical in both modes and cannot confirm the Hub was detached.
hub_route_ready() {
  local code
  if [[ ${MANAGE_HUB:-yes} == yes && -z ${LAB_SETUP_HUB_HEALTH_URL:-} ]]; then return 0; fi
  code=$(curl --noproxy '*' -sS --max-time 4 --cacert "$LAB_SERVER_TLS_CERT" \
    --resolve "$LAB_SERVER_NAME:443:127.0.0.1" -o /dev/null -w '%{http_code}' "https://$LAB_SERVER_NAME${health_url#"$upstream"}") || return 1
  if [[ ${MANAGE_HUB:-yes} == no ]]; then
    [[ $code == 404 ]]
  else
    # A site ACL can deny loopback. The parent has checked the Hub directly.
    [[ $code == 200 || $code == 403 ]]
  fi
}
# A successful TLS handshake and access control are required before declaring success.
for attempt in {1..10}; do
  if status=$(curl --noproxy '*' -sS --max-time 4 --cacert "$LAB_SERVER_TLS_CERT" \
      --resolve "$LAB_SERVER_NAME:8443:127.0.0.1" -D "$work/response.headers" -o /dev/null -w '%{http_code}' "$portal_origin/status/api/clusters") &&
     [[ $status == 302 || $status == 403 ]] && grep -iq '^X-Lab-Dashboard: Slurm-web[[:space:]]*$' "$work/response.headers" &&
     redirect=$(curl --noproxy '*' -fsS --max-time 4 --cacert "$LAB_SERVER_TLS_CERT" \
       --resolve "$LAB_SERVER_NAME:443:127.0.0.1" -o /dev/null -w '%{redirect_url}' "https://$LAB_SERVER_NAME/status/api/clusters") &&
     [[ $redirect == "$portal_origin/status/api/clusters" ]] && hub_route_ready; then
    break
  fi
  (( attempt < 10 )) || die "Expected the protected Slurm-web route on HTTPS 8443 and the legacy redirect on 443; received ${status:-none}. Check $hub and its includes."
  sleep 0.5
done
save_file "$site"; save_file "$hashes"
[[ -d /etc/lab-server ]] || install -d -m0755 /etc/lab-server
install -m0600 "$work/web.conf" "$site"
sha256sum -- "${managed[@]}" > "$work/web.sha256"
install -m0600 "$work/web.sha256" "$hashes"
echo "Slurm-web is ready at $portal_origin/status/"
