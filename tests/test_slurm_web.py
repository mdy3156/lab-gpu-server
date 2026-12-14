"""Read-only acceptance check against an installed Slurm-web test instance."""
import http.cookiejar
import json
import os
import ssl
import unittest
import urllib.error
import urllib.parse
import urllib.request


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


@unittest.skipUnless(os.getenv("LAB_STATUS_TEST_URL"), "requires a configured Slurm-web instance")
class SlurmWebTest(unittest.TestCase):
    def setUp(self):
        self.base = os.environ["LAB_STATUS_TEST_URL"].rstrip("/")
        self.assertTrue(self.base.startswith("https://") and self.base.endswith("/status"))
        self.cookies = http.cookiejar.CookieJar()
        context = ssl.create_default_context(cafile=os.environ.get("LAB_STATUS_TEST_CA"))
        self.browser = urllib.request.build_opener(
            NoRedirect(), urllib.request.HTTPCookieProcessor(self.cookies),
            urllib.request.HTTPSHandler(context=context),
        )

    def request(self, path, method="GET"):
        req = urllib.request.Request(self.base + path, headers={"Authorization": "Bearer forged"}, method=method)
        try:
            with self.browser.open(req, timeout=15) as res:
                self.assertNotIn("Authorization", res.headers)
                return res.status, res.read()
        except urllib.error.HTTPError as error:
            with error:
                return error.code, error.read()

    def test_authenticated_dashboard(self):
        for path in ("/", "/api/clusters", "/hardware/"):
            self.assertEqual(self.request(path)[0], 302, path)
        self.assertEqual(self.request("/api/pam/session")[0], 401)
        login = self.base + "/auth/login"
        self.browser.open(login, timeout=15).close()
        token = next(c.value for c in self.cookies if c.name == "_xsrf")
        data = urllib.parse.urlencode({
            "_xsrf": token, "username": os.environ["LAB_STATUS_TEST_USER"],
            "password": os.environ["LAB_STATUS_TEST_PASSWORD"],
        }).encode()
        with self.assertRaises(urllib.error.HTTPError) as redirect:
            self.browser.open(urllib.request.Request(login, data=data, headers={"Origin": self.base.removesuffix("/status")}), timeout=15)
        with redirect.exception as response:
            self.assertEqual(response.code, 303)
        status, html = self.request("/")
        self.assertEqual(status, 200)
        self.assertNotIn(b'href="/status/hardware/"', html)
        status, result = self.request("/api/pam/session")
        self.assertEqual(status, 200)
        user = os.environ["LAB_STATUS_TEST_USER"]
        self.assertEqual(json.loads(result), {"login": user})
        self.assertEqual(self.request("/api/anonymous")[0], 404)
        status, result = self.request("/api/clusters")
        self.assertEqual(status, 200)
        cluster, = json.loads(result)
        self.assertTrue(cluster["permissions"]["actions"])
        actions = set(cluster["permissions"]["actions"])
        self.assertTrue(actions.isdisjoint({"jobs-cancel", "jobs-hold", "jobs-own-cancel", "jobs-own-hold"}))
        agent = f'/api/agents/{cluster["name"]}'
        jobs = agent + "/jobs"
        status, result = self.request(jobs)
        self.assertEqual(status, 200)
        queue = json.loads(result)
        self.assertIsInstance(queue, list)
        self.assertIn("jobs-view", actions)
        status, result = self.request(jobs + "/past?hours=24")
        self.assertEqual(status, 200)
        history = json.loads(result)
        self.assertIsInstance(history, list)
        self.assertIn("jobs-past-view", actions)
        if queue:
            job_id = queue[0]["job_id"]
            detail = f'{agent}/job/{job_id}'
            status, result = self.request(detail)
            self.assertEqual(status, 200)
            job = json.loads(result)
            self.assertEqual(job["user"], queue[0]["user_name"])
            self.assertTrue(job.keys().isdisjoint({"script", "submit_line", "command", "environment", "working_directory"}))
        self.assertEqual(self.request(jobs, method="POST")[0], 405)
        for resource in ("stats", "nodes", "partitions"):
            self.assertEqual(self.request(f"{agent}/{resource}")[0], 200)
        self.assertEqual(self.request("/hardware/")[0], 302)
        for path, field in (("/api/hardware", "gpus"), ("/api/storage", "used")):
            status, body = self.request(path)
            self.assertEqual(status, 200, path)
            self.assertIn(field, json.loads(body))
        self.cookies.clear()
        self.assertEqual(self.request(jobs)[0], 302)
