"""Compatibility with sites that update the Hub before updating their dashboard."""
import hmac
from pathlib import Path

from jupyterhub.auth import PAMAuthenticator
from jupyterhub.handlers.base import BaseHandler
from tornado import web

from slurm_actions import JobActions


class JobControl(JobActions, BaseHandler):
    dashboard_url = "/hub/status/"

    @property
    def actor(self):
        return self.current_user.name

    @property
    def admin_users(self):
        return self.authenticator.admin_users

    async def verify_password(self, username, password):
        return await self.authenticator.authenticate(self, {"username": username, "password": password})

    async def post(self, job_id):
        if not hmac.compare_digest(self.get_body_argument("_xsrf", "").encode(), self.xsrf_token):
            raise web.HTTPError(403)
        return await super().post(job_id)

    def site_host(self):
        # A previous read-only installation also has a three-line web.conf.
        try:
            settings = Path("/etc/lab-server/web.conf").read_text().splitlines()
        except FileNotFoundError:
            settings = []
        if len(settings) != 4 or settings[3] != "hub-job-control-v1":
            raise web.HTTPError(404)
        return settings[0]


class LabPAMAuthenticator(PAMAuthenticator):
    def get_handlers(self, app):
        return super().get_handlers(app) + [(r"/status/manage/([1-9][0-9]{0,9}(?:_[0-9]{1,10})?)", JobControl)]
