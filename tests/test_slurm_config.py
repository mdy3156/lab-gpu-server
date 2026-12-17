import importlib.util
import os
import shlex
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GENERATOR = ROOT / "scripts/generate-slurm-config-single-node.py"
spec = importlib.util.spec_from_file_location("slurm_config", GENERATOR)
generator = importlib.util.module_from_spec(spec)
spec.loader.exec_module(generator)

TOPOLOGY = ("NodeName=node CPUs=72 Boards=1 SocketsPerBoard=2 CoresPerSocket=18 "
            "ThreadsPerCore=2 RealMemory=110000\nUpTime=2-00:00:00")
GPUS = "<nvidia_smi_log>" + "".join(
    f"<gpu><minor_number>{i}</minor_number><product_name>NVIDIA A100</product_name></gpu>"
    for i in (3, 0, 1)
) + "</nvidia_smi_log>"
PROFILE = dict(partition="", cpus_per_gpu=12, memory_gib_per_gpu=32,
               reserved_cores=0, reserved_memory_mib=8192)


class SlurmConfigTest(unittest.TestCase):
    def test_preflight_needs_only_nvidia_smi_and_preserves_driver_error(self):
        with tempfile.TemporaryDirectory() as work:
            smi = Path(work) / "nvidia-smi"
            env = dict(os.environ, PATH=work, LAB_SERVER_CONFIG=str(ROOT / "config/lab-server.toml"))
            for output, status, expected in (
                (GPUS, 0, ""),
                ("Failed to initialize NVML: Driver/library version mismatch", 18, "Driver/library version mismatch"),
                ("<nvidia_smi_log/>", 0, "expected three distinct full GPUs"),
            ):
                with self.subTest(output=output):
                    smi.write_text(f"#!/bin/sh\necho {shlex.quote(output)}\nexit {status}\n")
                    smi.chmod(0o700)
                    result = subprocess.run([sys.executable, GENERATOR, "--check-gpus"],
                                            env=env, text=True, capture_output=True)
                    if expected:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn(expected, result.stderr)
                    else:
                        self.assertEqual(result.returncode, 0, result.stderr)

    def test_physical_capacity_and_device_order(self):
        files = generator.render(PROFILE, TOPOLOGY, GPUS)
        self.assertIn("CliFilterPlugins=cli_filter/user_defaults", files["slurm.conf"].splitlines())
        self.assertIn("DefMemPerCPU=1024", files["slurm.conf"].splitlines())
        self.assertIn("DefCpuPerGPU=12 DefMemPerGPU=32768", files["slurm.conf"])
        self.assertIn("CPUs=36 Boards=1", files["slurm.conf"])
        self.assertIn("RealMemory=101808 Gres=gpu:3", files["slurm.conf"])
        self.assertIn("TRESBillingWeights=CPU=1,Mem=0.37500000G,GRES/gpu=12", files["slurm.conf"])
        self.assertEqual(files["gres.conf"].splitlines(), [
            f"NodeName=node Name=gpu File=/dev/nvidia{i}" for i in (0, 1, 3)
        ])
        adjusted = dict(PROFILE, cpus_per_gpu=11, memory_gib_per_gpu=24, reserved_cores=3, gres_type="a100")
        files = generator.render(adjusted, TOPOLOGY, GPUS)
        self.assertIn("DefCpuPerGPU=11 DefMemPerGPU=24576", files["slurm.conf"])
        self.assertIn("CoreSpecCount=3", files["slurm.conf"])
        self.assertIn("Gres=gpu:a100:3", files["slurm.conf"])
        self.assertIn("Type=a100 File=", files["gres.conf"])

    def test_existing_compact_gpu_type(self):
        model = "NVIDIA RTX 6000 Ada Generation"
        gpu_type = "nvidiartx6000adageneration"
        files = generator.render(dict(PROFILE, gres_type=gpu_type), TOPOLOGY,
                                 GPUS.replace("NVIDIA A100", model))
        self.assertIn(f"Gres=gpu:{gpu_type}:3", files["slurm.conf"])
        self.assertIn(f"Type={gpu_type} File=", files["gres.conf"])

    def test_refuse_unschedulable_or_ambiguous_topology(self):
        for changes, topology, gpus in (
            ({"reserved_cores": 1}, TOPOLOGY, GPUS),
            ({}, TOPOLOGY.replace("110000", "100000"), GPUS),
            ({}, TOPOLOGY.replace("CPUs=72", "CPUs=36"), GPUS),
            ({}, TOPOLOGY, GPUS.replace(">3<", ">0<")),
            ({}, TOPOLOGY, GPUS.replace("<gpu>", "<gpu><mig_mode><current_mig>Enabled</current_mig></mig_mode>")),
            ({"gres_type": "h100"}, TOPOLOGY, GPUS),
        ):
            with self.subTest(changes=changes, topology=topology, gpus=gpus):
                with self.assertRaises(ValueError):
                    generator.render(dict(PROFILE, **changes), topology, gpus)

    def test_candidate_permissions_ignore_operator_umask(self):
        with tempfile.TemporaryDirectory() as work:
            target = Path(work) / "candidate"
            for name, result in (("slurmd", TOPOLOGY), ("nvidia-smi", GPUS)):
                command = Path(work) / name
                command.write_text("#!/bin/sh\nprintf '%s\\n' " + shlex.quote(result))
                command.chmod(0o700)
            env = dict(os.environ, PATH=f"{work}:{os.environ['PATH']}",
                       LAB_SERVER_CONFIG=str(ROOT / "config/lab-server.toml"))
            subprocess.run([sys.executable, GENERATOR, target], env=env,
                           umask=0o002, check=True, capture_output=True)
            self.assertEqual(target.stat().st_mode & 0o777, 0o700)
            for file in target.iterdir():
                self.assertEqual(file.stat().st_mode & 0o777, 0o600)

    def test_existing_candidate_preserved(self):
        with tempfile.TemporaryDirectory() as candidate:
            sentinel = Path(candidate) / "slurm.conf"
            sentinel.write_text("site settings")
            result = subprocess.run([sys.executable, GENERATOR, candidate], capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(sentinel.read_text(), "site settings")
