"""Regression tests for forgejo-pr-wait, run by the flake's forgejo-pr-wait check.

Forgejo's API is replaced by fixtures, and the clock by one that advances
instead of waiting, so the grace periods and the outage limit pass at once.
"""

import contextlib
import copy
import email.message
import io
import json
import os
import tempfile
import unittest
import unittest.mock
import urllib.error

import forgejo_pr_wait as fpw

BASE = "https://forgejo.test"
PREFIX = f"{BASE}/api/v1/repos/owner/repo/"


class FakeClock:
    def __init__(self):
        self.now = 0.0

    def __call__(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


class FakeForgejo:
    """Answers requests from fixtures keyed by path and query under the repo.

    A fixture is a JSON value, an int HTTP status to fail with, or a function
    of the clock that returns either. Requests without a fixture get a 404.
    """

    def __init__(self, clock):
        self.clock = clock
        self.fixtures = {}
        self.requests = []

    def __call__(self, request, timeout):
        assert request.full_url.startswith(PREFIX), request.full_url
        assert request.get_header("Authorization") == "token secret"
        key = request.full_url.removeprefix(PREFIX)
        self.requests.append(key)
        value = self.fixtures.get(key, 404)
        if callable(value):
            value = value(self.clock)
        if isinstance(value, int):
            raise urllib.error.HTTPError(
                request.full_url, value, "fixture", email.message.Message(), None
            )
        return io.BytesIO(json.dumps(value).encode())


PR = {
    "head": {"sha": "abc"},
    "base": {"ref": "main"},
    "title": "feat: something",
    "merged": False,
    "state": "open",
    "mergeable": True,
}
STATUS = {
    "context": "ci",
    "status": "success",
    "target_url": "/owner/repo/actions/runs/1",
    "updated_at": "2026-11-21T10:00:00Z",
}


def review(id, state, commit="abc", user=1, login="pi"):
    return {
        "id": id,
        "user": {"id": user, "login": login},
        "state": state,
        "commit_id": commit,
        "dismissed": False,
        "comments_count": 0,
        "body": "",
        "html_url": f"{BASE}/owner/repo/pulls/1#issuecomment-{id}",
        "submitted_at": "2026-11-21T09:00:00Z",
        "updated_at": "2026-11-21T09:00:00Z",
    }


def run(id, status, login="pi", pr=1, created="2026-11-21T09:00:00Z"):
    """A workflow run triggered by requesting a review from login on PR pr."""
    return {
        "id": id,
        "index_in_repo": id,
        "workflow_id": "review.yaml",
        "event": "pull_request",
        "status": status,
        "created": created,
        "html_url": f"{BASE}/owner/repo/actions/runs/{id}",
        "event_payload": json.dumps(
            {
                "action": "review_requested",
                "number": pr,
                "requested_reviewer": {"login": login},
            }
        ),
    }


RUNS = "actions/runs?event=pull_request_review_request&limit=20&page="


class ForgejoPrWaitTest(unittest.TestCase):
    """Each test starts from a PR whose checks passed and whose reviewer approved."""

    def setUp(self):
        self.clock = FakeClock()
        self.forgejo = FakeForgejo(self.clock)
        self.pr = copy.deepcopy(PR)
        self.fixture("pulls/1", lambda _: self.pr)
        self.fixture(
            "commits/abc/status?limit=50&page=1",
            {"total_count": 1, "statuses": [STATUS]},
        )
        self.fixture("pulls/1/reviews?limit=50&page=1", [review(1, "APPROVED")])
        self.fixture("pulls/1/reviews?limit=50&page=2", [])
        self.timeline([])
        self.runs([])
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.token_file = os.path.join(directory.name, "token")
        self.write_token("secret\n")

    def fixture(self, key, value):
        self.forgejo.fixtures[key] = value

    def timeline(self, *pages):
        for key in [
            k for k in self.forgejo.fixtures if k.startswith("issues/1/timeline")
        ]:
            del self.forgejo.fixtures[key]
        for number, page in enumerate(pages, 1):
            self.fixture(f"issues/1/timeline?limit=50&page={number}", page)
        self.fixture(f"issues/1/timeline?limit=50&page={len(pages) + 1}", None)

    def runs(self, *pages):
        """Review runs, newest first, as pages or functions of the clock."""
        for key in [k for k in self.forgejo.fixtures if k.startswith(RUNS)]:
            del self.forgejo.fixtures[key]

        def body(page):
            if callable(page):
                return lambda clock: {"workflow_runs": page(clock)}
            return {"workflow_runs": page}

        for number, page in enumerate(pages, 1):
            self.fixture(f"{RUNS}{number}", body(page))
        self.fixture(f"{RUNS}{len(pages) + 1}", body([]))

    def write_token(self, token):
        with open(self.token_file, "w", encoding="utf-8") as file:
            file.write(token)

    def run_wait(self, argv):
        stdout, stderr = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            try:
                code = fpw.main(
                    argv,
                    forgejo_url=BASE,
                    token_file=self.token_file,
                    urlopen=self.forgejo,
                    clock=self.clock,
                    sleep=self.clock.sleep,
                )
            except SystemExit as exit:
                code = exit.code
        return code, stdout.getvalue() + stderr.getvalue()

    def expect(self, want, pattern, *args, argv=None):
        """Runs forgejo-pr-wait on PR 1, or with argv, expecting the code and output."""
        if argv is None:
            argv = ["-R", "owner/repo", *args, "1"]
        code, output = self.run_wait(argv)
        self.assertEqual(code, want, output)
        self.assertIn(pattern, output)
        return output

    # Settled PRs

    def test_not_scheduled(self):
        output = self.expect(fpw.Exit.NOT_MERGING, "auto-merge: not scheduled")
        self.assertIn(f"ci: success {BASE}/owner/repo/actions/runs/1", output)
        self.assertIn("mergeable: true", output)

    def test_null_page(self):
        # Forgejo answers a timeline page past the last one with null rather than [].
        self.timeline([{"type": "comment", "created_at": "2026-11-21T09:00:00Z"}])
        self.expect(fpw.Exit.NOT_MERGING, "auto-merge: not scheduled")

    def test_short_page(self):
        # The timeline filters events after paging, so a short page isn't the last one.
        self.timeline(
            [{"type": "comment", "created_at": "2026-11-21T09:00:00Z"}],
            [{"type": "pull_scheduled_merge", "created_at": "2026-11-21T09:30:00Z"}],
        )
        self.expect(
            fpw.Exit.NOT_MERGING, "auto-merge: scheduled at 2026-11-21T09:30:00Z"
        )

    def test_stale_schedule(self):
        # Scheduled after the last check status, so nothing is left to trigger the
        # merge, and the first settled poll reports it without waiting out GRACE.
        self.timeline(
            [{"type": "pull_scheduled_merge", "created_at": "2026-11-21T10:05:00Z"}]
        )
        output = self.expect(fpw.Exit.STALE_AUTO_MERGE, "stale auto-merge")
        self.assertIn("auto-merge: scheduled at 2026-11-21T10:05:00Z", output)
        self.assertEqual(self.clock.now, 0)

    def test_stale_schedule_same_second(self):
        # A schedule in the same second as the last status counts as stale.
        self.timeline(
            [{"type": "pull_scheduled_merge", "created_at": STATUS["updated_at"]}]
        )
        self.expect(fpw.Exit.STALE_AUTO_MERGE, "stale auto-merge")
        self.assertEqual(self.clock.now, 0)

    def test_schedule_before_checks(self):
        # Forgejo may still be merging a schedule made before the last status, so
        # it gets the full GRACE.
        self.timeline(
            [{"type": "pull_scheduled_merge", "created_at": "2026-11-21T09:55:00Z"}]
        )
        self.expect(
            fpw.Exit.NOT_MERGING, "auto-merge: scheduled at 2026-11-21T09:55:00Z"
        )
        self.assertGreaterEqual(self.clock.now, fpw.GRACE)

    def test_stale_schedule_without_checks(self):
        # Right after a push, CI may not have registered a status yet, so a PR
        # without any isn't settled enough to skip GRACE.
        self.fixture(
            "commits/abc/status?limit=50&page=1", {"total_count": 0, "statuses": []}
        )
        self.timeline(
            [{"type": "pull_scheduled_merge", "created_at": "2026-11-21T10:05:00Z"}]
        )
        self.expect(fpw.Exit.STALE_AUTO_MERGE, "stale auto-merge")
        self.assertGreaterEqual(self.clock.now, fpw.GRACE)

    def test_stale_schedule_waits_for_pending_check(self):
        def statuses(clock):
            status = STATUS if clock.now >= 100 else {**STATUS, "status": "pending"}
            return {"total_count": 1, "statuses": [status]}

        self.fixture("commits/abc/status?limit=50&page=1", statuses)
        self.timeline(
            [{"type": "pull_scheduled_merge", "created_at": "2026-11-21T10:05:00Z"}]
        )
        self.expect(fpw.Exit.STALE_AUTO_MERGE, "stale auto-merge")
        self.assertGreaterEqual(self.clock.now, 100)
        self.assertLess(self.clock.now, 100 + fpw.GRACE)
        # The timeline is only read once the PR is settled.
        self.assertEqual(
            self.forgejo.requests.count("issues/1/timeline?limit=50&page=1"), 1
        )

    def test_cancelled_schedule(self):
        self.timeline(
            [
                {"type": "pull_scheduled_merge", "created_at": "2026-11-21T10:05:00Z"},
                {
                    "type": "pull_cancel_scheduled_merge",
                    "created_at": "2026-11-21T10:06:00Z",
                },
            ]
        )
        self.expect(fpw.Exit.NOT_MERGING, "auto-merge: not scheduled")

    def test_no_checks(self):
        self.fixture(
            "commits/abc/status?limit=50&page=1", {"total_count": 0, "statuses": []}
        )
        self.expect(fpw.Exit.NOT_MERGING, "not merging: no checks reported on abc")

    def test_checks_only(self):
        # A review run in progress holds back the default wait, but not
        # --checks-only, which also skips the timeline and the review runs:
        # reading them would fail with a 404.
        self.fixture("pulls/1/reviews?limit=50&page=1", [review(2, "REQUEST_REVIEW")])
        self.timeline()
        del self.forgejo.fixtures["issues/1/timeline?limit=50&page=1"]
        self.runs()
        del self.forgejo.fixtures[f"{RUNS}1"]
        output = self.expect(
            fpw.Exit.NOT_MERGING, "pi: REQUEST_REVIEW", "--checks-only"
        )
        self.assertNotIn("auto-merge", output)
        self.assertNotIn("review run", output)
        self.assertFalse(
            any(k.startswith(("issues/", "actions/")) for k in self.forgejo.requests)
        )

    def test_waits_for_pending_check(self):
        def statuses(clock):
            status = STATUS if clock.now >= 100 else {**STATUS, "status": "pending"}
            return {"total_count": 1, "statuses": [status]}

        self.fixture("commits/abc/status?limit=50&page=1", statuses)
        self.expect(fpw.Exit.NOT_MERGING, "not merging: checks passed on abc")
        self.assertGreaterEqual(self.clock.now, 100 + fpw.GRACE)

    def test_paginated_statuses(self):
        failing = {**STATUS, "context": "lint", "status": "failure"}
        self.fixture(
            "commits/abc/status?limit=50&page=1",
            {"total_count": 2, "statuses": [STATUS]},
        )
        self.fixture(
            "commits/abc/status?limit=50&page=2",
            {"total_count": 2, "statuses": [failing]},
        )
        self.expect(fpw.Exit.CHECK_FAILED, "lint: failure")

    # Review runs

    def request_review(self):
        self.fixture("pulls/1/reviews?limit=50&page=1", [review(2, "REQUEST_REVIEW")])

    def test_review_run_failed(self):
        # Forgejo posts no commit status for a review request's run, so its
        # failure only shows in the runs.
        self.request_review()
        for status in ("failure", "cancelled"):
            with self.subTest(status):
                self.runs([run(5, status)])
                output = self.expect(fpw.Exit.CHECK_FAILED, "review run failed on abc")
                self.assertIn(
                    f"pi: review.yaml #5 {status} {BASE}/owner/repo/actions/runs/5",
                    output,
                )
                self.assertEqual(self.clock.now, 0)

    def test_review_run_in_progress(self):
        # A running review run holds the wait until it posts its review.
        def reviews(clock):
            return (
                [review(2, "REQUEST_REVIEW")]
                if clock.now < 100
                else [
                    review(2, "REQUEST_REVIEW"),
                    review(3, "APPROVED"),
                ]
            )

        self.fixture("pulls/1/reviews?limit=50&page=1", reviews)
        self.runs(lambda clock: [run(5, "running" if clock.now < 100 else "success")])
        self.expect(fpw.Exit.NOT_MERGING, "pi: APPROVED")
        self.assertGreaterEqual(self.clock.now, 100 + fpw.GRACE)

    def test_review_run_finished_without_review(self):
        self.request_review()
        self.runs([run(5, "success")])
        output = self.expect(
            fpw.Exit.NOT_MERGING, "(review run: review.yaml #5 success"
        )
        self.assertIn("pi: REQUEST_REVIEW", output)
        self.assertGreaterEqual(self.clock.now, fpw.GRACE)

    def test_review_without_run(self):
        # Nothing is working on a review requested from a person.
        self.request_review()
        self.expect(fpw.Exit.NOT_MERGING, "pi: REQUEST_REVIEW")
        self.assertGreaterEqual(self.clock.now, fpw.GRACE)
        output = self.expect(fpw.Exit.NOT_MERGING, "(review run: none)")
        self.assertIn("auto-merge: not scheduled", output)

    def test_unrelated_review_runs(self):
        # Runs for another PR, another reviewer, or an earlier request don't count.
        self.request_review()
        self.runs(
            [
                run(7, "running", pr=2),
                run(6, "running", login="bob"),
                run(5, "running", created="2026-11-21T08:59:59Z"),
            ]
        )
        self.expect(fpw.Exit.NOT_MERGING, "(review run: none)")

    def test_review_runs_paging(self):
        # The latest matching run may be on a later page, but paging stops at
        # the first page that reaches back before the request.
        self.request_review()
        self.runs(
            [run(9, "success", pr=2, created="2026-11-21T09:30:00Z")],
            [
                run(5, "failure", created="2026-11-21T09:10:00Z"),
                run(4, "success", created="2026-11-21T08:00:00Z"),
            ],
        )
        del self.forgejo.fixtures[f"{RUNS}3"]
        self.expect(fpw.Exit.CHECK_FAILED, "pi: review.yaml #5 failure")

    def test_stale_change_request_without_run(self):
        # A change request on an older commit, with nobody asked to review again.
        self.fixture(
            "pulls/1/reviews?limit=50&page=1", [review(2, "REQUEST_CHANGES", "old")]
        )
        self.expect(fpw.Exit.NOT_MERGING, "pi: REQUEST_CHANGES")
        self.assertGreaterEqual(self.clock.now, fpw.GRACE)

    def test_stale_schedule_with_open_review(self):
        # A review run may not have registered yet, so an open review keeps GRACE.
        self.request_review()
        self.timeline(
            [{"type": "pull_scheduled_merge", "created_at": "2026-11-21T10:05:00Z"}]
        )
        self.expect(fpw.Exit.STALE_AUTO_MERGE, "stale auto-merge")
        self.assertGreaterEqual(self.clock.now, fpw.GRACE)

    # Stalls

    def test_stalled_check(self):
        self.fixture(
            "commits/abc/status?limit=50&page=1",
            {"total_count": 1, "statuses": [{**STATUS, "status": "pending"}]},
        )
        output = self.expect(
            fpw.Exit.STALLED, "stalled: nothing changed for 180 minutes on abc"
        )
        self.assertIn("pending checks:\n  ci: pending", output)
        self.assertGreaterEqual(self.clock.now, fpw.TIMEOUT * 60)
        self.assertLess(self.clock.now, fpw.TIMEOUT * 60 + fpw.MAX_INTERVAL)

    def test_stall_timer_restarts(self):
        # A status that changes, even if it stays pending, counts as progress.
        def statuses(clock):
            updated = (
                STATUS["updated_at"] if clock.now < 200 else "2026-11-21T10:20:00Z"
            )
            pending = {**STATUS, "status": "pending", "updated_at": updated}
            return {"total_count": 1, "statuses": [pending]}

        self.fixture("commits/abc/status?limit=50&page=1", statuses)
        self.expect(fpw.Exit.STALLED, "nothing changed for 5 minutes", "--timeout", "5")
        self.assertGreaterEqual(self.clock.now, 200 + 5 * 60)

    def test_stalled_review_run(self):
        self.request_review()
        self.runs([run(5, "running")])
        output = self.expect(fpw.Exit.STALLED, "stalled", "--timeout", "5")
        self.assertIn("pi: REQUEST_REVIEW", output)
        self.assertIn("(review run: review.yaml #5 running", output)
        self.assertNotIn("pending checks", output)

    # Other outcomes

    def test_merged(self):
        self.pr.update(
            merged=True, state="closed", mergeable=False, merge_commit_sha="def"
        )
        self.expect(fpw.Exit.MERGED, "merge commit: def")

    def test_closed(self):
        self.pr.update(state="closed")
        self.expect(fpw.Exit.CLOSED, "closed without merging")

    def test_check_failed(self):
        failing = {**STATUS, "status": "error"}
        self.fixture(
            "commits/abc/status?limit=50&page=1",
            {"total_count": 1, "statuses": [failing]},
        )
        self.expect(fpw.Exit.CHECK_FAILED, "check failed on abc")

    def test_changes_requested(self):
        rejected = {
            **review(3, "REQUEST_CHANGES"),
            "body": "please fix\nthis",
            "comments_count": 2,
        }
        self.fixture(
            "pulls/1/reviews?limit=50&page=1", [review(1, "APPROVED"), rejected]
        )
        output = self.expect(
            fpw.Exit.CHANGES_REQUESTED, "pi (review 3, 2 inline comments)"
        )
        self.assertIn("    please fix\n    this\n", output)

    def test_dismissed_change_request(self):
        dismissed = {**review(3, "REQUEST_CHANGES"), "dismissed": True}
        self.fixture(
            "pulls/1/reviews?limit=50&page=1", [review(1, "APPROVED"), dismissed]
        )
        self.expect(fpw.Exit.NOT_MERGING, "pi: APPROVED")

    # Unmergeable PRs

    def test_conflict(self):
        # Even with a review still pending, a lasting conflict ends the wait.
        self.pr.update(mergeable=False)
        self.fixture("pulls/1/reviews?limit=50&page=1", [review(2, "REQUEST_REVIEW")])
        self.expect(fpw.Exit.NOT_MERGEABLE, "conflict: the PR conflicts with main")
        self.assertGreaterEqual(self.clock.now, fpw.UNMERGEABLE_GRACE)

    def test_conflict_check_in_progress(self):
        # Forgejo reports a PR as unmergeable while it checks a new head for conflicts.
        self.fixture("pulls/1", lambda clock: {**self.pr, "mergeable": clock.now >= 30})
        self.expect(fpw.Exit.NOT_MERGING, "mergeable: true")

    def test_conflict_on_new_head(self):
        # A push restarts the wait for Forgejo's conflict check.
        def pr(clock):
            return {
                **self.pr,
                "mergeable": False,
                "head": {"sha": "abc" if clock.now < 40 else "def"},
            }

        self.fixture("pulls/1", pr)
        self.fixture(
            "commits/def/status?limit=50&page=1",
            {"total_count": 1, "statuses": [STATUS]},
        )
        self.fixture("pulls/1/reviews?limit=50&page=1", [review(2, "REQUEST_REVIEW")])
        self.expect(fpw.Exit.NOT_MERGEABLE, "head: def")
        self.assertGreaterEqual(self.clock.now, 40 + fpw.UNMERGEABLE_GRACE)

    def test_draft(self):
        self.pr.update(mergeable=False, draft=True)
        self.expect(
            fpw.Exit.NOT_MERGEABLE, "draft: the PR is marked as work in progress"
        )

    def test_wip_title(self):
        self.pr.update(mergeable=False, title="[wip] feat: something")
        self.expect(
            fpw.Exit.NOT_MERGEABLE, "draft: the PR is marked as work in progress"
        )

    # Forgejo API failures

    def test_outage(self):
        self.fixture("pulls/1", 502)
        self.expect(fpw.Exit.API_ERROR, "could not reach Forgejo for 10 minutes")
        self.assertGreaterEqual(self.clock.now, fpw.OUTAGE)

    def test_brief_outage(self):
        self.fixture("pulls/1", lambda clock: 429 if clock.now < 60 else self.pr)
        self.expect(fpw.Exit.NOT_MERGING, "auto-merge: not scheduled")

    def test_outage_mid_pagination(self):
        self.fixture(
            "pulls/1/reviews?limit=50&page=2",
            lambda clock: 503 if clock.now < 60 else [],
        )
        self.expect(fpw.Exit.NOT_MERGING, "auto-merge: not scheduled")

    def test_wrong_type(self):
        self.fixture("pulls/1", lambda clock: [] if clock.now < 60 else self.pr)
        self.expect(fpw.Exit.NOT_MERGING, "expected a JSON object from pulls/1")

    def test_rejected(self):
        del self.forgejo.fixtures["pulls/1"]
        self.expect(fpw.Exit.API_ERROR, "Forgejo API rejected a request")

    def test_unexpected_response(self):
        # An uncaught exception would otherwise exit 1, as if a check failed.
        del self.pr["head"]
        self.expect(fpw.Exit.INTERNAL, "KeyError")

    # Setup

    def test_empty_token(self):
        self.write_token("\n")
        self.expect(fpw.Exit.API_ERROR, "must be a non-empty single line")

    def test_multiline_token(self):
        self.write_token("secret\nmore\n")
        self.expect(fpw.Exit.API_ERROR, "must be a non-empty single line")

    def test_missing_token(self):
        os.remove(self.token_file)
        self.expect(fpw.Exit.API_ERROR, "could not read the Forgejo token")

    def test_token_path_with_variable(self):
        # home-manager's agenix module leaves ${XDG_RUNTIME_DIR} in the secret path.
        directory, name = os.path.split(self.token_file)
        self.token_file = os.path.join("${FORGEJO_PR_WAIT_TEST_DIR}", name)
        with unittest.mock.patch.dict(
            os.environ, {"FORGEJO_PR_WAIT_TEST_DIR": directory}
        ):
            self.expect(fpw.Exit.NOT_MERGING, "auto-merge: not scheduled")

    def test_usage(self):
        self.expect(fpw.Exit.USAGE, "invalid pr-number", argv=["x"])
        self.expect(fpw.Exit.USAGE, "unrecognized arguments", argv=["1", "2"])
        self.expect(fpw.Exit.USAGE, "invalid repo", argv=["-R", "owner", "1"])
        self.expect(fpw.Exit.USAGE, "expected one argument", argv=["1", "-R"])
        self.expect(fpw.Exit.USAGE, "--bogus", argv=["--bogus", "1"])
        for timeout in ("0", "-5", "1.5", "x"):
            self.expect(
                fpw.Exit.USAGE,
                "expected a positive number",
                argv=["--timeout", timeout, "1"],
            )

    def test_options_after_pr(self):
        self.expect(
            fpw.Exit.NOT_MERGING,
            "pi: APPROVED",
            argv=["1", "-Rowner/repo", "--checks-only"],
        )

    def test_repo_from_remote(self):
        for remote in (
            "https://trev.zip/owner/repo.git\n",
            "git@trev.zip:owner/repo",
            "ssh://git@trev.zip:2222/owner/repo.git",
        ):
            self.assertEqual(fpw.repo_from_remote(remote), "owner/repo", remote)
        self.assertIsNone(fpw.repo_from_remote("repo"))


if __name__ == "__main__":
    unittest.main()
