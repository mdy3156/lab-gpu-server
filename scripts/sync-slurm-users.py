"""Add missing local interactive users to the lab's Slurm account."""
import os
import re
import subprocess
import sys
import tomllib
from collections import Counter
from pathlib import Path


def logins(etc=Path("/etc")):
    limits = {}
    for line in (etc / "login.defs").read_text().splitlines():
        fields = line.split()
        if fields and fields[0] in ("UID_MIN", "UID_MAX"):
            limits[fields[0]] = int(fields[1])
    shells = {line.partition("#")[0].strip() for line in (etc / "shells").read_text().splitlines()}
    entries = [line.split(":") for line in (etc / "passwd").read_text().splitlines() if line]
    names = Counter(row[0].lower() for row in entries)
    uids = Counter(row[2] for row in entries)
    for name, _, uid, _, _, _, shell in entries:
        if not limits["UID_MIN"] <= int(uid) <= limits["UID_MAX"] or int(uid) in (0, 65534):
            continue
        shell = shell or "/bin/sh"
        if shell not in shells or Path(shell).name in ("false", "nologin"):
            continue
        # Slurm folds usernames to lowercase by default. Never grant a namesake access.
        if (not re.fullmatch(r"[a-z_][a-z0-9_.-]*", name)
                or names[name] != 1 or uids[uid] != 1):
            print(f"Skipping ambiguous or unsupported login: {name!r}", file=sys.stderr)
            continue
        yield name


def sync(users, account):
    if not re.fullmatch(r"[a-z0-9][a-z0-9_-]*", account):
        sys.exit("Invalid Slurm account")
    config = dict(re.findall(r"^(\w+)[ \t]*=[ \t]*(\S+)", subprocess.check_output(
        ["/usr/bin/scontrol", "show", "config"], text=True), re.M))
    cluster = config["ClusterName"]
    if (not re.fullmatch(r"[a-z0-9][a-z0-9_-]*", cluster)
            or config.get("AccountingStorageType") != "accounting_storage/slurmdbd"
            or config.get("AccountingStorageHost") not in ("localhost", "127.0.0.1", os.uname().nodename)):
        sys.exit("Expected a local Slurm accounting service")
    mgr = ["/usr/bin/sacctmgr", "-nP"]
    rows = subprocess.check_output(
        [*mgr, "show", "assoc", f"Cluster={cluster}", "format=Account,User"], text=True
    ).splitlines()
    if f"{account}|" not in rows:
        sys.exit(f"Missing Slurm account {cluster}/{account}")
    existing = {row.split("|")[1].lower() for row in rows}
    failed = []
    for name in sorted(set(users) - existing):
        print(f"Adding {name} to {cluster}/{account}", flush=True)
        result = subprocess.run([*mgr, "-i", "add", "user", f"Name={name}",
                                 f"Cluster={cluster}", f"Account={account}"])
        if result.returncode:
            failed.append(name)
    if failed:
        sys.exit(f"Slurm registration failed: {', '.join(failed)}")


if __name__ == "__main__":
    users = list(logins())
    if sys.argv[1:] == ["--preview"]:
        print(" ".join(users))
    elif not sys.argv[1:]:
        path = os.environ.get("LAB_SERVER_CONFIG", "/opt/lab-server/config/lab-server.toml")
        with open(path, "rb") as src:
            account = tomllib.load(src)["slurm"].get("account") or "lab"
        try:
            sync(users, account)
        except subprocess.CalledProcessError as error:
            sys.exit(str(error))
    else:
        sys.exit("Expected no arguments or --preview")
