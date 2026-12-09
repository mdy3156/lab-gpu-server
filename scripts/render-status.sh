#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

# Stage the new snapshot atomically. Withdraw it when any source reports an error.
scripts=$(cd "$(dirname "$0")" && pwd)
cd "${RUNTIME_DIRECTORY:?start via lab-status.service}"
trap 'rm -f -- index.html' ERR
trap 'rm -f -- index.html; exit 1' HUP INT TERM
report=$(mktemp)
html=$(mktemp .status.XXXXXXXX)
trap 'rm -f -- "$report" "$html"' EXIT

{
  printf 'Lab GPU server   %s   %s   %s\n' "$(hostname)" "$(date --iso-8601=seconds)" "$(uptime -p)"
  printf 'Snapshots refresh about once a minute. Check the timestamp before using these figures.\n'
  printf '\n\033[1mSlurm allocations\033[0m   CPU = allocated/idle/other/total, memory in MiB\n'
  nodes=$(sinfo --Node --Format=NodeList:18,StateLong:15,CPUsState:20,Memory:12,AllocMem:12,Gres:24,GresUsed:80)
  printf '%s\n' "$nodes"

  printf '\n\033[1mLive hardware measurements\033[0m\n'
  mpstat 1 1 | awk '/^Average:/ && $2 == "all" {printf "CPU executing (1 second, excluding I/O wait and steal): %.1f%%\n", 100-$NF-$6-$9; sampled=1} END {exit !sampled}'
  printf 'RAM in MiB\n'
  free --mebi
  python3 "$scripts/status-gpus.py" <<< "$nodes"

  printf '\n\033[1mCurrent jobs\033[0m\n'
  squeue --format='%.16i %.20u %.14T %.12Q %.14q %.15M %.6C'

  printf '\n\033[1mJob history (last 7 days, accounting records)\033[0m\n'
  sacct --allusers --allocations --starttime="$(date -d '7 days ago' +%FT%T)" \
    --format=JobID,User%20,State%20,QOS,Elapsed,Start,End,AllocTRES%60
} > "$report"

aha --title 'Lab GPU server status' < "$report" > "$html"
chmod 0640 "$html"
mv -f -- "$html" index.html
