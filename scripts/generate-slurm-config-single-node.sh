#!/usr/bin/env bash
exec python3 "$(dirname "$0")/generate-slurm-config-single-node.py" "$@"
