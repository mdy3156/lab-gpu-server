"""Shared ownership checks and Slurm job operations."""
import asyncio
import grp
import hashlib
import os
from pathlib import Path
import pwd
import re
from typing import NamedTuple

from tornado import web
from tornado.template import Loader


templates = Loader(str(Path(__file__).resolve().parent))
JOB_ID = r"[1-9][0-9]{0,9}(?:_(?:0|[1-9][0-9]{0,9}))?"
SLUID = re.compile(r"s[0-9A-HJKMNP-TV-Z]{13}")


def is_admin(login, admins):
    if login.pw_name in admins:
        return True
    try:
        sudo_gid = grp.getgrnam("sudo").gr_gid
    except KeyError:
        return False
    return sudo_gid in os.getgrouplist(login.pw_name, login.pw_gid)


async def slurm(*argv, owner=None):
    identity = {}
    if owner is not None:
        identity = dict(user=owner.pw_uid, group=owner.pw_gid,
                        extra_groups=os.getgrouplist(owner.pw_name, owner.pw_gid))
    proc = await asyncio.create_subprocess_exec(
        *argv, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
        cwd="/", env={"PATH": "/usr/bin:/bin", "LC_ALL": "C", "SLURM_BITSTR_LEN": "0"}, **identity,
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
    sluid: str | None = None

    @property
    def stamp(self):
        return hashlib.sha256(repr((self.job_id, self.owner.pw_uid, self.submitted,
                                    self.state, self.name, self.sluid)).encode()).hexdigest()

    @property
    def mutation_id(self):
        # A pending array element can share the parent's SLUID.
        return self.sluid if self.sluid and "_" not in self.job_id else self.job_id


class JobActions:
    async def target(self, job_id):
        login = pwd.getpwnam(self.actor)
        admin = is_admin(login, self.admin_users)
        scope = () if admin else (f"--user={login.pw_uid}",)
        base = ("/usr/bin/squeue", "--local", "--all", "--array", "--noheader",
                "--states=PENDING,RUNNING,SUSPENDED,CONFIGURING,COMPLETING,STOPPED", *scope)
        version = await slurm("/usr/bin/squeue", "--version", owner=login)
        native = version.startswith("slurm 26.11.")
        fields = "%i|%U|%V|%T" + ("|%s" if native else "")
        # Match only Slurm's canonical ID, not an array/heterogeneous parent or raw alias.
        # The scoped first query is independent of the URL ID and contains no job names.
        records = await slurm(*base, f"--format={fields}", owner=login)
        matches = [row for line in records.splitlines() if len(row := line.split("|")) == (5 if native else 4)
                   and row[0] == job_id and (admin or row[1] == str(login.pw_uid))]
        if len(matches) != 1:
            raise web.HTTPError(404)
        try:
            _, uid, submitted, state, *identity = matches[0]
            owner = pwd.getpwuid(int(uid))
            record = await slurm(*base, f"--jobs={job_id}", f"--format={fields}|%j", owner=login)
        except (KeyError, ValueError):
            raise web.HTTPError(404)
        except web.HTTPError as err:
            if err.status_code != 409:
                raise
            raise web.HTTPError(404)
        prefix = "|".join(matches[0]) + "|"
        if not record.startswith(prefix) or len(record.splitlines()) != 1:
            raise web.HTTPError(404)
        sluid = None
        if native:
            sluid, = identity
            if not SLUID.fullmatch(sluid) or sluid == "s" + "0" * 13:
                raise web.HTTPError(404)
        return ActiveJob(job_id, owner, submitted, state, record[len(prefix):], sluid)

    async def confirm_cancel(self, job):
        # Check as the job owner and do not treat a query error as disappearance.
        for attempt in range(5):
            rows = await slurm("/usr/bin/squeue", "--local", "--all", "--array", "--noheader",
                               "--states=all", f"--user={job.owner.pw_uid}", "--format=%i|%T",
                               owner=job.owner)
            prefix = job.job_id + "|"
            states = [row[len(prefix):] for row in rows.splitlines() if row.startswith(prefix)]
            if not states or states == ["CANCELLED"]:
                return
            if attempt < 4:
                await asyncio.sleep(0.25)
        raise web.HTTPError(409, reason="Slurm did not confirm cancellation. Check the job before retrying.")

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
            dashboard_url=self.dashboard_url, stamp=job.stamp, xsrf=self.xsrf_token.decode(),
            rename=job.state == "PENDING" and job.name != self.settings["lab_hub_job_name"],
        ))

    @web.authenticated
    async def post(self, job_id):
        host = self.site_host()
        if self.request.headers.get("Origin") != f"https://{host}":
            raise web.HTTPError(403)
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
        login = self.actor
        if not await self.verify_password(login, self.get_body_argument("password", strip=False)):
            raise web.HTTPError(403, "PAM authentication failed")
        current = await self.target(job_id)
        if current != job or self.get_body_argument("stamp") != job.stamp:
            raise web.HTTPError(409, "Job changed; reopen the confirmation page")
        await slurm(*args, owner=job.owner)
        if action == "cancel":
            await self.confirm_cancel(job)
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
        self.redirect(self.dashboard_url, status=303)
