#!/usr/bin/env python3
"""Offline cases for which runs may be retried, and how often."""

import importlib.util
from pathlib import Path
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location(
    "retry", Path(__file__).resolve().parent / "rerun-starved-jobs.py"
)
retry = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(retry)

PASSED = {"id": 1, "name": "SwiftLint", "conclusion": "success", "steps": [], "runner_name": "r"}
STARVED = {"id": 2, "name": "Tests + coverage gate", "conclusion": "cancelled", "steps": [], "runner_name": ""}
CANCELLED = {**STARVED, "id": 3}
GATE = {"id": 4, "name": "build", "conclusion": "failure", "runner_name": "r",
        "steps": [{"name": retry.PREREQUISITE_STEP, "conclusion": "failure"}]}
BROKEN = {"id": 5, "name": "Tests + coverage gate", "conclusion": "failure", "runner_name": "r",
          "steps": [{"name": "Run tests with coverage gate", "conclusion": "failure"}]}
TIMED_OUT = {**BROKEN, "id": 6, "conclusion": "cancelled"}


class FakeGitHub:
    """One run whose attempts end with the given jobs."""

    def __init__(self, attempts, event="schedule", newest=7, newest_repository=1, name="CI"):
        self.attempts, self.event, self.name = attempts, event, name
        self.recent = [{"id": newest, "head_repository": {"id": newest_repository}},
                       {"id": 7, "head_repository": {"id": 1}}]
        self.filtered_by_branch = None
        self.attempt, self.reruns = 1, 0

    def __call__(self, path, *arguments):
        if path.endswith("/rerun-failed-jobs"):
            self.reruns += 1
            self.attempt += 1
        elif path.startswith("check-runs/"):
            starved = path == "check-runs/2/annotations"
            return [{"message": f"The job was {retry.NOT_ACQUIRED} of type hosted"}] if starved else []
        elif path.startswith("actions/workflows/"):
            self.filtered_by_branch = "branch=master" in arguments
            return {"workflow_runs": self.recent}
        elif "/attempts/" in path:
            return [{"jobs": self.attempts[self.attempt - 1]}]
        elif path == "actions/runs/7":
            passed = all(job["conclusion"] == "success" for job in self.attempts[self.attempt - 1])
            return {"id": 7, "event": self.event, "workflow_id": 9, "name": self.name,
                    "head_repository": {"id": 1}, "head_branch": "master",
                    "status": "completed", "run_attempt": self.attempt,
                    "conclusion": "success" if passed else "failure"}
        return None


class RerunStarvedJobsTests(unittest.TestCase):
    def reruns(self, attempts, **options):
        github = FakeGitHub(attempts, **options)
        with patch.object(retry, "gh", github), patch.object(retry.time, "sleep") as sleep, \
                patch("builtins.print"):
            retry.watch(7)
        self.assertEqual(
            [call.args[0] for call in sleep.call_args_list].count(retry.RETRY_DELAY_SECONDS),
            sleep.call_count,
        )
        return github.reruns

    def test_retries_until_a_runner_is_found(self):
        self.assertEqual(self.reruns([[PASSED, STARVED], [PASSED]]), 1)

    def test_a_gate_that_failed_on_its_starved_prerequisite_does_not_block_the_retry(self):
        self.assertEqual(self.reruns([[PASSED, STARVED, GATE], [PASSED]]), 1)

    def test_stops_after_two_retries(self):
        self.assertEqual(self.reruns([[STARVED]] * 5), 2)

    def test_never_retries_a_job_that_ran(self):
        for job in (BROKEN, TIMED_OUT):
            with self.subTest(job=job["conclusion"]):
                self.assertEqual(self.reruns([[job]]), 0)
                self.assertEqual(self.reruns([[STARVED, job]]), 0)

    def test_a_job_cancelled_before_it_started_is_not_starved(self):
        self.assertEqual(self.reruns([[CANCELLED]]), 0)

    def test_never_retries_a_replaced_run(self):
        for event in ("schedule", "pull_request"):
            with self.subTest(event=event):
                self.assertEqual(self.reruns([[STARVED]], event=event, newest=8), 0)

    def test_the_same_branch_name_in_a_fork_does_not_replace_a_run(self):
        self.assertEqual(
            self.reruns([[STARVED], [PASSED]], event="pull_request", newest=8, newest_repository=2), 1
        )

    def test_nightlies_replace_each_other_across_branches(self):
        for name, by_branch in (("Nightly", False), ("E2E (daily)", True)):
            github = FakeGitHub([[STARVED]], name=name)
            with self.subTest(name=name), patch.object(retry, "gh", github):
                retry.is_current(github("actions/runs/7"))
                self.assertEqual(github.filtered_by_branch, by_branch)

    def test_repeats_failed_reads_but_never_a_rerun_request(self):
        failed = retry.subprocess.CompletedProcess([], 1, "", "HTTP 502")
        for arguments, calls in (((), retry.READ_TRIES), (("--method", "POST"), 1)):
            with self.subTest(arguments=arguments), \
                    patch.dict(retry.os.environ, {"REPOSITORY": "o/r"}), patch.object(retry.time, "sleep"), \
                    patch.object(retry.subprocess, "run", return_value=failed) as run:
                with self.assertRaises(SystemExit):
                    retry.gh("actions/runs/7", *arguments)
                self.assertEqual(run.call_count, calls)

    def test_every_push_counts_even_after_a_newer_one(self):
        self.assertEqual(self.reruns([[STARVED], [PASSED]], event="push", newest=8), 1)

    def test_stops_retrying_when_the_second_attempt_really_fails(self):
        self.assertEqual(self.reruns([[STARVED], [BROKEN]]), 1)


if __name__ == "__main__":
    unittest.main()
