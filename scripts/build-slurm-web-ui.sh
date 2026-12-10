#!/usr/bin/env bash
# Build upstream v4's Vue router and assets for the Hub HTTPS subpath.
set -euo pipefail
umask 022
dest=/usr/local/share/lab-server/slurm-web-4.2.0-pam-v1
[[ ! -s $dest/index.html ]] || exit 0
install -d -m0755 "$(dirname "$dest")"
build=$(mktemp -d /var/tmp/lab-slurm-web-build.XXXXXXXX)
stage=$(mktemp -d "${dest}.XXXXXXXX")
trap 'rm -rf -- "$build" "$stage"' EXIT
install -m0644 "$(dirname "$0")/../slurm-web/lab-ui.patch" "$build/lab-ui.patch"
chown nobody "$build"
runuser -u nobody -- env HOME="$build" bash -se <<'BUILD'
cd "$HOME"
curl -fsSL --retry 2 https://codeload.github.com/rackslab/Slurm-web/tar.gz/a27ef7ab6f422c722cf93922d7695ae98af09120 -o source.tar.gz
echo 'a4ca63455809dbac2ededcb05b1abc125bc6852048cbed86f68dc919c82fa01e  source.tar.gz' | sha256sum -c -
tar xzf source.tar.gz --strip-components=1 --wildcards '*/frontend' '*/assets'
cd frontend
# Apply the lab job controls and single-cluster navigation.
patch --fuzz=0 -p1 < "$HOME/lab-ui.patch"
# v4 hardcodes this fetch; Vite handles the router and asset URLs with --base.
sed -i "s|fetch('/config.json')|fetch(import.meta.env.BASE_URL + 'config.json')|" src/plugins/runtimeConfiguration.ts
# The gateway serves static assets from assets/ and logo/.
mkdir -p public/assets
mv public/chart_placeholder.svg public/assets/chart_placeholder.svg
sed -i 's|src="/chart_placeholder.svg"|src="/assets/chart_placeholder.svg"|' src/components/dashboard/Chart*Histogram.vue
npm ci --ignore-scripts --no-audit --no-fund
npm run build-only -- --base=/status/
grep -q 'src="/status/assets/' dist/index.html
sed -i 's|</body>|<a href="/status/hardware/" style="position:fixed;bottom:.75rem;right:.75rem;z-index:9999;background:#172554;color:white;padding:.4rem .75rem">Hardware usage and job history</a><a href="/status/auth/logout" style="position:fixed;bottom:.75rem;left:.75rem;z-index:9999;background:white;color:#172554;padding:.4rem .75rem">ログアウト</a></body>|' dist/index.html
BUILD
runuser -u nobody -- tar -C "$build/frontend/dist" -cf - . |
    tar --no-same-owner --no-same-permissions -C "$stage" -xf -
if [[ -n $(find "$stage" ! -type f ! -type d -print -quit) ]]; then
    echo "Unexpected file type in Slurm-web UI" >&2
    exit 1
fi
chmod -R u=rwX,go=rX "$stage"
mv -T -- "$stage" "$dest"
