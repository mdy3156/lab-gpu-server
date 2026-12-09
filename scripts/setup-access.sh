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

if ! command -v sshd >/dev/null; then
  if ask "VPN の接続制限を確認して OpenSSH server を導入しますか？"; then
    apt-get install -y openssh-server
    systemctl enable --now ssh
  fi
elif ! systemctl is-active --quiet ssh.socket && ! systemctl is-active --quiet ssh.service; then
  if ask "停止中の OpenSSH サービスを起動しますか？"; then systemctl enable --now ssh; fi
fi

if ask "SSH ログイン時の CPU・RAM・GPU 制限を学生アカウントに適用しますか？"; then
  [[ $(stat -fc %T /sys/fs/cgroup) == cgroup2fs ]] || { echo "cgroup v2 を確認してください。" >&2; exit 1; }
  cat systemd/ssh-user-limits.conf
  sshd_config=$(sshd -T)
  grep -qx 'usepam yes' <<<"$sshd_config" || { echo "sshd の UsePAM を確認してください。" >&2; exit 1; }
  read -r -p "この制限を適用する Linux ユーザー名（空白区切り）: " -a users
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

if ! ask "大学が指定した SMTP リレーでこのホストの Postfix を構成しますか？"; then exit 0; fi
if [[ -x /usr/sbin/sendmail ]] && ! command -v postconf >/dev/null; then
  echo "既存 MTA を保持します。配送設定はその MTA の管理方法に従ってください。"
  exit 0
fi
read -r -p "リレー先のホスト名: " host
read -r -p "大学指定のポート番号: " port
[[ $host =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ &&
   $port =~ ^[1-9][0-9]{0,4}$ && $port -le 65535 ]] || { echo "SMTP 接続先が不正です。" >&2; exit 1; }
wrapper=no
if ask "接続時から TLS を使いますか？（STARTTLS の場合は n）"; then wrapper=yes; fi
sasl=no
if ask "大学の SMTP サーバーは SASL 認証を要求しますか？"; then sasl=yes; fi
echo "ローカルのみでメールを受け付け、[$host]:$port への TLS 配送を設定します。"
ask "このホストの既存の配送設定をバックアップして適用しますか？" || exit 0
if [[ -d /etc/postfix ]]; then cp -a /etc/postfix "$backup/postfix"; fi
apt-get install -y postfix bsd-mailx ca-certificates
if [[ $sasl == yes ]]; then apt-get install -y libsasl2-modules; fi
# Snapshot package defaults on a new host as well as existing site settings.
cp -a /etc/postfix "$backup/pre-relay"
map=/etc/postfix/lab-sasl-passwd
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
  touch "$map"; chmod 0600 "$map"
  echo "次のキーに対応する資格情報をエディタで設定してください: [$host]:$port ユーザー名:パスワード"
  if ! command -v editor >/dev/null; then apt-get install -y nano; fi
  editor "$map"
  postmap "hash:$map"
  chmod 0600 "$map.db"
  postmap -q "[$host]:$port" "hash:$map" >/dev/null
  postconf -e "smtp_sasl_password_maps = hash:$map" 'smtp_sasl_tls_security_options = noanonymous'
fi
postconf -e 'inet_interfaces = loopback-only' "relayhost = [$host]:$port" \
  'smtp_tls_security_level = secure' 'smtp_tls_CApath = /etc/ssl/certs' \
  "smtp_tls_wrappermode = $wrapper" "smtp_sasl_auth_enable = $sasl"
postfix check
systemctl restart postfix
echo "SMTP リレーを設定しました。個人の宛先は ~/.slurm/defaults に保存します。"
