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
name=${name,,}
cert=${LAB_SERVER_TLS_CERT:-/etc/ssl/certs/lab-server.crt}
key=${LAB_SERVER_TLS_KEY:-/etc/ssl/private/lab-server.key}
if [[ ! $name =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ||
      ! $cert =~ ^/[A-Za-z0-9._/-]+$ || ! $key =~ ^/[A-Za-z0-9._/-]+$ || $key == "$cert" ]]; then
  echo "Invalid HTTPS hostname or certificate/key path." >&2
  exit 2
fi

mkdir -- "$1"
trap 'rm -f -- "$1"/{gateway.ini,agent.ini,policy.ini,lab-slurm-web.conf,status.conf}; rmdir -- "$1"' ERR
sed "s|__LAB_SERVER_NAME__|$name|g" "$root/slurm-web/gateway.ini.template" > "$1/gateway.ini"
sed "s|__LAB_SERVER_NAME__|$name|g" "$root/nginx/status-redirect.conf.template" > "$1/status.conf"
# Keep the vhost's network rules and any prior dashboard allowlist cumulative.
python3 - "$root/nginx/slurm-web.conf.template" "$root/nginx/status.conf" "$name" "$cert" "$key" > "$1/lab-slurm-web.conf" <<'PYACL'
import ipaddress
import re
import sys
from pathlib import Path

acl = Path("/etc/nginx/lab-status-vpn-allow.conf")
rules = ["    default 0;"]
if acl.exists() or acl.is_symlink():
    rules = ["    default 1;"]
    for line in acl.read_text().splitlines():
        line = line.partition("#")[0].strip()
        if not line:
            continue
        if re.fullmatch(r"deny\s+all\s*;", line):
            break
        match = re.fullmatch(r"allow\s+([^\s;]+)\s*;", line)
        try:
            network = ipaddress.ip_network(match[1]) if match else None
        except ValueError:
            network = None
        if network is None or network.prefixlen == 0:
            sys.exit(f"Review the existing dashboard allowlist in {acl}: {line}")
        rules.append(f"    {network} 0;")
template, locations, host, cert, key = sys.argv[1:]
replacements = {
    "__LAB_STATUS_ACL__": "\n".join(rules),
    "__LAB_STATUS_LOCATIONS__": "\n".join("    " + line if line else "" for line in Path(locations).read_text().splitlines()),
    "__LAB_SERVER_NAME__": host,
    "__LAB_SERVER_TLS_CERT__": cert,
    "__LAB_SERVER_TLS_KEY__": key,
}
content = Path(template).read_text()
for old, new in replacements.items():
    content = content.replace(old, new)
print(content, end="")
PYACL
cp -- "$root"/slurm-web/{agent,policy}.ini "$1/"
