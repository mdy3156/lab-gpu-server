#!/usr/bin/env python3
"""Create a review copy of the site's TOML for the three Slurm GPU profiles."""

import json
import os
import re
import shlex
import sys
import tomllib
from pathlib import Path
from tempfile import NamedTemporaryFile

DEFAULTS = Path(__file__).resolve().parents[1] / "config/lab-server.toml"


def gpu_settings(profiles, issues):
    choices = {key: set() for key in ("partition", "account", "gres_type")}
    supported = {"display_name", "key", "cpus", "memory", "gres", "partition", "account", "options", "srun"}
    for i, profile in enumerate(profiles, 1):
        label = f"profiles[{i}]"
        for key in sorted(profile.keys() - supported):
            issues.append(f"{label}: review unsupported setting {key}")
        if profile.get("srun", "srun") != "srun":
            issues.append(f"{label}: review custom srun command")
        fields = {key: profile.get(key, "") for key in ("gres", "partition", "account")}
        for key, value in fields.items():
            if not isinstance(value, str):
                issues.append(f"{label}: expected text for {key}")
                fields[key] = ""
        options = profile.get("options", [])
        if isinstance(options, str):
            options = options.splitlines()
        if not isinstance(options, list) or not all(isinstance(line, str) for line in options):
            issues.append(f"{label}: expected Slurm options as text or an array of strings")
            options = []
        for line in options:
            try:
                args = iter(shlex.split(line.strip().removeprefix("#SBATCH"), comments=True))
            except ValueError:
                issues.append(f"{label}: review quoting in Slurm options")
                continue
            for arg in args:
                name, equals, value = arg.partition("=")
                short = {"-A": "account", "-p": "partition", "-q": "qos"}
                if name[:2] in short:
                    key = short[name[:2]]
                    value = name[2:] or value or next(args, "")
                elif name in ("--account", "--partition", "--qos", "--gres"):
                    key = name[2:]
                    value = value if equals else next(args, "")
                else:
                    issues.append(f"{label}: review unsupported Slurm option {name}")
                    continue
                if not value or value.startswith("-") or (key == "qos" and value != "normal"):
                    issues.append(f"{label}: review Slurm option {name}")
                elif key != "qos":
                    if fields[key] and fields[key] != value:
                        issues.append(f"{label}: conflicting {key} settings")
                    fields[key] = value
        if not fields["gres"]:
            continue  # CPU-only profiles are retired.
        match = re.fullmatch(r"gpu(?::([A-Za-z0-9_-]+))?(?::([1-9][0-9]*))?", fields["gres"])
        if not match or (match[1] == "0" and not match[2]):
            issues.append(f"{label}: review unsupported GRES specification")
            continue
        kind = match[1] or ""
        choices["gres_type"].add("" if kind.isdecimal() and not match[2] else kind)
        for key in ("partition", "account"):
            choices[key].add(fields[key])
    inferred = {}
    for key, values in choices.items():
        if len(values) == 1:
            inferred[key] = values.pop()
        elif len(values) > 1:
            issues.append(f"GPU profiles disagree on [slurm] {key}; select a site value")
    return inferred


def migrate(source, defaults):
    site = tomllib.loads(source)
    had_profiles = "profiles" in site
    profiles = site.pop("profiles", [])
    if not isinstance(profiles, list) or not all(isinstance(p, dict) for p in profiles):
        raise ValueError("expected [[profiles]] tables")
    issues = []
    inferred = gpu_settings(profiles, issues)
    additions = {}
    if "profiles" in defaults or "cpus_per_gpu" not in defaults.get("slurm", {}):
        raise ValueError("Run migration from the new checkout containing the current config/lab-server.toml")
    for section in ("jupyterhub", "runtime", "slurm"):
        schema = defaults[section]
        table = site.setdefault(section, {})
        if not isinstance(table, dict):
            raise ValueError(f"expected [{section}] table")
        missing = additions[section] = {}
        for key, default in schema.items():
            value = inferred.get(key, default) if section == "slurm" else default
            if key not in table:
                table[key] = missing[key] = value
            elif section == "slurm" and key in inferred and table[key] != value:
                issues.append(f"existing [slurm] {key} differs from the old GPU profile; review")
            setting = table[key]
            if type(setting) is not type(default):
                issues.append(f"[{section}] {key}: expected {type(default).__name__}")
            elif isinstance(setting, list) and not all(isinstance(v, str) for v in setting):
                issues.append(f"[{section}] {key}: expected an array of strings")
            elif key in ("cpus_per_gpu", "memory_gib_per_gpu", "reserved_memory_mib") and setting < 1:
                issues.append(f"[{section}] {key}: expected a positive integer")
            elif key in ("idle_timeout_seconds", "reserved_cores") and setting < 0:
                issues.append(f"[{section}] {key}: expected a nonnegative integer")
            elif key in ("partition", "account", "gres_type") and setting and not re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9_.-]*", setting):
                issues.append(f"[{section}] {key}: review Slurm identifier")

    hub = site["jupyterhub"]
    if hub.get("authenticator_class", "pam") not in ("pam", "jupyterhub.auth.PAMAuthenticator") or hub.get("allow_all", True) is not True:
        issues.append("Review custom Hub login restrictions before removing authenticator_class and allow_all to use Linux PAM.")
    if not had_profiles and not any(additions.values()):
        return source, issues

    # Retain the source verbatim, commenting retired profile blocks. Check the
    # entire parsed result so header-like lines inside TOML strings cannot lose data.
    output = []
    retired = False
    newline = "\r\n" if "\r\n" in source else "\n"

    def add_keys(section):
        for key, value in additions.pop(section, {}).items():
            output.append(f"{key} = {json.dumps(value, ensure_ascii=False)}{newline}")

    offset = 0
    for line in source.splitlines(keepends=True):
        start = offset
        offset += len(line)
        if line.lstrip().startswith("["):
            try:
                header = tomllib.loads(line)
                tomllib.loads(source[:start])  # Ignore header-like lines inside open strings/arrays.
            except tomllib.TOMLDecodeError:
                header = {}
            if header:
                section, contents = next(iter(header.items()))
                retired = section == "profiles"
                if not retired and contents == {} and section in additions:
                    output.append(line)
                    if additions[section] and not line.endswith("\n"):
                        output.append(newline)
                    add_keys(section)
                    continue
        output.append("# " + line if retired and line.strip() and not line.lstrip().startswith("#") else line)

    for section, keys in list(additions.items()):
        if keys:
            output.append(f"{newline}[{section}]{newline}")
            add_keys(section)
    candidate = "".join(output)
    try:
        parsed = tomllib.loads(candidate)
    except tomllib.TOMLDecodeError as error:
        raise ValueError("Cannot extend this TOML layout safely; use explicit top-level tables") from error
    if parsed != site:
        raise ValueError("Cannot preserve this TOML layout safely; use explicit top-level tables")
    return candidate, issues


def main():
    if len(sys.argv) != 3:
        raise ValueError(f"Usage: {sys.argv[0]} CURRENT_TOML CANDIDATE_TOML")
    source, target = map(Path, sys.argv[1:])
    with DEFAULTS.open("rb") as defaults:
        candidate, issues = migrate(source.read_bytes().decode(), tomllib.load(defaults))
    # Exclusive creation also rejects a candidate symlink or the live input path.
    with NamedTemporaryFile(dir=target.parent) as result:
        result.write(candidate.encode())
        result.flush()
        os.link(result.name, target)
    for issue in issues:
        print(f"REVIEW: {issue}", file=sys.stderr)
    return 2 if issues else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, TypeError, ValueError) as error:
        sys.exit(str(error))
