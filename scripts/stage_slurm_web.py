"""Build a private Slurm-web and HTTPS candidate before touching live files."""
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import sys
import tomllib

ROOT = Path(__file__).resolve().parents[1]
NGINX = ROOT / "nginx"
WEB = ROOT / "slurm-web"
INCLUDE = "include /etc/nginx/lab-server.d/*.conf;"
DISABLED_HUB = "return 404; # MANAGE_HUB=no"


def fail(detail):
    sys.exit(f"{detail} Preserve the current vhost and merge the dashboard include and 443 site ACL before retrying.")


def clean(line):
    return line.partition("#")[0].strip()


def render_hub(config, candidate):
    wanted = (item for item in map(clean, candidate.splitlines()) if item and item != INCLUDE)
    expected = next(wanted, None)
    scopes, rendered, servers = [], [], []
    server_acl, location_acl = [], []
    for raw in (config.read_text() if config.exists() else candidate).splitlines():
        line = clean(raw)
        if not line:
            rendered.append(raw)
            continue
        if line == INCLUDE and scopes in (["https"], ["https", "root"]):
            continue
        rule = re.fullmatch(r"(allow|deny)\s+(\S+)\s*;", line)
        if rule and scopes in (["https"], ["https", "root"]):
            verb, argument = rule.groups()
            if argument != "all":
                try:
                    ipaddress.ip_network(argument, strict=False)
                except ValueError:
                    fail(f"Unsupported Hub ACL: {line}")
            (location_acl if len(scopes) == 2 else server_acl).append(f"{verb} {argument};")
            rendered.append(raw)
            continue
        if (expected or "").startswith("proxy_pass "):
            if raw.strip() == DISABLED_HUB or line in {
                    "proxy_pass http://localhost:8000;", "proxy_pass http://127.0.0.1:8000;"}:
                raw, line = "        " + expected, expected
            if line == expected and os.getenv("MANAGE_HUB", "yes") == "no":
                # Keep the sibling /status/ routes, never forward other
                # requests to an unverified listener on a shared machine.
                raw = "        " + DISABLED_HUB
        if line != expected:
            fail(f"Customized Hub configuration at {config}.")
        expected = next(wanted, None)
        if line == "location / {":
            rendered.append("    " + INCLUDE)
        rendered.append(raw)
        if line == "server {":
            servers.append(line)
            scopes.append("https" if len(servers) == 2 else "http")
        elif line == "location / {":
            scopes.append("root")
        elif line.endswith("{"):
            scopes.append("map")
        elif line == "}":
            scopes.pop()
    if expected is not None:
        fail(f"Incomplete Hub configuration at {config}.")
    return "\n".join(rendered) + "\n", server_acl, location_acl


def render_routes(server_acl, location_acl, has_allowlist):
    rules = location_acl or server_acl
    policy = rules[:next((i + 1 for i, rule in enumerate(rules) if rule.endswith(" all;")), len(rules))]
    restricted = policy[-1:] == ["deny all;"] and all(
        not rule.startswith("allow ") or ipaddress.ip_network(rule.split()[1][:-1], strict=False).prefixlen > 0
        for rule in policy[:-1]
    )
    external = os.environ.get("PORTAL_VPN_443_CONFIRMED", "no")
    if external not in {"yes", "no"}:
        sys.exit("PORTAL_VPN_443_CONFIRMED must be yes or no.")
    if not restricted and not has_allowlist and external != "yes":
        sys.exit("TCP 443 requires a restrictive Hub allow/deny ACL or /etc/nginx/lab-status-vpn-allow.conf. "
                 "If an external firewall already limits TCP 443 to the site VPN, set PORTAL_VPN_443_CONFIRMED=yes.")
    # Leave server-level access control inherited. Only a location / override
    # needs to be reproduced in the sibling dashboard locations.
    override = "\n".join("    " + rule for rule in location_acl)
    return (NGINX / "status.conf").read_text().replace("    deny all; # __LAB_HUB_NETWORK_ACL__", override)


def render_allowlist(acl):
    if not acl.exists() and not acl.is_symlink():
        return "    default 0;"
    rules = ["    default 1;"]
    for line in map(clean, acl.read_text().splitlines()):
        if not line:
            continue
        if re.fullmatch(r"deny\s+all\s*;", line):
            break
        match = re.fullmatch(r"allow\s+([^\s;]+)\s*;", line)
        try:
            network = ipaddress.ip_network(match[1]) if match else None
        except ValueError:
            network = None
        if network is None or network.prefixlen == 0:
            sys.exit(f"Review the existing dashboard allowlist in {acl}: {line}")
        rules.append(f"    {network} 0;")
    return "\n".join(rules)


def portal_settings(name):
    config = os.getenv("LAB_SERVER_CONFIG") or ROOT / "config/lab-server.toml"
    with open(config, "rb") as src:
        settings = tomllib.load(src)
    hub = settings["jupyterhub"]
    admins = os.environ["PORTAL_ADMINS"].split() if "PORTAL_ADMINS" in os.environ else hub["admin_users"]
    if not isinstance(admins, list) or not all(isinstance(name, str) for name in admins):
        sys.exit("jupyterhub.admin_users must be a list of Linux user names")
    if type(hub["allow_all"]) is not bool:
        sys.exit("jupyterhub.allow_all must be true or false")
    users = os.getenv("PORTAL_USERS", "").split() or None
    if users is None and (hub["authenticator_class"] not in ("pam", "jupyterhub.auth.PAMAuthenticator") or not hub["allow_all"]):
        sys.exit("Set PORTAL_USERS in setup.conf before migrating a restricted or customized Hub login policy.")
    return json.dumps(dict(host=name, users=users, admins=admins, lab_hub_job_name=settings["slurm"]["job_name"])) + "\n"


def stage(dest, hub, upstream, acl):
    name = os.environ["LAB_SERVER_NAME"].lower()
    cert = os.environ["LAB_SERVER_TLS_CERT"]
    key = os.environ["LAB_SERVER_TLS_KEY"]
    if (not re.fullmatch(r"[a-z0-9]([a-z0-9.-]*[a-z0-9])?", name) or cert == key
            or not all(re.fullmatch(r"/[a-zA-Z0-9._/-]+", value) for value in (cert, key))):
        sys.exit("Invalid HTTPS hostname or certificate/key path.")
    if hub.is_symlink():
        fail(f"Refusing symlinked Hub vhost {hub}.")
    template = ((NGINX / "jupyterhub.conf").read_text()
                .replace("__LAB_SERVER_NAME__", name).replace("__LAB_SERVER_TLS_CERT__", cert)
                .replace("__LAB_SERVER_TLS_KEY__", key)
                .replace("proxy_pass http://127.0.0.1:8000;", f"proxy_pass {upstream};"))
    vhost, server_acl, location_acl = render_hub(hub, template)
    routes = render_routes(server_acl, location_acl, acl.is_file())
    maps = (NGINX / "slurm-web.conf.template").read_text().replace("__LAB_STATUS_ACL__", render_allowlist(acl))
    # A previous Nginx worker can also return a login redirect or an ACL denial.
    revision = hashlib.sha256((vhost + routes + maps).encode()).hexdigest()
    files = {
        "hub.conf": vhost,
        "status.conf": routes,
        "lab-slurm-web.conf": maps.replace("__LAB_STATUS_REVISION__", revision),
        "gateway.ini": (WEB / "gateway.ini.template").read_text().replace("__LAB_SERVER_NAME__", name),
        "agent.ini": (WEB / "agent.ini").read_text(),
        "policy.ini": (WEB / "policy.ini").read_text(),
        "portal.json": portal_settings(name),
        "web.conf": f"{name}\n{cert}\n{key}\npam-native-v3\n",
    }
    dest.mkdir(mode=0o700)
    for filename, contents in files.items():
        (dest / filename).write_text(contents)
    return revision


if __name__ == "__main__":
    os.umask(0o077)
    print(stage(Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3], Path("/etc/nginx/lab-status-vpn-allow.conf")))
