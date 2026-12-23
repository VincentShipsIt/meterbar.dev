#!/usr/bin/env python3
"""Re-run jobs that GitHub never gave a runner, and nothing else.

A starved job ends `cancelled` with no steps and no runner, about 15 minutes
after it queued. That says nothing about the code, so the run may be retried.
Any job that did run and failed is a real result and is left alone.

    rerun-starved-jobs.py watch   Re-run RUN_ID, at most twice, 15 minutes apart.
    rerun-starved-jobs.py report  Print the starved jobs of the current run, one per line.
"""

import json
import os
import subprocess
import sys
import time

MAX_ATTEMPTS = 3
RETRY_DELAY_SECONDS = 15 * 60
POLL_SECONDS = 60
NOT_ACQUIRED = "not acquired by Runner"
# This ci.yml step only repeats the result of the jobs before it.
PREREQUISITE_STEP = "Require tests and lint"
PASSING = {"success", "skipped", "neutral"}


def gh(path, *arguments):
    result = subprocess.run(
        ["gh", "api", f"repos/{os.environ['REPOSITORY']}/{path}", *arguments],
        check=True, capture_output=True, text=True,
    )
    return json.loads(result.stdout) if result.stdout.strip() else None


def attempt_jobs(run_id, attempt):
    pages = gh(f"actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100", "--paginate", "--slurp")
    return [job for page in pages for job in page["jobs"]]


def is_starved(job):
    if job["conclusion"] != "cancelled" or job.get("steps") or job.get("runner_name"):
        return False
    # A cancelled run also leaves jobs without steps, so the annotation decides.
    annotations = gh(f"check-runs/{job['id']}/annotations") or []
    return any(NOT_ACQUIRED in (note.get("message") or "") for note in annotations)


def repeats_a_prerequisite(job):
    failed = [step["name"] for step in job.get("steps") or [] if step["conclusion"] == "failure"]
    return job["conclusion"] == "failure" and failed == [PREREQUISITE_STEP]


def starved_jobs(jobs):
    """The starved jobs, or none when any other job failed for its own reasons."""
    unsuccessful = [job for job in jobs if job["conclusion"] and job["conclusion"] not in PASSING]
    starved = [job for job in unsuccessful if is_starved(job)]
    others = [job for job in unsuccessful if job not in starved]
    return starved if all(repeats_a_prerequisite(job) for job in others) else []


def is_current(run):
    """Whether this is still the run that counts.

    Pull requests and the nightly cancel older runs in their concurrency group,
    so re-running an outdated one would cancel the run that replaced it.
    """
    if run["event"] == "push":
        return True
    newest = gh(
        f"actions/workflows/{run['workflow_id']}/runs", "--method", "GET",
        "-f", f"branch={run['head_branch']}", "-F", "per_page=1",
    )["workflow_runs"]
    return bool(newest) and newest[0]["id"] == run["id"]


def wait_for(run_id, attempt):
    while True:
        run = gh(f"actions/runs/{run_id}")
        if run["run_attempt"] >= attempt and run["status"] == "completed":
            return run
        time.sleep(POLL_SECONDS)


def watch(run_id):
    run = gh(f"actions/runs/{run_id}")
    while run["status"] == "completed" and run["conclusion"] == "failure":
        attempt = run["run_attempt"]
        starved = starved_jobs(attempt_jobs(run_id, attempt))
        if not starved:
            print("No job was starved of a runner; leaving the result as it is.")
            return
        names = ", ".join(job["name"] for job in starved)
        if attempt >= MAX_ATTEMPTS:
            print(f"::warning::Still no runner for {names} after {attempt} attempts. Not retrying again.")
            return
        print(f"Attempt {attempt} got no runner for {names}. Retrying in {RETRY_DELAY_SECONDS // 60} minutes.")
        time.sleep(RETRY_DELAY_SECONDS)
        latest = gh(f"actions/runs/{run_id}")
        if latest["run_attempt"] != attempt or latest["status"] != "completed":
            print("Someone already re-ran it.")
            return
        if not is_current(latest):
            print("A newer run replaced it.")
            return
        gh(f"actions/runs/{run_id}/rerun-failed-jobs", "--method", "POST")
        run = wait_for(run_id, attempt + 1)
    print(f"Finished as {run['conclusion'] or run['status']} on attempt {run['run_attempt']}.")


def report(run_id, attempt):
    for job in starved_jobs(attempt_jobs(run_id, attempt)):
        print(job["name"])


if __name__ == "__main__":
    if sys.argv[1:] == ["watch"]:
        watch(int(os.environ["RUN_ID"]))
    elif sys.argv[1:] == ["report"]:
        report(int(os.environ["RUN_ID"]), int(os.environ["RUN_ATTEMPT"]))
    else:
        raise SystemExit(__doc__)
