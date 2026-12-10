"""Exercise the local-account guard on native v8 response shapes."""

import importlib.util
from pathlib import Path
import sys
from types import SimpleNamespace

import pytest


def test_exact_owner_and_job_id_reuse(monkeypatch):
    flask = pytest.importorskip("flask")
    app = flask.Flask(__name__)
    app.policy = SimpleNamespace(allowed_user_action=lambda user, action: user.admin)

    public_current = [
        {"user_name": "student", "job_id": 7},
        {"user_name": "Student", "job_id": 8},
        {"user_name": "other", "job_id": 9},
        {"user_name": "student", "job_id": 10},
    ]
    current = [dict(job, user_id=uid) for job, uid in zip(public_current, (1001, 1001, 1002, 1003))]
    past = [{"user": job["user_name"], "job_id": job["job_id"]} for job in public_current[:3]]
    detail = {"user": "student", "user_name": "student", "user_id": 1001, "previous_runs": past}

    @app.before_request
    def simulated_native_jwt():
        flask.request.user = SimpleNamespace(
            login="student", groups=["lab-portal-user", "lab-portal-uid-1001"],
            admin=flask.request.headers.get("X-Test-Admin") == "yes"
        )

    # Match the pinned agent's endpoint names and shapes, after its JWT/RBAC checks.
    app.add_url_rule("/jobs", "jobs", lambda: flask.jsonify(current))
    app.add_url_rule("/jobs/past", "jobs_past", lambda: flask.jsonify(past))
    app.add_url_rule(
        "/job/<int:job_id>", "job",
        lambda job_id: flask.jsonify(detail) if job_id == 7 else (flask.jsonify(description="Missing ID"), 404),
    )
    config = SimpleNamespace(settings_definition=None, site_configuration=None)
    for module, attrs in {
        "slurmweb.apps": {"SlurmwebAppSeed": SimpleNamespace(with_parameters=lambda **_: None)},
        "slurmweb.apps._defaults": {"SlurmwebAppDefaults": SimpleNamespace(AGENT=config)},
        "slurmweb.apps.agent": {"SlurmwebAppAgent": lambda _: app},
    }.items():
        monkeypatch.setitem(sys.modules, module, SimpleNamespace(**attrs))
    spec = importlib.util.spec_from_file_location(
        "lab_agent_wsgi", Path(__file__).resolve().parents[1] / "slurm-web/agent_wsgi.py"
    )
    spec.loader.exec_module(importlib.util.module_from_spec(spec))

    with app.test_client() as client:
        assert client.get("/jobs").json == public_current[:1]
        assert client.get("/jobs/past").json == past[:1]
        assert client.get("/job/7").json == {"user": "student", "previous_runs": past[:1]}
        admin = {"X-Test-Admin": "yes"}
        assert client.get("/jobs", headers=admin).json == public_current
        assert client.get("/jobs/past", headers=admin).json == past
        assert client.get("/job/7", headers=admin).json["previous_runs"] == past
        detail["user"] = "Student"
        detail["user_name"] = "Student"
        peer = client.get("/job/7")
        missing = client.get("/job/98989")
        assert (peer.status_code, peer.data) == (missing.status_code, missing.data)
        assert missing.status_code == 404
        detail["user"] = "student"
        assert client.get("/job/7").status_code == 404
        detail["user_name"], detail["user_id"] = "student", 1003
        assert client.get("/job/7").status_code == 404
        assert client.get("/job/7", headers=admin).status_code == 200
        del detail["user_id"]
        assert client.get("/job/7").status_code == 404
        del detail["user_name"]
        assert client.get("/job/7").status_code == 200  # Accounting-only record
