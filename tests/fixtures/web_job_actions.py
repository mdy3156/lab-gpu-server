"""Exercise browser writes with disposable PAM users and real held jobs only."""
import re
import subprocess
from pathlib import Path

import requests

origin = "https://localhost"


def login(name, status=303):
    client = requests.Session()
    client.verify = "/etc/ssl/certs/lab.crt"
    url = origin + "/status/auth/login"
    client.get(url).raise_for_status()
    res = client.post(url, data={"username": name, "password": "fixturepass", "_xsrf": client.cookies["_xsrf"]},
                      headers={"Origin": origin}, allow_redirects=False)
    assert res.status_code == status
    return client


def submit(name, title, *options):
    return subprocess.check_output(["runuser", "-u", name, "--", "sbatch", "--parsable", "--chdir=/tmp",
                                    "--hold", *options, "--job-name", title, "--wrap=true"], text=True).strip()


def change(client, job, action, *, password="fixturepass", xsrf=None, name="edited"):
    url = origin + "/status/manage/" + job
    form = client.get(url)
    form.raise_for_status()
    stamp = re.search(r'name="stamp" value="([^"]+)"', form.text)[1]
    return client.post(url, data={"action": action, "stamp": stamp, "name": name,
                                  "password": password, "_xsrf": xsrf or client.cookies["_xsrf"]},
                       headers={"Origin": origin}, allow_redirects=False).status_code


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

student, admin = login("student"), login("labadmin")
own, other = submit("student", "mine"), submit("peer", "theirs")
token = student.get(origin + "/status/api/anonymous").json()["token"]
auth = requests.get(origin + "/status/api/clusters", headers={"Authorization": "Bearer " + token},
                    verify="/etc/ssl/certs/lab.crt", allow_redirects=False)
assert auth.status_code == 302
assert student.head(origin + "/status/manage/" + own).status_code == 204
other_url = origin + "/status/manage/" + other
assert student.get(other_url).status_code == 403
assert student.post(other_url, data={"action": "cancel", "_xsrf": student.cookies["_xsrf"]},
                    headers={"Origin": origin}).status_code == 403
assert change(student, own, "cancel", password="wrong") == 403
assert change(student, own, "cancel", xsrf="wrong") == 403
assert change(student, own, "rename", name="jupyterhub-singleuser") == 400
hub_job = submit("student", "jupyterhub-singleuser")
assert change(student, hub_job, "rename") == 400
assert change(student, hub_job, "cancel") == 303
assert change(student, own, "rename") == 303
assert subprocess.check_output(["squeue", "-h", "-j", own, "-o", "%j"], text=True).strip() == "edited"
assert change(student, own, "cancel") == 303
assert change(admin, other, "cancel") == 303
array = submit("student", "array", "--array=0-1")
assert student.get(origin + "/status/manage/" + array).status_code == 409
assert change(student, array + "_0", "cancel") == 303
assert student.head(origin + "/status/manage/" + array + "_1").status_code == 204
assert change(student, array + "_1", "cancel") == 303
queue = subprocess.check_output(["squeue", "-h", "-o", "%i"], text=True).split()
assert own not in queue and other not in queue
print("PAM owner rename and cancel, cross-owner denial, admin cancel, CSRF and password checks passed")
