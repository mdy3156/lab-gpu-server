#!/usr/bin/env bash
# Root stage of ./setup.sh. Keep snapshots and candidate files outside the install tree.
set -euo pipefail
umask 022
export DEBIAN_FRONTEND=noninteractive
INSTALL_DIR=/opt/lab-server
SERVICE_LINK=/etc/systemd/system/jupyterhub.service
SOURCE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
cd "$SOURCE_DIR"
fail() { echo "$*" >&2; exit 1; }
ask() {
  local reply
  read -r -p "$1 " reply || fail "セットアップには管理者の入力が必要です。"
  case "${reply:-$2}" in [yY]|[yY][eE][sS]) return 0 ;; [nN]|[nN][oO]) return 1 ;; *) fail "y または n を指定してください。" ;; esac
}
[[ $SOURCE_DIR != "$INSTALL_DIR" ]] || fail "/opt/lab-server/setup.sh から更新してください。"
(( EUID == 0 )) || fail "リポジトリの ./setup.sh から実行してください。"
exec 9>/run/lab-server-setup.lock
flock -n 9 || fail "別のセットアップが実行中です。"
command -v systemctl >/dev/null && [[ -d /run/systemd/system ]] || fail "systemd を使用する対象サーバーで実行してください。"
python3 -c 'import tomllib' || fail "Python 3.11 以降が必要です。"
# systemd starts the Hub as root from this tree, including its Python venv.
if [[ -e "${INSTALL_DIR}" || -L "${INSTALL_DIR}" ]]; then
  unsafe_path="$(find "${INSTALL_DIR}" \
    \( ! -user root -o \( ! -type l \( -perm -0002 -o \( -perm -0020 ! -group root \) \) \) \) \
    -print -quit)"
  if [[ -L "${INSTALL_DIR}" || -n "${unsafe_path}" ]]; then
    echo "ERROR: review ownership and write permissions of the root service tree: ${unsafe_path:-${INSTALL_DIR}}" >&2
    exit 1
  fi
fi

install -d -m 0700 /var/backups/lab-server
backup=$(mktemp -d "/var/backups/lab-server/$(date +%Y%m%d-%H%M%S).XXXXXX")
echo "セットアップのバックアップ・設定候補: $backup"
env_file="$INSTALL_DIR/config/jupyterhub.env"
config_digest() {
  if [[ -e $1 || -L $1 ]]; then sha256sum -- "$1"; else echo absent; fi
}
reviewed_env=$(config_digest "$env_file")
# Let systemd interpret quotes and escapes in its own EnvironmentFile.
paths=$(systemd-run --quiet --wait --pipe --collect -p "EnvironmentFile=-$env_file" \
  /usr/bin/python3 -c 'import os; print(os.getenv("LAB_SERVER_CONFIG") or "/opt/lab-server/config/lab-server.toml"); print(os.getenv("LAB_SERVER_JUPYTERHUB_BIND_URL", ""))')
config=${paths%%$'\n'*}
bind_override=
if [[ $paths == *$'\n'* ]]; then bind_override=${paths#*$'\n'}; fi
[[ $config == /* ]] || fail "LAB_SERVER_CONFIG は絶対パスで指定してください。"
config=$(realpath -m "$config")
default="$INSTALL_DIR/config/lab-server.toml"
current=$config
if [[ ! -f $current ]]; then
  [[ $config == "$default" ]] || fail "指定された本番設定がありません: $config"
  current="$SOURCE_DIR/config/lab-server.toml"
fi
# A root service must not replace or load a TOML controlled by a login user.
parent=$config
while [[ $parent != / ]]; do
  if [[ -e $parent ]]; then
    [[ $(stat -c %u "$parent") == 0 && -z $(find "$parent" -maxdepth 0 \( -perm -0002 -o \( -perm -0020 ! -group root \) \) -print) ]] ||
      fail "本番設定の所有者または書き込み権限を確認してください: $parent"
  fi
  parent=$(dirname "$parent")
done

reviewed_config=$(config_digest "$config")
verify_hub_inputs() {
  [[ $(config_digest "$config") == "$reviewed_config" && $(config_digest "$env_file") == "$reviewed_env" ]] ||
    fail "Hub の設定が確認中に変更されました。現在の設定で ./setup.sh を再実行してください。"
}
candidate="$backup/lab-server.toml"
rc=0
python3 scripts/migrate-hub-config.py "$current" "$candidate" || rc=$?
case $rc in 0|2) [[ -f $candidate ]] || fail "設定候補を生成できませんでした。" ;; *) exit "$rc" ;; esac
if ! cmp -s "$current" "$candidate"; then diff -u "$current" "$candidate" || [[ $? == 1 ]]; fi
if (( rc == 2 )); then
  fail "旧設定に個別の移行判断が必要です。$candidate と差分を確認し、$config を更新して再実行してください。"
fi
python3 scripts/migrate-hub-config.py "$candidate" "$backup/config-check.toml"
cmp -s "$candidate" "$backup/config-check.toml" || fail "候補に旧形式の設定が残っています。"

site=/etc/lab-server/setup.conf
[[ -d /etc/lab-server ]] || install -d -m0755 /etc/lab-server
[[ ! -L /etc/lab-server && $(stat -c %u /etc/lab-server) == 0 && -z $(find /etc/lab-server -maxdepth 0 -perm /022 -print) ]] ||
  fail "/etc/lab-server の所有者と書き込み権限を確認してください。"
if [[ ! -e $site && ! -L $site ]]; then install -m0600 config/setup.conf.example "$site"; fi
[[ -f $site && ! -L $site && $(stat -c %u "$site") == 0 && -z $(find "$site" -perm /022 -print) ]] ||
  fail "$site の所有者と書き込み権限を確認してください。"
echo "セットアップ設定: $site"
while IFS= read -r line || [[ -n $line ]]; do
  case "$line" in ''|'#'*) continue ;; esac
  key=${line%%=*}
  case "$key" in
    MANAGE_HUB|MANAGE_SLURM|MANAGE_WEB|PORTAL_USERS|PORTAL_ADMINS|PORTAL_VPN_8443_CONFIRMED|SLURM_PACKAGE_DIR|SLURM_USERS|SSH_USERS|ENABLE_SSH|LAB_SERVER_NAME|LAB_SERVER_TLS_CERT|LAB_SERVER_TLS_KEY|SMTP_HOST|SMTP_PORT|SMTP_WRAPPER|SMTP_SASL) ;;
    *) fail "$site の不明な項目: $key" ;;
  esac
  [[ $line == *=* ]] || fail "$site: $key に = が必要です。"
  export "$key=${line#*=}"
done < "$site"
for key in MANAGE_HUB MANAGE_WEB PORTAL_VPN_8443_CONFIRMED ENABLE_SSH SMTP_WRAPPER SMTP_SASL; do
  case ${!key:-no} in yes|no) ;; *) fail "$key は yes/no で指定してください。" ;; esac
done

url=$(python3 - "$candidate" "$bind_override" <<'PYURL'
import sys, tomllib
from urllib.parse import urlsplit
url = urlsplit(sys.argv[2] or tomllib.load(open(sys.argv[1], "rb"))["jupyterhub"]["bind_url"])
host = url.hostname or "127.0.0.1"
if host == "0.0.0.0": host = "127.0.0.1"
if host == "::": host = "::1"
if ":" in host: host = f"[{host}]"
print(f"{url.scheme}://{host}" + (f":{url.port}" if url.port else "") + url.path.rstrip("/") + "/hub/health")
PYURL
)

if [[ ${MANAGE_WEB:-yes} == yes ]]; then
  LAB_SERVER_CONFIG="$candidate" LAB_SETUP_HUB_HEALTH_URL="$url" bash scripts/setup-web.sh --preflight
fi

if [[ ${MANAGE_HUB:-yes} == yes ]]; then
  if [[ -e "${SERVICE_LINK}" || -L "${SERVICE_LINK}" ]]; then
    if [[ ! -L "${SERVICE_LINK}" || "$(readlink -f "${SERVICE_LINK}")" != "${INSTALL_DIR}/systemd/jupyterhub.service" ]]; then
      echo "ERROR: review the existing service at ${SERVICE_LINK} before installing." >&2
      exit 1
    fi
  fi
  fragment=$(systemctl show -p FragmentPath --value jupyterhub.service || :)
  if [[ -n $fragment && $(realpath -m "$fragment") != "$INSTALL_DIR/systemd/jupyterhub.service" ]]; then
    fail "別の JupyterHub ユニットが存在します。サービス構成を確認してください: $fragment"
  fi
fi

manage_slurm=0
legacy_slurm=0
slurm_packages="$SOURCE_DIR/scripts/slurm-packages.sh"
legacy_migration="$SOURCE_DIR/scripts/migrate-prefix-slurm.sh"
slurm_target=$("$slurm_packages" target)
export LAB_SLURM_DEFER_OPEN=1
legacy_pending=$("$legacy_migration" pending)
if [[ -n $legacy_pending && -f $legacy_pending/legacy-slurm/forward-only ]]; then
  "$legacy_migration" finish "$candidate" "$legacy_pending"
  echo "Interrupted legacy cutover commit completed: $legacy_pending"
  exit
fi
forward_slurm=$("$slurm_packages" forward-pending)
if [[ -n $forward_slurm ]]; then
  "$slurm_packages" commit "$forward_slurm"
  echo "Interrupted Slurm commit completed: $forward_slurm"
  exit
fi
case ${MANAGE_SLURM:-auto} in
  auto) if [[ -n ${SLURM_USERS:-} ]] ||
            { [[ ${MANAGE_WEB:-yes} == yes ]] && ! "$slurm_packages" ready; } ||
            [[ -n $("$slurm_packages" pending) || -n $legacy_pending ]] ||
            ! sinfo --noheader >/dev/null 2>&1 ||
            [[ $(sacctmgr -nP show qos normal format=Name 2>/dev/null || :) != normal ]]; then manage_slurm=1; fi ;;
  yes) manage_slurm=1 ;;
  no) [[ -z $("$slurm_packages" pending) && -z $legacy_pending ]] || fail "Finish or roll back the interrupted Slurm upgrade before selecting MANAGE_SLURM=no." ;;
  *) fail "MANAGE_SLURM は auto/yes/no で指定してください。" ;;
esac
if (( manage_slurm )); then
  # Refuse a broken NVIDIA stack before building packages or stopping the Hub.
  LAB_SERVER_CONFIG="$candidate" python3 scripts/generate-slurm-config-single-node.py --check-gpus
  rc=0
  bash scripts/check-slurm-installation.sh || rc=$?
  if (( rc != 0 )); then
    (( rc == 2 )) || exit "$rc"
    [[ -z $legacy_pending ]] ||
      fail "Interrupted legacy cutover: first restore with $legacy_migration rollback $candidate $legacy_pending"
    [[ ${MANAGE_HUB:-yes} == yes ]] || fail "旧 Slurm の初回移行は MANAGE_HUB=yes で行ってください。"
    bash scripts/migrate-prefix-slurm.sh check "$candidate" "$backup"
    ask "上記の旧クラスタを退避し、MPS を使わない新クラスタに切り替えますか？ [y/N]" n || exit 0
    legacy_slurm=1
  fi
else
  if [[ ${MANAGE_WEB:-yes} == yes && $(scontrol -V) != "slurm $slurm_target" ]]; then
    fail "MANAGE_WEB=yes requires Slurm $slurm_target. Set MANAGE_SLURM=auto/yes or upgrade the external cluster separately."
  fi
  sinfo --noheader >/dev/null
  available_qos=$(sacctmgr -nP show qos normal format=Name)
  [[ $available_qos == normal ]] || fail "既存 Slurm で normal QoS を確認できません。"
fi
web=0
[[ ${MANAGE_WEB:-yes} == yes ]] && web=1
[[ $web == 1 || ! -f /etc/lab-server/web.conf ]] || echo "既存 Web サービスの設定は今回適用しません。"

# Detect administrator edits made directly in the active TOML or EnvironmentFile.
hub_settings_hash() {
  sha256sum -- "$config"
  if [[ -f $env_file ]]; then sha256sum -- "$env_file"; fi
}
marker="$INSTALL_DIR/state/setup-hub.sha256"
deps=0
if ! cmp -s requirements.txt "$INSTALL_DIR/requirements.txt" ||
   [[ ! -x $INSTALL_DIR/venv/bin/jupyterhub ]] ||
   ! command -v curl >/dev/null || ! command -v configurable-http-proxy >/dev/null; then deps=1; fi
hub_change=$deps
for file in config/*.py config/*.html systemd/jupyterhub.service bin/*; do
  if ! cmp -s "$file" "$INSTALL_DIR/$file"; then hub_change=1; fi
done
if ! cmp -s "$candidate" "$config"; then hub_change=1; fi
if [[ ! -f $marker || ! -f $config ]] || ! hub_settings_hash | cmp -s - "$marker"; then hub_change=1; fi
if [[ ${MANAGE_HUB:-yes} == no ]]; then hub_change=0; deps=0; fi
active=0
systemctl is-active --quiet jupyterhub && active=1
check_hub_jobs() {
  local job_name active_jobs
  job_name=$(python3 -c 'import sys,tomllib; print(tomllib.load(open(sys.argv[1],"rb")).get("slurm", {}).get("job_name", "jupyterhub-singleuser"))' "$current")
  active_jobs=$(squeue --noheader --name="$job_name" --format='%i %u %T')
  [[ -z $active_jobs ]] || fail "旧 Jupyter セッションを終了して再実行してください:
$active_jobs"
}
echo "Slurm 登録: ${SLURM_USERS:-追加なし}  SSH 制限: ${SSH_USERS:-変更なし}  SMTP: ${SMTP_HOST:-変更なし}"
echo "Hub 更新=$hub_change  Slurm 管理=$manage_slurm  Web 管理=$web（1=有効）"
ask "更新中の新規ジョブ投入を止め、上記の構成で続けますか？ [y/N]" n || exit 0
if (( manage_slurm )); then "$slurm_packages" stage "$backup"; fi
sync_to_install_dir() {
  echo "==> Syncing repository from ${SOURCE_DIR} to ${INSTALL_DIR}"
  install -d -m 0755 "${INSTALL_DIR}"

  local -a exclude_config=()
  if [[ -e "${INSTALL_DIR}/config/lab-server.toml" ]]; then
    exclude_config=(--exclude=config/lab-server.toml)
  fi
  if [[ ${MANAGE_HUB:-yes} == no ]]; then
    exclude_config+=(--exclude=bin --exclude=config --exclude=requirements.txt --exclude=systemd/jupyterhub.service)
  fi
  tar "${exclude_config[@]}" --exclude='config/*.local.toml' --exclude=config/jupyterhub.env \
    --exclude=__pycache__ --exclude='*.pyc' -C "${SOURCE_DIR}" -cf - \
    bin config docs nginx scripts slurm slurm-web systemd README.md requirements.txt setup.sh |
    tar --no-same-owner --no-same-permissions -C "${INSTALL_DIR}" -xf -
}

enabled=0
systemctl is-enabled --quiet jupyterhub && enabled=1
hub_stopped=0
hub_modified=0
new_link=0
activation_attempted=0
undo_hub() {
  local rc=$?
  trap - EXIT HUP INT TERM
  if (( rc != 0 )); then
    echo "セットアップ失敗。バックアップ: $backup" >&2
    if (( hub_modified || (activation_attempted && !active) )); then systemctl stop jupyterhub || true; fi
    if (( hub_modified )); then
      if [[ -d $INSTALL_DIR ]]; then mv -T "$INSTALL_DIR" "$backup/failed-install" || exit "$rc"; fi
      if [[ -f $backup/lab-server.tar ]]; then tar -C /opt -xpf "$backup/lab-server.tar" || exit "$rc"; fi
      if [[ -f $backup/external.toml ]]; then cp -p "$backup/external.toml" "$config" || exit "$rc"; fi
    fi
    if (( activation_attempted )); then
      if (( ! enabled )); then
        # "systemctl disable" also removes links to externally supplied units.
        rm -f /etc/systemd/system/multi-user.target.wants/jupyterhub.service
      fi
      if (( new_link )); then rm -f -- "$SERVICE_LINK"; fi
      systemctl daemon-reload
    fi
    if (( hub_stopped )); then systemctl start jupyterhub || echo "旧 Hub の起動に失敗しました。journalctl -u jupyterhub を確認してください。" >&2; fi
  fi
  exit "$rc"
}
trap undo_hub EXIT
trap 'exit 1' HUP INT TERM
verify_hub_inputs
if (( legacy_slurm )); then
  # The migration closes submissions before stopping the Hub and its spawners.
  hub_stopped=$active
  bash scripts/migrate-prefix-slurm.sh apply "$candidate" "$backup"
  hash -r
elif (( hub_change )); then
  if (( active )) || { [[ -s $INSTALL_DIR/state/jupyterhub.sqlite ]] &&
                       { (( ! manage_slurm )) || systemctl is-active --quiet slurmctld; }; }; then
    check_hub_jobs
  fi
  if (( active )); then hub_stopped=1; systemctl stop jupyterhub; fi
fi
if (( hub_change )) && [[ -d $INSTALL_DIR ]]; then
  tar -C /opt -cpf "$backup/lab-server.tar" lab-server
  tar -tf "$backup/lab-server.tar" >/dev/null
fi
if (( manage_slurm && !legacy_slurm )); then
  bash scripts/setup-slurm.sh "$candidate" "$backup"
fi
verify_hub_inputs
if (( hub_change )); then
  if [[ $config != "$INSTALL_DIR/"* && -f $config ]]; then
    cp -p "$config" "$backup/external.toml"
    printf '%s\n' "$config" > "$backup/external.path"
  fi
  hub_modified=1
fi
sync_to_install_dir
if [[ ${MANAGE_HUB:-yes} == yes || ! -e $config ]] && ! cmp -s "$candidate" "$config"; then
  [[ -d $(dirname "$config") ]] || install -d -m0755 "$(dirname "$config")"
  tmp=$(mktemp "$(dirname "$config")/.lab-server.XXXXXXXX")
  cp "$candidate" "$tmp"
  if [[ -e $config ]]; then chmod --reference="$config" "$tmp"; chown --reference="$config" "$tmp"; fi
  mv -fT "$tmp" "$config"
fi
if (( deps )); then
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends python3 python3-venv curl sudo nodejs
  if ! command -v npm >/dev/null; then DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends npm; fi
  if ! command -v configurable-http-proxy >/dev/null; then npm install -g configurable-http-proxy@4; fi
  if [[ ! -x $INSTALL_DIR/venv/bin/python ]]; then python3 -m venv "$INSTALL_DIR/venv"; fi
  "$INSTALL_DIR/venv/bin/pip" install -r "$INSTALL_DIR/requirements.txt"
fi
if (( hub_change )); then
  install -d -m 0700 "${INSTALL_DIR}/state"
  install -d -m 0755 "${INSTALL_DIR}/logs"

  LAB_SERVER_CONFIG="$config" "$INSTALL_DIR/venv/bin/jupyterhub" upgrade-db -f "$INSTALL_DIR/config/jupyterhub_config.py"
fi
if [[ ${MANAGE_HUB:-yes} == yes ]]; then
  activation_attempted=1
  if [[ ! -e $SERVICE_LINK ]]; then
    new_link=1
    ln -sfn "$INSTALL_DIR/systemd/jupyterhub.service" "$SERVICE_LINK"
  fi
  systemctl daemon-reload
  systemctl enable --now jupyterhub
  # Verify the HTTP route; a process may exit just after systemctl start succeeds.
  ready=0
  for _ in {1..30}; do
    if systemctl is-active --quiet jupyterhub &&
       [[ $(curl --noproxy '*' -s --max-time 2 -o /dev/null -w '%{http_code}' "$url") == 200 ]]; then ready=1; break; fi
    sleep 1
  done
  (( ready )) || fail "Hub の疎通確認に失敗しました: $url"
  if (( hub_change )); then hub_settings_hash > "$marker"; fi
  echo "JupyterHub 起動確認済み: $url"
fi
trap - EXIT HUP INT TERM
if (( web )); then LAB_SERVER_CONFIG="$config" LAB_SETUP_HUB_HEALTH_URL="$url" bash scripts/setup-web.sh "$backup"; fi
bash scripts/setup-access.sh "$backup"
pending_slurm=$("$slurm_packages" pending)
if [[ -n $pending_slurm ]]; then
  if [[ -f $backup/slurm-accounting-pending ]]; then
    "$slurm_packages" commit "$pending_slurm" "$backup/slurm-accounting-pending"
  else
    "$slurm_packages" commit "$pending_slurm"
  fi
fi
legacy_pending=$("$legacy_migration" pending)
if [[ -n $legacy_pending ]]; then "$legacy_migration" finish "$candidate" "$legacy_pending"; fi
echo "セットアップ完了。今回の設定・バックアップ: $backup"
