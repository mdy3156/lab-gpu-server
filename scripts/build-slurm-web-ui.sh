#!/usr/bin/env bash
# Build upstream v8's Vue router and assets for the Hub HTTPS subpath.
set -euo pipefail
umask 022
dest=/usr/local/share/lab-server/slurm-web-8.0.0-pam-v1
[[ ! -s $dest/index.html ]] || exit 0
install -d -m0755 "$(dirname "$dest")"
build=$(mktemp -d /var/tmp/lab-slurm-web-build.XXXXXXXX)
stage=$(mktemp -d "${dest}.XXXXXXXX")
trap 'rm -rf -- "$build" "$stage"' EXIT
install -m0644 "$(dirname "$0")/../slurm-web/lab-ui.patch" "$build/lab-ui.patch"
chown nobody "$build"
runuser -u nobody -- env HOME="$build" bash -se <<'BUILD'
cd "$HOME"
curl -fsSL --retry 2 https://codeload.github.com/rackslab/Slurm-web/tar.gz/refs/tags/v8.0.0 -o source.tar.gz
echo 'ae0901d33a549b01b3287c1332e4ff5db05dfd572b41611f9a5260f8c54cba1f  source.tar.gz' | sha256sum -c -
tar xzf source.tar.gz --strip-components=1 --wildcards '*/frontend' '*/assets'
# Noble's system Node is too old for v8's Vite. This runtime is build-only.
if ! command -v node >/dev/null || ! command -v npm >/dev/null ||
   ! node -e 'const [major, minor] = process.versions.node.split(".").map(Number); process.exit(major >= 23 || (major === 22 && minor >= 12) || (major === 20 && minor >= 19) ? 0 : 1)'; then
    case "$(uname -m)" in
        x86_64) arch=x64; digest=9a6bc82f9b491279147219f6a18add1e18424dce90d41d2a5fcd69d4924ba3aa ;;
        aarch64) arch=arm64; digest=0f3550d58d45e5d3cf7103d9e3f69937f09fe82fb5dd474c66a5d816fa58c9ee ;;
        *) echo "Need a supported Node runtime on this architecture" >&2; exit 1 ;;
    esac
    archive="node-v22.22.1-linux-$arch.tar.xz"
    curl -fsSL --retry 2 "https://nodejs.org/dist/v22.22.1/$archive" -o "$archive"
    echo "$digest  $archive" | sha256sum -c -
    mkdir node
    tar xJf "$archive" --strip-components=1 -C node
    export PATH="$HOME/node/bin:$PATH"
fi
cd frontend
# Use the PAM bootstrap and protected job actions with the native v8 views.
patch --fuzz=0 -p1 < "$HOME/lab-ui.patch"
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
