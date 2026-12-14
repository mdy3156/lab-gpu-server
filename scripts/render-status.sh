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
trap 'rm -f -- dashboard.json' ERR
trap 'rm -f -- dashboard.json; exit 1' HUP INT TERM
snapshot=$(mktemp .status.XXXXXXXX)
trap 'rm -f -- "$snapshot"' EXIT
python3 "$scripts/render_status.py" > "$snapshot"
test -s "$snapshot"
chmod 0640 "$snapshot"
mv -fT -- "$snapshot" dashboard.json
