#!/usr/bin/env bash
# Only inspect the environment. Package upgrades and recovery belong to
# the release that performed them, never to the configuration installer.
set -euo pipefail
fail() { echo "$*" >&2; exit 1; }
required() {
    local package
    for package; do
        [[ $(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null) == installed ]] ||
            fail "Missing prerequisite: $package (see README.md)"
    done
}

for marker in /var/lib/lab-server/slurm-{upgrade,install,build-prerequisites,legacy-cutover}-in-progress; do
    [[ ! -e $marker && ! -L $marker ]] ||
        fail "Interrupted migration: $marker. Use the previous checkout to finish or roll back before changing versions."
done
. /etc/os-release
[[ $ID == ubuntu && $VERSION_ID == 26.04 && $(dpkg --print-architecture) == amd64 ]] ||
    fail "This release targets Ubuntu 26.04 amd64. Keep the existing deployment on 24.04 and review README.md before migration."

case ${1:-} in
    platform) ;;
    slurm|web)
        # Slurm commands may require a live configuration even for -V.
        for package in slurm-smd{,-client,-slurmd,-slurmctld,-slurmdbd,-slurmrestd}; do
            version=$(dpkg-query -W -f='${db:Status-Status} ${Version}' "$package" 2>/dev/null || :)
            [[ $version == "installed 26.11.0-"* ]] ||
                fail "$package 26.11.0 required, found ${version:-missing}. Install the matching packages separately (README.md)."
        done
        if [[ $1 == slurm ]]; then
            required munge mariadb-server
            [[ -x /usr/bin/mail ]] || fail "Install bsd-mailx before configuring Slurm."
        else
            for package in python3-slurm-web slurm-web-agent slurm-web-gateway; do
                installed=$(dpkg-query -W -f='${db:Status-Status} ${Version}' "$package" 2>/dev/null || :)
                [[ $installed == "installed 8.0.0-1.ubuntu2604" ]] ||
                  fail "Require Rackslab $package 8.0.0-1.ubuntu2604, found ${installed:-missing}."
            done
            required sysstat nginx curl openssl gunicorn python3-pamela python3-tornado python3-jwt
            [[ -x /usr/bin/gunicorn && -x /usr/bin/slurm-web && -r /usr/share/slurm-web/wsgi/gateway/slurm-web-gateway.py ]] ||
                fail "Missing Gunicorn or Rackslab executables or gateway WSGI module."
            /usr/bin/python3 -IB -c 'import gunicorn, jwt, pamela, tornado, slurmweb.apps.agent, slurmweb.apps.gateway'
            case $(getent passwd slurm-web | cut -d: -f7) in
                */nologin|*/false) ;;
                *) fail "Require the non-interactive slurm-web package account." ;;
            esac
            [[ $(id -u slurm-web) != 0 && $(id -gn slurm-web) == slurm-web ]] ||
                fail "Review the slurm-web account and primary group."
        fi ;;
    hub)
        for cmd in curl node configurable-http-proxy sudo; do
            command -v "$cmd" >/dev/null || fail "Missing Hub prerequisite: $cmd (see README.md)"
        done
        venv=/opt/lab-server/venv
        for cmd in python jupyterhub jupyterhub-singleuser batchspawner-singleuser; do
            [[ -x $venv/bin/$cmd ]] || fail "Prepare the Hub virtual environment first: missing $venv/bin/$cmd (README.md)"
        done
        node --version
        configurable-http-proxy --version
        "$venv/bin/python" -I -B - "$(dirname "$0")/../requirements.txt" <<'PY'
import sys
from importlib.metadata import PackageNotFoundError, version
from pathlib import Path
try:
    from packaging.requirements import Requirement
except ImportError:
    sys.exit("Incomplete Hub venv. Rebuild it for the current Python version (README.md).")

print(sys.version)
for line in Path(sys.argv[1]).read_text().splitlines():
    if not line.strip() or line.startswith("#"):
        continue
    requirement = Requirement(line)
    try:
        installed = version(requirement.name)
    except PackageNotFoundError:
        installed = None
    if not installed or installed not in requirement.specifier:
        sys.exit(f"Hub requires {requirement}, found {installed}. Prepare the venv separately (README.md).")
    print(f"{requirement.name}=={installed}")
PY
        ;;
    access)
        if [[ ${ENABLE_SSH:-no} == yes || -n ${SSH_USERS:-} ]]; then
            command -v sshd >/dev/null || fail "Install openssh-server before configuring SSH."
        fi
        if [[ -n ${SMTP_HOST:-} ]]; then
            required postfix bsd-mailx ca-certificates
            if [[ ${SMTP_SASL:-no} == yes ]]; then required libsasl2-modules; fi
        fi ;;
    *) fail "Usage: $0 {platform|slurm|web|hub|access}" ;;
esac
