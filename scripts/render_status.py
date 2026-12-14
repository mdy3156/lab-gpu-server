"""Collect public hardware measurements. Personal storage is served by the portal."""
from datetime import datetime
import json
from pathlib import Path
import re
import subprocess
import xml.etree.ElementTree as ET


def run(*args):
    return subprocess.check_output(args, text=True).strip()


def amount(value):
    try:
        return float(value.split()[0])
    except (AttributeError, ValueError, IndexError):
        return None


def free_resources(rows):
    if len(rows) != 1 or len(rows[0].split()) != 7:
        return {}
    _, state, cpus, memory, allocated, gres, used = rows[0].split()
    idle = int(cpus.split("/")[1])
    gpu = [re.match(r"gpu:(?:[\w-]+:)?(\d+)(?:\(|$)", field) for field in (gres, used)]
    if state.lower() not in {"idle", "mixed", "allocated", "mix", "alloc"}:
        return {}
    return dict(cpu=idle, ram=max(0, int(memory) - int(allocated)),
                gpu=max(0, int(gpu[0][1]) - int(gpu[1][1])) if all(gpu) else None)


def main():
    rows = run("sinfo", "--Node", "--Format=NodeList:18,StateLong:15,CPUsState:20,Memory:12,AllocMem:12,Gres:24,GresUsed:80").splitlines()[1:]
    cpu = run("mpstat", "1", "1")
    sample = next(line.split() for line in cpu.splitlines() if line.startswith("Average:") and line.split()[1] == "all")
    memory = {k: int(v.split()[0]) for k, v in (line.split(":", 1) for line in Path("/proc/meminfo").read_text().splitlines())}
    gpus = []
    # Keep the device order reported by nvidia-smi. Slurm availability is aggregate.
    cards = ET.fromstring(run("nvidia-smi", "-q", "-x")).findall("gpu")
    if not cards:
        raise ValueError("nvidia-smi returned no GPUs")
    for idx, gpu in enumerate(cards):
        gpus.append(dict(index=idx, model=gpu.findtext("product_name", "GPU"),
                         load=amount(gpu.findtext("utilization/gpu_util")),
                         used=amount(gpu.findtext("fb_memory_usage/used")),
                         total=amount(gpu.findtext("fb_memory_usage/total"))))
    print(json.dumps(dict(
        updated=datetime.now().astimezone().isoformat(timespec="seconds"),
        free=free_resources(rows),
        cpu=round(max(0, 100-float(sample[-1])-float(sample[5])-float(sample[8])), 1),
        ram=dict(used=(memory["MemTotal"]-memory["MemAvailable"])/1024, total=memory["MemTotal"]/1024),
        gpus=gpus,
    ), allow_nan=False))


if __name__ == "__main__":
    main()
