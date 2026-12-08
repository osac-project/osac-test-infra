#!/usr/bin/env python3
"""Tests for the authorize-fork-pr action: who may run the E2E of a fork pull request.

Focus: the cherry-pick robot is not an organization member, so its pull requests were blocked; it is trusted for a pull
request from its own fork to a release-* branch, and for nothing else. The shell of the step runs here with a stand-in
`curl` that answers from the environment.

Run directly: python3 .github/scripts/test_authorize_fork_pr.py
Stdlib unittest only.
"""
from __future__ import annotations

import base64
import json
import os
import re
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ACTION = Path(__file__).resolve().parents[1] / "actions" / "authorize-fork-pr" / "action.yml"
BOT = "openshift-cherrypick-robot"

# Arguments go to CURL_LOG and the header read from stdin ("--config -") to HEADER_LOG.
CURL = r"""#!/bin/bash
echo "$*" >> "$CURL_LOG"
out=""; fmt=""; url=""; header=""; method=GET
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -w) fmt="$2"; shift 2 ;;
    -H|-d) shift 2 ;;
    -X) method="$2"; shift 2 ;;
    --config) header="$(cat)"; shift 2 ;;
    --data-binary) cat > /dev/null; shift 2 ;;
    -s|-f|-sf) shift ;;
    *) url="$1"; shift ;;
  esac
done
echo "$method $url $header" >> "$HEADER_LOG"
case "$url" in
  */v1/auth/approle/login) [ -z "$VAULT_FAILS" ] || exit 22; body='{"auth":{"client_token":"vault-client"}}'; code=200 ;;
  */v1/secret/data/osac/e2e/osac-ci-reader) body="$READER_JSON"; code=200 ;;
  */orgs/osac-project/installation) body='{"id":42}'; code=200 ;;
  */app/installations/42/access_tokens) body='{"token":"members-token"}'; code=201 ;;
  */installation/token) body=""; code=204 ;;
  */issues/*/labels) body="$LABELS_JSON"; code=200 ;;
  */orgs/osac-project/members/*)
    login="${url##*/}"; body=""
    if [[ ",$MEMBERS," == *",$login,"* ]]; then code=204; else code=404; fi ;;
  */pulls/*) if [ -n "$PULL_FAILS" ]; then exit 22; fi; body="$PULL_JSON"; code=200 ;;
  *) body=""; code=404 ;;
esac
if [ -n "$out" ]; then printf '%s' "$body" > "$out"; elif [ -z "$fmt" ]; then printf '%s' "$body"; fi
if [ -n "$fmt" ]; then printf '%s' "$code"; fi
"""

# A throwaway key made for this run: the step signs the app's JWT with it.
APP_KEY = subprocess.run(["openssl", "genrsa", "2048"], capture_output=True, text=True, check=True).stdout


def step_script() -> str:
    """The `run` block of the step "Validate fork PR authorization", as text (no YAML parser needed)."""
    lines = ACTION.read_text(encoding="utf-8").splitlines()
    start = next(i for i, line in enumerate(lines) if "name: Validate fork PR authorization" in line)
    run = next(i for i in range(start, len(lines)) if lines[i].strip() == "run: |")
    indent = len(lines[run + 1]) - len(lines[run + 1].lstrip())
    block: list[str] = []
    for line in lines[run + 1 :]:
        if line.strip() and len(line) - len(line.lstrip()) < indent:
            break
        block.append(line[indent:] if line.strip() else "")
    return "\n".join(block)


def run(
    *,
    author: str,
    base: str = "release-0.4",
    head_owner: str = BOT,
    labels: tuple[str, ...] = (),
    members: tuple[str, ...] = (),
    trusted: str = BOT,
    pull_fails: bool = False,
    vault_fails: bool = False,
) -> subprocess.CompletedProcess[str]:
    """Run the step as `author` would, with the pull request, labels and members of the arguments."""
    fake_token = "job-token"  # the stand-in curl only records it
    with tempfile.TemporaryDirectory() as tmp:
        fake = Path(tmp) / "curl"
        fake.write_text(CURL, encoding="utf-8")
        fake.chmod(fake.stat().st_mode | stat.S_IXUSR)
        env = {
            **os.environ,
            "PATH": f"{tmp}:{os.environ['PATH']}",
            "RUNNER_TEMP": tmp,
            "PR_AUTHOR": author,
            "PR_NUMBER": "7",
            "PR_REPO": "osac-project/osac",
            "GH_TOKEN": fake_token,
            "CURL_LOG": str(Path(tmp) / "curl.log"),
            "HEADER_LOG": str(Path(tmp) / "header.log"),
            "VAULT_ADDR": "http://vault.invalid",
            "VAULT_ROLE_ID": "role",
            "VAULT_SECRET_ID": "secret-id",
            "VAULT_FAILS": "1" if vault_fails else "",
            "READER_JSON": json.dumps({"data": {"data": {"app_id": "Iv-test", "private_key": APP_KEY.strip()}}}),
            "GITHUB_OUTPUT": str(Path(tmp) / "output"),
            "GITHUB_ENV": str(Path(tmp) / "env"),
            "GITHUB_STATE": str(Path(tmp) / "state"),
            "PULL_FAILS": "1" if pull_fails else "",
            "TRUSTED_AUTHORS": trusted,
            "LABELS_JSON": json.dumps([{"name": n} for n in labels]),
            "MEMBERS": ",".join(members),
            "PULL_JSON": json.dumps({"base": {"ref": base}, "head": {"repo": {"owner": {"login": head_owner}}}}),
        }
        done = subprocess.run(["bash", "-e", "-c", step_script()], env=env, capture_output=True, text=True, check=False)
        log = Path(tmp) / "curl.log"
        done.curl_calls = log.read_text(encoding="utf-8").splitlines() if log.exists() else []  # type: ignore[attr-defined]
        headers = Path(tmp) / "header.log"
        done.requests = headers.read_text(encoding="utf-8").splitlines() if headers.exists() else []  # type: ignore[attr-defined]
        # What the step left behind, apart from the stand-in curl and its logs.
        done.left_behind = {  # type: ignore[attr-defined]
            f.name: f.read_text(encoding="utf-8")
            for f in Path(tmp).iterdir()
            if f.name not in ("curl", "curl.log", "header.log")
        }
        return done


class AuthorizeForkPr(unittest.TestCase):
    """Who may run the E2E of a fork pull request."""

    def test_the_step_is_found(self) -> None:
        """The shell of the step can be read from the action."""
        self.assertIn("Check ok-to-test label", step_script())

    def test_the_cherry_pick_robot_is_trusted_for_its_own_fork_to_a_release_branch(self) -> None:
        """Its own fork and a release-<number> branch: authorized."""
        for base in ("release-0.4", "release-1.12"):
            done = run(author=BOT, base=base)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertIn("trusted cherry-pick author", done.stdout)

    def test_the_robot_is_not_trusted_for_anything_else(self) -> None:
        """Another base, another fork, an empty or malformed list: blocked."""
        for kwargs in (
            {"base": "main"},
            {"base": "releases"},  # not a release-<number> branch
            {"head_owner": "somebody-else"},  # not its own fork
            {"trusted": ""},  # nothing is trusted
            {"trusted": "-" + BOT},  # a login that starts with a dash
            {"trusted": BOT + "-"},  # a login that ends with a dash
            {"trusted": "someone,-bad," + BOT},  # one invalid login rejects the whole list
            {"trusted": "some--one," + BOT},  # two dashes in a row are no login
            {"trusted": BOT + ","},  # a trailing comma: the list is malformed, so it trusts nobody
            {"trusted": "," + BOT},  # a leading comma
            {"trusted": "someone,," + BOT},  # an empty entry in the middle
            {"trusted": "openshift-cherrypick-robot; echo hi"},  # a list that is not a list of logins
            {"trusted": "someone-else"},
        ):
            done = run(author=BOT, **kwargs)  # type: ignore[arg-type]
            self.assertEqual(done.returncode, 1, f"{kwargs}: {done.stdout}")
            self.assertIn("Fork PR blocked", done.stdout)

    def test_a_list_of_several_logins_trusts_each_of_them(self) -> None:
        """A well-formed list with more than one login."""
        done = run(author=BOT, trusted=f"someone-else,{BOT}")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)

    def test_logins_are_compared_without_regard_to_case(self) -> None:
        """GitHub treats logins as case-insensitive: the list, the author and the fork owner may spell them differently."""
        done = run(author="OpenShift-CherryPick-Robot", head_owner="OPENSHIFT-cherrypick-robot", trusted=BOT)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        done = run(author=BOT, trusted="Openshift-Cherrypick-Robot")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        done = run(author=BOT, head_owner="somebody-else", trusted="Openshift-Cherrypick-Robot")
        self.assertEqual(done.returncode, 1)  # still its own fork only

    def test_another_author_is_not_trusted_by_the_list(self) -> None:
        """An account the list does not name is blocked."""
        done = run(author="somebody", head_owner="somebody")
        self.assertEqual(done.returncode, 1)
        self.assertIn("Fork PR blocked: 'somebody'", done.stdout)

    def test_the_ways_that_were_there_before_still_work(self) -> None:
        """The label, a member author and a member fork owner."""
        self.assertEqual(run(author="somebody", head_owner="somebody", labels=("ok-to-test",)).returncode, 0)
        self.assertEqual(run(author="member", head_owner="member", members=("member",)).returncode, 0)
        done = run(author="app[bot]", head_owner="osac-dev-bot", members=("osac-dev-bot",))
        self.assertEqual(done.returncode, 0)
        self.assertIn("fork owner", done.stdout)

    def test_the_pull_request_is_read_only_for_an_author_the_list_names(self) -> None:
        """A member is authorized without a read of the pull request for the trusted check."""
        done = run(author="member", head_owner="member", members=("member",))
        self.assertEqual(done.returncode, 0)
        self.assertFalse([c for c in done.curl_calls if "/pulls/" in c], done.curl_calls)  # type: ignore[attr-defined]

    def test_a_lookup_that_fails_does_not_stop_the_other_checks(self) -> None:
        """The robot's lookup fails: it is not trusted here, and the later checks decide (a member fork owner passes)."""
        done = run(author=BOT, head_owner=BOT, pull_fails=True)
        self.assertEqual(done.returncode, 1)
        self.assertIn("Fork PR blocked", done.stdout)
        done = run(author=BOT, head_owner=BOT, pull_fails=True, members=(BOT,))
        self.assertEqual(done.returncode, 0, done.stdout)
        self.assertIn("org member", done.stdout)

    def test_membership_is_read_with_the_reader_apps_token_which_is_then_revoked(self) -> None:
        """The job token reads the public pull request; membership needs the app's token, revoked at the end."""
        done = run(author="member", head_owner="member", members=("member",))
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        by_url = {r.split()[1]: r for r in done.requests}  # type: ignore[attr-defined]
        member = next(r for url, r in by_url.items() if "/members/" in url)
        self.assertIn("Bearer members-token", member)
        labels = next(r for url, r in by_url.items() if url.endswith("/labels"))
        self.assertIn("Bearer job-token", labels)
        last = done.requests[-1]  # type: ignore[attr-defined]
        self.assertTrue(last.startswith("DELETE https://api.github.com/installation/token"), last)
        self.assertIn("Bearer members-token", last)

    def test_the_apps_token_is_asked_to_read_members_and_nothing_else(self) -> None:
        """Without the narrowing GitHub gives a token every permission the installation holds."""
        done = run(author="member", head_owner="member", members=("member",))
        asks = [c for c in done.curl_calls if "/access_tokens" in c]  # type: ignore[attr-defined]
        self.assertEqual(len(asks), 1, done.curl_calls)  # type: ignore[attr-defined]
        body = asks[0].split(" -d ", 1)[1].rsplit(" ", 1)[0]
        self.assertEqual(json.loads(body), {"permissions": {"members": "read"}})

    def test_the_token_is_also_revoked_when_the_pull_request_is_blocked(self) -> None:
        """A refusal exits through the same revocation."""
        done = run(author="somebody", head_owner="somebody")
        self.assertEqual(done.returncode, 1)
        self.assertTrue(done.requests[-1].startswith("DELETE "), done.requests)  # type: ignore[attr-defined]

    def test_the_app_jwt_is_signed_with_the_key_from_vault(self) -> None:
        """GitHub only accepts a JWT whose signature verifies against the app's key."""
        done = run(author="member", head_owner="member", members=("member",))
        request = next(r for r in done.requests if "/orgs/osac-project/installation " in r)  # type: ignore[attr-defined]
        header, claims, signature = request.split("Bearer ")[1].rstrip('"').split(".")
        decode = lambda part: base64.urlsafe_b64decode(part + "=" * (-len(part) % 4))
        self.assertEqual(json.loads(decode(header))["alg"], "RS256")
        self.assertEqual(json.loads(decode(claims))["iss"], "Iv-test")
        with tempfile.TemporaryDirectory() as tmp:
            key, public, sig = Path(tmp, "key"), Path(tmp, "public"), Path(tmp, "sig")
            key.write_text(APP_KEY, encoding="utf-8")
            sig.write_bytes(decode(signature))
            subprocess.run(["openssl", "rsa", "-in", key, "-pubout", "-out", public], capture_output=True, check=True)
            subprocess.run(
                ["openssl", "dgst", "-sha256", "-verify", public, "-signature", sig],
                input=f"{header}.{claims}".encode(), capture_output=True, check=True,
            )

    def test_no_credential_reaches_a_file_or_a_command_line(self) -> None:
        """Credentials stay in the memory of the step."""
        done = run(author="member", head_owner="member", members=("member",))
        secrets = ("members-token", "vault-client", "secret-id", "job-token", "PRIVATE KEY", "Bearer")
        for secret in secrets:
            self.assertFalse([c for c in done.curl_calls if secret in c], f"{secret} on a command line")  # type: ignore[attr-defined]
            for name, content in done.left_behind.items():  # type: ignore[attr-defined]
                self.assertNotIn(secret, content, f"{secret} left in {name}")
        action = ACTION.read_text(encoding="utf-8")
        self.assertNotIn("vault-action", action, "it publishes its secrets as step outputs")
        self.assertNotIn("GITHUB_OUTPUT", action)

    def test_without_vault_nobody_is_authorized_by_membership_but_the_label_still_works(self) -> None:
        """Fail closed, and say why."""
        done = run(author="member", head_owner="member", members=("member",), vault_fails=True)
        self.assertEqual(done.returncode, 1)
        self.assertIn("Could not get a token", done.stdout)
        done = run(author="somebody", head_owner="somebody", labels=("ok-to-test",), vault_fails=True)
        self.assertEqual(done.returncode, 0, done.stdout)


if __name__ == "__main__":
    unittest.main()
