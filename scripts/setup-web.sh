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
[[ $EUID == 0 && $# == 1 && -d $1 ]] || die "Usage: sudo bash scripts/setup-web.sh BACKUP_DIR"
backup_root=$(realpath -e "$1")
[[ $(stat -c '%u:%a' "$backup_root") == 0:700 ]] || die "Use a root-owned mode 0700 backup directory."
exec 9>/run/lab-nginx.lock
flock -x 9
. /etc/os-release
[[ $ID == ubuntu && $VERSION_ID == 24.04 && $(dpkg --print-architecture) == amd64 ]] ||
  die "The tested Slurm-web packages require Ubuntu 24.04 amd64."
slurm_version=$(dpkg-query -W -f='${Version}' slurmctld)
[[ $slurm_version == 23.11.4-* ]] || die "Check Slurm-web compatibility with Slurm $slurm_version before installing."
for unit in slurm-web-agent slurm-web-gateway; do
  if systemctl is-active --quiet "$unit" || systemctl is-enabled --quiet "$unit" 2>/dev/null; then
    die "Existing vendor $unit service uses the same configuration. Schedule its migration first."
  fi
done

install -d -m0700 "$backup_root/web"
backup=$(mktemp -d "$backup_root/web/run.XXXXXXXX")
work=$backup/candidate
site=/etc/lab-server/web.conf
hashes=/etc/lab-server/web.sha256
hub=/etc/nginx/conf.d/lab-server-jupyterhub.conf
source_file=/etc/apt/sources.list.d/rackslab.sources
keyring=/usr/share/keyrings/rackslab.gpg
units=(lab-portal.service lab-slurmrestd.service lab-slurm-web-agent.service lab-slurm-web-gateway.service lab-status.timer)
mkdir -m0700 "$backup/files"
touch "$backup/changed" "$backup/units"
echo "Web backup and candidates: $backup"

# Plain values, never evaluated as shell input.
if [[ -e $site ]]; then
  mapfile -t settings < "$site"
  [[ ${#settings[@]} == 3 || ( ${#settings[@]} == 4 && ${settings[3]} =~ ^(hub-job-control-v1|pam-portal-v1)$ ) ]] ||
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
export LAB_SERVER_NAME LAB_SERVER_TLS_CERT LAB_SERVER_TLS_KEY
bash "$root/scripts/stage-slurm-web.sh" "$work"
printf '%s\n' "$LAB_SERVER_NAME" "$LAB_SERVER_TLS_CERT" "$LAB_SERVER_TLS_KEY" pam-portal-v1 > "$work/web.conf"
# Match the Hub endpoint that the parent verified, including site-specific ports.
health_url=${LAB_SETUP_HUB_HEALTH_URL:-http://127.0.0.1:8000/hub/health}
origin_pattern='^(https?://([a-zA-Z0-9.-]+|\[[0-9a-fA-F:]+\])(:[0-9]+)?)/'
[[ $health_url =~ $origin_pattern ]] || die "Invalid Hub upstream URL"
upstream=${BASH_REMATCH[1]}
sed -e "s|__LAB_SERVER_NAME__|$LAB_SERVER_NAME|g" -e "s|__LAB_SERVER_TLS_CERT__|$LAB_SERVER_TLS_CERT|g" \
    -e "s|__LAB_SERVER_TLS_KEY__|$LAB_SERVER_TLS_KEY|g" -e "s|proxy_pass http://127.0.0.1:8000;|proxy_pass $upstream;|" "$root/nginx/jupyterhub.conf" > "$work/hub.conf"

cp "$root/nginx/status.conf" "$work/status.conf"
python3 - "${LAB_SERVER_CONFIG:-$root/config/lab-server.toml}" > "$work/portal.json" <<'PYCONF'
import json, os, sys, tomllib
with open(sys.argv[1], "rb") as src:
    settings = tomllib.load(src)
hub = settings["jupyterhub"]
if not isinstance(hub["admin_users"], list) or not all(isinstance(name, str) for name in hub["admin_users"]):
    sys.exit("jupyterhub.admin_users must be a list of Linux user names")
if type(hub["allow_all"]) is not bool:
    sys.exit("jupyterhub.allow_all must be true or false")
users = os.getenv("PORTAL_USERS", "").split() or None
if users is None and (hub["authenticator_class"] not in ("pam", "jupyterhub.auth.PAMAuthenticator") or not hub["allow_all"]):
    sys.exit("Set PORTAL_USERS in setup.conf before migrating a restricted or customized Hub login policy.")
print(json.dumps(dict(host=os.environ["LAB_SERVER_NAME"], users=users, admins=hub["admin_users"],
                      lab_hub_job_name=settings["slurm"]["job_name"])))
PYCONF

if [[ ! -f $LAB_SERVER_TLS_KEY || ! -f $LAB_SERVER_TLS_CERT ]]; then
  [[ ! -e $LAB_SERVER_TLS_KEY && ! -L $LAB_SERVER_TLS_KEY && ! -e $LAB_SERVER_TLS_CERT && ! -L $LAB_SERVER_TLS_CERT ]] ||
    die "Incomplete certificate/key pair. Restore the missing file first."
  ask "内部テスト用の自己署名証明書を作成しますか？（yes/no）" no
  [[ $REPLY == yes ]] || die "Provide the certificate and key before enabling HTTPS."
  san=DNS:$LAB_SERVER_NAME
  if [[ $LAB_SERVER_NAME =~ ^[0-9.]+$ ]]; then san=IP:$LAB_SERVER_NAME; fi
  command -v openssl >/dev/null || apt-get install -y openssl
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
    if cmp -s "$src" "$dest"; then return; fi
    local current
    current=$(sha256sum -- "$dest")
    if [[ ! -f $hashes ]] || ! grep -Fxq -- "$current" "$hashes"; then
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
masks=()
restore() {
  local result=$? unit was_active was_enabled dest
  trap - EXIT
  trap "" INT TERM
  set +e
  if (( result != 0 )); then
    while read -r unit was_active was_enabled; do
      if [[ $was_active != active ]]; then systemctl stop "$unit" >/dev/null 2>&1; fi
      if [[ $was_enabled != enabled ]]; then systemctl disable "$unit" >/dev/null 2>&1; fi
    done < <(tac "$backup/units")
    while IFS= read -r dest; do
      if [[ -e $backup/files$dest || -L $backup/files$dest ]]; then
        cp -a --remove-destination -- "$backup/files$dest" "$dest" || restoring=1
      else
        rm -f -- "$dest" || restoring=1
      fi
    done < <(tac "$backup/changed")
    if [[ -s $backup/units ]]; then
      systemctl daemon-reload
      while read -r unit was_active was_enabled; do
        if [[ $was_enabled == enabled ]]; then systemctl enable "$unit" || restoring=1; fi
        if [[ $was_active == active ]]; then
          if [[ $unit == nginx.service ]]; then nginx -t && systemctl reload-or-restart nginx || restoring=1
          else systemctl restart "$unit" || restoring=1; fi
        fi
      done < "$backup/units"
      if grep -q '^lab-portal.service active ' "$backup/units"; then
        for _ in {1..20}; do portal_ready 2>/dev/null && break; sleep 0.25; done
        portal_ready || restoring=1
      fi
    fi
    echo "Web setup failed. Check the web backup $backup and journalctl before retrying." >&2
    if (( restoring )); then echo "Previous file or service state could not be fully restored." >&2; fi
  fi
  for unit in "${masks[@]}"; do
    systemctl unmask --runtime "$unit" >/dev/null
    systemctl disable "$unit" >/dev/null 2>&1
  done
  rm -f -- "$work/site.key"
  flock -u 9
  exit "$result"
}
trap restore EXIT
trap 'exit 130' INT TERM

export DEBIAN_FRONTEND=noninteractive
if ! command -v gpg >/dev/null || ! command -v curl >/dev/null; then
  apt-get update
  apt-get install -y --no-install-recommends gnupg curl ca-certificates
fi
ring=$keyring
if [[ ! -f $ring ]]; then
  curl --fail --silent --show-error --location https://pkgs.rackslab.io/keyring.asc --output "$work/rackslab.asc"
  gpg --batch --dearmor -o "$work/rackslab.gpg" "$work/rackslab.asc"
  ring=$work/rackslab.gpg
fi
fingerprints=$(gpg --batch --with-colons --show-keys "$ring" | awk -F: '$1=="pub"{p=1} p && $1=="fpr"{print $10; p=0}')
[[ $fingerprints == 2C7C5647ED8480198868C40273BD702ABF0CF2F8 ]] || die "Unexpected Rackslab signing key in $ring."
if [[ $ring != "$keyring" ]]; then put "$ring" "$keyring" 0644; fi
put "$root/slurm-web/rackslab.sources" "$source_file" 0644

# A new package must not start an unconfigured public endpoint before nginx -t.
for pair in slurm-web-agent:slurm-web-agent slurm-web-gateway:slurm-web-gateway slurmrestd:slurmrestd nginx:nginx; do
  unit=${pair#*:}.service
  if [[ $(dpkg-query -W -f='${db:Status-Status}' "${pair%:*}" 2>/dev/null || :) != installed &&
        $(systemctl is-enabled "$unit" 2>/dev/null || :) != masked* ]]; then
    if systemctl is-active --quiet "$unit" || systemctl is-enabled --quiet "$unit" 2>/dev/null; then
      die "Non-package service $unit already exists. Review that deployment before installing its Ubuntu package."
    fi
    systemctl mask --runtime "$unit"; masks+=("$unit")
  fi
done
packages=("slurmrestd=$slurm_version" slurm-web-agent=4.2.0-2.ubuntu2404 slurm-web-gateway=4.2.0-2.ubuntu2404
          uwsgi-core uwsgi-plugin-python3 sysstat nginx patch python3-pamela python3-tornado)
if ! command -v npm >/dev/null; then packages+=(npm); fi
for package in "${packages[@]}"; do
  installed=$(dpkg-query -W -f='${db:Status-Status} ${Version}' "${package%=*}" 2>/dev/null || :)
  if [[ $installed != installed\ * || ($package == *=* && ${installed#* } != "${package#*=}") ]]; then
    apt-get update
    apt-get install -y --no-install-recommends "${packages[@]}"
    break
  fi
done
for unit in "${masks[@]}"; do
  systemctl unmask --runtime "$unit"
  systemctl disable "$unit"
done
masks=()

getent passwd lab-status >/dev/null || useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin lab-status
case $(getent passwd lab-status | cut -d: -f7) in
  */nologin|*/false) ;;
  *) die "lab-status already exists with a login shell. Review the service identity before deployment.";;
esac
bash "$root/scripts/build-slurm-web-ui.sh"
if [[ -f $work/site.crt ]]; then
  put "$work/site.key" "$LAB_SERVER_TLS_KEY" 0600
  put "$work/site.crt" "$LAB_SERVER_TLS_CERT" 0644
fi
# Migrate both stock vhosts (with no include or a server-level include).
without_status_include() {
  sed -E '/^[[:space:]]*include \/etc\/nginx\/lab-server\.d\/\*\.conf;[[:space:]]*$/d; /^[[:space:]]*$/d' "$1"
}
if [[ -f $hub && ! -L $hub ]] && ! cmp -s "$hub" "$work/hub.conf" &&
   cmp -s <(without_status_include "$hub") <(without_status_include "$work/hub.conf"); then
  for extra in /etc/nginx/lab-server.d/*.conf; do
    [[ -e $extra && $extra != /etc/nginx/lab-server.d/status.conf ]] || continue
    echo "追加のスニペットがあります: $extra。既存の lab-server.d/*.conf を HTTPS の location / 内で読み込みます。"
    ask "追加スニペットの対象とアクセス制限を確認しましたか？（yes/no）" no
    [[ $REPLY == yes ]] || die "既存 vhost を維持しました。スニペットを確認してください。"
    break
  done
  save_file "$hub"
  install -m0644 "$work/hub.conf" "$hub"
fi
if [[ ! -e $hub ]] || cmp -s "$work/hub.conf" "$hub" ||
   { [[ -f $hashes ]] && grep -Fxq -- "$(sha256sum "$hub")" "$hashes"; }; then
  put "$work/hub.conf" "$hub" 0644
  own_hub=1
else
  grep -Eq '^[[:space:]]*include[[:space:]]+/etc/nginx/lab-server.d/\*\.conf;' "$hub" ||
    die "Preserved customized $hub. Merge the status include in the Hub HTTPS location before retrying."
  if ! cmp -s <(sed -E '/^[[:space:]]*(#.*)?$/d' "$hub") <(sed -E '/^[[:space:]]*(#.*)?$/d' "$work/hub.conf"); then
    echo "カスタム HTTPS 設定: $hub。/status/ でも Hub と同じ接続元制限を受けるか確認してください。"
    echo "location / 専用のルールはその内側の include へ統合し、既存の外部認証・Basic 認証の適用範囲も確認してください。"
    ask "/status/ に必要なアクセス制限を統合しましたか？（yes/no）" no
    [[ $REPLY == yes ]] || die "カスタム vhost を維持しました。統合後に再実行してください。"
  fi
  own_hub=0
fi
managed=("$source_file")
if (( own_hub )); then managed+=("$hub"); fi
for name in agent.ini gateway.ini policy.ini; do
  dest=/etc/slurm-web/$name
  put "$work/$name" "$dest" 0644
  managed+=("$dest")
done
if [[ ! -s /var/lib/slurm-web/jwt.key ]]; then
  [[ ! -e /var/lib/slurm-web/jwt.key ]] || die "Existing empty Slurm-web signing key requires review."
  /usr/libexec/slurm-web/slurm-web-gen-jwt-key
fi
status_snippet=/etc/nginx/lab-server.d/status.conf
# Two historical portal snippets were deployed before installer hashes existed.
if [[ -f $status_snippet && ! -L $status_snippet ]] &&
   { cmp -s "$root/nginx/legacy-status.conf" "$status_snippet" ||
     sed 's|^location \^~ /status/|location = /status/|' "$root/nginx/legacy-status.conf" | cmp -s - "$status_snippet"; }; then
  save_file "$status_snippet"
  install -m0644 "$work/status.conf" "$status_snippet"
fi
for spec in "$work/status.conf:/etc/nginx/lab-server.d/status.conf" "$work/lab-slurm-web.conf:/etc/nginx/conf.d/lab-slurm-web.conf"; do
  put "${spec%:*}" "${spec#*:}" 0644
  managed+=("${spec#*:}")
done
portal_dir=/etc/lab-server/portal
for dir in /etc/lab-server "$portal_dir"; do
  if [[ -e $dir || -L $dir ]]; then
    [[ -d $dir && ! -L $dir && $(stat -c %u "$dir") == 0 && -z $(find "$dir" -maxdepth 0 -perm /022 -print) ]] || die "Unsafe portal directory: $dir"
  else
    install -d -m0755 "$dir"
  fi
done
[[ -z $(find "$portal_dir" -mindepth 1 \( ! -user root -o -perm /022 -o -type l \) -print -quit) ]] || die "Unsafe files in $portal_dir"
for file in /etc/lab-server/portal.json /etc/pam.d/lab-slurm-web /etc/systemd/system/lab-portal.service; do
  if [[ -e $file || -L $file ]]; then
    [[ -f $file && ! -L $file && $(stat -c %u "$file") == 0 && -z $(find "$file" -perm /022 -print) ]] || die "Unsafe portal file: $file"
  fi
done
for spec in "$root/slurm-web/portal.py:$portal_dir/portal.py" "$root/slurm-web/portal.html:$portal_dir/portal.html" \
            "$root/config/slurm_actions.py:$portal_dir/slurm_actions.py" "$root/config/job_control.html:$portal_dir/job_control.html" \
            "$root/slurm-web/portal.pam:/etc/pam.d/lab-slurm-web" "$work/portal.json:/etc/lab-server/portal.json"; do
  put "${spec%:*}" "${spec#*:}" 0644
  managed+=("${spec#*:}")
done
for unit in "${units[@]}" lab-status.service; do
  dest=/etc/systemd/system/$unit
  if [[ -L $dest && $(realpath "$dest") == "/opt/lab-server/systemd/$unit" ]]; then
    # systemctl disable may remove a previously linked unit during rollback.
    save_file "$dest"
    managed+=("$dest")
    continue
  fi
  put "$root/systemd/$unit" "$dest" 0644
  managed+=("$dest")
done
report=$(nginx -t 2>&1) || die "$report"
[[ $report != *"conflicting server name"* ]] || die "$report"
getent passwd slurm-web >/dev/null || die "Missing Slurm-web package service account"
systemctl daemon-reload
for unit in "${units[@]}" nginx.service; do
  active=$(systemctl is-active "$unit" || :)
  enabled=$(systemctl is-enabled "$unit" || :)
  printf '%s %s %s\n' "$unit" "${active:-inactive}" "${enabled:-disabled}" >> "$backup/units"
done
refresh=0
if [[ ! -f $hashes ]] || ! sha256sum --status -c "$hashes"; then refresh=1; fi
for unit in "${units[@]}"; do
  systemctl enable "$unit"
  if (( refresh )); then systemctl restart "$unit"
  else systemctl start "$unit"; fi
done
# Verify the gateway, agent, authenticated REST socket and controller together.
gateway_socket=/run/lab-slurm-web/gateway.sock
cluster=$(sed -n 's/^cluster=//p' /etc/slurm-web/agent.ini)
[[ $cluster =~ ^[a-zA-Z0-9_.-]+$ ]] || die "Invalid Slurm-web cluster name"
portal_status() {
  portal_ready || return 1
  curl --noproxy '*' -fsS --max-time 4 --unix-socket "$gateway_socket" http://localhost/config.json |
    python3 -c 'import json,sys; sys.exit(json.load(sys.stdin)["API_SERVER"] != sys.argv[1])' \
      "https://$LAB_SERVER_NAME/status" || return 1
  curl --noproxy '*' -fsS --max-time 4 --unix-socket "$gateway_socket" http://localhost/ |
    grep -Fq 'src="/status/assets/' || return 1
  curl --noproxy '*' -fsS --max-time 4 --unix-socket "$gateway_socket" http://localhost/api/anonymous |
    python3 -c 'import json, sys; print("header = \"Authorization: Bearer " + json.load(sys.stdin)["token"] + "\"")' |
    curl --config - --noproxy '*' -fsS --max-time 8 --unix-socket "$gateway_socket" \
      "http://localhost/api/agents/$cluster/stats" |
    python3 -c 'import json, sys; s=json.load(sys.stdin); assert "resources" in s and "jobs" in s'
}
healthy=0
for _ in {1..10}; do
  if portal_status 2>"$backup/health.log"; then healthy=1; break; fi
  sleep 1
done
(( healthy )) || die "Slurm-web health check failed. See $backup/health.log and journalctl."
systemctl start lab-status.service
test -s /run/lab-status/index.html || die "Status collector produced no snapshot."
systemctl enable nginx
systemctl reload-or-restart nginx
# A successful TLS handshake and access control are required before declaring success.
for attempt in {1..10}; do
  if status=$(curl --noproxy '*' -sS --max-time 4 --cacert "$LAB_SERVER_TLS_CERT" \
      --resolve "$LAB_SERVER_NAME:443:127.0.0.1" -D "$work/response.headers" -o /dev/null -w '%{http_code}' "https://$LAB_SERVER_NAME/status/api/anonymous") &&
     [[ $status == 302 || $status == 403 ]] && grep -iq '^X-Lab-Dashboard: Slurm-web[[:space:]]*$' "$work/response.headers"; then
    break
  fi
  (( attempt < 10 )) || die "Expected the protected Slurm-web route on HTTPS 443; received $status. Check $hub and its includes."
  sleep 0.5
done
save_file "$site"; save_file "$hashes"
[[ -d /etc/lab-server ]] || install -d -m0755 /etc/lab-server
install -m0600 "$work/web.conf" "$site"
sha256sum -- "${managed[@]}" > "$work/web.sha256"
install -m0600 "$work/web.sha256" "$hashes"
echo "Slurm-web is ready at https://$LAB_SERVER_NAME/status/"
