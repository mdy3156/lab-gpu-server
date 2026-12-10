"""JupyterHub job confirmation page for the local Slurm controller."""
import asyncio
import grp
import hmac
import os
from pathlib import Path
import pwd
from typing import NamedTuple

from jupyterhub.auth import PAMAuthenticator
from jupyterhub.handlers.base import BaseHandler
from tornado import web
from tornado.template import Loader


templates = Loader(str(Path(__file__).resolve().parent))


async def slurm(*argv, owner=None):
    identity = {}
    if owner is not None:
        identity = dict(user=owner.pw_uid, group=owner.pw_gid,
                        extra_groups=os.getgrouplist(owner.pw_name, owner.pw_gid))
    proc = await asyncio.create_subprocess_exec(
        *argv, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
        cwd="/", env={"PATH": "/usr/bin:/bin", "LC_ALL": "C"}, **identity,
    )
    try:
        out, _ = await asyncio.wait_for(proc.communicate(), 8)
    except asyncio.TimeoutError:
        proc.kill()
        await proc.wait()
        raise web.HTTPError(503, "Slurm did not respond in time")
    if proc.returncode:
        raise web.HTTPError(409, "Slurm could not find or change this job")
    return out.decode(errors="replace").strip()


class ActiveJob(NamedTuple):
    job_id: str
    owner: pwd.struct_passwd
    submitted: str
    state: str
    name: str

    @property
    def stamp(self):
        return f"{self.job_id}/{self.owner.pw_uid}/{self.submitted}"


class JobControl(BaseHandler):
    def site_host(self):
        # A previous read-only installation also has a three-line web.conf.
        try:
            settings = Path("/etc/lab-server/web.conf").read_text().splitlines()
        except FileNotFoundError:
            settings = []
        if len(settings) != 4 or settings[3] != "hub-job-control-v1":
            raise web.HTTPError(404)
        return settings[0]

    async def target(self, job_id):
        actor = self.current_user.name
        record = await slurm("/usr/bin/squeue", "--local", "--array", "--noheader",
                             "--jobs", job_id, "--format=%i|%A|%U|%V|%T|%j")
        fields = record.split("|", 5)
        if len(fields) != 6 or "\n" in record or job_id not in fields[:2]:
            raise web.HTTPError(409, "An active, individually identified job is required")
        canonical, _, uid, submitted, state, name = fields
        try:
            login = pwd.getpwnam(actor)
            owner = pwd.getpwuid(int(uid))
        except (KeyError, ValueError):
            raise web.HTTPError(403)
        admin = actor in self.authenticator.admin_users or grp.getgrnam("sudo").gr_gid in os.getgrouplist(actor, login.pw_gid)
        if login.pw_uid != owner.pw_uid and not admin:
            raise web.HTTPError(403, "Only the job owner or an administrator can change this job")
        return ActiveJob(canonical, owner, submitted, state, name)

    def set_default_headers(self):
        super().set_default_headers()
        self.set_header("Cache-Control", "no-store")
        self.set_header("X-Frame-Options", "DENY")
        self.set_header("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'")

    @web.authenticated
    async def head(self, job_id):
        self.site_host()
        await self.target(job_id)
        self.set_status(204)

    @web.authenticated
    async def get(self, job_id):
        self.site_host()
        job = await self.target(job_id)
        self.finish(templates.load("job_control.html").generate(
            job_id=job.job_id, name=job.name, owner=job.owner.pw_name, state=job.state,
            stamp=job.stamp, xsrf=self.xsrf_token.decode(),
            rename=job.state == "PENDING" and job.name != self.settings["lab_hub_job_name"],
        ))

    @web.authenticated
    async def post(self, job_id):
        host = self.site_host()
        if self.request.headers.get("Origin") != f"https://{host}" or not hmac.compare_digest(
            self.get_body_argument("_xsrf", "").encode(), self.xsrf_token
        ):
            raise web.HTTPError(403)
        job = await self.target(job_id)
        action = self.get_body_argument("action")
        if action == "cancel":
            # Slurm 23.11 can broaden an array-element cancel when --user is supplied.
            args = ("/usr/bin/scancel", job.job_id)
        elif action == "rename":
            new = self.get_body_argument("name").strip()
            reserved = self.settings["lab_hub_job_name"]
            if job.state != "PENDING" or reserved in (job.name, new) or not 0 < len(new) <= 80 or not new.isprintable():
                raise web.HTTPError(400, "Invalid name or job state")
            args = ("/usr/bin/scontrol", "update", f"JobId={job.job_id}", f"JobName={new}")
        else:
            raise web.HTTPError(400)
        login = self.current_user.name
        if not await self.authenticator.authenticate(self, {
            "username": login, "password": self.get_body_argument("password")
        }):
            raise web.HTTPError(403, "PAM authentication failed")
        current = await self.target(job_id)
        if current != job or self.get_body_argument("stamp") != job.stamp:
            raise web.HTTPError(409, "Job changed; reopen the confirmation page")
        await slurm(*args, owner=job.owner)
        self.log.info("Slurm %s by %s: job=%s owner=%s", action, login, job.job_id, job.owner.pw_name)
        self.redirect("/hub/status/", status=303)


class LabPAMAuthenticator(PAMAuthenticator):
    def get_handlers(self, app):
        return super().get_handlers(app) + [(r"/status/manage/([1-9][0-9]{0,9}(?:_[0-9]{1,10})?)", JobControl)]
