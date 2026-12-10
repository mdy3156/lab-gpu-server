#!/usr/bin/env bash
# Deploy the four reviewed files during a maintenance window.
set -euo pipefail

usage() { echo "Usage: $0 {diff CANDIDATE|apply CANDIDATE [REVIEWED_SNAPSHOT]|rollback BACKUP}" >&2; exit 2; }
[[ ( $# == 2 || ( $# == 3 && $1 == apply ) ) && -d $2 ]] || usage
action=$1
source_dir=$(realpath -- "$2")
live=/etc/slurm
backups=/var/backups/lab-slurm
files=(slurm.conf gres.conf cgroup.conf slurmdbd.conf)
fail() { echo "$*" >&2; exit 1; }

case "$action" in
    diff|apply)
        for file in "${files[@]}"; do
            [[ -s "$source_dir/$file" && ! -L "$source_dir/$file" ]] || fail "Invalid candidate: $file"
        done ;;
    rollback)
        [[ "$(dirname "$source_dir")" == "$backups" && -f "$source_dir/.complete" ]] ||
            fail "Expected a complete deployment backup under $backups" ;;
    *) usage ;;
esac

if [[ "$action" == diff ]]; then
    for file in "${files[@]}"; do
        old="$live/$file"
        [[ -e "$old" ]] || old=/dev/null
        if [[ "$file" == slurmdbd.conf ]]; then
            diff -q "$old" "$source_dir/$file" || [[ $? == 1 ]]
        else
            diff -u "$old" "$source_dir/$file" || [[ $? == 1 ]]
        fi
    done
    exit
fi

(( EUID == 0 )) || fail "Run $action as root"
[[ "$source_dir" != "$live" ]] || fail "Candidate must be separate from $live"
# Privileged deployment reads only administrator-controlled candidate paths.
path="$source_dir"
while [[ "$path" != / ]]; do
    [[ "$(stat -c %u "$path")" == 0 && -z "$(find "$path" -maxdepth 0 -perm /022 -print)" ]] ||
        fail "Use a root-owned path without group/other write permission: $path"
    path=$(dirname "$path")
done
for file in "${files[@]}"; do
    [[ ! -L "$source_dir/$file" ]] || fail "Refusing symlink in source: $file"
    if [[ -e "$source_dir/$file" ]]; then
        [[ -f "$source_dir/$file" ]] || fail "Invalid source: $file"
        if [[ "$action" == apply ]]; then
            [[ "$(stat -c %u "$source_dir/$file")" == 0 &&
               -z "$(find "$source_dir/$file" -maxdepth 0 -perm /022 -print)" ]] ||
               fail "Candidate must be writable only by root: $file"
        fi
    fi
    [[ ! -L "$live/$file" && ( ! -e "$live/$file" || -f "$live/$file" ) ]] ||
        fail "Review non-regular site configuration manually: $live/$file"
done

install -d -m 0700 "$backups"
exec 9>"$backups/.lock"
flock -x 9
# A setup run may have waited for approval since it backed up and displayed the
# site configuration. Compare again under the deployment lock before writing.
if [[ $# == 3 ]]; then
    for file in "${files[@]}"; do
        reviewed=$3/$file
        current=$live/$file
        if [[ ! -e $reviewed && ! -L $reviewed && ! -e $current && ! -L $current ]]; then continue; fi
        [[ -f $reviewed && -f $current && ! -L $reviewed && ! -L $current ]] &&
            cmp -s "$reviewed" "$current" &&
            [[ $(stat -c '%u:%g:%a' "$reviewed") == "$(stat -c '%u:%g:%a' "$current")" ]] ||
            fail "Configuration changed after review: $current. Review the new diff before retrying."
    done
fi
[[ -d "$live" ]] || install -d -m 0755 "$live"
work=$(mktemp -d "$live/.deploy.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
for file in "${files[@]}"; do
    if [[ "$action" == rollback ]]; then
        if [[ -f "$source_dir/$file" ]]; then cp -a "$source_dir/$file" "$work/$file"; fi
    elif [[ "$file" == slurmdbd.conf ]]; then
        install -o slurm -g slurm -m 0600 "$source_dir/$file" "$work/$file"
    else
        install -o root -g root -m 0644 "$source_dir/$file" "$work/$file"
    fi
done

changed=()
for file in "${files[@]}"; do
    if [[ -f "$work/$file" && -f "$live/$file" ]]; then
        if cmp -s "$work/$file" "$live/$file" &&
           [[ "$(stat -c '%u %g %a' "$work/$file")" == "$(stat -c '%u %g %a' "$live/$file")" ]]; then
            continue
        fi
    elif [[ ! -e "$work/$file" && ! -e "$live/$file" ]]; then
        continue
    fi
    changed+=("$file")
done
if (( ${#changed[@]} == 0 )); then echo "Slurm configuration is current."; exit 0; fi

backup=$(mktemp -d "$backups/$(date +%Y%m%d-%H%M%S).XXXXXX")
for file in "${files[@]}"; do
    if [[ -f "$live/$file" ]]; then cp -a "$live/$file" "$backup/$file"; fi
done
touch "$backup/.complete"
echo "Configuration backup: $backup"
# Keep the original inodes on this filesystem until the whole batch is installed.
for file in "${changed[@]}"; do
    if [[ -f "$live/$file" ]]; then ln "$live/$file" "$work/old-$file"; fi
done
installed=()
finish() {
    local result=$? file
    if (( result != 0 )); then
        echo "Deployment interrupted. Restoring previous configuration from $backup." >&2
        for file in "${installed[@]}"; do
            if [[ "$work/old-$file" -ef "$live/$file" ]]; then continue; fi
            if [[ -f "$work/old-$file" ]]; then
                mv -fT "$work/old-$file" "$live/$file" || echo "Restore $file from $backup" >&2
            else
                rm -f "$live/$file" || echo "Remove newly installed $file manually" >&2
            fi
        done
    fi
    rm -rf -- "$work"
    exit "$result"
}
trap finish EXIT
trap 'exit 1' HUP INT TERM
for file in "${changed[@]}"; do
    installed+=("$file")
    if [[ -f "$work/$file" ]]; then mv -T "$work/$file" "$live/$file"; else rm -f "$live/$file"; fi
done
echo "Review database policy and start services in dependency order."
