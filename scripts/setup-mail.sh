#!/usr/bin/env bash
# Optional university mail relay.
set -euo pipefail
(( EUID == 0 )) && [[ $# == 1 && -d $1 ]] || exit 2
parent=$(realpath -e "$1")
[[ $(stat -c %u:%a "$parent") == 0:700 ]] || { echo "root 所有・0700 のバックアップ先が必要です。" >&2; exit 1; }
backup=$parent/mail
mkdir -m 0700 -- "$backup"
cd "$(dirname "$0")/.."
ask() {
  local reply
  read -r -p "$1 [y/N] " reply || { echo "セットアップには管理者の入力が必要です。" >&2; exit 1; }
  case ${reply:-n} in [yY]|[yY][eE][sS]) return 0 ;; [nN]|[nN][oO]) return 1 ;; *) echo "y または n を指定してください。" >&2; exit 1 ;; esac
}

[[ -n ${SMTP_HOST:-} ]] || exit 0
bash scripts/check-prerequisites.sh mail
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
cp -a /etc/postfix "$backup/postfix"
restore() {
  local rc=$?
  if (( rc )); then
    cp -p "$backup/postfix/main.cf" /etc/postfix/main.cf
    for f in "$map" "$map.db"; do
      if [[ -f "$backup/postfix/${f##*/}" ]]; then cp -p "$backup/postfix/${f##*/}" "$f"; else rm -f -- "$f"; fi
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
