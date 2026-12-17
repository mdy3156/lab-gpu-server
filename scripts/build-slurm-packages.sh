#!/usr/bin/env bash
# Build pinned SchedMD native packages on a disposable Ubuntu 26.04 AMD64 builder.
set -euo pipefail
[[ $# == 1 && -d $1 ]] || { echo "Usage: $0 OUTPUT_DIR (non-root Resolute AMD64)" >&2; exit 2; }
. /etc/os-release
[[ $ID == ubuntu && $VERSION_ID == 26.04 && $(dpkg --print-architecture) == amd64 && $EUID != 0 ]] ||
    { echo 'Use an unprivileged Ubuntu 26.04 AMD64 builder.' >&2; exit 2; }
out=$(realpath -- "$1")
version=26.11.0
digest=24673268f18ef653a2869d491bbb25c7d883c7ea796933706e745aa883aab033
[[ ! -e $out/$version ]] || { echo "$out/$version already exists" >&2; exit 1; }
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd "$work"
archive=slurm-$version.tar.bz2
curl --fail --silent --show-error --location "https://download.schedmd.com/slurm/$archive" -o "$archive"
printf '%s  %s\n' "$digest" "$archive" | sha256sum --check
tar -xjf "$archive"
cd "slurm-$version"
# dpkg-checkbuilddeps reports missing packages without modifying the builder.
dpkg-checkbuilddeps
DEB_BUILD_OPTIONS="parallel=${LAB_SLURM_BUILD_JOBS:-4} noautodbgsym" dpkg-buildpackage -b -us -uc
# Slurm silently omits the NVML plugin when the builder lacks its headers or library.
if ! dpkg-deb --fsys-tarfile ../slurm-smd_*_amd64.deb |
    tar -tf - ./usr/lib/x86_64-linux-gnu/slurm/gpu_nvml.so >/dev/null; then
    echo "Missing gpu_nvml.so. Install libnvidia-ml-dev on the Ubuntu 26.04 builder and rebuild." >&2
    exit 1
fi
mkdir "$out/$version"
for package in slurm-smd{,-client,-slurmd,-slurmctld,-slurmdbd,-slurmrestd}; do
    install -m 0644 ../"${package}_"*_amd64.deb "$out/$version/"
done
(cd "$out/$version" && sha256sum ./*.deb > SHA256SUMS)
