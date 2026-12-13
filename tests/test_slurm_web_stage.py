import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from stage_slurm_web import stage


class SlurmWebStageTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        self.dest = root / "candidate"
        self.hub = root / "hub.conf"
        self.acl = root / "allow.conf"
        env = patch.dict(os.environ, clear=True, LAB_SERVER_NAME="lab.example.edu",
                         LAB_SERVER_TLS_CERT="/etc/ssl/test/fullchain.pem",
                         LAB_SERVER_TLS_KEY="/etc/ssl/test/privkey.pem",
                         PORTAL_VPN_443_CONFIRMED="yes")
        env.start()
        self.addCleanup(env.stop)

    def render(self, name="candidate"):
        return stage(self.dest.with_name(name), self.hub, "http://127.0.0.1:8000", self.acl)

    def test_render_without_overwriting_existing_candidate(self):
        os.environ.update(PORTAL_ADMINS="admin", PORTAL_USERS="admin student")
        revision = self.render()
        self.assertIn("https://lab.example.edu/status", (self.dest / "gateway.ini").read_text())
        portal = json.loads((self.dest / "portal.json").read_text())
        self.assertEqual(portal["admins"], ["admin"])
        self.assertEqual(portal["users"], ["admin", "student"])
        vhost = (self.dest / "lab-slurm-web.conf").read_text()
        self.assertIn("map $uri $lab_status_gateway_allowed", vhost)
        self.assertNotIn("$http_authorization", vhost)
        self.assertNotIn("listen ", vhost)
        self.assertIn(revision, vhost)
        routes = (self.dest / "status.conf").read_text()
        self.assertIn("location ^~ /status/", routes)
        self.assertIn("location ^~ /hub/status/", routes)
        self.assertNotIn("8443", routes)
        self.assertIn("proxy_pass http://unix:/run/lab-slurm-web/gateway.sock:", routes)
        self.assertNotIn("__LAB_STATUS_ACL__", vhost)
        (self.dest / "policy.ini").write_text("local policy")
        with self.assertRaises(FileExistsError):
            self.render()
        self.assertEqual((self.dest / "policy.ini").read_text(), "local policy")

    def test_web_only_requires_network_restriction(self):
        os.environ.update(MANAGE_HUB="no", PORTAL_VPN_443_CONFIRMED="no")
        with self.assertRaisesRegex(SystemExit, "TCP 443"):
            self.render()
        self.acl.write_text("allow 0.0.0.0/0;\n")
        with self.assertRaisesRegex(SystemExit, "allowlist"):
            self.render()
        self.acl.write_text("allow 192.0.2.0/24;\ndeny all;\n")
        revision = self.render()
        self.assertNotIn("proxy_pass", (self.dest / "hub.conf").read_text())
        self.assertIn("default 1;", (self.dest / "lab-slurm-web.conf").read_text())
        self.acl.write_text("allow 192.0.2.1;\n")
        self.assertNotEqual(revision, self.render("updated"))

    def test_restricted_hub_needs_explicit_portal_users(self):
        config = self.hub.with_name("lab-server.toml")
        config.write_text("""[jupyterhub]
authenticator_class = "pam"
allow_all = false
admin_users = ["admin"]
[slurm]
job_name = "hub"
""")
        os.environ["LAB_SERVER_CONFIG"] = str(config)
        with self.assertRaisesRegex(SystemExit, "PORTAL_USERS"):
            self.render()
        self.assertFalse(self.dest.exists())
        os.environ["PORTAL_USERS"] = "admin"
        self.render()
        portal = json.loads((self.dest / "portal.json").read_text())
        self.assertEqual(portal["admins"], ["admin"])
        self.assertEqual(portal["users"], ["admin"])
        self.assertEqual(portal["lab_hub_job_name"], "hub")
