#!/usr/bin/env python3
"""Render a single-node candidate into a new directory on the GPU server."""

import argparse
import os
import re
import subprocess
import sys
import tomllib
import xml.etree.ElementTree as ET
from pathlib import Path
from string import Template
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]


def read_gpu_xml():
    result = subprocess.run(["nvidia-smi", "-q", "-x"], stdout=subprocess.PIPE, text=True)
    if result.returncode:
        # NVML initialization failures can be printed to stdout instead of stderr.
        detail = result.stdout.strip()
        if not detail or detail.startswith("<"):
            detail = "Run sudo nvidia-smi to check the driver."
        raise ValueError(f"nvidia-smi failed (exit {result.returncode}): {detail[:500]}")
    return result.stdout


def gpu_devices(config, gpu_xml):
    gpus = ET.fromstring(gpu_xml).findall("gpu")
    minors = sorted(int(gpu.findtext("minor_number", "-1")) for gpu in gpus)
    if len(minors) != 3 or len(set(minors)) != 3 or min(minors) < 0:
        raise ValueError("expected three distinct full GPUs with NVIDIA device minor numbers")
    if any(gpu.findtext("mig_mode/current_mig") == "Enabled" for gpu in gpus):
        raise ValueError("MIG devices require site-specific GRES configuration")

    gpu_type = config.get("gres_type", "")
    if gpu_type:
        if not re.fullmatch(r"[A-Za-z0-9_-]+", gpu_type):
            raise ValueError("invalid GPU type name")
        for gpu in gpus:
            model = gpu.findtext("product_name", "").lower().replace(" ", "_")
            # Older GRES configurations may record the model without spaces.
            if gpu_type.lower() not in model and gpu_type.lower() not in model.replace("_", ""):
                raise ValueError(f"GPU type {gpu_type!r} does not match {model!r}")
    return minors, gpu_type


def render(config, topology, gpu_xml):
    # slurmd -C may print additional diagnostics or uptime after the node line.
    node_lines = [line for line in topology.splitlines() if line.startswith("NodeName=")]
    if len(node_lines) != 1:
        raise ValueError("expected a single NodeName line from slurmd -C")
    fields = dict(word.split("=", 1) for word in node_lines[0].split() if "=" in word)
    node = fields["NodeName"]
    partition = config["partition"] or "gpu"
    for name in (node, partition):
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", name):
            raise ValueError(f"invalid node or partition name: {name!r}")

    boards, sockets, cores_per_socket, threads, logical, total_memory = (
        int(fields[key]) for key in ("Boards", "SocketsPerBoard", "CoresPerSocket",
                                     "ThreadsPerCore", "CPUs", "RealMemory")
    )
    cores = boards * sockets * cores_per_socket
    if min(boards, sockets, cores_per_socket, threads) < 1 or cores * threads != logical:
        raise ValueError("asymmetric or inconsistent CPU topology; review slurmd -C")
    for key in ("cpus_per_gpu", "memory_gib_per_gpu", "reserved_cores", "reserved_memory_mib"):
        if type(config[key]) is not int or config[key] < (0 if key == "reserved_cores" else 1):
            raise ValueError(f"invalid [slurm] {key}")
    reserved = config["reserved_cores"]
    memory = total_memory - config["reserved_memory_mib"]
    if cores - reserved < 3 * config["cpus_per_gpu"] or memory < 3 * 1024 * config["memory_gib_per_gpu"]:
        raise ValueError(f"largest Hub profile exceeds available {cores - reserved} cores / {memory} MiB")

    minors, gpu_type = gpu_devices(config, gpu_xml)
    values = dict(node=node, partition=partition, boards=boards, sockets=sockets,
                  cpus_per_gpu=config["cpus_per_gpu"], memory_mib_per_gpu=1024 * config["memory_gib_per_gpu"],
                  memory_weight=f"{config['cpus_per_gpu'] / config['memory_gib_per_gpu']:.8f}",
                  gpu_gres=f"gpu:{gpu_type}:3" if gpu_type else "gpu:3",
                  cores_per_socket=cores_per_socket, threads=threads, cores=cores, memory=memory,
                  core_spec=f"CoreSpecCount={reserved} " if reserved else "")
    files = {}
    for filename in ("slurm.conf", "cgroup.conf", "slurmdbd.conf"):
        template = (ROOT / "slurm" / f"{filename}.template").read_text()
        files[filename] = Template(template).substitute(values)
    gres_type = f" Type={gpu_type}" if gpu_type else ""
    files["gres.conf"] = "".join(f"NodeName={node} Name=gpu{gres_type} File=/dev/nvidia{i}\n" for i in minors)
    print(f"{node}: {logical} hardware threads, {cores} physical cores ({cores-reserved} for jobs), "
          f"{total_memory} MiB RAM ({memory} for jobs), GPU minors {minors}")
    return files


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check-gpus", action="store_true", help="validate NVIDIA devices before migration")
    mode.add_argument("directory", nargs="?", type=Path, help="new candidate directory (must not exist)")
    args = parser.parse_args()
    os.umask(0o077)
    with open(os.environ.get("LAB_SERVER_CONFIG", ROOT / "config/lab-server.toml"), "rb") as f:
        config = tomllib.load(f)
    if args.check_gpus:
        gpu_devices(config["slurm"], read_gpu_xml())
        return
    dest = args.directory.absolute()
    if dest.exists() or dest.is_symlink():
        parser.error(f"{dest} already exists")
    files = render(config["slurm"], subprocess.check_output(["slurmd", "-C"], text=True), read_gpu_xml())
    # Keep even an edited slurmdbd.conf private and only expose a complete candidate.
    with TemporaryDirectory(dir=dest.parent) as staging:
        directory = Path(staging) / "candidate"
        directory.mkdir(mode=0o700)
        for name, content in files.items():
            (directory / name).write_text(content)
        directory.rename(dest)
    print(f"Review {dest} against /etc/slurm before deployment.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, KeyError, ValueError, TypeError, ET.ParseError, subprocess.CalledProcessError) as error:
        sys.exit(f"Cannot render Slurm configuration: {error}")
