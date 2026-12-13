"""Apply the Hub access rules to its sibling dashboard locations on HTTPS 443."""
import ipaddress
import os
from pathlib import Path
import re
import sys

INCLUDE = "include /etc/nginx/lab-server.d/*.conf;"
DISABLED_HUB = "return 404; # MANAGE_HUB=no"


def fail(detail):
    sys.exit(f"{detail} Preserve the current vhost and merge the dashboard include and 443 site ACL before retrying.")


def clean(line):
    return line.partition("#")[0].strip()


def apply(config, candidate):
    wanted = (item for item in map(clean, candidate.read_text().splitlines()) if item and item != INCLUDE)
    expected = next(wanted, None)
    scopes, rendered, servers = [], [], []
    server_acl, location_acl = [], []
    for raw in (config if config.exists() else candidate).read_text().splitlines():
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
    candidate.write_text("\n".join(rendered) + "\n")
    return server_acl, location_acl


def main():
    hub, candidate, portal = map(Path, sys.argv[1:])
    if hub.is_symlink():
        fail(f"Refusing symlinked Hub vhost {hub}.")
    server_acl, location_acl = apply(hub, candidate)
    rules = location_acl or server_acl
    policy = rules[:next((i + 1 for i, rule in enumerate(rules) if rule.endswith(" all;")), len(rules))]
    restricted = policy[-1:] == ["deny all;"] and all(
        not rule.startswith("allow ") or ipaddress.ip_network(rule.split()[1][:-1], strict=False).prefixlen > 0
        for rule in policy[:-1]
    )
    external = os.environ.get("PORTAL_VPN_443_CONFIRMED", "no")
    if external not in {"yes", "no"}:
        sys.exit("PORTAL_VPN_443_CONFIRMED must be yes or no.")
    if not restricted and not Path("/etc/nginx/lab-status-vpn-allow.conf").is_file() and external != "yes":
        sys.exit("TCP 443 requires a restrictive Hub allow/deny ACL or /etc/nginx/lab-status-vpn-allow.conf. "
                 "If an external firewall already limits TCP 443 to the site VPN, set PORTAL_VPN_443_CONFIRMED=yes.")
    # Leave server-level access control inherited. Only a location / override
    # needs to be reproduced in the sibling dashboard locations.
    override = "\n".join("    " + rule for rule in location_acl)
    portal.write_text(portal.read_text().replace("    deny all; # __LAB_HUB_NETWORK_ACL__", override))


if __name__ == "__main__":
    main()
