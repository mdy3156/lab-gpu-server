"""Private Nginx auth_request endpoint and PAM-authenticated Slurm job controls."""
import asyncio
import json
import logging
import os
from pathlib import Path
import pwd
import secrets
import time

import jwt
import pamela
from tornado import httpserver, netutil, web

import slurm_actions

BASE = "/status/"
COOKIE = "lab_portal_session"
SESSION_SECONDS = 8 * 3600
SERVICE = "lab-slurm-web"
JWT_KEY = Path("/etc/lab-server/slurm-web-keys/jwt.key")


def compatible_login(name):
    # Avoid ambiguous identities when resolving Slurm owner names.
    return (name.isascii() and name == name.lower() and
            not any(entry.pw_name != name and entry.pw_name.lower() == name for entry in pwd.getpwall()))


class PortalHandler(web.RequestHandler):
    log = logging.getLogger(SERVICE)

    def set_default_headers(self):
        self.set_header("Cache-Control", "private, no-store")
        self.set_header("X-Frame-Options", "DENY")
        self.set_header("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'")

    def prepare(self):
        if self.request.method == "POST" and self.request.headers.get("Origin") != "https://" + self.settings["host"]:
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

    async def verify_password(self, username, password):
        if not username or not password or "\0" in username or "\0" in password:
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
        if slurm_actions.is_admin(login):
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


class Hardware(PortalHandler):
    def get(self):
        self.redirect("https://" + self.settings["host"] + BASE + ("" if self.current_user else "auth/login"))


async def personal_storage(login):
    proc = await asyncio.create_subprocess_exec(
        "/usr/bin/python3", "-ISB", str(Path(__file__).with_name("storage.py")),
        user=login.pw_uid, group=login.pw_gid, extra_groups=os.getgrouplist(login.pw_name, login.pw_gid),
        cwd="/", env={}, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
    )
    try:
        out, _ = await asyncio.wait_for(proc.communicate(), 40)
    except asyncio.TimeoutError:
        proc.kill()
        await proc.wait()
        return None
    return json.loads(out) if proc.returncode == 0 else None


class Storage(PortalHandler):
    async def get(self):
        if not self.current_user:
            raise web.HTTPError(401)
        login = pwd.getpwnam(self.current_user)
        if login.pw_uid == 0:
            raise web.HTTPError(403)
        # Share one scan across tabs, keyed only by the authenticated account.
        cache = self.settings["storage"]
        key = (login.pw_uid, login.pw_name)
        expires, task = cache.get(key, (0, None))
        if expires <= time.monotonic():
            task = asyncio.create_task(personal_storage(login))
            cache[key] = (time.monotonic() + 300, task)
        data = await asyncio.shield(task)
        if data is None:
            raise web.HTTPError(503)
        self.write(data)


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


class Job(PortalHandler):
    def target(self, job_id):
        return slurm_actions.get_job(job_id, self.current_user)

    @web.authenticated
    async def head(self, job_id):
        await self.target(job_id)
        self.set_status(204)

    @web.authenticated
    async def get(self, job_id):
        job = await self.target(job_id)
        if self.request.headers.get("Accept") == "application/json":
            self.write(dict(id=job.job_id, name=job.name, owner=job.owner.pw_name, state=job.state,
                            stamp=job.stamp, xsrf=self.xsrf_token.decode()))
            return
        self.render(
            "job_control.html",
            job_id=job.job_id, name=job.name, owner=job.owner.pw_name, state=job.state,
            dashboard_url=BASE, stamp=job.stamp, xsrf=self.xsrf_token.decode(),
            rename=job.state == "PENDING" and job.name != self.settings["lab_hub_job_name"],
        )

    @web.authenticated
    async def post(self, job_id):
        job = await self.target(job_id)
        action = self.get_body_argument("action")
        if action == "cancel":
            # The single-job RPC handles SLUID directly. The bulk --ctld path
            # can report success without signalling the job.
            args = ("/usr/bin/scancel", job.mutation_id)
        elif action == "rename":
            new = self.get_body_argument("name").strip()
            reserved = self.settings["lab_hub_job_name"]
            if job.state != "PENDING" or reserved in (job.name, new) or not 0 < len(new) <= 80 or not new.isprintable():
                raise web.HTTPError(400, "Invalid name or job state")
            if new == job.name:
                raise web.HTTPError(409, reason="The job already has that name.")
            args = ("/usr/bin/scontrol", "update", f"JobId={job.mutation_id}", f"JobName={new}")
        else:
            raise web.HTTPError(400)
        login = self.current_user
        if not await self.verify_password(login, self.get_body_argument("password", strip=False)):
            raise web.HTTPError(403, "PAM authentication failed")
        current = await self.target(job_id)
        if current != job or self.get_body_argument("stamp") != job.stamp:
            raise web.HTTPError(409, "Job changed; reopen the confirmation page")
        await slurm_actions.slurm(*args, owner=job.owner)
        if action == "cancel":
            await slurm_actions.confirm_cancel(job)
        else:
            try:
                renamed = await self.target(job_id)
            except web.HTTPError as err:
                if err.status_code != 404:
                    raise
                raise web.HTTPError(409, reason="Slurm did not confirm the rename.") from err
            if renamed._replace(name=job.name, state=job.state) != job or renamed.name != new:
                raise web.HTTPError(409, reason="Slurm did not confirm the rename.")
        self.log.info("Slurm %s by %s: job=%s owner=%s", action, login, job.job_id, job.owner.pw_name)
        if self.request.headers.get("Accept") == "application/json":
            self.set_status(204)
        else:
            self.redirect(BASE, status=303)


def application(config, jwt_key):
    return web.Application([
        (r"/session", Session),
        (r"/slurm-session", SlurmSession),
        (BASE + "api/pam/session", BrowserSession),
        (BASE + "api/storage", Storage),
        (BASE + "hardware/", Hardware),
        (BASE + "auth/login", Login),
        (BASE + "auth/logout", Logout),
        (BASE + rf"manage/({slurm_actions.JOB_ID})", Job),
    ], **config, jwt_key=jwt_key, login_url=BASE+"auth/login", xsrf_cookies=True,
        xsrf_cookie_kwargs=dict(path=BASE, secure=True, httponly=True, samesite="Strict"),
        template_path=str(Path(__file__).parent), pam_slots=asyncio.Semaphore(4), sessions={}, storage={})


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
