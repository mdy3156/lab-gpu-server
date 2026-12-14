"""Check the effective Slurm-web reader policy over its private gateway socket."""
import json
from pathlib import Path
import subprocess
import sys
import time

import jwt


def verify(cluster):
    now = int(time.time())
    # A slash cannot occur in a local Linux login. The probe creates no user.
    token = jwt.encode(
        {"sub": "lab/setup", "groups": ["lab-portal-user"], "aud": "slurm-web",
         "iat": now, "exp": now + 60},
        Path("/etc/lab-server/slurm-web-keys/jwt.key").read_bytes(),
        algorithm="HS256",
    )

    def fetch(route):
        response = subprocess.run(
            ["curl", "--noproxy", "*", "-fsS", "--max-time", "4", "--unix-socket",
             "/run/lab-slurm-web/gateway.sock", "--header", "@-",
             "http://localhost/status/api/" + route],
            input="Authorization: Bearer " + token + "\n", capture_output=True, text=True,
            check=True,
        )
        return json.loads(response.stdout)

    clusters = fetch("clusters")
    if len(clusters) != 1 or clusters[0]["name"] != cluster:
        raise ValueError("Expected one authenticated cluster")
    expected = {"stats-view", "nodes-view", "partitions-view", "jobs-view", "jobs-past-view"}
    if set(clusters[0]["permissions"]["actions"]) != expected:
        raise ValueError("Unexpected effective permissions for a regular user")
    for path in ("jobs", "jobs/past?hours=1"):
        records = fetch(f"agents/{cluster}/{path}")
        if not isinstance(records, list) or any(job.get("can_cancel") for job in records):
            raise ValueError("Unexpected control permissions for the setup probe")


if __name__ == "__main__":
    verify(sys.argv[1])
