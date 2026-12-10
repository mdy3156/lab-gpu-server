"""Private Nginx auth_request endpoint and PAM-authenticated Slurm job controls."""
import asyncio
import json
import logging
from pathlib import Path
import pwd
import secrets
import time

import jwt
import pamela
from tornado import httpserver, netutil, web

from slurm_actions import JOB_ID, JobActions, is_admin

BASE = "/status/"
COOKIE = "lab_portal_session"
SESSION_SECONDS = 8 * 3600
SERVICE = "lab-slurm-web"
JWT_KEY = Path("/etc/lab-server/slurm-web-keys/jwt.key")


def compatible_login(name):
    # The native own-job scope compares owner names case-insensitively.
    return (name.isascii() and name == name.lower() and
            not any(entry.pw_name != name and entry.pw_name.lower() == name for entry in pwd.getpwall()))


class PortalHandler(web.RequestHandler):
    dashboard_url = BASE
    log = logging.getLogger(SERVICE)

    def site_host(self):
        return self.settings["host"]

    def set_default_headers(self):
        self.set_header("Cache-Control", "private, no-store")
        self.set_header("X-Frame-Options", "DENY")
        self.set_header("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'")

    def prepare(self):
        if self.request.method == "POST" and self.request.headers.get("Origin") != "https://" + self.site_host():
            raise web.HTTPError(403)

    def get_current_user(self):
        sessions = self.settings["sessions"]
        key = self.get_cookie(COOKIE)
        entry = sessions.get(key)
        if entry:
            name, uid, until = entry
            try:
                if (until > time.monotonic() and pwd.getpwnam(name).pw_uid == uid
                        and compatible_login(name)):
                    return name
            except KeyError:
                pass
            sessions.pop(key, None)
        return None

    @property
    def actor(self):
        return self.current_user

    @property
    def admin_users(self):
        return self.settings["admins"]

    async def verify_password(self, username, password):
        allowed = self.settings["users"]
        if not username or not password or "\0" in username or "\0" in password:
            return False
        if allowed is not None and username not in allowed:
            return False

        def verify():
            try:
                login = pwd.getpwnam(username)
                if login.pw_uid == 0 or login.pw_name != username or not compatible_login(username):
                    return False
                pamela.authenticate(username, password, service=SERVICE)
                pamela.check_account(username, service=SERVICE)
                return True
            except (KeyError, ValueError, pamela.PAMError):
                return False

        # Avoid queuing password checks and blocking session checks behind them.
        slots = self.settings["pam_slots"]
        if slots.locked():
            raise web.HTTPError(429)
        async with slots:
            return await asyncio.to_thread(verify)


class Session(PortalHandler):
    def get(self):
        self.set_status(204 if self.current_user else 401)


class SlurmSession(PortalHandler):
    def get(self):
        if not self.current_user:
            self.set_status(401)
            return
        login = pwd.getpwnam(self.current_user)
        groups = ["lab-portal-user", f"lab-portal-uid-{login.pw_uid}"]
        if is_admin(login, self.admin_users):
            groups.append("lab-portal-admin")
        now = int(time.time())
        token = jwt.encode(
            dict(sub=login.pw_name, groups=groups, aud="slurm-web", iat=now, exp=now + 60),
            self.settings["jwt_key"], algorithm="HS256",
        )
        self.set_header("Authorization", "Bearer " + token)
        self.set_status(204)


class BrowserSession(PortalHandler):
    def get(self):
        if not self.current_user:
            self.set_status(401)
            return
        self.write({"login": self.current_user})


class Login(PortalHandler):
    def get(self):
        self.render("portal.html", logout=False, failed=False)

    async def post(self):
        name = self.get_body_argument("username")
        if not await self.verify_password(name, self.get_body_argument("password", strip=False)):
            self.set_status(403)
            self.render("portal.html", logout=False, failed=True)
            return
        sessions = self.settings["sessions"]
        now = time.monotonic()
        for key in [key for key, entry in sessions.items() if entry[2] <= now]:
            del sessions[key]
        sessions.pop(self.get_cookie(COOKIE), None)
        key = secrets.token_urlsafe(32)
        sessions[key] = (name, pwd.getpwnam(name).pw_uid, now + SESSION_SECONDS)
        self.set_cookie(COOKIE, key, path=BASE, httponly=True, secure=True, samesite="Strict")
        self.redirect(BASE, status=303)


class Logout(PortalHandler):
    def get(self):
        self.render("portal.html", logout=True, failed=False)

    def post(self):
        self.settings["sessions"].pop(self.get_cookie(COOKIE), None)
        self.clear_cookie(COOKIE, path=BASE)
        self.redirect(BASE + "auth/login", status=303)


class Job(JobActions, PortalHandler):
    pass


def application(config, jwt_key):
    return web.Application([
        (r"/session", Session),
        (r"/slurm-session", SlurmSession),
        (BASE + "api/pam/session", BrowserSession),
        (BASE + "auth/login", Login),
        (BASE + "auth/logout", Logout),
        (BASE + rf"manage/({JOB_ID})", Job),
    ], **config, jwt_key=jwt_key, login_url=BASE+"auth/login", xsrf_cookies=True,
        xsrf_cookie_kwargs=dict(path=BASE, secure=True, httponly=True, samesite="Strict"),
        template_path=str(Path(__file__).parent), pam_slots=asyncio.Semaphore(4), sessions={})


async def main():
    config = json.loads(Path("/etc/lab-server/portal.json").read_text())
    jwt_key = JWT_KEY.read_bytes()
    if not jwt_key:
        raise ValueError("Slurm-web signing key is empty")
    app = application(config, jwt_key)
    sock = netutil.bind_unix_socket("/run/lab-portal/auth.sock", mode=0o660)
    httpserver.HTTPServer(app, max_body_size=16*1024).add_socket(sock)
    await asyncio.Event().wait()


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO)
    asyncio.run(main())
