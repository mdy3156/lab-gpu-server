#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
scripts=$(cd "$(dirname "$0")" && pwd)
cd "${RUNTIME_DIRECTORY:?start via lab-status.service}"
# The legacy path may hold a report with job details.
rm -f -- index.html
if [[ ! -e resources && ! -L resources ]]; then
    mkdir -m 0750 -- resources
fi
if [[ -L resources || ! -d resources || ! -O resources || $(stat -c '%a' -- resources) != 750 ]]; then
    echo "Unsafe resource snapshot directory" >&2
    exit 1
fi
cd resources
trap 'rm -f -- index.html' ERR
trap 'rm -f -- index.html; exit 1' HUP INT TERM
if [[ -L index.html ]]; then
    rm -f -- index.html
fi
html=$(mktemp .status.XXXXXXXX)
trap 'rm -f -- "$html"' EXIT
python3 "$scripts/render_status.py" > "$html"
test -s "$html"
chmod 0640 "$html"
mv -fT -- "$html" index.html
