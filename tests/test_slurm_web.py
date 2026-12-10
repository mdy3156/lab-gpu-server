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

    def request(self, path, authorization=None, method="GET"):
        headers = {"Authorization": authorization} if authorization else {}
        req = urllib.request.Request(self.base + path, headers=headers, method=method)
        try:
            with self.browser.open(req, timeout=15) as res:
                return res.status, res.read()
        except urllib.error.HTTPError as error:
            return error.code, error.read()

    def test_authenticated_dashboard(self):
        for path in ("/", "/api/anonymous", "/api/clusters", "/hardware/"):
            self.assertEqual(self.request(path)[0], 302, path)
        login = self.base + "/auth/login"
        self.browser.open(login, timeout=15).close()
        token = next(c.value for c in self.cookies if c.name == "_xsrf")
        data = urllib.parse.urlencode({
            "_xsrf": token, "username": os.environ["LAB_STATUS_TEST_USER"],
            "password": os.environ["LAB_STATUS_TEST_PASSWORD"],
        }).encode()
        with self.assertRaises(urllib.error.HTTPError) as redirect:
            self.browser.open(urllib.request.Request(login, data=data, headers={"Origin": self.base.removesuffix("/status")}), timeout=15)
        self.assertEqual(redirect.exception.code, 303)
        status, html = self.request("/")
        self.assertEqual(status, 200)
        self.assertIn(b'href="/status/hardware/"', html)
        status, result = self.request("/api/anonymous")
        self.assertEqual(status, 200)
        bearer = "Bearer " + json.loads(result)["token"]
        status, result = self.request("/api/clusters", bearer)
        self.assertEqual(status, 200)
        cluster, = json.loads(result)
        self.assertTrue(cluster["permissions"]["actions"])
        self.assertTrue(all(a.startswith("view-") for a in cluster["permissions"]["actions"]))
        jobs = f'/api/agents/{cluster["name"]}/jobs'
        status, result = self.request(jobs, bearer)
        self.assertEqual(status, 200)
        queue = json.loads(result)
        self.assertIsInstance(queue, list)
        if queue:
            job_id = queue[0]["job_id"]
            detail = f'/api/agents/{cluster["name"]}/job/{job_id}'
            status, result = self.request(detail, bearer)
            self.assertEqual(status, 200)
            job = json.loads(result)
            self.assertIn("administrator", job["comment"])
            self.assertIn("time", job)
            self.assertTrue(job.keys().isdisjoint({"script", "submit_line", "command", "environment"}))
        self.assertEqual(self.request(jobs, bearer, method="POST")[0], 405)
        status, html = self.request("/hardware/")
        self.assertEqual(status, 200)
        self.assertIn("CPU・RAM の実使用率".encode(), html)
        self.cookies.clear()
        self.assertEqual(self.request(jobs, bearer)[0], 302)
