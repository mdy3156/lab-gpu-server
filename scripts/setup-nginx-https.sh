#!/usr/bin/env bash
set -euo pipefail

INSTALL_DIR="/opt/lab-server"
NGINX_TEMPLATE="${INSTALL_DIR}/nginx/jupyterhub.conf"
NGINX_CONFIG="/etc/nginx/conf.d/lab-server-jupyterhub.conf"

LAB_SERVER_NAME="${LAB_SERVER_NAME:-_}"
LAB_SERVER_TLS_CERT="${LAB_SERVER_TLS_CERT:-/etc/ssl/certs/lab-server.crt}"
LAB_SERVER_TLS_KEY="${LAB_SERVER_TLS_KEY:-/etc/ssl/private/lab-server.key}"
LAB_SERVER_CREATE_SELF_SIGNED="${LAB_SERVER_CREATE_SELF_SIGNED:-0}"

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: setup-nginx-https.sh must be run as root." >&2
  exit 1
fi

if [[ ! -f "${NGINX_TEMPLATE}" ]]; then
  echo "ERROR: missing Nginx template: ${NGINX_TEMPLATE}" >&2
  echo "Run sudo bash setup.sh first so the repository is synced to ${INSTALL_DIR}." >&2
  exit 1
fi

if [[ $# -gt 1 || (${1:-} != "" && ${1:-} != "--apply") ]]; then
  echo "Usage: setup-nginx-https.sh [--apply]" >&2
  exit 2
fi
if [[ ! $LAB_SERVER_NAME =~ ^[a-zA-Z0-9._-]+$ ||
      ! $LAB_SERVER_TLS_CERT =~ ^/[a-zA-Z0-9._/-]+$ ||
      ! $LAB_SERVER_TLS_KEY =~ ^/[a-zA-Z0-9._/-]+$ ||
      $LAB_SERVER_TLS_CERT == "$LAB_SERVER_TLS_KEY" ]]; then
  echo "Invalid server name or TLS certificate/key paths." >&2
  exit 1
fi
exec 9>/run/lab-nginx.lock
flock -x 9

command -v nginx >/dev/null && command -v openssl >/dev/null || {
  echo "Install nginx and openssl first." >&2
  exit 1
}

if [[ ${LAB_SERVER_CREATE_SELF_SIGNED} == 1 && ! -e $LAB_SERVER_TLS_CERT && ! -e $LAB_SERVER_TLS_KEY ]]; then
  echo "==> Creating self-signed TLS certificate for ${LAB_SERVER_NAME}"
  mkdir -p "$(dirname "${LAB_SERVER_TLS_CERT}")" "$(dirname "${LAB_SERVER_TLS_KEY}")"
  openssl req -x509 -nodes -newkey rsa:4096 -days 365 \
    -subj "/CN=${LAB_SERVER_NAME}" \
    -keyout "${LAB_SERVER_TLS_KEY}" \
    -out "${LAB_SERVER_TLS_CERT}"
  chmod 0600 "${LAB_SERVER_TLS_KEY}"
fi

if [[ ! -f "${LAB_SERVER_TLS_CERT}" || ! -f "${LAB_SERVER_TLS_KEY}" ]]; then
  cat >&2 <<EOF
ERROR: TLS certificate/key not found.

Set the certificate paths and rerun:
  sudo LAB_SERVER_NAME=<hostname> \\
       LAB_SERVER_TLS_CERT=/path/to/fullchain.pem \\
       LAB_SERVER_TLS_KEY=/path/to/privkey.pem \\
       bash ${INSTALL_DIR}/scripts/setup-nginx-https.sh

For temporary testing only, create a self-signed certificate:
  sudo LAB_SERVER_NAME=<hostname> \\
       LAB_SERVER_CREATE_SELF_SIGNED=1 \\
       bash ${INSTALL_DIR}/scripts/setup-nginx-https.sh
EOF
  exit 1
fi

config_dir=$(dirname "$NGINX_CONFIG")
mkdir -p "$config_dir" /etc/nginx/lab-server.d
if [[ -L $NGINX_CONFIG ]]; then
  echo "Review the symlinked vhost manually: $NGINX_CONFIG" >&2
  exit 1
fi
candidate=$(mktemp "$config_dir/.lab-nginx.XXXXXXXX")
trap 'rm -f -- "$candidate"' EXIT
sed \
  -e "s#__LAB_SERVER_NAME__#${LAB_SERVER_NAME}#g" \
  -e "s#__LAB_SERVER_TLS_CERT__#${LAB_SERVER_TLS_CERT}#g" \
  -e "s#__LAB_SERVER_TLS_KEY__#${LAB_SERVER_TLS_KEY}#g" \
  "$NGINX_TEMPLATE" > "$candidate"

backup=
changed=0
if ! cmp -s "$candidate" "$NGINX_CONFIG"; then
  if [[ -f $NGINX_CONFIG ]]; then
    diff -u "$NGINX_CONFIG" "$candidate" || [[ $? == 1 ]]
    if [[ ${1:-} != --apply ]]; then
      echo "Preserve site-specific settings by merging this diff, or rerun with --apply to replace the vhost." >&2
      exit 1
    fi
    backup=$(mktemp "$config_dir/lab-server-jupyterhub.bak.XXXXXXXX")
    cp -p "$NGINX_CONFIG" "$backup"
    echo "Saved previous vhost to $backup"
  fi
  chmod 0644 "$candidate"
  mv -T "$candidate" "$NGINX_CONFIG"
  changed=1
fi

activate() {
  nginx -t || return 1
  if systemctl is-active --quiet nginx; then
    systemctl reload nginx
  else
    systemctl start nginx
  fi
}
if ! activate; then
  if [[ $changed == 1 ]]; then
    if [[ -n $backup ]]; then
      cp -p "$backup" "$NGINX_CONFIG"
    else
      rm -f -- "$NGINX_CONFIG"
    fi
  fi
  echo "Nginx validation or activation failed. Restored previous vhost configuration." >&2
  exit 1
fi
systemctl enable nginx
echo "JupyterHub is served through Nginx at https://${LAB_SERVER_NAME}/"
