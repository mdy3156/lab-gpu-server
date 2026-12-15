#!/usr/bin/env bash
# Root stage of ./setup.sh. Keep snapshots and candidate files outside the install tree.
set -euo pipefail
umask 022
unset SLURM_CLUSTERS SLURM_JWT SQUEUE_CLUSTER SQUEUE_CLUSTERS SACCTMGR_CLUSTER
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
bash scripts/check-prerequisites.sh platform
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
legacy_users=
while IFS= read -r line || [[ -n $line ]]; do
  case "$line" in ''|'#'*) continue ;; esac
  key=${line%%=*}
  case "$key" in
    MANAGE_HUB|MANAGE_SLURM|MANAGE_WEB|LAB_SERVER_NAME|LAB_SERVER_TLS_CERT|LAB_SERVER_TLS_KEY) ;;
    PORTAL_USERS|PORTAL_ADMINS|PORTAL_VPN_443_CONFIRMED|PORTAL_VPN_8443_CONFIRMED|SLURM_USERS|SLURM_SYNC_USERS|SSH_USERS|ENABLE_SSH|\
    SMTP_HOST|SMTP_PORT|SMTP_WRAPPER|SMTP_SASL)
      if [[ $key == PORTAL_USERS ]]; then legacy_users=${line#*=}; fi
      echo "廃止済みの $key は無視します。$site から削除できます。" >&2
      continue ;;
    SLURM_PACKAGE_DIR) echo "Ignoring obsolete SLURM_PACKAGE_DIR in $site." >&2; continue ;;
    *) fail "$site の不明な項目: $key" ;;
  esac
  [[ $line == *=* ]] || fail "$site: $key に = が必要です。"
  export "$key=${line#*=}"
done < "$site"
MANAGE_HUB=${MANAGE_HUB:-yes}
MANAGE_WEB=${MANAGE_WEB:-yes}
MANAGE_SLURM=${MANAGE_SLURM:-auto}
for key in MANAGE_HUB MANAGE_WEB; do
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

web=0
if [[ $MANAGE_WEB == yes ]]; then
  [[ -z $legacy_users ]] || fail "$site の PORTAL_USERS による制限は廃止しました。Linux の PAM 認証に移行する場合はこの行を削除してください。"
  web=1
  LAB_SERVER_CONFIG="$candidate" LAB_SETUP_HUB_HEALTH_URL="$url" bash scripts/setup-web.sh --preflight
elif [[ -f /etc/lab-server/web.conf ]]; then
  if [[ $MANAGE_HUB == yes ]] && grep -qxF hub-job-control-v1 /etc/lab-server/web.conf; then
    fail "旧 Hub のジョブ操作画面を利用中です。先に MANAGE_WEB=yes で /status/ へ移行してください。"
  fi
  echo "既存 Web サービスの設定は今回適用しません。"
fi

if [[ $MANAGE_HUB == yes ]]; then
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
  bash scripts/check-prerequisites.sh hub > "$backup/hub-versions"
fi

manage_slurm=0
case $MANAGE_SLURM in
  auto) if [[ ! -s /etc/slurm/slurm.conf ]]; then manage_slurm=1; fi ;;
  yes) manage_slurm=1 ;;
  no) ;;
  *) fail "MANAGE_SLURM は auto/yes/no で指定してください。" ;;
esac
if (( manage_slurm )); then
  bash scripts/check-prerequisites.sh slurm
  bash scripts/check-slurm-installation.sh
  LAB_SERVER_CONFIG="$candidate" python3 scripts/generate-slurm-config-single-node.py --check-gpus
else
  [[ $(scontrol -V) == 'slurm 26.11.0' ]] || fail "Slurm 26.11.0 is required. Update Slurm separately."
  sinfo --noheader >/dev/null
  available_qos=$(sacctmgr -nP show qos normal format=Name)
  [[ $available_qos == normal ]] || fail "既存 Slurm で normal QoS を確認できません。MANAGE_SLURM=yes で設定を確認できます。"
fi

# Include independently updated runtimes even when requirements.txt is unchanged.
hub_settings_hash() {
  sha256sum -- "$config"
  if [[ -f $env_file ]]; then sha256sum -- "$env_file"; fi
  if [[ -f $backup/hub-versions ]]; then cat "$backup/hub-versions"; fi
}
marker="$INSTALL_DIR/state/setup-hub.sha256"
hub_change=0
if [[ $MANAGE_HUB == yes ]]; then
  for file in requirements.txt config/jupyterhub_config.py systemd/jupyterhub.service bin/*; do
    if ! cmp -s "$file" "$INSTALL_DIR/$file"; then hub_change=1; break; fi
  done
  if ! cmp -s "$candidate" "$config" || [[ ! -f $marker ]] || ! hub_settings_hash | cmp -s - "$marker"; then
    hub_change=1
  fi
fi
active=0
systemctl is-active --quiet jupyterhub && active=1
check_hub_jobs() {
  local job_name active_jobs
  job_name=$(python3 -c 'import sys,tomllib; print(tomllib.load(open(sys.argv[1],"rb")).get("slurm", {}).get("job_name", "jupyterhub-singleuser"))' "$current")
  active_jobs=$(squeue --noheader --name="$job_name" --format='%i %u %T')
  [[ -z $active_jobs ]] || fail "旧 Jupyter セッションを終了して再実行してください:
$active_jobs"
}
sync_units=(lab-slurm-users.path lab-slurm-users.service)
shared_commands=(sbm runmail)
for name in "${shared_commands[@]}"; do
  dest=/usr/local/bin/$name
  if [[ -e $dest || -L $dest ]]; then
    [[ -L $dest && $(readlink "$dest") == "$INSTALL_DIR/scripts/$name" ]] ||
      fail "管理外のコマンドを確認してください: $dest"
  fi
done
sync_installed=0
for unit in "${sync_units[@]}"; do
  dest=/etc/systemd/system/$unit
  if [[ -e $dest || -L $dest ]]; then
    [[ -L $dest && $(readlink "$dest") == "$INSTALL_DIR/systemd/$unit" ]] ||
      fail "管理外のユニットを確認してください: $dest"
    sync_installed=1
  fi
done
if [[ $MANAGE_SLURM != no ]]; then
  candidates=$(python3 -IB scripts/sync-slurm-users.py --preview)
  echo "Slurm 自動登録の対象（既存の所属は維持）: $candidates"
elif (( sync_installed )); then
  echo "Slurm 自動登録を無効化（既存の所属は維持）"
fi
echo "Hub 更新=$hub_change  Slurm 構成変更=$manage_slurm  Web 管理=$web（1=有効）"
ask "上記の構成で研究室の設定を適用しますか？ [y/N]" n || exit 0
sync_to_install_dir() {
  echo "==> Syncing repository from ${SOURCE_DIR} to ${INSTALL_DIR}"
  install -d -m 0755 "${INSTALL_DIR}"

  local -a exclude_config=()
  # Legacy links must keep their old contents until the Web transaction
  # snapshots the unit and installs a standalone file under /etc/systemd.
  local unit
  for unit in systemd/lab-*; do
    [[ $unit != systemd/lab-slurm-users.* && $unit != systemd/lab-storage.* ]] || continue
    if [[ -L /etc/systemd/system/${unit##*/} ]]; then exclude_config+=("--exclude=$unit"); fi
  done
  if [[ -e "${INSTALL_DIR}/config/lab-server.toml" ]]; then
    exclude_config+=(--exclude=config/lab-server.toml)
  fi
  if [[ $MANAGE_HUB == no ]]; then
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
if (( hub_change )); then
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
if (( manage_slurm )); then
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
if [[ $MANAGE_HUB == yes || ! -e $config ]] && ! cmp -s "$candidate" "$config"; then
  [[ -d $(dirname "$config") ]] || install -d -m0755 "$(dirname "$config")"
  tmp=$(mktemp "$(dirname "$config")/.lab-server.XXXXXXXX")
  cp "$candidate" "$tmp"
  if [[ -e $config ]]; then chmod --reference="$config" "$tmp"; chown --reference="$config" "$tmp"; fi
  mv -fT "$tmp" "$config"
fi
if (( hub_change )); then
  install -d -m 0700 "${INSTALL_DIR}/state"

  LAB_SERVER_CONFIG="$config" "$INSTALL_DIR/venv/bin/jupyterhub" upgrade-db -f "$INSTALL_DIR/config/jupyterhub_config.py"
fi
if [[ $MANAGE_HUB == yes ]]; then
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
for name in "${shared_commands[@]}"; do
  dest=/usr/local/bin/$name
  if [[ ! -L $dest ]]; then
    ln -sT "$INSTALL_DIR/scripts/$name" "$dest"
  fi
done
if [[ $MANAGE_SLURM != no ]]; then
  systemctl daemon-reload
  systemctl enable --now "$INSTALL_DIR/systemd/lab-slurm-users.path" "$INSTALL_DIR/systemd/lab-slurm-users.service"
elif (( sync_installed )); then
  systemctl stop "${sync_units[@]}"
  systemctl disable "${sync_units[@]}"
fi
echo "セットアップ完了。今回の設定・バックアップ: $backup"
