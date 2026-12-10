#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
scripts=$(cd "$(dirname "$0")" && pwd)
cd "${RUNTIME_DIRECTORY:?start via lab-status.service}"
trap 'rm -f -- index.html' ERR
trap 'rm -f -- index.html; exit 1' HUP INT TERM
html=$(mktemp .status.XXXXXXXX)
trap 'rm -f -- "$html"' EXIT
python3 "$scripts/render_status.py" > "$html"
chmod 0640 "$html"
mv -f -- "$html" index.html
