#!/usr/bin/env bash
# Render site-specific configuration for review before touching running services.
set -euo pipefail
umask 077
if [[ $# != 1 ]]; then
  echo "Usage: LAB_SERVER_NAME=hostname $0 NEW_DIRECTORY" >&2
  exit 2
fi

root=$(cd "$(dirname "$0")/.." && pwd)
name=${LAB_SERVER_NAME:?Set the hostname on the HTTPS certificate}
cert=${LAB_SERVER_TLS_CERT:-/etc/ssl/certs/lab-server.crt}
key=${LAB_SERVER_TLS_KEY:-/etc/ssl/private/lab-server.key}
if [[ ! $name =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ||
      ! $cert =~ ^/[A-Za-z0-9._/-]+$ || ! $key =~ ^/[A-Za-z0-9._/-]+$ || $key == "$cert" ]]; then
  echo "Invalid HTTPS hostname or certificate/key path." >&2
  exit 2
fi

mkdir -- "$1"
trap 'rm -f -- "$1"/{gateway.ini,agent.ini,policy.ini,lab-slurm-web.conf}; rmdir -- "$1"' ERR
sed "s|__LAB_SERVER_NAME__|$name|g" "$root/slurm-web/gateway.ini.template" > "$1/gateway.ini"
sed -e "s|__LAB_SERVER_NAME__|$name|g" -e "s|__LAB_SERVER_TLS_CERT__|$cert|g" \
    -e "s|__LAB_SERVER_TLS_KEY__|$key|g" "$root/nginx/slurm-web.conf.template" > "$1/lab-slurm-web.conf"
cp -- "$root"/slurm-web/{agent,policy}.ini "$1/"
