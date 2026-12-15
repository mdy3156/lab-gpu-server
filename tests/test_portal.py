import pwd
import re
import sys
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch
from urllib.parse import urlencode

import jwt
from tornado.testing import AsyncHTTPTestCase

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "slurm-web"))
import portal
import slurm_actions
import storage

KEY = b"test key that is not used outside this process"
STUDENT, PEER, ADMIN, SUDO = [
    pwd.struct_passwd((name, "x", uid, uid, "", "/", "/bin/sh"))
    for uid, name in enumerate(("student", "peer", "admin", "sudoer"), 1001)
]


class PortalTest(AsyncHTTPTestCase):
    def get_app(self):
        app = portal.application({"host": "localhost", "admins": ["sudoer"],
                                  "lab_hub_job_name": "jupyterhub-singleuser"}, KEY)
        self.users = {user.pw_name: user for user in (STUDENT, PEER, ADMIN, SUDO)}
        for name, user in self.users.items():
            app.settings["sessions"][name] = (name, user.pw_uid, time.monotonic() + 60)
        for target, kw in (
            ("pwd.getpwnam", {"side_effect": self.users.__getitem__}),
            ("pwd.getpwall", {"side_effect": lambda: list(self.users.values())}),
            ("pwd.getpwuid", {"side_effect": {u.pw_uid: u for u in self.users.values()}.__getitem__}),
            ("grp.getgrnam", {"return_value": SimpleNamespace(gr_gid=27)}),
            ("os.getgrouplist", {"side_effect": lambda user, gid: [gid, 27] if user == "admin" else [gid]}),
        ):
            patcher = patch(target, **kw)
            patcher.start()
            self.addCleanup(patcher.stop)
        return app

    def request(self, path, user="student", method="GET"):
        # The portal must ignore caller-controlled authentication headers.
        return self.fetch(path, method=method, follow_redirects=False, headers={
            "Cookie": f"{portal.COOKIE}={user}", "Authorization": "Bearer forged",
            "X-Remote-User": "admin",
        })

    def test_private_token_and_public_session(self):
        for user, groups in (
            ("student", ["lab-portal-user", "lab-portal-uid-1001"]),
            ("admin", ["lab-portal-user", "lab-portal-uid-1003", "lab-portal-admin"]),
            ("sudoer", ["lab-portal-user", "lab-portal-uid-1004"]),
        ):
            private = self.request("/slurm-session", user)
            self.assertEqual(private.code, 204)
            self.assertEqual(private.body, b"")
            token = private.headers["Authorization"].removeprefix("Bearer ")
            claims = jwt.decode(token, KEY, algorithms=["HS256"], audience="slurm-web")
            self.assertEqual((claims["sub"], claims["groups"]), (user, groups))
            self.assertEqual(claims["exp"] - claims["iat"], 60)
            public = self.request("/status/api/pam/session", user)
            self.assertEqual(public.code, 200)
            self.assertEqual(portal.json.loads(public.body), {"login": user})
            self.assertNotIn("Authorization", public.headers)
        for path in ("/slurm-session", "/status/api/pam/session"):
            self.assertEqual(self.request(path, "missing").code, 401)

    def test_only_personal_storage_even_for_admin(self):
        async def usage(login):
            return {"scope": "home", "limit": "unset", "used": login.pw_uid}

        with patch.object(portal, "personal_storage", side_effect=usage) as collect:
            for user in (STUDENT, ADMIN, STUDENT):
                response = self.request("/status/api/storage?user=peer", user.pw_name)
                self.assertEqual(portal.json.loads(response.body)["used"], user.pw_uid)
                self.assertIn("no-store", response.headers["Cache-Control"])
            self.assertEqual(collect.await_count, 2)
            self.assertEqual(self.request("/status/api/storage", "missing").code, 401)

    def test_modal_requires_authorized_target(self):
        job = slurm_actions.ActiveJob("15", STUDENT, "now", "RUNNING", "lab", "s0000000000001")
        with patch.object(slurm_actions, "get_job", new=AsyncMock(return_value=job)) as lookup:
            response = self.fetch("/status/manage/15", headers={
                "Cookie": f"{portal.COOKIE}=student", "Accept": "application/json",
            })
            data = portal.json.loads(response.body)
            self.assertEqual((data["owner"], data["stamp"]), ("student", job.stamp))
            self.assertTrue(data["xsrf"])
            lookup.assert_awaited_once_with("15", "student")

    def test_case_collision_invalidates_session(self):
        self.users["Student"] = pwd.struct_passwd(("Student", "x", 4444, 4444, "", "/", "/bin/sh"))
        self.assertEqual(self.request("/slurm-session").code, 401)

    def test_direct_detail_scope_exactness_and_escaping(self):
        own = "21|1001|2026-01-01T00:00:00|PENDING|s0000000000001"
        peer = "22|1002|2026-01-01T00:00:00|RUNNING|s0000000000002"
        task = "23_0|1001|2026-01-01T00:00:00|PENDING|s0000000000001"
        ambiguous = "24|1001|2026-01-01T00:00:00|PENDING|s0000000000001"
        rows = {21: own, 22: peer, "23_0": task,
                25: own.replace("21|", "25|").rsplit("|", 1)[0],
                26: own.replace("21|", "26|")[:-1] + "0"}

        async def run(*args, owner):
            job_id = next((arg.split("=")[1] for arg in args if arg.startswith("--jobs=")), "")
            if job_id:
                key = int(job_id) if job_id.isdecimal() else job_id
                return rows[key] + "|<script> | title"
            return "\n".join((*rows.values(), ambiguous, ambiguous))

        with patch.object(slurm_actions, "slurm", new=AsyncMock(side_effect=run)) as run_mock:
            missing = self.request("/status/manage/99")
            for job_id in ("22", "23", "24", "25", "26"):
                denied = self.request(f"/status/manage/{job_id}")
                self.assertEqual((denied.code, denied.body), (404, missing.body))
                self.assertEqual(self.request(f"/status/manage/{job_id}", method="HEAD").code, 404)
            for call in run_mock.call_args_list:
                self.assertNotIn("--jobs=", " ".join(call.args))
                self.assertIn("--user=1001", call.args)
                self.assertEqual(call.kwargs["owner"], STUDENT)
            response = self.request("/status/manage/21")
            self.assertEqual(response.code, 200)
            self.assertIn("no-store", response.headers["Cache-Control"])
            self.assertEqual(response.headers["X-Frame-Options"], "DENY")
            self.assertIn("base-uri 'none'", response.headers["Content-Security-Policy"])
            self.assertIn(b"&lt;script&gt; | title", response.body)
            self.assertNotIn(b"<script>", response.body)
            self.assertEqual(self.request("/status/manage/23_0", method="HEAD").code, 204)
            self.assertEqual(self.request("/status/manage/22", "sudoer").code, 404)
            self.assertEqual(self.request("/status/manage/22", "admin").code, 200)
            self.assertNotIn("--user=1003", run_mock.call_args.args)
            self.assertEqual(run_mock.call_args.kwargs["owner"], ADMIN)

    def test_cancel_uses_exact_task_and_job_owner_after_recheck(self):
        for selector, tail, expected in (
            ("23_0", "|s0000000000001", ("23_0",)),
            ("25", "|s0000000000003", ("s0000000000003",)),
        ):
            with self.subTest(selector=selector, tail=tail):
                self.check_cancel(selector, tail, expected)

    def check_cancel(self, selector, tail, expected):
        row = f"{selector}|1002|2026-01-01T00:00:00|PENDING{tail}"
        cancel_state = "PENDING"

        async def run(*args, owner):
            if args[0] == "/usr/bin/scancel":
                return ""
            if "--states=all" in args:
                return f"{selector}|{cancel_state}"
            return row + "|held task" if any(arg.startswith("--jobs=") for arg in args) else row

        path = "/status/manage/" + selector
        with (patch.object(slurm_actions, "slurm", new=AsyncMock(side_effect=run)) as run_mock,
              patch.object(portal.PortalHandler, "verify_password", new=AsyncMock(return_value=True)) as pam,
              patch.object(slurm_actions.asyncio, "sleep", new=AsyncMock())):
            confirmation = self.request(path, "admin")
            xsrf = re.search(rb'name="_xsrf" value="([^"]+)', confirmation.body)[1].decode()
            stamp = re.search(rb'name="stamp" value="([^"]+)', confirmation.body)[1].decode()
            xsrf_cookie = confirmation.headers["Set-Cookie"].split(";", 1)[0]

            def cancel(token, user, origin="https://localhost", accept="text/html"):
                return self.fetch(path, method="POST", follow_redirects=False, headers={
                    "Cookie": f"{portal.COOKIE}={user}; {xsrf_cookie}", "Origin": origin, "Accept": accept,
                }, body=urlencode({"_xsrf": xsrf, "stamp": token, "password": "pw", "action": "cancel"}))

            self.assertEqual(cancel(stamp, "admin", "https://other.invalid").code, 403)
            pam.assert_not_called()
            self.assertEqual(cancel(stamp, "student").code, 404)
            self.assertEqual(cancel("stale", "admin").code, 409)
            original = row

            async def change_after_auth(*_):
                nonlocal row
                row = row.replace(tail.split("|")[1], "s0000000000009")
                return True

            pam.side_effect = change_after_auth
            self.assertEqual(cancel(stamp, "admin").code, 409)
            pam.side_effect = None
            row = original
            self.assertFalse(any(call.args[0] == "/usr/bin/scancel" for call in run_mock.call_args_list))
            refused = cancel(stamp, "admin")
            self.assertEqual(refused.code, 409)
            self.assertIn(b"Slurm did not confirm cancellation", refused.body)
            cancel_state = "CANCELLED"
            self.assertEqual(cancel(stamp, "admin").code, 303)
            self.assertEqual(cancel(stamp, "admin", accept="application/json").code, 204)
            mutation = next(call for call in reversed(run_mock.call_args_list) if call.args[0] == "/usr/bin/scancel")
            self.assertEqual(mutation.args, ("/usr/bin/scancel", *expected))
            self.assertEqual(mutation.kwargs["owner"], PEER)


def test_home_blocks_and_quota(tmp_path, monkeypatch):
    import os
    monkeypatch.chdir(tmp_path)
    sample = tmp_path / "sample"
    sample.write_bytes(b"x" * 8192)
    (tmp_path / "second").hardlink_to(sample)
    (tmp_path / "link").symlink_to("/etc")
    blocks = tmp_path.stat().st_blocks + sample.stat().st_blocks
    assert storage.owned_bytes(os.getuid(), tmp_path.stat().st_dev) == 512 * blocks
    assert storage.owned_bytes(os.getuid() + 1, tmp_path.stat().st_dev) == 0

    def quota(number, fd, command, uid, data):
        data[0], data[1], data[2], data[8] = 4096, 2048, 1234, 3
        return 0

    monkeypatch.setattr(storage.ctypes, "CDLL", lambda *a, **kw: SimpleNamespace(syscall=quota))
    assert storage.user_quota(1, 1)[0] == dict(used=1234, hard=4194304, soft=2097152, scope="quota")


def test_personal_data_quota():
    with patch.object(storage.os, "open", return_value=123) as opened, \
         patch.object(storage.os, "fstat", return_value=SimpleNamespace(st_dev=3)), \
         patch.object(storage.os, "stat", return_value=SimpleNamespace(st_dev=1)), \
         patch.object(storage.os, "close") as close, \
         patch.object(storage, "user_quota", return_value=({"used": 123, "hard": 2**40}, None)) as query:
        assert storage.data_quota(1001, 3) is None
        query.assert_not_called()
        assert storage.data_quota(1001, 2) == {"used": 123, "hard": 2**40}
        query.assert_called_once_with(123, 1001)
        assert opened.call_args.args[0] == "/data1"
        assert close.call_count == 2
        opened.side_effect = FileNotFoundError
        assert storage.data_quota(1001, 2) is None


if __name__ == "__main__":
    unittest.main()
