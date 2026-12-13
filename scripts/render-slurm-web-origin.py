"""Copy a stock Hub's effective literal ACL into the separate dashboard vhost."""
import errno
import ipaddress
import os
from pathlib import Path
import re
import socket
import sys

INCLUDE = "include /etc/nginx/lab-server.d/*.conf;"
DISABLED_HUB = "return 404; # MANAGE_HUB=no"


def fail(detail):
    sys.exit(f"{detail} Preserve the current vhost and merge the 443 redirect include and 8443 site ACL before retrying.")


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
                # Keep the nested /status/ redirects, never forward other
                # requests to an unverified listener on a shared machine.
                raw = "        " + DISABLED_HUB
        if line != expected:
            fail(f"Customized Hub configuration at {config}.")
        expected = next(wanted, None)
        rendered.append(raw)
        if line == "server {":
            servers.append(line)
            scopes.append("https" if len(servers) == 2 else "http")
        elif line == "location / {":
            scopes.append("root")
            rendered.append("        " + INCLUDE)
        elif line.endswith("{"):
            scopes.append("map")
        elif line == "}":
            scopes.pop()
    if expected is not None:
        fail(f"Incomplete Hub configuration at {config}.")
    candidate.write_text("\n".join(rendered) + "\n")
    return location_acl or server_acl


def check_listener(dump, managed):
    found = False
    sections = re.split(r"(?m)^# configuration file (.+):[ \t]*$", dump)[1:]
    for config, content in zip(sections[::2], sections[1::2]):
        content = re.sub(r"(?m)#.*$", "", content)
        for address in re.findall(r"(?:^|[;{}])\s*listen\s+[\x22\x27]?([^\s;\x22\x27]+)", content):
            if address == "8443" or address.endswith(":8443"):
                if config != managed:
                    fail(f"TCP 8443 is already configured in {config}.")
                found = True
    if not found:
        for family, address in ((socket.AF_INET, "0.0.0.0"), (socket.AF_INET6, "::")):
            try:
                with socket.socket(family) as sock:
                    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                    sock.bind((address, 8443))
            except OSError as err:
                if err.errno != errno.EAFNOSUPPORT:
                    fail(f"TCP 8443 is unavailable ({err}).")


def main():
    hub, candidate, portal, dump, managed = map(Path, sys.argv[1:])
    if hub.is_symlink():
        fail(f"Refusing symlinked Hub vhost {hub}.")
    check_listener(dump.read_text(), str(managed))
    rules = apply(hub, candidate)
    policy = rules[:next((i + 1 for i, rule in enumerate(rules) if rule.endswith(" all;")), len(rules))]
    restricted = policy[-1:] == ["deny all;"] and all(
        not rule.startswith("allow ") or ipaddress.ip_network(rule.split()[1][:-1], strict=False).prefixlen > 0
        for rule in policy[:-1]
    )
    external = os.environ.get("PORTAL_VPN_8443_CONFIRMED", "no")
    if external not in {"yes", "no"}:
        sys.exit("PORTAL_VPN_8443_CONFIRMED must be yes or no.")
    if not restricted and not Path("/etc/nginx/lab-status-vpn-allow.conf").is_file() and external != "yes":
        sys.exit("TCP 8443 requires a restrictive Hub allow/deny ACL or /etc/nginx/lab-status-vpn-allow.conf. "
                 "If an external firewall already limits TCP 8443 to the site VPN, set PORTAL_VPN_8443_CONFIRMED=yes.")
    portal.write_text(portal.read_text().replace("    deny all; # __LAB_HUB_NETWORK_ACL__", "\n".join("    " + rule for rule in rules)))


if __name__ == "__main__":
    main()
