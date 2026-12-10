"""Read-only acceptance check against an installed Slurm-web test instance."""
import base64
import json
import os
import ssl
import unittest
import urllib.error
import urllib.request


@unittest.skipUnless(os.getenv("LAB_STATUS_TEST_URL"), "requires a configured Slurm-web instance")
class SlurmWebTest(unittest.TestCase):
    def request(self, path, authorization=None, method="GET"):
        base = os.environ["LAB_STATUS_TEST_URL"].rstrip("/")
        self.assertTrue(base.startswith("https://"))
        headers = {"Authorization": authorization} if authorization else {}
        req = urllib.request.Request(base + path, headers=headers, method=method)
        context = ssl.create_default_context(cafile=os.environ.get("LAB_STATUS_TEST_CA"))
        try:
            with urllib.request.urlopen(req, context=context, timeout=15) as res:
                return res.status, res.read()
        except urllib.error.HTTPError as error:
            return error.code, error.read()

    def test_authenticated_dashboard(self):
        credentials = f'{os.environ["LAB_STATUS_TEST_USER"]}:{os.environ["LAB_STATUS_TEST_PASSWORD"]}'
        basic = "Basic " + base64.b64encode(credentials.encode()).decode()
        for path in ("/", "/api/anonymous", "/api/clusters", "/hardware/"):
            self.assertEqual(self.request(path)[0], 401, path)
        status, html = self.request("/", basic)
        self.assertEqual(status, 200)
        self.assertIn(b'href="/status/hardware/"', html)
        status, result = self.request("/api/anonymous", basic)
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
        status, html = self.request("/hardware/", basic)
        self.assertEqual(status, 200)
        self.assertIn(b"Live hardware measurements", html)
