#!/usr/bin/env bash
# Optional login restrictions and university relay configuration.
set -euo pipefail
(( EUID == 0 )) && [[ $# == 1 && -d $1 ]] || exit 2
parent=$(realpath -e "$1")
[[ $(stat -c %u:%a "$parent") == 0:700 ]] || { echo "root 所有・0700 のバックアップ先が必要です。" >&2; exit 1; }
backup=$parent/access
mkdir -m 0700 -- "$backup"
cd "$(dirname "$0")/.."
ask() {
  local reply
  read -r -p "$1 [y/N] " reply || { echo "セットアップには管理者の入力が必要です。" >&2; exit 1; }
  case ${reply:-n} in [yY]|[yY][eE][sS]) return 0 ;; [nN]|[nN][oO]) return 1 ;; *) echo "y または n を指定してください。" >&2; exit 1 ;; esac
}

if [[ ${ENABLE_SSH:-no} == yes ]]; then
  if ! command -v sshd >/dev/null; then apt-get install -y openssh-server; fi
  if ! systemctl is-active --quiet ssh.socket && ! systemctl is-active --quiet ssh.service; then systemctl enable --now ssh; fi
fi

if [[ -n ${SSH_USERS:-} ]]; then
  [[ $(stat -fc %T /sys/fs/cgroup) == cgroup2fs ]] || { echo "cgroup v2 を確認してください。" >&2; exit 1; }
  cat systemd/ssh-user-limits.conf
  sshd_config=$(sshd -T)
  grep -qx 'usepam yes' <<<"$sshd_config" || { echo "sshd の UsePAM を確認してください。" >&2; exit 1; }
  read -r -a users <<< "$SSH_USERS"
  (( ${#users[@]} )) || { echo "対象の学生アカウントを入力してください。" >&2; exit 1; }
  uid_min=$(awk '$1=="UID_MIN" { print $2; exit }' /etc/login.defs)
  for user in "${users[@]}"; do
    uid=$(id -u -- "$user")
    groups=$(id -Gn -- "$user")
    if (( uid < ${uid_min:-1000} )) || [[ $uid == "${SUDO_UID:-}" || " $groups " == *" sudo "* ]]; then
      echo "管理者・サービスアカウントを除いてください: $user" >&2; exit 1
    fi
    if ! cmp -s systemd/ssh-user-limits.conf "/etc/systemd/system/user-$uid.slice.d/90-lab.conf" &&
       systemctl is-active --quiet "user-$uid.slice"; then
      echo "$user のログインセッションを終了してから制限を変更してください。" >&2; exit 1
    fi
  done
  for user in "${users[@]}"; do
    uid=$(id -u -- "$user")
    dest="/etc/systemd/system/user-$uid.slice.d/90-lab.conf"
    if cmp -s systemd/ssh-user-limits.conf "$dest"; then continue; fi
    if [[ -e $dest ]]; then
      diff -u "$dest" systemd/ssh-user-limits.conf || [[ $? == 1 ]]
      ask "$user の既存の制限を更新しますか？" || continue
      cp -a "$dest" "$backup/user-$uid.conf"
    fi
    install -D -m 0644 systemd/ssh-user-limits.conf "$dest"
  done
  systemctl daemon-reload
  echo "次の SSH ログインで scripts/check-slurm-gpu-isolation.sh を実行して制限を確認してください。"
fi

[[ -n ${SMTP_HOST:-} ]] || exit 0
if [[ -x /usr/sbin/sendmail ]] && ! command -v postconf >/dev/null; then
  echo "既存 MTA を保持します。配送設定はその MTA の管理方法に従ってください。"
  exit 0
fi
host=$SMTP_HOST
port=${SMTP_PORT:-}
[[ $host =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ &&
   $port =~ ^[1-9][0-9]{0,4}$ && $port -le 65535 ]] || { echo "SMTP 接続先が不正です。" >&2; exit 1; }
wrapper=${SMTP_WRAPPER:-no}
sasl=${SMTP_SASL:-no}
map=/etc/postfix/lab-sasl-passwd
if [[ $sasl == yes && ( ! -s $map || $(stat -c '%u:%a' "$map") != 0:600 ) ]]; then
  echo "$map に [$host]:$port ユーザー名:パスワード を root 所有・0600 で保存してください。" >&2
  exit 1
fi
desired=("inet_interfaces = loopback-only" "relayhost = [$host]:$port"
         "smtp_tls_security_level = secure" "smtp_tls_CApath = /etc/ssl/certs"
         "smtp_tls_wrappermode = $wrapper" "smtp_sasl_auth_enable = $sasl")
if [[ $sasl == yes ]]; then
  desired+=("smtp_sasl_password_maps = hash:$map" "smtp_sasl_tls_security_options = noanonymous")
fi
if command -v postconf >/dev/null && systemctl is-active --quiet postfix &&
   [[ $sasl != yes || ( -s $map.db && ! $map -nt $map.db ) ]]; then
  matched=1
  for setting in "${desired[@]}"; do
    [[ $(postconf -h "${setting%% *}") == "${setting#* = }" ]] || matched=0
  done
  (( ! matched )) || exit 0
fi
echo "ローカルのみでメールを受け付け、[$host]:$port への TLS 配送を設定します。"
ask "このホストの既存の配送設定をバックアップして適用しますか？" || exit 0
if [[ -d /etc/postfix ]]; then cp -a /etc/postfix "$backup/postfix"; fi
apt-get install -y postfix bsd-mailx ca-certificates
if [[ $sasl == yes ]]; then apt-get install -y libsasl2-modules; fi
# Snapshot package defaults on a new host as well as existing site settings.
cp -a /etc/postfix "$backup/pre-relay"
restore() {
  local rc=$?
  if (( rc )); then
    cp -p "$backup/pre-relay/main.cf" /etc/postfix/main.cf
    for f in "$map" "$map.db"; do
      if [[ -f "$backup/pre-relay/${f##*/}" ]]; then cp -p "$backup/pre-relay/${f##*/}" "$f"; else rm -f -- "$f"; fi
    done
    systemctl restart postfix || true
    echo "SMTP 設定を復元しました: $backup" >&2
  fi
}
trap restore EXIT
trap 'exit 1' HUP INT TERM
if [[ $sasl == yes ]]; then
  umask 077
  postmap "hash:$map"
  chmod 0600 "$map.db"
  postmap -q "[$host]:$port" "hash:$map" >/dev/null
fi
postconf -e "${desired[@]}"
postfix check
systemctl restart postfix
echo "SMTP リレーを設定しました。個人の宛先は ~/.slurm/defaults に保存します。"
