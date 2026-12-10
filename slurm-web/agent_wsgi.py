"""Run the pinned v8 agent with exact local-account ownership checks."""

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
    if endpoint == "job" and response.status_code == 404:
        # Missing IDs and IDs outside the native RBAC scope must look the same.
        return job_not_found()
    if response.status_code != 200 or endpoint not in {"job", "jobs", "jobs_past"}:
        return response
    actor = request.user
    action = "jobs-past-view" if endpoint == "jobs_past" else "jobs-view"
    broad = application.policy.allowed_user_action(actor, action)
    records = response.get_json()

    def owns_live_uid(uid):
        return type(uid) is int and f"lab-portal-uid-{uid}" in actor.groups

    if endpoint == "job":
        owner = records.get("user")
        live_uid = records.pop("user_id", None)
        # v8 combines accounting and controller data by numeric ID, even after reuse.
        live_owner = records.pop("user_name", None)
        if live_uid is not None or live_owner is not None:
            if live_owner != owner or (not broad and not owns_live_uid(live_uid)):
                return job_not_found()
        if not broad and owner != actor.login:
            return job_not_found()
        if not broad:
            records["previous_runs"] = [
                run for run in records.get("previous_runs", []) if run.get("user") == actor.login
            ]
    elif endpoint == "jobs":
        if not broad:
            records = [job for job in records
                       if job.get("user_name") == actor.login and owns_live_uid(job.get("user_id"))]
        for job in records:
            job.pop("user_id", None)
    elif not broad:
        # SlurmDBD's REST JOB schema exports a resolved name, not its stored UID.
        # Do not reassign historical Linux identities at sites exposing job history.
        records = [job for job in records if job.get("user") == actor.login]
    return jsonify(records)
