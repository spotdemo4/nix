"""Wait until a Forgejo pull request merges, or stops progressing towards a merge.

Waits until the PR merges, closes, fails a check, gets changes requested, stays
unmergeable, or stops progressing. With --checks-only, it stops once the checks
pass instead of also waiting for requested reviews, for a PR that isn't meant to
merge on its own.

Exit codes:
  0   merged
  1   a check failed
  2   not merging: checks passed (or none were reported) and no review is
      pending, but the PR stayed open. With --checks-only, a pending review
      doesn't hold this back.
  3   closed without merging
  4   stale auto-merge: scheduled only after the checks settled, so it will
      never fire. Reported as soon as the checks and reviews settle, without
      waiting out the grace period. Never returned with --checks-only.
  5   changes requested: a reviewer's latest verdict on the head commit requests
      changes
  6   Forgejo API error: it stayed unreachable for 10 minutes, rejected a
      request (for example an unknown PR or a bad token), or the token file is
      unusable
  7   not mergeable: Forgejo kept reporting the head commit as unmergeable for a
      minute, because it conflicts with the base branch, the PR is a draft, or
      Forgejo's conflict check failed
  64  usage error
  70  internal error: an unexpected response or a bug in this script
"""

import argparse
import http.client
import itertools
import json
import os
import re
import subprocess
import sys
import time
import traceback
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime
from enum import IntEnum
from typing import Any

# Replaced by the Nix package.
FORGEJO_URL = "@forgejoUrl@"
TOKEN_FILE = "@tokenFile@"

# After the checks and reviews settle, give auto-merge (or a late CI run) this
# long to act. A stale auto-merge doesn't wait for it, since nothing is left to
# trigger the merge.
GRACE = 120
# Forgejo briefly reports a PR as unmergeable while it checks a new head commit
# for conflicts, so only trust an unmergeable PR after this long.
UNMERGEABLE_GRACE = 60
INTERVAL = 5
MAX_INTERVAL = 30
# Keep polling through a Forgejo outage up to this long.
OUTAGE = 600
REQUEST_TIMEOUT = 30
PAGE_SIZE = 50

# Forgejo's default WORK_IN_PROGRESS_PREFIXES, for versions without a draft field.
WIP_PREFIXES = ("WIP:", "[WIP]")
VERDICTS = ("APPROVED", "REQUEST_CHANGES", "REQUEST_REVIEW")


class Exit(IntEnum):
    MERGED = 0
    CHECK_FAILED = 1
    NOT_MERGING = 2
    CLOSED = 3
    STALE_AUTO_MERGE = 4
    CHANGES_REQUESTED = 5
    API_ERROR = 6
    NOT_MERGEABLE = 7
    USAGE = 64
    INTERNAL = 70


class Done(Exception):
    """Ends the wait with an exit code, once the outcome has been printed."""

    def __init__(self, code):
        super().__init__(code)
        self.code = code


class Transient(Exception):
    """A request failed in a way that may clear up on its own."""


class Rejected(Exception):
    """Forgejo rejected a request, so retrying it won't help."""


class Api:
    def __init__(self, base_url, repo, token, urlopen=urllib.request.urlopen):
        self.base_url = base_url.rstrip("/")
        self.repo = repo
        self.token = token
        self.urlopen = urlopen

    def get_object(self, path, params=None) -> dict[str, Any]:
        """The JSON object returned by a GET request."""
        value = self.get(path, params)
        if not isinstance(value, dict):
            raise Transient(f"expected a JSON object from {path}")
        return value

    def get_list(self, path, params=None) -> list[Any]:
        """The JSON array returned by a GET request.

        It may also come back as null, which some endpoints, like the issue
        timeline, return for a page past the last one.
        """
        value = self.get(path, params)
        if value is None:
            return []
        if not isinstance(value, list):
            raise Transient(f"expected a JSON array from {path}")
        return value

    def get(self, path, params=None) -> object:
        """The JSON response to a GET request.

        Raises Rejected for a 4xx response other than 408 or 429, and Transient
        for anything else that goes wrong: a timeout, a 408, 429, or 5xx
        response, or a body that isn't JSON.
        """
        url = f"{self.base_url}/api/v1/repos/{self.repo}/{path}"
        if params:
            url += "?" + urllib.parse.urlencode(params)
        request = urllib.request.Request(
            url,
            headers={
                "Authorization": f"token {self.token}",
                "Accept": "application/json",
            },
        )
        try:
            with self.urlopen(request, timeout=REQUEST_TIMEOUT) as response:
                body = response.read()
        except urllib.error.HTTPError as error:
            if 400 <= error.code < 500 and error.code not in (408, 429):
                raise Rejected(f"HTTP {error.code} from {path}") from error
            raise Transient(f"HTTP {error.code} from {path}") from error
        except (OSError, http.client.HTTPException) as error:
            raise Transient(f"{path}: {error}") from error
        try:
            return json.loads(body)
        except ValueError as error:
            raise Transient(f"expected JSON from {path}") from error

    def paginate(self, path):
        """Every item from an endpoint that returns a paginated JSON array.

        Stops at the first empty page, not at a short one: the timeline filters
        events after paging, so its pages can come back short before the end.
        """
        items = []
        for page in itertools.count(1):
            batch = self.get_list(path, {"limit": PAGE_SIZE, "page": page})
            if not batch:
                return items
            items.extend(batch)

    def statuses(self, sha):
        """The latest status for each context on a commit."""
        items = []
        for page in itertools.count(1):
            body = self.get_object(
                f"commits/{sha}/status", {"limit": PAGE_SIZE, "page": page}
            )
            batch = body.get("statuses") or []
            items.extend(batch)
            if not batch or len(items) >= (body.get("total_count") or 0):
                return items


def latest_reviews(api, pr):
    """Each user's latest verdict or review request.

    Comments, drafts, and dismissed reviews don't change it, and team requests
    are skipped because a member's review doesn't clear them.
    """
    latest = {}
    for review in api.paginate(f"pulls/{pr}/reviews"):
        user = review.get("user")
        if review.get("dismissed") or not user or review.get("state") not in VERDICTS:
            continue
        current = latest.get(user["id"])
        if current is None or review["id"] > current["id"]:
            latest[user["id"]] = review
    return [latest[user] for user in sorted(latest)]


def last_schedule(api, pr):
    """The last auto-merge schedule or cancellation in the PR timeline, or None."""
    events = [
        event
        for event in api.paginate(f"issues/{pr}/timeline")
        if event.get("type") in ("pull_scheduled_merge", "pull_cancel_scheduled_merge")
    ]
    return events[-1] if events else None


def timestamp(value):
    return datetime.fromisoformat(value).timestamp()


def is_stale(scheduled_at, checks):
    """Whether an auto-merge scheduled at this time will never fire.

    Forgejo only tries a scheduled merge when a check status changes, so a
    schedule recorded at or after the last status has nothing left to trigger
    it. Timestamps have one-second resolution, so a tie is ambiguous: if
    Forgejo merges after all, the direct merge fails and the next wait sees the
    PR merged.
    """
    if scheduled_at is None:
        return False
    checked_at = max((timestamp(c["updated_at"]) for c in checks), default=0)
    return timestamp(scheduled_at) >= checked_at


class Waiter:
    def __init__(
        self,
        api,
        pr,
        checks_only=False,
        clock=time.monotonic,
        sleep=time.sleep,
    ):
        self.api = api
        self.pr = pr
        self.checks_only = checks_only
        self.clock = clock
        self.sleep = sleep
        self.url = f"{api.base_url}/{api.repo}/pulls/{pr}"
        self.interval = INTERVAL
        self.settled_since = None
        self.failing_since = None
        # The head commit Forgejo calls unmergeable, and since when.
        self.unmergeable = None

    def run(self):
        while True:
            try:
                self.poll()
            except Done as done:
                return done.code
            except Rejected as error:
                print(f"Forgejo API rejected a request for {self.url}: {error}")
                return Exit.API_ERROR
            except Transient as error:
                now = self.clock()
                if self.failing_since is None:
                    self.failing_since = now
                if now - self.failing_since >= OUTAGE:
                    print(
                        f"could not reach Forgejo for {OUTAGE // 60} minutes: {self.url}"
                    )
                    return Exit.API_ERROR
                print(
                    f"forgejo-pr-wait: Forgejo API request failed ({error}), "
                    f"retrying in {self.interval}s",
                    file=sys.stderr,
                )
            else:
                self.failing_since = None
            self.pause()

    def pause(self):
        self.sleep(self.interval)
        self.interval = min(self.interval * 2, MAX_INTERVAL)

    def poll(self):
        """Checks the PR once, raising Done if the wait is over."""
        pr = self.api.get_object(f"pulls/{self.pr}")
        sha = pr["head"]["sha"]

        if pr.get("merged") is True:
            print(f"merged: {self.url}")
            print(f"head: {sha}")
            print(f"merge commit: {pr.get('merge_commit_sha')}")
            raise Done(Exit.MERGED)

        if pr.get("state") == "closed":
            print(f"closed without merging: {self.url}")
            raise Done(Exit.CLOSED)

        checks = self.api.statuses(sha)
        failed = [c for c in checks if c.get("status") in ("failure", "error")]
        if failed:
            print(f"check failed on {sha}:")
            self.print_statuses(failed)
            raise Done(Exit.CHECK_FAILED)

        reviews = latest_reviews(self.api, self.pr)
        rejected = [
            r
            for r in reviews
            if r["state"] == "REQUEST_CHANGES" and r.get("commit_id") == sha
        ]
        if rejected:
            print(f"changes requested on {sha}:")
            for review in rejected:
                print(
                    f"  {review['user'].get('login')} (review {review['id']}, "
                    f"{review.get('comments_count')} inline comments): "
                    f"{review.get('html_url')}"
                )
                for line in (review.get("body") or "").splitlines():
                    print(f"    {line}")
            raise Done(Exit.CHANGES_REQUESTED)

        self.check_mergeable(pr, sha)

        # A requested review, or a change request on an older commit, still needs
        # a reviewer to act, unless only the checks matter.
        settled = all(c.get("status") != "pending" for c in checks) and (
            self.checks_only or all(r["state"] == "APPROVED" for r in reviews)
        )
        if not settled:
            self.settled_since = None
            return
        now = self.clock()
        if self.settled_since is None:
            self.settled_since = now
        waited = now - self.settled_since >= GRACE
        # Nothing is meant to merge the PR with --checks-only, so skip the
        # schedule lookup. Before the grace period ends, only a stale schedule
        # can end the wait, and that needs at least one status: right after a
        # push, CI may not have registered any yet.
        scheduled_at = None
        if not self.checks_only and (waited or checks):
            scheduled_at = self.scheduled_at()
        stale = is_stale(scheduled_at, checks)
        if waited or (stale and checks):
            self.report_not_merging(pr, sha, checks, reviews, scheduled_at, stale)

    def scheduled_at(self):
        """When auto-merge was scheduled, or None if it isn't scheduled."""
        schedule = last_schedule(self.api, self.pr)
        if schedule is None or schedule["type"] != "pull_scheduled_merge":
            return None
        return schedule["created_at"]

    def check_mergeable(self, pr, sha):
        """Raises Done once Forgejo has called the head commit unmergeable for long enough."""
        if pr.get("mergeable") is not False:
            self.unmergeable = None
            return
        now = self.clock()
        if self.unmergeable is None or self.unmergeable[0] != sha:
            self.unmergeable = (sha, now)
            return
        if now - self.unmergeable[1] < UNMERGEABLE_GRACE:
            return
        print(f"not mergeable: {self.url}")
        print(f"head: {sha}")
        title = pr.get("title") or ""
        if pr.get("draft") is True or title.upper().startswith(WIP_PREFIXES):
            print(f"draft: the PR is marked as work in progress: {title}")
        else:
            base = (pr.get("base") or {}).get("ref")
            print(
                f"conflict: the PR conflicts with {base}, or Forgejo's conflict check failed"
            )
        raise Done(Exit.NOT_MERGEABLE)

    def report_not_merging(self, pr, sha, checks, reviews, scheduled_at, stale):
        code = Exit.STALE_AUTO_MERGE if stale else Exit.NOT_MERGING
        if stale:
            print(
                f"stale auto-merge: scheduled after the checks settled on {sha}, "
                "so it will never fire"
            )
        elif not checks:
            print(f"not merging: no checks reported on {sha}")
        else:
            print(f"not merging: checks passed on {sha}")
        self.print_statuses(checks)
        if reviews:
            print("reviews:")
            for review in reviews:
                print(
                    f"  {review['user'].get('login')}: {review['state']} "
                    f"{review.get('html_url')}"
                )
        if scheduled_at is not None:
            print(f"auto-merge: scheduled at {scheduled_at}")
        elif not self.checks_only:
            print("auto-merge: not scheduled")
        print(f"mergeable: {json.dumps(pr.get('mergeable'))}")
        raise Done(code)

    def print_statuses(self, checks):
        for check in checks:
            target = check.get("target_url") or ""
            if target.startswith("/"):
                target = self.api.base_url + target
            print(f"  {check.get('context')}: {check.get('status')} {target}")


class Parser(argparse.ArgumentParser):
    def error(self, message):
        self.print_usage(sys.stderr)
        print(f"{self.prog}: error: {message}", file=sys.stderr)
        sys.exit(Exit.USAGE)


def parse_args(argv):
    description, epilog = (__doc__ or "").split("\n\n", 1)
    parser = Parser(
        prog="forgejo-pr-wait",
        description=description,
        epilog=epilog,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("-R", dest="repo", metavar="owner/repo")
    parser.add_argument(
        "--checks-only",
        action="store_true",
        help="stop once the checks pass, without waiting for reviews",
    )
    parser.add_argument("pr", metavar="pr-number")
    args = parser.parse_args(argv)
    if not re.fullmatch(r"[0-9]+", args.pr):
        parser.error(f"invalid pr-number: {args.pr}")
    if args.repo is not None and not re.fullmatch(r"[^/\s]+/[^/\s]+", args.repo):
        parser.error(f"invalid repo, expected owner/repo: {args.repo}")
    return args


def repo_from_remote(remote):
    """The owner/repo in a remote URL, or None.

    Handles https://host/owner/repo, git@host:owner/repo, and
    ssh://git@host/owner/repo.
    """
    match = re.search(r"[:/]([^/:]+/[^/]+)$", remote.strip().removesuffix(".git"))
    return match.group(1) if match else None


def origin_repo():
    """The owner/repo of the origin remote, or None if it can't be determined."""
    try:
        remote = subprocess.run(
            ["git", "remote", "get-url", "origin"],
            capture_output=True,
            text=True,
            check=True,
        ).stdout
    except (OSError, subprocess.CalledProcessError):
        return None
    return repo_from_remote(remote)


def read_token(path):
    # The agenix secret path contains ${XDG_RUNTIME_DIR}, which a shell would expand.
    path = os.path.expandvars(path)
    try:
        with open(path, encoding="utf-8") as file:
            token = file.read().rstrip("\n")
    except (OSError, UnicodeDecodeError) as error:
        print(f"could not read the Forgejo token: {error}", file=sys.stderr)
        return None
    if not token or "\n" in token:
        print(f"Forgejo token must be a non-empty single line: {path}", file=sys.stderr)
        return None
    return token


def main(
    argv,
    forgejo_url=FORGEJO_URL,
    token_file=TOKEN_FILE,
    urlopen=urllib.request.urlopen,
    clock=time.monotonic,
    sleep=time.sleep,
):
    args = parse_args(argv)
    repo = args.repo or origin_repo()
    if repo is None:
        print(
            "forgejo-pr-wait: could not read owner/repo from the origin remote, pass -R",
            file=sys.stderr,
        )
        return Exit.USAGE
    token = read_token(token_file)
    if token is None:
        return Exit.API_ERROR
    api = Api(forgejo_url, repo, token, urlopen)
    try:
        return Waiter(api, args.pr, args.checks_only, clock, sleep).run()
    except Exception:  # noqa: BLE001
        # Without this, an uncaught exception would exit 1, as if a check failed.
        traceback.print_exc()
        return Exit.INTERNAL


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
