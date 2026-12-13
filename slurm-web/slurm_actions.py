"""Ownership checks and Slurm operations for the PAM portal."""
import asyncio
import grp
import hashlib
import os
import pwd
import re
from typing import NamedTuple

from tornado import web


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


async def slurm(*argv, owner):
    proc = await asyncio.create_subprocess_exec(
        *argv, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
        user=owner.pw_uid, group=owner.pw_gid, extra_groups=os.getgrouplist(owner.pw_name, owner.pw_gid),
        cwd="/", env={"PATH": "/usr/bin:/bin", "LC_ALL": "C", "SLURM_BITSTR_LEN": "0"},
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
    sluid: str

    @property
    def stamp(self):
        return hashlib.sha256(repr((self.job_id, self.owner.pw_uid, self.submitted,
                                    self.state, self.name, self.sluid)).encode()).hexdigest()

    @property
    def mutation_id(self):
        # A pending array element can share the parent's SLUID.
        return self.job_id if "_" in self.job_id else self.sluid


async def get_job(job_id, username, admins):
    login = pwd.getpwnam(username)
    admin = is_admin(login, admins)
    scope = () if admin else (f"--user={login.pw_uid}",)
    base = ("/usr/bin/squeue", "--local", "--all", "--array", "--noheader",
            "--states=PENDING,RUNNING,SUSPENDED,CONFIGURING,COMPLETING,STOPPED", *scope)
    fields = "%i|%U|%V|%T|%s"
    # Match only Slurm's canonical ID, not an array/heterogeneous parent or raw alias.
    # The scoped first query is independent of the URL ID and contains no job names.
    records = await slurm(*base, f"--format={fields}", owner=login)
    matches = [row for line in records.splitlines() if len(row := line.split("|")) == 5
               and row[0] == job_id and (admin or row[1] == str(login.pw_uid))]
    if len(matches) != 1:
        raise web.HTTPError(404)
    _, uid, submitted, state, sluid = matches[0]
    if not SLUID.fullmatch(sluid) or sluid == "s" + "0" * 13:
        raise web.HTTPError(404)
    try:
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
    return ActiveJob(job_id, owner, submitted, state, record[len(prefix):], sluid)


async def confirm_cancel(job):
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
