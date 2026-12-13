"""Verify native v8 job scope and portal writes over HTTPS against disposable Slurm."""
import re
import subprocess
import time
from pathlib import Path

import requests

origin = "https://localhost"
api = origin + "/status/api/agents/lab-gpu-server"
forged = {"Authorization": "Bearer forged", "X-Remote-User": "labadmin"}


def login(name, status=303):
    time.sleep(0.4)  # Respect the shared Nginx portal rate limiter.
    client = requests.Session()
    client.verify = "/etc/ssl/certs/lab.crt"
    url = origin + "/status/auth/login"
    client.get(url).raise_for_status()
    res = client.post(url, data={"username": name, "password": "fixturepass", "_xsrf": client.cookies["_xsrf"]},
                      headers={"Origin": origin}, allow_redirects=False)
    assert res.status_code == status, (name, res.status_code, res.text)
    return client


def submit(name, title, *options):
    return subprocess.check_output(["runuser", "-u", name, "--", "sbatch", "--parsable", "--chdir=/tmp",
                                    "--hold", *options, "--job-name", title, "--wrap=true"], text=True).strip()


def change(client, job, action, *, password="fixturepass", xsrf=None, name="edited", action_origin=origin):
    # Each confirmation uses two requests through the shared portal rate limiter.
    time.sleep(0.4)
    url = origin + "/status/manage/" + job
    form = client.get(url)
    form.raise_for_status()
    stamp = re.search(r'name="stamp" value="([^"]+)"', form.text)[1]
    return client.post(url, data={"action": action, "stamp": stamp, "name": name,
                                  "password": password, "_xsrf": xsrf or client.cookies["_xsrf"]},
                       headers={"Origin": action_origin}, allow_redirects=False).status_code


def get(client, path):
    response = client.get(api + path, headers=forged, allow_redirects=False, timeout=10)
    assert response.status_code == 200, (path, response.status_code, response.text)
    assert "Authorization" not in response.headers
    return response.json()


def get_detail(client, job):
    # The controller can report a newly submitted job before slurmdbd records it.
    for _ in range(20):
        response = client.get(api + f"/job/{job}", headers=forged, timeout=10)
        if response.status_code != 404:
            break
        time.sleep(0.5)
    assert response.status_code == 200, (job, response.status_code, response.text)
    assert "Authorization" not in response.headers
    return response.json()


def wait_for_history_ids(client, expected):
    for _ in range(40):
        records = get(client, "/jobs/past?hours=24")
        ids = {str(job["job_id"]): job["user"] for job in records}
        if expected.keys() <= ids.keys():
            return ids
        time.sleep(0.5)
    raise AssertionError((expected, ids))


# The dedicated service must inherit the local maintenance and expiry policies.
maintenance = Path("/etc/nologin")
assert not maintenance.exists()
try:
    maintenance.touch()
    login("student", 403)
finally:
    maintenance.unlink()
subprocess.run(["chage", "-E", "0", "peer"], check=True)
try:
    login("peer", 403)
finally:
    subprocess.run(["chage", "-E", "-1", "peer"], check=True)

student, admin, former_admin = login("student"), login("labadmin"), login("configuredadmin")
own, other = submit("student", "mine"), submit("peer", "theirs")
auth = requests.get(origin + "/status/api/clusters", headers=forged,
                    verify="/etc/ssl/certs/lab.crt", allow_redirects=False)
assert auth.status_code == 302
profile = student.get(origin + "/status/api/pam/session", headers=forged)
assert profile.json() == {"login": "student"} and "Authorization" not in profile.headers
for suffix in ("api/anonymous", "api/login", "api/users"):
    assert student.get(origin + "/status/" + suffix, allow_redirects=False).status_code == 404
for client, expected in ((student, {own: "student"}),
                         (admin, {own: "student", other: "peer"}),
                         (former_admin, {})):
    queue = {str(job["job_id"]): job["user_name"] for job in get(client, "/jobs")}
    assert queue == expected, (queue, expected)
    for job, owner in expected.items():
        detail = get_detail(client, job)
        assert detail["user"] == owner
        assert detail.keys().isdisjoint({"environment", "script", "submit_line", "command", "working_directory"})
foreign, missing = [student.get(api + f"/job/{job}", headers=forged) for job in (other, "999999")]
assert foreign.status_code == missing.status_code == 404
assert foreign.content == missing.content and b"theirs" not in foreign.content
for client in (student, admin):
    stats = get(client, "/stats")
    assert "resources" in stats
    nodes = get(client, "/nodes")
    assert nodes and all("reason" not in node for node in nodes)
    assert get(client, "/partitions")
assert student.post(api + f"/job/{own}/cancel", allow_redirects=False).status_code == 405

# A case-fold collision must not mint either of the ambiguous PAM identities.
subprocess.run(["useradd", "--badname", "Student"], check=True)
try:
    subprocess.run(["chpasswd"], input="Student:fixturepass\n", text=True, check=True)
    login("Student", 403)
    login("student", 403)
    assert student.get(origin + "/status/api/pam/session").status_code == 401
    assert student.get(api + "/jobs", allow_redirects=False).status_code == 302
finally:
    subprocess.run(["userdel", "Student"], check=True)
student = login("student")
assert student.head(origin + "/status/manage/" + own).status_code == 204
other_url = origin + "/status/manage/" + other
assert student.get(other_url).status_code == 404
assert former_admin.get(other_url).status_code == 404
assert student.post(other_url, data={"action": "cancel", "_xsrf": student.cookies["_xsrf"]},
                    headers={"Origin": origin}).status_code == 404
assert change(student, own, "cancel", password="wrong") == 403
assert change(student, own, "cancel", xsrf="wrong") == 403
assert change(student, own, "cancel", action_origin="https://localhost:8443") == 403
assert change(student, own, "rename", name="jupyterhub-singleuser") == 400
hub_job = submit("student", "jupyterhub-singleuser")
assert change(student, hub_job, "rename") == 400
assert change(student, hub_job, "cancel") == 303
assert change(student, own, "rename") == 303
assert subprocess.check_output(["squeue", "-h", "-j", own, "-o", "%j"], text=True).strip() == "edited"
assert change(student, own, "cancel") == 303
assert change(admin, other, "cancel") == 303
finished = {own: "student", hub_job: "student", other: "peer"}
history = wait_for_history_ids(admin, finished)
assert {job: history[job] for job in finished} == finished
assert get(admin, f"/job/{other}")["user"] == "peer"
assert former_admin.get(api + f"/job/{other}").status_code == 404
history = wait_for_history_ids(student, {own: "student"})
assert history.get(own) == "student" and set(history.values()) == {"student"}
assert other not in history and student.get(api + f"/job/{other}").status_code == 404
array = submit("student", "array", "--array=0-1")
assert student.get(origin + "/status/manage/" + array).status_code == 404
assert change(student, array + "_0", "cancel") == 303
assert student.head(origin + "/status/manage/" + array + "_1").status_code == 204
assert change(student, array + "_1", "cancel") == 303
queue = subprocess.check_output(["squeue", "-h", "-o", "%i"], text=True).split()
assert own not in queue and other not in queue
print("HTTPS v8 queue, history, detail, resource scope and PAM write/case boundaries passed")
