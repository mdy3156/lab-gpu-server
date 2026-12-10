#!/usr/bin/env bash
# Build pinned SchedMD native packages on a disposable Ubuntu 24.04 AMD64 builder.
set -euo pipefail
[[ $# -ge 1 && -d $1 ]] || { echo "Usage: $0 OUTPUT_DIR [23.11.11] [25.05.9] [26.11.0] (non-root Noble AMD64)" >&2; exit 2; }
. /etc/os-release
[[ $ID == ubuntu && $VERSION_ID == 24.04 && $(dpkg --print-architecture) == amd64 && $EUID != 0 ]] ||
    { echo 'Use an unprivileged Ubuntu 24.04 AMD64 builder.' >&2; exit 2; }
out=$(realpath -- "$1")
shift
if (( $# == 0 )); then set -- 25.05.9 26.11.0; fi
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
for version; do
    case $version in
        23.11.11) digest=4a1713dceb5bfad74d3f43c9bfedf23603933f0d7148cdad7feedea57da4e45d ;;
        25.05.9) digest=7be633820df896df819ac2e9f2ebd0824de509515e5fb78ba1c19da2453b39ed ;;
        26.11.0) digest=24673268f18ef653a2869d491bbb25c7d883c7ea796933706e745aa883aab033 ;;
        *) echo "Unpinned Slurm release $version" >&2; exit 1 ;;
    esac
    mkdir "$work/$version"
    cd "$work/$version"
    archive=slurm-$version.tar.bz2
    curl --fail --silent --show-error --location "https://download.schedmd.com/slurm/$archive" -o "$archive"
    printf '%s  %s\n' "$digest" "$archive" | sha256sum --check
    tar -xjf "$archive"
    cd "slurm-$version"
    # dpkg-checkbuilddeps reports missing packages without modifying the builder.
    dpkg-checkbuilddeps
    DEB_BUILD_OPTIONS="parallel=${LAB_SLURM_BUILD_JOBS:-4} noautodbgsym" dpkg-buildpackage -b -us -uc
    mkdir "$out/$version"
    for package in slurm-smd{,-client,-slurmd,-slurmctld,-slurmdbd,-slurmrestd}; do
        install -m 0644 ../"${package}_"*_amd64.deb "$out/$version/"
    done
    (cd "$out/$version" && sha256sum ./*.deb > SHA256SUMS)
done
