#!/usr/bin/env bash
set -euo pipefail

# Run in a restricted student's SSH session on the single compute node.
probe='
import glob, os, re, sys
paths = [p for p in glob.glob("/dev/nvidia*") if re.fullmatch(r"/dev/nvidia[0-9]+", p)]
if not paths:
    sys.exit("No NVIDIA device nodes found")
visible = []
for path in paths:
    try:
        fd = os.open(path, os.O_RDWR)
    except PermissionError:
        continue
    os.close(fd)
    visible.append(path)
print("Accessible GPUs:", visible)
if len(visible) != int(sys.argv[1]):
    sys.exit("GPU access differs from allocation")
'
python3 -c "$probe" 0
srun --immediate=30 --time=00:01:00 -N1 -n1 -c1 --mem=256M python3 -c "$probe" 0
srun --immediate=30 --time=00:01:00 -N1 -n1 -c1 --mem=256M --gres=gpu:1 python3 -c "$probe" 1
