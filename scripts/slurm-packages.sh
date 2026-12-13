#!/usr/bin/env bash
# Stage native packages and perform a guarded, single-node Slurm upgrade.
set -euo pipefail
umask 077
export LC_ALL=C DEBIAN_FRONTEND=noninteractive
db_socket=(--no-defaults --protocol=socket --socket=/run/mysqld/mysqld.sock)
target=26.11.0
marker=/var/lib/lab-server/slurm-upgrade-in-progress
fresh_marker=/var/lib/lab-server/slurm-install-in-progress
build_marker=/var/lib/lab-server/slurm-build-prerequisites-in-progress
packages=(slurm-smd{,-client,-slurmd,-slurmctld,-slurmdbd,-slurmrestd})
current_version() {
    # scontrol 26.11 reads slurm.conf before handling -V, even before first setup.
    local pkg status version
    [[ -x /usr/bin/scontrol ]] || return 0
    for pkg in slurm-smd-client slurm-client; do
        read -r status version < <(dpkg-query -W -f='${db:Status-Status} ${Version}\n' "$pkg" 2>/dev/null || :) || :
        if [[ $status == installed || $status == unpacked || $status == half-configured ]]; then
            version=${version#*:}
            printf '%s\n' "${version%%[-+~]*}"
            return
        fi
    done
    die 'Unmanaged /usr/bin/scontrol: no recognized native package.'
}
die() { echo "$*" >&2; exit 1; }
complete_target() {
    [[ $(current_version) == "$target" ]] || return 1
    local package
    for package in "${packages[@]}"; do
        [[ $(dpkg-query -W -f='${db:Status-Status} ${Version}' "$package" 2>/dev/null) == "installed $target-"* ]] || return 1
    done
}
case ${1:-} in
    target) echo "$target"; exit ;;
    version) current_version; exit ;;
    ready) complete_target; exit ;;
    pending) if [[ -f $marker ]]; then cat "$marker"; fi; exit ;;
    forward-pending)
        if [[ -f $marker ]]; then
            pending=$(<"$marker")
            if [[ -f $pending/slurm-packages/forward-only ]]; then echo "$pending"; fi
        fi
        exit ;;
    plan)
        case ${2:-} in
            '') echo "$target" ;;
            22.05.*) printf '%s\n' 23.11.11 25.05.9 "$target" ;;
            23.11.*) printf '%s\n' 25.05.9 "$target" ;;
            25.05.*|25.11.*|26.05.*) echo "$target" ;;
            "$target") ;;
            *) die "Unsupported managed source version: $2 (22.05 requires a separate 23.11 bridge or an independent legacy cutover)" ;;
        esac
        exit ;;
esac
[[ $EUID == 0 && ( $# == 2 || ( $# == 3 && $1 == commit ) ) &&
    ( $1 == apply || $1 == stage || $1 == rollback || $1 == commit ) ]] ||
    die "Usage: $0 {stage|apply|rollback|commit} PRIVATE_BACKUP_DIR (optional SLURM_PACKAGE_DIR for prebuilt debs)"
mode=$1
backup=$(realpath -- "$2")
exec 7>/run/lab-slurm-packages.lock
flock -x 7
unset SLURM_CLUSTERS SLURM_JWT SQUEUE_CLUSTER SQUEUE_CLUSTERS SACCTMGR_CLUSTER
export SLURM_CONF=/etc/slurm/slurm.conf
scontrol() { /usr/bin/scontrol "$@"; }
sacctmgr() { /usr/bin/sacctmgr "$@"; }
squeue() { /usr/bin/squeue "$@"; }
trusted_dir() {
    local path=$1
    [[ -d $path ]] || die "Missing directory: $path"
    while [[ $path != / ]]; do
        [[ $(stat -c %u "$path") == 0 && -z $(find "$path" -maxdepth 0 -perm /022 -print) ]] ||
            die "Use root-owned paths not writable by other users: $path"
        path=${path%/*}
        path=${path:-/}
    done
}
trusted_dir "$backup"
[[ $(stat -c %a "$backup") == 700 ]] || die "Backup must be private: $backup"
stage=$backup/slurm-packages
old=$(current_version)
if [[ $mode == rollback || $mode == commit ]]; then
    old=$(<"$stage/source-version")
else
    if [[ -e $marker ]]; then
        pending=$(<"$marker")
        if complete_target && [[ -f $pending/slurm-packages/core-ready && ${LAB_SLURM_DEFER_OPEN:-0} == 1 ]]; then exit 0; fi
    fi
    for interrupted_marker in "$fresh_marker" "$build_marker"; do
        [[ -f $interrupted_marker ]] || continue
        interrupted=$(<"$interrupted_marker")
        if [[ $interrupted_marker == "$fresh_marker" && ( -e /etc/slurm/slurm.conf || -e /etc/slurm/slurmdbd.conf ) ]]; then
            die "Interrupted package installation has Slurm configuration. Inspect $interrupted before repairing."
        fi
        if [[ /usr/sbin/policy-rc.d -ef "$interrupted/slurm-packages/no-start-policy" ]]; then
            if [[ -n $(dpkg --audit) ]]; then
                die "Finish configuring the interrupted packages with dpkg --configure -a, then retry. Service autostart is still suppressed."
            fi
            rm -f /usr/sbin/policy-rc.d
        fi
        rm -f "$interrupted_marker"
    done
    [[ ! -e $marker ]] || die "Previous upgrade interrupted. Use $0 rollback $(<"$marker") before running setup again."
fi
hops=$("$0" plan "$old")
if [[ $old == "$target" ]] && ! complete_target; then
    [[ ! -e /etc/slurm/slurm.conf && ! -e /etc/slurm/slurmdbd.conf ]] ||
        die 'Installed target package set is incomplete and existing config requires manual package repair.'
    hops=$target
fi
[[ -n $hops ]] || exit 0
. /etc/os-release
[[ $ID == ubuntu && $VERSION_ID == 24.04 && $(dpkg --print-architecture) == amd64 ]] ||
    die "Use pinned native packages on Ubuntu 24.04 AMD64 only."
package_files() {
    local version=$1 package
    files=()
    for package in "${packages[@]}"; do
        local matches=("$stage/$version/${package}_"*_amd64.deb)
        [[ ${#matches[@]} == 1 && -f ${matches[0]} ]] || die "Missing/ambiguous package for $package $version"
        files+=("${matches[0]}")
    done
}
allowed_package='^(slurm|libslurm)([a-z0-9.+:-]+)?$'
plan_apt() {
    local logfile=$1 action name rest
    shift
    apt-get -s --allow-downgrades --no-install-recommends install "$@" > "$logfile"
    while read -r action name rest; do
        if [[ $action == Remv || ( $action == Inst && $rest == '['* ) ]]; then
            [[ $name =~ $allowed_package && $name != slurm-web* ]] ||
                die "Unexpected removal or upgrade: $action $name ($logfile)"
        fi
    done < "$logfile"
}
check_build_plan() {
    local logfile=$1 action name rest answer
    local -a upgrades=()
    while read -r action name rest; do
        if [[ $action == Remv ]]; then
            die "Build dependencies would remove $name ($logfile)"
        fi
        [[ $action == Inst && $rest == '['* ]] || continue
        case $name in
            slurm*|libslurm*|munge*|libmunge*|mariadb*|mysql-*|galera-*|percona-*)
                die "Review the required $name update separately before building Slurm ($logfile)" ;;
        esac
        upgrades+=("$name $rest")
    done < "$logfile"
    if (( ${#upgrades[@]} )); then
        echo "Slurm のビルドに必要な依存パッケージの更新（Slurm の復元対象外）: $logfile"
        printf '  %s\n' "${upgrades[@]}"
        read -r -p '上記の依存パッケージを更新してビルドを続けますか？ [y/N] ' answer &&
            [[ $answer == [yY] ]] || die 'ビルド前に中止しました。'
    fi
}
package_set() {
    dpkg-query -W -f='${db:Status-Status} ${binary:Package} ${Version}\n' |
        awk '$1=="installed" && $2 ~ /^(slurm|libslurm)/ && $2 !~ /^slurm-web/ {print $2 "|" $3}'
}
clear_stale_pid() {
    # Noble's slurmctld prerm cancels jobs if its default PID file exists,
    # even after clean shutdown. We already gated/drained the verified daemon.
    if [[ -e /run/slurmctld.pid ]]; then
        local pid
        [[ -f /run/slurmctld.pid && ! -L /run/slurmctld.pid ]] || die 'Unexpected controller PID file.'
        read -r pid < /run/slurmctld.pid
        [[ $pid =~ ^[1-9][0-9]*$ ]] || die 'Unexpected controller PID file.'
        if [[ -r /proc/$pid/comm && $(<"/proc/$pid/comm") == slurmctld* && -e /proc/$pid/exe ]]; then
            die "Controller PID $pid is still live after stop."
        fi
        mv -f /run/slurmctld.pid "$stage/stale-slurmctld.pid"
    fi
}
stop_slurm() {
    local unit
    for unit in slurmd slurmctld slurmdbd; do systemctl stop "$unit"; done
    clear_stale_pid
}
partition_state() {
    scontrol show partition -o | awk -v target="$1" '
        { part=state=""; for(i=1;i<=NF;i++) {
            if($i~/^PartitionName=/) part=substr($i,15)
            if($i~/^State=/) state=substr($i,7)
        } if(part==target) matched=state }
        END{ if(NR!=1 || matched=="") exit 1; print matched }'
}
start_slurm() {
    local unit
    for unit in slurmdbd slurmctld slurmd; do systemctl start "$unit"; done
}
policy_path=/usr/sbin/policy-rc.d
clear_policy() {
    if [[ $policy_path -ef "$stage/no-start-policy" ]]; then rm -f "$policy_path"; fi
}
publish_conf() {
    local tmp
    tmp=$(mktemp /etc/slurm/.lab-upgrade.XXXXXX)
    install -m0644 "$1" "$tmp"
    mv -fT "$tmp" /etc/slurm/slurm.conf
}
record_marker() {
    local marker_path=$1 tmp
    tmp=$(mktemp "${marker_path%/*}/.slurm-marker.XXXXXX")
    printf '%s\n' "$backup" > "$tmp"
    ln "$tmp" "$marker_path"
    rm -f "$tmp"
}
native_unit() {
    local unit=$1 spec fragment prop options expected path line files package checksum
    fragment=$(systemctl show -p FragmentPath --value "$unit.service")
    [[ -n $fragment && $(realpath -m "$fragment") == "/usr/lib/systemd/system/$unit.service" ]] ||
        die "Custom $unit unit fragment: $fragment"
    package=slurm-smd-$unit
    if [[ $(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null || :) != installed ]]; then package=$unit; fi
    checksum=$(dpkg-query --control-show "$package" md5sums |
        awk -v unit="$unit" '$2=="lib/systemd/system/" unit ".service" || $2=="usr/lib/systemd/system/" unit ".service" {print $1}')
    [[ -n $checksum && $(md5sum -- "$fragment" | awk '{print $1}') == "$checksum" ]] ||
        die "The vendor $unit.service differs from its installed package."
    for prop in DropInPaths Environment PassEnvironment UnsetEnvironment; do
        [[ -z $(systemctl show -p "$prop" --value "$unit.service") ]] ||
            die "Unsupported $prop override on $unit.service."
    done
    options="${unit^^}_OPTIONS"
    expected="--systemd"
    if [[ $unit == slurmdbd ]]; then expected="-D -s"; fi
    spec=$(systemctl show -p ExecStart --value "$unit.service")
    [[ $spec == *"path=/usr/sbin/$unit ;"* && $spec == *"argv[]=/usr/sbin/$unit $expected \$$options ;"* ]] ||
        die "Unexpected $unit ExecStart: $spec"
    files=$(systemctl show -p EnvironmentFiles --value "$unit.service")
    files=${files// (ignore_errors=yes)/}
    for path in $files; do
        [[ $path == "/etc/default/$unit" || $path == "/etc/sysconfig/$unit" ]] ||
            die "Unsupported environment file for $unit: $path"
    done
    # The target also loads /etc/sysconfig even when the old Ubuntu unit did not.
    for path in "/etc/default/$unit" "/etc/sysconfig/$unit"; do
        if [[ -e $path || -L $path ]]; then
            [[ -f $path && ! -L $path && $(stat -c %u "$path") == 0 && -z $(find "$path" -perm /022 -print) ]] ||
                die "Unsafe $unit environment file: $path"
            while IFS= read -r line || [[ -n $line ]]; do
                line=${line#"${line%%[![:space:]]*}"}
                case $line in ""|\#*|"$options="|"$options=\"\""|"$options=''") ;; *) die "Review custom settings in $path before upgrading." ;; esac
            done < "$path"
        fi
    done
}
native_running() {
    local unit=$1 version=$2 pid actual
    native_unit "$unit"
    pid=$(systemctl show -p MainPID --value "$unit.service")
    actual=$(/usr/sbin/"$unit" -V)
    [[ $pid =~ ^[1-9][0-9]*$ && /proc/$pid/exe -ef /usr/sbin/$unit &&
        ( $actual == "slurm $version" || $actual == "slurm-wlm $version" ) ]] ||
        die "$unit is not running the expected native Slurm $version."
}
unmanaged_rest_check() {
    local fragment
    fragment=$(systemctl show -p FragmentPath --value slurmrestd.service || :)
    if systemctl is-active --quiet slurmrestd || systemctl is-enabled --quiet slurmrestd 2>/dev/null ||
        [[ -n $(systemctl show -p DropInPaths --value slurmrestd.service || :) ||
            ( -n $fragment && $(realpath -m "$fragment") != /usr/lib/systemd/system/slurmrestd.service ) ]]; then
        die 'Review the unmanaged slurmrestd.service first. Stop and disable it or migrate the custom configuration separately.'
    fi
}
if [[ $mode == commit ]]; then
    [[ -f $marker && $(<"$marker") == "$backup" && -f $stage/core-ready ]] && complete_target ||
        die 'Cannot reopen the cluster before the upgrade is verified.'
    mapfile -t settings < "$stage/rollback-settings"
    [[ ${#settings[@]} == 5 ]] || die 'Invalid partition backup.'
    part=${settings[3]} part_state=${settings[4]}
    config=/etc/slurm/slurm.conf
    [[ $(grep -Fc "PartitionName=$part " "$config") == 1 ]] || die 'Cannot find the retained partition.'
    native_running slurmdbd "$target"
    native_running slurmctld "$target"
    native_running slurmd "$target"
    live_part=$(partition_state "$part")
    if [[ -f $stage/forward-only && -f $stage/accounting-complete && $live_part == "$part_state" ]]; then
        publish_conf "$stage/reopened.conf"
        mv "$marker" "$stage/committed"
        exit
    fi
    [[ $live_part == INACTIVE ]] || die 'The retained partition is not gated.'
    jobs=$(squeue --local --all --noheader -o %i)
    [[ -z $jobs ]] || die 'The retained queue is not empty.'
    accounting=${3:-}
    if [[ -n $accounting ]]; then
        trusted_dir "${accounting%/*}"
        [[ -f $accounting && ! -L $accounting && $(stat -c %u:%a "$accounting") == 0:600 ]] ||
            die 'Unexpected pending accounting command file permissions.'
        install -m0600 "$accounting" "$stage/commit-accounting"
    fi
    sed -E "/^PartitionName=$part /{s/(^|[[:space:]])State=[^[:space:]]+/ /; s/$/ State=$part_state/;}" "$config" > "$stage/reopened.conf"
    # After this point a failure can only be handled by finishing the reopening.
    touch "$stage/forward-only"
    if [[ ! -f $stage/accounting-complete && -f $stage/commit-accounting ]]; then
        sacctmgr -i < "$stage/commit-accounting"
    fi
    touch "$stage/accounting-complete"
    publish_conf "$stage/reopened.conf"
    scontrol update "PartitionName=$part" "State=$part_state" ||
        die "Upgrade committed; restore partition $part to $part_state after checking the controller."
    mv "$marker" "$stage/committed"
    exit
fi
if [[ $mode == rollback ]]; then
    [[ -f $marker && $(<"$marker") == "$backup" ]] ||
        die 'Rollback requires the matching interrupted upgrade.'
    [[ ! -f $stage/forward-only ]] || die 'Accounting or reopening has started. Re-run setup to finish forward.'
    mapfile -t settings < "$stage/rollback-settings"
    [[ ${#settings[@]} == 5 ]] || die 'Invalid rollback settings.'
    state=${settings[1]} spool=${settings[2]} part=${settings[3]} part_state=${settings[4]}
    if [[ ! -f $stage/package-mutation || -f $stage/rollback-restored ]]; then
        [[ $(current_version) == "$old" && -s $stage/original.conf ]] ||
            die 'Cannot verify the original package and boot configuration.'
        clear_policy
        publish_conf "$stage/original.conf"
        start_slurm
        scontrol update "PartitionName=$part" "State=$part_state"
        rm -f "$marker"
        exit
    fi
    [[ -f $stage/backup.sha256 ]] || die 'The accounting and state backup is incomplete.'
    (cd "$stage" && sha256sum --check --strict backup.sha256)
    rollback_debs=("$stage/rollback-debs/"*.deb)
    [[ -f ${rollback_debs[0]} ]] || die 'Exact rollback packages are missing.'
    # Only the verified old archives are eligible; do not re-fetch identical
    # package versions from a mirror or select a newer dependency off the net.
    rollback_source="$stage/rollback.list"
    printf 'deb [trusted=yes] file:%s ./\n' "$stage/rollback-debs" > "$rollback_source"
    install -d -m0700 "$stage/rollback-lists" "$stage/rollback-cache"
    offline=(-o "Dir::Etc::sourcelist=$rollback_source" -o Dir::Etc::sourceparts=-
             -o "Dir::State::lists=$stage/rollback-lists" -o "Dir::Cache::archives=$stage/rollback-cache"
             -o Dir::Cache::pkgcache= -o Dir::Cache::srcpkgcache=
             -o Acquire::Languages=none -o APT::Sandbox::User=root)
    restored_packages=()
    for deb in "${rollback_debs[@]}"; do
        package=$(dpkg-deb -f "$deb" Package)
        version=$(dpkg-deb -f "$deb" Version)
        restored_packages+=("$package=$version")
        dpkg-deb -f "$deb"
        printf 'Filename: ./%s\nSize: %s\nSHA256: %s\n\n' "${deb##*/}" "$(stat -c %s "$deb")" "$(sha256sum "$deb" | awk '{print $1}')"
    done > "$stage/rollback-debs/Packages"
    apt-get "${offline[@]}" update
    plan_apt "$stage/apt-rollback-plan" "${offline[@]}" "${restored_packages[@]}"
    read -r -p "Restore Slurm $old and replace its accounting and state with $stage backups? [y/N] " answer
    [[ $answer == [yY] ]] || die 'Rollback cancelled.'
    if systemctl is-active --quiet slurmctld; then
        [[ $(partition_state "$part") == INACTIVE ]] ||
            die 'Refusing rollback after the live partition was reopened.'
        jobs=$(squeue --local --all --noheader -o %i)
        [[ -z $jobs ]] || die 'Refusing to discard jobs.'
    fi
    for unit in lab-slurm-web-gateway lab-slurm-web-agent lab-slurmrestd; do
        if systemctl is-active --quiet "$unit"; then systemctl stop "$unit"; fi
    done
    stop_slurm
    if [[ ! /usr/sbin/policy-rc.d -ef "$stage/no-start-policy" ]]; then
        ln -s "$stage/no-start-policy" /usr/sbin/policy-rc.d
    fi
    trap 'if [[ /usr/sbin/policy-rc.d -ef "$stage/no-start-policy" ]]; then rm -f /usr/sbin/policy-rc.d; fi' EXIT
    apt-get "${offline[@]}" -y --allow-downgrades --no-install-recommends \
        -o Dpkg::Options::=--force-confold install "${restored_packages[@]}"
    [[ $(current_version) == "$old" ]] || die "Rollback version does not match $old."
    failed=$(mktemp -d "$stage/failed.XXXXXX")
    for path in /etc/slurm "$state" "$spool"; do
        if [[ -e $path ]]; then
            mkdir -p "$failed${path%/*}"
            mv -- "$path" "$failed$path"
        fi
    done
    tar -C / --acls --xattrs --exclude=etc/slurm/slurm.conf -xpf "$stage/config.tar"
    publish_conf "$stage/inactive.conf"
    tar -C / --acls --xattrs -xpf "$stage/state.tar"
    mariadb "${db_socket[@]}" < "$stage/accounting.sql"
    systemctl daemon-reload
    systemctl start slurmdbd
    for ((attempt=1; attempt<=120; attempt++)); do
        if sacctmgr -nP show cluster format=Cluster; then break; fi
        (( attempt < 120 )) || die 'Restored SlurmDBD did not start.'
        sleep 2
    done
    systemctl start slurmctld slurmd
    for unit in slurmdbd slurmctld slurmd; do native_running "$unit" "$old"; done
    while IFS='|' read -r unit enabled; do
        case $enabled in
            enabled) systemctl enable "$unit" ;;
            disabled) systemctl disable "$unit" ;;
        esac
    done < "$stage/original-unit-state"
    touch "$stage/rollback-restored"
    publish_conf "$stage/original.conf"
    scontrol update "PartitionName=$part" "State=$part_state"
    mv "$marker" "$stage/rolled-back"
    echo 'Core rollback completed. Restore the matching Web release before starting its units.'
    exit
fi
if [[ $mode == stage ]]; then
    [[ -z $(dpkg --audit) ]] || die 'Repair pending dpkg package state before staging.'
    unmanaged_rest_check
    if [[ -f /etc/slurm/slurm.conf || -f /etc/slurm/slurmdbd.conf ]]; then
        for unit in slurmd slurmctld slurmdbd; do native_running "$unit" "$old"; done
    fi
    source_dir=$(realpath -m -- "${SLURM_PACKAGE_DIR:-/var/lib/lab-server/slurm-debs}")
    if [[ -z ${SLURM_PACKAGE_DIR:-} ]]; then install -d -m0755 "$source_dir"; fi
    trusted_dir "$source_dir"
    [[ ! -e $stage ]] || die "Choose a new backup directory."
    mkdir "$stage"
    printf '%s\n' "$old" > "$stage/source-version"
    package_set > "$stage/source-packages"
    apt-get update
    missing=()
    for hop in $hops; do
        for package in "${packages[@]}"; do
            matches=("$source_dir/$hop/${package}_"*_amd64.deb)
            if [[ ${#matches[@]} != 1 || ! -f ${matches[0]} ]]; then missing+=("$hop"); break; fi
        done
    done
    if (( ${#missing[@]} )); then
        [[ -z ${SLURM_PACKAGE_DIR:-} ]] || die "Prebuilt package directory is missing releases: ${missing[*]}"
        # SchedMD accepts either client SDK. On Noble they conflict, even when
        # the accounting server itself is MariaDB.
        db_dev=libmariadb-dev
        if [[ $(dpkg-query -W -f='${db:Status-Status}' libmysqlclient-dev:amd64 2>/dev/null) == installed ]]; then
            db_dev=libmysqlclient-dev
        fi
        build_deps=(ca-certificates curl bzip2 build-essential dpkg-dev fakeroot bash-completion debhelper dh-exec
            hdf5-helpers libcurl4-openssl-dev libdbus-1-dev libfreeipmi-dev libgtk2.0-dev libhdf5-dev
            libhttp-parser-dev libhwloc-dev libipmimonitoring-dev libjson-c-dev libjwt-dev liblua5.3-dev
            liblz4-dev "$db_dev" libmunge-dev libncurses-dev libpam0g-dev libperl-dev libpmix-dev
            librdkafka-dev librrd-dev libsystemd-dev libyaml-dev man2html-base po-debconf python3)
        build_install=(--no-upgrade --no-install-recommends install "${build_deps[@]}")
        apt-get -s "${build_install[@]}" > "$stage/build-deps-plan"
        check_build_plan "$stage/build-deps-plan"
        printf '#!/bin/sh\nexit 101\n' > "$stage/no-start-policy"
        chmod 0755 "$stage/no-start-policy"
        # Retain a site policy if one already exists rather than replacing it.
        if [[ ! -e $policy_path && ! -L $policy_path ]]; then
            record_marker "$build_marker"
            ln -s "$stage/no-start-policy" "$policy_path"
        fi
        trap clear_policy EXIT
        NEEDRESTART_MODE=l apt-get -y --no-remove "${build_install[@]}"
        clear_policy
        rm -f "$build_marker"
        getent passwd lab-slurm-build >/dev/null ||
            useradd --system --user-group --no-create-home --shell /usr/sbin/nologin lab-slurm-build
        IFS=: read -r build_name _ build_uid build_gid _ _ build_shell < <(getent passwd lab-slurm-build)
        [[ $build_name == lab-slurm-build && $build_uid =~ ^[0-9]+$ && $build_uid -ge 100 && $build_uid -lt 1000 &&
            $build_gid != 0 && $build_shell == /usr/sbin/nologin &&
            $(id -Gn lab-slurm-build) == lab-slurm-build &&
            $(passwd -S lab-slurm-build | awk '{print $2}') == L ]] ||
            die 'The reserved build identity must be a locked, unprivileged lab-slurm-build system account.'
        build=$(mktemp -d /var/tmp/lab-slurm-build.XXXXXX)
        trap 'rm -rf -- "$build"' EXIT
        chmod 0755 "$build"
        install -m0755 "$(dirname "$0")/build-slurm-packages.sh" "$build/build"
        install -d -o lab-slurm-build -m0700 "$build/out" "$build/tmp"
        echo "Building pinned Slurm packages ${missing[*]}; log: $stage/build.log"
        runuser -u lab-slurm-build -- env TMPDIR="$build/tmp" "$build/build" "$build/out" "${missing[@]}" > "$stage/build.log" 2>&1 ||
            die "Pinned Slurm package build failed. See $stage/build.log."
        for hop in "${missing[@]}"; do
            bundle=$(mktemp -d "$source_dir/.bundle-$hop.XXXXXX")
            install -m0644 "$build/out/$hop/"*.deb "$bundle/"
            if [[ -e $source_dir/$hop || -L $source_dir/$hop ]]; then
                mv -T "$source_dir/$hop" "$bundle-incomplete"
            fi
            chmod 0755 "$bundle"
            mv -T "$bundle" "$source_dir/$hop"
        done
    fi
    for hop in $hops; do
        [[ ! -L $source_dir/$hop ]] || die "Invalid package directory: $source_dir/$hop"
        trusted_dir "$source_dir/$hop"
        mkdir "$stage/$hop"
        for package in "${packages[@]}"; do
            files=("$source_dir/$hop/${package}_"*_amd64.deb)
            [[ ${#files[@]} == 1 && -f ${files[0]} && ! -L ${files[0]} &&
                $(stat -c %u "${files[0]}") == 0 && -z $(find "${files[0]}" -perm /022 -print) ]] ||
                die "Supply one root-controlled $package deb for $hop in $source_dir/$hop"
            [[ $(dpkg-deb -f "${files[0]}" Package) == "$package" &&
               $(dpkg-deb -f "${files[0]}" Architecture) == amd64 &&
               $(dpkg-deb -f "${files[0]}" Version) =~ ^${hop//./\.}(-[a-zA-Z0-9.+~]+)?$ ]] ||
                die "Unexpected package metadata: ${files[0]}"
            install -m0600 "${files[0]}" "$stage/$hop/"
        done
        package_files "$hop"
        plan_apt "$stage/$hop/apt-plan" "${files[@]}"
        mkdir -p "$stage/$hop/apt-cache/partial"
        apt-get --download-only -y --no-install-recommends -o Dir::Cache::archives="$stage/$hop/apt-cache" install "${files[@]}"
    done
    if [[ -s $stage/source-packages ]]; then
        mkdir "$stage/rollback-debs"
        while IFS='|' read -r package version; do
            # apt validates versioned archives against signed distribution metadata.
            if [[ -d $source_dir/$old && ! -L $source_dir/$old ]]; then
                trusted_dir "$source_dir/$old"
                local_debs=("$source_dir/$old/${package%%:*}_"*.deb)
                if [[ ${#local_debs[@]} == 1 && -f ${local_debs[0]} && ! -L ${local_debs[0]} &&
                    $(stat -c %u "${local_debs[0]}") == 0 && -z $(find "${local_debs[0]}" -perm /022 -print) &&
                    $(dpkg-deb -f "${local_debs[0]}" Package) == "${package%%:*}" &&
                    $(dpkg-deb -f "${local_debs[0]}" Version) == "$version" &&
                    $(dpkg-deb -f "${local_debs[0]}" Architecture) =~ ^(all|amd64)$ ]]; then
                    install -m0600 "${local_debs[0]}" "$stage/rollback-debs/"
                    continue
                fi
            fi
            (cd "$stage/rollback-debs" && apt-get download "$package=$version") ||
                die "Cannot archive exact rollback package $package=$version. Supply its exact trusted local deb or signed apt source."
        done < "$stage/source-packages"
    fi
    printf '%s\n' "$hops" > "$stage/ready"
    exit
fi
[[ -f $stage/ready && $(<"$stage/source-version") == "$old" && $(<"$stage/ready") == "$hops" ]] ||
    die 'Stage the pinned packages before applying them.'
package_set | cmp -s - "$stage/source-packages" || die 'Installed Slurm package set changed after staging.'
[[ -z $(dpkg --audit) ]] || die 'Repair pending dpkg package state before applying.'
if [[ -z $old && ( -e /etc/slurm/slurm.conf || -e /etc/slurm/slurmdbd.conf ) ]]; then
    die "Existing Slurm configuration with no recognized package requires manual review."
fi
upgrade=0
if [[ -f /etc/slurm/slurm.conf || -f /etc/slurm/slurmdbd.conf ]]; then upgrade=1; fi
if (( ! upgrade )); then
    for proc in /proc/[0-9]*/comm; do
        if { read -r daemon < "$proc"; } 2>/dev/null; then
            case $daemon in
                slurmctld|slurmctld-wlm|slurmdbd|slurmd|slurmd-wlm)
                    [[ ! -e ${proc%/*}/exe ]] || die "Running $daemon without a recognized managed configuration."
                    ;;
            esac
        fi
    done
    clear_stale_pid
fi
units=(slurmd slurmctld slurmdbd)
unmanaged_rest_check
[[ ! -e /usr/sbin/policy-rc.d && ! -L /usr/sbin/policy-rc.d ]] ||
    die 'Existing /usr/sbin/policy-rc.d must be reviewed before package replacement.'
cat_config() {
    awk -F= -v key="$2" 'tolower($1) ~ ("^[[:space:]]*" tolower(key) "[[:space:]]*$") {
        sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]*(#.*)?$/, ""); print
    }' "$1"
}
gated=0
archived=0
policy=0
finish() {
    local rc=$?
    trap - EXIT HUP INT TERM
    if (( policy )) && [[ /usr/sbin/policy-rc.d -ef "$stage/no-start-policy" ]]; then rm -f /usr/sbin/policy-rc.d; fi
    if (( rc != 0 && gated )); then
        if (( archived )); then
            echo "Upgrade halted with submissions disabled. Stop all new Slurm services and restore the exact debs, accounting database and state from $stage before reopening the cluster." >&2
        else
            publish_conf "$stage/original.conf" || exit "$rc"
            start_slurm || :
            if scontrol update "PartitionName=$part" "State=$part_state"; then
                rm -f "$marker"
                if [[ -f $stage/managed-rest-active ]]; then systemctl start lab-slurmrestd; fi
            fi
        fi
    fi
    exit "$rc"
}
trap finish EXIT
trap 'exit 1' HUP INT TERM
if (( upgrade )); then
    config=/etc/slurm/slurm.conf dbconf=/etc/slurm/slurmdbd.conf
    [[ -f $config && -f $dbconf && ! -L $config && ! -L $dbconf ]] || die 'Expected regular local Slurm config files.'
    ! grep -Eiq '^[[:space:]]*Include[[:space:]=]' "$config" "$dbconf" || die 'Includes need a manual upgrade review.'
    systemctl is-active --quiet mariadb && systemctl is-active --quiet slurmdbd && systemctl is-active --quiet slurmctld ||
        die 'The local cluster, MariaDB and slurmdbd must be running to verify the migration.'
    for unit in "${units[@]}"; do native_running "$unit" "$old"; done
    [[ $(cat_config "$dbconf" StorageHost) == localhost && $(cat_config "$config" AccountingStorageHost) == localhost ]] ||
        die 'Only the local socket accounting database is supported.'
    db_port=$(cat_config "$dbconf" StoragePort)
    [[ ( -z $db_port || $db_port == 3306 ) && -z $(cat_config "$dbconf" StorageBackupHost) ]] ||
        die 'Review the nondefault accounting database port or backup host manually.'
    db=$(cat_config "$dbconf" StorageLoc); db=${db:-slurm_acct_db}
    [[ $db =~ ^[a-zA-Z0-9_]+$ ]] || die 'Invalid accounting database name.'
    cluster=$(cat_config "$config" ClusterName)
    [[ -n $cluster && $(sacctmgr -nP show cluster format=Cluster) == "$cluster" ]] || die 'Expected one local accounting cluster.'
    effective=$(scontrol show config)
    effective_db=$(sacctmgr show config)
    [[ $(awk '$1=="SLURM_CONF"{print $3}' <<< "$effective") == "$config" &&
       $(awk '$1=="ClusterName"{print $3}' <<< "$effective") == "$cluster" &&
       $(awk '$1=="AccountingStorageHost"{print $3}' <<< "$effective") == localhost &&
       $(awk '$1=="StorageHost"{print $3}' <<< "$effective_db") == localhost ]] ||
        die 'Running controller or accounting configuration does not match the snapshot source.'
    effective_db_name=$(awk '$1=="StorageLoc"{print $3}' <<< "$effective_db")
    [[ $effective_db_name == "$db" || ( -z $effective_db_name && $old == 26.05.* ) ]] ||
        die 'Running accounting database name does not match the configuration.'
    db_user=$(cat_config "$dbconf" StorageUser)
    [[ $db_user =~ ^[a-zA-Z0-9_]+$ ]] || die 'Invalid local accounting database user.'
    db_live=$(mariadb "${db_socket[@]}" -NBe "SELECT COUNT(*) FROM information_schema.PROCESSLIST WHERE DB='$db' AND USER='$db_user' AND HOST='localhost'")
    [[ $db_live =~ ^[1-9][0-9]*$ ]] || die 'No live SlurmDBD connection to the expected local accounting socket and schema.'
    for key in StateSaveLocation SlurmdSpoolDir; do
        dir=$(cat_config "$config" "$key")
        [[ $dir =~ ^/var/(lib|spool)/slurm/[a-zA-Z0-9_/-]+$ && -d $dir && $(realpath -- "$dir") == "$dir" ]] ||
            die "Review the local $key before upgrading."
        [[ $(awk -v key="$key" '$1==key{print $3}' <<< "$effective") == "$dir" ]] ||
            die "Running Slurm $key differs from the snapshot source."
        case $key in StateSaveLocation) state=$dir ;; SlurmdSpoolDir) spool=$dir ;; esac
    done
    [[ $state != "$spool" && $state != "$spool/"* && $spool != "$state/"* ]] || die 'Expected distinct state/spool directories.'
    [[ $(scontrol show nodes -o | awk '{print $1}') == "NodeName=$(hostname -s)" ]] || die 'Expected the local single node.'
    parts=$(scontrol show partition -o)
    read -r part part_state < <(awk '{for(i=1;i<=NF;i++) {
        if($i~/^PartitionName=/) p=substr($i,15); if($i~/^State=/) s=substr($i,7)
    } print p,s}' <<< "$parts")
    [[ $parts != *$'\n'* && $part =~ ^[a-zA-Z0-9_.-]+$ && $part_state =~ ^(UP|DOWN|INACTIVE|DRAIN)$ &&
       $(awk 'tolower($1) ~ /^partitionname=/ {print $1}' "$config") == "PartitionName=$part" ]] ||
        die 'Expected one explicitly configured partition.'
    db_alive=$(mariadb "${db_socket[@]}" -NBe "SELECT SCHEMA_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='$db'")
    [[ $db_alive == "$db" ]] || die 'Cannot verify local accounting database.'
    jobs=$(squeue --local --all --noheader -o %i)
    [[ -z $jobs ]] || die 'Wait for the queue to empty before upgrading.'
    echo "Upgrade $old through $(tr '\n' ' ' <<< "$hops") with submissions closed. Backup: $stage"
    sha256sum "$config" "$dbconf" > "$stage/reviewed-config.sha256"
    read -r -p 'Apply the guarded package and accounting upgrade? [y/N] ' answer
    [[ $answer == [yY] ]] || die 'Upgrade cancelled.'
    sha256sum --check --status "$stage/reviewed-config.sha256" ||
        die 'Slurm configuration changed during confirmation. Review again.'
    [[ $(partition_state "$part") == "$part_state" ]] || die 'The live partition changed during confirmation.'
    for unit in "${units[@]}"; do native_running "$unit" "$old"; done
    printf '%s\n' "$db" "$state" "$spool" "$part" "$part_state" > "$stage/rollback-settings"
    config_paths=(etc/slurm)
    for unit in "${units[@]}"; do
        for path in "etc/default/$unit" "etc/sysconfig/$unit"; do
            if [[ -f /$path ]]; then config_paths+=("$path"); fi
        done
    done
    tar -C / --acls --xattrs -cpf "$stage/config.tar" "${config_paths[@]}"
    cp -p "$config" "$stage/original.conf"
    [[ -d /var/lib/lab-server ]] || install -d -m0755 /var/lib/lab-server
    trusted_dir /var/lib/lab-server
    record_marker "$marker"
    gated=1
    sed -E "/^PartitionName=$part /{s/(^|[[:space:]])State=[^[:space:]]+/ /; s/$/ State=INACTIVE/;}" "$config" > "$stage/inactive.conf"
    publish_conf "$stage/inactive.conf"
    scontrol update "PartitionName=$part" State=INACTIVE
    jobs=$(squeue --local --all --noheader -o %i)
    [[ -z $jobs ]] || die 'Queue is not empty.'
    if systemctl is-active --quiet lab-slurmrestd; then
        touch "$stage/managed-rest-active"
        systemctl stop lab-slurmrestd
    fi
    stop_slurm
    mariadb-dump "${db_socket[@]}" --databases "$db" --add-drop-database --single-transaction --routines --events --triggers > "$stage/accounting.sql"
    [[ -s $stage/accounting.sql ]] && grep -q '^-- Dump completed' "$stage/accounting.sql" ||
        die 'Accounting backup is incomplete.'
    tar -C / --acls --xattrs -cpf "$stage/state.tar" "${state#/}" "${spool#/}"
    tar -tf "$stage/state.tar" > "$stage/state-files"
    for unit in "${units[@]}" slurmrestd; do
        printf '%s|%s\n' "$unit" "$(systemctl is-enabled "$unit" 2>/dev/null || :)"
    done > "$stage/original-unit-state"
    (cd "$stage" && sha256sum accounting.sql config.tar state.tar rollback-settings original-unit-state rollback-debs/*.deb > backup.sha256)
    # The live SlurmDBD and the queue are now frozen at the same backup boundary.
    archived=1
fi
# Package postinst must not bring up the controller before the database conversion.
if (( ! upgrade )); then
    [[ -d /var/lib/lab-server ]] || install -d -m0755 /var/lib/lab-server
    trusted_dir /var/lib/lab-server
    record_marker "$fresh_marker"
fi
printf '#!/bin/sh\nexit 101\n' > "$stage/no-start-policy"
chmod 0755 "$stage/no-start-policy"
ln -s "$stage/no-start-policy" /usr/sbin/policy-rc.d
policy=1
for hop in $hops; do
    package_files "$hop"
    plan_apt "$stage/$hop/apt-apply-plan" "${files[@]}"
    if (( upgrade )); then touch "$stage/package-mutation"; fi
    apt-get -y --no-install-recommends -o Dir::Cache::archives="$stage/$hop/apt-cache" -o Dpkg::Options::=--force-confold install "${files[@]}"
    systemctl daemon-reload
    systemctl disable slurmrestd.service
    [[ $(current_version) == "$hop" ]] || die "Installed Slurm does not report $hop."
    for unit in "${units[@]}"; do native_unit "$unit"; done
    if (( upgrade )); then
        systemctl start slurmdbd
        for ((attempt=1; attempt<=120; attempt++)); do
            if [[ $(sacctmgr -nP show cluster format=Cluster 2>/dev/null || :) == "$cluster" ]]; then break; fi
            (( attempt < 120 )) || die "SlurmDBD $hop did not finish starting."
            sleep 2
        done
        systemctl start slurmctld slurmd
        for ((attempt=1; attempt<=30; attempt++)); do
            if scontrol ping | grep -q ' is UP' && [[ $(partition_state "$part") == INACTIVE ]]; then break; fi
            (( attempt < 30 )) || die "Controller $hop is not ready with submissions closed."
            sleep 2
        done
        for unit in "${units[@]}"; do native_running "$unit" "$hop"; done
        jobs=$(squeue --local --all --noheader -o %i)
        [[ -z $jobs ]] || die "Unexpected jobs after starting $hop."
        if [[ $hop != "$target" ]]; then stop_slurm; fi
    fi
done
complete_target || die 'The installed native target package set is incomplete.'
if (( ! upgrade )); then rm -f "$fresh_marker"; fi
if (( upgrade )); then
    touch "$stage/core-ready"
    echo 'Slurm core is ready. Submissions remain closed until full setup verification and commit.'
fi
