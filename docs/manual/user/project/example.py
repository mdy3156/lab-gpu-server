import os
import subprocess
from pathlib import Path

job_id = os.environ["SLURM_JOB_ID"]
print("Job ID:", job_id, flush=True)
gpu = subprocess.run(
    ["nvidia-smi", "--query-gpu=name,memory.total", "--format=csv"],
    check=True,
    stdout=subprocess.PIPE,
    text=True,
)
result = Path("result") / f"gpu-{job_id}.csv"
result.parent.mkdir(exist_ok=True)
result.write_text(gpu.stdout, encoding="utf-8")
print("Saved", result)
