"""Join the single-node generator's explicit GRES order to live NVIDIA UUIDs."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import xml.etree.ElementTree as ET


def device_map(lines, node_rows, minors):
    if len(node_rows) != 1 or len(node_rows[0].split()) != 7 or len(minors) != 3:
        return {}
    node, _, _, _, _, gres, used = node_rows[0].split()
    files = []
    types = set()
    for line in lines:
        match = re.fullmatch(r"NodeName=([\w.-]+) Name=gpu(?: Type=([\w-]+))? File=/dev/nvidia(\d+)", line)
        if not match or match[1] != node:
            return {}
        types.add(match[2])
        files.append(int(match[3]))
    if files != sorted(minors) or len(types) != 1:
        return {}

    gpu_type = types.pop()
    prefix = f"gpu:{gpu_type}" if gpu_type else "gpu"
    if gres.split("(")[0] != f"{prefix}:3":
        return {}
    # Older controllers may only report a count for untyped GPUs in sinfo.
    bitmap = re.fullmatch(re.escape(prefix) + r":([0-3])(?:\(IDX:([0-2,-]+|N/A)\))?", used)
    if not bitmap:
        return {}
    count = int(bitmap[1])
    if count == 0 or count == 3:
        allocated = set(range(count))
    else:
        ranges = [bitmap[2]] if bitmap[2] else job_indices(node)
        allocated = set()
        for segment in ranges:
            for item in segment.split(","):
                span = re.fullmatch(r"([0-2])(?:-([0-2]))?", item)
                if not span or (span[2] and span[1] > span[2]):
                    return {}
                allocated.update(range(int(span[1]), int(span[2] or span[1]) + 1))
        if len(allocated) != count:
            return {}
    return {minor: (idx, "allocated" if idx in allocated else "unallocated") for idx, minor in enumerate(files)}


def job_indices(node):
    data = json.loads(subprocess.check_output(["scontrol", "--details", "--json", "show", "jobs"]))
    active = {"RUNNING", "SUSPENDED", "CONFIGURING", "COMPLETING"}
    ranges = []
    for job in data["jobs"]:
        states = job["job_state"]
        if job["nodes"] != node or active.isdisjoint([states] if isinstance(states, str) else states):
            continue
        for gres in job["gres_detail"]:
            ranges.extend(re.findall(r"gpu(?::[\w-]+)?:[1-3]\(IDX:([0-2,-]+)\)", gres))
    return ranges


def main():
    nodes = sys.stdin.read().splitlines()[1:]  # skip sinfo column headings
    cards = ET.fromstring(subprocess.check_output(["nvidia-smi", "-q", "-x"])).findall("gpu")
    if not cards:
        raise ValueError("nvidia-smi returned no GPUs")
    minors = [int(gpu.findtext("minor_number", "-1")) for gpu in cards]
    conf = Path(os.environ.get("SLURM_CONF", "/etc/slurm/slurm.conf")).with_name("gres.conf")
    try:
        lines = conf.read_text().splitlines()
    except OSError:
        lines = []
    full_gpus = len(cards) == 3 and all(card.findtext("mig_mode/current_mig") != "Enabled" for card in cards)
    mapping = device_map(lines, nodes, set(minors)) if full_gpus else {}
    if not mapping:
        print("Unknown GPU mapping; check active GRES device order with slurmd -G.")
    print("IDX  Slurm        Device          GPU use    VRAM used / total        Model and UUID")
    for minor, gpu in zip(minors, cards):
        idx, allocation = mapping.get(minor, ("?", "unknown"))
        usage = gpu.findtext("utilization/gpu_util", "N/A")
        memory = f'{gpu.findtext("fb_memory_usage/used", "N/A")} / {gpu.findtext("fb_memory_usage/total", "N/A")}'
        device = f"/dev/nvidia{minor}" if minor >= 0 else "unknown"
        print(f'{idx!s:3}  {allocation:11}  {device:14}  {usage:9}  {memory:23}  '
              f'{gpu.findtext("product_name", "N/A")}  {gpu.findtext("uuid", "N/A")}')


if __name__ == "__main__":
    main()
