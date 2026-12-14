#!/usr/bin/env bash
# Build upstream v8's Vue router and assets for the dashboard HTTPS subpath.
set -euo pipefail
umask 022
dest=/usr/local/share/lab-server/slurm-web-8.0.0-pam-v2
[[ ! -s $dest/index.html ]] || exit 0
command -v npm >/dev/null && command -v patch >/dev/null &&
    node -e 'const [major, minor] = process.versions.node.split(".").map(Number); process.exit(major >= 23 || (major === 22 && minor >= 12) || (major === 20 && minor >= 19) ? 0 : 1)' ||
    { echo "Install Ubuntu 26.04 nodejs, npm and patch first." >&2; exit 1; }
install -d -m0755 "$(dirname "$dest")"
build=$(mktemp -d /var/tmp/lab-slurm-web-build.XXXXXXXX)
stage=$(mktemp -d "${dest}.XXXXXXXX")
trap 'rm -rf -- "$build" "$stage"' EXIT
install -m0644 "$(dirname "$0")/../slurm-web/lab-ui.patch" "$build/lab-ui.patch"
install -m0644 "$(dirname "$0")/../slurm-web/ui/"*.vue "$build/"
chown nobody "$build"
runuser -u nobody -- env HOME="$build" bash -se <<'BUILD'
cd "$HOME"
curl -fsSL --retry 2 https://codeload.github.com/rackslab/Slurm-web/tar.gz/refs/tags/v8.0.0 -o source.tar.gz
echo 'ae0901d33a549b01b3287c1332e4ff5db05dfd572b41611f9a5260f8c54cba1f  source.tar.gz' | sha256sum -c -
tar xzf source.tar.gz --strip-components=1 --wildcards '*/frontend' '*/assets'
cd frontend
# Use the PAM bootstrap and protected job actions with the native v8 views.
patch --fuzz=0 -p1 < "$HOME/lab-ui.patch"
cp "$HOME/"*.vue src/views/
# The gateway serves static assets from assets/ and logo/.
mkdir -p public/assets
mv public/chart_placeholder.svg public/assets/
npm ci --ignore-scripts --no-audit --no-fund
npm run build-only -- --base=/status/
grep -q 'src="/status/assets/' dist/index.html
BUILD
runuser -u nobody -- tar -C "$build/frontend/dist" -cf - . |
    tar --no-same-owner --no-same-permissions -C "$stage" -xf -
if [[ -n $(find "$stage" ! -type f ! -type d -print -quit) ]]; then
    echo "Unexpected file type in Slurm-web UI" >&2
    exit 1
fi
chmod -R u=rwX,go=rX "$stage"
mv -T -- "$stage" "$dest"
