"""Exercise the production Nginx snippets against private socket fixtures."""

import http.client
from http.server import BaseHTTPRequestHandler
from pathlib import Path
import shutil
import socket
from socketserver import UnixStreamServer
import subprocess
from threading import Thread
import time

import pytest


ROOT = Path(__file__).resolve().parents[1]


class PrivateApp(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        token = self.headers.get("Authorization")
        cookie = self.headers.get("Cookie", "")
        authorized = "lab_portal_session=student" in cookie
        if self.path == "/slurm-session":
            self.send_response(204 if authorized else 401)
            if authorized:
                self.send_header("Authorization", "Bearer signed-student")
            self.end_headers()
        elif self.server.portal:
            self.send_response(200 if authorized else 401)
            self.end_headers()
            self.wfile.write(self.path.encode())
        else:
            self.send_response(200 if token == "Bearer signed-student" and not cookie else 403)
            self.send_header("Authorization", "Bearer must-not-leak")
            self.end_headers()
            self.wfile.write(self.path.encode())


@pytest.fixture
def status_site(tmp_path):
    nginx = shutil.which("nginx")
    if not nginx:
        pytest.skip("requires nginx with http_auth_request")
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    servers = []
    for name in ("portal", "gateway"):
        server = UnixStreamServer(str(tmp_path / f"{name}.sock"), PrivateApp)
        server.portal = name == "portal"
        Thread(target=server.serve_forever, daemon=True).start()
        servers.append(server)
    hardware = tmp_path / "hardware.json"
    snippets = (ROOT / "nginx/status.conf").read_text().replace("deny all; # __LAB_HUB_NETWORK_ACL__", "allow all;")
    for target, path in {
        "/run/lab-portal/auth.sock": tmp_path / "portal.sock",
        "/run/lab-slurm-web/gateway.sock": tmp_path / "gateway.sock",
        "/run/lab-status/resources/dashboard.json": hardware,
    }.items():
        snippets = snippets.replace(target, str(path))
    conf = tmp_path / "nginx.conf"
    maps = (ROOT / "nginx/slurm-web.conf.template").read_text().replace(
        "__LAB_STATUS_ACL__", "default 0;"
    )
    conf.write_text(f"""
daemon off;
master_process off;
pid {tmp_path}/nginx.pid;
error_log stderr;
events {{}}
http {{
    access_log off;
    client_body_temp_path {tmp_path}/body;
    proxy_temp_path {tmp_path}/proxy;
    fastcgi_temp_path {tmp_path}/fastcgi;
    uwsgi_temp_path {tmp_path}/uwsgi;
    scgi_temp_path {tmp_path}/scgi;
    {maps}
    server {{
        server_name lab.example;
        listen 127.0.0.1:{port};
        {snippets}
        location / {{ return 404; }}
    }}
}}
""")
    process = subprocess.Popen([nginx, "-p", str(tmp_path), "-c", str(conf)])
    try:
        def request(path, *, session=True, method="GET", host="lab.example"):
            connection = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
            try:
                headers = {"Host": host, "Authorization": "Bearer browser-injected-admin"}
                if session:
                    headers["Cookie"] = "lab_portal_session=student; unrelated=other"
                connection.request(method, path, headers=headers)
                response = connection.getresponse()
                return response.status, dict(response.getheaders()), response.read()
            finally:
                connection.close()

        for attempt in range(40):
            try:
                request("/status")
                break
            except ConnectionRefusedError:
                if process.poll() is not None or attempt == 39:
                    raise
                time.sleep(0.05)
        yield request, hardware
    finally:
        process.terminate()
        process.wait(timeout=5)
        for server in servers:
            server.shutdown()
            server.server_close()


def test_only_reviewed_routes_and_server_bearer(status_site):
    request, _ = status_site
    for path in ("/status/", "/status/api/hardware", "/status/auth/login", "/status/manage/123"):
        assert request(path, host="other.example")[0] == 421
    for path in (
        "/", "/config.json", "/assets/index-foo.js", "/logo/slurm-web_horizontal_dark.png",
        "/lab-gpu-server/jobs/past", "/api/clusters", "/api/agents/lab-gpu-server/stats",
        "/api/agents/lab-gpu-server/jobs", "/api/agents/lab-gpu-server/jobs/past?hours=24",
        "/api/agents/lab-gpu-server/job/123", "/api/agents/lab-gpu-server/node/node1",
    ):
        public = "/status" + path
        status, headers, body = request(public)
        assert status == 200, public
        assert body == public.encode()
        assert "Authorization" not in headers
        status, headers, _ = request(public, session=False)
        assert status == 302
        assert headers["Location"] == "https://lab.example/status/auth/login"

    for path in (
        "/api/anonymous", "/api/login", "/api/oidc/login", "/api/version", "/openapi.json",
        "/api/agents/lab-gpu-server/job/123/cancel",
        "/api/agents/lab-gpu-server/job/123/metrics",
        "/api/agents/lab-gpu-server/metrics/jobs", "/api/agents/lab-gpu-server/associations",
        "/api/agents/lab-gpu-server/diag", "/secret", "/hardware/index.html",
        "/assets/subdir/secret.js", "/index.html",
    ):
        assert request("/status" + path)[0] == 404, path
    assert request("/status/api/agents/lab-gpu-server/job/123", method="POST")[0] == 405
    assert request("/_lab_status/status/api/clusters")[0] == 404
    assert request("/status/api/pam/session")[2] == b"/status/api/pam/session"
    assert request("/status/api/storage")[2] == b"/status/api/storage"
    assert request("/status/api/storage", session=False)[0] == 401
    assert request("/status/manage/123")[2] == b"/status/manage/123"


def test_hardware_never_serves_stale_snapshot(status_site):
    request, hardware = status_site
    (hardware.parent / "index.html").write_text("old layout with job names")
    assert request("/status/api/hardware")[0] == 404
    hardware.symlink_to(hardware.parent / "index.html")
    status, _, body = request("/status/api/hardware")
    assert status in {403, 404}
    assert b"old layout with job names" not in body
    hardware.unlink()
    hardware.write_text("shared aggregate only")
    status, headers, body = request("/status/api/hardware")
    assert (status, body) == (200, b"shared aggregate only")
    assert headers["Content-Type"] == "application/json"
    assert "default-src 'none'" in headers["Content-Security-Policy"]
    assert request("/status/api/hardware", session=False)[0] == 302
    assert request("/_lab_status_hardware.json")[0] == 404
