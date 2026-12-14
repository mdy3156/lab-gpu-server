"""Run the pinned v8 agent with shared job visibility and per-user controls."""

from flask import jsonify, request
from slurmweb.apps import SlurmwebAppSeed
from slurmweb.apps._defaults import SlurmwebAppDefaults
from slurmweb.apps.agent import SlurmwebAppAgent


application = SlurmwebAppAgent(
    SlurmwebAppSeed.with_parameters(
        debug=False,
        log_flags=["ALL"],
        log_component=None,
        debug_flags=[],
        conf_defs=SlurmwebAppDefaults.AGENT.settings_definition,
        conf=SlurmwebAppDefaults.AGENT.site_configuration,
    )
)


def job_not_found():
    response = jsonify(description="Job not found")
    response.status_code = 404
    return response


@application.after_request
def scope_local_job_records(response):
    endpoint = request.endpoint
    if response.status_code != 200 or endpoint not in {"job", "jobs"}:
        return response
    records = response.get_json()
    if endpoint == "job":
        # Never merge controller data with a different owner's old accounting ID.
        live_owner = records.pop("user_name", None)
        live_uid = records.pop("user_id", None)
        if (live_uid is not None or live_owner is not None) and live_owner != records.get("user"):
            return job_not_found()
    else:
        actor = request.user
        for job in records:
            uid = job.pop("user_id", None)
            # UI hint only. The portal rechecks the live owner and sudo group.
            job["can_cancel"] = "lab-portal-admin" in actor.groups or (
                type(uid) is int and f"lab-portal-uid-{uid}" in actor.groups
                and actor.login == job.get("user_name")
            )
    return jsonify(records)
